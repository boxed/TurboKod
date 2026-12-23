"""Terminal emulation and output panes.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.claude_detect import (
    CLAUDE_ACTIVE, CLAUDE_NONE, CLAUDE_WAITING, CLAUDE_WORKING
)
from turbokod.colors import (
    Attr, BLACK, LIGHT_GRAY, RED, attr_to_sgr, default_attr, parse_sgr
)
from turbokod.debug_pane import DebugPane
from turbokod.text_view import TextLog, VisualLine, wrap_lines
from turbokod.window import (
    PANEL_STATE_MAXIMIZED, PANEL_STATE_MINIMIZED, PANEL_STATE_NORMAL
)
from turbokod.events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_DOWN, KEY_ESC, KEY_LEFT, KEY_RIGHT,
    KEY_TAB, KEY_UP, MOD_ALT, MOD_CTRL, MOD_NONE, MOD_SHIFT,
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE, MOUSE_WHEEL_UP
)
from turbokod.geometry import Point, Rect
from turbokod.terminal import parse_input
from turbokod.terminal_pane import TerminalPane

from support import setup_test_env


def _terminal_pane_with_text(text: String) -> TerminalPane:
    """A pane whose VT row 0 holds ``text``, with a body rect set so
    screen Point(x, 1) maps to grid (row 0, col x). Skips paint so the
    test doesn't need a TTY."""
    var pane = TerminalPane()
    pane.vt.feed_string(text)
    # Body starts one row below the panel top (the chrome border row),
    # so a body click lands at y >= 1 and never trips chrome hit-tests.
    pane.selection._last_body = Rect(Point(0, 1), Point(pane.vt.cols(), 25))
    return pane^


def _assert_visual_eq(a: VisualLine, b: VisualLine) raises:
    assert_equal(a.line_index, b.line_index)
    assert_equal(a.byte_start, b.byte_start)
    assert_equal(a.byte_end, b.byte_end)
    assert_equal(a.cell_start, b.cell_start)
    assert_equal(a.cell_count, b.cell_count)
    assert_equal(a.indent_cells, b.indent_cells)


def test_terminal_pane_program_status_titles_and_pings() raises:
    """A pane whose program reports its status (OSC 7501) shows it in
    the header and pings when the program stops or needs the user — at
    once, with no debounce — and the screen scrape stands aside."""
    var pane = TerminalPane()
    pane.vt.feed_string(String("\x1b]7501;state=working:app=claude-code\x07"))
    pane._poll_status()
    assert_equal(pane.take_attention(), 0)
    assert_equal(pane.claude_state(), CLAUDE_WORKING)
    assert_equal(pane.header_title(), String("Claude · working"))
    pane.vt.feed_string(String(
        "\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QXBwbHk/\x07"
    ))
    pane._poll_status()
    assert_equal(pane.take_attention(), 1)
    assert_equal(pane.claude_state(), CLAUDE_WAITING)
    assert_equal(pane.header_title(), String("Claude · needs permission: Apply?"))
    # The same report again isn't news.
    pane.vt.feed_string(String(
        "\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QXBwbHk/\x07"
    ))
    pane._poll_status()
    assert_equal(pane.take_attention(), 0)
    pane.vt.feed_string(String("\x1b]7501;state=working:app=claude-code\x07"))
    pane._poll_status()
    pane.vt.feed_string(String("\x1b]7501;state=done:app=claude-code\x07"))
    pane._poll_status()
    assert_equal(pane.take_attention(), 1)
    assert_equal(pane.header_title(), String("Claude · done"))
    # Seen once the pane has the focus.
    pane.focused = True
    pane._poll_status()
    assert_equal(pane.header_title(), String("Claude · waiting"))
    # Going idle without having worked isn't worth a ping.
    pane.vt.feed_string(String("\x1b]7501;state=idle:app=claude-code\x07"))
    pane._poll_status()
    assert_equal(pane.take_attention(), 0)
    # Cleared: back to the plain terminal title and the scrape.
    pane.vt.feed_string(String("\x1b]7501;state=clear\x07"))
    pane._poll_status()
    assert_equal(pane.claude_state(), CLAUDE_NONE)
    assert_equal(pane.header_title(), String("Terminal"))


def test_terminal_pane_attention_on_working_to_waiting() raises:
    """Working → waiting fires exactly one attention event once the
    done-debounce window elapses; the intermediate ``active`` wobble
    neither fires nor disarms, and a working flare inside the window
    cancels the pending done."""
    var pane = TerminalPane()
    pane._note_claude_state(CLAUDE_WORKING, 0)
    assert_equal(pane.take_attention(), 0)
    pane._note_claude_state(CLAUDE_ACTIVE, 100)       # between-turns wobble
    assert_equal(pane.take_attention(), 0)
    # First waiting only starts the debounce timer — no event yet.
    pane._note_claude_state(CLAUDE_WAITING, 200)
    assert_equal(pane.take_attention(), 0)
    # Still inside the 1s window: no event.
    pane._note_claude_state(CLAUDE_WAITING, 900)
    assert_equal(pane.take_attention(), 0)
    # Past the window: fires exactly one.
    pane._note_claude_state(CLAUDE_WAITING, 1300)
    assert_equal(pane.take_attention(), 1)
    # Disarmed: staying in waiting doesn't keep firing.
    pane._note_claude_state(CLAUDE_WAITING, 1400)
    assert_equal(pane.take_attention(), 0)
    # A transient working flare inside the debounce window cancels the
    # pending done — a spinner-frame dropout produces no spurious event.
    pane._note_claude_state(CLAUDE_WORKING, 2000)
    pane._note_claude_state(CLAUDE_NONE, 2100)        # candidate armed
    pane._note_claude_state(CLAUDE_WORKING, 2200)     # resumed — cancels
    pane._note_claude_state(CLAUDE_NONE, 2300)        # candidate re-armed
    assert_equal(pane.take_attention(), 0)            # not yet 1s held
    # Claude exiting after a working stint counts as "done" once held.
    pane._note_claude_state(CLAUDE_NONE, 3400)
    assert_equal(pane.take_attention(), 1)
    # Waiting without ever having been working is not attention-worthy.
    pane._note_claude_state(CLAUDE_WAITING, 3500)
    assert_equal(pane.take_attention(), 0)


def test_terminal_double_click_selects_word() raises:
    var pane = _terminal_pane_with_text(String("hello world foo bar"))
    var panel = Rect(Point(0, 0), Point(80, 25))
    # Press with click_count == 2 — the terminal parser stamps this the
    # way the native/terminal frontends do for a genuine double-click.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(8, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 2), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(8, 1), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_true(pane.has_selection())
    assert_equal(pane.selected_text(), String("world"))


def test_terminal_double_click_drag_extends_by_word() raises:
    var pane = _terminal_pane_with_text(String("hello world foo bar"))
    var panel = Rect(Point(0, 0), Point(80, 25))
    _ = pane.handle_mouse(
        Event.mouse_event(Point(8, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 2), panel,
    )
    # Drag (button held, motion) onto "bar" — selection grows whole
    # words, not cell-by-cell.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(17, 1), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(17, 1), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_equal(pane.selected_text(), String("world foo bar"))


def test_terminal_double_click_drag_backward_by_word() raises:
    var pane = _terminal_pane_with_text(String("hello world foo bar"))
    var panel = Rect(Point(0, 0), Point(80, 25))
    # Double-click "foo" (col 13), then drag back to "hello" (col 2).
    _ = pane.handle_mouse(
        Event.mouse_event(Point(13, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 2), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 1), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 1), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_equal(pane.selected_text(), String("hello world foo"))


def test_terminal_triple_click_drag_extends_by_line() raises:
    var pane = _terminal_pane_with_text(String("row zero\r\nrow one\r\nrow two"))
    var panel = Rect(Point(0, 0), Point(80, 25))
    # Triple-click row 0, then drag down to row 2 — whole rows select.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 3), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 3), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 3), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_equal(pane.selected_text(), String("row zero\nrow one\nrow two"))


def test_terminal_selection_follows_text_when_scrolled() raises:
    """The selection is anchored to its text, not to screen rows: after
    the view scrolls, the same text is highlighted (now lower down) and
    copied — even once it has scrolled out of the view entirely, and
    copying leaves the view where the user put it."""
    var text = String("")
    for number in range(60):
        text += String("line ") + String(number) + String("\r\n")
    var pane = _terminal_pane_with_text(text)
    var panel = Rect(Point(0, 0), Point(80, 25))
    # Triple-click the top visible row.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 3), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 1), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    var before = pane.selected_text()
    assert_equal(before, pane.vt.row_text(0))
    pane.vt.scroll_view_by(5)
    var top = pane.vt.scrollback_rows() - pane.vt.view_offset()
    assert_true(pane.selection.cell_in_selection(top + 5, 0))
    assert_false(pane.selection.cell_in_selection(top, 0))
    assert_equal(pane.vt.row_text(5), before)
    assert_equal(pane.selected_text(), before)
    # Back to the live tail and past: the selected row is above the view.
    pane.vt.reset_view()
    pane.vt.feed_string(String("more\r\n") * 30)
    pane.vt.scroll_view_by(2)
    assert_equal(pane.selected_text(), before)
    assert_equal(pane.vt.view_offset(), 2)


def _numbered_pane(lines: Int) -> TerminalPane:
    """A pane that printed ``line 0`` … ``line <lines - 1>``, so most of
    it is scrollback."""
    var text = String("")
    for number in range(lines):
        text += String("line ") + String(number) + String("\r\n")
    return _terminal_pane_with_text(text)


def _wheel_up(mut pane: TerminalPane, panel: Rect, steps: Int):
    for _ in range(steps):
        _ = pane.handle_mouse(
            Event.mouse_event(Point(2, 5), MOUSE_WHEEL_UP, True, False), panel,
        )


def test_terminal_shift_click_extends_past_the_view() raises:
    """Click, scroll, Shift+click selects from the click to the
    Shift+click — more than the view holds — as it does in the editor."""
    var pane = _numbered_pane(100)
    var panel = Rect(Point(0, 0), Point(80, 25))
    var rows = pane.vt.rows()
    # The view's bottom text row (the last row is the empty line the
    # final newline left).
    var start = Point(0, rows - 1)
    _ = pane.handle_mouse(
        Event.mouse_event(start, MOUSE_BUTTON_LEFT, True, False), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(start, MOUSE_BUTTON_LEFT, False, False), panel,
    )
    assert_false(pane.has_selection())
    _wheel_up(pane, panel, 12)
    assert_equal(pane.vt.view_offset(), 36)
    # Shift+click the top row of what is shown now.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 1), MOUSE_BUTTON_LEFT, True, False,
                          MOD_SHIFT), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 1), MOUSE_BUTTON_LEFT, False, False,
                          MOD_SHIFT), panel,
    )
    assert_true(pane.has_selection())
    # ``line 99`` sat on view row rows - 2 (y = rows - 1); the click took
    # its start, the Shift+click the start of the row 36 + rows - 2 up.
    var first = 99 - 36 - (rows - 2)
    var want = String("")
    for number in range(first, 99):
        want += String("line ") + String(number) + String("\n")
    assert_equal(pane.selected_text(), want)
    assert_true(99 - first > rows)
    # A plain click starts over; typing drops the anchor.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 4), MOUSE_BUTTON_LEFT, True, False), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 4), MOUSE_BUTTON_LEFT, False, False), panel,
    )
    assert_false(pane.has_selection())
    assert_true(pane.selection._anchored)
    pane.selection.clear()
    assert_false(pane.selection._anchored)
    # With no anchor a Shift+click is a click.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 6), MOUSE_BUTTON_LEFT, True, False,
                          MOD_SHIFT), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(3, 6), MOUSE_BUTTON_LEFT, False, False,
                          MOD_SHIFT), panel,
    )
    assert_false(pane.has_selection())


def test_terminal_wheel_mid_drag_grows_the_selection() raises:
    """Scrolling the wheel with the button held extends the selection to
    what scrolled in under the pointer."""
    var pane = _numbered_pane(100)
    var panel = Rect(Point(0, 0), Point(80, 25))
    var rows = pane.vt.rows()
    var at = Point(0, rows - 1)
    _ = pane.handle_mouse(
        Event.mouse_event(at, MOUSE_BUTTON_LEFT, True, False), panel,
    )
    _wheel_up(pane, panel, 10)
    # No motion, no release yet: the wheel alone moved the end.
    assert_true(pane.selection.selection_dragging)
    assert_true(pane.selection.cell_in_selection(pane.selection.selection_focus_r, 0))
    _ = pane.handle_mouse(
        Event.mouse_event(at, MOUSE_BUTTON_LEFT, False, False), panel,
    )
    var want = String("")
    for number in range(69, 99):
        want += String("line ") + String(number) + String("\n")
    assert_equal(pane.selected_text(), want)


def test_terminal_drag_past_the_edge_scrolls() raises:
    """A drag held above the body scrolls back a step a tick, faster the
    further out, and the selection follows; below it, forward again."""
    var pane = _numbered_pane(100)
    var panel = Rect(Point(0, 0), Point(80, 25))
    var rows = pane.vt.rows()
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, rows - 1), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    # Inside the body nothing scrolls.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 3), MOUSE_BUTTON_LEFT, True, True), panel,
    )
    pane.tick()
    assert_equal(pane.vt.view_offset(), 0)
    # One row above the body (the title row): a row a step.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 0), MOUSE_BUTTON_LEFT, True, True), panel,
    )
    pane.tick()
    assert_equal(pane.vt.view_offset(), 1)
    # The next step waits its turn.
    pane.tick()
    assert_equal(pane.vt.view_offset(), 1)
    pane.selection._edge_ms = 0
    pane.tick()
    assert_equal(pane.vt.view_offset(), 2)
    # Far out is faster, but capped.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, -40), MOUSE_BUTTON_LEFT, True, True), panel,
    )
    pane.selection._edge_ms = 0
    pane.tick()
    assert_equal(pane.vt.view_offset(), 8)
    # The end of the selection is the top row shown.
    assert_equal(
        pane.selection.selection_focus_r, pane.vt.scrollback_rows() - pane.vt.view_offset(),
    )
    # Below the body it comes back.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 26), MOUSE_BUTTON_LEFT, True, True), panel,
    )
    pane.selection._edge_ms = 0
    pane.tick()
    assert_equal(pane.vt.view_offset(), 6)
    # Released, it stops.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 26), MOUSE_BUTTON_LEFT, False, False), panel,
    )
    pane.selection._edge_ms = 0
    pane.tick()
    assert_equal(pane.vt.view_offset(), 6)


def test_terminal_parses_modified_arrows() raises:
    """The CSI ``ESC[1;<mod><letter>`` form gives us shift/ctrl on arrows."""
    var shift_right = parse_input(String("\x1b[1;2C"))
    assert_true(shift_right[0].kind == EVENT_KEY)
    assert_true(shift_right[0].key == KEY_RIGHT)
    assert_true((shift_right[0].mods & MOD_SHIFT) != 0)
    assert_equal(shift_right[1], 6)

    var ctrl_left = parse_input(String("\x1b[1;5D"))
    assert_true(ctrl_left[0].key == KEY_LEFT)
    assert_true((ctrl_left[0].mods & MOD_CTRL) != 0)

    var shift_up = parse_input(String("\x1b[1;2A"))
    assert_true(shift_up[0].key == KEY_UP)
    assert_true((shift_up[0].mods & MOD_SHIFT) != 0)

    var shift_down = parse_input(String("\x1b[1;2B"))
    assert_true(shift_down[0].key == KEY_DOWN)
    assert_true((shift_down[0].mods & MOD_SHIFT) != 0)

    var both_up = parse_input(String("\x1b[1;6A"))
    assert_true(both_up[0].key == KEY_UP)
    assert_true((both_up[0].mods & MOD_SHIFT) != 0)
    assert_true((both_up[0].mods & MOD_CTRL) != 0)

    var both_right = parse_input(String("\x1b[1;6C"))
    assert_true(both_right[0].key == KEY_RIGHT)
    assert_true((both_right[0].mods & MOD_SHIFT) != 0)
    assert_true((both_right[0].mods & MOD_CTRL) != 0)


def test_terminal_parses_bare_modifier_transition() raises:
    """``CSI <mod-id> ; <state> z`` — turbokod-private bare-modifier
    transition emitted by the native wrapper on every press / release
    of a lone modifier key. The two-param 'z' final shares the same
    parse branch as the modifier-arrow forms, so this is the regression
    test that protects it from being shadowed."""
    from turbokod.events import EVENT_MOD_KEY, MOD_KEY_ALT, MOD_KEY_META
    var alt_press = parse_input(String("\x1b[2;1z"))
    assert_true(alt_press[0].kind == EVENT_MOD_KEY)
    assert_equal(alt_press[0].key, MOD_KEY_ALT)
    assert_true(alt_press[0].pressed)
    assert_equal(alt_press[1], 6)
    var alt_release = parse_input(String("\x1b[2;0z"))
    assert_true(alt_release[0].kind == EVENT_MOD_KEY)
    assert_equal(alt_release[0].key, MOD_KEY_ALT)
    assert_false(alt_release[0].pressed)
    var super_press = parse_input(String("\x1b[4;1z"))
    assert_true(super_press[0].kind == EVENT_MOD_KEY)
    assert_equal(super_press[0].key, MOD_KEY_META)
    assert_true(super_press[0].pressed)


def test_terminal_parses_shift_tab() raises:
    """Backtab (CSI Z) and the modifier-reporting form (CSI 1;2 Z) both
    arrive as KEY_TAB with MOD_SHIFT so the editor can treat Shift+Tab
    as the inverse of Tab."""
    var bare = parse_input(String("\x1b[Z"))
    assert_true(bare[0].kind == EVENT_KEY)
    assert_true(bare[0].key == KEY_TAB)
    assert_true((bare[0].mods & MOD_SHIFT) != 0)
    assert_equal(bare[1], 3)

    var modified_tab = parse_input(String("\x1b[1;2Z"))
    assert_true(modified_tab[0].key == KEY_TAB)
    assert_true((modified_tab[0].mods & MOD_SHIFT) != 0)


def test_terminal_parses_alt_letter_as_letter() raises:
    """``ESC <letter>`` parses as the letter with MOD_ALT — including 'f'
    and 'b'. The framework now uses these for menu mnemonics
    (Alt+F → File menu); word-jump still works via Ctrl+arrow and via
    Alt+arrow on terminals that report modifiers for arrows."""
    var alt_f = parse_input(String("\x1bf"))
    assert_true(alt_f[0].kind == EVENT_KEY)
    assert_equal(Int(alt_f[0].key), Int(ord("f")))
    assert_true((alt_f[0].mods & MOD_ALT) != 0)
    assert_equal(alt_f[1], 2)

    var alt_b = parse_input(String("\x1bb"))
    assert_equal(Int(alt_b[0].key), Int(ord("b")))
    assert_true((alt_b[0].mods & MOD_ALT) != 0)


def test_terminal_pane_esc_goes_to_the_program() raises:
    """ESC in a terminal pane is the program's (vi's normal mode, Claude
    Code's interrupt), never the dock's max → normal → min ladder. The
    pty write is a no-op without a live child — the dock state is the
    observable: it must not change."""
    var pane = TerminalPane()
    pane.focused = True
    pane.vt.feed_string(String("$ vi notes.txt\n"))
    assert_true(pane.handle_key(Event.key_event(KEY_ESC)))
    assert_equal(Int(pane.dock.state), Int(PANEL_STATE_NORMAL))
    pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    assert_true(pane.handle_key(Event.key_event(KEY_ESC)))
    assert_equal(Int(pane.dock.state), Int(PANEL_STATE_MAXIMIZED))


def test_sgr_mouse_wheel_up() raises:
    var event = parse_input(String("\x1b[<64;15;5M"))
    assert_true(event[0].kind == EVENT_MOUSE)
    assert_true(event[0].button == MOUSE_WHEEL_UP)


def test_sgr_mouse_motion_no_button() raises:
    """Mouse-mode 1003 reports motion with no button held as raw button-bits
    ``3 | 32`` (35). The parser must surface that as MOUSE_BUTTON_NONE +
    motion=True; mapping it to RIGHT (the legacy bug) made every hover look
    like a phantom right-click."""
    var event = parse_input(String("\x1b[<35;10;1M"))
    assert_true(event[0].kind == EVENT_MOUSE)
    assert_true(event[0].button == MOUSE_BUTTON_NONE)
    assert_true(event[0].motion)
    assert_equal(event[0].pos.x, 9)
    assert_equal(event[0].pos.y, 0)


def test_text_log_incremental_layout_matches_full_rewrap() raises:
    """After streaming appends, ``TextLog.last_visual`` must match a
    fresh ``wrap_lines`` over the same lines at the same width.

    Regression: the maximized DebugPane painted at ~210 cols re-wrapped
    its full 500-line backlog every frame, costing ~200 ms — enough to
    keep the main loop pegged at 100 % CPU on every output-streaming
    debug session. The fix caches ``last_visual`` and only recomputes
    when the width changes; pushed lines append their own visual rows
    incrementally.
    """
    var log = TextLog(default_attr())
    # Prime the cache with an initial paint at width 20.
    var canvas = Canvas(40, 12)
    log.append(String("alpha"))
    log.paint(canvas, Rect(0, 0, 20, 5))
    # Stream a flurry of appends — both short (one visual row) and long
    # (multiple wrapped rows). This is the hot path: incremental
    # ``_push_line`` updates piggy-back on the cached layout.
    log.append(String("bravo charlie"))
    log.append(String(
        "this is a longer line that will definitely wrap several times "
        "across the small twenty-column window we picked for the test"
    ))
    log.append(String("delta"))
    # Re-paint at the same width — the cache should be reused.
    log.paint(canvas, Rect(0, 0, 20, 5))
    var fresh = wrap_lines(log.lines, 20)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])


def test_text_log_streamed_line_stays_small_while_a_copy_is_alive() raises:
    """A line streamed chunk by chunk (pytest's dots) is appended to in
    place. With a copy of it alive between chunks — anything that keeps a
    row's text — each append doubled the line's buffer."""
    var log = TextLog(default_attr())
    # In a list, so the copy is still alive at the next append.
    var held = List[String]()
    held.append(String(""))
    for _ in range(200):
        log.append(String("."), streaming=True)
        held[0] = log.lines[len(log.lines) - 1]
        assert_true(held[0].capacity_bytes() <= 4 * held[0].byte_length() + 64)
    assert_equal(len(log.lines), 1)
    assert_equal(log.lines[0].byte_length(), 200)


def test_text_log_incremental_layout_handles_trim() raises:
    """When ``_push_line`` trims the front to honor ``max_lines``, the
    cached layout drops the dropped lines' visual rows and renumbers
    the survivors. Without that, ``last_visual`` would point at stale
    line indices and ``paint`` would crash on a mismatched lookup."""
    var log = TextLog(default_attr(), max_lines=3)
    var canvas = Canvas(40, 12)
    log.append(String("first"))
    log.paint(canvas, Rect(0, 0, 20, 5))
    log.append(String("second"))
    log.append(String("third"))
    # Backlog now full at three lines. The next append drops "first".
    log.append(String("fourth"))
    log.append(String("fifth"))
    assert_equal(len(log.lines), 3)
    var fresh = wrap_lines(log.lines, 20)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])


def test_text_log_trims_in_batches() raises:
    """A full log lets the backlog run an eighth over ``max_lines`` and
    then drops back to the cap at once, rather than moving the whole
    backlog for every appended line; the layout cache stays in step."""
    var log = TextLog(default_attr(), max_lines=16)
    var canvas = Canvas(40, 12)
    log.paint(canvas, Rect(0, 0, 20, 5))
    for number in range(18):
        log.append(String("line ") + String(number))
    assert_equal(len(log.lines), 18)
    log.append(String("line 18"))
    assert_equal(len(log.lines), 16)
    assert_equal(log.lines[0], String("line 3"))
    var fresh = wrap_lines(log.lines, 20)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])


def test_text_log_streamed_long_line_wraps_like_a_full_wrap() raises:
    """Chunks glued onto an open line re-wrap only from its last row,
    which must give the rows a whole-line wrap gives (tabs included)."""
    var log = TextLog(default_attr())
    var canvas = Canvas(40, 12)
    log.paint(canvas, Rect(0, 0, 10, 5))
    for number in range(40):
        log.append(String("ab\t") if number % 7 == 0 else String("é."), streaming=True)
    assert_equal(len(log.lines), 1)
    var fresh = wrap_lines(log.lines, 10)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])


def test_text_log_full_rewrap_on_width_change() raises:
    """Resizing the view (different ``content_w``) forces a full
    re-wrap. The cached layout is keyed on the width that built it."""
    var log = TextLog(default_attr())
    var canvas = Canvas(80, 12)
    log.append(String(
        "a fairly long line that will wrap differently at different widths "
        "once the cache is rebuilt for the new width"
    ))
    log.paint(canvas, Rect(0, 0, 20, 5))
    var first_pass = log.last_visual.copy()
    # Re-paint at a wider width — must produce a different layout.
    log.paint(canvas, Rect(0, 0, 60, 5))
    var fresh = wrap_lines(log.lines, 60)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])
    # Sanity: the wider layout has fewer rows than the narrow one.
    assert_true(len(log.last_visual) < len(first_pass))


def test_text_log_streaming_appends_continue_open_line() raises:
    """Raw stdout/stderr arrives in chunks with no newline between
    them — pytest emits one ``.`` per test, and each lands in its own
    drain tick. A ``streaming`` append whose chunk doesn't end in a
    newline must continue the current row instead of starting a new
    one, so the dots stay on a single line (the reported bug was one
    dot per line)."""
    var log = TextLog(default_attr())
    # Three dots arrive as three separate streaming chunks, then the
    # line is closed by pytest's percentage suffix + newline.
    log.append(String("."), streaming=True)
    log.append(String("."), streaming=True)
    log.append(String("."), streaming=True)
    assert_equal(len(log.lines), 1)
    assert_equal(log.lines[0], String("..."))
    log.append(String(" [100%]\n"), streaming=True)
    assert_equal(len(log.lines), 1)
    assert_equal(log.lines[0], String("... [100%]"))
    # After the newline the line is closed, so the next chunk starts a
    # fresh row.
    log.append(String("next"), streaming=True)
    assert_equal(len(log.lines), 2)
    assert_equal(log.lines[1], String("next"))


def test_text_log_discrete_appends_stay_separate_rows() raises:
    """Non-streaming (console-banner) appends keep one-row-per-call
    semantics even without a trailing newline — and a discrete append
    must close any open streaming line so a later streaming chunk
    doesn't glue onto the banner."""
    var log = TextLog(default_attr())
    log.append(String("$ pytest"))   # discrete, no newline
    log.append(String("$ done"))     # discrete, no newline
    assert_equal(len(log.lines), 2)
    assert_equal(log.lines[0], String("$ pytest"))
    assert_equal(log.lines[1], String("$ done"))
    # A streaming dot after a discrete line starts its own row, not a
    # continuation of "$ done".
    log.append(String("."), streaming=True)
    assert_equal(len(log.lines), 3)
    assert_equal(log.lines[2], String("."))


def test_text_log_streaming_continuation_keeps_layout_cache() raises:
    """Continuing an open line mutates the last row in place; the
    incremental layout cache must re-wrap just that line and stay
    equal to a fresh full wrap (no stale or duplicated visual rows)."""
    var log = TextLog(default_attr())
    var canvas = Canvas(40, 12)
    log.append(String("alpha\n"), streaming=True)
    log.paint(canvas, Rect(0, 0, 20, 5))   # prime the cache at width 20
    # Stream a run of dots that will eventually wrap past 20 cells.
    for _ in range(30):
        log.append(String("."), streaming=True)
    var fresh = wrap_lines(log.lines, 20)
    assert_equal(len(log.last_visual), len(fresh))
    for fresh_item_index in range(len(fresh)):
        _assert_visual_eq(log.last_visual[fresh_item_index], fresh[fresh_item_index])


def test_text_log_autoscroll_pins_to_bottom_on_append() raises:
    """While ``autoscroll`` is True, new lines arriving must keep the
    last row visible — ``last_first_visual`` shifts as content grows
    so the bottom of the log stays at the bottom of the view."""
    var log = TextLog(default_attr())
    var canvas = Canvas(40, 12)
    var view = Rect(0, 0, 20, 5)
    for number in range(8):
        log.append(String("row ") + String(number))
    log.paint(canvas, view)
    var before = log.last_first_visual
    # Append more lines and re-paint. With autoscroll on, the visible
    # window must slide down so the bottom row is still at the
    # bottom — ``last_first_visual`` increases by exactly the row
    # count we added.
    log.append(String("row 8"))
    log.append(String("row 9"))
    log.paint(canvas, view)
    assert_true(log.autoscroll)
    assert_equal(log.last_first_visual, before + 2)
    # And the actual painted bottom row matches the freshest line.
    assert_equal(canvas.get(0, 4).glyph, String("r"))   # 'row 9'
    assert_equal(canvas.get(4, 4).glyph, String("9"))


def test_text_log_scroll_stays_in_sync_during_autoscroll() raises:
    """``self.scroll`` must track the painted bottom row while
    autoscroll is on. Without this, a wheel-up from the bottom after
    fresh output would warp the view back to a stale row instead of
    nudging one row up from the actually-visible bottom."""
    var log = TextLog(default_attr())
    var canvas = Canvas(40, 12)
    var view = Rect(0, 0, 20, 5)
    for number in range(20):
        log.append(String("line ") + String(number))
    log.paint(canvas, view)
    # 20 visual rows (each line is short, fits in one row); visible=5.
    # Last visible row = 19, first = 15.
    assert_true(log.autoscroll)
    assert_equal(log.scroll, 19)
    assert_equal(log.last_first_visual, 15)
    # Wheel up one row — should disengage autoscroll and shift the
    # window by exactly one row, not jump to row 0.
    log.scroll_by(-1)
    assert_false(log.autoscroll)
    log.paint(canvas, view)
    assert_equal(log.last_first_visual, 14)


def test_sgr_parse() raises:
    """``parse_sgr`` decodes ANSI color into clean text + ColorRuns — the
    in-direction counterpart to ``attr_to_sgr`` that lets the test/run
    panes colorize ``pytest --color=yes`` output instead of showing raw
    escape bytes."""
    var base = Attr(LIGHT_GRAY, BLACK)
    var esc = String("\x1b")
    # ESC[31m FAIL ESC[0m ok → clean "FAIL ok", one red run over [0,4).
    var parsed = parse_sgr(
        esc + String("[31mFAIL") + esc + String("[0m ok"), base,
    )
    assert_equal(parsed[0], String("FAIL ok"))
    var runs = parsed[1].copy()
    assert_equal(len(runs), 1)
    assert_equal(runs[0].start, 0)
    assert_equal(runs[0].end, 4)
    assert_equal(Int(runs[0].attr.fg), Int(RED))
    # 256-color extended form.
    var p2 = parse_sgr(esc + String("[38;5;208mX"), base)
    assert_equal(p2[0], String("X"))
    var r2 = p2[1].copy()
    assert_equal(len(r2), 1)
    assert_equal(Int(r2[0].attr.fg), 208)
    # Plain text → unchanged, no runs.
    var p3 = parse_sgr(String("plain"), base)
    assert_equal(p3[0], String("plain"))
    assert_equal(len(p3[1]), 0)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
