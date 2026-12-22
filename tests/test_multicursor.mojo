"""Standalone smoke test for multi-cursor support.

Kept as its own suite (like every other file here since ``test_basic.mojo``
was split up); ``scripts/run_tests.sh`` runs it along with the rest.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.editor import Caret, Editor
from turbokod.lsp_dispatch import TextEditEntry
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DELETE, KEY_DOWN, KEY_ENTER, KEY_HOME, KEY_LEFT,
    KEY_RIGHT, MOD_ALT, MOD_CTRL, MOD_KEY_ALT, MOD_META, MOD_NONE, MOD_SHIFT,
)
from turbokod.geometry import Point, Rect

from support import setup_test_env


def _view() -> Rect:
    return Rect(Point(0, 0), Point(80, 25))


def test_primary_only_by_default() raises:
    var editor = Editor(String("hello\nworld\n"))
    assert_equal(editor.caret_count(), 1)
    assert_false(editor.has_extra_carets())


def test_add_caret_below_then_above() raises:
    var editor = Editor(String("aaa\nbbb\nccc\nddd\n"))
    # Primary at (1, 1), so desired_col = 1: adding below lands at
    # (2, 1), then adding above the topmost caret lands at (0, 1).
    editor.move_to(1, 1)
    editor.add_caret_below()
    assert_equal(editor.caret_count(), 2)
    editor.add_caret_above()
    assert_equal(editor.caret_count(), 3)
    # ``selections`` is kept in canonical (row, col) order.
    for selection_index in range(3):
        assert_equal(editor.selections[selection_index].row, selection_index)
        assert_equal(editor.selections[selection_index].col, 1)
        assert_equal(editor.selections[selection_index].anchor_row, selection_index)
        assert_equal(editor.selections[selection_index].anchor_col, 1)


def test_add_caret_above_at_row_zero_is_noop() raises:
    var editor = Editor(String("aaa\nbbb\n"))
    assert_equal(editor.selections[0].row, 0)
    editor.add_caret_above()
    assert_equal(editor.caret_count(), 1)


def test_add_caret_below_past_eof_is_noop() raises:
    var editor = Editor(String("only\n"))
    # Buffer has two lines: "only" and "" (trailing-newline empty line).
    editor.add_caret_below()
    assert_equal(editor.caret_count(), 2)
    editor.add_caret_below()
    # No more rows below — caret count stays at 2.
    assert_equal(editor.caret_count(), 2)


def test_movement_applies_to_every_caret() raises:
    var editor = Editor(String("hello\nworld\nthere\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    var view = _view()
    # Move right twice — every caret should advance.
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_NONE), view)
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_NONE), view)
    assert_equal(editor.selections[0].col, 2)
    for selection_index in range(1, len(editor.selections)):
        var c = editor.selections[selection_index]
        assert_equal(c.col, 2)


def test_typing_inserts_at_every_caret() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    var view = _view()
    # Type "X" at all three carets simultaneously.
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("Xaaa"))
    assert_equal(editor.buffer.line(1), String("Xbbb"))
    assert_equal(editor.buffer.line(2), String("Xccc"))


def test_typing_two_carets_same_row_shifts_correctly() raises:
    var editor = Editor(String("hello\n"))
    # Place primary at col 0 and an extra at col 5 (end of "hello").
    editor.selections[0].col = 0
    editor.selections[0].anchor_col = 0
    editor._add_caret(Caret(0, 5, 5, 0, 5))
    var view = _view()
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    # After inserting "X" at col 0 and col 5 (in original positions):
    #   "hello" → "Xhello" → "XhelloX"
    assert_equal(editor.buffer.line(0), String("XhelloX"))


def test_backspace_at_every_caret() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    var view = _view()
    # Move all carets to col 1 first.
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_NONE), view)
    # Backspace at every caret.
    _ = editor.handle_key(Event.key_event(KEY_BACKSPACE, MOD_NONE), view)
    # Each line lost its first byte.
    assert_equal(editor.buffer.line(0), String("aa"))
    assert_equal(editor.buffer.line(1), String("bb"))
    assert_equal(editor.buffer.line(2), String("cc"))


def test_collapse_extras_on_enter() raises:
    var editor = Editor(String("aaa\nbbb\n"))
    editor.add_caret_below()
    assert_equal(editor.caret_count(), 2)
    var view = _view()
    # Enter collapses extras down to the primary. After Enter, only one
    # caret remains.
    _ = editor.handle_key(Event.key_event(KEY_ENTER, MOD_NONE), view)
    assert_equal(editor.caret_count(), 1)


def test_undo_restores_extras() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    assert_equal(editor.caret_count(), 3)
    var view = _view()
    # Type into all carets — pushes an undo entry capturing the
    # multi-caret state.
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("Xaaa"))
    # Now collapse to single caret somehow (Enter does it).
    _ = editor.handle_key(Event.key_event(KEY_ENTER, MOD_NONE), view)
    assert_equal(editor.caret_count(), 1)
    # Undo the Enter → extras come back.
    _ = editor.undo()
    assert_equal(editor.caret_count(), 3)
    # Undo the typing → buffer is restored too.
    _ = editor.undo()
    assert_equal(editor.buffer.line(0), String("aaa"))
    assert_equal(editor.buffer.line(1), String("bbb"))
    assert_equal(editor.buffer.line(2), String("ccc"))


def test_clear_extra_carets() raises:
    var editor = Editor(String("aaa\nbbb\n"))
    editor.add_caret_below()
    assert_equal(editor.caret_count(), 2)
    editor.clear_extra_carets()
    assert_equal(editor.caret_count(), 1)


def test_carets_merge_when_movement_collides() raises:
    var editor = Editor(String("hello\n"))
    # Place primary at col 0; add an extra at col 2.
    editor._add_caret(Caret(0, 2, 2, 0, 2))
    assert_equal(editor.caret_count(), 2)
    var view = _view()
    # Home on both → both land at col 0 → dedupe to one.
    _ = editor.handle_key(Event.key_event(KEY_HOME, MOD_NONE), view)
    assert_equal(editor.caret_count(), 1)


def test_three_carets_delete_inline() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    var view = _view()
    # Carets at col 0 of rows 0/1/2. Delete deletes one byte forward
    # from each. After: "aa\nbb\ncc\n".
    _ = editor.handle_key(Event.key_event(KEY_DELETE, MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("aa"))
    assert_equal(editor.buffer.line(1), String("bb"))
    assert_equal(editor.buffer.line(2), String("cc"))


def test_backspace_at_col_zero_joins_lines_per_caret() raises:
    """Primary at (0, 0), extra at (1, 0). Backspace is a no-op for the
    primary (top of buffer) and a line-join for the extra, and both carets
    survive it.

    This used to assert the extras collapsed into the primary — the old
    conservative rule where any edit that wasn't an inline insert/delete
    dropped the multi-caret state. Line-join is handled per caret now, so
    collapsing would be a regression rather than the contract."""
    var editor = Editor(String("aaa\nbbb\n"))
    editor.add_caret_below()
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_BACKSPACE, MOD_NONE), view)
    assert_equal(editor.caret_count(), 2)
    assert_equal(editor.buffer.line(0), String("aaabbb"))
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 0)
    # The extra rode the join up to the seam between the two old lines.
    assert_equal(editor.selections[1].row, 0)
    assert_equal(editor.selections[1].col, 3)


def test_typing_three_carets_same_row() raises:
    var editor = Editor(String("hello\n"))
    editor.selections[0].col = 0
    editor.selections[0].anchor_col = 0
    # Three carets at cols 0, 3, 5 — type "X" at all of them.
    editor._add_caret(Caret(0, 3, 3, 0, 3))
    editor._add_caret(Caret(0, 5, 5, 0, 5))
    var view = _view()
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    # "hello" → "Xhello" at col 0 → "XhelXlo" at col 3 (now 4 after first
    # X) → "XhelXloX" at col 5 (now 7 after two X's). Each caret was
    # processed at its original byte position; after all three inserts
    # the line has three Xs interleaved.
    assert_equal(editor.buffer.line(0), String("XhelXloX"))


def test_ctrl_alt_down_adds_caret() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    var view = _view()
    # Ctrl+Alt+Down should stamp a caret one row below the primary.
    _ = editor.handle_key(
        Event.key_event(KEY_DOWN, MOD_CTRL | MOD_ALT), view,
    )
    assert_equal(editor.caret_count(), 2)


def test_alt_tap_converts_multiline_selection_to_block_edit() raises:
    # Selection from (0, 1) to (2, 2) covers three lines. An Alt tap
    # (press + release with no other input) collapses the selection into one
    # caret per line at the selection's *start* column — col 1 here, not col
    # 0: the gesture is a block edit at the column you selected from.
    var editor = Editor(String("alpha\nbeta\ngamma\ndelta\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 2
    editor.selections[0].anchor_col = 2
    # Alt press, then release: tap with no intervening input.
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    assert_equal(editor.caret_count(), 3)
    # One caret per selected row, every one on the start column.
    assert_equal(editor.selections[0].col, 1)
    assert_equal(editor.selections[0].row, 0)
    for selection_index in range(1, len(editor.selections)):
        assert_equal(editor.selections[selection_index].col, 1)
        assert_equal(editor.selections[selection_index].row, selection_index)
    # The selection collapsed (anchor == cursor).
    assert_false(editor.has_selection())


def test_alt_tap_excludes_trailing_row_when_selection_ends_at_col_zero() raises:
    # Whole-line selection: anchor at (0, 0), cursor at (2, 0) — three
    # rows are "highlighted" visually but row 2 has nothing actually
    # selected on it. Expect carets only on rows 0 and 1.
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 2
    editor.selections[0].col = 0
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    assert_equal(editor.caret_count(), 2)


def test_alt_tap_with_no_selection_is_silent() raises:
    # A tap without any selection just arms column mode; the caret
    # count stays at one.
    var editor = Editor(String("alpha\nbeta\n"))
    assert_equal(editor.caret_count(), 1)
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    assert_equal(editor.caret_count(), 1)


def test_alt_press_with_intervening_key_is_not_a_tap() raises:
    # Alt down → user types something → Alt up: not a tap, even if a
    # multi-line selection is live, because input arrived in between.
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 0
    editor.selections[0].anchor_row = 2
    editor.selections[0].anchor_col = 0
    var view = _view()
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    # Alt+Shift+Right during Alt-down disarms the tap. Shift keeps the
    # selection spanning rows, so a tap would still have something to
    # convert.
    _ = editor.handle_key(
        Event.key_event(KEY_RIGHT, MOD_ALT | MOD_SHIFT), view,
    )
    assert_true(editor.selections[0].row != editor.selections[0].anchor_row)
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    # No block edit: one caret, the selection still across the rows.
    assert_equal(editor.caret_count(), 1)
    assert_true(editor.selections[0].row != editor.selections[0].anchor_row)


def test_column_mode_tap_then_hold_draws_cursors() raises:
    # Phase 1: Alt tap arms column mode.
    # Phase 2: Alt down (the hold) within the window enters column mode.
    # Phase 3: Alt+Down stamps a caret on the row below.
    var editor = Editor(String("aaa\nbbb\nccc\nddd\n"))
    var view = _view()
    # Tap.
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    # Hold begins (column mode armed).
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    # Alt+Down: stamps a caret on the row below.
    _ = editor.handle_key(Event.key_event(KEY_DOWN, MOD_ALT), view)
    assert_equal(editor.caret_count(), 2)
    _ = editor.handle_key(Event.key_event(KEY_DOWN, MOD_ALT), view)
    assert_equal(editor.caret_count(), 3)
    # Releasing Alt exits column mode but keeps the carets.
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, False))
    assert_equal(editor.caret_count(), 3)


def test_alt_hold_without_prior_tap_does_not_enter_column_mode() raises:
    # Just holding Alt + arrow without a prior tap should NOT stamp a
    # caret — that's still the regular word-jump / line-jump path.
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    var view = _view()
    _ = editor.handle_mod_key(Event.mod_key_event(MOD_KEY_ALT, True))
    _ = editor.handle_key(Event.key_event(KEY_DOWN, MOD_ALT), view)
    # Caret count still one — no column-mode stamping.
    assert_equal(editor.caret_count(), 1)


def test_shift_right_extends_each_selection_on_separate_rows() raises:
    # Three carets on different rows, each Shift+Right extends its own
    # selection by one column. No merging — selections are on different
    # rows so they can't overlap.
    var editor = Editor(String("hello\nworld\nthere\n"))
    editor.add_caret_below()
    editor.add_caret_below()
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_SHIFT), view)
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_SHIFT), view)
    assert_equal(editor.caret_count(), 3)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].anchor_col, 0)
    for selection_index in range(1, len(editor.selections)):
        var c = editor.selections[selection_index]
        assert_equal(c.col, 2)
        assert_equal(c.anchor_col, 0)


def test_two_adjacent_carets_merge_when_selections_touch() raises:
    # Empty carets at cols 1 and 2, both Shift+Right once. Selections
    # become (0,1)-(0,2) and (0,2)-(0,3) — they touch at col 2 and
    # should merge into a single selection (0,1)-(0,3).
    var editor = Editor(String("hello\n"))
    editor.selections[0].col = 1
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(0, 2, 2, 0, 2))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_SHIFT), view)
    assert_equal(editor.caret_count(), 1)
    # Forward direction: cursor at the union end.
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[0].anchor_col, 1)


def test_two_carets_merge_when_selections_grow_to_touch() raises:
    # Carets at cols 1 and 3, both Shift+Right twice. After two presses:
    # caret 1 selection (0,1)-(0,3), caret 2 selection (0,3)-(0,5).
    # They touch at col 3 → merge to (0,1)-(0,5).
    var editor = Editor(String("hello world\n"))
    editor.selections[0].col = 1
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(0, 3, 3, 0, 3))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_SHIFT), view)
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_SHIFT), view)
    assert_equal(editor.caret_count(), 1)
    assert_equal(editor.selections[0].col, 5)
    assert_equal(editor.selections[0].anchor_col, 1)


def test_backward_selection_merge_keeps_direction() raises:
    # Two carets at cols 4 and 6 with Shift+Left — both extend leftward.
    # After enough presses the selections overlap; merged caret keeps
    # the backward direction (cursor at union start).
    var editor = Editor(String("hello world\n"))
    editor.selections[0].col = 4
    editor.selections[0].anchor_col = 4
    editor._add_caret(Caret(0, 6, 6, 0, 6))
    var view = _view()
    # Shift+Left once: caret 1 (0,3) anchor (0,4); caret 2 (0,5) anchor (0,6).
    _ = editor.handle_key(Event.key_event(KEY_LEFT, MOD_SHIFT), view)
    # Shift+Left twice: (0,2)-(0,4) and (0,4)-(0,6) — touch at col 4.
    _ = editor.handle_key(Event.key_event(KEY_LEFT, MOD_SHIFT), view)
    assert_equal(editor.caret_count(), 1)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].anchor_col, 6)


def test_cmd_right_jumps_each_caret_to_line_end() raises:
    # Three carets at col 1 on different-length lines. Cmd+Right should
    # send each caret to the end of its own line, not collapse to one.
    var editor = Editor(String("aa\nbbbb\nccc\n"))
    editor.selections[0].col = 1
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_RIGHT, MOD_META), view)
    assert_equal(editor.caret_count(), 3)
    # Primary is the topmost caret (row 0) → end of "aa" is col 2.
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 2)
    # Walk extras: rows 1 and 2 end at cols 4 and 3.
    var per_row = List[Int]()
    per_row.append(-1)
    per_row.append(-1)
    per_row.append(-1)
    per_row[editor.selections[0].row] = editor.selections[0].col
    for selection_index in range(1, len(editor.selections)):
        var c = editor.selections[selection_index]
        per_row[c.row] = c.col
    assert_equal(per_row[0], 2)
    assert_equal(per_row[1], 4)
    assert_equal(per_row[2], 3)


def test_cmd_left_smart_home_each_caret() raises:
    # Three carets past the indent (cols 4, 6, 4) on lines with varying indentation:
    #   row 0: no indent
    #   row 1: 4-space indent
    #   row 2: 2-space indent
    # First Cmd+Left lands each at its line's first-non-space (or 0).
    var editor = Editor(String("hello\n    world\n  there\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 4
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 4
    editor._add_caret(Caret(1, 6, 6, 1, 6))
    editor._add_caret(Caret(2, 4, 4, 2, 4))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_LEFT, MOD_META), view)
    assert_equal(editor.caret_count(), 3)
    var per_row = List[Int]()
    per_row.append(-1)
    per_row.append(-1)
    per_row.append(-1)
    per_row[editor.selections[0].row] = editor.selections[0].col
    for selection_index in range(1, len(editor.selections)):
        var c = editor.selections[selection_index]
        per_row[c.row] = c.col
    # Row 0: no indent, cursor was at 4 > 0 (the first-ns), so it
    # lands at 0.
    assert_equal(per_row[0], 0)
    # Row 1: 4-space indent, cursor was at 6 > 4, so it lands at 4.
    assert_equal(per_row[1], 4)
    # Row 2: 2-space indent, cursor was at 4 > 2, so it lands at 2.
    assert_equal(per_row[2], 2)


def test_cmd_shift_right_extends_each_caret_to_line_end() raises:
    # Cmd+Shift+Right should extend every caret's selection to its
    # own line's end, not collapse to one selection.
    var editor = Editor(String("aaa\nbbbbb\n"))
    editor.selections[0].col = 1
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 2, 2, 1, 2))
    var view = _view()
    _ = editor.handle_key(
        Event.key_event(KEY_RIGHT, MOD_META | MOD_SHIFT), view,
    )
    assert_equal(editor.caret_count(), 2)
    # Each caret's anchor stayed where it was, cursor moved to line end.
    # Row 0: anchor col 1, cursor col 3.
    # Row 1: anchor col 2, cursor col 5.
    # Primary is the topmost caret (row 0).
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[0].anchor_col, 1)
    var c = editor.selections[1]
    assert_equal(c.row, 1)
    assert_equal(c.col, 5)
    assert_equal(c.anchor_col, 2)


def test_typing_replaces_each_carets_selection() raises:
    # Three carets, each with a same-row selection (3-char run on each
    # row). Typing replaces every selection with the new char.
    var editor = Editor(String("foo bar\nbaz qux\none two\n"))
    # Primary on row 0: select cols 0..3 ("foo").
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 3
    # Extra on row 1: select cols 0..3 ("baz").
    editor._add_caret(Caret(1, 3, 3, 1, 0))
    # Extra on row 2: select cols 0..3 ("one").
    editor._add_caret(Caret(2, 3, 3, 2, 0))
    var view = _view()
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    # Each selection ("foo" / "baz" / "one") replaced by "X".
    assert_equal(editor.buffer.line(0), String("X bar"))
    assert_equal(editor.buffer.line(1), String("X qux"))
    assert_equal(editor.buffer.line(2), String("X two"))
    # Each caret collapses to a single position one past the inserted char.
    assert_equal(editor.selections[0].col, 1)
    assert_false(editor.has_selection())


def test_backspace_deletes_selection_at_each_caret() raises:
    # Backspace on a caret carrying a selection deletes the selection
    # (not just one char). With multiple selection-carrying carets,
    # each selection vanishes independently.
    var editor = Editor(String("hello world\nhello world\n"))
    # Primary: select "hello" on row 0.
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 5
    # Extra: select "world" on row 1.
    editor._add_caret(Caret(1, 11, 11, 1, 6))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_BACKSPACE, MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String(" world"))
    assert_equal(editor.buffer.line(1), String("hello "))


def test_delete_key_deletes_selection_at_each_caret() raises:
    # Same idea as backspace but using forward Delete.
    var editor = Editor(String("abc\ndef\n"))
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 2  # selects "ab"
    editor._add_caret(Caret(1, 2, 2, 1, 0))  # selects "de"
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_DELETE, MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("c"))
    assert_equal(editor.buffer.line(1), String("f"))


def test_delete_and_backspace_skip_carets_with_nothing_to_delete() raises:
    # Block selection over a short row: that row's caret sits at EOL
    # (Delete) / col 0 (Backspace) and must not abort the other rows.
    var editor = Editor(String("abc\n\nxyz\n"))
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 0
    editor._add_caret(Caret(1, 0, 0, 1, 0))
    editor._add_caret(Caret(2, 0, 0, 2, 0))
    var view = _view()
    _ = editor.handle_key(Event.key_event(KEY_DELETE, MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("bc"))
    assert_equal(editor.buffer.line(1), String(""))
    assert_equal(editor.buffer.line(2), String("yz"))
    assert_equal(editor.caret_count(), 3)
    var ed2 = Editor(String("abc\n\nxyz\n"))
    ed2.selections[0] = Caret(0, 2, 2, 0, 2)
    ed2._add_caret(Caret(1, 0, 0, 1, 0))
    ed2._add_caret(Caret(2, 2, 2, 2, 2))
    _ = ed2.handle_key(Event.key_event(KEY_BACKSPACE, MOD_NONE), view)
    assert_equal(ed2.buffer.line(0), String("ac"))
    assert_equal(ed2.buffer.line(1), String(""))
    assert_equal(ed2.buffer.line(2), String("xz"))
    assert_equal(ed2.caret_count(), 3)


def test_typing_two_selections_same_row_shifts_correctly() raises:
    # Two non-overlapping same-row selections.
    # "[fo]o [ba]r" — selections "fo" (cols 0-2) and "ba" (cols 4-6).
    # Type "X" — should yield "Xo Xr".
    var editor = Editor(String("foo bar\n"))
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 2
    editor._add_caret(Caret(0, 6, 6, 0, 4))
    var view = _view()
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    assert_equal(editor.buffer.line(0), String("Xo Xr"))


def test_typing_falls_back_when_selection_crosses_rows() raises:
    # An extra caret with a cross-row selection forces collapse to the
    # single-caret path. The primary's edit happens; the extras are
    # dropped.
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    # Primary at (0, 0).
    # Extra with a cross-row selection (row 1 col 0 → row 2 col 0).
    editor._add_caret(Caret(2, 0, 0, 1, 0))
    var view = _view()
    _ = editor.handle_key(Event.key_event(UInt32(0x58), MOD_NONE), view)
    # Primary insertion happened on row 0. Extras were collapsed.
    assert_equal(editor.buffer.line(0), String("Xaaa"))
    assert_equal(editor.caret_count(), 1)


def test_cross_row_selections_merge_when_they_touch() raises:
    # Caret 1 on row 0, Shift+Down to select to row 1. Caret 2 starts
    # on row 1, Shift+Down to select to row 2. The two selections meet
    # at row 1 col 0 → merge to a single selection from row 0 to row 2.
    var editor = Editor(String("aaa\nbbb\nccc\nddd\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 0
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor._add_caret(Caret(1, 0, 0, 1, 0))
    var view = _view()
    # Shift+Down on both: c1 (1,0) anchor (0,0); c2 (2,0) anchor (1,0).
    _ = editor.handle_key(Event.key_event(KEY_DOWN, MOD_SHIFT), view)
    # Touch at (1,0) → merge.
    assert_equal(editor.caret_count(), 1)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 0)
    assert_equal(editor.selections[0].anchor_row, 0)
    assert_equal(editor.selections[0].anchor_col, 0)


def test_paste_broadcasts_to_every_caret() raises:
    # A clipboard that doesn't line up with the caret count lands whole
    # at every caret.
    var editor = Editor(String("abc\nabc\nabc\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    editor.paste_text(String("XY"))
    assert_equal(editor.buffer.line(0), String("aXYbc"))
    assert_equal(editor.buffer.line(1), String("aXYbc"))
    assert_equal(editor.buffer.line(2), String("aXYbc"))
    assert_equal(editor.caret_count(), 3)
    for selection in editor.selections:
        assert_equal(selection.col, 3)


def test_paste_two_carets_same_row_shifts_correctly() raises:
    # Both carets on one row: the second one's column has to be shifted
    # by what the first caret's paste inserted ahead of it.
    var editor = Editor(String("abcdef\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(0, 4, 4, 0, 4))
    editor.paste_text(String("XY"))
    assert_equal(editor.buffer.line(0), String("aXYbcdXYef"))
    assert_equal(editor.caret_count(), 2)
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[1].col, 8)


def test_paste_replaces_each_carets_selection() raises:
    var editor = Editor(String("foo bar\nbaz qux\n"))
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 0
    editor.selections[0].row = 0
    editor.selections[0].col = 3
    editor._add_caret(Caret(1, 3, 3, 1, 0))
    editor.paste_text(String("XY"))
    assert_equal(editor.buffer.line(0), String("XY bar"))
    assert_equal(editor.buffer.line(1), String("XY qux"))
    assert_false(editor.has_selection())


def test_paste_distributes_when_line_count_matches_caret_count() raises:
    # Three carets + a three-line clipboard: caret i gets line i, in
    # canonical top-to-bottom order.
    var editor = Editor(String("a\nb\nc\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    editor.paste_clipboard_text(String("1\n2\n3\n"))
    assert_equal(editor.buffer.line(0), String("a1"))
    assert_equal(editor.buffer.line(1), String("b2"))
    assert_equal(editor.buffer.line(2), String("c3"))
    assert_equal(editor.caret_count(), 3)


def test_paste_multiline_broadcast_renumbers_lower_carets() raises:
    # Two carets, three clipboard lines → broadcast. The first caret's
    # paste adds rows, so the second caret has to be renumbered before
    # its own paste lands.
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    editor.paste_text(String("X\nY\nZ"))
    assert_equal(editor.buffer.line(0), String("aX"))
    assert_equal(editor.buffer.line(1), String("Y"))
    assert_equal(editor.buffer.line(2), String("Zaa"))
    assert_equal(editor.buffer.line(3), String("bbb"))
    assert_equal(editor.buffer.line(4), String("cX"))
    assert_equal(editor.buffer.line(5), String("Y"))
    assert_equal(editor.buffer.line(6), String("Zcc"))
    assert_equal(editor.caret_count(), 2)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 1)
    assert_equal(editor.selections[1].row, 6)
    assert_equal(editor.selections[1].col, 1)


def test_paste_line_clipboard_inserts_above_each_caret() raises:
    # A whole-line clipboard ("Z\n") with no selection keeps the
    # single-caret semantic per caret: the line goes in above, the caret
    # stays on its own text at the same column.
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    editor.paste_clipboard_text(String("Z\n"))
    assert_equal(editor.buffer.line(0), String("Z"))
    assert_equal(editor.buffer.line(1), String("aaa"))
    assert_equal(editor.buffer.line(2), String("Z"))
    assert_equal(editor.buffer.line(3), String("bbb"))
    assert_equal(editor.buffer.line(4), String("ccc"))
    assert_equal(editor.caret_count(), 2)
    assert_equal(editor.selections[0].row, 1)
    assert_equal(editor.selections[0].col, 1)
    assert_equal(editor.selections[1].row, 3)
    assert_equal(editor.selections[1].col, 1)


def test_undo_restores_extras_after_paste() raises:
    var editor = Editor(String("abc\nabc\n"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1
    editor.selections[0].anchor_row = 0
    editor.selections[0].anchor_col = 1
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    editor.paste_text(String("XY"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("abc"))
    assert_equal(editor.buffer.line(1), String("abc"))
    assert_equal(editor.caret_count(), 2)


def test_paste_empty_clipboard_with_carets_is_a_noop() raises:
    var editor = Editor(String("abc\nabc\n"))
    editor._add_caret(Caret(1, 0, 0, 1, 0))
    editor.paste_text(String(""))
    assert_equal(editor.buffer.line(0), String("abc"))
    assert_false(editor.undo())


def _select_names_before_colon() raises -> Editor:
    """A block of ``    name: 0,`` rows with a caret on each selecting
    ``name`` — what a block edit plus a word-extend produces. Non-ASCII
    names, so the byte columns differ per row."""
    var editor = Editor(String("{\n    bygg: 0,\n    måleri: 0,\n    ventilation: 0,\n}\n"))
    editor.selections[0] = Caret(1, 8, 8, 1, 4)
    editor._add_caret(Caret(2, 11, 6, 2, 4))
    editor._add_caret(Caret(3, 15, 15, 3, 4))
    return editor^


def test_copy_joins_every_carets_selection() raises:
    var editor = _select_names_before_colon()
    assert_equal(editor.selection_text(), String("bygg\nmåleri\nventilation"))
    # Copy leaves the carets alone, so a paste can go straight back.
    editor.copy_to_clipboard()
    assert_equal(editor.caret_count(), 3)


def test_copy_keeps_line_per_caret_with_empty_selection() raises:
    # A caret with nothing selected still contributes a (blank) line, so
    # the copy distributes back one line per caret.
    var editor = _select_names_before_colon()
    editor.selections[1] = Caret(2, 4, 4, 2, 4)
    assert_equal(editor.selection_text(), String("bygg\n\nventilation"))


def test_cut_removes_every_carets_selection() raises:
    var editor = _select_names_before_colon()
    editor.cut_to_clipboard()
    assert_equal(editor.buffer.line(1), String("    : 0,"))
    assert_equal(editor.buffer.line(2), String("    : 0,"))
    assert_equal(editor.buffer.line(3), String("    : 0,"))
    assert_equal(editor.caret_count(), 3)
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(2), String("    måleri: 0,"))


def test_copy_then_paste_over_same_carets_round_trips() raises:
    var editor = _select_names_before_colon()
    var text = editor.selection_text()
    editor.paste_clipboard_text(text)
    assert_equal(editor.buffer.line(1), String("    bygg: 0,"))
    assert_equal(editor.buffer.line(2), String("    måleri: 0,"))
    assert_equal(editor.buffer.line(3), String("    ventilation: 0,"))


def test_copied_column_distributes_into_another_column() raises:
    var editor = _select_names_before_colon()
    var text = editor.selection_text()
    # Fresh carets just after each ``0`` — the copied names land one per row.
    editor.selections[0] = Caret(1, 11, 11, 1, 11)
    editor.clear_extra_carets()
    editor._add_caret(Caret(2, 14, 13, 2, 14))
    editor._add_caret(Caret(3, 18, 18, 3, 18))
    editor.paste_clipboard_text(text)
    assert_equal(editor.buffer.line(1), String("    bygg: 0bygg,"))
    assert_equal(editor.buffer.line(2), String("    måleri: 0måleri,"))
    assert_equal(editor.buffer.line(3), String("    ventilation: 0ventilation,"))


def test_copy_without_selection_takes_every_carets_line() raises:
    var editor = Editor(String("aaa\nbbb\nccc\n"))
    editor.selections[0] = Caret(0, 1, 1, 0, 1)
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    editor.copy_to_clipboard()
    assert_equal(editor._line_copy_text, String("aaa\nccc\n"))
    assert_equal(editor.caret_count(), 2)
    # Pasting it back over the same carets duplicates each caret's line
    # above it, rather than splicing the lines in mid-row.
    editor.paste_clipboard_text(String("aaa\nccc\n"))
    assert_equal(editor.buffer.line(0), String("aaa"))
    assert_equal(editor.buffer.line(1), String("aaa"))
    assert_equal(editor.buffer.line(2), String("bbb"))
    assert_equal(editor.buffer.line(3), String("ccc"))
    assert_equal(editor.buffer.line(4), String("ccc"))
    assert_equal(editor.selections[0].row, 1)
    assert_equal(editor.selections[1].row, 4)


def test_cut_without_selection_removes_every_carets_line() raises:
    var editor = Editor(String("aaa\nbbb\nccc\nddd"))
    editor.selections[0] = Caret(0, 1, 1, 0, 1)
    editor._add_caret(Caret(2, 1, 1, 2, 1))
    editor.cut_to_clipboard()
    assert_equal(editor.buffer.line_count(), 2)
    assert_equal(editor.buffer.line(0), String("bbb"))
    assert_equal(editor.buffer.line(1), String("ddd"))
    assert_equal(editor.caret_count(), 2)
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[1].row, 1)
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(2), String("ccc"))


def test_linked_ranges_from_an_older_buffer_dont_crash_typing() raises:
    # a range past the last line, one past its line's end, one inside "é"
    var editor = Editor(String("abc\nxy\néé"))
    var ranges = List[TextEditEntry]()
    ranges.append(TextEditEntry(0, 0, 0, 3, String("")))
    ranges.append(TextEditEntry(1, 0, 1, 3, String("")))
    ranges.append(TextEditEntry(2, 0, 2, 3, String("")))
    ranges.append(TextEditEntry(7, 0, 7, 3, String("")))
    editor.move_to(0, 3, False)
    editor.begin_linked_edit(ranges)
    _ = editor.handle_key(Event.key_event(UInt32(ord("Z"))), Rect(0, 0, 40, 10))
    assert_equal(editor.text_snapshot(), String("abcZ\nxyZ\néZé"))


def test_carets_are_kept_inside_the_buffer() raises:
    var editor = Editor(String("ab\né"))
    editor._add_caret(Caret(9, 9, 9, 9, 9))
    editor._add_caret(Caret(1, 1, 1, 1, 1))
    _ = editor.handle_key(Event.key_event(UInt32(ord("Z"))), Rect(0, 0, 40, 10))
    assert_equal(editor.text_snapshot(), String("Zab\nZéZ"))


def main() raises:
    setup_test_env()   # fake clipboard: the copy/cut tests mustn't touch the real one
    TestSuite.discover_tests[__functions_in_module()]().run()
