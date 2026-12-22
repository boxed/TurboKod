"""Smart-select (Cmd+Up / Cmd+Down) tests for the editor.

Run with:
    ./run.sh tests/test_smart_select.mojo
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.editor import Editor
from turbokod.events import (
    Event, KEY_DOWN, KEY_RIGHT, KEY_UP, MOD_META, MOD_NONE, MOD_SHIFT,
)
from turbokod.geometry import Rect
from turbokod.highlight import Highlight, highlight_string_attr


comptime _VIEW = Rect(0, 0, 80, 24)


def _key(key: UInt32, mods: UInt8 = MOD_NONE) -> Event:
    return Event.key_event(key, mods)


def _set_caret(mut editor: Editor, row: Int, col: Int):
    editor.move_to(row, col, False)


def _selection(editor: Editor) -> Tuple[Int, Int, Int, Int]:
    """Normalize selection to (start_row, start_col, end_row, end_col)."""
    var anchor_row = editor.selections[0].anchor_row
    var anchor_col = editor.selections[0].anchor_col
    var cursor_row = editor.selections[0].row
    var cursor_col = editor.selections[0].col
    if (anchor_row > cursor_row) or (anchor_row == cursor_row and anchor_col > cursor_col):
        return (cursor_row, cursor_col, anchor_row, anchor_col)
    return (anchor_row, anchor_col, cursor_row, cursor_col)


def test_cmd_up_on_caret_selects_word() raises:
    var editor = Editor(String("hello world"))
    _set_caret(editor, 0, 2)  # in the middle of "hello"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 0)
    assert_equal(selection[2], 0); assert_equal(selection[3], 5)


def test_cmd_up_after_word_extends_to_dotted_path() raises:
    var editor = Editor(String("foo.bar.baz()"))
    _set_caret(editor, 0, 5)  # in "bar"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[1], 4); assert_equal(selection[3], 7)  # "bar"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[1], 0); assert_equal(selection[3], 11)  # "foo.bar.baz"


def test_cmd_up_inside_string_grows_to_quotes() raises:
    var editor = Editor(String("name = \"hello world\""))
    _set_caret(editor, 0, 9)  # inside "hello"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[1], 8); assert_equal(selection[3], 13)  # "hello"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # "hello world" interior
    assert_equal(selection[1], 8); assert_equal(selection[3], 19)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # include the quotes
    assert_equal(selection[1], 7); assert_equal(selection[3], 20)


def test_cmd_up_brackets_then_line_then_file() raises:
    var editor = Editor(String("a = [1, 2, 3]"))
    _set_caret(editor, 0, 8)  # on "2"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[1], 8); assert_equal(selection[3], 9)  # "2"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # bracket interior "1, 2, 3"
    assert_equal(selection[1], 5); assert_equal(selection[3], 12)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # bracket with brackets "[1, 2, 3]"
    assert_equal(selection[1], 4); assert_equal(selection[3], 13)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # whole line
    assert_equal(selection[1], 0); assert_equal(selection[3], 13)


def test_cmd_up_skips_brackets_inside_strings() raises:
    """Like bracket matching, smart-select's bracket step ignores a
    bracket inside a string: the ``)`` in ``")"`` doesn't close the
    call."""
    var editor = Editor(String("f(\")\", x)"))
    editor.highlights.append(Highlight(0, 2, 5, highlight_string_attr()))
    _set_caret(editor, 0, 7)  # on "x"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[1], 2); assert_equal(selection[3], 8)  # the call's arguments


def test_cmd_up_grows_to_indent_block_and_parent_block() raises:
    var editor = Editor(String("def f():\n    x = 1\n    y = 2\n\nz = 3\n"))
    _set_caret(editor, 1, 4)  # on "x"
    # word
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[0], 1); assert_equal(selection[1], 4)
    assert_equal(selection[2], 1); assert_equal(selection[3], 5)
    # line content
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 1); assert_equal(selection[1], 4)
    assert_equal(selection[2], 1); assert_equal(selection[3], 9)
    # whole line
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 1); assert_equal(selection[1], 0)
    assert_equal(selection[2], 1); assert_equal(selection[3], 9)
    # body block (rows 1..2)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 1); assert_equal(selection[2], 2)
    # parent block (def f line introducer + body)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[2], 2)


def test_cmd_down_rewinds_through_history() raises:
    var editor = Editor(String("hello world"))
    _set_caret(editor, 0, 2)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)  # word
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)  # line / file
    var grew = _selection(editor)
    _ = editor.handle_key(_key(KEY_DOWN, MOD_META), _VIEW)  # back to word
    var word = _selection(editor)
    assert_true(word[1] != grew[1] or word[3] != grew[3])
    assert_equal(word[1], 0); assert_equal(word[3], 5)
    _ = editor.handle_key(_key(KEY_DOWN, MOD_META), _VIEW)  # back to caret
    assert_false(editor.has_selection())
    assert_equal(editor.selections[0].col, 2)


def test_other_key_resets_smart_select_history() raises:
    var editor = Editor(String("hello world"))
    _set_caret(editor, 0, 2)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    # Pressing Right collapses the selection and breaks the smart-select run.
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    # Cmd+Down should now be a no-op rather than rewinding back.
    var before_col = editor.selections[0].col
    _ = editor.handle_key(_key(KEY_DOWN, MOD_META), _VIEW)
    assert_equal(editor.selections[0].col, before_col)


def test_cmd_down_with_empty_history_is_noop() raises:
    var editor = Editor(String("abc"))
    _set_caret(editor, 0, 1)
    _ = editor.handle_key(_key(KEY_DOWN, MOD_META), _VIEW)
    assert_equal(editor.selections[0].col, 1)
    assert_false(editor.has_selection())


def test_cmd_up_grows_through_nested_brackets() raises:
    var editor = Editor(String("foo(bar(x, y), z)"))
    _set_caret(editor, 0, 8)  # on "x"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[1], 8); assert_equal(selection[3], 9)  # "x"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # inner bracket interior "x, y"
    assert_equal(selection[1], 8); assert_equal(selection[3], 12)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # inner with brackets "(x, y)"
    assert_equal(selection[1], 7); assert_equal(selection[3], 13)
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    # outer interior "bar(x, y), z"
    assert_equal(selection[1], 4); assert_equal(selection[3], 16)


def test_cmd_up_grows_across_multiline_brackets() raises:
    var editor = Editor(String("foo(\n    a,\n    b,\n)"))
    _set_caret(editor, 1, 4)  # on "a"
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[0], 1); assert_equal(selection[1], 4)
    assert_equal(selection[2], 1); assert_equal(selection[3], 5)  # "a"
    # The enclosing bracket pair comes before the line steps, and it
    # crosses rows: its interior first, from after ``(`` up to ``)`` ...
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 4)
    assert_equal(selection[2], 3); assert_equal(selection[3], 0)
    # ... then with the brackets ...
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 3)
    assert_equal(selection[2], 3); assert_equal(selection[3], 1)
    # ... then the whole lines, here the whole file.
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 0)
    assert_equal(selection[2], 3); assert_equal(selection[3], 1)


def test_cmd_up_grows_existing_user_selection() raises:
    var editor = Editor(String("hello world"))
    # Manual selection of just "ell" via shift+right.
    _set_caret(editor, 0, 1)
    _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    var pre = _selection(editor)
    assert_equal(pre[1], 1); assert_equal(pre[3], 4)  # "ell"
    # Cmd+Up grows from the user's selection rather than starting over
    # at the caret. The word step is only for an empty selection, so the
    # first level that strictly contains "ell" is the line content.
    _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 0)
    assert_equal(selection[2], 0); assert_equal(selection[3], 11)


def test_cmd_up_at_whole_file_is_noop() raises:
    var editor = Editor(String("only"))
    _set_caret(editor, 0, 0)
    # Repeatedly press Cmd+Up; eventually we hit whole file.
    for _ in range(10):
        _ = editor.handle_key(_key(KEY_UP, MOD_META), _VIEW)
    var selection = _selection(editor)
    assert_equal(selection[0], 0); assert_equal(selection[1], 0)
    assert_equal(selection[2], 0); assert_equal(selection[3], 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
