#!/usr/bin/env python3
"""Check `tk-claude` (app/claude-relay, docs/claude-relay.md) against a
scripted Claude (tests/fixtures/fake_claude.py), under tmp/claude_relay_check.

    scripts/claude_relay_check.py             # builds the relay first
"""

import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RELAY = os.path.join(ROOT, "app/claude-relay/target/release/tk-claude")
FAKE = os.path.join(ROOT, "tests/fixtures/fake_claude.py")
WORK = os.path.join(ROOT, "tmp/claude_relay_check")
CONFIG = os.path.join(WORK, "claude")
ENVIRONMENT = {"TK_CLAUDE": FAKE, "CLAUDE_CONFIG_DIR": CONFIG}


class Viewer:
    """One `tk-claude attach`, its events in the order they came."""

    def __init__(self, session, *options, new=True, environment=ENVIRONMENT, relay=RELAY):
        create = ["--project", WORK, "--cwd", WORK] if new else []
        self.process = subprocess.Popen(
            [relay, "attach", session, *create, *options], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            env={**os.environ, **environment})
        self.lines = queue.Queue()
        self.numbers = []
        # The models the relay said last: set aside, so the checks of what
        # a replay holds needn't mention them.
        self.models = None
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.process.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def say(self, text):
        self.send(op="say", text=text)

    def send(self, **request):
        self.process.stdin.write(json.dumps(request) + "\n")
        self.process.stdin.flush()

    def next(self, timeout=5):
        while True:
            line = self.lines.get(timeout=timeout)
            if line is None:
                return None
            number, event = line.split("\t", 1)
            if number != "-":
                self.numbers.append(int(number))
            event = json.loads(event)
            if event.get("event") != "models":
                return event
            self.models = event["models"]

    def until(self, kind, name=None):
        """The events up to and including the first of `kind` (a type, or
        a relay event's name)."""
        seen = []
        while True:
            event = self.next()
            assert event is not None, f"the stream ended before {kind}: {seen}"
            seen.append(event)
            if event["type"] == kind or (event["type"] == "relay" and event["event"] == kind):
                return seen

    def nothing_more(self):
        time.sleep(0.3)
        assert self.lines.empty(), self.lines.get()

    def leave(self):
        self.process.stdin.close()
        self.process.wait(5)


def text_of(events):
    return [block["text"] for event in events if event["type"] == "assistant"
            for block in event["message"]["content"] if block["type"] == "text"]


def daemons(session):
    out = subprocess.run(["pgrep", "-f", f"tk-claude serve {session}$"], capture_output=True, text=True).stdout
    return [int(pid) for pid in out.split()]


def check_two_viewers(session):
    one = Viewer(session)
    one.until("live")
    one.say("hello")
    seen = one.until("result")
    assert text_of(seen) == ["You said: hello"], seen
    assert any(event["type"] == "stream_event" for event in seen)
    two = Viewer(session, new=False)
    replayed = two.until("live")
    assert text_of(replayed) == ["You said: hello"]
    assert not any(event["type"] == "stream_event" for event in replayed), "a finished message isn't streamed again"
    two.say("from the phone")
    assert text_of(one.until("result")) == text_of(two.until("result")) == ["You said: from the phone"]
    assert one.numbers == two.numbers == list(range(len(one.numbers)))
    assert len(daemons(session)) == 1
    # Only what's new for one that has the rest.
    late = Viewer(session, "--from", str(len(one.numbers)), new=False)
    assert [event["event"] for event in late.until("live")] == ["live"]
    late.leave()
    return one, two


def check_first_answer_wins(one, two):
    one.say("permission")
    request = one.until("control_request")[-1]
    assert two.until("control_request")[-1] == request
    given = request["request"]["input"]
    one.send(op="answer", request_id=request["request_id"], response={"behavior": "allow", "updatedInput": given})
    two.send(op="answer", request_id=request["request_id"], response={"behavior": "deny", "message": "no"})
    for viewer in (one, two):
        seen = viewer.until("result")
        assert len([event for event in seen if event.get("event") == "answered"]) == 1, seen
    said = text_of(seen)
    assert said in (["Behavior: allow"], ["Behavior: deny"]), said
    one.nothing_more()


def check_question_survives_a_viewer(session, one, two):
    one.say("question")
    two.until("control_request")
    one.until("control_request")
    late = Viewer(session, new=False)
    pending = [event for event in late.until("live") if event["type"] == "control_request"][-1]
    question = pending["request"]["input"]
    late.send(op="answer", request_id=pending["request_id"], response={
        "behavior": "allow", "updatedInput": {**question, "answers": {"Red or blue?": "Blue"}}})
    assert text_of(late.until("result")) == ['Picked: {"Red or blue?": "Blue"}']
    late.leave()
    one.until("result"), two.until("result")


def check_interrupt(session, one, two):
    one.say("slow")
    one.until("stream_event")
    two.until("stream_event")
    late = Viewer(session, new=False)
    streamed = [event for event in late.until("live") if event["type"] == "stream_event"]
    assert streamed[-1]["event"]["delta"]["text"] == "Still ", "joining mid-message shows its start"
    late.leave()
    two.send(op="interrupt")
    one.until("result"), two.until("result")
    one.say("permission")
    request = one.until("control_request")[-1]
    one.send(op="interrupt")
    seen = one.until("result")
    assert any(event["type"] == "control_cancel_request" for event in seen)
    one.send(op="answer", request_id=request["request_id"], response={"behavior": "allow", "updatedInput": {}})
    one.nothing_more()
    two.until("result")


def check_deaf(session, one, two):
    """A Claude that doesn't answer an interrupt is ended, once, and the
    next message gets another."""
    one.say("deaf")
    one.until("system")
    one.send(op="interrupt")
    one.send(op="interrupt")
    started = time.time()
    ended = one.next(timeout=10)
    assert ended["event"] == "ended" and 4 < time.time() - started < 8, ended
    assert "didn't answer" in ended["message"], ended
    one.say("hello again")
    assert text_of(one.until("result")) == ["You said: hello again"]
    two.until("ended"), two.until("result")


def check_shells():
    """Started from the user's login shell, Claude gets every argument:
    fish takes options after its command for its own."""
    home = os.path.join(WORK, "home")
    programs = os.path.join(home, "bin")
    os.makedirs(programs)
    os.makedirs(os.path.join(home, ".config/fish"))
    os.symlink(FAKE, os.path.join(programs, "claude"))
    with open(os.path.join(home, ".config/fish/config.fish"), "w") as f:
        f.write(f"set -gx PATH {programs} $PATH\n")
    for name in (".profile", ".bash_profile", ".zprofile"):
        with open(os.path.join(home, name), "w") as f:
            f.write(f"export PATH={programs}:$PATH\n")
    for name in ("sh", "bash", "zsh", "fish"):
        shell = shutil.which(name)
        if not shell:
            print(f"claude relay: no {name} here, not checked")
            continue
        session = os.path.join(WORK, "shell-" + name)
        environment = {"TK_CLAUDE": "", "CLAUDE_CONFIG_DIR": CONFIG, "HOME": home, "ZDOTDIR": home, "SHELL": shell}
        viewer = Viewer(session, "--resume", "aaaaaaaa-0000-0000-0000-000000000001", environment=environment)
        viewer.until("live")
        viewer.say("hi")
        assert text_of(viewer.until("result")) == ["You said: hi"], name
        claude = subprocess.run(["pgrep", "-P", str(daemons(session)[0])], capture_output=True, text=True).stdout
        command = subprocess.run(["ps", "-ww", "-o", "command=", "-p", claude.strip()],
                                 capture_output=True, text=True).stdout
        assert command.strip().endswith(
            "-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --prompt-suggestions"
            " --permission-prompt-tool stdio --resume aaaaaaaa-0000-0000-0000-000000000001"), (name, command)
        check_stop(session, viewer)


def check_mode(one, two):
    one.send(op="mode", mode="plan")
    assert two.until("mode")[-1]["mode"] == "plan"
    one.until("mode")
    one.send(op="mode", mode="nonsense")
    assert "nonsense" in two.until("refused")[-1]["message"]
    one.until("refused")


def check_claude_dies(one, two):
    one.say("die")
    ended = one.until("ended")[-1]
    assert ended["status"] == 3 and "fell over" in ended["message"], ended
    one.say("again")
    assert text_of(one.until("result")) == ["You said: again"]
    two.until("ended"), two.until("result")


def check_daemon_killed(session, one, two):
    count = len(one.numbers)
    [pid] = daemons(session)
    os.kill(pid, signal.SIGKILL)
    for viewer in (one, two):
        while viewer.next() is not None:
            pass
    back = Viewer(session, "--from", str(count), new=False)
    seen = back.until("live")
    assert [event["event"] for event in seen] == ["ended", "live"], seen
    assert back.numbers == [count]
    back.say("still there?")
    assert text_of(back.until("result")) == ["You said: still there?"]
    # SIGKILL to the daemon closed Claude's stdin, so the first one left too.
    return back


def check_stop(session, viewer):
    viewer.send(op="stop")
    while viewer.next() is not None:
        pass
    time.sleep(0.2)
    assert not os.path.exists(session) and not daemons(session)


def check_resume_reads_the_transcript():
    session_id = "aaaaaaaa-0000-0000-0000-000000000001"
    folder = os.path.join(CONFIG, "projects", "-somewhere")
    os.makedirs(folder)
    entries = [
        {"type": "user", "message": {"role": "user", "content": "before compaction"}},
        {"type": "system", "subtype": "compact_boundary"},
        {"type": "user", "isMeta": True, "message": {"role": "user", "content": "meta"}},
        {"type": "user", "message": {"role": "user", "content": "earlier"}},
        {"type": "assistant", "isSidechain": True, "message": {"role": "assistant", "content": []}},
        {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "answer"}]}},
    ]
    with open(os.path.join(folder, session_id + ".jsonl"), "w") as f:
        f.writelines(json.dumps(entry) + "\n" for entry in entries)
        f.write('{"type": "assistant", "mess')
    session = os.path.join(WORK, "resumed")
    viewer = Viewer(session, "--resume", session_id)
    seen = viewer.until("live")
    assert [event["type"] for event in seen] == ["system", "user", "assistant", "relay"], seen
    viewer.say("more")
    init = [event for event in viewer.until("result") if event.get("subtype") == "init"][0]
    assert init["session_id"] == session_id and "tools" not in init
    check_stop(session, viewer)


def check_resume_command():
    """`/resume` asks, searches, and swaps the conversation; what's open
    elsewhere isn't offered."""
    cwd = os.path.join(WORK, "a project")
    os.makedirs(cwd)
    folder = os.path.join(CONFIG, "projects", "".join(c if c.isascii() and c.isalnum() else "-" for c in os.path.realpath(cwd)))
    os.makedirs(folder)
    sessions = {
        "old": ["fix the parser", "and the lexer"], "new": ["fix the parser", "thanks"], "open": ["in a terminal"],
        "empty": ["<command-name>/clear</command-name>"],
    }
    ids = {}
    for index, (name, said) in enumerate(sessions.items()):
        ids[name] = f"bbbbbbbb-0000-0000-0000-{index:012}"
        path = os.path.join(folder, ids[name] + ".jsonl")
        with open(path, "w") as f:
            for text in said:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
            f.write(json.dumps({"type": "last-prompt", "lastPrompt": said[-1]}) + "\n")
        os.utime(path, (time.time() - 7300 + index * 3600,) * 2)
    os.makedirs(os.path.join(CONFIG, "sessions"), exist_ok=True)
    with open(os.path.join(CONFIG, "sessions", "1.json"), "w") as f:
        json.dump({"pid": os.getpid(), "sessionId": ids["open"]}, f)

    session = os.path.join(WORK, "resuming")
    viewer = Viewer(session, "--cwd", cwd)
    viewer.until("live")
    viewer.say("before")
    viewer.until("result")

    def asked():
        request = viewer.until("control_request")[-1]
        [question] = request["request"]["input"]["questions"]
        return request, question["question"], [option["label"] for option in question["options"]]

    def answer(request, question, label):
        viewer.send(op="answer", request_id=request["request_id"],
                    response={"behavior": "allow", "updatedInput": {"answers": {question: label}}})

    stay = "Stay in this conversation"
    viewer.say("/resume")
    request, question, labels = asked()
    assert labels == ["fix the parser", "fix the parser (2)", stay], labels
    details = [option["description"] for option in request["request"]["input"]["questions"][0]["options"]]
    assert details == ["1 hour ago · thanks", "2 hours ago · and the lexer", ""], details
    answer(request, question, "Lexer")
    viewer.until("control_cancel_request")
    request, question, labels = asked()
    assert labels == ["fix the parser", stay], labels
    answer(request, question, stay)
    viewer.until("control_cancel_request")
    viewer.say("/resume nonsense")
    assert "nonsense" in asked()[1]
    viewer.send(op="interrupt")
    viewer.until("control_cancel_request")
    viewer.nothing_more()

    # In the middle of a turn: that Claude goes, and its words with it.
    viewer.say("slow")
    viewer.until("stream_event")
    viewer.say("/resume lexer")
    request, question, labels = asked()
    answer(request, question, labels[0])
    viewer.until("resumed")
    assert [viewer.next()["message"]["content"] for _ in range(2)] == sessions["old"]
    viewer.nothing_more()
    viewer.say("go on")
    seen = viewer.until("result")
    [init] = [event for event in seen if event.get("subtype") == "init"]
    assert init["session_id"] == ids["old"] and {"resume", "rename"} <= set(init["slash_commands"]), init
    assert text_of(seen) == ["You said: go on"]
    check_stop(session, viewer)


def check_rename():
    """A name, by request or `/rename`, is in the log for every viewer and
    in `meta.json`; Claude never hears of it, and "" takes it away."""
    session = os.path.join(WORK, "renamed")
    one = Viewer(session)
    one.until("live")
    one.send(op="rename", title="  the   parser ")
    assert one.until("renamed")[-1]["title"] == "the parser"
    two = Viewer(session, new=False)
    assert [event.get("title") for event in two.until("live") if event.get("event") == "renamed"] == ["the parser"]
    two.say("/rename lexer work")
    assert two.until("took")[-1]["text"] == "/rename lexer work"
    assert one.until("renamed")[-1]["title"] == "lexer work"
    with open(os.path.join(session, "meta.json")) as f:
        assert json.load(f)["title"] == "lexer work"
    one.send(op="rename", title="lexer work")
    one.say("/rename")
    assert one.until("renamed")[-1]["title"] == ""
    with open(os.path.join(session, "meta.json")) as f:
        assert "title" not in json.load(f)
    one.nothing_more()
    two.leave()
    check_stop(session, one)


def check_follows_an_update():
    """A daemon whose program was replaced (the app updated) becomes the new
    one, but only between turns: the viewers are cut off, and the
    conversation goes on in the new one."""
    program = os.path.join(WORK, "bin", "tk-claude")
    os.makedirs(os.path.dirname(program))

    def install():
        # As the app's build does: a new file, not the old one rewritten.
        shutil.copy(RELAY, program + ".new")
        os.rename(program + ".new", program)

    def cut_off(viewer, within):
        deadline = time.time() + within
        while time.time() < deadline:
            try:
                if viewer.next(timeout=max(0.1, deadline - time.time())) is None:
                    return True
            except queue.Empty:
                return False
        return False

    install()
    session = os.path.join(WORK, "updated")
    viewer = Viewer(session, relay=program)
    viewer.until("live")
    [pid] = daemons(session)
    viewer.say("slow")
    viewer.until("stream_event")
    install()
    assert not cut_off(viewer, 7), "restarted in the middle of a turn"
    viewer.send(op="interrupt")
    viewer.until("result")
    assert cut_off(viewer, 8), "never followed the update"
    viewer = Viewer(session, new=False, relay=program)
    seen = viewer.until("live")
    assert any(event.get("event") == "ended" and event.get("restarted") for event in seen), seen
    assert daemons(session) == [pid], "the same process, running the new program"
    viewer.say("still here")
    assert text_of(viewer.until("result")) == ["You said: still here"]
    check_stop(session, viewer)


def check_models():
    """The models Claude's `initialize` offers go to the viewers and into a
    file every session shares, so one whose Claude hasn't started has them."""
    cache = os.path.join(WORK, "models.json")
    if os.path.exists(cache):
        os.remove(cache)
    session = os.path.join(WORK, "models")
    viewer = Viewer(session)
    viewer.until("live")
    deadline = time.time() + 5
    while viewer.models is None and time.time() < deadline:
        try:
            viewer.next(timeout=0.2)
        except queue.Empty:
            pass
    models = viewer.models
    assert models, "no models"
    assert [model["value"] for model in models] == ["default", "fake", "claude-fake-8"], models
    assert models[0] == {"value": "default", "name": "Default (recommended)",
                         "description": "Fake 9 · For everything", "more": False, "resolved": "claude-fake-9"}, models[0]
    assert models[2]["more"] is True
    with open(cache) as f:
        assert json.load(f) == models
    # Another session, whose Claude hasn't started: from the file.
    other = os.path.join(WORK, "models-later")
    os.makedirs(other)
    with open(os.path.join(other, "meta.json"), "w") as f:
        json.dump({"project": WORK, "cwd": WORK, "session": "", "prompt": "x"}, f)
    with open(os.path.join(other, "log.jsonl"), "w") as f:
        f.write(json.dumps({"type": "relay", "event": "said", "text": "x"}) + "\n")
    later = Viewer(other, new=False)
    later.until("live")
    assert later.models == models, later.models
    later.leave()
    check_stop(session, viewer)
    subprocess.run([RELAY, "stop", other], check=True)


def check_limits():
    """The plan's limits from a `rate_limit_event` go into a file every
    session shares, for the phone (`stats`), and not into the log."""
    cache = os.path.join(WORK, "limits.json")
    if os.path.exists(cache):
        os.remove(cache)
    session = os.path.join(WORK, "limits")
    viewer = Viewer(session)
    viewer.until("live")
    viewer.say("hello")
    events = viewer.until("result")
    assert not [event for event in events if event["type"] == "rate_limit_event"], events
    with open(cache) as f:
        kept = json.load(f)
    assert abs(kept["at"] - time.time()) < 60, kept
    assert kept["limits"] == [
        {"kind": "five_hour", "utilization": 0.25, "resets_at": 1798443000, "status": "allowed"},
        {"kind": "seven_day", "utilization": 0.54, "resets_at": 1798606800, "status": "allowed"},
    ], kept
    check_stop(session, viewer)


def check_stop_command():
    session = os.path.join(WORK, "stopped")
    for kill_first in (False, True):
        viewer = Viewer(session)
        viewer.until("live")
        if kill_first:
            os.kill(daemons(session)[0], signal.SIGKILL)
        subprocess.run([RELAY, "stop", session], check=True)
        while viewer.next() is not None:
            pass
        time.sleep(0.3)
        assert not os.path.exists(session), os.listdir(session)


def check_join():
    """What a phone does: look at a session that's running, start nothing."""
    def join(session):
        return subprocess.run([RELAY, "join", session, "--from", "0"], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True).stdout

    session = os.path.join(WORK, "joined")
    assert "no such session" in join(session)
    assert not os.path.exists(session)
    viewer = Viewer(session)
    viewer.until("live")
    viewer.say("hi")
    viewer.until("result")
    process = subprocess.Popen([RELAY, "join", session], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    process.stdin.write(json.dumps({"op": "say", "text": "from a phone"}) + "\n")
    process.stdin.flush()
    assert text_of(viewer.until("result")) == ["You said: from a phone"]
    process.kill()
    process.wait()
    os.kill(daemons(session)[0], signal.SIGKILL)
    while daemons(session):
        time.sleep(0.02)
    assert "not running" in join(session)
    assert not daemons(session)
    subprocess.run([RELAY, "stop", session], check=True)


def check_orphan():
    session = os.path.join(WORK, "orphan")
    Viewer(session).until("live")
    assert daemons(session)
    shutil.rmtree(session)
    deadline = time.time() + 12
    while daemons(session):
        assert time.time() < deadline, "still running without its directory"
        time.sleep(0.1)


def check_many_at_once():
    """Viewers racing to start a session end up on one daemon."""
    session = os.path.join(WORK, "race")
    viewers = [Viewer(session) for _ in range(6)]
    for viewer in viewers:
        viewer.until("live")
    assert len(daemons(session)) == 1, daemons(session)
    viewers[0].say("hi")
    for viewer in viewers:
        assert text_of(viewer.until("result")) == ["You said: hi"]
    check_stop(session, viewers[0])


def main():
    subprocess.run(["cargo", "build", "--release", "-q"], cwd=os.path.join(ROOT, "app/claude-relay"), check=True)
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)
    session = os.path.join(WORK, "s")
    try:
        one, two = check_two_viewers(session)
        check_first_answer_wins(one, two)
        check_question_survives_a_viewer(session, one, two)
        check_interrupt(session, one, two)
        check_deaf(session, one, two)
        check_mode(one, two)
        check_claude_dies(one, two)
        check_stop(session, check_daemon_killed(session, one, two))
        check_resume_reads_the_transcript()
        check_shells()
        check_resume_command()
        check_many_at_once()
        check_rename()
        check_follows_an_update()
        check_models()
        check_limits()
        check_stop_command()
        check_join()
        check_orphan()
    finally:
        subprocess.run(["pkill", "-f", f"tk-claude (serve|attach|join) {WORK}/"])
    print("claude relay: ok")


if __name__ == "__main__":
    sys.exit(main())
