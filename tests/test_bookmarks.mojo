"""Line bookmarks (Edit ▸ Bookmarks, the Find dialog's Mark all): a bookmark
belongs to its line's text, so it has to follow that text through every
kind of edit, undo included, and the bulk commands have to stay one pass
over the rows."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.colors import LIGHT_MAGENTA
from turbokod.desktop import (
    Desktop, EDITOR_BOOKMARK_DELETE, EDITOR_BOOKMARK_INVERT,
    EDITOR_BOOKMARK_NEXT, EDITOR_BOOKMARK_TOGGLE, EDITOR_FIND,
)
from turbokod.editor import Editor, TextBuffer
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DELETE, KEY_ENTER, KEY_F2, MOD_ALT, MOD_CTRL,
    MOD_SHIFT,
)
from turbokod.geometry import Rect
from turbokod.search_options import SearchOptions, default_search_options
from turbokod.terminal import parse_input
from turbokod.window import Window
from support import _SCREEN, setup_test_env


comptime _VIEW = Rect(0, 0, 60, 20)


def _marked(buffer: TextBuffer) -> String:
    """The bookmarked rows as ``"0,3"``."""
    var out = String("")
    for row in range(buffer.line_count()):
        if buffer.is_marked(row):
            if len(out.as_bytes()) > 0:
                out += ","
            out += String(row)
    return out^


def _text(buffer: TextBuffer) -> String:
    var out = String("")
    for row in range(buffer.line_count()):
        if row:
            out += "|"
        out += buffer.line(row)
    return out^


def _editor(text: String, *rows: Int) -> Editor:
    var editor = Editor(text)
    for row in rows:
        editor.buffer.set_mark(row, True)
    return editor^


def _press(mut editor: Editor, key: UInt32, mods: UInt8 = 0):
    _ = editor.handle_key(Event.key_event(key, mods), _VIEW)


# --- the buffer ---------------------------------------------------------


def test_marks_cost_nothing_until_set_and_drop_when_the_last_goes() raises:
    var buffer = TextBuffer("a\nb\nc")
    assert_equal(len(buffer.marks), 0)
    buffer.set_mark(1, True)
    assert_equal(len(buffer.marks), 3)
    assert_equal(buffer.mark_count, 1)
    buffer.set_mark(1, True)
    assert_equal(buffer.mark_count, 1)
    buffer.set_mark(1, False)
    assert_equal(buffer.mark_count, 0)
    assert_equal(len(buffer.marks), 0)
    buffer.set_mark(7, True)
    buffer.set_mark(-1, True)
    assert_equal(buffer.mark_count, 0)


def test_rows_inserted_or_deleted_above_move_the_mark() raises:
    var buffer = TextBuffer("a\nb\nc\nd")
    buffer.set_mark(2, True)
    var rows = List[String]()
    rows.append(String("x"))
    rows.append(String("y"))
    buffer.insert_rows(1, rows^)
    assert_equal(_marked(buffer), "4")
    buffer.delete_rows(0, 3)
    assert_equal(_text(buffer), "b|c|d")
    assert_equal(_marked(buffer), "1")
    buffer.delete_rows(1, 1)
    assert_equal(_marked(buffer), "")
    assert_equal(len(buffer.marks), 0)


def test_enter_moves_the_mark_only_when_it_pushes_the_text_down() raises:
    var buffer = TextBuffer("abc\ndef")
    buffer.set_mark(0, True)
    _ = buffer.split(0, 3)   # end of line: the new line below is empty
    assert_equal(_marked(buffer), "0")
    _ = buffer.split(0, 1)   # mid-line: the head keeps it
    assert_equal(_text(buffer), "a|bc||def")
    assert_equal(_marked(buffer), "0")
    _ = buffer.split(0, 0)   # start of line: the text moves down a row
    assert_equal(_text(buffer), "|a|bc||def")
    assert_equal(_marked(buffer), "1")


def test_joining_lines_keeps_the_mark_with_the_surviving_text() raises:
    var buffer = TextBuffer("one\ntwo\n\nfour")
    buffer.set_mark(1, True)
    # Backspace at the start of "two" joins it onto "one".
    _ = buffer.delete_before(1, 0)
    assert_equal(_text(buffer), "onetwo||four")
    assert_equal(_marked(buffer), "0")
    # A bookmarked empty line deleted from above takes its mark with it.
    var c = TextBuffer("x\n\ny")
    c.set_mark(1, True)
    c.delete_at(0, 1)
    assert_equal(_text(c), "x|y")
    assert_equal(_marked(c), "")


def test_deleting_a_whole_line_drops_its_mark_not_the_next_ones() raises:
    var editor = _editor(String("a\nb\nc\nd"), 1)
    editor.buffer.set_mark(3, True)
    # Select "b\n" — column 0 of row 1 to column 0 of row 2 — and delete.
    editor.move_to(1, 0, False)
    editor.move_to(2, 0, True)
    _press(editor, KEY_DELETE)
    assert_equal(_text(editor.buffer), "a|c|d")
    assert_equal(_marked(editor.buffer), "2")


def test_pasting_lines_at_the_start_of_a_line_pushes_its_mark_down() raises:
    var editor = _editor(String("a\nb\nc"), 1)
    editor.move_to(1, 0, False)
    editor.paste_text(String("x\ny\n"))
    assert_equal(_text(editor.buffer), "a|x|y|b|c")
    assert_equal(_marked(editor.buffer), "3")


def test_enter_and_backspace_through_the_editor() raises:
    var editor = _editor(String("first\nsecond"), 1)
    editor.move_to(0, 5, False)
    _press(editor, KEY_ENTER)
    assert_equal(_marked(editor.buffer), "2")
    editor.move_to(2, 0, False)
    _press(editor, KEY_BACKSPACE)
    assert_equal(_text(editor.buffer), "first|second")
    assert_equal(_marked(editor.buffer), "1")


# --- the commands -------------------------------------------------------


def test_toggle_marks_every_caret_line_once() raises:
    var editor = Editor(String("a\nb\nc\nd"))
    editor.move_to(1, 0, False)
    editor.add_caret_below()
    editor.toggle_bookmark()
    assert_equal(_marked(editor.buffer), "1,2")
    editor.toggle_bookmark()
    assert_equal(_marked(editor.buffer), "")


def test_mark_and_unmark_matching_lines() raises:
    var editor = Editor(String("Foo\nbar\nfoo bar\n\nbaz"))
    assert_equal(editor.mark_matching_lines(String("foo"), default_search_options(), True), 2)
    assert_equal(_marked(editor.buffer), "0,2")
    # Already-marked lines don't count again.
    assert_equal(editor.mark_matching_lines(String("bar"), default_search_options(), True), 1)
    assert_equal(_marked(editor.buffer), "0,1,2")
    assert_equal(editor.mark_matching_lines(String("bar"), default_search_options(), False), 2)
    assert_equal(_marked(editor.buffer), "0")
    # A zero-width regex match counts: ``^$`` marks the blank lines.
    var re = SearchOptions(False, False, True)
    assert_equal(editor.mark_matching_lines(String("^$"), re, True), 1)
    assert_equal(_marked(editor.buffer), "0,3")
    assert_equal(editor.mark_matching_lines(String(""), re, True), 0)


def test_invert_and_clear() raises:
    var editor = _editor(String("a\nb\nc"), 1)
    editor.invert_bookmarks()
    assert_equal(_marked(editor.buffer), "0,2")
    assert_equal(editor.bookmark_count(), 2)
    editor.invert_bookmarks()
    editor.invert_bookmarks()
    editor.clear_bookmarks()
    assert_equal(editor.bookmark_count(), 0)
    editor.invert_bookmarks()
    assert_equal(_marked(editor.buffer), "0,1,2")


def test_next_and_previous_wrap_around() raises:
    var editor = _editor(String("a\nb\nc\nd\ne"), 1, 3)
    editor.move_to(3, 0, False)
    assert_true(editor.goto_bookmark(True, _VIEW))
    assert_equal(editor.primary_caret().row, 1)
    assert_true(editor.goto_bookmark(True, _VIEW))
    assert_equal(editor.primary_caret().row, 3)
    assert_true(editor.goto_bookmark(False, _VIEW))
    assert_equal(editor.primary_caret().row, 1)
    assert_true(editor.goto_bookmark(False, _VIEW))
    assert_equal(editor.primary_caret().row, 3)
    editor.clear_bookmarks()
    assert_false(editor.goto_bookmark(True, _VIEW))


def test_bookmarked_text_is_whole_lines() raises:
    var editor = _editor(String("a\nb\nc"), 0, 2)
    assert_equal(editor.bookmarked_text(), String("a\nc\n"))
    editor.clear_bookmarks()
    assert_equal(editor.bookmarked_text(), String(""))


def test_delete_bookmarked_lines_and_undo_brings_them_back() raises:
    var editor = _editor(String("a\nb\nc\nd\ne"), 1, 2, 4)
    editor.move_to(3, 0, False)
    assert_equal(editor.delete_bookmarked_lines(), 3)
    assert_equal(_text(editor.buffer), "a|d")
    assert_equal(editor.bookmark_count(), 0)
    # The caret stayed on its line ("d").
    assert_equal(editor.primary_caret().row, 1)
    assert_true(editor.undo())
    assert_equal(_text(editor.buffer), "a|b|c|d|e")
    assert_equal(_marked(editor.buffer), "1,2,4")
    assert_true(editor.redo())
    assert_equal(_text(editor.buffer), "a|d")
    assert_equal(editor.bookmark_count(), 0)


def test_sorting_lines_takes_their_bookmarks_along() raises:
    # Else Delete bookmarked lines after a sort deletes other lines
    var editor = _editor(String("top\npear\nApple\nfig\nbanana"), 0, 1, 3)
    editor.move_to(1, 0, False)
    editor.move_to(4, 6, True)
    editor.sort_lines()
    assert_equal(_text(editor.buffer), "top|Apple|banana|fig|pear")
    assert_equal(_marked(editor.buffer), "0,3,4")
    assert_true(editor.undo())
    assert_equal(_marked(editor.buffer), "0,1,3")
    _ = editor.redo()
    assert_equal(editor.delete_bookmarked_lines(), 3)
    assert_equal(_text(editor.buffer), "Apple|banana")


def test_deleting_bookmarked_lines_keeps_the_caret_on_its_text() raises:
    # one bookmark is enough
    var editor = _editor(String("a\nb\nc\nd\ne"), 1)
    editor.move_to(3, 1, False)
    assert_equal(editor.delete_bookmarked_lines(), 1)
    assert_equal(_text(editor.buffer), "a|c|d|e")
    assert_equal(editor.primary_caret().row, 2)
    assert_equal(editor.primary_caret().col, 0)
    assert_false(editor.has_selection())
    # a change to save
    assert_true(editor.dirty)
    var two = _editor(String("a\nb\nc\nd\ne\nf"), 1, 2)
    two.move_to(4, 0, False)
    assert_equal(two.delete_bookmarked_lines(), 2)
    assert_equal(two.buffer.line(two.primary_caret().row), String("e"))
    var top = _editor(String("a\nb\nc"), 0)
    top.move_to(1, 0, False)
    _ = top.delete_bookmarked_lines()
    assert_equal(top.primary_caret().row, 0)
    # its own line gone: the line after it
    var on = _editor(String("a\nb\nc"), 1)
    on.move_to(1, 0, False)
    assert_equal(on.delete_bookmarked_lines(), 1)
    assert_equal(on.primary_caret().row, 1)
    assert_equal(on.buffer.line(1), String("c"))


def test_undo_with_bookmarks_after_a_line_added_or_taken_at_either_end() raises:
    var editor = _editor(String("a\nb\nc"), 0, 2)
    editor.move_to(2, 1, False)
    _press(editor, KEY_ENTER)
    assert_equal(_text(editor.buffer), "a|b|c|")
    assert_true(editor.undo())
    assert_equal(_text(editor.buffer), "a|b|c")
    assert_equal(_marked(editor.buffer), "0,2")
    editor.move_to(0, 0, False)
    _press(editor, KEY_ENTER)
    assert_equal(_marked(editor.buffer), "1,3")
    assert_true(editor.undo())
    assert_equal(_marked(editor.buffer), "0,2")
    assert_true(editor.redo())
    assert_equal(_text(editor.buffer), "|a|b|c")
    assert_equal(_marked(editor.buffer), "1,3")


def test_deleting_every_line_leaves_one_empty_line() raises:
    var editor = _editor(String("a\nb"), 0, 1)
    assert_equal(editor.cut_bookmarked_lines(), 2)
    assert_equal(editor.buffer.line_count(), 1)
    assert_equal(editor.buffer.line(0), String(""))


def test_read_only_buffers_copy_but_never_delete() raises:
    var editor = _editor(String("a\nb"), 0)
    editor.read_only = True
    assert_equal(editor.delete_bookmarked_lines(), 0)
    assert_equal(editor.cut_bookmarked_lines(), 1)
    assert_equal(_text(editor.buffer), "a|b")


def test_undo_keeps_bookmarks_set_after_the_edit_on_unchanged_lines() raises:
    var editor = Editor(String("a\nb\nc\nd"))
    editor.move_to(0, 1, False)
    _press(editor, KEY_ENTER)
    # Bookmarked after the edit, on a line the undo doesn't touch.
    editor.buffer.set_mark(4, True)
    assert_true(editor.undo())
    assert_equal(_text(editor.buffer), "a|b|c|d")
    assert_equal(_marked(editor.buffer), "3")


def test_bulk_commands_are_linear_on_a_big_file() raises:
    # Quadratic row shuffling would take minutes here.
    var text = String("")
    for number in range(200000):
        text += String("keep\n") if number % 2 == 0 else String("drop me\n")
    var editor = Editor(text)
    assert_equal(editor.mark_matching_lines(String("drop"), default_search_options(), True), 100000)
    editor.invert_bookmarks()
    editor.invert_bookmarks()
    assert_equal(len(editor.bookmarked_text().as_bytes()), 100000 * 8)
    assert_equal(editor.delete_bookmarked_lines(), 100000)
    assert_equal(editor.buffer.line_count(), 100001)
    assert_true(editor.undo())
    assert_equal(editor.bookmark_count(), 100000)


# --- painting -----------------------------------------------------------


def test_a_bookmarked_line_number_is_highlighted() raises:
    var editor = _editor(String("a\nb\nc"), 1)
    editor.line_numbers = True
    var canvas = Canvas(60, 20)
    editor.paint(canvas, _VIEW, True)
    assert_equal(canvas.get(0, 1).attr.bg, LIGHT_MAGENTA)
    assert_equal(canvas.get(0, 1).glyph, String("2"))
    assert_true(canvas.get(0, 0).attr.bg != LIGHT_MAGENTA)


def test_without_line_numbers_a_marker_column_appears_while_marked() raises:
    var editor = Editor(String("a\nb\nc"))
    editor.line_numbers = False
    var canvas = Canvas(60, 20)
    editor.paint(canvas, _VIEW, True)
    assert_equal(canvas.get(0, 1).glyph, String("b"))
    editor.buffer.set_mark(1, True)
    canvas = Canvas(60, 20)
    editor.paint(canvas, _VIEW, True)
    assert_equal(canvas.get(0, 1).attr.bg, LIGHT_MAGENTA)
    assert_equal(canvas.get(1, 1).glyph, String("b"))


# --- the desktop --------------------------------------------------------


def _desktop(text: String) -> Desktop:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 60, 20), text,
    ))
    return desktop^


def test_find_dialog_mark_all_and_unmark_all() raises:
    var desktop = _desktop(String("foo\nbar\nfoo bar\n"))
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.prompt.show_mark_buttons)
    desktop.prompt.input.set_text(String("foo"))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER, MOD_ALT), _SCREEN)
    assert_false(desktop.prompt.active)
    assert_equal(_marked(desktop.windows.windows[0].editor.buffer), "0,2")
    assert_equal(desktop.status_bar.message, String("Bookmarked 2 lines"))
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    desktop.prompt.input.set_text(String("bar"))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER, MOD_ALT | MOD_SHIFT), _SCREEN)
    assert_equal(_marked(desktop.windows.windows[0].editor.buffer), "0")
    # Plain Enter is still Find next.
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    desktop.prompt.input.set_text(String("bar"))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(_marked(desktop.windows.windows[0].editor.buffer), "0")
    assert_equal(desktop.windows.windows[0].editor.selection_text(), String("bar"))


def test_hotkeys_and_menu_actions_reach_the_editor() raises:
    var desktop = _desktop(String("a\nb\nc\nd\n"))
    desktop.windows.windows[0].editor.move_to(2, 0, False)
    _ = desktop.handle_event(Event.key_event(KEY_F2, MOD_CTRL), _SCREEN)
    assert_equal(_marked(desktop.windows.windows[0].editor.buffer), "2")
    desktop.windows.windows[0].editor.move_to(0, 0, False)
    _ = desktop.handle_event(Event.key_event(KEY_F2, MOD_ALT), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.primary_caret().row, 2)
    _ = desktop.dispatch_action(EDITOR_BOOKMARK_TOGGLE, _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.bookmark_count(), 0)
    _ = desktop.dispatch_action(EDITOR_BOOKMARK_NEXT, _SCREEN)
    assert_equal(desktop.status_bar.message, String("No bookmarks"))
    _ = desktop.dispatch_action(EDITOR_BOOKMARK_INVERT, _SCREEN)
    assert_equal(desktop.status_bar.message, String("5 bookmarked lines"))
    _ = desktop.dispatch_action(EDITOR_BOOKMARK_DELETE, _SCREEN)
    assert_equal(desktop.status_bar.message, String("Deleted 5 bookmarked lines"))
    assert_equal(desktop.windows.windows[0].editor.buffer.line_count(), 1)


# --- the terminal -------------------------------------------------------


def test_terminal_parses_modified_function_keys() raises:
    var event = parse_input(String("\x1b[12;5~"))[0]
    assert_equal(event.key, KEY_F2)
    assert_equal(event.mods, MOD_CTRL)
    event = parse_input(String("\x1b[1;3Q"))[0]
    assert_equal(event.key, KEY_F2)
    assert_equal(event.mods, MOD_ALT)
    event = parse_input(String("\x1b[1;4Q"))[0]
    assert_equal(event.mods, MOD_ALT | MOD_SHIFT)
    event = parse_input(String("\x1b[12~"))[0]
    assert_equal(event.key, KEY_F2)
    assert_equal(event.mods, UInt8(0))
    event = parse_input(String("\x1b[3;5~"))[0]
    assert_equal(event.key, KEY_DELETE)
    assert_equal(event.mods, MOD_CTRL)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
