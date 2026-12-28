"""The Claude chat pane: the conversation model, how it's drawn, and a
``Desktop`` on a real relay with a scripted Claude behind it
(``tests/fixtures/fake_claude.py``)."""

from std.collections.list import List
from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.canvas import Canvas, HOST_CHAT, HOST_IMAGE
from turbokod.claude_session import (
    ClaudeItemKind, claude_project_sessions, tmux_claude_session,
)
from turbokod.claude_view import ClaudeView
from turbokod.desktop import Desktop, TERMINAL_CHAT, WINDOW_CLOSE
from turbokod.events import (
    Event, KEY_ENTER, KEY_ESC, KEY_TAB, KEY_UP, MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT,
)
from turbokod.file_io import join_path, make_dir, read_file, stat_file, write_file
from turbokod.geometry import Point, Rect
from turbokod.highlight import GrammarRegistry
from turbokod.json import json_get_string, parse_json
from turbokod.posix import getenv_value, monotonic_ms, realpath, setenv_value
from turbokod.tmux_session import tmux_available
from turbokod.terminal_pane import TERMINAL_PANE_FROM_CHAT, TERMINAL_PANE_TO_CHAT
from turbokod.window import EDGE_RIGHT

from support import _SCREEN, _canvas_row, _key, _temp_path, _test_home, setup_test_env


comptime _LEFT = 3
comptime _TOP = 5


def _hear(mut view: ClaudeView, *events: StaticString) raises:
    for event in events:
        view.session.heard(parse_json(String(event)))


def _screen(mut view: ClaudeView, width: Int = 70, height: Int = 24) -> List[String]:
    """What the view paints, a string per row. Not in the corner of the
    screen: a view that draws from (0, 0) shows nothing."""
    var registry = GrammarRegistry()
    var canvas = Canvas(width + _LEFT, height + _TOP)
    view.paint(canvas, Rect(_LEFT, _TOP, _LEFT + width, _TOP + height), True, registry)
    registry.release()
    var out = List[String]()
    for y in range(height):
        out.append(String(_canvas_row(canvas, _TOP + y, _LEFT, _LEFT + width).rstrip()))
    return out^


def _row_with(rows: List[String], text: String) -> Int:
    for row_index in range(len(rows)):
        if text in rows[row_index]:
            return row_index
    return -1


def _type(mut view: ClaudeView, text: String) raises:
    for character in text.codepoints():
        _ = view.handle_key(_key(UInt32(Int(character))))


def _click(mut view: ClaudeView, x: Int, y: Int):
    var at = Point(_LEFT + x, _TOP + y)
    _ = view.handle_mouse(Event.mouse_event(at, MOUSE_BUTTON_LEFT, True))
    _ = view.handle_mouse(Event.mouse_event(at, MOUSE_BUTTON_LEFT, False))


comptime _BASH = '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls -l","description":"List"}}]}}'
comptime _BASH_RESULT = '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"one.txt\\ntwo.txt"}]}}'
comptime _BASH_PROMPT = '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"t1","input":{"command":"ls -l"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"ls:*"}],"destination":"localSettings"}]}}'
comptime _LIVE = '{"type":"relay","event":"live","next":5}'


def test_transcript_and_opening_a_tool() raises:
    var view = ClaudeView()
    _hear(
        view, '{"type":"relay","event":"said","text":"What is here?"}', _BASH, _BASH_RESULT,
        '{"type":"assistant","message":{"content":[{"type":"text","text":"Two **files**."}]}}',
        '{"type":"result","subtype":"success","is_error":false}', _LIVE,
    )
    var rows = _screen(view)
    assert_equal(rows[0], "> What is here?")
    assert_equal(rows[2], "► Bash ls -l")
    assert_equal(rows[4], "Two files.")
    assert_equal(_row_with(rows, "two.txt"), -1)
    assert_equal(view.session.task_claude().name(), "idle")
    _click(view, 3, 2)
    rows = _screen(view)
    assert_equal(rows[2], "▼ Bash ls -l")
    assert_equal(rows[3], "  $ ls -l")
    assert_equal(rows[5], "  two.txt")
    assert_equal(rows[7], "Two files.")
    _click(view, 3, 2)
    assert_equal(_screen(view)[4], "Two files.")


def test_streamed_text_is_replaced_by_the_message() raises:
    var view = ClaudeView()
    _hear(
        view, _LIVE, '{"type":"stream_event","event":{"type":"message_start"}}',
        '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Half a"}}}',
    )
    var rows = _screen(view)
    assert_true(_row_with(rows, "Half a") >= 0)
    assert_true(_row_with(rows, "Working…") >= 0)
    assert_equal(view.session.task_claude().name(), "working")
    _hear(
        view,
        '{"type":"assistant","message":{"content":[{"type":"text","text":"Half a sentence."}]}}',
    )
    rows = _screen(view)
    assert_equal(rows[0], "Half a sentence.")
    assert_equal(_row_with(rows, "Half a"), 0)
    assert_equal(rows[1], "")


def test_permission_choices() raises:
    var view = ClaudeView()
    _hear(view, _LIVE, _BASH, _BASH_PROMPT)
    var rows = _screen(view)
    # What it wants to run is shown open.
    assert_equal(rows[0], "▼ Bash ls -l …")
    var at = _row_with(rows, "Claude wants to use Bash: ls -l")
    assert_true(at > 0)
    assert_equal(rows[at + 1], "1. Allow")
    assert_equal(rows[at + 2], "2. Always allow Bash(ls:*) in this project")
    assert_true(rows[at + 3].startswith("3. Deny"))
    assert_equal(view.session.task_claude().name(), "blocked")
    assert_equal(view.session.attention_events, 1)
    # A key meant for the message box a moment ago answers nothing.
    _ = view.handle_key(_key(KEY_ENTER))
    assert_equal(len(view.session.stream.process._pending_write), 0)
    # Answered on another screen.
    _hear(view, '{"type":"relay","event":"answered","request_id":"r1","behavior":"allow"}')
    assert_equal(_row_with(_screen(view), "Claude wants"), -1)


def test_replay_does_not_ping() raises:
    var view = ClaudeView()
    _hear(view, _BASH, _BASH_PROMPT, '{"type":"result","subtype":"success"}', _LIVE)
    assert_equal(view.session.attention_events, 0)
    assert_equal(_screen(view)[0], "► Bash ls -l (stopped)")


def test_draft_lines_completion_and_recall() raises:
    var view = ClaudeView()
    _hear(
        view,
        '{"type":"system","subtype":"init","session_id":"a","model":"claude-opus-9","permissionMode":"plan","slash_commands":["compact","context"]}',
        '{"type":"relay","event":"said","text":"first"}', '{"type":"result"}', _LIVE,
    )
    _type(view, String("/comp"))
    var rows = _screen(view)
    assert_equal(rows[len(rows) - 2], "> /comp")
    assert_equal(rows[len(rows) - 3], "  /compact")
    assert_true(rows[len(rows) - 1].startswith("opus-9 · plan"))
    _ = view.handle_key(_key(KEY_TAB))
    assert_equal(view.draft.text(), "/compact ")
    _ = view.handle_key(_key(KEY_ENTER, MOD_SHIFT))
    _type(view, String("x"))
    assert_equal(view.draft.text(), "/compact \nx")
    view.draft.clear()
    _ = view.handle_key(_key(KEY_UP))
    assert_equal(view.draft.text(), "first")


def test_a_suggestion_waits_in_the_box() raises:
    """Claude's guess at the next message is shown dimmed in the empty
    box, Tab takes it, and the next turn makes it old."""
    var view = ClaudeView()
    _hear(
        view, '{"type":"relay","event":"said","text":"fix it"}', '{"type":"result"}',
        '{"type":"prompt_suggestion","suggestion":"Run the tests"}', _LIVE,
    )
    var rows = _screen(view)
    assert_equal(rows[len(rows) - 2], "> Run the tests")
    assert_true(rows[len(rows) - 1].endswith("Tab: take the suggestion"))
    _type(view, String("n"))
    assert_equal(_screen(view)[len(rows) - 2], "> n")
    view.draft.clear()
    _ = view.handle_key(_key(KEY_TAB))
    assert_equal(view.draft.text(), "Run the tests")
    view.draft.clear()
    _hear(view, '{"type":"relay","event":"said","text":"something else"}')
    assert_equal(view.session.suggestion, "")
    assert_equal(_screen(view)[len(rows) - 2], ">")


def test_a_name_is_the_title() raises:
    """``renamed`` names the chat over its first message; "" takes the
    name away."""
    var view = ClaudeView()
    _hear(view, '{"type":"relay","event":"said","text":"fix the parser"}')
    assert_equal(view.session.title(), "fix the parser")
    _hear(view, '{"type":"relay","event":"renamed","title":"Parser work"}')
    assert_equal(view.session.title(), "Parser work")
    _hear(view, '{"type":"relay","event":"renamed","title":""}')
    assert_equal(view.session.title(), "fix the parser")


def test_the_model_picker_offers_what_claude_offers() raises:
    """The models come from Claude (its ``initialize``, through the relay),
    not a list of ours: the newer ones by name and description, the older
    ones left out."""
    var view = ClaudeView()
    view.pick_model()
    assert_equal(len(view._choices), 1)
    view._stop_picking()
    _hear(
        view,
        '{"type":"relay","event":"models","models":[{"value":"default","name":"Default (recommended)","description":"Opus 9","more":false},{"value":"fable","name":"Fable 9","description":"For your toughest challenges","more":false},{"value":"claude-fable-8","name":"Fable 8","description":"","more":true}]}',
        _LIVE,
    )
    view.pick_model()
    assert_equal(len(view._choices), 2)
    var rows = _screen(view)
    assert_true(_row_with(rows, "Fable 9") >= 0)
    assert_true(_row_with(rows, "For your toughest challenges") >= 0)
    assert_equal(_row_with(rows, "Fable 8"), -1)
    assert_equal(view._choices[1].value, "fable")


def test_clear_starts_over() raises:
    var view = ClaudeView()
    _hear(
        view, '{"type":"system","subtype":"init","session_id":"a"}',
        '{"type":"relay","event":"said","text":"old"}', '{"type":"result"}', _LIVE,
    )
    assert_equal(_screen(view)[0], "> old")
    _hear(view, '{"type":"system","subtype":"init","session_id":"b"}')
    var rows = _screen(view)
    assert_equal(rows[0], "New conversation")
    assert_equal(rows[1], "")


def test_resume_shows_the_other_conversation() raises:
    var view = ClaudeView()
    _hear(
        view, '{"type":"system","subtype":"init","session_id":"a"}',
        '{"type":"relay","event":"said","text":"old"}', _LIVE,
        '{"type":"relay","event":"resumed","session":"b"}',
        '{"type":"user","message":{"role":"user","content":"earlier"}}',
        '{"type":"system","subtype":"init","session_id":"b"}',
    )
    assert_false(view.session.busy)
    var rows = _screen(view)
    assert_equal(rows[0], "> earlier")
    assert_equal(_row_with(rows, "old"), -1)
    assert_equal(_row_with(rows, "New conversation"), -1)


def test_links_and_long_transcripts() raises:
    var view = ClaudeView()
    for number in range(700):
        view.session.heard(parse_json(
            String('{"type":"relay","event":"said","text":"message ') + String(number) + '"}',
        ))
    _hear(
        view,
        '{"type":"assistant","message":{"content":[{"type":"text","text":"See [this](src/a.py:12)."}]}}',
    )
    var rows = _screen(view)
    var row = _row_with(rows, "See this.")
    _click(view, 5, row)
    var link = view.link_click.take_file()
    assert_equal(link[0], "src/a.py")
    assert_equal(link[1], 12)
    view._log.scroll_to_top_row(0)
    rows = _screen(view)
    assert_true(rows[0].startswith("▲ Earlier messages (401)"))
    _click(view, 3, 0)
    view._log.scroll_to_top_row(0)
    assert_true(_screen(view)[0].startswith("▲ Earlier messages (101)"))


def test_pictures_the_host_draws() raises:
    """A ``Read`` of an image and an image a message links to get room in
    the transcript and a ``HOST_IMAGE`` each, clipped when scrolled half
    out of view — in the native app. A terminal shows the text alone."""
    var dir = _temp_path(String("_chat_pictures"))
    make_dir(dir)
    var shot = join_path(dir, String("shot.png"))
    _ = write_file(shot, String("\x89PNG"))
    _ = write_file(join_path(dir, String("b.png")), String("\x89PNG"))
    var view = ClaudeView()
    view.session.project = dir
    view.session.heard(parse_json(
        String('{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t9","name":"Read","input":{"file_path":"')
        + shot + '"}}]}}',
    ))
    _hear(
        view,
        '{"type":"assistant","message":{"content":[{"type":"text","text":"Here: ![b](b.png), [gone](gone.png), [b again](b.png)."}]}}',
    )

    def paint(mut view: ClaudeView, images: Bool, height: Int) -> Canvas:
        var registry = GrammarRegistry()
        var canvas = Canvas(70 + _LEFT, height + _TOP)
        canvas.host_draws_images = images
        view.paint(canvas, Rect(_LEFT, _TOP, _LEFT + 70, _TOP + height), True, registry)
        registry.release()
        return canvas^

    var plain = paint(view, False, 40)
    assert_equal(len(plain.host_items), 0)
    var canvas = paint(view, True, 40)
    var labels = List[String]()
    for ref item in canvas.host_items:
        if item.kind == HOST_IMAGE:
            labels.append(item.label)
            assert_equal(item.h, 8 * 1000)
            assert_equal(item.knob_b - item.knob_a, 8 * 1000)
    assert_equal(len(labels), 2)
    assert_equal(labels[0], shot)
    assert_equal(labels[1], join_path(dir, String("b.png")))
    # A click on the first picture opens it.
    var first_top = -1
    for ref item in canvas.host_items:
        if item.kind == HOST_IMAGE and first_top < 0:
            first_top = item.y // 1000 - _TOP
    _click(view, 4, first_top + 3)
    assert_equal(view.link_click.take_file()[0], shot)
    # Scrolled so the first picture is half off the top: the part shown,
    # and where the whole one is.
    _ = paint(view, True, 12)
    view._log.scroll_to_top_row(first_top + 3)
    canvas = paint(view, True, 12)
    var clipped = False
    for ref item in canvas.host_items:
        if item.kind == HOST_IMAGE and item.label == shot:
            clipped = True
            assert_equal(item.y, _TOP * 1000)
            assert_equal(item.knob_a, (_TOP - 3) * 1000)
            assert_equal(item.knob_b, (_TOP + 5) * 1000)
            assert_true(item.h <= 5 * 1000)
    assert_true(clipped)


def test_terminal_session_lookup() raises:
    var dir = _test_home() + "/.claude"
    make_dir(dir)
    make_dir(dir + "/sessions")
    _ = write_file(
        dir + "/sessions/1.json",
        String('{"sessionId":"abc","tmux":"proj-claude:@3.%3","status":"idle"}'),
    )
    var found = tmux_claude_session(String("proj-claude"))
    assert_equal(found[0], "abc")
    assert_equal(found[1], "idle")
    assert_equal(tmux_claude_session(String("proj"))[0], "")


# --- with a relay ----------------------------------------------------------


def _project() raises -> String:
    var fake = realpath(String("tests/fixtures/fake_claude.py"))
    _ = setenv_value(String("TK_CLAUDE"), fake)
    var project = _temp_path(String("_chat"))
    make_dir(project)
    make_dir(join_path(project, String(".git")))
    return realpath(project)


def _wait_for(mut desktop: Desktop, text: String) raises:
    """Tick until the last pane shows ``text``."""
    var deadline = monotonic_ms() + 5000
    var rows = List[String]()
    while monotonic_ms() < deadline:
        desktop.terminal_tick()
        rows = _screen(desktop.terminal_panes[len(desktop.terminal_panes) - 1].chat)
        if _row_with(rows, text) >= 0:
            return
        _ = external_call["usleep", Int32](UInt32(5000))
    var shown = String("")
    for ref row in rows:
        shown += row + "\n"
    raise Error("never showed " + text + ":\n" + shown)


def _say(mut desktop: Desktop, text: String) raises:
    _type(desktop.terminal_panes[0].chat, text)
    _ = desktop.terminal_panes[0].chat.handle_key(_key(KEY_ENTER))


def _wait_until_gone(dir: String) raises:
    """An ended chat takes a moment to go. The tests share a project, so
    the next one would find it."""
    var deadline = monotonic_ms() + 5000
    while stat_file(dir).ok and monotonic_ms() < deadline:
        _ = external_call["usleep", Int32](UInt32(5000))
    assert_false(stat_file(dir).ok)


def _settle(mut desktop: Desktop):
    """As if the prompt had been up for a while."""
    desktop.terminal_panes[0].chat._prompt_since_ms = 0


def test_desktop_chat_end_to_end() raises:
    var project = _project()
    var desktop = Desktop()
    desktop.open_project(project)
    _ = desktop.dispatch_action(String(TERMINAL_CHAT), _SCREEN)
    assert_equal(len(desktop.terminal_panes), 1)
    _wait_for(desktop, String("Ask Claude something."))
    _say(desktop, String("hello"))
    _wait_for(desktop, String("You said: hello"))

    _say(desktop, String("permission"))
    _wait_for(desktop, String("2. Allow all edits in this session"))
    assert_equal(desktop.task_claude().name(), "blocked")
    _settle(desktop)
    _ = desktop.terminal_panes[0].handle_key(_key(UInt32(0x31)))
    _wait_for(desktop, String("Behavior: allow"))

    # Typed words are the reason for a no.
    _say(desktop, String("permission"))
    _wait_for(desktop, String("Claude wants to use Bash"))
    _settle(desktop)
    _say(desktop, String("use trash instead"))
    _wait_for(desktop, String("Behavior: deny"))
    _wait_for(desktop, String("use trash instead"))

    _say(desktop, String("question"))
    _wait_for(desktop, String("2. Blue  Like the sky"))
    _settle(desktop)
    _ = desktop.terminal_panes[0].handle_key(_key(UInt32(0x32)))
    _wait_for(desktop, String('Picked: {"Red or blue?": "Blue"}'))

    # The relay asks Claude for suggestions, and the box shows one.
    _say(desktop, String("suggest"))
    _wait_for(desktop, String("> Run the tests"))

    # [Rename] asks for a name; the relay keeps it, the header shows it.
    desktop.ask_chat_name(0)
    assert_true(desktop.prompt.active)
    desktop.prompt.input.text = String("Parser work")
    _ = desktop._on_prompt_submit()
    var named_by = monotonic_ms() + 5000
    while desktop.terminal_panes[0].chat.session.name != "Parser work":
        assert_true(monotonic_ms() < named_by)
        desktop.terminal_tick()
        _ = external_call["usleep", Int32](UInt32(5000))
    assert_true(desktop.terminal_panes[0].header_title().startswith("Parser work · "))

    _say(desktop, String("slow"))
    _wait_for(desktop, String("Still"))
    _ = desktop.terminal_panes[0].handle_key(_key(KEY_ESC))
    _wait_for(desktop, String("Interrupted"))

    # Closing the project leaves it; opening it finds it where it was.
    desktop.terminal_panes[0].dock.edge = EDGE_RIGHT
    desktop.close_project()
    assert_equal(len(desktop.terminal_panes), 0)
    assert_equal(len(claude_project_sessions(project)), 1)
    desktop.open_project(project)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_equal(desktop.terminal_panes[0].dock.edge, EDGE_RIGHT)
    _wait_for(desktop, String("Interrupted"))
    assert_true(len(desktop.terminal_panes[0].chat.session.items) > 8)

    # The close button ends it.
    var dir = desktop.terminal_panes[0].chat.session.dir
    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    assert_equal(len(desktop.terminal_panes), 0)
    _wait_until_gone(dir)
    desktop.shutdown()


def test_two_windows_share_a_chat() raises:
    var project = _project()
    var first = Desktop()
    first.open_project(project)
    _ = first.dispatch_action(String(TERMINAL_CHAT), _SCREEN)
    _say(first, String("from the first"))
    _wait_for(first, String("You said: from the first"))
    var second = Desktop()
    second.open_project(project)
    _wait_for(second, String("You said: from the first"))
    _say(second, String("from the second"))
    _wait_for(first, String("You said: from the second"))
    # Ended in one, over in the other, and not started again.
    first.terminal_panes[0].dock.request_close()
    first.terminal_tick()
    _wait_for(second, String("This conversation was ended"))
    assert_equal(second.task_claude().name(), "none")
    assert_equal(len(claude_project_sessions(project)), 0)
    first.shutdown()
    second.shutdown()


def test_chat_ended_before_a_word_stays_ended() raises:
    var project = _project()
    var first = Desktop()
    first.open_project(project)
    _ = first.dispatch_action(String(TERMINAL_CHAT), _SCREEN)
    _wait_for(first, String("Ask Claude something."))
    var second = Desktop()
    second.open_project(project)
    _wait_for(second, String("Ask Claude something."))
    first.terminal_panes[0].dock.request_close()
    first.terminal_tick()
    _wait_for(second, String("This conversation was ended"))
    assert_equal(len(claude_project_sessions(project)), 0)
    first.shutdown()
    second.shutdown()


def test_the_host_draws_a_native_chat() raises:
    """In the macOS-style and Mac OS 9 looks the pane's body is an item
    naming the session, with nothing under it, and the host's clicks in it
    focus the pane."""
    var project = _project()
    var desktop = Desktop()
    desktop.open_project(project)
    _ = desktop.dispatch_action(String(TERMINAL_CHAT), _SCREEN)
    _wait_for(desktop, String("Ask Claude something."))
    var dir = desktop.terminal_panes[0].chat.session.dir
    assert_equal(desktop.chat_pane(dir), 0)
    assert_equal(desktop.chat_pane(dir + String("0")), -1)
    desktop.terminal_panes[0].focused = False
    desktop.focus_chat(dir)
    assert_true(desktop.terminal_panes[0].focused)

    var registry = GrammarRegistry()
    var canvas = Canvas(80, 30)
    canvas.host_draws_chrome = True
    desktop.terminal_panes[0].paint(canvas, Rect(0, 10, 80, 30), registry)
    var found = 0
    for item in canvas.host_items:
        if item.kind == HOST_CHAT:
            found += 1
            assert_equal(item.label, dir)
            assert_true(item.active)
    assert_equal(found, 1)
    for y in range(12, 30):
        assert_false("Ask Claude" in _canvas_row(canvas, y, 0, 80))
    registry.release()
    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    _wait_until_gone(dir)
    desktop.shutdown()


def test_chat_to_terminal_and_back() raises:
    if not tmux_available():
        return
    var project = _project()
    # The terminal's ``claude`` must not be the real one.
    var bin = _temp_path(String("_bin"))
    make_dir(bin)
    _ = write_file(bin + "/claude", String("#!/bin/sh\necho \"$@\" > '") + project + "/ran'\nsleep 30\n")
    _ = external_call["chmod", Int32]((bin + "/claude\0").unsafe_ptr(), Int32(0o755))
    _ = setenv_value(String("PATH"), bin + ":" + getenv_value(String("PATH")))
    _ = setenv_value(String("SHELL"), String("/bin/sh"))
    var desktop = Desktop()
    desktop.open_project(project)
    _ = desktop.dispatch_action(String(TERMINAL_CHAT), _SCREEN)
    _say(desktop, String("hello"))
    _wait_for(desktop, String("You said: hello"))
    desktop.terminal_panes[0].dock.edge = EDGE_RIGHT
    var session = desktop.terminal_panes[0].chat.session.session_id
    desktop.terminal_panes[0].dock.pending_command_id = String(TERMINAL_PANE_FROM_CHAT)
    desktop.terminal_tick()
    assert_equal(len(desktop.terminal_panes), 1)
    assert_true(desktop.terminal_panes[0].is_tmux())
    assert_equal(desktop.terminal_panes[0].dock.edge, EDGE_RIGHT)
    var deadline = monotonic_ms() + 8000
    while not stat_file(project + "/ran").ok and monotonic_ms() < deadline:
        desktop.terminal_tick()
        _ = external_call["usleep", Int32](UInt32(5000))
    assert_equal(String(read_file(project + "/ran").strip()), String("--resume ") + session)

    var sessions = _test_home() + "/.claude/sessions"
    make_dir(_test_home() + "/.claude")
    make_dir(sessions)
    var tmux = desktop.terminal_panes[0].tmux_session
    for status in ["busy", "idle"]:
        _ = write_file(
            sessions + "/2.json",
            String('{"sessionId":"') + session + '","tmux":"' + tmux + ':@1.%1","status":"' + status + '"}',
        )
        desktop.terminal_panes[0].dock.pending_command_id = String(TERMINAL_PANE_TO_CHAT)
        desktop.terminal_tick()
        assert_equal(desktop.terminal_panes[0].is_chat(), status == "idle")
    assert_equal(len(desktop.terminal_panes), 1)
    assert_equal(desktop.terminal_panes[0].dock.edge, EDGE_RIGHT)
    _wait_for(desktop, String("Ask Claude something."))
    _say(desktop, String("again"))
    _wait_for(desktop, String("You said: again"))
    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    desktop.shutdown()


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
