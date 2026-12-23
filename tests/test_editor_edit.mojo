"""Editor text mutation: typing, cut/paste, brackets, folds.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.cell import Cell
from turbokod.colors import (
    BLUE, LIGHT_GREEN, LIGHT_RED, STYLE_UNDERLINE, STYLE_UNDERLINE_CURLY,
    YELLOW, CARET_BG, CARET_FG, EDITOR_BG, EDITOR_FG, SYN_IDENT, default_attr
)
from turbokod.editor import (
    Editor, _UNDO_STACK_BYTE_BUDGET, _UNDO_STACK_LIMIT,
    _UNDO_STACK_MIN_ENTRIES
)
from turbokod.kwarg_conceal import (
    build_concealed_segment, kwarg_conceal_ranges,
    kwarg_separator_for_extension
)
from turbokod.save_as_dialog import SaveAsDialog
from turbokod.desktop import Desktop
from turbokod.file_io import basename, read_file, write_file
from turbokod.git_changes import (
    GIT_CHANGE_ADDED, GIT_CHANGE_MODIFIED, GIT_CHANGE_NONE
)
from turbokod.search_options import SearchOptions
from turbokod.text_view import wrap_lines
from turbokod.lsp_dispatch import (
    CompletionItem, DIAGNOSTIC_SEVERITY_ERROR, DIAGNOSTIC_SEVERITY_HINT,
    DIAGNOSTIC_SEVERITY_WARNING, Diagnostic, TextEditEntry
)
from turbokod.highlight import (
    GrammarRegistry, Highlight, HighlightList, highlight_for_extension,
    highlight_keyword_attr, highlight_string_attr
)
from turbokod.posix import getenv_value, realpath, setenv_value, which
from turbokod.line_sort import sorted_lines_collated, sorted_lines_folded
from std.sys.info import CompilationTarget
from turbokod.spell import Speller, user_dict_path
from turbokod.config import WRAP_NONE, WRAP_SOFT
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DELETE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_HOME,
    KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_TAB, KEY_UP, MOD_ALT,
    MOD_CTRL, MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE,
    MOUSE_BUTTON_RIGHT
)
from turbokod.geometry import Point, Rect
from turbokod.window import Window

from support import (
    _sorted_highlights, _key, _spell_with_dict, _temp_path, _VIEW, setup_test_env,
)


def test_editor_fold_collapse() raises:
    """Collapsing a fold region hides its inner rows from the layout, makes
    vertical movement step over them, and snaps move_to off them; expanding
    restores. The start line stays visible."""
    var editor = Editor(String("a\nb\nc\nd\ne\nf"))  # lines 0..5
    var regions = List[TextEditEntry]()
    regions.append(TextEditEntry(1, 0, 3, 0, String("")))  # fold lines 1..3
    editor.set_fold_regions(regions^)
    assert_true(not editor._is_row_hidden(2))      # not folded yet
    editor.toggle_fold_at(1)                        # collapse
    assert_true(not editor._is_row_hidden(1))      # start stays visible
    assert_true(editor._is_row_hidden(2))
    assert_true(editor._is_row_hidden(3))
    assert_true(not editor._is_row_hidden(4))
    # move_to onto a hidden row snaps up to the fold start.
    editor.move_to(2, 0, False)
    assert_equal(editor.selections[0].row, 1)
    # Down-arrow from the start steps over the collapsed body to line 4.
    editor.move_to(1, 0, False)
    editor._move_down(False, 80)
    assert_equal(editor.selections[0].row, 4)
    # Up-arrow from line 4 steps back over the body to the start (1).
    editor._move_up(False, 80)
    assert_equal(editor.selections[0].row, 1)
    # The layout omits hidden rows 2 and 3.
    var layout = editor._layout_lines(10, 80)
    var saw2 = False
    var saw3 = False
    for ref segment in layout:
        if segment.line_index == 2:
            saw2 = True
        if segment.line_index == 3:
            saw3 = True
    assert_true(not saw2)
    assert_true(not saw3)
    # Expanding restores visibility.
    editor.toggle_fold_at(1)
    assert_true(not editor._is_row_hidden(2))


def test_editor_sticky_rows() raises:
    """Sticky scroll pins the enclosing-scope header chain (the lines whose
    leading indentation decreases step by step above the viewport top),
    outermost first. Pure indentation — no language parsing."""
    #  0 class A:
    #  1     def f():
    #  2         x = 1
    #  3         y = 2
    #  4
    #  5     def g():
    #  6         z = 3
    var editor = Editor(
        String("class A:\n    def f():\n        x = 1\n        y = 2\n")
        + String("\n    def g():\n        z = 3")
    )
    # Inside f(): both the class and def headers stick, class first.
    var s3 = editor._sticky_rows(3, 5)
    assert_equal(len(s3), 2)
    assert_equal(s3[0], 0)
    assert_equal(s3[1], 1)
    # On the def line itself only the class encloses it.
    var s1 = editor._sticky_rows(1, 5)
    assert_equal(len(s1), 1)
    assert_equal(s1[0], 0)
    # Top-level line has nothing above it.
    assert_equal(len(editor._sticky_rows(0, 5)), 0)
    # A blank top line borrows the indent of the first real line below it.
    # Row 4 sits above ``def g`` (indent 4), so only the class encloses
    # that level — ``def f`` has already scrolled out of context.
    var s4 = editor._sticky_rows(4, 5)
    assert_equal(len(s4), 1)
    assert_equal(s4[0], 0)
    # Inside g(): class + g header, not the sibling f.
    var s6 = editor._sticky_rows(6, 5)
    assert_equal(len(s6), 2)
    assert_equal(s6[0], 0)
    assert_equal(s6[1], 5)
    # Budget caps the depth.
    assert_equal(len(editor._sticky_rows(3, 1)), 1)


def test_editor_sticky_rows_multiline() raises:
    """A multi-line logical line is grabbed in full: a ``def`` signature
    broken across rows, and an opener like ``target = (`` whose body sits
    below it. A dedented continuation (``):``) snaps back to its opener
    rather than being pinned on its own."""
    #  0 def f(
    #  1     a,
    #  2     b,
    #  3 ):
    #  4     x = (
    #  5         a
    #  6         + b
    #  7     )
    #  8     return x
    var editor = Editor(
        String("def f(\n    a,\n    b,\n):\n    x = (\n        a\n")
        + String("        + b\n    )\n    return x")
    )
    # Top at the body line ``return x`` (row 8): the whole broken
    # signature sticks — its picked dedent ``):`` snaps to ``def f(`` and
    # expands back down through ``):``.
    var s8 = editor._sticky_rows(8, 8)
    assert_equal(len(s8), 4)
    assert_equal(s8[0], 0)  # def f(
    assert_equal(s8[1], 1)  # a,
    assert_equal(s8[2], 2)  # b,
    assert_equal(s8[3], 3)  # ):
    # Top inside the ``x = (`` expression (row 6, ``+ b``): the signature
    # plus the full assignment expression stick.
    var s6 = editor._sticky_rows(6, 8)
    assert_equal(len(s6), 8)
    assert_equal(s6[0], 0)  # def f(
    assert_equal(s6[3], 3)  # ):
    assert_equal(s6[4], 4)  # x = (
    assert_equal(s6[5], 5)  # a
    assert_equal(s6[6], 6)  # + b
    assert_equal(s6[7], 7)  # )


def test_editor_sticky_scroll_paints_headers() raises:
    """Scrolled into a nested body, the sticky band overlays the top rows
    with the enclosing-scope headers and underlines the bottom row as a
    divider. Headless paint pass — guards the overlay against crashes /
    off-by-ones the pure ``_sticky_rows`` test can't reach."""
    var editor = Editor(
        String("class A:\n    def f():\n        x = 1\n        y = 2\n")
        + String("\n    def g():\n        z = 3")
    )
    editor.scroll_y = 3  # top visible buffer row is "        y = 2"
    var canvas = Canvas(40, 10)
    editor.paint(canvas, Rect(0, 0, 40, 10), False)
    # Row 0: "class A:" (outermost), row 1: "    def f():".
    assert_equal(canvas.get(0, 0).glyph, String("c"))
    assert_equal(canvas.get(6, 0).glyph, String("A"))  # "class " then A
    assert_equal(canvas.get(4, 1).glyph, String("d"))  # def, after 4-space indent
    # Bottom sticky row (y=1) carries the underline divider.
    assert_true((canvas.get(0, 1).attr.style & STYLE_UNDERLINE) != 0)
    # The row above the divider is not underlined.
    assert_true((canvas.get(0, 0).attr.style & STYLE_UNDERLINE) == 0)
    # Toggling sticky off leaves the scrolled content unobscured: row 0
    # shows the real top line "        y = 2", not the class header.
    editor.sticky_scroll = False
    var c2 = Canvas(40, 10)
    editor.paint(c2, Rect(0, 0, 40, 10), False)
    assert_equal(c2.get(8, 0).glyph, String("y"))


def test_editor_typing_and_arrows() raises:
    var editor = Editor(String("hello"))
    assert_equal(editor.selections[0].col, 0)
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].col, 5)
    _ = editor.handle_key(_key(UInt32(ord("!"))), _VIEW)
    assert_equal(editor.buffer.line(0), String("hello!"))
    assert_equal(editor.selections[0].col, 6)
    _ = editor.handle_key(_key(KEY_LEFT), _VIEW)
    assert_equal(editor.selections[0].col, 5)
    _ = editor.handle_key(_key(KEY_HOME), _VIEW)
    assert_equal(editor.selections[0].col, 0)


def test_editor_typing_non_ascii() raises:
    # Swedish å/ä/ö encode to 2 UTF-8 bytes each. Cursor columns are byte
    # offsets, so typing one must advance the cursor by 2 — a bare +1 left
    # the caret mid-codepoint and the next keystroke spliced bytes inside the
    # glyph. Regression for the macOS Swedish-keyboard report.
    var editor = Editor(String(""))
    _ = editor.handle_key(_key(UInt32(0xF6)), _VIEW)   # ö
    assert_equal(editor.buffer.line(0), String("ö"))
    assert_equal(editor.selections[0].col, 2)          # 2 bytes, not 1
    _ = editor.handle_key(_key(UInt32(ord("x"))), _VIEW)
    # x lands after the ö, not inside it.
    assert_equal(editor.buffer.line(0), String("öx"))
    assert_equal(editor.selections[0].col, 3)
    # Consecutive multi-byte inserts chain correctly.
    _ = editor.handle_key(_key(UInt32(0xE5)), _VIEW)   # å
    _ = editor.handle_key(_key(UInt32(0xE4)), _VIEW)   # ä
    assert_equal(editor.buffer.line(0), String("öxåä"))
    assert_equal(editor.selections[0].col, 7)
    # Emoji (U+1F600) is above the BMP Private Use Area and 4 UTF-8 bytes;
    # it must insert whole and advance the cursor by 4 (emoji-palette path).
    _ = editor.handle_key(_key(UInt32(0x1F600)), _VIEW)
    assert_equal(editor.buffer.line(0), String("öxåä😀"))
    assert_equal(editor.selections[0].col, 11)


def test_editor_typing_replaces_selection() raises:
    var editor = Editor(String("hello"))
    # Select first 4 chars
    for _ in range(4):
        _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    assert_equal(editor.selections[0].col, 4)
    _ = editor.handle_key(_key(UInt32(ord("X"))), _VIEW)
    assert_equal(editor.buffer.line(0), String("Xo"))
    assert_false(editor.has_selection())
    assert_equal(editor.selections[0].col, 1)


def test_editor_backspace_deletes_selection() raises:
    var editor = Editor(String("hello"))
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)         # cursor at 1
    for _ in range(3):
        _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    # selection covers "ell"
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(editor.buffer.line(0), String("ho"))
    assert_false(editor.has_selection())


def test_editor_diff_selection_copies_phantom_rows() raises:
    """In an inline-diff view, a selection spanning a change copies the
    removed (phantom) lines interleaved with the kept lines exactly as
    they're shown — so Cmd+C in review mode grabs the deleted code too."""
    # After-file: two kept rows. Two removed lines render between them as
    # phantoms anchored before row 1 (``diff_phantom_buckets[1]``).
    var editor = Editor(String("kept line\nkept line"))
    editor.diff_active = True
    editor.diff_phantom_text = List[String]()
    editor.diff_phantom_text.append(String("old deleted line"))
    editor.diff_phantom_text.append(String("another deleted"))
    editor.diff_phantom_buckets = List[List[Int]]()
    editor.diff_phantom_buckets.append(List[Int]())          # before row 0: none
    var bucket1 = List[Int]()
    bucket1.append(0)
    bucket1.append(1)
    editor.diff_phantom_buckets.append(bucket1^)             # before row 1
    editor.diff_phantom_buckets.append(List[Int]())          # at EOF: none
    # Select from the top of row 0 through the end of row 1.
    editor.move_to(0, 0, False)
    editor.move_to(1, len(editor.buffer.line(1).as_bytes()), True)
    assert_true(editor.has_selection())
    assert_equal(
        editor.selection_text(),
        String("kept line\nold deleted line\nanother deleted\nkept line"),
    )
    # Same buffer/selection without the diff view: only the real rows.
    editor.diff_active = False
    assert_equal(editor.selection_text(), String("kept line\nkept line"))


def test_editor_cut_whole_line_when_no_selection() raises:
    var editor = Editor(String("first\nsecond\nthird"))
    editor.move_to(1, 3, False)
    editor.cut_to_clipboard()
    assert_equal(editor.buffer.line_count(), 2)
    assert_equal(editor.buffer.line(0), String("first"))
    assert_equal(editor.buffer.line(1), String("third"))
    assert_equal(editor.selections[0].row, 1); assert_equal(editor.selections[0].col, 0)


def test_editor_cut_whole_line_only_line() raises:
    var editor = Editor(String("only line"))
    editor.move_to(0, 4, False)
    editor.cut_to_clipboard()
    assert_equal(editor.buffer.line_count(), 1)
    assert_equal(editor.buffer.line(0), String(""))
    assert_equal(editor.selections[0].row, 0); assert_equal(editor.selections[0].col, 0)


def test_editor_smart_indent_mirrors_previous_line() raises:
    var editor = Editor(String("    hello"))
    editor.move_to(0, 9, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    assert_equal(editor.buffer.line_count(), 2)
    assert_equal(editor.buffer.line(1), String("    "))
    assert_equal(editor.selections[0].row, 1); assert_equal(editor.selections[0].col, 4)


def test_editor_smart_indent_after_open_brace() raises:
    var editor = Editor(String("if (x) {"))
    editor.move_to(0, 8, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    assert_equal(editor.buffer.line(1), String("    "))
    assert_equal(editor.selections[0].col, 4)


def test_editor_smart_indent_after_colon() raises:
    var editor = Editor(String("    def foo():"))
    editor.move_to(0, 14, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    assert_equal(editor.buffer.line(1), String("        "))
    assert_equal(editor.selections[0].col, 8)


def test_editor_cut_selection() raises:
    var editor = Editor(String("hello world"))
    for _ in range(5):
        _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    var cut = editor.cut_selection()
    assert_equal(cut, String("hello"))
    assert_equal(editor.buffer.line(0), String(" world"))
    assert_false(editor.has_selection())


def test_editor_paste_text_single_line() raises:
    var editor = Editor(String("hello"))
    editor.move_to(0, 5, False)
    editor.paste_text(String(" world"))
    assert_equal(editor.buffer.line(0), String("hello world"))
    assert_equal(editor.selections[0].col, 11)


def test_editor_paste_text_multiline() raises:
    var editor = Editor(String("hello"))
    editor.move_to(0, 5, False)
    editor.paste_text(String("\nworld\nfoo"))
    assert_equal(editor.buffer.line_count(), 3)
    assert_equal(editor.buffer.line(0), String("hello"))
    assert_equal(editor.buffer.line(1), String("world"))
    assert_equal(editor.buffer.line(2), String("foo"))
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 3)


def test_editor_paste_replaces_selection() raises:
    var editor = Editor(String("hello world"))
    for _ in range(5):
        _ = editor.handle_key(_key(KEY_RIGHT, MOD_SHIFT), _VIEW)
    editor.paste_text(String("HEY"))
    assert_equal(editor.buffer.line(0), String("HEY world"))
    assert_false(editor.has_selection())


def test_editor_goto_line() raises:
    var editor = Editor(String("a\nb\nc\nd\ne"))
    editor.goto_line(3)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 0)
    # Out-of-range clamps.
    editor.goto_line(99)
    assert_equal(editor.selections[0].row, 4)
    editor.goto_line(0)
    assert_equal(editor.selections[0].row, 0)


def test_editor_find_next() raises:
    var editor = Editor(String("foo bar foo baz"))
    var hit1 = editor.find_next(String("foo"))
    assert_true(hit1)
    # First hit at col 0 — but find_next searches *after* the cursor; with
    # cursor initially at (0,0) the implementation skips one column. So the
    # first hit is the match at col 8 ("foo baz"), selected with the caret
    # at its end, col 11.
    assert_equal(editor.selections[0].row, 0); assert_equal(editor.selections[0].col, 11)
    assert_equal(editor.selections[0].anchor_col, 8)
    assert_true(editor.has_selection())
    assert_equal(editor.selection_text(), String("foo"))
    # Wrap to the earlier match at col 0: caret at its end, col 3.
    var hit2 = editor.find_next(String("foo"))
    assert_true(hit2)
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[0].anchor_col, 0)


def test_editor_find_next_case_insensitive() raises:
    """Cc OFF (case_sensitive=False, the default) should match
    across letter case; Cc ON should require an exact byte match."""
    var editor = Editor(String("Foo bar FOO baz"))
    # Cc ON: case-sensitive — no lowercase "foo" exists, so miss.
    var sensitive = SearchOptions(True, False, False)
    var hit_sensitive = editor.find_next(String("foo"), sensitive)
    assert_true(not hit_sensitive)
    editor.move_to(0, 0, False)
    # Cc OFF: case-insensitive — hits "FOO" first, then wraps to "Foo".
    var insensitive = SearchOptions(False, False, False)
    var hit_first = editor.find_next(String("foo"), insensitive)
    assert_true(hit_first)
    assert_equal(editor.selection_text(), String("FOO"))
    var hit_second = editor.find_next(String("foo"), insensitive)
    assert_true(hit_second)
    assert_equal(editor.selection_text(), String("Foo"))


def test_editor_find_next_whole_word() raises:
    """Whole-word toggle should reject substring matches."""
    var editor = Editor(String("foobar foo bar"))
    var opts = SearchOptions(True, True, False)  # case-sensitive + whole-word
    var hit = editor.find_next(String("foo"), opts)
    assert_true(hit)
    # The substring at col 0 ("foobar") is not a whole word; the
    # whole-word "foo" sits at col 7, selected with the caret at its end,
    # col 10.
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].anchor_col, 7)


def test_editor_find_next_regex() raises:
    """Regex toggle should let the user write a real pattern.
    ``find_next`` skips the byte at the cursor (so a repeated press
    walks forward), so the first hit from cursor=(0,0) is the
    second token, not the first."""
    var editor = Editor(String("a1 b2 c3"))
    var opts = SearchOptions(True, False, True)  # case-sensitive regex
    var hit = editor.find_next(String("[a-c][0-9]"), opts)
    assert_true(hit)
    assert_equal(editor.selection_text(), String("b2"))


def test_editor_replace_all_case_insensitive() raises:
    var editor = Editor(String("Foo foo FOO"))
    var opts = SearchOptions(False, False, False)  # ci, no-word, no-regex
    var n = editor.replace_all(String("foo"), String("bar"), opts)
    assert_equal(n, 3)
    assert_equal(editor.buffer.line(0), String("bar bar bar"))


def test_editor_toggle_comment_single_line() raises:
    var editor = Editor(String("hello"))
    editor.toggle_comment()
    assert_equal(editor.buffer.line(0), String("// hello"))
    editor.toggle_comment()
    assert_equal(editor.buffer.line(0), String("hello"))


def test_editor_toggle_comment_selection() raises:
    var editor = Editor(String("a\nb\nc"))
    editor.move_to(0, 0, False)
    editor.move_to(2, 1, True)
    editor.toggle_comment()
    assert_equal(editor.buffer.line(0), String("// a"))
    assert_equal(editor.buffer.line(1), String("// b"))
    assert_equal(editor.buffer.line(2), String("// c"))
    editor.toggle_comment()
    assert_equal(editor.buffer.line(0), String("a"))
    assert_equal(editor.buffer.line(2), String("c"))


def test_editor_toggle_comment_excludes_row_selected_at_column_0() raises:
    # A line selection (Shift+Down, triple click) ends at column 0 of the
    # next row; that row isn't part of it, as for indent / dedent.
    var editor = Editor(String("a\nb\nc"))
    editor.move_to(0, 0, False)
    editor.move_to(2, 0, True)
    editor.toggle_comment()
    assert_equal(editor.buffer.line(0), String("// a"))
    assert_equal(editor.buffer.line(1), String("// b"))
    assert_equal(editor.buffer.line(2), String("c"))


def test_editor_toggle_comment_language_aware() raises:
    # Python: `# ` prefix derived from .py extension.
    var py = Editor(String("hello"))
    py.file_path = String("foo.py")
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("# hello"))
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("hello"))

    # SQL: `-- ` prefix.
    var sql = Editor(String("select 1"))
    sql.file_path = String("query.sql")
    sql.toggle_comment()
    assert_equal(sql.buffer.line(0), String("-- select 1"))
    sql.toggle_comment()
    assert_equal(sql.buffer.line(0), String("select 1"))

    # Rust: `// ` prefix — confirms the C-family path.
    var rs = Editor(String("let x = 1;"))
    rs.file_path = String("lib.rs")
    rs.toggle_comment()
    assert_equal(rs.buffer.line(0), String("// let x = 1;"))

    # Unknown extension falls back to `// `.
    var unknown = Editor(String("data"))
    unknown.file_path = String("file.xyz")
    unknown.toggle_comment()
    assert_equal(unknown.buffer.line(0), String("// data"))


def test_editor_toggle_comment_indented() raises:
    # Single line: prefix lands at the first non-whitespace column,
    # preserving the line's leading indent.
    var py = Editor(String("    foo()"))
    py.file_path = String("snippet.py")
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    # foo()"))
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    foo()"))


def test_editor_toggle_comment_common_indent() raises:
    # Multi-line: prefix uses the shared leading whitespace, so the
    # deeper inner line keeps its extra indent visible after the marker.
    var py = Editor(String("    foo()\n        bar()\n    baz()"))
    py.file_path = String("snippet.py")
    py.move_to(0, 0, False)
    py.move_to(2, 1, True)
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    # foo()"))
    assert_equal(py.buffer.line(1), String("    #     bar()"))
    assert_equal(py.buffer.line(2), String("    # baz()"))
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    foo()"))
    assert_equal(py.buffer.line(1), String("        bar()"))
    assert_equal(py.buffer.line(2), String("    baz()"))


def test_editor_toggle_comment_skips_blank_lines() raises:
    # Blank lines in the range are left untouched and don't block the
    # "all commented" vote — uncommenting still works around them.
    var py = Editor(String("    foo()\n\n    bar()"))
    py.file_path = String("snippet.py")
    py.move_to(0, 0, False)
    py.move_to(2, 1, True)
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    # foo()"))
    assert_equal(py.buffer.line(1), String(""))
    assert_equal(py.buffer.line(2), String("    # bar()"))
    py.toggle_comment()
    assert_equal(py.buffer.line(0), String("    foo()"))
    assert_equal(py.buffer.line(1), String(""))
    assert_equal(py.buffer.line(2), String("    bar()"))


def test_editor_toggle_case() raises:
    var editor = Editor(String("Hello World"))
    editor.move_to(0, 0, False)
    editor.move_to(0, 5, True)         # select "Hello"
    editor.toggle_case()
    assert_equal(editor.buffer.line(0), String("hELLO World"))


def test_editor_sort_lines() raises:
    # No selection: the whole buffer, case-insensitive and stable.
    var editor = Editor(String("pear\nApple\nbanana\napple\nBanana"))
    editor.sort_lines()
    assert_equal(editor.buffer.line(0), String("Apple"))
    assert_equal(editor.buffer.line(1), String("apple"))
    assert_equal(editor.buffer.line(2), String("banana"))
    assert_equal(editor.buffer.line(3), String("Banana"))
    assert_equal(editor.buffer.line(4), String("pear"))
    assert_true(editor.dirty)
    # Selection ending at column 0 excludes that trailing row.
    var ed2 = Editor(String("z\nc\nB\na"))
    ed2.move_to(1, 1, False)
    ed2.move_to(3, 0, True)
    ed2.sort_lines()
    assert_equal(ed2.buffer.line(0), String("z"))
    assert_equal(ed2.buffer.line(1), String("B"))
    assert_equal(ed2.buffer.line(2), String("c"))
    assert_equal(ed2.buffer.line(3), String("a"))
    # Undo restores the original order.
    _ = ed2.undo()
    assert_equal(ed2.buffer.line(1), String("c"))


def _words(text: String) -> List[String]:
    var out = List[String]()
    for w in text.split(" "):
        out.append(String(w))
    return out^


def _joined(rows: List[String]) -> String:
    var out = String("")
    for row_index in range(len(rows)):
        if row_index > 0:
            out += " "
        out += rows[row_index]
    return out^


def test_sort_lines_folded_is_unicode_case_insensitive() raises:
    """The fallback folds full Unicode case (``Ä`` == ``ä``, ``ß`` == ``ss``)
    and then orders by codepoint — so ``ä`` (U+E4) before ``å`` (U+E5),
    which is exactly why macOS collates instead."""
    var rows = _words(String("Öl apa Åsa ägg Zebra ÄPPLE Straße strasse"))
    assert_equal(
        _joined(sorted_lines_folded(rows)),
        String("apa Straße strasse Zebra ägg ÄPPLE Åsa Öl"),
    )


def test_sort_lines_collated_follows_the_locale() raises:
    comptime if not CompilationTarget.is_macos():
        return
    var rows = _words(String("Öl apa Åsa ägg Zebra ÄPPLE"))
    var swedish = sorted_lines_collated(rows, String("sv_SE"))
    assert_true(Bool(swedish))
    assert_equal(_joined(swedish.value()), String("apa Zebra Åsa ägg ÄPPLE Öl"))
    var de = sorted_lines_collated(rows, String("de_DE"))
    assert_true(Bool(de))
    assert_equal(_joined(de.value()), String("ägg apa ÄPPLE Åsa Öl Zebra"))


def test_editor_replace_all() raises:
    var editor = Editor(String("foo bar foo\nfoo\nbaz\n"))
    var n = editor.replace_all(String("foo"), String("XX"))
    assert_equal(n, 3)
    assert_true(editor.dirty)
    assert_equal(editor.buffer.line(0), String("XX bar XX"))
    assert_equal(editor.buffer.line(1), String("XX"))
    assert_equal(editor.buffer.line(2), String("baz"))
    # Replacing something absent reports zero.
    var ed2 = Editor(String("nothing to do"))
    assert_equal(ed2.replace_all(String("xxx"), String("yyy")), 0)
    assert_false(ed2.dirty)
    # Empty needle is a no-op (avoids infinite-loop semantics).
    assert_equal(editor.replace_all(String(""), String("Q")), 0)


def test_editor_replace_all_once_still_needs_saving() raises:
    var editor = Editor(String("a\nfoo\nb"))
    assert_equal(editor.replace_all(String("foo"), String("bar")), 1)
    assert_true(editor.dirty)


def test_editor_replace_all_keeps_the_caret_on_the_last_line() raises:
    var editor = Editor(String("foo\nfoo\nfoo bar"))
    editor.move_to(2, 7, False)
    assert_equal(editor.replace_all(String("foo"), String("X")), 3)
    assert_equal(editor.selections[0].row, 2)
    # the line got shorter under it
    assert_equal(editor.selections[0].col, 5)


def test_editor_replace_all_rehighlights_from_the_top() raises:
    var editor = Editor(String("foo\nbar\nfoo"))
    editor._highlight_dirty_row = editor.buffer.line_count()  # as after highlighting
    _ = editor.replace_all(String("foo"), String("X"))
    assert_equal(editor._highlight_dirty_row, 0)


def test_editor_replace_all_zero_width_regex() raises:
    var opts = SearchOptions(True, False, True)
    var editor = Editor(String("ab\n\ncd"))
    assert_equal(editor.replace_all(String("$"), String(";"), opts), 3)
    assert_equal(editor.buffer.line(0), String("ab;"))
    assert_equal(editor.buffer.line(1), String(";"))
    assert_equal(editor.buffer.line(2), String("cd;"))
    var ed2 = Editor(String("abc"))
    assert_equal(ed2.replace_all(String("x*"), String("-"), opts), 4)
    assert_equal(ed2.buffer.line(0), String("-a-b-c-"))
    # a step past an empty match must not land inside a character
    var ed3 = Editor(String("é😀b"))
    assert_equal(ed3.replace_all(String("x*"), String("-"), opts), 4)
    assert_equal(ed3.buffer.line(0), String("-é-😀-b-"))


def test_editor_replace_all_without_a_match_keeps_redo() raises:
    var editor = Editor(String("foo"))
    _ = editor.replace_all(String("foo"), String("bar"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("foo"))
    assert_equal(editor.replace_all(String("nope"), String("x")), 0)
    assert_true(editor.redo())
    assert_equal(editor.buffer.line(0), String("bar"))


def test_editor_replace_all_leaves_read_only_and_bad_patterns_alone() raises:
    var editor = Editor(String("foo"))
    editor.read_only = True
    assert_equal(editor.replace_all(String("foo"), String("bar")), 0)
    assert_equal(editor.buffer.line(0), String("foo"))
    editor.read_only = False
    assert_equal(editor.replace_all(String("(foo"), String("bar"), SearchOptions(True, False, True)), 0)
    assert_equal(editor.buffer.line(0), String("foo"))
    assert_false(editor.dirty)


def test_editor_uses_editorconfig_indent() raises:
    """Tab key respects ``indent_style`` / ``indent_size`` from editorconfig.
    The fixture sets ``[*.{c,h}]`` to ``indent_style=tab``, so opening a
    .c file under that tree should make Tab insert a literal tab. The
    fixture is copied into a temp dir so the test never writes into the
    checked-in tree."""
    var dir = _temp_path(String("_editorconfig_indent"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var config = dir + String("/.editorconfig")
    assert_true(write_file(
        config, read_file(String("tests/fixtures/editorconfig/.editorconfig")),
    ))
    var path = dir + String("/test_indent.c")
    assert_true(write_file(path, String("")))
    var editor = Editor.from_file(path)
    assert_equal(editor.editorconfig.indent_style, String("tab"))
    _ = editor.handle_key(_key(KEY_TAB), _VIEW)
    assert_equal(editor.buffer.line(0), String("\t"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((config + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_tab_indents_selected_lines() raises:
    """With a selection, Tab prepends one indent unit to every spanned
    line. A selection ending at column 0 of the next line excludes that
    trailing line — only the visibly-selected rows are touched."""
    var editor = Editor(String("alpha\nbeta\ngamma"))
    # Select from (0, 0) → (2, 0): rows 0 and 1, but not row 2.
    editor.move_to(0, 0, False)
    editor.move_to(2, 0, True)
    _ = editor.handle_key(_key(KEY_TAB), _VIEW)
    assert_equal(editor.buffer.line(0), String("    alpha"))
    assert_equal(editor.buffer.line(1), String("    beta"))
    assert_equal(editor.buffer.line(2), String("gamma"))


def test_editor_preserves_crlf_round_trip() raises:
    """Opening a CRLF file with no editorconfig and saving it again must
    produce the original bytes verbatim — otherwise every CRLF file we
    open would show a full-file diff on the next save."""
    var dir = _temp_path(String("_crlf"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var f_path = dir + String("/x.txt")
    var original = String("alpha\r\nbeta\r\ngamma\r\n")
    assert_true(write_file(f_path, original))
    var editor = Editor.from_file(f_path)
    # Detection: no editorconfig in this dir, so end_of_line should be
    # filled in from the file's actual bytes.
    assert_equal(editor.editorconfig.end_of_line, String("crlf"))
    # Buffer holds clean lines (no trailing '\r').
    assert_equal(editor.buffer.line(0), String("alpha"))
    assert_equal(editor.buffer.line(1), String("beta"))
    assert_equal(editor.buffer.line(2), String("gamma"))
    assert_true(editor.save())
    var got = read_file(f_path)
    assert_equal(got, original)
    _ = external_call["unlink", Int32]((f_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_rejects_modified_letter_typing() raises:
    """Alt+Q and Ctrl+Q (when delivered as printable letter + mod) must
    not be inserted into the buffer — they're commands, not text."""
    var editor = Editor(String("hello"))
    _ = editor.handle_key(Event.key_event(KEY_END), _VIEW)
    _ = editor.handle_key(_key(UInt32(ord("q")), MOD_ALT), _VIEW)
    assert_equal(editor.buffer.line(0), String("hello"))
    _ = editor.handle_key(_key(UInt32(ord("q")), MOD_CTRL), _VIEW)
    assert_equal(editor.buffer.line(0), String("hello"))
    # Plain shifted letters still work (they arrive pre-folded as 'Q').
    _ = editor.handle_key(_key(UInt32(ord("Q")), MOD_SHIFT), _VIEW)
    assert_equal(editor.buffer.line(0), String("helloQ"))


def test_editor_rename_multirow_refreshes_all_highlights() raises:
    """A rename that rewrites the symbol on several rows in place (no
    line-count change) must re-color *every* touched row, not just the
    topmost one.

    Regression: ``apply_text_edits`` (the code path LSP rename +
    formatting flow through) used to mark only the lowest edited row
    dirty with no high-water mark, so ``flush_highlights`` early-exited
    at the first edited row — whose post-stack rejoins the base
    trajectory immediately — and spliced stale, column-misaligned
    highlights over the renamed rows below it. The fix passes the
    highest edited row as the dirty high-water mark. After the rename
    the editor's highlights must equal a full retokenize of the buffer.
    """
    var path = _temp_path(String("_rename_hl.rs"))
    var src = String("fn main() {\n")
    src = src + String("    let a = 0;\n")
    src = src + String("    let foo = 1;\n")      # row 2
    src = src + String("    let b = 2;\n")
    src = src + String("    let c = foo + 42;\n")  # row 4
    src = src + String("}\n")
    assert_true(write_file(path, src))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    var speller = Speller()
    # Warm the per-editor incremental cache with a full pass.
    editor.flush_highlights(registry, speller)

    # Rename ``foo`` -> ``foobar`` (longer, so trailing highlights on the
    # lower row shift) at both occurrences: row 2 cols 8..11 and row 4
    # cols 12..15.
    var edits = List[TextEditEntry]()
    edits.append(TextEditEntry(2, 8, 2, 11, String("foobar")))
    edits.append(TextEditEntry(4, 12, 4, 15, String("foobar")))
    assert_true(editor.apply_text_edits(edits^))
    editor.flush_highlights(registry, speller)

    var incremental = _sorted_highlights(editor.highlights.to_list())
    var s_full = _sorted_highlights(highlight_for_extension(String("rs"), editor.buffer.lines))
    assert_equal(len(incremental), len(s_full))
    for highlight_index in range(len(incremental)):
        assert_equal(incremental[highlight_index].row, s_full[highlight_index].row)
        assert_equal(incremental[highlight_index].col_start, s_full[highlight_index].col_start)
        assert_equal(incremental[highlight_index].col_end, s_full[highlight_index].col_end)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_unscoped_text_paints_the_identifier_baseline() raises:
    """Cells that no scope claims must paint SYN_IDENT on EDITOR_BG
    (LIGHT_GREEN on BLUE under the default theme) —
    that's the "identifier" baseline. Variables and bare names in
    languages whose grammar doesn't tag every token (e.g. Python's
    ``def f(x): pass`` — neither ``f`` nor ``x`` get a scope) read
    as green identifiers instead of inheriting the brighter
    ``YELLOW`` baseline they used to.

    Regression: when the default was ``YELLOW`` everything not
    keyword / string / comment / number / operator looked like it
    was meant to stand out, which made unrecognized identifiers
    visually pop more than the keywords surrounding them.
    """
    var editor = Editor(String("hello world"))
    var canvas = Canvas(20, 3)
    # ``focused=False`` so the cursor block (CARET_FG on CARET_BG at
    # the cursor position) doesn't fight the default-attr probe.
    editor.paint(canvas, Rect(0, 0, 20, 3), False)
    # Column 0 of an unhighlighted, plain-text buffer must carry the
    # editor baseline: the reserved ``SYN_IDENT`` fg on ``EDITOR_BG``.
    # Under the default "Turbo C++ 3.0" theme these slots resolve to the
    # classic LIGHT_GREEN-on-BLUE RGB, so the look is unchanged; the
    # indices differ because a theme can now retint them independently.
    assert_equal(canvas.get(0, 0).attr.fg, SYN_IDENT)
    assert_equal(canvas.get(0, 0).attr.bg, EDITOR_BG)
    # Past EOL the trailing fill cells must also be the new default.
    assert_equal(canvas.get(15, 0).attr.fg, SYN_IDENT)
    assert_equal(canvas.get(15, 0).attr.bg, EDITOR_BG)


def test_editor_refreshes_highlights_after_edits() raises:
    """Newly typed text gets re-tokenized: typing ``fn`` produces a keyword
    highlight that wasn't there a moment ago.

    Editor.handle_key now defers the actual tokenization to the
    render path's ``flush_highlights`` call (so the shared
    ``GrammarRegistry`` doesn't have to thread through every edit
    method); we drive that explicitly with a local registry to read
    ``ed.highlights`` synchronously.
    """
    var path = _temp_path(String("_hl.mojo"))
    assert_true(write_file(path, String("\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    var speller = Speller()
    editor.flush_highlights(registry, speller)
    assert_true(len(editor.highlights) == 0)
    _ = editor.handle_key(_key(UInt32(ord("f"))), _VIEW)
    _ = editor.handle_key(_key(UInt32(ord("n"))), _VIEW)
    editor.flush_highlights(registry, speller)
    var saw_fn_keyword = False
    for highlight_index in range(len(editor.highlights)):
        var h = editor.highlights[highlight_index]
        if h.row == 0 and h.col_start == 0 and h.col_end == 2 \
                and h.attr == highlight_keyword_attr():
            saw_fn_keyword = True
    assert_true(saw_fn_keyword)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_paint_overlays_highlight_attr() raises:
    """The highlight attr lands on the right cells in the canvas after
    ``editor.paint``."""
    var path = _temp_path(String("_hlpaint.mojo"))
    assert_true(write_file(path, String("fn main():\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    var speller = Speller()
    editor.flush_highlights(registry, speller)
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    editor.paint(canvas, Rect(0, 0, 40, 5), False)
    # ``fn`` lives at columns 0–1 with the keyword attr.
    assert_true(canvas.get(0, 0).attr == highlight_keyword_attr())
    assert_true(canvas.get(1, 0).attr == highlight_keyword_attr())
    # The space and the ``main`` identifier aren't keywords.
    assert_false(canvas.get(2, 0).attr == highlight_keyword_attr())
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_paint_compresses_kwargs_off_caret_line() raises:
    """With ``compress_kwargs`` on, a ``foo(a=a, d=4)`` line that doesn't
    hold the caret renders ``foo(≡a, d=4)`` (label concealed, separator
    repainted as the distinct ``≡`` marker), while the identical line *under*
    the caret keeps its real text."""
    var path = _temp_path(String("_kwcompress.py"))
    assert_true(write_file(
        path, String("foo(a=a, d=4)\nfoo(a=a, d=4)\n"),
    ))
    var editor = Editor.from_file(path)
    editor.compress_kwargs = True
    var registry = GrammarRegistry()
    var speller = Speller()
    editor.flush_highlights(registry, speller)
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    # Caret stays at (0, 0) — row 0 is the active line.
    editor.paint(canvas, Rect(0, 0, 40, 5), True)
    # Row 0 (caret line) is expanded: real ``foo(a=a, ...``.
    assert_equal(canvas.get(4, 0).glyph, String("a"))
    assert_equal(canvas.get(5, 0).glyph, String("="))
    assert_equal(canvas.get(6, 0).glyph, String("a"))
    # Row 1 (no caret) is compressed: ``foo(≡a, ...`` — the label ``a`` is
    # gone, so the separator (repainted ``≡``) shifts left into its column.
    assert_equal(canvas.get(4, 1).glyph, String("≡"))
    assert_equal(canvas.get(5, 1).glyph, String("a"))
    assert_equal(canvas.get(6, 1).glyph, String(","))
    # And with the option off, row 1 renders its real text again.
    editor.compress_kwargs = False
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    editor.paint(canvas, Rect(0, 0, 40, 5), True)
    assert_equal(canvas.get(4, 1).glyph, String("a"))
    assert_equal(canvas.get(5, 1).glyph, String("="))
    assert_equal(canvas.get(6, 1).glyph, String("a"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_text_click_does_not_toggle_breakpoint() raises:
    # Click past the gutter — normal cursor placement, no toggle.
    var editor = Editor(String("alpha\nbeta\ngamma"))
    editor.line_numbers = True
    var event = Event.mouse_event(
        Point(5, 1), MOUSE_BUTTON_LEFT,
        pressed=True, motion=False, mods=0,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 5))
    assert_false(Bool(editor.consume_breakpoint_toggle()))
    assert_equal(editor.selections[0].row, 1)


def test_save_as_dialog_seeds_from_existing_path() raises:
    """``open(start_path)`` splits the path: directory feeds the listing,
    basename pre-fills the filename input, focus starts on the input.
    Listing must be dirs-only (the user is picking a folder)."""
    var dialog = SaveAsDialog()
    # Use ``./hello.mojo`` so the listing draws from the repo root —
    # which actually has subdirectories — making the dirs-only filter
    # observable. (The ``examples/`` directory has no subdirs, so a
    # filter test rooted there would pass vacuously.)
    dialog.open(String("./hello.mojo"))
    assert_true(dialog.active)
    assert_equal(dialog.filename.text, String("hello.mojo"))
    assert_equal(dialog.browser.dir, String("."))
    # The repo root has plain files (CLAUDE.md, run.sh, pixi.toml, …).
    # If the filter were broken, the listing would include them; we
    # require every entry to be a directory.
    var saw_real_entry = False
    for entry_index in range(len(dialog.browser.entries)):
        if dialog.browser.entries[entry_index] == String(".."):
            continue
        saw_real_entry = True
        assert_true(dialog.browser.entry_is_dir[entry_index])
    assert_true(saw_real_entry)


def test_save_as_dialog_typing_updates_filename() raises:
    var dialog = SaveAsDialog()
    dialog.open(String(""))
    assert_equal(dialog.filename.text, String(""))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("a"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("b"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord(".")), MOD_NONE))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("t"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("x"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("t"))))
    assert_equal(dialog.filename.text, String("ab.txt"))
    # Backspace deletes from the input while focus stays there.
    _ = dialog.handle_key(Event.key_event(KEY_BACKSPACE))
    assert_equal(dialog.filename.text, String("ab.tx"))


def test_save_as_dialog_enter_submits_joined_path() raises:
    var dialog = SaveAsDialog()
    dialog.open(String("examples/hello.mojo"))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    assert_equal(dialog.selected_path, String("examples/hello.mojo"))


def test_save_as_dialog_tab_focus_then_listing_navigation() raises:
    """Tab moves focus to the listing; Enter on the listing descends
    rather than submitting, since the user is still picking a folder."""
    var dialog = SaveAsDialog()
    dialog.open(String("examples/hello.mojo"))
    _ = dialog.handle_key(Event.key_event(KEY_TAB))
    # Up to ``..``, then Enter to ascend.
    _ = dialog.handle_key(Event.key_event(KEY_UP))
    assert_equal(dialog.browser.selected, 0)
    assert_equal(dialog.browser.entries[0], String(".."))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_false(dialog.submitted)
    # Tab back, then Enter — should submit at the new (parent) directory.
    _ = dialog.handle_key(Event.key_event(KEY_TAB))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    # ``..`` from "examples" lands on the project root (the cwd, made
    # absolute by the ascend); the path joins the new dir with the
    # unchanged filename.
    assert_equal(dialog.selected_path, realpath(String(".")) + String("/hello.mojo"))


def test_save_as_dialog_empty_filename_blocks_submit() raises:
    var dialog = SaveAsDialog()
    dialog.open(String(""))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_false(dialog.submitted)


def test_editor_sticky_col_down_through_short_line() raises:
    """Down-arrowing from a wide line through a short one and back to a wider
    one returns the cursor to the original column."""
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 11)
    assert_equal(editor.selections[0].desired_col, 11)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    # Line 1 ("ab") is 2 chars: cursor clamps but desired_col is preserved.
    assert_equal(editor.selections[0].row, 1)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].desired_col, 11)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    # Line 2 is 10 chars: cursor lands at min(11, 10) = 10. Desired untouched.
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 11)


def test_editor_sticky_col_up_through_short_line() raises:
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 10)
    _ = editor.handle_key(_key(KEY_UP), _VIEW)
    assert_equal(editor.selections[0].row, 1)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].desired_col, 10)
    _ = editor.handle_key(_key(KEY_UP), _VIEW)
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 10)


def test_editor_sticky_col_reset_by_left_arrow() raises:
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    assert_equal(editor.selections[0].desired_col, 11)
    _ = editor.handle_key(_key(KEY_LEFT), _VIEW)
    # Horizontal move resets the remembered column to wherever we end up.
    assert_equal(editor.selections[0].col, 1)
    assert_equal(editor.selections[0].desired_col, 1)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 1)


def test_editor_sticky_col_reset_by_right_arrow() raises:
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    # cursor (1, 2), desired 11. Right at end of line moves to start of next.
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 0)
    assert_equal(editor.selections[0].desired_col, 0)


def test_editor_sticky_col_reset_by_typing() raises:
    var editor = Editor(String("hello world\nab"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    assert_equal(editor.selections[0].desired_col, 11)
    _ = editor.handle_key(_key(UInt32(ord("X"))), _VIEW)
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[0].desired_col, 3)


def test_editor_sticky_col_reset_by_click() raises:
    var editor = Editor(String("hello world\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].desired_col, 11)
    var view = Rect(0, 0, 40, 10)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(3, 0), MOUSE_BUTTON_LEFT, True, False),
        view,
    )
    assert_equal(editor.selections[0].col, 3)
    assert_equal(editor.selections[0].desired_col, 3)


def test_editor_sticky_col_reset_by_home_end() raises:
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)        # desired=11
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)       # row 1, col 2, desired 11
    _ = editor.handle_key(_key(KEY_HOME), _VIEW)
    assert_equal(editor.selections[0].col, 0)
    assert_equal(editor.selections[0].desired_col, 0)
    _ = editor.handle_key(_key(KEY_DOWN), _VIEW)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 0)


def test_editor_sticky_col_pageup_pagedown() raises:
    var editor = Editor(
        String("0123456789\n0123456789\nab\n0123456789\n0123456789\n0123456789")
    )
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].col, 10)
    var small_view = Rect(0, 0, 80, 3)
    _ = editor.handle_key(_key(KEY_PAGEDOWN), small_view)
    # PageDown jumps view-height (3) rows; the destination line is 10 chars long.
    assert_equal(editor.selections[0].row, 3)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 10)
    # Step back through the short line; sticky column survives.
    _ = editor.handle_key(_key(KEY_UP), small_view)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].desired_col, 10)
    _ = editor.handle_key(_key(KEY_PAGEUP), small_view)
    # PageUp from row 2 jumps to row 0 (clamped at 0).
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 10)


def test_editor_sticky_col_shift_down_keeps_anchor() raises:
    """Shift+Down should extend selection and use the sticky column too."""
    var editor = Editor(String("hello world\nab\nabcdefghij"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    _ = editor.handle_key(_key(KEY_DOWN, MOD_SHIFT), _VIEW)
    assert_true(editor.has_selection())
    assert_equal(editor.selections[0].row, 1)
    assert_equal(editor.selections[0].col, 2)
    assert_equal(editor.selections[0].anchor_row, 0)
    assert_equal(editor.selections[0].anchor_col, 11)
    assert_equal(editor.selections[0].desired_col, 11)
    _ = editor.handle_key(_key(KEY_DOWN, MOD_SHIFT), _VIEW)
    assert_equal(editor.selections[0].row, 2)
    assert_equal(editor.selections[0].col, 10)
    assert_equal(editor.selections[0].desired_col, 11)


def test_editor_left_right_steps_over_multibyte_codepoint() raises:
    """Arrow keys must move by whole UTF-8 codepoints — never park the
    cursor in the middle of a multi-byte sequence."""
    # "café" — bytes: c(0), a(1), f(2), é(3-4). 4 codepoints, 5 bytes.
    var editor = Editor(String("café"))
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    assert_equal(editor.selections[0].col, 3)        # at start of é
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    assert_equal(editor.selections[0].col, 5)        # past é, end of line (skipped 2 bytes)
    _ = editor.handle_key(_key(KEY_LEFT), _VIEW)
    assert_equal(editor.selections[0].col, 3)        # back over the whole codepoint
    _ = editor.handle_key(_key(KEY_LEFT), _VIEW)
    assert_equal(editor.selections[0].col, 2)        # ASCII step works as before


def test_editor_backspace_removes_whole_codepoint() raises:
    """Backspace at the end of a line containing é must remove all of é."""
    var editor = Editor(String("café"))
    _ = editor.handle_key(_key(KEY_END), _VIEW)
    assert_equal(editor.selections[0].col, 5)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(editor.buffer.line(0), String("caf"))
    assert_equal(editor.selections[0].col, 3)


def test_editor_delete_key_removes_whole_codepoint() raises:
    """Delete (forward) at the boundary before é must remove all of é and
    leave the buffer as valid UTF-8."""
    var editor = Editor(String("café"))
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)
    assert_equal(editor.selections[0].col, 3)
    _ = editor.handle_key(_key(KEY_DELETE), _VIEW)
    assert_equal(editor.buffer.line(0), String("caf"))
    assert_equal(editor.selections[0].col, 3)


def test_editor_set_hover_result_displays_only_for_current_word() raises:
    """A late hover response that doesn't match the word the mouse is
    currently dwelling on is dropped: the popup must not pop up at the
    wrong place after the user has moved to a different identifier."""
    var editor = Editor(String("foo bar\n"))
    var view = Rect(0, 0, 40, 5)
    var hover = Event.mouse_event(
        Point(1, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover, view)
    # Response matching the current candidate (word "foo" starts at 0)
    # is accepted.
    editor.set_hover_result(0, 0, String("int"))
    assert_equal(editor._hover_result_text, String("int"))
    # A response for a different position is silently dropped — would
    # otherwise float over the wrong identifier.
    editor.set_hover_result(0, 4, String("str"))
    assert_equal(editor._hover_result_text, String("int"))
    # Typing clears the popup so it doesn't float over fresh edits.
    var key = Event.key_event(KEY_RIGHT, MOD_NONE)
    _ = editor.handle_key(key, view)
    assert_equal(editor._hover_result_text, String(""))


def test_editor_set_completions_opens_popup() raises:
    """``set_completions`` flips the popup visible and parks items.
    An empty list closes (or stays closed) so a server response with
    zero matches doesn't paint an empty popup."""
    var editor = Editor(String("foo"))
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foo_bar"), String("foo_bar"), 6, String(""),
        String("foo_bar"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    items.append(CompletionItem(
        String("foo_baz"), String("foo_baz"), 6, String(""),
        String("foo_baz"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 0)
    assert_true(editor.completion_popup_visible)
    assert_equal(len(editor.completion_items), 2)
    assert_equal(editor.completion_selected, 0)
    editor.close_completion_popup()
    assert_false(editor.completion_popup_visible)
    # Empty list is treated as "close" — no stale state lingers.
    editor.set_completions(List[CompletionItem](), 0, 0)
    assert_false(editor.completion_popup_visible)


def test_editor_typing_word_char_stamps_autotrigger_request() raises:
    """Typing an identifier char (letter, digit, underscore) auto-stamps
    ``pending_completion_request`` so the desktop dispatches a fresh
    LSP query without the user having to press the completion key."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x66))  # 'f'
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var request = editor.consume_completion_request()
    assert_true(Bool(request))
    assert_equal(request.value().col, 1)
    # ``.`` is also a trigger so member-access pops up the popup.
    var second_event = Event.key_event(UInt32(0x2E))  # '.'
    _ = editor.handle_key(second_event, Rect(0, 0, 40, 5))
    var req2 = editor.consume_completion_request()
    assert_true(Bool(req2))


def test_editor_typing_non_word_char_skips_autotrigger() raises:
    """Typing punctuation that doesn't extend an identifier (space,
    ``(``, ``=``, …) must NOT auto-stamp a completion request — that
    would fire LSP queries on every keystroke."""
    var editor = Editor(String(""))
    var event = Event.key_event(UInt32(0x28))  # '('
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    var request = editor.consume_completion_request()
    assert_false(Bool(request))


def test_editor_typing_non_word_char_closes_visible_popup() raises:
    """A visible popup gets dismissed when the user types a char that
    doesn't extend the in-progress identifier (e.g. space)."""
    var editor = Editor(String(""))
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foo"), String("foo"), 6, String(""),
        String("foo"), False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 0)
    assert_true(editor.completion_popup_visible)
    var event = Event.key_event(UInt32(0x20))  # space
    _ = editor.handle_key(event, Rect(0, 0, 40, 5))
    assert_false(editor.completion_popup_visible)


def test_editor_show_no_completion_message_opens_unselectable_popup() raises:
    """``show_no_completion_message`` opens a popup with a single
    non-acceptable ``<no completion found>`` entry. Arrow keys must
    not move the highlight and Enter must dismiss without inserting."""
    var editor = Editor(String("foo"))
    editor.move_to(0, 3, False)
    editor.show_no_completion_message(0, 0)
    assert_true(editor.completion_popup_visible)
    assert_true(editor.completion_is_message)
    assert_equal(len(editor.completion_items), 1)
    assert_equal(
        editor.completion_items[0].label, String("<no completion found>"),
    )
    # Arrow keys are no-ops on a message popup.
    editor._completion_step(1)
    assert_equal(editor.completion_selected, 0)
    # Enter dismisses, does not insert anything.
    var ok = editor.accept_completion()
    assert_true(ok)
    assert_false(editor.completion_popup_visible)
    assert_false(editor.completion_is_message)
    assert_equal(editor.buffer.line(0), String("foo"))


def test_editor_set_diagnostics_builds_per_row_severity_index() raises:
    """``Editor.set_diagnostics`` populates ``diagnostic_lines`` so
    that each row carries the *winning* (lowest-numbered) severity.
    A row with both an error and a warning surfaces as Error; the
    minimap uses this index without re-walking the diagnostic list."""
    var editor = Editor(String("first\nsecond\nthird\nfourth"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 5, DIAGNOSTIC_SEVERITY_WARNING, String("warn"), String("test"),
    ))
    diagnostics.append(Diagnostic(
        1, 0, 1, 6, DIAGNOSTIC_SEVERITY_ERROR, String("err"), String("test"),
    ))
    diagnostics.append(Diagnostic(
        # Same row as the warning above — error must win.
        0, 1, 0, 4, DIAGNOSTIC_SEVERITY_ERROR, String("err2"), String("test"),
    ))
    diagnostics.append(Diagnostic(
        2, 0, 2, 5, DIAGNOSTIC_SEVERITY_HINT, String("hint"), String("test"),
    ))
    # Row 3 has no diagnostic; must stay clean.
    editor.set_diagnostics(diagnostics^)
    assert_equal(len(editor.diagnostic_lines), 4)
    assert_equal(editor.diagnostic_lines[0], DIAGNOSTIC_SEVERITY_ERROR)
    assert_equal(editor.diagnostic_lines[1], DIAGNOSTIC_SEVERITY_ERROR)
    assert_equal(editor.diagnostic_lines[2], DIAGNOSTIC_SEVERITY_HINT)
    assert_equal(editor.diagnostic_lines[3], 0)


def test_editor_minimap_kind_prioritizes_error_over_git_and_spell() raises:
    """An LSP error on a row outranks both an uncommitted-change marker
    and a spell flag on the same row — the user shouldn't have to scroll
    past whitespace edits to see real problems on the minimap."""
    var editor = Editor(String("alpha\nbeta\ngamma"))
    # Pretend git change + spell flag on row 0.
    var git = List[Int]()
    git.append(GIT_CHANGE_MODIFIED)
    git.append(GIT_CHANGE_NONE)
    git.append(GIT_CHANGE_NONE)
    editor.git_change_lines = git^
    var spell = List[Bool]()
    spell.append(True)
    spell.append(False)
    spell.append(False)
    editor.spell_lines = spell^
    # Error on the same row.
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 3, DIAGNOSTIC_SEVERITY_ERROR, String("e"), String("test"),
    ))
    editor.set_diagnostics(diagnostics^)
    # Error wins (kind=3) over git (1) and spell (2).
    var kind = editor._minimap_kind_in_slice(0, 1)
    assert_equal(kind, 3)
    # Also: an empty slice past the end returns 0 (clean).
    assert_equal(editor._minimap_kind_in_slice(2, 3), 0)


def test_editor_minimap_warning_outranks_git_change() raises:
    """Same priority test, one notch lower: warning beats git change."""
    var editor = Editor(String("a\nb"))
    var git = List[Int]()
    git.append(GIT_CHANGE_MODIFIED)
    git.append(GIT_CHANGE_NONE)
    editor.git_change_lines = git^
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 1, DIAGNOSTIC_SEVERITY_WARNING, String("w"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    assert_equal(editor._minimap_kind_in_slice(0, 1), 4)


def test_editor_minimap_hint_loses_to_spell() raises:
    """Hints sit at the bottom of the priority ladder so a 'consider
    renaming' message can't drown a real misspelling on the minimap."""
    var editor = Editor(String("a\nb"))
    var spell = List[Bool]()
    spell.append(True)
    spell.append(False)
    editor.spell_lines = spell^
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 1, DIAGNOSTIC_SEVERITY_HINT, String("h"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    # Spell (kind=2) beats hint (kind=6).
    assert_equal(editor._minimap_kind_in_slice(0, 1), 2)


def test_editor_right_click_in_gutter_emits_gutter_menu_request() raises:
    """Right-click anywhere in the gutter surfaces a gutter-menu request
    for the clicked row, breakpoint or not. A right-click in the text
    area doesn't."""
    var editor = Editor(String("a\nb\nc\nd\n"))
    editor.debug_gutter_width = 2
    var lines = List[Int]()
    lines.append(2)
    editor.breakpoint_lines = lines^
    var view = Rect(0, 0, 40, 6)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(0, 2), MOUSE_BUTTON_RIGHT, True, False), view,
    )
    var request = editor.consume_gutter_menu()
    assert_true(Bool(request))
    assert_equal(request.value().row, 2)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(1, 1), MOUSE_BUTTON_RIGHT, True, False), view,
    )
    request = editor.consume_gutter_menu()
    assert_true(Bool(request))
    assert_equal(request.value().row, 1)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(20, 1), MOUSE_BUTTON_RIGHT, True, False), view,
    )
    assert_false(Bool(editor.consume_gutter_menu()))


def test_editor_right_gutter_paints_gray_square_for_changes() raises:
    """When the file fits in the view, the right-edge column maps 1:1
    onto buffer rows: a gray ``■`` lands on each row whose status is
    ADDED or MODIFIED, and rows with no change leave the column blank."""
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    editor.git_changes_visible = True
    var marks = List[Int]()
    marks.append(GIT_CHANGE_ADDED)
    marks.append(GIT_CHANGE_NONE)
    marks.append(GIT_CHANGE_MODIFIED)
    editor.set_git_changes(marks^)
    assert_equal(editor._right_gutter(), 1)
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    editor.paint(canvas, Rect(0, 0, 40, 5), False)
    # Column 39 is the right gutter. Row 0 (ADDED) and row 2 (MODIFIED)
    # should carry the square; row 1 (NONE) is blank.
    assert_equal(canvas.get(39, 0).glyph, String("■"))
    # EDITOR_FG: the classic light gray under the default theme, but a slot
    # that keeps contrast against the editor surface in light themes too.
    assert_equal(canvas.get(39, 0).attr.fg, EDITOR_FG)
    assert_equal(canvas.get(39, 1).glyph, String(" "))
    assert_equal(canvas.get(39, 2).glyph, String("■"))
    # When git-changes is off the right gutter is zero-width again.
    editor.invalidate_git_changes()
    assert_equal(editor._right_gutter(), 0)


def test_editor_paints_deletion_underscore_in_gutter() raises:
    """A pure-deletion marker paints a red ``_`` in the git-changes gutter
    column on the row above the removed run; rows with no deletion leave
    that column blank."""
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    editor.git_changes_visible = True
    var marks = List[Int]()
    marks.append(GIT_CHANGE_NONE)
    marks.append(GIT_CHANGE_NONE)
    marks.append(GIT_CHANGE_NONE)
    editor.set_git_changes(marks^)
    var deleted = List[Bool]()
    deleted.append(True)         # lines removed just below row 0
    deleted.append(False)
    deleted.append(False)
    editor.set_git_deletions(deleted^)
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    editor.paint(canvas, Rect(0, 0, 40, 5), False)
    # The git-changes column sits just after the line-number gutter (no
    # breakpoints → no dap column).
    var gutter_x = editor._line_number_gutter()
    assert_equal(canvas.get(gutter_x, 0).glyph, String("_"))
    assert_equal(canvas.get(gutter_x, 0).attr.fg, LIGHT_RED)
    # Row 1 has no deletion below it — gutter column blank there.
    assert_equal(canvas.get(gutter_x, 1).glyph, String(" "))


def test_editor_right_gutter_projects_full_file_when_scrolled() raises:
    """The right gutter is a minimap of the whole file, not of the
    visible region: scrolling past the changed line still paints the
    square at the projected screen row, computed off ``line_count`` and
    ``view.height()``. With 20 lines in a 5-row view, line 10 falls in
    the slice owned by screen row 2 — and that's where the square lands
    no matter where ``scroll_y`` sits."""
    var text = String("")
    for number in range(20):
        text = text + String("line") + String(number) + String("\n")
    var editor = Editor(text^)
    editor.git_changes_visible = True
    var marks = List[Int]()
    for row in range(20):
        marks.append(
            GIT_CHANGE_MODIFIED if row == 10 else GIT_CHANGE_NONE
        )
    editor.set_git_changes(marks^)
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    # Scroll deep into the file — the gutter must still anchor at the
    # whole-file projection, not at the visible window.
    editor.scroll_y = 15
    editor.paint(canvas, Rect(0, 0, 40, 5), False)
    # Slice owned by screen row 2 covers buffer rows [(2*20)/5 = 8,
    # (3*20)/5 = 12), which contains line 10.
    assert_equal(canvas.get(39, 2).glyph, String("■"))
    # Adjacent rows share no changed buffer line, so they stay blank.
    assert_equal(canvas.get(39, 1).glyph, String(" "))
    assert_equal(canvas.get(39, 3).glyph, String(" "))


def test_editor_invalidate_spell_drops_overlay_after_word_added() raises:
    """After ``Speller.add_user_word`` and ``Editor.invalidate_spell``,
    the next ``flush_highlights`` should clear the underline for the
    newly-accepted word — verifying the refresh hook actually loops
    back through ``_refresh_spell``."""
    var words = List[String]()
    words.append(String("hello"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_invalidate.py"))
    assert_true(write_file(path, String("# helo\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    assert_equal(len(editor.spell_highlights), 1)
    # Teach the speller about "helo", then ask the editor to redo
    # the spell pass on the next flush.
    var user_dictionary_file = user_dict_path()
    _ = external_call["unlink", Int32]((user_dictionary_file + String("\0")).unsafe_ptr())
    _ = speller.add_user_word(String("helo"))
    editor.invalidate_spell()
    editor.flush_highlights(registry, speller)
    assert_equal(len(editor.spell_highlights), 0)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((user_dictionary_file + String("\0")).unsafe_ptr())


def test_editor_spell_uses_curly_colored_underline_on_supported_terminal() raises:
    """When the host terminal advertises support (we spoof
    ``TERM_PROGRAM=iTerm.app``) the spell highlight leaves the
    foreground alone (the comment stays cyan on screen) and gets a
    separate curly red underline channel — the VS-Code-squiggle look."""
    # Force-detect support by setting iTerm2's env var (any other
    # supporting terminal's vars that happen to be set only agree), and
    # put the old value back afterwards.
    var old_term_program = getenv_value(String("TERM_PROGRAM"))
    _ = setenv_value(String("TERM_PROGRAM"), String("iTerm.app"))
    try:
        _check_spell_curly_underline()
    finally:
        if len(old_term_program.as_bytes()) > 0:
            _ = setenv_value(String("TERM_PROGRAM"), old_term_program)
        else:
            _ = external_call["unsetenv", Int32](
                String("TERM_PROGRAM\0").unsafe_ptr(),
            )


def _check_spell_curly_underline() raises:
    var words = List[String]()
    words.append(String("hello"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_curly.py"))
    assert_true(write_file(path, String("# helo\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    assert_equal(len(editor.spell_highlights), 1)
    var sh = editor.spell_highlights[0]
    # Curly + underline bits set, separate red underline color, and the
    # fg is not LIGHT_RED (paint keeps the cell's syntax color).
    assert_true((sh.attr.style & STYLE_UNDERLINE) != 0)
    assert_true((sh.attr.style & STYLE_UNDERLINE_CURLY) != 0)
    assert_equal(sh.attr.underline_color, Int16(LIGHT_RED))
    assert_false(sh.attr.fg == LIGHT_RED)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_minimap_git_change_wins_over_spell_on_same_row() raises:
    """When a row has both an uncommitted change and a spelling issue,
    the right-side minimap projects the git change color (gray), not
    the spell color (yellow). Spell still paints inline as the
    underline; the gutter is reserved for the higher-priority signal."""
    var words = List[String]()
    words.append(String("hello"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_pri.py"))
    assert_true(write_file(path, String("# helo\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    # Force both signals on row 0.
    editor.git_change_lines = List[Int]()
    editor.git_change_lines.append(GIT_CHANGE_MODIFIED)
    assert_true(editor.spell_lines[0])
    var canvas = Canvas(40, 5)
    canvas.fill(Rect(0, 0, 40, 5), String(" "), default_attr())
    editor.paint(canvas, Rect(0, 0, 40, 5), False)
    # The right-edge cell on row 0 paints in the git-change color
    # (EDITOR_FG — the classic light gray under the default theme), not
    # the spell color (YELLOW).
    var squiggle = canvas.get(39, 0)
    assert_equal(squiggle.glyph, String("■"))
    assert_equal(squiggle.attr.fg, EDITOR_FG)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_minimap_click_scrolls_to_marked_line() raises:
    """Clicking on the right-edge minimap column should scroll the
    editor so the buffer row that owns the projected slice is visible
    (and place the cursor on it). With 20 lines in a 5-row view, the
    slice owned by screen row 2 covers buffer rows [8, 12); a left-
    click on column 39 / row 2 must golden-reveal buffer row 10 (the
    marked one) rather than fall through to the text-area handler."""
    var text = String("")
    for number in range(20):
        text = text + String("line") + String(number) + String("\n")
    var editor = Editor(text^)
    editor.git_changes_visible = True
    var marks = List[Int]()
    for row in range(20):
        marks.append(
            GIT_CHANGE_MODIFIED if row == 10 else GIT_CHANGE_NONE
        )
    editor.set_git_changes(marks^)
    editor.scroll_y = 0
    var view = Rect(0, 0, 40, 5)
    var click = Event.mouse_event(
        Point(39, 2), MOUSE_BUTTON_LEFT, True, False,
    )
    _ = editor.handle_mouse(click, view)
    # Cursor lands on the marked buffer row, scroll_y golden-reveals it.
    assert_equal(editor.selections[0].row, 10)
    assert_equal(editor.selections[0].col, 0)
    # 5-row view, golden line = int(5 * 0.38) = 1 → target = 10 - 1 = 9
    assert_equal(editor.scroll_y, 9)


def test_editor_minimap_hover_records_spell_word() raises:
    """A bare-hover event over a minimap row that carries a spelling
    issue should populate ``_minimap_hover_*`` with kind=2 and the
    offending word so the tooltip can render it. Hovering past the
    end of the line afterwards must clear the hover state again."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_hover.py"))
    assert_true(write_file(path, String("# helo world\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    assert_true(editor.spell_lines[0])
    var view = Rect(0, 0, 40, 5)
    # Bare hover (button=NONE, motion=True) on the minimap column on
    # row 0 — there's only the spell mark, so kind=2 and word=helo.
    var hover = Event.mouse_event(
        Point(39, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover, view)
    assert_equal(editor._tooltip_kind, 2)
    assert_equal(editor._tooltip_buf_row, 0)
    assert_equal(editor._tooltip_label, String("helo"))
    # Hover past end-of-line on a clean column — no spell underline
    # there and no minimap mark, so the state must clear. (A column
    # that falls *on* the spell word now keeps the tooltip alive
    # because in-text hover is wired up too — that's covered
    # separately by ``test_editor_text_hover_*``.)
    var hover_off = Event.mouse_event(
        Point(30, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover_off, view)
    assert_equal(editor._tooltip_kind, 0)
    assert_equal(editor._tooltip_buf_row, -1)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_minimap_hover_paints_tooltip() raises:
    """After a hover sets the spell-mark state, ``Editor.paint`` must
    overlay a tooltip box that includes the misspelled word so the user
    can read it."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_tip.py"))
    assert_true(write_file(path, String("# helo world\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    var view = Rect(0, 0, 40, 5)
    var hover = Event.mouse_event(
        Point(39, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover, view)
    var canvas = Canvas(40, 5)
    canvas.fill(view, String(" "), default_attr())
    editor.paint(canvas, view, False)
    # Pull the row of cells where the tooltip's label sits and concat
    # the glyphs into a string so we can search for the word.
    var row_text = String("")
    for x in range(view.b.x):
        row_text = row_text + canvas.get(x, 1).glyph
    assert_true(String("helo") in row_text)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_text_hover_over_diagnostic_records_kind_and_message() raises:
    """Hovering over a cell covered by a diagnostic underline (in the
    editor surface itself, not the minimap) must populate the same
    hover state the minimap-mark hover does so the tooltip can render.
    A warning at columns [3, 7) on row 0 → cursor at (3, 0) is on it;
    expect kind=4 and the diagnostic's message in ``_tooltip_label``."""
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 3, 0, 7, DIAGNOSTIC_SEVERITY_WARNING,
        String("unused identifier"), String("pyright"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 40, 5)
    var hover = Event.mouse_event(
        Point(3, 0), MOUSE_BUTTON_NONE, True, True,
    )
    _ = editor.handle_mouse(hover, view)
    assert_equal(editor._tooltip_kind, 4)
    assert_equal(editor._tooltip_buf_row, 0)
    assert_equal(
        editor._tooltip_label, String("[pyright] unused identifier"),
    )


def test_editor_text_hover_off_diagnostic_clears_state() raises:
    """A hover on a cell *outside* a diagnostic range (and not on a
    spell flag) clears the hover state — no stale tooltip lingers
    from a previous frame."""
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 3, 0, 7, DIAGNOSTIC_SEVERITY_ERROR, String("oops"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 40, 5)
    # First hover on the diagnostic so the state is non-empty.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(3, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 3)
    # Now hover one cell past the diagnostic's end (col 7 is exclusive).
    _ = editor.handle_mouse(
        Event.mouse_event(Point(8, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 0)


def test_editor_text_hover_picks_most_severe_diagnostic_on_overlap() raises:
    """When multiple diagnostics overlap a cell, the most severe one
    wins (lowest numeric severity = highest priority — error beats
    warning beats info beats hint)."""
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    # Hint covering cols [0, 12).
    diagnostics.append(Diagnostic(
        0, 0, 0, 12, DIAGNOSTIC_SEVERITY_HINT, String("hint"), String("t"),
    ))
    # Warning covering cols [3, 7).
    diagnostics.append(Diagnostic(
        0, 3, 0, 7, DIAGNOSTIC_SEVERITY_WARNING, String("warn"), String("t"),
    ))
    # Error at exactly col 5.
    diagnostics.append(Diagnostic(
        0, 5, 0, 6, DIAGNOSTIC_SEVERITY_ERROR, String("err"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 40, 5)
    # Cell 5 has all three: error must win.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(5, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 3)
    assert_equal(editor._tooltip_label, String("[t] err"))
    # Cell 4 has hint + warning but not error: warning wins.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(4, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 4)
    # Cell 10 has only the hint.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(10, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 6)


def test_editor_text_hover_over_spell_word_records_word() raises:
    """A hover over a misspelled word in the editor surface (not the
    minimap) must populate kind=2 and surface the offending word so
    the same tooltip the minimap uses can render. Confirms the
    text-area branch is wired for spell hits, not just diagnostics."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_text_spell_hover.py"))
    assert_true(write_file(path, String("# helo world\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    assert_true(editor.spell_lines[0])
    var view = Rect(0, 0, 40, 5)
    # Cell 4 is inside "helo" (line is "# helo world" → bytes 2..6).
    _ = editor.handle_mouse(
        Event.mouse_event(Point(4, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 2)
    assert_equal(editor._tooltip_buf_row, 0)
    assert_equal(editor._tooltip_label, String("helo"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_text_hover_past_eol_clears_state() raises:
    """Cells past the end of a buffer line don't carry a real cell
    (the row only has the visible glyphs); hover-tooltip should not
    fire there even when the row carries diagnostics earlier on."""
    var editor = Editor(String("ab"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 0, 0, 2, DIAGNOSTIC_SEVERITY_ERROR, String("e"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 40, 5)
    # Past EOL — no glyph to hover on.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(20, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 0)


def test_editor_text_hover_diagnostic_renders_tooltip() raises:
    """End-to-end: an in-text hover over a diagnostic range produces a
    visible tooltip box on the next paint, with the message in it.
    Mirrors the existing minimap-tooltip render test but exercises the
    text-area hover path."""
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 6, 0, 10, DIAGNOSTIC_SEVERITY_ERROR,
        String("unknown name"), String("pyright"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 60, 5)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(7, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 3)
    var canvas = Canvas(60, 5)
    canvas.fill(view, String(" "), default_attr())
    editor.paint(canvas, view, False)
    # Sweep the canvas for the message — an in-text hover puts the
    # tooltip on the row below the underline (above it when there is no
    # room). Walking the whole grid avoids guessing exactly which row the
    # layout pinned it to.
    var found = False
    for y in range(view.b.y):
        var row_text = String("")
        for x in range(view.b.x):
            row_text = row_text + canvas.get(x, y).glyph
        if String("unknown name") in row_text:
            found = True
            break
    assert_true(found)


def test_editor_text_hover_anchor_aligns_with_underline_left() raises:
    """The tooltip must sit one row below the underlined span with its
    left edge aligned to the underline's leftmost cell — not anchored
    at the cursor like the minimap-mark hover. Buffer ``alpha beta
    gamma``, diagnostic on bytes [6, 10) which renders the underline at
    screen cells 6..10. Hovering anywhere in that span (we pick cell 8)
    should park the anchor at (x=6, y=1) — the cell directly under the
    'b' of 'beta'."""
    var editor = Editor(String("alpha beta gamma"))
    var diagnostics = List[Diagnostic]()
    diagnostics.append(Diagnostic(
        0, 6, 0, 10, DIAGNOSTIC_SEVERITY_ERROR,
        String("oops"), String("t"),
    ))
    editor.set_diagnostics(diagnostics^)
    var view = Rect(0, 0, 60, 10)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(8, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 3)
    assert_true(editor._tooltip_below)
    # Anchor x = leftmost cell of underline (6); y = row directly below
    # the underline (0 + 1 = 1).
    assert_equal(editor._tooltip_x, 6)
    assert_equal(editor._tooltip_y, 1)


def test_editor_minimap_hover_keeps_above_left_anchor() raises:
    """Minimap-source hovers must keep their original above-left
    anchoring — the new below-the-underline behavior is text-area-only.
    A hover on the right-edge minimap column should leave
    ``_tooltip_below`` at False so paint uses the legacy
    placement."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_minimap_anchor.py"))
    assert_true(write_file(path, String("# helo world\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    var view = Rect(0, 0, 40, 5)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(39, 0), MOUSE_BUTTON_NONE, True, True),
        view,
    )
    assert_equal(editor._tooltip_kind, 2)
    assert_false(editor._tooltip_below)
    # Minimap path stores cursor pos verbatim.
    assert_equal(editor._tooltip_x, 39)
    assert_equal(editor._tooltip_y, 0)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_spell_noinspection_suppresses_next_line() raises:
    """A ``# noinspection SpellCheckingInspection`` comment must
    suppress spell underlines on the directive line itself (so the
    word ``noinspection`` doesn't get flagged) and on the following
    line (the IntelliJ "applies to next code element" semantic).
    Lines after the suppression window must still get flagged."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell_noinspect.py"))
    # Row 0: the directive, contains ``noinspection`` (12 lowercase
    # letters, would normally be flagged).
    # Row 1: a comment with a misspelling ``helo`` — must NOT flag.
    # Row 2: another comment with ``helo`` — must flag (out of window).
    assert_true(write_file(path, String(
        "# noinspection SpellCheckingInspection\n"
        + "# helo world\n"
        + "# helo world\n"
    )))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    # Exactly one underline highlight, on row 2.
    assert_equal(len(editor.spell_highlights), 1)
    var sh = editor.spell_highlights[0]
    assert_equal(sh.row, 2)
    # And spell_lines reflects that — only row 2 is marked.
    assert_false(editor.spell_lines[0])
    assert_false(editor.spell_lines[1])
    assert_true(editor.spell_lines[2])
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_spell_underlines_misspelled_word_in_comment() raises:
    """End-to-end: a misspelled word inside a ``#`` comment surfaces as
    a ``STYLE_UNDERLINE`` highlight at the right byte range, and the
    row gets marked in ``spell_lines`` so the minimap can project it."""
    # Dictionary is broad enough that only ``helo`` flags inside the
    # comment — ``hello`` and ``world`` are present.
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var path = _temp_path(String("_spell.py"))
    assert_true(write_file(path, String("# helo world hello\n")))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    # Exactly one underline highlight: for ``helo`` at bytes 2..6.
    assert_equal(len(editor.spell_highlights), 1)
    var sh = editor.spell_highlights[0]
    assert_equal(sh.row, 0)
    assert_equal(sh.col_start, 2)
    assert_equal(sh.col_end, 6)
    assert_true((sh.attr.style & STYLE_UNDERLINE) != 0)
    # Row 0 is marked as having a spell issue; row 1 (the empty
    # trailing line) is not.
    assert_true(len(editor.spell_lines) >= 1)
    assert_true(editor.spell_lines[0])
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_bracket_match_finds_pair_under_cursor() raises:
    """Cursor sitting on an opener returns the matching closer; same
    for a cursor sitting on a closer (scans backward)."""
    var editor = Editor(String("foo(bar)"))
    editor.selections[0].row = 0
    editor.selections[0].col = 3  # on '('
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    var p = m.value()
    assert_equal(p[0], 0); assert_equal(p[1], 3)
    assert_equal(p[2], 0); assert_equal(p[3], 7)
    editor.selections[0].col = 7  # on ')'
    var m2 = editor._find_bracket_match_at_cursor()
    assert_true(m2)
    var p2 = m2.value()
    assert_equal(p2[0], 0); assert_equal(p2[1], 7)
    assert_equal(p2[2], 0); assert_equal(p2[3], 3)


def test_editor_bracket_match_uses_char_just_behind_cursor() raises:
    """Cursor sitting *after* a bracket (typical caret-between-glyphs
    position) still matches the bracket immediately to its left."""
    var editor = Editor(String("foo(bar)"))
    editor.selections[0].row = 0
    editor.selections[0].col = 8  # one past the ')'
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    var p = m.value()
    assert_equal(p[1], 7)  # source = ')'
    assert_equal(p[3], 3)  # match = '('


def test_editor_bracket_match_respects_nesting() raises:
    """Inner pairs don't fool the outer scan and vice versa."""
    var editor = Editor(String("a(b(c)d)e"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1  # outer '('
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    var p = m.value()
    assert_equal(p[3], 7)  # outer ')'
    editor.selections[0].col = 3  # inner '('
    var m2 = editor._find_bracket_match_at_cursor()
    assert_true(m2)
    var p2 = m2.value()
    assert_equal(p2[3], 5)  # inner ')'


def test_editor_bracket_match_across_lines() raises:
    """Forward and backward scans cross row boundaries cleanly."""
    var editor = Editor(String("if (\n    foo,\n    bar,\n)"))
    editor.selections[0].row = 0
    editor.selections[0].col = 3  # '(' on row 0
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    var p = m.value()
    assert_equal(p[2], 3)  # ')' on row 3
    assert_equal(p[3], 0)


def test_editor_bracket_match_unbalanced_returns_none() raises:
    """Missing partner gives ``None`` — no false matches."""
    var editor = Editor(String("foo(bar"))
    editor.selections[0].row = 0
    editor.selections[0].col = 3  # unmatched '('
    var m = editor._find_bracket_match_at_cursor()
    assert_true(not m)


def test_editor_bracket_match_no_bracket_at_cursor() raises:
    """Cursor away from any bracket returns ``None``."""
    var editor = Editor(String("foo(bar)"))
    editor.selections[0].row = 0
    editor.selections[0].col = 1  # on 'o'
    var m = editor._find_bracket_match_at_cursor()
    assert_true(not m)


def test_editor_bracket_match_skips_brackets_in_strings() raises:
    """A ``(`` that lives inside a string highlight must be ignored
    by the matcher, so the outer ``(`` correctly pairs with the outer
    ``)``. We synthesize the string-scope highlights directly rather
    than running the tokenizer — keeps the test independent of which
    grammars are bundled."""
    # Source:    f("(", "z")
    # Cols:      0 1 2 3 4 5 6 7 8 9 10
    # The '(' inside the string literal at col 3 sits inside a string
    # span; the outer '(' at col 1 must match ')' at col 10, not the
    # inner one.
    var editor = Editor(String("f(\"(\", \"z\")"))
    # Mark both string literals as string-attr highlights.
    editor.highlights.append(Highlight(0, 2, 5, highlight_string_attr()))
    editor.highlights.append(Highlight(0, 7, 10, highlight_string_attr()))
    editor.selections[0].row = 0
    editor.selections[0].col = 1  # outer '('
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    var p = m.value()
    assert_equal(p[1], 1)
    assert_equal(p[3], 10)


def test_editor_bracket_match_through_the_row_index() raises:
    """With the row index built (as ``flush_highlights`` does), the string
    skip still applies — including when the highlights aren't in row
    order, which the overlay passes can leave them in."""
    var editor = Editor(String("x\nf(\"(\", \"z\")"))
    editor.highlights.append(Highlight(1, 7, 10, highlight_string_attr()))
    editor.highlights.append(Highlight(0, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(1, 2, 5, highlight_string_attr()))
    editor._index_highlights()
    var span = editor._highlight_rows(1)
    assert_equal(span[1] - span[0], 2)
    editor.selections[0].row = 1
    editor.selections[0].col = 1  # outer '('
    var m = editor._find_bracket_match_at_cursor()
    assert_true(m)
    assert_equal(m.value()[2], 1)
    assert_equal(m.value()[3], 10)
    # And from the closer, scanning back.
    editor.selections[0].col = 10
    var b = editor._find_bracket_match_at_cursor()
    assert_true(b)
    assert_equal(b.value()[3], 1)


def test_editor_row_index_skips_the_order_list_when_in_row_order() raises:
    """Highlights already in row order (a tokenizer's output) need no
    order list: a row's range indexes ``highlights`` directly. Out of
    order, or with a row outside the buffer, the list is built."""
    var editor = Editor(String("a\nb\nc"))
    editor.highlights.append(Highlight(0, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(2, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(2, 1, 2, highlight_string_attr()))
    editor._index_highlights()
    assert_equal(len(editor._highlight_order), 0)
    assert_true(editor._hl_indexed())
    var none = editor._highlight_rows(1)
    assert_equal(none[1] - none[0], 0)
    var two = editor._highlight_rows(2)
    assert_equal(two[1] - two[0], 2)
    assert_equal(editor._highlight_at(two[0]), 1)
    assert_equal(editor._highlight_at(two[0] + 1), 2)
    # A row past the end isn't indexed, so positions stop matching indices.
    editor.highlights = HighlightList()
    editor.highlights.append(Highlight(7, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(0, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(2, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(2, 1, 2, highlight_string_attr()))
    editor._index_highlights()
    assert_equal(len(editor._highlight_order), 3)
    var zero = editor._highlight_rows(0)
    assert_equal(editor._highlight_at(zero[0]), 1)
    # Out of row order.
    editor.highlights = HighlightList()
    editor.highlights.append(Highlight(2, 0, 1, highlight_string_attr()))
    editor.highlights.append(Highlight(0, 0, 1, highlight_string_attr()))
    editor._index_highlights()
    assert_equal(len(editor._highlight_order), 2)
    assert_equal(editor._highlight_at(editor._highlight_rows(0)[0]), 1)
    assert_equal(editor._highlight_at(editor._highlight_rows(2)[0]), 0)


def test_editor_bracket_match_source_inside_string_returns_none() raises:
    """If the source bracket itself sits inside a string scope, the
    matcher returns nothing — we don't want to confuse the user by
    matching across a literal."""
    var editor = Editor(String("f(\"(\", \"z\")"))
    editor.highlights.append(Highlight(0, 2, 5, highlight_string_attr()))
    editor.highlights.append(Highlight(0, 7, 10, highlight_string_attr()))
    editor.selections[0].row = 0
    editor.selections[0].col = 3  # '(' inside the string literal
    var m = editor._find_bracket_match_at_cursor()
    assert_true(not m)


def test_editor_paint_into_collapsed_view_draws_nothing() raises:
    """Maximizing the debug pane collapses the workspace to height 0,
    which gives editor windows a negative-height ``interior``. Painting
    into it must leave the canvas untouched — nothing of the editor may
    land outside its (empty) area.

    The guard that does this (an early return on an empty view) also
    keeps ``wrap_lines`` from walking the whole buffer every frame with
    ``max_rows = view.height() = -2`` (~200 ms on a multi-thousand-line
    file, pegging the main loop at 100 % CPU) — but that cost isn't
    observable here, only the drawing is."""
    var text = String("")
    for _ in range(2000):
        text = text + String(
            "the quick brown fox jumps over the lazy dog\n"
        )
    var editor = Editor(text^)
    var blank = Canvas(80, 24)
    # Negative height (b.y < a.y) is what window.interior() produces
    # when its outer rect collapses to height 0.
    var collapsed = Rect(1, 5, 50, 3)
    var canvas = Canvas(80, 24)
    editor.paint(canvas, collapsed, False)
    for y in range(24):
        for x in range(80):
            assert_true(canvas.get(x, y) == blank.get(x, y))
    # The same editor in a real area does draw, so the check above can
    # tell the difference.
    editor.paint(canvas, Rect(1, 5, 50, 8), False)
    assert_false(canvas.get(1, 5) == blank.get(1, 5))


def test_editor_smooth_scroll_region_and_overdraw() raises:
    """Native smooth-scroll core helpers (the terminal frontend never calls
    these, so this is the only coverage). ``scroll_regions`` reports the
    focused editor's interior + (sub, frac); ``smooth_begin`` gives the
    current/max position as visual-row coordinates; ``smooth_set`` applies a
    visual-row coordinate, clamped, splitting it into (scroll_y, sub, frac);
    ``paint_editor_region`` renders the body at the current scroll_y."""
    var text = String("")
    for number in range(200):
        text = text + String("line ") + String(number) + String("\n")
    var desktop = Desktop()
    desktop.windows.add(
        Window.editor_window(String("buf"), Rect(2, 3, 60, 20), text^)
    )
    var index = desktop.windows.focused
    desktop.windows.windows[index].editor.wrap_mode = WRAP_NONE
    var screen = Rect(0, 0, 80, 40)

    var regions = desktop.scroll_regions(screen)
    assert_equal(len(regions), 1)
    assert_equal(regions[0].window_index, index)
    # The region rect is exactly the (post-fit) window interior.
    var interior = desktop.windows.windows[index].interior()
    assert_equal(regions[0].interior.a.x, interior.a.x)
    assert_equal(regions[0].interior.b.y, interior.b.y)
    assert_equal(regions[0].sub, 0)
    assert_true(abs(regions[0].frac) < 0.001)

    # smooth_begin: at the top, current position is 0; max is the 201
    # buffer lines (200 + the empty one after the last newline) less the
    # 15 rows the interior shows.
    assert_equal(desktop.windows.windows[index].editor_view().height(), 15)
    var m = desktop.smooth_begin(index)
    assert_true(abs(m[0]) < 0.001)
    assert_true(abs(m[1] - 186.0) < 0.001)

    # smooth_set at visual row 10.4 -> scroll_y 10, sub 0 (no wrap), frac 0.4.
    desktop.smooth_set(index, 10.4)
    assert_equal(desktop.windows.windows[index].editor.scroll_y, 10)
    assert_equal(desktop.windows.windows[index].editor.scroll_sub, 0)
    assert_true(abs(desktop.windows.windows[index].editor.scroll_frac - 0.4) < 0.001)
    # Out-of-range clamps the anchor to max; the overshoot stays in frac.
    desktop.smooth_set(index, 1.0e9)
    assert_equal(desktop.windows.windows[index].editor.scroll_y, 186)
    assert_equal(desktop.windows.windows[index].editor.scroll_sub, 0)

    # Overdraw render at the current scroll_y. With scroll_y back at 10,
    # region row 0 carries buffer line 10 ("line 10").
    desktop.smooth_set(index, 10.0)
    var right_cols = interior.width()
    var right_rows = interior.height() + 2
    var canvas = Canvas(right_cols, right_rows)
    canvas.clear(default_attr())
    desktop.paint_editor_region(index, canvas, right_cols, right_rows, True)
    var row0 = String("")
    for x in range(right_cols):
        row0 = row0 + canvas.get(x, 0).glyph
    assert_true(String("line 10") in row0)


def test_editor_smooth_scroll_wrap_sub_row_anchor() raises:
    """Under soft wrap, the smooth-scroll anchor steps by *visual* rows, not
    buffer lines: a long line that wraps to several rows can be scrolled into
    partially (``scroll_sub`` > 0) instead of jumping a whole paragraph."""
    # First line wraps to many visual rows; the rest are short.
    var long = String("")
    for _ in range(60):
        long = long + String("wordy ")
    var text = long + String("\n")
    for number in range(50):
        text = text + String("short ") + String(number) + String("\n")
    var desktop = Desktop()
    desktop.windows.add(
        Window.editor_window(String("wrap"), Rect(2, 3, 40, 20), text^)
    )
    var index = desktop.windows.focused
    desktop.windows.windows[index].editor.wrap_mode = WRAP_SOFT
    var screen = Rect(0, 0, 60, 40)
    # Realize the layout (fit windows) so the interior width is set.
    _ = desktop.scroll_regions(screen)

    # The first buffer line occupies several visual rows at this width.
    var interior = desktop.windows.windows[index].interior()
    var content_w = interior.width() \
        - desktop.windows.windows[index].editor._total_gutter() \
        - desktop.windows.windows[index].editor._right_gutter()
    var first_rows = desktop.windows.windows[index].editor._line_visual_rows(
        0, content_w
    )
    assert_true(first_rows >= 3)

    # Scrolling to visual row 2 must land *inside* the first buffer line
    # (scroll_y still 0, sub == 2) — the per-visual-row anchoring that makes
    # wrapped smooth scroll possible.
    desktop.smooth_set(index, 2.0)
    assert_equal(desktop.windows.windows[index].editor.scroll_y, 0)
    assert_equal(desktop.windows.windows[index].editor.scroll_sub, 2)

    # Scrolling one visual row past the first line lands on buffer line 1,
    # sub 0.
    desktop.smooth_set(index, Float64(first_rows))
    assert_equal(desktop.windows.windows[index].editor.scroll_y, 1)
    assert_equal(desktop.windows.windows[index].editor.scroll_sub, 0)


def test_kwarg_conceal_basic_python() raises:
    # ``foo(a=a, b=b, d=4)`` hides exactly the two redundant labels (the
    # ``a`` before ``=a`` and the ``b`` before ``=b``); ``d=4`` is left
    # alone because the value isn't the label.
    # Separator selection by language: '=' for py/mojo, none for plain text.
    assert_equal(kwarg_separator_for_extension(String("py")), 0x3D)
    assert_equal(kwarg_separator_for_extension(String("mojo")), 0x3D)
    assert_equal(kwarg_separator_for_extension(String("txt")), -1)
    var line = String("foo(a=a, b=b, d=4)")
    var hide = kwarg_conceal_ranges(line, 0x3D, List[Tuple[Int, Int]]())
    assert_equal(len(hide), 2)
    # ``a`` is at byte 4..5 (just before the first '='), ``b`` at 9..10.
    assert_equal(hide[0][0], 4)
    assert_equal(hide[0][1], 5)
    assert_equal(hide[1][0], 9)
    assert_equal(hide[1][1], 10)


def test_kwarg_conceal_skips_statement_and_mismatch() raises:
    # Statement-level ``x = x`` is at paren depth 0 → never compressed.
    var statement = kwarg_conceal_ranges(
        String("x = x"), 0x3D, List[Tuple[Int, Int]](),
    )
    assert_equal(len(statement), 0)
    # Inside parens but the names differ → not compressed.
    var diff = kwarg_conceal_ranges(
        String("foo(a=b)"), 0x3D, List[Tuple[Int, Int]](),
    )
    assert_equal(len(diff), 0)


def test_kwarg_conceal_skips_strings_and_eq_eq() raises:
    # ``==`` comparison is not a keyword-arg separator.
    var comparison = kwarg_conceal_ranges(
        String("foo(a == a)"), 0x3D, List[Tuple[Int, Int]](),
    )
    assert_equal(len(comparison), 0)
    # A ``name=name`` that lives inside a string span is masked out.
    var line = String("foo('a=a')")
    var spans = List[Tuple[Int, Int]]()
    spans.append((4, 9))  # the quoted 'a=a'
    var hidden = kwarg_conceal_ranges(line, 0x3D, spans)
    assert_equal(len(hidden), 0)


def test_kwarg_conceal_skips_annotation_default() raises:
    # ``def f(request, name: str | None = None):`` must NOT conceal the
    # ``None`` before ``=``. That ``None`` is part of the type annotation
    # ``str | None`` — preceded by '|', not a keyword-argument boundary — so
    # comparing it against the default ``None`` is wrong.
    var line = String("def impersonate(request, name: str | None = None):")
    var hide = kwarg_conceal_ranges(line, 0x3D, List[Tuple[Int, Int]]())
    assert_equal(len(hide), 0)


def test_kwarg_conceal_swift_colon() raises:
    # Swift uses ':' — ``foo(a: a)`` hides the label ``a`` (byte 4..5),
    # leaving ``: a``.
    assert_equal(kwarg_separator_for_extension(String("swift")), 0x3A)
    var hide = kwarg_conceal_ranges(
        String("foo(a: a)"), 0x3A, List[Tuple[Int, Int]](),
    )
    assert_equal(len(hide), 1)
    assert_equal(hide[0][0], 4)
    assert_equal(hide[0][1], 5)


def test_kwarg_conceal_build_segment_collapses_and_shifts() raises:
    # Segment ``a=a`` with the leading ``a`` hidden renders ``≡a``: the
    # separator '=' is repainted as the distinct marker, byte 0 collapses to
    # cell 0 while bytes 1 (now '≡') and 2 ('a') shift left. The '≡' is 3
    # UTF-8 bytes but still one display cell, so the byte→cell map is
    # unchanged from the literal-'=' case.
    var seg = String("a=a")
    var hide = List[Tuple[Int, Int]]()
    hide.append((0, 1))
    var built = build_concealed_segment(seg, hide, String("≡"))
    assert_equal(built[0], String("≡a"))
    var cell_map = built[1].copy()
    assert_equal(len(cell_map), 3)  # one entry per raw byte
    assert_equal(cell_map[0], 0)    # hidden 'a' collapses to cell 0
    assert_equal(cell_map[1], 0)    # separator now at cell 0
    assert_equal(cell_map[2], 1)    # 'a' now at cell 1
    assert_equal(built[2], 2)       # two display cells
    # Empty sep_glyph keeps the literal separator byte (legacy behavior).
    var plain = build_concealed_segment(seg, hide, String(""))
    assert_equal(plain[0], String("=a"))


def test_undo_history_is_capped_by_bytes_not_just_entries() raises:
    """A big buffer's undo history is bounded in *bytes*, not entries.

    An edit that rewrites every row leaves a whole-buffer entry, so with
    the 500-entry cap alone a run of them would cost 500 x the file.
    Each step here swaps the whole buffer for different text.
    """
    # ~1 MB buffer: 1024 lines of 1 KB. Assigning ``buffer.lines``
    # directly keeps the fixture out of the O(n^2) string-concat that
    # building one 1 MB literal would cost.
    var chunk = String("")
    for _ in range(64):
        chunk = chunk + String("0123456789abcdef")
    var other_chunk = String("")
    for _ in range(64):
        other_chunk = other_chunk + String("fedcba9876543210")
    var lines = List[String]()
    var other = List[String]()
    for _ in range(1024):
        lines.append(chunk)
        other.append(other_chunk)
    var editor = Editor(String(""))
    editor.buffer.lines = lines.copy()
    var per_snapshot = 0
    for line_index in range(editor.buffer.line_count()):
        per_snapshot += len(editor.buffer.lines[line_index].as_bytes()) + 1
    assert_true(per_snapshot > 1000000)
    for round_number in range(200):
        editor._push_undo()
        editor.buffer.lines = other.copy() if round_number % 2 == 0 else lines.copy()
    var total = 0
    for ref snapshot in editor._undo_stack:
        total += snapshot.byte_size
    # The byte budget is what bound this, not the entry count: 200 pushes
    # is well under the 500-entry cap, yet entries were dropped and the
    # retained bytes fit the budget (~210 MB unbounded, before the fix).
    assert_true(len(editor._undo_stack) < 200)
    assert_true(len(editor._undo_stack) < _UNDO_STACK_LIMIT)
    assert_true(total <= _UNDO_STACK_BYTE_BUDGET)
    # …and it keeps as much history as fits
    assert_equal(len(editor._undo_stack), _UNDO_STACK_BYTE_BUDGET // per_snapshot)


def test_undo_history_costs_the_rows_edited_not_the_file() raises:
    """History entries are deltas: only the newest holds the whole buffer,
    the rest the rows their edit changed. Fifty one-row edits in a ~1 MB
    buffer retain about one buffer, not fifty — and every state still
    comes back, through undo and through redo, including edits that add
    and remove rows."""
    var chunk = String("")
    for _ in range(64):
        chunk = chunk + String("0123456789abcdef")
    var lines = List[String]()
    for number in range(1024):
        lines.append(String(number) + chunk)
    var editor = Editor(String(""))
    editor.buffer.lines = lines^
    var per_snapshot = 0
    for line_index in range(editor.buffer.line_count()):
        per_snapshot += len(editor.buffer.lines[line_index].as_bytes()) + 1
    var states = List[String]()
    for number in range(50):
        states.append(editor.text_snapshot())
        editor._push_undo()
        if number % 5 == 3:
            var added = List[String]()
            added.append(String("added ") + String(number))
            added.append(String("and ") + String(number))
            editor.buffer.insert_rows(number * 7, added^)
        elif number % 5 == 4:
            editor.buffer.delete_rows(number * 11, 3)
        else:
            editor.buffer.lines[number * 13] = String("edit ") + String(number)
    states.append(editor.text_snapshot())
    assert_equal(len(editor._undo_stack), 50)
    var total = 0
    for ref snapshot in editor._undo_stack:
        total += snapshot.byte_size
    assert_true(total < 2 * per_snapshot)
    assert_false(editor._undo_stack[49].is_delta)
    assert_true(editor._undo_stack[48].is_delta)
    # Back to the start, one state at a time...
    for undone in range(50):
        assert_true(editor.undo())
        assert_true(editor.text_snapshot() == states[49 - undone])
    assert_false(editor.undo())
    # ...and forward again.
    for state_index in range(50):
        assert_true(editor.redo())
        assert_true(editor.text_snapshot() == states[state_index + 1])
    assert_false(editor.redo())
    # Part way back, then a new edit: the remaining history still holds.
    for _ in range(20):
        assert_true(editor.undo())
    editor._push_undo()
    editor.buffer.lines[0] = String("branch")
    assert_true(editor.undo())
    assert_true(editor.text_snapshot() == states[30])
    assert_true(editor.undo())
    assert_true(editor.text_snapshot() == states[29])


def test_undo_history_keeps_a_floor_of_entries_for_huge_files() raises:
    """A file so big that fewer than the floor fit the budget still keeps
    the floor's worth of undo steps."""
    var chunk = String("")
    for _ in range(64):
        chunk = chunk + String("0123456789abcdef")
    var other_chunk = String("")
    for _ in range(64):
        other_chunk = other_chunk + String("fedcba9876543210")
    var lines = List[String]()
    var other = List[String]()
    for _ in range(10 * 1024):  # ~10 MB: 6 fit the budget
        lines.append(chunk)
        other.append(other_chunk)
    var editor = Editor(String(""))
    editor.buffer.lines = lines.copy()
    # Every step rewrites the whole buffer, so every entry is its size.
    for round_number in range(_UNDO_STACK_MIN_ENTRIES + 3):
        editor._push_undo()
        editor.buffer.lines = other.copy() if round_number % 2 == 0 else lines.copy()
    assert_equal(len(editor._undo_stack), _UNDO_STACK_MIN_ENTRIES)


def test_undo_history_drops_the_oldest_entries() raises:
    """A small buffer never reaches the byte budget, so the entry cap is
    what stops the stack, and trimming drops the *oldest* entries."""
    var editor = Editor(String("0"))
    for number in range(_UNDO_STACK_LIMIT + 5):
        editor.buffer.lines[0] = String(number)
        editor._push_undo()
    assert_equal(len(editor._undo_stack), _UNDO_STACK_LIMIT)
    assert_equal(editor._undo_stack[0].lines[0], String("5"))
    assert_equal(editor._undo_stack[1].lines[0], String("6"))
    assert_equal(editor._undo_stack[len(editor._undo_stack) - 1].lines[0], String(_UNDO_STACK_LIMIT + 4))


def test_typing_after_another_edit_is_its_own_undo_step() raises:
    var editor = Editor(String("foo"))
    editor.move_to(0, 3, False)
    _ = editor.handle_key(Event.key_event(UInt32(ord("x"))), _VIEW)
    assert_equal(editor.replace_all(String("foo"), String("bar")), 1)
    _ = editor.handle_key(Event.key_event(UInt32(ord("y"))), _VIEW)
    assert_equal(editor.buffer.line(0), String("barxy"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("barx"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("foox"))


def test_undo_and_redo_leave_a_read_only_buffer_alone() raises:
    var editor = Editor(String("foo"))
    assert_equal(editor.replace_all(String("foo"), String("bar")), 1)
    assert_false(editor.redo())
    editor.read_only = True
    assert_false(editor.undo())
    assert_equal(editor.buffer.line(0), String("bar"))
    editor.read_only = False
    assert_true(editor.undo())
    editor.read_only = True
    assert_false(editor.redo())
    assert_equal(editor.buffer.line(0), String("foo"))


def test_undo_back_to_saved_content_clears_dirty() raises:
    """Undoing back to the last-saved bytes leaves the buffer *clean*.

    ``dirty`` used to be a pure mutation flag, so a restore raised it
    unconditionally: undo-to-original left the modified marker up and
    made focus-out autosave rewrite a byte-identical file, bumping its
    mtime and re-running the on-save formatters for an edit the user had
    taken back. Redo has to put the flag back.
    """
    var path = _temp_path(String("_undo_clean.txt"))
    assert_true(write_file(path, String("alpha\nbeta\n")))
    var editor = Editor.from_file(path)
    assert_false(editor.dirty)

    editor.move_to(0, 0, False)
    _ = editor.handle_key(_key(UInt32(ord("X"))), _VIEW)
    assert_true(editor.dirty)
    assert_equal(editor.buffer.line(0), String("Xalpha"))

    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("alpha"))
    assert_false(editor.dirty)

    # Redo re-applies the edit, so the buffer is modified again.
    assert_true(editor.redo())
    assert_equal(editor.buffer.line(0), String("Xalpha"))
    assert_true(editor.dirty)

    # The baseline follows the last *save*, not the load: undoing past a
    # saved edit is still a modification.
    assert_true(editor.save())
    assert_false(editor.dirty)
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("alpha"))
    assert_true(editor.dirty)
    assert_true(editor.redo())
    assert_false(editor.dirty)

    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_the_caret_never_lands_inside_a_character_or_outside_the_buffer() raises:
    var editor = Editor(String("aé\nb"))
    editor.move_to(0, 2)  # inside "é"
    _ = editor.handle_key(Event.key_event(UInt32(ord("x"))), Rect(0, 0, 40, 10))
    assert_equal(editor.text_snapshot(), String("axé\nb"))
    editor.move_to(9, 9)
    _ = editor.handle_key(Event.key_event(UInt32(ord("y"))), Rect(0, 0, 40, 10))
    assert_equal(editor.text_snapshot(), String("axé\nby"))


def test_pasting_and_deleting_many_lines_in_the_middle() raises:
    var text = String("")
    for number in range(100):
        text += String(number) + "\n"
    var editor = Editor(text)
    editor.move_to(50, 1)  # "5|0"
    editor.paste_text(String("a\nb\nc"))
    assert_equal(editor.buffer.line(49), String("49"))
    assert_equal(editor.buffer.line(50), String("5a"))
    assert_equal(editor.buffer.line(51), String("b"))
    assert_equal(editor.buffer.line(52), String("c0"))
    assert_equal(editor.buffer.line(53), String("51"))
    assert_equal(editor.selections[0].row, 52)
    assert_equal(editor.selections[0].col, 1)
    assert_equal(editor.buffer.line_count(), 103)
    # select from inside row 10 to inside row 90 and type over it
    editor.move_to(10, 1)
    editor.move_to(90, 1, True)
    editor.paste_text(String("X"))
    assert_equal(editor.buffer.line(9), String("9"))
    assert_equal(editor.buffer.line(10), String("1X8"))  # "1|0" + "8|8" (rows moved by 2)
    assert_equal(editor.buffer.line(11), String("89"))
    assert_equal(editor.buffer.line_count(), 23)
    _ = editor.undo()
    assert_equal(editor.buffer.line_count(), 103)
    assert_equal(editor.buffer.line(52), String("c0"))


def _spell_rows(editor: Editor) -> String:
    """``spell_lines`` plus every squiggle's span, as one comparable string."""
    var out = String("")
    for spell_line_index in range(len(editor.spell_lines)):
        out += String("1") if editor.spell_lines[spell_line_index] else String("0")
    for ref spell_highlight in editor.spell_highlights:
        out += String(" ") + String(spell_highlight.row) + String(":") + String(spell_highlight.col_start) \
            + String("-") + String(spell_highlight.col_end)
    return out^


def _assert_spell_matches_fresh(mut editor: Editor, mut speller: Speller) raises:
    var registry = GrammarRegistry()
    editor.flush_highlights(registry, speller)
    var fresh = Editor(editor.text_snapshot())
    var fresh_registry = GrammarRegistry()
    fresh.flush_highlights(fresh_registry, speller)
    assert_equal(_spell_rows(editor), _spell_rows(fresh))


def test_spell_refresh_matches_a_fresh_check_after_every_kind_of_edit() raises:
    """The per-row spell cache is reused across edits; after typing in a
    row, splitting and joining rows, pasting several and cutting them,
    the squiggles are exactly what a fresh editor on the same text finds."""
    var words = List[String]()
    words.append(String("hello"))
    words.append(String("world"))
    var speller = _spell_with_dict(words)
    var editor = Editor(String("hello helo\nworld\nwrld hello\nhello"))
    _assert_spell_matches_fresh(editor, speller)
    assert_true(editor.spell_lines[0])
    assert_false(editor.spell_lines[1])
    assert_true(editor.spell_lines[2])
    # In place: fix the typo on row 0.
    editor.move_to(0, 8, False)
    _ = editor.handle_key(_key(UInt32(ord("l"))), _VIEW)
    _assert_spell_matches_fresh(editor, speller)
    assert_false(editor.spell_lines[0])
    # Split a row: everything below shifts down one.
    editor.move_to(1, 2, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    _assert_spell_matches_fresh(editor, speller)
    # Join it back.
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    _assert_spell_matches_fresh(editor, speller)
    # Several rows at once, then remove them again.
    editor.move_to(0, 0, False)
    editor.paste_text(String("wrld\nhello\nhelo\n"))
    _assert_spell_matches_fresh(editor, speller)
    assert_true(editor.spell_lines[0])
    assert_true(editor.spell_lines[2])
    editor.move_to(0, 0, False)
    editor.move_to(3, 0, True)
    _ = editor.cut_selection()
    _assert_spell_matches_fresh(editor, speller)
    # The same text on a different row count: rows swap places.
    editor.move_to(3, 0, False)
    editor.move_to(3, 5, True)
    _ = editor.cut_selection()
    _assert_spell_matches_fresh(editor, speller)


def test_a_run_of_backspaces_is_one_undo_step() raises:
    """Consecutive plain Backspaces group into one undo step, like typing
    — but not with the typing before them, and Delete runs separately."""
    var editor = Editor(String("abc"))
    editor.move_to(0, 3, False)
    _ = editor.handle_key(_key(UInt32(ord("d"))), _VIEW)
    _ = editor.handle_key(_key(UInt32(ord("e"))), _VIEW)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(editor.buffer.line(0), String("ab"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("abcde"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("abc"))
    # Delete: its own run, and a Backspace after it starts another.
    editor.move_to(0, 0, False)
    _ = editor.handle_key(_key(KEY_DELETE), _VIEW)
    _ = editor.handle_key(_key(KEY_DELETE), _VIEW)
    assert_equal(editor.buffer.line(0), String("c"))
    editor.move_to(0, 1, False)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(editor.buffer.line(0), String(""))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("c"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("abc"))


def test_backspace_over_a_selection_is_its_own_undo_step() raises:
    """A Backspace that deletes a selection doesn't join the run of plain
    backspaces before it."""
    var editor = Editor(String("hello world"))
    editor.move_to(0, 11, False)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    editor.move_to(0, 0, False)
    editor.move_to(0, 5, True)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    assert_equal(editor.buffer.line(0), String(" worl"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("hello worl"))
    assert_true(editor.undo())
    assert_equal(editor.buffer.line(0), String("hello world"))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
