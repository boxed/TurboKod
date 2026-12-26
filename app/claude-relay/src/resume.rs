//! `/resume`: Claude Code's picker of earlier conversations is part of its
//! terminal interface, so the relay asks instead, with a question every
//! viewer can show already.

use serde_json::{json, Value};
use std::collections::HashSet;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const SHOWN: usize = 8;
const STAY: &str = "Stay in this conversation";
/// Of a transcript, for its first words and its last: they can be large.
const HEAD: u64 = 1024 * 1024;
const TAIL: u64 = 128 * 1024;

pub struct Past {
    pub session: String,
    label: String,
    detail: String,
}

/// The question on screen: the request's id, and what can be picked.
pub struct Picker {
    pub id: String,
    question: String,
    offered: Vec<Past>,
}

pub enum Picked {
    Session(String),
    Stay,
    /// Words of the user's own: look for those.
    Search(String),
}

/// The words after `/resume`, when that's what `text` is.
pub fn asked(text: &str) -> Option<&str> {
    let rest = text.trim().strip_prefix("/resume")?;
    (rest.is_empty() || rest.starts_with(char::is_whitespace)).then(|| rest.trim())
}

impl Picker {
    pub fn new(id: String, claude_home: &Path, cwd: &Path, busy: &HashSet<String>, search: &str) -> Picker {
        let mut offered = past(claude_home, cwd, busy, search);
        let none = offered.is_empty();
        if none && !search.is_empty() {
            offered = past(claude_home, cwd, busy, "");
        }
        let question = match (offered.is_empty(), none, search) {
            (true, ..) => "There's no earlier conversation here to go on with".to_string(),
            (_, true, _) => format!("Nothing earlier mentions “{search}”. Go on with which conversation?"),
            (_, _, "") => "Go on with which conversation? Write a few words to search".to_string(),
            _ => format!("Go on with which conversation about “{search}”?"),
        };
        Picker { id, question, offered }
    }

    pub fn request(&self) -> Value {
        let mut options: Vec<Value> = self.offered.iter()
            .map(|past| json!({"label": past.label, "description": past.detail})).collect();
        options.push(json!({"label": STAY, "description": ""}));
        json!({"type": "control_request", "request_id": self.id, "request": {
            "subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
                {"question": self.question, "header": "Resume", "multiSelect": false, "options": options}]}}})
    }

    pub fn picked(&self, response: &Value) -> Picked {
        let answer = response["updatedInput"]["answers"][&self.question].as_str().unwrap_or(STAY).trim();
        if answer.is_empty() || answer == STAY {
            return Picked::Stay;
        }
        match self.offered.iter().find(|past| past.label == answer) {
            Some(past) => Picked::Session(past.session.clone()),
            None => Picked::Search(answer.to_string()),
        }
    }
}

/// Where Claude keeps the transcripts of conversations in `cwd`.
fn folder(claude_home: &Path, cwd: &Path) -> PathBuf {
    let cwd = cwd.canonicalize().unwrap_or(cwd.to_path_buf());
    let name: String = cwd.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    claude_home.join("projects").join(name)
}

/// The conversations had in `cwd`, latest first, without the `busy` ones.
fn past(claude_home: &Path, cwd: &Path, busy: &HashSet<String>, search: &str) -> Vec<Past> {
    let mut files: Vec<(SystemTime, PathBuf)> = std::fs::read_dir(folder(claude_home, cwd)).into_iter().flatten().flatten()
        .map(|entry| entry.path()).filter(|path| path.extension().is_some_and(|e| e == "jsonl"))
        .filter_map(|path| Some((path.metadata().ok()?.modified().ok()?, path))).collect();
    files.sort_by(|a, b| b.cmp(a));
    let search = search.to_lowercase();
    let mut out: Vec<Past> = Vec::new();
    for (changed, path) in files {
        let session = path.file_stem().unwrap_or_default().to_string_lossy().to_string();
        if busy.contains(&session) {
            continue;
        }
        // Nothing was said in it.
        let Some(first) = first_words(&path) else { continue };
        let last = last_words(&path).unwrap_or_default();
        if !first.to_lowercase().contains(&search) && !last.to_lowercase().contains(&search) {
            continue;
        }
        let mut label = clip(&first, 70);
        let same = out.iter().filter(|past| past.label == label || past.label.starts_with(&format!("{label} ("))).count();
        if same > 0 {
            label = format!("{label} ({})", same + 1);
        }
        let ago = ago(changed.elapsed().unwrap_or_default());
        let detail = if last.is_empty() || last == first { ago } else { format!("{ago} · {}", clip(&last, 70)) };
        out.push(Past { session, label, detail });
        if out.len() == SHOWN {
            break;
        }
    }
    out
}

fn first_words(path: &Path) -> Option<String> {
    let file = std::fs::File::open(path).ok()?;
    for line in BufReader::new(file.take(HEAD)).split(b'\n').map_while(Result::ok) {
        let Ok(entry) = serde_json::from_slice::<Value>(&line) else { continue };
        if entry["type"] != "user" || entry["isMeta"] == true || entry["isSidechain"] == true {
            continue;
        }
        let content = &entry["message"]["content"];
        let text = content.as_str().or_else(|| {
            content.as_array()?.iter().find(|block| block["type"] == "text")?["text"].as_str()
        });
        if let Some(text) = text.and_then(spoken) {
            return Some(text);
        }
    }
    None
}

fn last_words(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let length = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(length.saturating_sub(TAIL))).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    bytes.rsplit(|byte| *byte == b'\n').find_map(|line| {
        let entry = serde_json::from_slice::<Value>(line).ok()?;
        (entry["type"] == "last-prompt").then(|| spoken(entry["lastPrompt"].as_str()?))?
    })
}

/// What the user said, on one line; none for a command or Claude Code's
/// own words in the user's name.
fn spoken(text: &str) -> Option<String> {
    let mut text = text.trim();
    if let Some(pasted) = text.strip_prefix("<pasted_content") {
        text = pasted.split_once('>')?.1.split("</pasted_content").next()?;
    }
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    (!text.is_empty() && !["<", "/", "[Request interrupted", "Caveat:"].iter().any(|start| text.starts_with(start)))
        .then_some(text)
}

fn clip(text: &str, length: usize) -> String {
    if text.chars().count() <= length {
        return text.to_string();
    }
    text.chars().take(length - 1).collect::<String>().trim_end().to_string() + "…"
}

fn ago(since: Duration) -> String {
    let minutes = since.as_secs() / 60;
    let (count, unit) = match minutes {
        0 => return "just now".into(),
        1..=59 => (minutes, "minute"),
        60..=1439 => (minutes / 60, "hour"),
        _ => (minutes / 1440, "day"),
    };
    format!("{count} {unit}{} ago", if count == 1 { "" } else { "s" })
}

/// The conversations something has open: two processes can't share one.
/// `dir` is the asking chat's, its neighbors the other chats.
pub fn busy(claude_home: &Path, dir: &Path) -> HashSet<String> {
    let read = |path: PathBuf| serde_json::from_slice::<Value>(&std::fs::read(path).ok()?).ok();
    let running = std::fs::read_dir(claude_home.join("sessions")).into_iter().flatten().flatten()
        .map(|entry| entry.path()).filter(|path| path.extension().is_some_and(|e| e == "json"))
        .filter_map(read)
        .filter(|session| session["pid"].as_i64().is_some_and(|pid| pid > 0 && unsafe { libc::kill(pid as i32, 0) } == 0))
        .filter_map(|session| session["sessionId"].as_str().map(String::from));
    let chats = dir.parent().and_then(|parent| std::fs::read_dir(parent).ok()).into_iter().flatten().flatten()
        .filter_map(|entry| read(entry.path().join("meta.json")))
        .filter_map(|meta| meta["session"].as_str().map(String::from));
    running.chain(chats).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_asks_to_resume() {
        assert_eq!(asked("/resume"), Some(""));
        assert_eq!(asked(" /resume  the bug "), Some("the bug"));
        assert_eq!(asked("/resumed"), None);
        assert_eq!(asked("please /resume"), None);
    }

    #[test]
    fn what_was_spoken() {
        assert_eq!(spoken(" fix\n the bug ").as_deref(), Some("fix the bug"));
        assert_eq!(spoken("\n<pasted_content id=\"1\">\nan error\n</pasted_content>").as_deref(), Some("an error"));
        assert_eq!(spoken("<command-name>/clear</command-name>"), None);
        assert_eq!(clip("åäöåäö", 4), "åäö…");
        assert_eq!(ago(Duration::from_secs(7300)), "2 hours ago");
    }
}
