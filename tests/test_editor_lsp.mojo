"""Editor-side language-service UI: completion, diagnostics, hover.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.colors import LIGHT_GRAY, default_attr
from turbokod.editor import Editor
from turbokod.file_io import write_file
from turbokod.lsp_dispatch import (
    CodeActionFileEdit, CompletionItem, DIAGNOSTIC_SEVERITY_ERROR,
    DIAGNOSTIC_SEVERITY_HINT, DIAGNOSTIC_SEVERITY_WARNING, Diagnostic, TextEditEntry
)
from turbokod.highlight import GrammarRegistry
from turbokod.posix import which
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_ENTER, KEY_LEFT, KEY_RIGHT, KEY_SPACE, MOD_CTRL,
    MOD_META, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE
)
from turbokod.geometry import Point, Rect
from turbokod.window import Window

from support import _VIEW, _key, _spell_with_dict, _temp_path, setup_test_env


def test_editor_meta_click_emits_definition_request() raises:
    # The native turbokod wrapper sends a custom meta bit (MOD_META) on
    # Cmd+click; the editor treats Cmd+left-click as the goto-definition
    # trigger. (Plain Alt+click adds an extra caret instead.)
    var editor = Editor(String("foo bar baz"))
    var event = Event.mouse_event(
        Point(4, 0), MOUSE_BUTTON_LEFT,
        pressed=True, motion=False, mods=MOD_META,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 5))
    var request = editor.consume_definition_request()
    assert_true(Bool(request))
    var request_value = request.value()
    assert_equal(request_value.row, 0)
    assert_equal(request_value.col, 4)
    assert_equal(request_value.word, String("bar"))
    # The cursor must NOT have moved (Cmd+click is non-mutating).
    assert_equal(editor.selections[0].col, 0)
    # And the slot is consumed: a second poll returns empty.
    var req2 = editor.consume_definition_request()
    assert_false(Bool(req2))


def test_editor_meta_click_outside_identifier_is_silent() raises:
    var editor = Editor(String("foo  bar"))
    # Click on the space between words.
    var event = Event.mouse_event(
        Point(3, 0), MOUSE_BUTTON_LEFT,
        pressed=True, motion=False, mods=MOD_META,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 5))
    var request = editor.consume_definition_request()
    assert_false(Bool(request))


def test_editor_hover_dwell_emits_request_for_word_under_mouse() raises:
    """Bare hover over an identifier stamps a hover candidate;
    ``consume_hover_request`` then returns the (row, col) at the word's
    first byte once the dwell elapses. Hovering inside the same word
    doesn't re-stamp the timer, and hovering over whitespace clears the
    candidate so no request fires."""
    var editor = Editor(String("foo bar_baz\n"))
    var view = Rect(0, 0, 40, 5)
    # Hover at column 6 (inside "bar_baz"). Bare hover: button=NONE.
    var hover_mid = Event.mouse_event(
        Point(6, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover_mid, view)
    # ``now_ms == 0`` is the test escape hatch (bypass dwell gate).
    var req_opt = editor.consume_hover_request(0)
    assert_true(req_opt.__bool__())
    var request = req_opt.value()
    assert_equal(request.row, 0)
    # Word "bar_baz" starts at byte 4.
    assert_equal(request.col, 4)
    # Calling consume again after emit: no re-fire while dwelling on
    # the same word.
    assert_true(not editor.consume_hover_request(0).__bool__())
    # Hover on whitespace — candidate clears, no request.
    var hover_space = Event.mouse_event(
        Point(3, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover_space, view)
    assert_true(not editor.consume_hover_request(0).__bool__())


def test_editor_completion_prefix_start_walks_back_through_word() raises:
    """``completion_prefix_start`` returns the col where the in-progress
    identifier begins. Used to anchor the popup so accepting an entry
    replaces what the user already typed."""
    var editor = Editor(String("foo + abcde"))
    editor.move_to(0, 9, False)  # park inside "abcde", 3 bytes in
    var s = editor.completion_prefix_start()
    assert_equal(s, 6)


def test_editor_cursor_move_inside_word_keeps_popup_alive() raises:
    """Pressing Left/Right while the cursor stays inside the anchored
    identifier must NOT close the popup — it re-stamps a request so
    the filter follows. Pressing Left past the anchor (or jumping to
    another row) closes."""
    var editor = Editor(String("foo"))
    editor.move_to(0, 3, False)  # park at end of "foo"
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foobar"), String("foobar"), 6, String(""),
        String("foobar"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 0)
    # Left arrow from col 3 → col 2 keeps cursor inside "foo".
    var event = Event.key_event(KEY_LEFT)
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    assert_true(editor.completion_popup_visible)
    # A fresh request was stamped (filter refresh).
    var request = editor.consume_completion_request()
    assert_true(Bool(request))
    # Anchored on "foo" in "x.foo": Left onto the anchor keeps it, one
    # more Left (past the anchor, onto the dot) closes it.
    var ed2 = Editor(String("x.foo"))
    ed2.move_to(0, 5, False)
    ed2.set_completions(_foobar_items(), 0, 2)
    for _ in range(3):
        _ = ed2.handle_key(Event.key_event(KEY_LEFT), Rect(0, 0, 40, 5))
    assert_equal(ed2.selections[0].col, 2)
    assert_true(ed2.completion_popup_visible)
    _ = ed2.consume_completion_request()
    _ = ed2.handle_key(Event.key_event(KEY_LEFT), Rect(0, 0, 40, 5))
    assert_equal(ed2.selections[0].col, 1)
    assert_false(ed2.completion_popup_visible)
    assert_false(Bool(ed2.consume_completion_request()))
    # Moving to another row closes it too (Right at the end of the line
    # wraps; Down would step the popup's selection instead).
    var ed3 = Editor(String("foo\nfoo"))
    ed3.move_to(0, 3, False)
    ed3.set_completions(_foobar_items(), 0, 0)
    _ = ed3.handle_key(Event.key_event(KEY_RIGHT), Rect(0, 0, 40, 5))
    assert_equal(ed3.selections[0].row, 1)
    assert_false(ed3.completion_popup_visible)
    assert_false(Bool(ed3.consume_completion_request()))


def _foobar_items() -> List[CompletionItem]:
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foobar"), String("foobar"), 6, String(""),
        String("foobar"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    return items^


def test_editor_ctrl_space_marks_request_manual() raises:
    """Ctrl+Space stamps a ``CompletionRequest`` with ``manual=True``
    so the host can distinguish a user-invoked request (an empty
    response should surface ``<no completion found>``) from the
    as-you-type auto-trigger (an empty response stays silent)."""
    var editor = Editor(String(""))
    var event = Event.key_event(KEY_SPACE, MOD_CTRL)
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var request = editor.consume_completion_request()
    assert_true(Bool(request))
    assert_true(request.value().manual)


def test_editor_autotrigger_request_is_not_manual() raises:
    """The as-you-type auto-trigger marks the request ``manual=False``
    — an empty response on this path should dismiss the popup
    silently rather than show ``<no completion found>``."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x66))  # 'f'
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var request = editor.consume_completion_request()
    assert_true(Bool(request))
    assert_false(request.value().manual)


def test_editor_autotrigger_request_debounced_until_settled() raises:
    """As-you-type completion requests are held in the slot while
    typing is still fresh. Gating ``consume_completion_request`` on a
    ``now_ms`` equal to the stamp leaves the request parked."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x66))  # 'f'
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    assert_true(Bool(editor.pending_completion_request))
    var stamp_field = editor._completion_request_stamp_ms
    var req_now = editor.consume_completion_request(stamp_field)
    assert_false(Bool(req_now))
    assert_true(Bool(editor.pending_completion_request))


def test_editor_autotrigger_request_released_after_debounce() raises:
    """Once ``_COMPLETION_DEBOUNCE_MS`` has elapsed since the last
    keystroke, the gated consume releases the parked request."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x66))  # 'f'
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var stamp_field = editor._completion_request_stamp_ms
    var request = editor.consume_completion_request(stamp_field + 1000)
    assert_true(Bool(request))
    assert_false(Bool(editor.pending_completion_request))


def test_editor_manual_completion_request_bypasses_debounce() raises:
    """Ctrl+Space is user-invoked: the user is explicitly waiting on
    results and the request must fire immediately regardless of how
    recently anything was typed."""
    var editor = Editor(String(""))
    var event = Event.key_event(KEY_SPACE, MOD_CTRL)
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var request = editor.consume_completion_request(1)
    assert_true(Bool(request))
    var unwrapped = request.value()
    assert_true(unwrapped.manual)


def test_editor_close_completion_popup_clears_pending_request() raises:
    """Dismissing the popup clears any queued pending request *and*
    latches the cancel flag so the host can tell the LSP to drop
    in-flight work. Without this a late response would re-open the
    popup the user just dismissed."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x66))  # 'f'
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    assert_true(Bool(editor.pending_completion_request))
    editor.close_completion_popup()
    assert_false(Bool(editor.pending_completion_request))
    assert_true(editor.consume_completion_cancel())
    assert_false(editor.consume_completion_cancel())


def test_editor_accept_completion_replaces_prefix() raises:
    """Accepting a completion replaces ``[anchor_col, cursor_col)``
    with the chosen ``insert_text`` and leaves the cursor at the end
    of the replacement."""
    var editor = Editor(String("foo + abc"))
    editor.move_to(0, 9, False)
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("abcdef"), String("abcdef"), 6, String(""),
        String("abcdef"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 6)
    var ok = editor.accept_completion()
    assert_true(ok)
    assert_equal(editor.buffer.line(0), String("foo + abcdef"))
    assert_equal(editor.selections[0].col, 12)
    assert_false(editor.completion_popup_visible)


def test_editor_accept_completion_overlap_widens_anchor() raises:
    """When the server returns a label-only entry (no textEdit), the
    accept logic widens the replacement span by looking for the
    longest suffix of the typed line that is a byte-exact prefix of
    ``insert_text``. The ``reviews/re`` → ``reviews/reviews__tags.html``
    case: word-boundary anchor stops after the ``/`` (col 8), but the
    overlap scan finds that the whole ``reviews/re`` matches the start
    of the insert text, so the replacement covers all 10 bytes."""
    var editor = Editor(String("reviews/re"))
    editor.move_to(0, 10, False)
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("reviews/reviews__tags.html"),
        String("reviews/reviews__tags.html"),
        17, String(""), String("reviews/reviews__tags.html"),
        False, 0, 0, 0, 0,  # no textEdit range
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 8)  # word-boundary anchor
    var ok = editor.accept_completion()
    assert_true(ok)
    assert_equal(editor.buffer.line(0), String("reviews/reviews__tags.html"))
    assert_equal(editor.selections[0].col, 26)


def test_editor_accept_completion_overlap_leaves_disjoint_text_alone() raises:
    """When the inserted text shares no prefix with what's left of the
    cursor, the overlap heuristic must not widen the replacement —
    accepting falls back to the word-boundary anchor. Otherwise typing
    ``foo`` and accepting ``bar`` would silently eat the ``foo``."""
    var editor = Editor(String("foo"))
    editor.move_to(0, 3, False)
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("bar"), String("bar"), 6, String(""), String("bar"),
        False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 0)  # word-boundary anchor at start of ``foo``
    var ok = editor.accept_completion()
    assert_true(ok)
    # The word-boundary anchor (col 0..3) still drives the replacement
    # — overlap is 0 here, so it can't widen further left, but it also
    # mustn't shrink the existing span.
    assert_equal(editor.buffer.line(0), String("bar"))


def test_editor_accept_completion_uses_text_edit_range() raises:
    """When the item carries a ``textEdit`` range, the replacement
    span comes from the server — not from ``completion_prefix_start``.
    The path-completion case: the buffer holds ``reviews/re`` and the
    server returns ``newText="reviews/reviews__tags.html"`` covering
    the whole ``reviews/re`` span. The editor's word-boundary anchor
    would stop after the ``/`` and produce
    ``reviews/reviews/reviews__tags.html``; honoring the range
    yields the correct ``reviews/reviews__tags.html``."""
    var editor = Editor(String("reviews/re"))
    editor.move_to(0, 10, False)  # cursor at end of "reviews/re"
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("reviews/reviews__tags.html"),
        String("reviews/reviews__tags.html"),
        17, String(""), String("reviews/reviews__tags.html"),
        True, 0, 0, 0, 10,  # textEdit range covers [0..10)
        List[TextEditEntry](),
    ))
    # Anchor still arrives as the editor's heuristic (col 8 — after the
    # ``/``), but the item's range should override it.
    editor.set_completions(items^, 0, 8)
    var ok = editor.accept_completion()
    assert_true(ok)
    assert_equal(editor.buffer.line(0), String("reviews/reviews__tags.html"))
    assert_equal(editor.selections[0].col, 26)
    assert_false(editor.completion_popup_visible)


def test_editor_accept_completion_applies_additional_text_edits() raises:
    """Auto-import case: pyright returns a completion for ``foo_func``
    plus an ``additionalTextEdits`` entry that inserts an
    ``import foo_func\\n`` line at the top of the file. Accepting the
    completion must do BOTH the primary insert and the import line —
    earlier the import edit was silently dropped, so the user got the
    name but no import."""
    var editor = Editor(String("\n\nfoo"))
    # Cursor lands at end of ``foo`` (row 2, col 3). Primary edit will
    # replace ``foo`` with ``foo_func``; the auxiliary edit inserts an
    # ``import foo_func\n`` line at row 0 col 0.
    editor.move_to(2, 3, False)
    var extra_edits = List[TextEditEntry]()
    extra_edits.append(TextEditEntry(0, 0, 0, 0, String("import foo_func\n")))
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foo_func"), String("foo_func"), 3, String(""),
        String("foo_func"), False, 0, 0, 0, 0,
        extra_edits^,
    ))
    editor.set_completions(items^, 2, 0)  # word-boundary anchor at start of ``foo``
    var ok = editor.accept_completion()
    assert_true(ok)
    # Buffer gained the import line, so the original row indices shift
    # down by one. ``foo_func`` lands on what was row 2 → now row 3.
    assert_equal(editor.buffer.line_count(), 4)
    assert_equal(editor.buffer.line(0), String("import foo_func"))
    assert_equal(editor.buffer.line(1), String(""))
    assert_equal(editor.buffer.line(2), String(""))
    assert_equal(editor.buffer.line(3), String("foo_func"))
    # Cursor must follow the shift — it sits at end of the inserted
    # ``foo_func`` on the post-import row, not on the now-blank row 2.
    assert_equal(editor.selections[0].row, 3)
    assert_equal(editor.selections[0].col, 8)
    assert_false(editor.completion_popup_visible)


def test_editor_diagnostic_at_cursor_picks_most_severe() raises:
    """``Editor.diagnostic_at_cursor`` returns the lowest-numbered (most
    severe) diagnostic whose range covers the cursor. With an error and
    a hint stacked on the same cell, error must win — same rule as the
    right-click hit logic in ``_maybe_request_diagnostic_menu``."""
    var editor = Editor(String("def f(x: timedelta) -> None: pass"))
    editor.selections[0].row = 0
    editor.selections[0].col = 10  # inside "timedelta"
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 9, 0, 18, DIAGNOSTIC_SEVERITY_HINT,
        String("unused import"), String("ty"),
    ))
    diagnostics.append(Diagnostic(
        0, 9, 0, 18, DIAGNOSTIC_SEVERITY_ERROR,
        String("Name `timedelta` used when not defined"),
        String("ty"),
    ))
    editor.set_diagnostics(diagnostics^)
    var picked = editor.diagnostic_at_cursor()
    assert_true(Bool(picked))
    assert_equal(picked.value().severity, DIAGNOSTIC_SEVERITY_ERROR)
    # Cursor outside any diagnostic range → None.
    editor.selections[0].col = 0
    assert_false(Bool(editor.diagnostic_at_cursor()))


def test_code_action_edits_find_the_file_however_its_uri_is_encoded() raises:
    # we send "(" as %28; a server may send it back as is, and lowercase hex
    var path = _temp_path(String("_quickfix (copy) é.py"))
    assert_true(write_file(path, String("x\n")))
    var editor = Editor.from_file(path)
    var uri = String("file://")
    for character in path.codepoint_slices():
        if character == " ":
            uri += "%20"
        elif character == "é":
            uri += "%c3%a9"
        else:
            uri += character
    var edits = List[TextEditEntry]()
    edits.append(TextEditEntry(0, 0, 0, 0, String("y")))
    var file_edits = List[CodeActionFileEdit]()
    file_edits.append(CodeActionFileEdit(uri, edits^))
    assert_true(editor.apply_code_action_edits(file_edits^))
    assert_equal(editor.buffer.line(0), String("yx"))


def test_editor_apply_code_action_edits_inserts_typing_import() raises:
    """``Editor.apply_code_action_edits`` should apply the WorkspaceEdit
    a LSP quickfix carried for *this* editor's file. The canonical
    case: ty's ``import typing.Any`` quickfix inserts
    ``from typing import Any\\n`` at line 0, col 0. After apply, line 0
    holds the import line and the original code is shifted down by one
    row. Edits keyed to a different URI are ignored."""
    var editor = Editor(String("def f(x: Any) -> Any:\n    return x\n"))
    editor.file_path = _temp_path(String("_quickfix.py"))
    var my_uri = String("file://") + editor.file_path
    var edits = List[TextEditEntry]()
    edits.append(TextEditEntry(
        0, 0, 0, 0, String("from typing import Any\n"),
    ))
    var file_edits = List[CodeActionFileEdit]()
    file_edits.append(CodeActionFileEdit(my_uri, edits^))
    # Add an edit for a foreign URI to confirm it's silently dropped.
    var foreign = List[TextEditEntry]()
    foreign.append(TextEditEntry(
        0, 0, 0, 0, String("# do not apply me\n"),
    ))
    file_edits.append(CodeActionFileEdit(
        String("file:///not/this/file.py"), foreign^,
    ))
    var ok = editor.apply_code_action_edits(file_edits^)
    assert_true(ok)
    assert_equal(
        editor.buffer.line(0), String("from typing import Any"),
    )
    assert_equal(
        editor.buffer.line(1), String("def f(x: Any) -> Any:"),
    )
    assert_true(editor.dirty)


def test_editor_clear_diagnostics_drops_per_row_index() raises:
    """``clear_diagnostics`` empties both lists so the minimap collapses
    back to git/spell-only kinds — used when an LSP server crashes or
    a buffer is closed."""
    var editor = Editor(String("a\nb"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 1, DIAGNOSTIC_SEVERITY_ERROR, String("e"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    assert_equal(len(editor.diagnostic_lines), 2)
    editor.clear_diagnostics()
    assert_equal(len(editor.diagnostics), 0)
    assert_equal(len(editor.diagnostic_lines), 0)


def test_editor_diagnostics_unchanged_on_inline_edit() raises:
    """Typing within a line doesn't move any diagnostic — column-level
    offsets on the edited row may now be slightly off, but row
    positions are still correct and the LSP refresh will catch any
    real invalidation. Avoiding a blink on every keystroke matters
    more than instant column-accuracy here."""
    var editor = Editor(String("aaa\nbbb\nccc\nddd\neee"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 3, DIAGNOSTIC_SEVERITY_WARNING, String("w0"), String("t"),
    ))
    diagnostics.append(Diagnostic(
        2, 0, 2, 3, DIAGNOSTIC_SEVERITY_HINT, String("h2"), String("t"),
    ))
    diagnostics.append(Diagnostic(
        3, 0, 3, 3, DIAGNOSTIC_SEVERITY_ERROR, String("e3"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    editor.move_to(2, 1, False)
    _ = editor.handle_key(_key(UInt32(ord("X"))), _VIEW)
    assert_equal(len(editor.diagnostics), 3)
    assert_equal(editor.diagnostic_lines[0], DIAGNOSTIC_SEVERITY_WARNING)
    assert_equal(editor.diagnostic_lines[2], DIAGNOSTIC_SEVERITY_HINT)
    assert_equal(editor.diagnostic_lines[3], DIAGNOSTIC_SEVERITY_ERROR)


def test_editor_diagnostics_shifted_on_line_insertion() raises:
    """Pressing Enter at row 2 inserts a new line; diagnostics with
    ``start_row >= 2`` shift down by one so they stay attached to
    their original code while the LSP refresh is in flight."""
    var editor = Editor(String("aaa\nbbb\nccc\nddd\neee"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 3, DIAGNOSTIC_SEVERITY_WARNING, String("w0"), String("t"),
    ))
    diagnostics.append(Diagnostic(
        3, 0, 3, 3, DIAGNOSTIC_SEVERITY_ERROR, String("e3"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    editor.move_to(2, 0, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    assert_equal(len(editor.diagnostics), 2)
    # Above-edit warning stays at row 0; below-edit error shifts 3 → 4.
    assert_equal(editor.diagnostics[0].start_row, 0)
    assert_equal(editor.diagnostics[1].start_row, 4)
    assert_equal(editor.diagnostics[1].end_row, 4)
    assert_equal(len(editor.diagnostic_lines), editor.buffer.line_count())
    assert_equal(editor.diagnostic_lines[4], DIAGNOSTIC_SEVERITY_ERROR)


def test_editor_diagnostics_dropped_on_deleted_row_shifted_below() raises:
    """Backspace at column 0 joins two rows. The diagnostic on the
    deleted row has nowhere to go and is dropped; diagnostics below
    shift up by one. The diagnostic on the row that absorbed the
    join is also dropped (its text changed) — slightly aggressive
    but the LSP refresh repopulates within ~150 ms."""
    var editor = Editor(String("aaa\nbbb\nccc\nddd\neee"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 3, DIAGNOSTIC_SEVERITY_WARNING, String("w0"), String("t"),
    ))
    diagnostics.append(Diagnostic(
        2, 0, 2, 3, DIAGNOSTIC_SEVERITY_ERROR, String("e2"), String("t"),
    ))
    diagnostics.append(Diagnostic(
        4, 0, 4, 3, DIAGNOSTIC_SEVERITY_HINT, String("h4"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    # Cursor at start of row 2 → Backspace joins rows 1 and 2.
    # Row 2 (the one being absorbed) and its diagnostic are gone;
    # row 4 hint shifts up to row 3.
    editor.move_to(2, 0, False)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(len(editor.diagnostics), 2)
    assert_equal(editor.diagnostics[0].start_row, 0)
    assert_equal(editor.diagnostics[1].start_row, 3)
    assert_equal(editor.diagnostics[1].severity, DIAGNOSTIC_SEVERITY_HINT)
    assert_equal(len(editor.diagnostic_lines), editor.buffer.line_count())
    assert_equal(editor.diagnostic_lines[3], DIAGNOSTIC_SEVERITY_HINT)


def test_editor_diagnostics_preserved_above_edit() raises:
    """An edit never moves diagnostics on rows above it — those rows
    haven't changed, and shifting them would put squiggles on
    unrelated code."""
    var editor = Editor(String("aaa\nbbb\nccc"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 3, DIAGNOSTIC_SEVERITY_ERROR, String("e0"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    editor.move_to(2, 0, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    assert_equal(len(editor.diagnostics), 1)
    assert_equal(editor.diagnostics[0].start_row, 0)
    assert_equal(editor.diagnostic_lines[0], DIAGNOSTIC_SEVERITY_ERROR)


def test_editor_active_overlay_bounds_covers_painted_tooltip() raises:
    """Regression: the macOS smooth-scroll compositor re-blits the rect that
    ``active_overlay_bounds`` reports on top of its body overdraw (which
    suppresses overlays). That rect must cover *every* cell the tooltip
    actually paints — box + drop shadow — or mid-scroll the tooltip gets
    clipped away, leaving only the stray shadow on the minimap column (the
    reported bug). Diff a suppressed-overlay paint against a normal paint to
    isolate the tooltip cells, then assert they all fall inside the bounds."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_overlay_bounds.py"))
    assert_true(write_file(path, String("# helo world\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    var view = Rect(0, 0, 40, 5)
    var hover = Event.mouse_event(
        Point(39, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover, view)
    assert_equal(editor._tooltip_kind, 2)
    var bounds_opt = editor.active_overlay_bounds(view)
    assert_true(Bool(bounds_opt))
    var bounds = bounds_opt.value()
    # Body-only paint (overlays suppressed) vs. full paint — the diff is
    # exactly the tooltip's cells (box glyphs + darkened shadow).
    var body = Canvas(40, 5)
    body.fill(view, String(" "), default_attr())
    editor._suppress_overlays = True
    editor.paint(body, view, False)
    editor._suppress_overlays = False
    var full = Canvas(40, 5)
    full.fill(view, String(" "), default_attr())
    editor.paint(full, view, False)
    var painted_any = False
    for y in range(view.b.y):
        for x in range(view.b.x):
            if full.get(x, y) != body.get(x, y):
                painted_any = True
                assert_true(bounds.contains(Point(x, y)))
    assert_true(painted_any)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def _tooltip_interior(canvas: Canvas) raises -> Rect:
    """The interior (border excluded) of the tooltip box on ``canvas``:
    the first ``┌``, the ``┐`` to its right, the ``└`` below it."""
    var top_y = -1
    var left_x = -1
    var right_x = -1
    for y in range(canvas.height):
        for x in range(canvas.width):
            if canvas.get(x, y).glyph == String("┌"):
                top_y = y
                left_x = x
                var xi = x + 1
                while xi < canvas.width:
                    if canvas.get(xi, y).glyph == String("┐"):
                        right_x = xi
                        break
                    xi += 1
                break
        if top_y >= 0:
            break
    assert_true(top_y >= 0)
    assert_true(right_x > left_x + 2)
    var bottom_y = -1
    var by = top_y + 1
    while by < canvas.height:
        if canvas.get(left_x, by).glyph == String("└"):
            bottom_y = by
            break
        by += 1
    assert_true(bottom_y > top_y + 1)
    return Rect(left_x + 1, top_y + 1, right_x, bottom_y)


def _assert_tooltip_background(canvas: Canvas) raises:
    """Every interior cell (the padding ring + content rows) has the
    tooltip's own background, LIGHT_GRAY (``paint_tooltip_popup``) — not
    the editor's or the window's. Border cells carry frame glyphs whose
    attr isn't constrained here."""
    var inner = _tooltip_interior(canvas)
    for y in range(inner.a.y, inner.b.y):
        for x in range(inner.a.x, inner.b.x):
            assert_equal(canvas.get(x, y).attr.bg, LIGHT_GRAY)


def test_editor_long_diagnostic_tooltip_through_window() raises:
    """Same scenario as ``..._fills_popup_interior``, but painted via
    ``Window.paint`` so the window's body fill (LIGHT_GRAY on BLUE)
    runs first and the editor paints into the window's interior. The
    popup must still cover all interior cells with its own gray
    background — no blue (or window-bg) bleed-through past the text."""
    var window = Window.editor_window(
        String("scratch.py"), Rect(0, 0, 64, 14),
        String("alpha beta gamma\n"),
    )
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 6, 0, 10, DIAGNOSTIC_SEVERITY_ERROR,
        String(
            "Cannot access attribute \"objects\" for class "
            "\"type[Action]\""
        ),
        String("pyright"),
    ))
    window.editor.set_diagnostics(diagnostics^)
    var hover = Event.mouse_event(
        Point(8, 1), MOUSE_BUTTON_NONE, True, True,
    )
    _ = window.handle_mouse_in_body(hover)
    assert_equal(window.editor._tooltip_kind, 3)
    var canvas = Canvas(64, 14)
    canvas.fill(Rect(0, 0, 64, 14), String(" "), default_attr())
    window.paint(canvas, String("scratch.py"), True, 1)
    _assert_tooltip_background(canvas)


def test_editor_long_diagnostic_tooltip_fills_popup_interior() raises:
    """A diagnostic message longer than the editor view forces the
    tooltip to wrap onto multiple rows. Every cell inside the popup's
    interior must come from the popup's own paint pass — light-gray
    background, not the editor's blue. Catches regressions where the
    wrap leaves the trailing tail of a wrapped row on the editor's
    blue fill instead of the popup's gray."""
    # Long enough that ``[pyright] <message>`` ends up wider than the
    # 60-cell view, forcing a wrap.
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 6, 0, 10, DIAGNOSTIC_SEVERITY_ERROR,
        String(
            "Cannot access attribute \"objects\" for class "
            "\"type[Action]\""
        ),
        String("pyright"),
    ))
    editor.set_diagnostics(diagnostics^)
    # Squeeze the view so the message has to wrap.
    var view = Rect(0, 0, 60, 12)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(7, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 3)
    var canvas = Canvas(60, 12)
    canvas.fill(view, String(" "), default_attr())
    editor.paint(canvas, view, False)
    _assert_tooltip_background(canvas)


def test_editor_lsp_text_follows_every_edit() raises:
    # ``lsp_text`` caches the snapshot per ``change_count``; an edit,
    # an undo and a redo must each be visible in the next call.
    var editor = Editor(String("ab\ncd"))
    assert_equal(editor.lsp_text(), String("ab\ncd"))
    _ = editor.handle_key(Event.key_event(KEY_BACKSPACE), Rect(0, 0, 40, 5))
    assert_equal(editor.lsp_text(), editor.text_snapshot())
    _ = editor.handle_key(Event.key_event(KEY_ENTER), Rect(0, 0, 40, 5))
    assert_equal(editor.lsp_text(), editor.text_snapshot())
    _ = editor.undo()
    assert_equal(editor.lsp_text(), editor.text_snapshot())
    _ = editor.redo()
    assert_equal(editor.lsp_text(), editor.text_snapshot())


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
