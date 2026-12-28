#!/usr/bin/env python3
"""A scripted Claude Code speaking stream-json, for the relay and the chat
pane (docs/claude-relay.md). What it does is picked by the message:
``permission``, ``question``, ``table``, ``tools``, ``slow`` (until interrupted), ``deaf`` (not even then), ``die``,
``suggest`` (a guess at the next message after the turn, with ``--prompt-suggestions``); anything else is said
back."""

import json
import sys
import time
import uuid

SESSION = "11111111-2222-3333-4444-555555555555"
# What `initialize` answers with, as Claude Code's does (cut down).
MODELS = [
    {"value": "default", "displayName": "Default (recommended)", "description": "Fake 9 · For everything",
     "resolvedModel": "claude-fake-9"},
    {"value": "fake", "displayName": "Fake 9", "description": "For everything", "resolvedModel": "claude-fake-9"},
    {"value": "claude-fake-8", "displayName": "Fake 8", "description": "For everything", "overflow": True},
]


def emit(**event):
    print(json.dumps(event), flush=True)


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    return json.loads(line)


def delta(text):
    emit(type="stream_event", parent_tool_use_id=None,
         event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}})


def message(role, *content):
    emit(type=role, parent_tool_use_id=None, session_id=SESSION,
         message={"role": role, "id": "msg_" + uuid.uuid4().hex, "model": "claude-fake", "content": list(content)})


def say(text):
    emit(type="stream_event", parent_tool_use_id=None, event={"type": "message_start"})
    half = len(text) // 2
    delta(text[:half])
    delta(text[half:])
    message("assistant", {"type": "text", "text": text})


def ask(name, tool_input, suggestions=()):
    """A tool call that needs the user; their answer."""
    tool_id = "toolu_" + uuid.uuid4().hex
    message("assistant", {"type": "tool_use", "id": tool_id, "name": name, "input": tool_input})
    request = uuid.uuid4().hex
    emit(type="control_request", request_id=request,
         request={"subtype": "can_use_tool", "tool_name": name, "input": tool_input, "tool_use_id": tool_id,
                  "permission_suggestions": list(suggestions)})
    while True:
        answer = read()
        if answer["type"] == "control_request":
            emit(type="control_cancel_request", request_id=request)
            interrupted(answer)
            return None
        if answer["type"] == "control_response" and answer["response"]["request_id"] == request:
            response = answer["response"]["response"]
            allowed = response["behavior"] == "allow"
            message("user", {"type": "tool_result", "tool_use_id": tool_id, "is_error": not allowed,
                             "content": "ok" if allowed else response.get("message", "denied")})
            return response


def interrupted(request):
    emit(type="control_response", response={"subtype": "success", "request_id": request["request_id"]})
    message("user", {"type": "text", "text": "[Request interrupted by user]"})


def turn(text):
    if text == "die":
        print("fake claude fell over", file=sys.stderr)
        sys.exit(3)
    if text == "deaf":
        time.sleep(60)
    if text == "permission":
        response = ask("Bash", {"command": "rm -rf build", "description": "Remove the build folder"},
                       [{"type": "setMode", "mode": "acceptEdits", "destination": "session"}])
        if response:
            say("Behavior: " + response["behavior"])
    elif text == "question":
        response = ask("AskUserQuestion", {"questions": [
            {"question": "Red or blue?", "header": "Color", "multiSelect": False,
             "options": [{"label": "Red", "description": "Like a rose"},
                         {"label": "Blue", "description": "Like the sky"}]}]})
        if response:
            say("Picked: " + json.dumps(response["updatedInput"]["answers"]))
    elif text == "table":
        say("# Files\n\nHere is a **table**:\n\n| Name | Size |\n|---|---:|\n| `a.py` | 12 |\n| bee.py | 3456 |\n\n"
            "- one\n- two with `code`\n\n```python\ndef f():\n    return 1\n```\n")
    elif text == "tools":
        for name, tool_input in [
            ("Read", {"file_path": "/p/src/parser.py"}),
            ("Edit", {"file_path": "/p/src/parser.py", "old_string": "a\nb", "new_string": "a\nc\nd"}),
            ("Write", {"file_path": "/p/src/lexer.py", "content": "one\ntwo\nthree\n"}),
            ("Bash", {"command": "pytest -q tests", "description": "Run the tests"}),
            ("Bash", {"command": "git status"}),
            ("Grep", {"pattern": "def parse"}),
            ("TodoWrite", {"todos": [{"content": "Fix it", "status": "completed"}, {"content": "Test it", "status": "pending"}]}),
        ]:
            tool_id = "toolu_" + uuid.uuid4().hex
            message("assistant", {"type": "tool_use", "id": tool_id, "name": name, "input": tool_input})
            message("user", {"type": "tool_result", "tool_use_id": tool_id, "is_error": name == "Grep", "content": "ok"})
        say("The parser takes `tabs` now, and the tests pass.")
    elif text == "slow":
        delta("Still ")
        while True:
            request = read()
            if request["type"] == "control_request" and request["request"]["subtype"] == "interrupt":
                return interrupted(request)
    else:
        say("You said: " + text)


resumed = sys.argv[sys.argv.index("--resume") + 1] if "--resume" in sys.argv else None
SESSION = resumed or SESSION
while True:
    request = read()
    if request["type"] == "control_request" and request["request"].get("mode") == "nonsense":
        emit(type="control_response", response={"subtype": "error", "request_id": request["request_id"],
                                               "error": "no mode called nonsense"})
    elif request["type"] == "control_request" and request["request"]["subtype"] == "initialize":
        emit(type="control_response", response={"subtype": "success", "request_id": request["request_id"],
                                               "response": {"commands": [], "models": MODELS}})
    elif request["type"] == "control_request":
        emit(type="control_response", response={"subtype": "success", "request_id": request["request_id"],
                                               "response": {"commands": []}})
    elif request["type"] == "user":
        emit(type="system", subtype="init", session_id=SESSION, model="claude-fake", cwd="/", permissionMode="default",
             slash_commands=["compact", "context"], tools=["Bash"] * 50)
        turn(request["message"]["content"])
        # As Claude Code 2.1 sends it after each response.
        emit(type="rate_limit_event", rate_limit_info={
            "status": "allowed", "resetsAt": 1798443000, "rateLimitType": "five_hour",
            "unifiedWindows": {"five_hour": {"utilization": 0.25, "resetsAt": 1798443000, "status": "allowed"},
                               "seven_day": {"utilization": 0.54, "resetsAt": 1798606800, "status": "allowed"}}},
             uuid=str(uuid.uuid4()), session_id=SESSION)
        emit(type="result", subtype="success", is_error=False, duration_ms=5, result="…", session_id=SESSION)
        if request["message"]["content"] == "suggest" and "--prompt-suggestions" in sys.argv:
            emit(type="prompt_suggestion", suggestion="Run the tests", uuid=str(uuid.uuid4()), session_id=SESSION)
