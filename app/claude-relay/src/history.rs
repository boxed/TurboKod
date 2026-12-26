//! A resumed session's earlier conversation, from Claude Code's transcript:
//! a resumed process doesn't say it again.

use crate::events;
use serde_json::Value;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

pub fn transcript(claude_home: &Path, session: &str) -> Option<PathBuf> {
    // The session names a file: nothing that could be a path.
    if session.is_empty() || !session.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
        return None;
    }
    let file = format!("{session}.jsonl");
    std::fs::read_dir(claude_home.join("projects")).ok()?.flatten()
        .map(|project| project.path().join(&file)).find(|path| path.is_file())
}

/// The transcript's messages as log events, from the last compaction on:
/// what's before it isn't in Claude's context either.
pub fn read(path: &Path) -> Vec<Value> {
    let Ok(file) = std::fs::File::open(path) else { return Vec::new() };
    let mut out = Vec::new();
    for line in BufReader::new(file).split(b'\n').map_while(Result::ok) {
        let Ok(entry) = serde_json::from_slice::<Value>(&line) else { continue };
        if entry["isSidechain"] == true || entry["isMeta"] == true {
            continue;
        }
        match entry["type"].as_str().unwrap_or("") {
            "system" if entry["subtype"] == "compact_boundary" => {
                out = vec![serde_json::json!({"type": "system", "subtype": "compact_boundary"})];
            }
            "assistant" | "user" if entry["isCompactSummary"] != true => out.push(events::slim(&entry)),
            _ => {}
        }
    }
    out
}
