//! How busy the Mac is, for the phone (docs/remote.md: `stats`): the CPU,
//! the busiest processes and the disks' free space.
//!
//! A thread samples, so the host's main thread, which answers the phone,
//! never waits on `ps` or a disk: `tk_stats_json` hands out the latest
//! sample and starts the thread when there's none. The thread lives while
//! the phone keeps asking, and ends `IDLE` after the last request, so the
//! Mac does nothing for a phone that isn't looking.
//!
//! The CPU is the whole machine's, from the host's tick counts between two
//! samples. The processes come from `ps`, which is setuid root on macOS
//! and so sees everyone's (an app can't read root's processes' times
//! itself); its `%cpu` is a decaying average, as Activity Monitor's is.

use std::ffi::{c_char, c_int, CStr};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// Between samples.
const EVERY: Duration = Duration::from_secs(2);
/// The first CPU figure comes this soon after the first request.
const FIRST: Duration = Duration::from_secs(1);
/// The sampler stops this long after the last request.
const IDLE: Duration = Duration::from_secs(60);
/// How many processes are listed.
const TOP: usize = 8;

struct State {
    running: bool,
    asked: Instant,
    /// The latest sample's JSON, `None` before the first.
    latest: Option<String>,
}

static STATE: LazyLock<Mutex<State>> =
    LazyLock::new(|| Mutex::new(State { running: false, asked: Instant::now(), latest: None }));

/// The latest sample as JSON into `buf`: `{ready, cpu, cores, load, top,
/// disks}`, `ready` false (and nothing else) until the sampler has a
/// first one. Returns the length, or minus the length needed when `cap`
/// is too small.
///
/// # Safety
/// `buf` must point to `cap` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_stats_json(buf: *mut u8, cap: isize) -> isize {
    let json = {
        let mut state = STATE.lock().unwrap();
        state.asked = Instant::now();
        if !state.running {
            state.running = true;
            state.latest = None;
            std::thread::spawn(sample_while_asked);
        }
        state.latest.clone().unwrap_or_else(|| String::from("{\"ready\":false}"))
    };
    let bytes = json.as_bytes();
    if bytes.len() as isize > cap {
        return -(bytes.len() as isize);
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf, bytes.len());
    bytes.len() as isize
}

fn sample_while_asked() {
    let mut ticks = cpu_ticks();
    let mut wait = FIRST;
    loop {
        std::thread::sleep(wait);
        wait = EVERY;
        let now = cpu_ticks();
        let cpu = match (ticks, now) {
            (Some(before), Some(after)) => cpu_percent(before, after),
            _ => None,
        };
        ticks = now;
        let json = sample_json(cpu, &top_processes(), &disks());
        let mut state = STATE.lock().unwrap();
        if state.asked.elapsed() > IDLE {
            state.running = false;
            state.latest = None;
            return;
        }
        state.latest = Some(json);
    }
}

// --- CPU ----------------------------------------------------------------

/// The host's ticks so far: user, system, idle, nice.
fn cpu_ticks() -> Option<[u64; 4]> {
    #[allow(deprecated)]
    static HOST: LazyLock<libc::mach_port_t> = LazyLock::new(|| unsafe { libc::mach_host_self() });
    let mut info = libc::host_cpu_load_info { cpu_ticks: [0; libc::CPU_STATE_MAX as usize] };
    let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
    #[allow(deprecated)]
    let rc = unsafe {
        libc::host_statistics(
            *HOST,
            libc::HOST_CPU_LOAD_INFO,
            &mut info as *mut _ as libc::host_info_t,
            &mut count,
        )
    };
    if rc != 0 {
        return None;
    }
    let t = info.cpu_ticks;
    Some([
        t[libc::CPU_STATE_USER as usize] as u64,
        t[libc::CPU_STATE_SYSTEM as usize] as u64,
        t[libc::CPU_STATE_IDLE as usize] as u64,
        t[libc::CPU_STATE_NICE as usize] as u64,
    ])
}

/// How much of the whole machine was busy between two tick counts, 0–100.
fn cpu_percent(before: [u64; 4], after: [u64; 4]) -> Option<f64> {
    let delta: Vec<u64> = (0..4).map(|i| after[i].wrapping_sub(before[i]) & 0xffff_ffff).collect();
    let total: u64 = delta.iter().sum();
    if total == 0 {
        return None;
    }
    Some(100.0 * (total - delta[2]) as f64 / total as f64)
}

// --- processes ----------------------------------------------------------

struct Process {
    pid: i64,
    cpu: f64,
    user: String,
    name: String,
}

fn top_processes() -> Vec<Process> {
    let Ok(out) = std::process::Command::new("/bin/ps").args(["-Ao", "pid=,pcpu=,user=,comm="]).output() else {
        return Vec::new();
    };
    let mut list: Vec<Process> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(parse_ps_line)
        .filter(|p| p.cpu > 0.0)
        .collect();
    list.sort_by(|a, b| b.cpu.total_cmp(&a.cpu));
    list.truncate(TOP);
    list
}

/// `  489 157.8 _spotlight /System/…/mds_stores`: the command is the rest
/// of the line, spaces and all, and named by its last part. `ps` itself
/// isn't news.
fn parse_ps_line(line: &str) -> Option<Process> {
    let mut rest = line.trim_start();
    let mut field = || {
        let end = rest.find(char::is_whitespace)?;
        let (value, tail) = rest.split_at(end);
        rest = tail.trim_start();
        Some(value)
    };
    let pid = field()?.parse().ok()?;
    let cpu = field()?.parse().ok()?;
    let user = field()?.to_string();
    let command = rest.trim_end();
    let name = command.rsplit('/').next().unwrap_or(command);
    if name.is_empty() || name == "ps" {
        return None;
    }
    Some(Process { pid, cpu, user, name: name.to_string() })
}

// --- disks --------------------------------------------------------------

struct Disk {
    path: String,
    name: String,
    total: u64,
    free: u64,
}

/// The volumes Finder shows: the startup disk and whatever isn't
/// `nobrowse` (the system's own APFS volumes, simulator runtimes and
/// autofs maps are). `free` is what can be written, without the purgeable
/// space Finder adds.
fn disks() -> Vec<Disk> {
    let mut mounts: *mut libc::statfs = std::ptr::null_mut();
    let n = unsafe { libc::getmntinfo(&mut mounts, libc::MNT_NOWAIT) };
    let mut out = Vec::new();
    for i in 0..n.max(0) as usize {
        let m = unsafe { &*mounts.add(i) };
        let path = unsafe { CStr::from_ptr(m.f_mntonname.as_ptr()) }.to_string_lossy().into_owned();
        let kind = unsafe { CStr::from_ptr(m.f_fstypename.as_ptr()) }.to_string_lossy().into_owned();
        let browsable = m.f_flags & libc::MNT_DONTBROWSE as u32 == 0;
        if !(path == "/" || browsable) || kind == "devfs" || kind == "autofs" || m.f_blocks == 0 {
            continue;
        }
        // A local disk's figures fresh; a network one's as last known,
        // since asking may hang.
        let mut fresh: libc::statfs = unsafe { std::mem::zeroed() };
        let local = m.f_flags & libc::MNT_LOCAL as u32 != 0;
        let s = if local && unsafe { libc::statfs(m.f_mntonname.as_ptr(), &mut fresh) } == 0 { &fresh } else { m };
        let block = s.f_bsize as u64;
        let name = volume_name(m.f_mntonname.as_ptr())
            .unwrap_or_else(|| path.rsplit('/').next().filter(|n| !n.is_empty()).unwrap_or("/").to_string());
        out.push(Disk { path, name, total: s.f_blocks * block, free: s.f_bavail * block });
    }
    out
}

/// The volume's name as Finder shows it ("Macintosh HD").
fn volume_name(path: *const c_char) -> Option<String> {
    #[repr(C)]
    struct Reply {
        length: u32,
        name: libc::attrreference_t,
        bytes: [u8; 1024],
    }
    let mut request = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: 0,
        volattr: libc::ATTR_VOL_INFO | libc::ATTR_VOL_NAME,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut reply: Reply = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::getattrlist(
            path,
            &mut request as *mut _ as *mut libc::c_void,
            &mut reply as *mut _ as *mut libc::c_void,
            std::mem::size_of::<Reply>(),
            0,
        )
    };
    if rc != 0 {
        return None;
    }
    let start = std::mem::offset_of!(Reply, name) as isize + reply.name.attr_dataoffset as isize;
    let length = reply.name.attr_length as usize;
    let whole = unsafe {
        std::slice::from_raw_parts(&reply as *const Reply as *const u8, std::mem::size_of::<Reply>())
    };
    let bytes = whole.get(start.max(0) as usize..start.max(0) as usize + length)?;
    let name = CStr::from_bytes_until_nul(bytes).ok()?.to_string_lossy().into_owned();
    (!name.is_empty()).then_some(name)
}

// --- JSON ---------------------------------------------------------------

fn sample_json(cpu: Option<f64>, top: &[Process], disks: &[Disk]) -> String {
    let mut load = [0f64; 3];
    let got = unsafe { libc::getloadavg(load.as_mut_ptr(), 3) as c_int };
    let cores = std::thread::available_parallelism().map_or(0, |n| n.get());
    let mut s = String::from("{\"ready\":true");
    s += &format!(",\"cpu\":{}", cpu.map_or(String::from("null"), |c| format!("{c:.1}")));
    s += &format!(",\"cores\":{cores}");
    if got == 3 {
        s += &format!(",\"load\":[{:.2},{:.2},{:.2}]", load[0], load[1], load[2]);
    }
    s += ",\"top\":[";
    for (i, p) in top.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s += &format!(
            "{{\"pid\":{},\"cpu\":{:.1},\"user\":{},\"name\":{}}}",
            p.pid,
            p.cpu,
            quote(&p.user),
            quote(&p.name)
        );
    }
    s += "],\"disks\":[";
    for (i, d) in disks.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s += &format!(
            "{{\"path\":{},\"name\":{},\"total\":{},\"free\":{}}}",
            quote(&d.path),
            quote(&d.name),
            d.total,
            d.free
        );
    }
    s += "]}";
    s
}

fn quote(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '"' => out += "\\\"",
            '\\' => out += "\\\\",
            c if (c as u32) < 0x20 => out += &format!("\\u{:04x}", c as u32),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

