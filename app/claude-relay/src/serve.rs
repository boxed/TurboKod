//! The daemon: one Claude process, its log, and whoever is looking.

use crate::{events, history, resume};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::time::{Duration, Instant};

/// How long without anything happening before checking there's still a
/// session to serve.
const ORPHAN_CHECK: Duration = Duration::from_secs(5);

/// How long Claude has to answer an interrupt before it's ended instead.
const INTERRUPT_PATIENCE: Duration = Duration::from_secs(5);

/// Everything that happens reaches one thread through one channel, so
/// events have one order and the state needs no locks.
enum Message {
    Joined(u64, UnixStream),
    Said(u64, Vec<u8>),
    Left(u64),
    /// A line from the Claude process of that number (`Session::run`).
    Claude(u64, Vec<u8>),
    ClaudeEnded(u64),
}

struct Session {
    dir: PathBuf,
    meta: Value,
    log: Vec<String>,
    log_file: std::fs::File,
    /// Streamed text since the last whole message, for a viewer that
    /// attaches in the middle of one.
    streaming: Vec<String>,
    viewers: BTreeMap<u64, Sender<String>>,
    /// Permission prompts and questions nobody has answered: their ids.
    pending: Vec<String>,
    claude: Option<(Child, ChildStdin)>,
    /// Which Claude process this is; a line from an older one is ignored.
    run: u64,
    next_request: u64,
    /// Mode and model changes Claude hasn't confirmed: request id, and what
    /// to log once it has.
    changing: Vec<(String, Value)>,
    /// An interrupt Claude hasn't answered: its request id, and until when
    /// it may.
    interrupting: Option<(String, Instant)>,
    /// The `initialize` Claude hasn't answered: its request id. The answer
    /// has the models it offers (`models`).
    initializing: Option<String>,
    /// `/resume`'s question, while it's open.
    picker: Option<resume::Picker>,
    /// Claude is being ended for not answering one.
    deaf: bool,
    /// Between a message and Claude's `result` for it.
    turn: bool,
    /// The program this daemon was started from, as it was then: an update
    /// of the app replaces it, and the daemon follows once nothing is going
    /// on (`follow_update`).
    program: Option<(PathBuf, Stamp)>,
    outbox: Sender<Message>,
}

/// Which file a path is, and which version of it.
type Stamp = (u64, i64, i64);

fn stamp(path: &Path) -> Option<Stamp> {
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::metadata(path).ok()?;
    Some((metadata.ino(), metadata.mtime(), metadata.mtime_nsec()))
}

/// A chat's name is cut to this many characters.
const MAX_NAME: usize = 80;

/// The words after `/rename`, when that's what `text` is.
fn rename_asked(text: &str) -> Option<&str> {
    let rest = text.trim().strip_prefix("/rename")?;
    (rest.is_empty() || rest.starts_with(char::is_whitespace)).then(|| rest.trim())
}

pub fn run(dir: &Path) -> Result<(), String> {
    let text = std::fs::read_to_string(dir.join("meta.json")).map_err(|e| format!("meta.json: {e}"))?;
    let meta: Value = serde_json::from_str(&text).map_err(|e| format!("meta.json: {e}"))?;

    // One daemon a session, however many viewers start it at once.
    let lock = std::fs::File::create(dir.join("lock")).map_err(|e| e.to_string())?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(());
    }
    let socket = dir.join("sock");
    let _ = std::fs::remove_file(&socket);

    let (outbox, inbox) = channel();
    let mut session = Session::load(dir, meta, outbox.clone())?;
    let listener = UnixListener::bind(&socket).map_err(|e| format!("{}: {e}", socket.display()))?;
    let _ = std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600));
    std::thread::spawn(move || {
        for (index, stream) in listener.incoming().flatten().enumerate() {
            accept(index as u64, stream, &outbox);
        }
    });
    session.begin();
    session.serve(inbox);
    Ok(())
}

fn accept(id: u64, stream: UnixStream, outbox: &Sender<Message>) {
    let Ok(reader) = stream.try_clone() else { return };
    let _ = outbox.send(Message::Joined(id, stream));
    let outbox = outbox.clone();
    std::thread::spawn(move || {
        for line in BufReader::new(reader).split(b'\n').map_while(Result::ok) {
            let _ = outbox.send(Message::Said(id, line));
        }
        let _ = outbox.send(Message::Left(id));
    });
}

impl Session {
    fn load(dir: &Path, mut meta: Value, outbox: Sender<Message>) -> Result<Session, String> {
        let path = dir.join("log.jsonl");
        let mut log: Vec<String> = std::fs::read_to_string(&path).unwrap_or_default()
            .lines().filter(|line| serde_json::from_str::<Value>(line).is_ok()).map(String::from).collect();
        let started = !log.is_empty();
        if !started {
            if let Some(transcript) = history::transcript(&claude_home(), meta["session"].as_str().unwrap_or("")) {
                log = history::read(&transcript).iter().map(Value::to_string).collect();
            } else {
                // Nothing was ever said in it: Claude can't resume that.
                meta["session"] = "".into();
            }
        }
        // Written whole: a line cut off by a crash goes.
        let mut text = log.join("\n");
        if !text.is_empty() {
            text.push('\n');
        }
        std::fs::write(&path, text).map_err(|e| e.to_string())?;
        let log_file = std::fs::OpenOptions::new().append(true).open(&path).map_err(|e| e.to_string())?;
        let mut session = Session {
            dir: dir.to_path_buf(), meta, log, log_file, streaming: Vec::new(), viewers: BTreeMap::new(),
            pending: Vec::new(), claude: None, run: 0, next_request: 1,
            changing: Vec::new(), interrupting: None, initializing: None, picker: None, deaf: false, turn: false,
            program: std::env::current_exe().ok().and_then(|path| stamp(&path).map(|s| (path, s))), outbox,
        };
        if started {
            // The last daemon went (a restart of the Mac): so did its
            // Claude, and whatever that was asking.
            session.keep(events::relay("ended", &[("restarted", true.into())]));
        }
        Ok(session)
    }

    /// A new session's Claude starts at once; one with a conversation when
    /// it's next spoken to, so reopening a project full of old ones starts
    /// no processes.
    fn begin(&mut self) {
        let prompt = self.meta["prompt"].as_str().unwrap_or("").to_string();
        if !self.log.is_empty() {
            return;
        }
        if prompt.is_empty() {
            self.start_claude();
        } else {
            self.say(&prompt);
        }
    }

    fn serve(&mut self, inbox: Receiver<Message>) {
        loop {
            let wait = self.interrupting.as_ref().map_or(ORPHAN_CHECK, |(_, deadline)| {
                deadline.saturating_duration_since(Instant::now()).min(ORPHAN_CHECK)
            });
            let received = inbox.recv_timeout(wait);
            self.end_if_deaf();
            let message = match received {
                Ok(message) => message,
                // Its directory deleted: nobody can reach this any more.
                Err(_) if !self.dir.join("meta.json").exists() => {
                    self.stop();
                    return;
                }
                Err(_) => {
                    self.follow_update();
                    continue;
                }
            };
            match message {
                Message::Joined(id, stream) => {
                    let (sender, lines) = channel::<String>();
                    self.viewers.insert(id, sender);
                    std::thread::spawn(move || write_lines(stream, lines));
                }
                Message::Left(id) => {
                    self.viewers.remove(&id);
                }
                Message::Said(id, line) => {
                    let Ok(request) = serde_json::from_slice::<Value>(&line) else { continue };
                    if request["op"] == "stop" {
                        self.stop();
                        return;
                    }
                    self.asked(id, &request);
                }
                Message::Claude(run, line) if run == self.run => {
                    if let Ok(event) = serde_json::from_slice::<Value>(&line) {
                        self.heard(event);
                    }
                }
                Message::ClaudeEnded(run) if run == self.run => self.claude_ended(),
                _ => {}
            }
        }
    }

    // --- viewers ---------------------------------------------------------

    fn send(&mut self, line: String) {
        self.viewers.retain(|_, viewer| viewer.send(line.clone()).is_ok());
    }

    /// Log `event` and show it to everyone.
    fn keep(&mut self, event: Value) {
        let text = event.to_string();
        let line = format!("{}\t{text}", self.log.len());
        let _ = self.log_file.write_all(format!("{text}\n").as_bytes());
        self.log.push(text);
        self.send(line);
    }

    fn pass(&mut self, event: Value) {
        self.send(format!("-\t{event}"));
    }

    fn replay(&mut self, id: u64, from: usize) {
        let Some(viewer) = self.viewers.get(&id) else { return };
        for (index, event) in self.log.iter().enumerate().skip(from) {
            let _ = viewer.send(format!("{index}\t{event}"));
        }
        for event in &self.streaming {
            let _ = viewer.send(format!("-\t{event}"));
        }
        if let Some(models) = self.models() {
            let _ = viewer.send(format!("-\t{}", events::relay("models", &[("models", models)])));
        }
        let live = events::relay("live", &[("next", self.log.len().into())]);
        let _ = viewer.send(format!("-\t{live}"));
    }

    fn asked(&mut self, id: u64, request: &Value) {
        match request["op"].as_str().unwrap_or("") {
            "attach" => self.replay(id, request["from"].as_u64().unwrap_or(0) as usize),
            "say" => {
                let text = request["text"].as_str().unwrap_or("").to_string();
                if let Some(search) = resume::asked(&text) {
                    self.pass(events::relay("took", &[("text", text.as_str().into())]));
                    self.pick(search);
                } else if let Some(name) = rename_asked(&text) {
                    self.pass(events::relay("took", &[("text", text.as_str().into())]));
                    self.rename(name);
                } else if !text.trim().is_empty() {
                    self.close_picker();
                    self.say(&text);
                }
            }
            "answer" => self.answer(request),
            "rename" => self.rename(request["title"].as_str().unwrap_or("")),
            "interrupt" if self.picker.is_some() => self.close_picker(),
            // Asking again gives it no more time.
            "interrupt" if self.interrupting.is_none() && self.claude.is_some() => {
                let id = self.control(json!({"subtype": "interrupt"}));
                self.interrupting = Some((id, Instant::now() + INTERRUPT_PATIENCE));
            }
            // Kept by the process, so there has to be one.
            "model" | "mode" => {
                if self.claude.is_none() {
                    self.start_claude();
                }
                let (name, subtype) = if request["op"] == "model" {
                    ("model", "set_model")
                } else {
                    ("mode", "set_permission_mode")
                };
                let id = self.control(json!({"subtype": subtype, name: request[name]}));
                self.changing.push((id, events::relay(name, &[(name, request[name].clone())])));
            }
            _ => {}
        }
    }

    fn say(&mut self, text: &str) {
        if self.claude.is_none() {
            self.start_claude();
        }
        self.turn = true;
        self.keep(events::relay("said", &[("text", text.into())]));
        self.tell(json!({"type": "user", "message": {"role": "user", "content": text}}));
    }

    /// The first answer to a prompt is the answer; one from another screen
    /// that was about to be told it's gone is ignored.
    fn answer(&mut self, request: &Value) {
        let id = request["request_id"].as_str().unwrap_or("");
        if self.picker.as_ref().is_some_and(|picker| picker.id == id) {
            let picked = self.picker.as_ref().unwrap().picked(&request["response"]);
            self.close_picker();
            match picked {
                resume::Picked::Session(session) => self.resume(&session),
                resume::Picked::Search(search) => self.pick(&search),
                resume::Picked::Stay => {}
            }
            return;
        }
        let Some(index) = self.pending.iter().position(|pending| pending == id) else { return };
        self.pending.remove(index);
        let response = &request["response"];
        self.tell(json!({"type": "control_response", "response": {
            "subtype": "success", "request_id": id, "response": response}}));
        self.keep(events::relay("answered", &[
            ("request_id", id.into()), ("behavior", response["behavior"].clone())]));
    }

    /// The chat's name, for every screen: `meta.json` keeps it for the
    /// relay, the log for the viewers. "" goes back to the first thing said.
    fn rename(&mut self, name: &str) {
        let name: String = name.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(MAX_NAME).collect();
        if self.meta["title"].as_str().unwrap_or("") == name {
            return;
        }
        if let Some(fields) = self.meta.as_object_mut() {
            if name.is_empty() {
                fields.remove("title");
            } else {
                fields.insert("title".into(), name.as_str().into());
            }
        }
        self.write_meta();
        self.keep(events::relay("renamed", &[("title", name.into())]));
    }

    // --- /resume ---------------------------------------------------------

    /// Ask which conversation to go on with. Not logged: it's about the
    /// log, and gone when it's answered.
    fn pick(&mut self, search: &str) {
        self.close_picker();
        let id = format!("resume-{}", self.next_request);
        self.next_request += 1;
        let cwd = PathBuf::from(self.meta["cwd"].as_str().unwrap_or("/"));
        let home = claude_home();
        let picker = resume::Picker::new(id, &home, &cwd, &resume::busy(&home, &self.dir), search);
        self.pass(picker.request());
        self.picker = Some(picker);
    }

    fn close_picker(&mut self) {
        if let Some(picker) = self.picker.take() {
            self.pass(json!({"type": "control_cancel_request", "request_id": picker.id}));
        }
    }

    /// Go on with `session` instead. The one so far is in Claude's own
    /// transcript, so it can be resumed in turn.
    fn resume(&mut self, session: &str) {
        self.end_claude();
        // What that one still had to say isn't this one's.
        self.run += 1;
        self.turn = false;
        self.pending.clear();
        self.changing.clear();
        self.streaming.clear();
        self.interrupting = None;
        self.deaf = false;
        self.meta["session"] = session.into();
        self.write_meta();
        self.keep(events::relay("resumed", &[("session", session.into())]));
        if let Some(transcript) = history::transcript(&claude_home(), session) {
            for event in history::read(&transcript) {
                self.keep(event);
            }
        }
    }

    fn control(&mut self, request: Value) -> String {
        let id = format!("relay-{}", self.next_request);
        self.next_request += 1;
        self.tell(json!({"type": "control_request", "request_id": id, "request": request}));
        id
    }

    // --- Claude ----------------------------------------------------------

    fn tell(&mut self, message: Value) {
        if let Some((_, stdin)) = &mut self.claude {
            // A dead process: `ClaudeEnded` follows.
            let _ = stdin.write_all(format!("{message}\n").as_bytes()).and_then(|_| stdin.flush());
        }
    }

    fn heard(&mut self, event: Value) {
        let kind = event["type"].as_str().unwrap_or("");
        let id = event["request_id"].as_str().unwrap_or("").to_string();
        if kind == "control_request" {
            if event["request"]["subtype"] != "can_use_tool" {
                self.tell(json!({"type": "control_response", "response": {
                    "subtype": "error", "request_id": id, "error": "not supported"}}));
                return;
            }
            self.pending.push(id);
        } else if kind == "control_response" {
            let response = &event["response"];
            if self.initializing.as_ref().is_some_and(|id| response["request_id"] == id.as_str()) {
                self.initializing = None;
                self.heard_models(&response["response"]["models"]);
                return;
            }
            if self.interrupting.as_ref().is_some_and(|(id, _)| response["request_id"] == id.as_str()) {
                self.interrupting = None;
                return;
            }
            let Some(index) = self.changing.iter().position(|(id, _)| response["request_id"] == id.as_str()) else {
                return;
            };
            let (_, change) = self.changing.remove(index);
            if response["subtype"] == "success" {
                self.keep(change);
            } else {
                self.pass(events::relay("refused", &[("message", response["error"].clone())]));
            }
            return;
        } else if kind == "rate_limit_event" {
            self.heard_limits(&event["rate_limit_info"]);
        } else if kind == "control_cancel_request" {
            self.pending.retain(|pending| *pending != id);
        } else if event["subtype"] == "init" {
            self.note_session(&event);
        } else if kind == "result" {
            self.turn = false;
        }
        match events::keep(&event) {
            events::Keep::Log => {
                if kind == "assistant" || kind == "result" {
                    self.streaming.clear();
                }
                self.keep(events::slim(&event));
            }
            events::Keep::Transient => {
                if kind == "stream_event" {
                    let inner = json!({"type": "stream_event", "event": event["event"]});
                    self.streaming.push(inner.to_string());
                    self.pass(inner);
                } else {
                    self.pass(event);
                }
            }
            events::Keep::Drop => {}
        }
    }

    // --- models ----------------------------------------------------------

    /// The models Claude offers, as every chat last heard them: one file
    /// beside the sessions, refreshed whenever any of them starts Claude,
    /// so a chat whose Claude hasn't started has them too.
    fn models_file(&self) -> PathBuf {
        self.dir.parent().unwrap_or(&self.dir).join("models.json")
    }

    fn models(&self) -> Option<Value> {
        let models: Value = serde_json::from_slice(&std::fs::read(self.models_file()).ok()?).ok()?;
        models.is_array().then_some(models)
    }

    /// From `initialize`: what a picker needs of each, kept and shown when
    /// it isn't what was known.
    fn heard_models(&mut self, offered: &Value) {
        let Some(offered) = offered.as_array().filter(|offered| !offered.is_empty()) else { return };
        let models = Value::Array(offered.iter().filter(|model| model["value"].is_string()).map(|model| json!({
            "value": model["value"], "name": model["displayName"].as_str().unwrap_or(model["value"].as_str().unwrap_or("")),
            "description": model["description"].as_str().unwrap_or(""), "more": model["overflow"] == true,
            "resolved": model["resolvedModel"].as_str().unwrap_or(model["value"].as_str().unwrap_or("")),
        })).collect());
        if self.models().as_ref() == Some(&models) {
            return;
        }
        let path = self.models_file();
        let temporary = path.with_extension(format!("{}", std::process::id()));
        if std::fs::write(&temporary, models.to_string()).is_ok() {
            let _ = std::fs::rename(&temporary, &path);
        }
        self.pass(events::relay("models", &[("models", models)]));
    }

    /// The plan's usage limits, as the last response of any chat had them:
    /// `limits.json` beside the sessions, `{at, limits}` (`events::limits`),
    /// which the app hands the phone (`stats` in docs/remote.md). Only a
    /// chat's Claude says; the file is as old as `at`.
    fn heard_limits(&self, info: &Value) {
        let Some(limits) = events::limits(info) else { return };
        let at = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_secs());
        let path = self.dir.parent().unwrap_or(&self.dir).join("limits.json");
        let temporary = path.with_extension(format!("{}", std::process::id()));
        if std::fs::write(&temporary, json!({"at": at, "limits": limits}).to_string()).is_ok() {
            let _ = std::fs::rename(&temporary, &path);
        }
    }

    /// Remember Claude's own session id, which `--resume` takes; `/clear`
    /// starts a new one.
    fn note_session(&mut self, init: &Value) {
        if init["session_id"].is_string() && init["session_id"] != self.meta["session"] {
            self.meta["session"] = init["session_id"].clone();
            self.write_meta();
        }
    }

    fn write_meta(&self) {
        let temporary = self.dir.join("meta.new");
        if std::fs::write(&temporary, self.meta.to_string()).is_ok() {
            let _ = std::fs::rename(&temporary, self.dir.join("meta.json"));
        }
    }

    fn start_claude(&mut self) {
        self.run += 1;
        match spawn_claude(&self.meta) {
            Ok(mut child) => {
                let stdin = child.stdin.take().unwrap();
                let stdout = child.stdout.take().unwrap();
                let (run, outbox) = (self.run, self.outbox.clone());
                std::thread::spawn(move || {
                    for line in BufReader::new(stdout).split(b'\n').map_while(Result::ok) {
                        let _ = outbox.send(Message::Claude(run, line));
                    }
                    let _ = outbox.send(Message::ClaudeEnded(run));
                });
                self.claude = Some((child, stdin));
                self.initializing = Some(self.control(json!({"subtype": "initialize"})));
            }
            Err(e) => self.keep(events::relay("ended", &[("message", format!("Can't start Claude: {e}").into())])),
        }
    }

    /// End a Claude that doesn't answer an interrupt: the user wants it to
    /// stop, and it isn't listening. The next message starts another.
    fn end_if_deaf(&mut self) {
        if !self.interrupting.as_ref().is_some_and(|(_, deadline)| Instant::now() >= *deadline) {
            return;
        }
        self.interrupting = None;
        if let Some((child, _)) = &self.claude {
            unsafe { libc::kill(-(child.id() as i32), libc::SIGKILL) };
            self.deaf = true;
        }
    }

    fn claude_ended(&mut self) {
        let Some((mut child, stdin)) = self.claude.take() else { return };
        drop(stdin);
        let status = child.wait().ok().and_then(|status| status.code()).unwrap_or(-1);
        self.pending.clear();
        self.changing.clear();
        self.streaming.clear();
        self.interrupting = None;
        self.turn = false;
        let mut fields = vec![("status", status.into())];
        if std::mem::take(&mut self.deaf) {
            fields.push(("message", "it didn't answer, so it was ended".into()));
        } else if status != 0 {
            let said = std::fs::read_to_string(self.dir.join("claude.log")).unwrap_or_default();
            let last: Vec<&str> = said.trim().lines().rev().take(5).collect();
            fields.push(("message", last.into_iter().rev().collect::<Vec<_>>().join("\n").into()));
        }
        self.keep(events::relay("ended", &fields));
    }

    /// Become the new program when the app was updated: otherwise a chat
    /// open across an update keeps the old relay, which doesn't know what
    /// the new viewers ask, for as long as the chat lives. Only between
    /// turns, with nothing asked: Claude is ended (the next message resumes
    /// it) and the viewers, cut off, come back to the new one.
    fn follow_update(&mut self) {
        let Some((path, started)) = &self.program else { return };
        let idle = !self.turn && self.pending.is_empty() && self.changing.is_empty()
            && self.interrupting.is_none() && self.picker.is_none();
        // Missing is the middle of a copy: the next look sees the new one.
        if !idle || stamp(path).is_none_or(|now| now == *started) {
            return;
        }
        let path = path.clone();
        self.end_claude();
        let error = Command::new(&path).args(std::env::args_os().skip(1)).exec();
        // Still here: keep serving as we are, and don't try again.
        eprintln!("tk-claude: couldn't start {}: {error}", path.display());
        self.program = None;
    }

    /// The user closed the session: end Claude and forget the log. Claude's
    /// own transcript stays, so `claude --resume` still finds it.
    fn stop(&mut self) {
        self.end_claude();
        forget(&self.dir);
    }

    fn end_claude(&mut self) {
        if let Some((mut child, stdin)) = self.claude.take() {
            drop(stdin);
            let group = -(child.id() as i32);
            unsafe { libc::kill(group, libc::SIGTERM) };
            let deadline = Instant::now() + Duration::from_secs(5);
            while matches!(child.try_wait(), Ok(None)) {
                if Instant::now() > deadline {
                    unsafe { libc::kill(group, libc::SIGKILL) };
                    let _ = child.wait();
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }
}

/// Delete a session's directory: our files, and it when that emptied it.
pub fn forget(dir: &Path) {
    for name in ["sock", "log.jsonl", "meta.json", "meta.new", "claude.log", "daemon.log", "lock", "dock"] {
        let _ = std::fs::remove_file(dir.join(name));
    }
    let _ = std::fs::remove_dir(dir);
}

fn write_lines(mut stream: UnixStream, lines: Receiver<String>) {
    for mut line in lines {
        line.push('\n');
        if stream.write_all(line.as_bytes()).is_err() {
            break;
        }
    }
    let _ = stream.shutdown(std::net::Shutdown::Both);
}

fn claude_home() -> PathBuf {
    match std::env::var_os("CLAUDE_CONFIG_DIR") {
        Some(dir) if !dir.is_empty() => PathBuf::from(dir),
        _ => PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".claude"),
    }
}

/// Claude from the user's login shell, whose PATH finds it (and the tools
/// Claude runs) when the app was started from the Dock. `TK_CLAUDE` names
/// another program instead (tests).
fn spawn_claude(meta: &Value) -> std::io::Result<Child> {
    let session = meta["session"].as_str().unwrap_or("");
    let mut args: Vec<&str> = vec![
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        // A guess at the user's next message after each turn, for the box.
        "--include-partial-messages", "--prompt-suggestions", "--permission-prompt-tool", "stdio",
    ];
    if !session.is_empty() {
        args.extend(["--resume", session]);
    }
    let mut command = match std::env::var("TK_CLAUDE") {
        Ok(program) if !program.is_empty() => Command::new(program),
        _ => {
            let shell = std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or("/bin/sh".into());
            let fish = shell.ends_with("/fish");
            let mut command = Command::new(&shell);
            command.args(["-l", "-c"]);
            // The arguments stay arguments, so none needs quoting. What
            // follows the command is `$0` to most shells; fish has none and
            // would take our options for its own.
            command.arg(if fish { "exec claude $argv" } else { "exec claude \"$@\"" });
            command.arg(if fish { "--" } else { "claude" });
            command
        }
    };
    let dir = std::env::args_os().nth(2).unwrap_or_default();
    command.args(args)
        .current_dir(meta["cwd"].as_str().unwrap_or("/"))
        .stdin(Stdio::piped()).stdout(Stdio::piped())
        .stderr(std::fs::File::create(Path::new(&dir).join("claude.log"))?);
    // An app started from inside a Claude session hands its variables on;
    // this one is nobody's child.
    for name in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION",
                 "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_SSE_PORT"] {
        command.env_remove(name);
    }
    // A group of its own, so stopping it takes the tools it runs along.
    command.process_group(0);
    command.spawn()
}
