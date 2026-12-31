//! The remote-access socket (docs/remote.md): a unix socket the host
//! listens on so `tk --remote`, run over SSH by the iOS app, can ask the
//! running app about its projects, tasks, terminals and files.
//!
//! Only the bytes live here. A thread accepts connections; each one gets a
//! reader thread that queues its request lines (one JSON object a line)
//! and wakes the host, and a writer thread that sends what the host
//! replies. The host drains the queue on its own thread, because the
//! state it answers from is its Desktops' (`tk_remote_poll` in
//! `native_api.mojo`), and replies by connection id.
//!
//! No network port: the socket is in a directory only the user can enter,
//! so whoever reaches it is already the user — SSH did the authenticating.

use std::collections::{HashMap, VecDeque};
use std::ffi::{c_char, c_int, CStr};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{LazyLock, Mutex};

/// A request line longer than this closes its connection: nothing the
/// protocol sends comes near it, and it bounds what a stuck client costs.
const MAX_LINE: u64 = 1 << 20;

struct State {
    queue: VecDeque<(u64, Vec<u8>)>,
    writers: HashMap<u64, Sender<Vec<u8>>>,
    path: String,
}

static STATE: LazyLock<Mutex<State>> = LazyLock::new(|| {
    Mutex::new(State { queue: VecDeque::new(), writers: HashMap::new(), path: String::new() })
});
static CALLBACK: AtomicUsize = AtomicUsize::new(0);
static PENDING: AtomicBool = AtomicBool::new(false);
static LISTENING: AtomicBool = AtomicBool::new(false);
static NEXT_CONN: AtomicU64 = AtomicU64::new(1);

/// Signals are the main thread's business (the quit handlers).
fn block_signals() {
    unsafe {
        let mut all: libc::sigset_t = std::mem::zeroed();
        libc::sigfillset(&mut all);
        libc::pthread_sigmask(libc::SIG_BLOCK, &all, std::ptr::null_mut());
    }
}

/// One call per acknowledged wake, as for the pty wake.
fn wake() {
    if PENDING.swap(true, Ordering::AcqRel) {
        return;
    }
    let cb = CALLBACK.load(Ordering::Acquire);
    if cb != 0 {
        let f: extern "C" fn() = unsafe { std::mem::transmute(cb) };
        f();
    }
}

/// A peer that went away mid-reply must not SIGPIPE the app.
fn no_sigpipe(stream: &UnixStream) {
    #[cfg(target_os = "macos")]
    unsafe {
        let one: c_int = 1;
        libc::setsockopt(
            stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_NOSIGPIPE,
            &one as *const c_int as *const libc::c_void,
            std::mem::size_of::<c_int>() as libc::socklen_t,
        );
    }
    #[cfg(not(target_os = "macos"))]
    let _ = stream;
}

fn serve(stream: UnixStream) {
    no_sigpipe(&stream);
    let conn = NEXT_CONN.fetch_add(1, Ordering::Relaxed);
    let Ok(mut out) = stream.try_clone() else { return };
    let (tx, rx) = channel::<Vec<u8>>();
    STATE.lock().unwrap().writers.insert(conn, tx);
    let _ = std::thread::Builder::new().name("tk-remote-write".into()).spawn(move || {
        block_signals();
        for mut msg in rx {
            msg.push(b'\n');
            if out.write_all(&msg).is_err() {
                break;
            }
        }
        let _ = out.shutdown(std::net::Shutdown::Both);
    });
    let _ = std::thread::Builder::new().name("tk-remote-read".into()).spawn(move || {
        block_signals();
        let mut reader = BufReader::new(stream);
        loop {
            let mut line = Vec::new();
            match (&mut reader).take(MAX_LINE).read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            if line.last() != Some(&b'\n') {
                break; // over-long, or cut off by EOF
            }
            while matches!(line.last(), Some(b'\n') | Some(b'\r')) {
                line.pop();
            }
            if line.is_empty() {
                continue;
            }
            STATE.lock().unwrap().queue.push_back((conn, line));
            wake();
        }
        // Dropping the sender ends the writer once it has sent what's queued.
        STATE.lock().unwrap().writers.remove(&conn);
    });
}

fn listen(path: &str) -> c_int {
    if LISTENING.load(Ordering::Acquire) {
        return 0;
    }
    let p = std::path::Path::new(path);
    if let Some(dir) = p.parent() {
        if std::fs::create_dir_all(dir).is_err() {
            return -1;
        }
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    if p.exists() {
        // Someone answering is another instance: leave it be.
        if UnixStream::connect(p).is_ok() {
            return -2;
        }
        let _ = std::fs::remove_file(p);
    }
    let Ok(listener) = UnixListener::bind(p) else { return -1 };
    let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o600));
    STATE.lock().unwrap().path = path.to_string();
    LISTENING.store(true, Ordering::Release);
    let spawned = std::thread::Builder::new().name("tk-remote-accept".into()).spawn(move || {
        block_signals();
        for stream in listener.incoming() {
            match stream {
                Ok(s) => serve(s),
                Err(_) => continue,
            }
        }
    });
    if spawned.is_err() {
        LISTENING.store(false, Ordering::Release);
        let _ = std::fs::remove_file(p);
        return -1;
    }
    0
}

/// Listen on the unix socket at `path` (its directory is made, mode 0700).
/// 0 on success or when already listening, -2 when another process
/// answers on it, -1 on failure.
///
/// # Safety
/// `path` must be a NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_listen(path: *const c_char) -> c_int {
    if path.is_null() {
        return -1;
    }
    let Ok(s) = CStr::from_ptr(path).to_str() else { return -1 };
    listen(s)
}

/// Remove the socket file (the host is quitting). The listener thread
/// stays parked; nothing can reach it once the file is gone.
#[no_mangle]
pub extern "C" fn tk_rsock_close() {
    let path = std::mem::take(&mut STATE.lock().unwrap().path);
    if !path.is_empty() {
        let _ = std::fs::remove_file(path);
    }
}

/// Call `cb` (on a thread of the shim's own — it must only hand off to
/// the host's loop) when a request arrives. One call per
/// `tk_rsock_ack_wake`. 0 stops the calls (the host polls instead).
#[no_mangle]
pub extern "C" fn tk_rsock_set_wake(cb: usize) {
    CALLBACK.store(cb, Ordering::Release);
}

/// The host is about to drain: let the next wake through.
#[no_mangle]
pub extern "C" fn tk_rsock_ack_wake() {
    PENDING.store(false, Ordering::Release);
}

/// Byte length of the oldest queued request, or -1 when there is none.
#[no_mangle]
pub extern "C" fn tk_rsock_peek() -> isize {
    match STATE.lock().unwrap().queue.front() {
        Some((_, line)) => line.len() as isize,
        None => -1,
    }
}

/// Copy the oldest request into `buf` and its connection id into `*conn`,
/// removing it from the queue. Its length, or -1 when the queue is empty
/// or it doesn't fit in `cap` bytes (then it stays queued: `tk_rsock_peek`
/// says how much room it wants).
///
/// # Safety
/// `conn` must be writable; `buf` must have room for `cap` bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_take(conn: *mut u64, buf: *mut u8, cap: isize) -> isize {
    let mut st = STATE.lock().unwrap();
    let Some((_, line)) = st.queue.front() else { return -1 };
    if line.len() as isize > cap {
        return -1;
    }
    let (c, line) = st.queue.pop_front().unwrap();
    std::ptr::copy_nonoverlapping(line.as_ptr(), buf, line.len());
    *conn = c;
    line.len() as isize
}

/// Send `len` bytes at `buf`, and a newline, to connection `conn`. 0 when
/// queued for it, -1 when it has gone away.
///
/// # Safety
/// `buf` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_reply(conn: u64, buf: *const u8, len: isize) -> c_int {
    let msg = if len > 0 {
        std::slice::from_raw_parts(buf, len as usize).to_vec()
    } else {
        Vec::new()
    };
    match STATE.lock().unwrap().writers.get(&conn) {
        Some(tx) if tx.send(msg).is_ok() => 0,
        _ => -1,
    }
}

/// Paths a client asked the app to open (`open_project`): the answer is
/// built where no window can be made, so the host takes them after each
/// `tk_remote_poll` and opens them as it opens a `tk <path>`.
static OPENS: LazyLock<Mutex<VecDeque<Vec<u8>>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));

/// Project roots a client asked the app to close (`close_project`), taken
/// by the host the same way and closed as a window's close box closes it.
static CLOSES: LazyLock<Mutex<VecDeque<Vec<u8>>>> = LazyLock::new(|| Mutex::new(VecDeque::new()));

unsafe fn push_path(queue: &Mutex<VecDeque<Vec<u8>>>, buf: *const u8, len: isize) -> c_int {
    if buf.is_null() || len <= 0 {
        return -1;
    }
    let path = std::slice::from_raw_parts(buf, len as usize).to_vec();
    queue.lock().unwrap().push_back(path);
    0
}

unsafe fn take_path(queue: &Mutex<VecDeque<Vec<u8>>>, buf: *mut u8, cap: isize) -> isize {
    let mut q = queue.lock().unwrap();
    let Some(path) = q.front() else { return -1 };
    if path.len() as isize > cap {
        return -1;
    }
    let path = q.pop_front().unwrap();
    std::ptr::copy_nonoverlapping(path.as_ptr(), buf, path.len());
    path.len() as isize
}

/// Queue `len` bytes at `buf`, a path, for the host to open.
///
/// # Safety
/// `buf` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_request_open(buf: *const u8, len: isize) -> c_int {
    push_path(&OPENS, buf, len)
}

/// The next queued path into `buf`: its length, or -1 when none is queued
/// or it doesn't fit in `cap` (then it stays queued).
///
/// # Safety
/// `buf` must point to `cap` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_take_open(buf: *mut u8, cap: isize) -> isize {
    take_path(&OPENS, buf, cap)
}

/// Queue `len` bytes at `buf`, a project root, for the host to close.
///
/// # Safety
/// `buf` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_request_close(buf: *const u8, len: isize) -> c_int {
    push_path(&CLOSES, buf, len)
}

/// The next queued root to close into `buf`, as `tk_rsock_take_open`.
///
/// # Safety
/// `buf` must point to `cap` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn tk_rsock_take_close(buf: *mut u8, cap: isize) -> isize {
    take_path(&CLOSES, buf, cap)
}
