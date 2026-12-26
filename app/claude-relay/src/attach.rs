//! `tk-claude attach`: a viewer's stdin and stdout, bridged to the session.

use serde_json::json;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Default)]
pub struct Options {
    project: String,
    cwd: String,
    resume: String,
    prompt: String,
    /// The first event wanted; the ones before it, the viewer has.
    from: usize,
}

impl Options {
    pub fn parse(args: &[String]) -> Result<Options, String> {
        let mut options = Options::default();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            let value = args.next().ok_or_else(|| format!("{flag} needs a value"))?.clone();
            match flag.as_str() {
                "--project" => options.project = value,
                "--cwd" => options.cwd = value,
                "--resume" => options.resume = value,
                "--prompt" => options.prompt = value,
                "--from" => options.from = value.parse().map_err(|_| "--from needs a number")?,
                _ => return Err(format!("unknown option {flag}")),
            }
        }
        Ok(options)
    }
}

/// Make the session's directory, unless it's there: then it says what the
/// session is, whatever the options do.
fn create(dir: &Path, options: &Options) -> Result<(), String> {
    let meta = dir.join("meta.json");
    if meta.exists() {
        return Ok(());
    }
    if options.cwd.is_empty() {
        return Err("no such session".into());
    }
    let failed = |e: std::io::Error| format!("{}: {e}", dir.display());
    std::fs::create_dir_all(dir).map_err(failed)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).map_err(failed)?;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let project = if options.project.is_empty() { &options.cwd } else { &options.project };
    let text = json!({"project": project, "cwd": options.cwd, "session": options.resume,
                      "prompt": options.prompt, "created": now});
    let temporary = dir.join(format!("meta.{}", std::process::id()));
    std::fs::write(&temporary, text.to_string()).map_err(failed)?;
    std::fs::rename(&temporary, &meta).map_err(failed)
}

fn start_daemon(dir: &Path) -> Result<(), String> {
    let program = std::env::current_exe().map_err(|e| e.to_string())?;
    let log = std::fs::File::create(dir.join("daemon.log")).map_err(|e| e.to_string())?;
    let mut command = Command::new(program);
    command.arg("serve").arg(dir).stdin(Stdio::null()).stdout(Stdio::null()).stderr(log);
    unsafe {
        command.pre_exec(|| {
            // A session of its own: closing the terminal, the SSH channel
            // or the app that started it doesn't reach it. The second fork
            // leaves it to launchd, so nobody has to reap it.
            libc::setsid();
            match libc::fork() {
                0 => Ok(()),
                -1 => Err(std::io::Error::last_os_error()),
                _ => libc::_exit(0),
            }
        });
    }
    let mut child = command.spawn().map_err(|e| e.to_string())?;
    let _ = child.wait();
    Ok(())
}

fn connect(dir: &Path) -> Result<UnixStream, String> {
    let socket = dir.join("sock");
    if let Ok(stream) = UnixStream::connect(&socket) {
        return Ok(stream);
    }
    start_daemon(dir)?;
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match UnixStream::connect(&socket) {
            Ok(stream) => return Ok(stream),
            Err(e) if Instant::now() > deadline => {
                let log = std::fs::read_to_string(dir.join("daemon.log")).unwrap_or_default();
                return Err(format!("the session didn't start: {e} {}", log.trim()));
            }
            Err(_) => std::thread::sleep(Duration::from_millis(20)),
        }
    }
}

pub fn run(dir: &Path, options: Options) -> Result<(), String> {
    create(dir, &options)?;
    bridge(connect(dir)?, &options)
}

/// `tk-claude join`: only a daemon that's running already. A Claude started
/// from an SSH login can't read its own from the Mac's keychain, so the
/// phone leaves starting one to the app.
pub fn join(dir: &Path, options: Options) -> Result<(), String> {
    match UnixStream::connect(dir.join("sock")) {
        Ok(socket) => bridge(socket, &options),
        Err(_) if dir.join("meta.json").exists() => Err("not running".into()),
        Err(_) => Err("no such session".into()),
    }
}

fn bridge(mut socket: UnixStream, options: &Options) -> Result<(), String> {
    socket.write_all(format!("{}\n", json!({"op": "attach", "from": options.from})).as_bytes())
        .map_err(|e| e.to_string())?;
    let mut to_daemon = socket.try_clone().map_err(|e| e.to_string())?;
    std::thread::spawn(move || {
        copy(&mut std::io::stdin(), &mut to_daemon);
        // The viewer is done; so is the bridge.
        std::process::exit(0);
    });
    copy(&mut socket, &mut std::io::stdout());
    Ok(())
}

/// `tk-claude stop`: end the session for good, running or not. Returns once
/// it's told; it takes a moment to go.
pub fn stop(dir: &Path) -> Result<(), String> {
    match UnixStream::connect(dir.join("sock")) {
        Ok(mut stream) => stream.write_all(b"{\"op\": \"stop\"}\n").map_err(|e| e.to_string()),
        Err(_) => {
            crate::serve::forget(dir);
            Ok(())
        }
    }
}

fn copy(from: &mut impl Read, to: &mut impl Write) {
    let mut buffer = [0u8; 65536];
    loop {
        match from.read(&mut buffer) {
            Ok(0) => return,
            Ok(n) => {
                if to.write_all(&buffer[..n]).and_then(|_| to.flush()).is_err() {
                    return;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return,
        }
    }
}
