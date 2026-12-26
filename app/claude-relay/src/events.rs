//! What goes in a session's log, and what's only passed on.
//!
//! Every line to a viewer is `<n>\t<json>`: `n` is the event's number in the
//! log, or `-` for a transient one (streamed text, state) that isn't kept.

use serde_json::{json, Map, Value};

/// A tool result's text is cut to this in the log: the whole log is sent to
/// every viewer that attaches, a phone included.
const MAX_RESULT: usize = 32 * 1024;

pub fn relay(event: &str, fields: &[(&str, Value)]) -> Value {
    let mut out = Map::new();
    out.insert("type".into(), "relay".into());
    out.insert("event".into(), event.into());
    for (key, value) in fields {
        out.insert((*key).into(), value.clone());
    }
    Value::Object(out)
}

#[derive(Debug, PartialEq)]
pub enum Keep {
    Log,
    Transient,
    Drop,
}

/// What to do with an event from Claude.
pub fn keep(event: &Value) -> Keep {
    let subtype = event["subtype"].as_str().unwrap_or("");
    match event["type"].as_str().unwrap_or("") {
        // A subagent's own conversation: its call and result are enough.
        "assistant" | "user" if !event["parent_tool_use_id"].is_null() => Keep::Drop,
        "assistant" | "user" | "result" | "control_request" | "control_cancel_request" => Keep::Log,
        // Kept, so a screen that comes later has it too; the next turn
        // makes it old.
        "prompt_suggestion" => Keep::Log,
        "stream_event" if event["parent_tool_use_id"].is_null() => Keep::Transient,
        "system" => match subtype {
            "init" | "compact_boundary" | "local_command_output" => Keep::Log,
            "status" | "task_started" | "task_notification" | "api_retry" => Keep::Transient,
            _ => Keep::Drop,
        },
        _ => Keep::Drop,
    }
}

fn cut(text: &mut String) {
    if text.len() <= MAX_RESULT {
        return;
    }
    let mut end = MAX_RESULT;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    let left_out = text.len() - end;
    text.truncate(end);
    text.push_str(&format!("\n… {left_out} more bytes"));
}

fn slim_blocks(blocks: &mut [Value]) {
    for block in blocks {
        match block["type"].as_str().unwrap_or("") {
            "image" | "document" => *block = json!({"type": "image"}),
            "thinking" => {
                if let Some(fields) = block.as_object_mut() {
                    fields.remove("signature");
                }
            }
            "tool_result" => match &mut block["content"] {
                Value::String(text) => cut(text),
                Value::Array(parts) => slim_blocks(parts),
                _ => {}
            },
            "text" => {
                if let Value::String(text) = &mut block["text"] {
                    cut(text);
                }
            }
            _ => {}
        }
    }
}

/// The event as the log keeps it: without what no viewer shows.
pub fn slim(event: &Value) -> Value {
    let kind = event["type"].as_str().unwrap_or("");
    match kind {
        "assistant" | "user" => {
            let mut content = event["message"]["content"].clone();
            if let Value::Array(blocks) = &mut content {
                slim_blocks(blocks);
            }
            let mut message = json!({"role": event["message"]["role"], "content": content});
            for key in ["id", "model"] {
                if !event["message"][key].is_null() {
                    message[key] = event["message"][key].clone();
                }
            }
            let mut out = json!({"type": kind, "message": message});
            for key in ["timestamp", "error", "isSynthetic"] {
                if !event[key].is_null() {
                    out[key] = event[key].clone();
                }
            }
            out
        }
        "system" if event["subtype"] == "init" => {
            let mut out = json!({"type": "system", "subtype": "init"});
            for key in ["session_id", "cwd", "model", "permissionMode", "slash_commands"] {
                out[key] = event[key].clone();
            }
            // Ours (resume.rs, serve.rs): Claude has them only in its own
            // interface.
            if let Some(commands) = out["slash_commands"].as_array_mut() {
                for ours in ["resume", "rename"] {
                    if !commands.iter().any(|command| command == ours) {
                        commands.push(ours.into());
                    }
                }
            }
            out
        }
        "result" => {
            let mut out = json!({"type": "result"});
            for key in ["subtype", "is_error", "duration_ms", "errors", "total_cost_usd"] {
                if !event[key].is_null() {
                    out[key] = event[key].clone();
                }
            }
            // A failed turn's result says why; a good one repeats the text.
            if event["is_error"] == true {
                out["result"] = event["result"].clone();
            }
            out
        }
        "prompt_suggestion" => json!({"type": kind, "suggestion": event["suggestion"]}),
        _ => event.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_kept() {
        for (event, expected) in [
            (json!({"type": "assistant", "parent_tool_use_id": null}), Keep::Log),
            (json!({"type": "assistant", "parent_tool_use_id": "toolu_1"}), Keep::Drop),
            (json!({"type": "stream_event", "parent_tool_use_id": null}), Keep::Transient),
            (json!({"type": "system", "subtype": "init"}), Keep::Log),
            (json!({"type": "system", "subtype": "hook_response"}), Keep::Drop),
            (json!({"type": "rate_limit_event"}), Keep::Drop),
            (json!({"type": "prompt_suggestion", "suggestion": "Run the tests"}), Keep::Log),
        ] {
            assert_eq!(keep(&event), expected, "{event}");
        }
    }

    #[test]
    fn a_long_result_is_cut_between_characters() {
        let event = json!({"type": "user", "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "t", "content": "å".repeat(MAX_RESULT)},
            {"type": "image", "source": {"data": "AAAA"}}]}});
        let slimmed = slim(&event);
        let text = slimmed["message"]["content"][0]["content"].as_str().unwrap();
        assert!(text.len() < MAX_RESULT + 100 && text.ends_with("more bytes"));
        assert_eq!(slimmed["message"]["content"][1], json!({"type": "image"}));
    }
}
