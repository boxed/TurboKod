"""Markdown as styled lines, and the wrapped multi-line text area."""

from std.collections.list import List
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.canvas import Canvas
from turbokod.colors import (
    STYLE_BOLD, STYLE_ITALIC, STYLE_STRIKE, STYLE_UNDERLINE,
)
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DOWN, KEY_END, KEY_HOME, KEY_UP, MOD_META,
    MOD_SHIFT, MOUSE_BUTTON_LEFT,
)
from turbokod.geometry import Point, Rect
from turbokod.highlight import GrammarRegistry
from turbokod.markdown import RichLine, render_markdown
from turbokod.string_utils import byte_slice, text_cells
from turbokod.text_area import TextArea

from support import _canvas_row, _key, setup_test_env


def _render(text: String, width: Int = 60) -> List[RichLine]:
    var registry = GrammarRegistry()
    var out = render_markdown(text, width, registry)
    registry.release()
    return out^


def _styled(line: RichLine, style: UInt8) -> String:
    """The parts of ``line`` that have ``style``, joined with ``|``."""
    var out = String("")
    for ref run in line.runs:
        if (run.attr.style & style) != 0:
            if len(out.as_bytes()) > 0:
                out += "|"
            out += byte_slice(line.text, run.start, run.end)
    return out^


def test_inline_styles() raises:
    var lines = _render(String("a **bold** and *slanted* ~~gone~~ `x*y*z` snake_case_name"))
    assert_equal(len(lines), 1)
    assert_equal(lines[0].text, "a bold and slanted gone x*y*z snake_case_name")
    assert_equal(_styled(lines[0], STYLE_BOLD), "bold")
    assert_equal(_styled(lines[0], STYLE_ITALIC), "slanted")
    assert_equal(_styled(lines[0], STYLE_STRIKE), "gone")


def test_nested_and_unclosed_emphasis() raises:
    var lines = _render(String("**a *b***\n2 * 3 * 4\n**open\n\\*kept\\*"))
    assert_equal(lines[0].text, "a b")
    assert_equal(_styled(lines[0], STYLE_BOLD), "a |b")
    assert_equal(_styled(lines[0], STYLE_ITALIC), "b")
    assert_equal(lines[1].text, "2 * 3 * 4")
    assert_equal(lines[2].text, "**open")
    assert_equal(lines[3].text, "*kept*")


def test_links_keep_their_target() raises:
    var lines = _render(String("å see [the docs](https://example.com/a_(b)) now [x]"))
    assert_equal(lines[0].text, "å see the docs now [x]")
    assert_equal(len(lines[0].links), 1)
    ref link = lines[0].links[0]
    assert_equal(byte_slice(lines[0].text, link.start, link.end), "the docs")
    assert_equal(link.target, "https://example.com/a_(b)")
    assert_equal(_styled(lines[0], STYLE_UNDERLINE), "the docs")


def test_blocks() raises:
    var lines = _render(String("# Title\n\n- one\n  1. two\n> said\n---\nend"))
    assert_equal(lines[0].text, "Title")
    assert_equal(lines[0].attr.style & STYLE_BOLD, STYLE_BOLD)
    assert_equal(lines[1].text, "")
    assert_equal(lines[2].text, "• one")
    assert_equal(lines[2].hang, 2)
    assert_equal(lines[3].text, "  1. two")
    assert_equal(lines[3].hang, 5)
    assert_equal(lines[4].text, "│ said")
    assert_true(lines[5].text.startswith("───"))
    assert_equal(lines[6].text, "end")


def test_code_is_kept_and_colored() raises:
    var lines = _render(String("```python\ndef f():\n    return '**x**'\n```\nafter"))
    assert_equal(len(lines), 3)
    assert_equal(lines[0].text, "  def f():")
    assert_equal(lines[1].text, "      return '**x**'")
    assert_true(len(lines[0].runs) > 0)
    assert_equal(byte_slice(lines[0].text, lines[0].runs[0].start, lines[0].runs[0].end), "def")
    assert_equal(lines[2].text, "after")
    # Still being written: no closing fence yet.
    assert_equal(len(_render(String("```\na\nb"))), 2)


def test_table_lines_up() raises:
    var lines = _render(String("| Name | Size |\n|---|--:|\n| å `a|b` | 5 |\n| c | 120 |"))
    assert_equal(len(lines), 4)
    assert_equal(lines[0].text, "Name  │ Size")
    assert_equal(lines[1].text, "──────┼─────")
    assert_equal(lines[2].text, "å a|b │    5")
    assert_equal(lines[3].text, "c     │  120")


def test_wide_table_wraps_in_its_columns() raises:
    var lines = _render(String(
        "| Key | Meaning |\n|---|---|\n| a | some words that go on for a while |\n| b | short |"
    ), 24)
    for ref line in lines:
        assert_true(text_cells(line.text) <= 24, line.text)
    assert_true(lines[2].text.startswith("a   │ some words"))
    assert_true(lines[3].text.startswith("    │ "))


def test_text_area_moves_by_rows() raises:
    var area = TextArea()
    area.insert(String("hello world\r\nab\nlast line"))
    assert_equal(area.text(), "hello world\nab\nlast line")
    assert_equal(area.row_count(40), 3)
    _ = area.handle_key(_key(KEY_UP))
    assert_equal(area.field.cursor, 14)
    # The column is kept across the short row.
    _ = area.handle_key(_key(KEY_UP))
    assert_equal(area.field.cursor, 9)
    assert_false(area.handle_key(_key(KEY_UP)).consumed)
    _ = area.handle_key(_key(KEY_END))
    assert_equal(area.field.cursor, 11)
    _ = area.handle_key(_key(KEY_DOWN, MOD_META))
    assert_equal(area.field.cursor, 24)
    _ = area.handle_key(_key(KEY_HOME, MOD_SHIFT))
    assert_equal(area.field.selection_text(), "last line")


def test_text_area_wraps_and_scrolls() raises:
    var area = TextArea()
    area.insert(String("one two three\nfour"))
    var canvas = Canvas(20, 5)
    var rect = Rect(2, 1, 11, 3)
    assert_equal(area.row_count(9), 3)
    area.paint(canvas, rect, True)
    # Two rows, the caret's in view.
    assert_equal(_canvas_row(canvas, 1, 2, 7), "three")
    assert_equal(_canvas_row(canvas, 2, 2, 6), "four")
    var press = Event.mouse_event(Point(4, 1), MOUSE_BUTTON_LEFT, True)
    assert_true(area.handle_mouse(press))
    assert_equal(area.field.cursor, 10)
    _ = area.handle_key(_key(KEY_BACKSPACE))
    assert_equal(area.text(), "one two tree\nfour")


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
