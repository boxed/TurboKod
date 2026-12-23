"""Edits that change the line count are tokenized incrementally: the cached
rows below the edit move with their text (``TextBuffer.take_edit_span`` →
``_move_cached_tail``) rather than the whole file being tokenized again,
and what comes out has to equal a full pass, whatever the edits were."""

from std.testing import TestSuite, assert_equal, assert_true
from turbokod.editor import Editor
from turbokod.events import KEY_BACKSPACE, KEY_DELETE, KEY_ENTER
from turbokod.highlight import (
    GrammarRegistry, HighlightCache, HighlightList, sync_highlights,
)
from turbokod.spell import Speller
from support import _VIEW, _key, setup_test_env


def _python_text() -> String:
    return String(
        "import os\n"
        + "\n"
        + "def first(a, b):\n"
        + "    \"\"\"Docstring over\n"
        + "    two lines.\"\"\"\n"
        + "    x = [1, 2, 3]  # trailing\n"
        + "    return 'text' + str(a)\n"
        + "\n"
        + "class Thing:\n"
        + "    name = \"thing\"\n"
        + "\n"
        + "    def method(self):\n"
        + "        if self.name:\n"
        + "            return {\"k\": (1, 2)}\n"
        + "        return None\n"
        + "\n"
        + "VALUE = '''triple\n"
        + "single'''\n"
        + "print(VALUE)\n"
    )


def _rust_text() -> String:
    return String(
        "use std::fmt;\n"
        + "\n"
        + "/* a block comment\n"
        + "   over two lines */\n"
        + "fn first(a: u32) -> u32 {\n"
        + "    let s = \"text\"; // trailing\n"
        + "    a + 1\n"
        + "}\n"
        + "\n"
        + "struct Thing {\n"
        + "    name: String,\n"
        + "}\n"
        + "\n"
        + "impl Thing {\n"
        + "    fn method(&self) -> Option<(u32, u32)> {\n"
        + "        if self.name.is_empty() { return None; }\n"
        + "        Some((1, 2))\n"
        + "    }\n"
        + "}\n"
    )


def _assert_matches_full_pass(
    editor: Editor, ext: String, mut registry: GrammarRegistry, step: Int,
) raises:
    """``editor.highlights`` against a tokenize of the same lines from nothing."""
    var cache = HighlightCache()
    var full = HighlightList()
    sync_highlights(ext, editor.buffer.lines, 0, registry, cache, full, -1)
    if len(editor.highlights) != len(full):
        print("step", step, "count", len(editor.highlights), "full", len(full))
    assert_equal(len(editor.highlights), len(full))
    for full_item_index in range(len(full)):
        var a = editor.highlights[full_item_index]
        var b = full[full_item_index]
        if a.row != b.row or a.col_start != b.col_start \
                or a.col_end != b.col_end or a.attr != b.attr:
            print("step", step, "highlight", full_item_index, "row", a.row, "full row", b.row)
        assert_equal(a.row, b.row)
        assert_equal(a.col_start, b.col_start)
        assert_equal(a.col_end, b.col_end)
        assert_true(a.attr == b.attr)


def _assert_first_rows_match_full_pass(
    editor: Editor, ext: String, mut registry: GrammarRegistry, through: Int,
    step: Int,
) raises:
    """The highlights on rows ``<= through`` against a full pass's: what a
    pass that stopped early still has to have right."""
    var cache = HighlightCache()
    var full = HighlightList()
    sync_highlights(ext, editor.buffer.lines, 0, registry, cache, full, -1)
    var a = 0
    var b = 0
    while True:
        while a < len(editor.highlights) and editor.highlights.row(a) > through:
            a += 1
        while b < len(full) and full.row(b) > through:
            b += 1
        if a >= len(editor.highlights) or b >= len(full):
            break
        var x = editor.highlights[a]
        var y = full[b]
        if x.row != y.row or x.col_start != y.col_start \
                or x.col_end != y.col_end or not (x.attr == y.attr):
            print("step", step, "row", x.row, "full row", y.row)
        assert_equal(x.row, y.row)
        assert_equal(x.col_start, y.col_start)
        assert_equal(x.col_end, y.col_end)
        assert_true(x.attr == y.attr)
        a += 1
        b += 1
    assert_equal(a >= len(editor.highlights), b >= len(full))


def _random_edits(
    ext: String, text: String, seed: Int, steps: Int, sliced: Bool = False,
    drain_every: Int = 5,
) raises:
    """Type, split, join, paste, delete selections and undo at random,
    comparing with a full pass after every flush — and flushing only after
    most edits, so several land in one.

    ``sliced``: flush as a paint does, asking only for the rows down to
    some row and stopping there — so edits land on a buffer that is
    tokenized part of the way, above and below where the pass stopped —
    and compare those rows; every few steps, let it finish and compare
    everything."""
    var registry = GrammarRegistry()
    var speller = Speller()
    var editor = Editor(text)
    editor.file_path = String("fuzz.") + ext
    editor.flush_highlights(registry, speller)
    _assert_matches_full_pass(editor, ext, registry, -1)
    var chars = String("\"#()x '/*{}")
    var pastes = [
        String("a = \"\"\"x\ny\"\"\"\nz\n"), String("/* c\n d */\n"),
        String("one\ntwo\nthree"), String("\n\n"), String("# note"),
        # An injection marker: the overlay it switches on follows its row.
        String("# language=html\ns = \"<b>x</b>\"\n"),
    ]
    var state = seed
    for step in range(steps):
        state = (state * 1103515245 + 12345) % 2147483648
        var roll = (state // 65536) % 100
        state = (state * 1103515245 + 12345) % 2147483648
        var pick = state // 65536
        var rows = editor.buffer.line_count()
        if roll < 22:
            var bytes = chars.as_bytes()
            _ = editor.handle_key(_key(UInt32(Int(bytes[pick % len(bytes)]))), _VIEW)
        elif roll < 38:
            _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
        elif roll < 50:
            _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
        elif roll < 58:
            _ = editor.handle_key(_key(KEY_DELETE), _VIEW)
        elif roll < 66:
            editor.paste_text(pastes[pick % len(pastes)])
        elif roll < 74:
            _ = editor.undo()
        elif roll < 78:
            _ = editor.redo()
        elif roll < 88:
            # A selection over a few rows, replaced or deleted next.
            var top = pick % rows
            var bottom = min(rows - 1, top + 1 + (pick // 7) % 3)
            editor.move_to(top, (pick // 3) % (editor.buffer.line_length(top) + 1), False)
            editor.move_to(bottom, (pick // 5) % (editor.buffer.line_length(bottom) + 1), True)
        else:
            var row = pick % rows
            editor.move_to(row, (pick // 11) % (editor.buffer.line_length(row) + 1), False)
        if sliced:
            # The window anywhere in the buffer: far enough below what is
            # tokenized and its rows are only a guess, so what has to be
            # right is everything above ``pending_row``.
            var top = (pick // 17) % editor.buffer.line_count()
            var need = min(top + 60, editor.buffer.line_count() - 1)
            editor.flush_highlights(registry, speller, need, 0, top)
            if editor.highlights_pending():
                _assert_first_rows_match_full_pass(
                    editor, ext, registry, editor._highlight_cache.pending_row - 1, step,
                )
            else:
                _assert_matches_full_pass(editor, ext, registry, step)
            if step % drain_every == drain_every - 1:
                editor.flush_highlights(registry, speller)
                assert_true(not editor.highlights_pending())
                _assert_matches_full_pass(editor, ext, registry, step)
        elif (pick // 13) % 3 != 0:
            editor.flush_highlights(registry, speller)
            _assert_matches_full_pass(editor, ext, registry, step)
    editor.flush_highlights(registry, speller)
    _assert_matches_full_pass(editor, ext, registry, steps)
    registry.release()


def test_random_python_edits_match_a_full_pass() raises:
    _random_edits(String("py"), _python_text(), 7, 400)
    _random_edits(String("py"), _python_text(), 20261119, 400)


def test_random_edits_around_an_injection_marker_match_a_full_pass() raises:
    # The rows with a ``language=`` marker are tracked across edits rather
    # than searched for in every line each time.
    var text = String("# language=html\nPAGE = \"<p class='a'>hi</p>\"\n") \
        + _python_text() + String("# language=css\nCSS = \"a { color: red }\"\n")
    _random_edits(String("py"), text, 11, 400)
    _random_edits(String("py"), text, 4242, 400)


def test_random_rust_edits_match_a_full_pass() raises:
    _random_edits(String("rs"), _rust_text(), 3, 400)
    _random_edits(String("rs"), _rust_text(), 99991, 400)


def test_random_edits_on_a_partly_tokenized_buffer_match_a_full_pass() raises:
    _random_edits(String("py"), _python_text(), 5, 400, True)
    _random_edits(String("rs"), _rust_text(), 77, 400, True)
    var marked = String("# language=html\nPAGE = \"<p class='a'>hi</p>\"\n") \
        + _python_text()
    _random_edits(String("py"), marked, 123, 300, True)


def test_random_edits_far_below_what_is_tokenized_match_a_full_pass() raises:
    # A buffer long enough that the window is often hundreds of rows past
    # the frontier, where its rows are colored speculatively.
    var text = String("")
    for _ in range(45):
        text += _python_text()
    _random_edits(String("py"), text, 31, 120, True, 20)


def test_a_window_far_down_a_big_file_is_colored_before_the_rows_above() raises:
    # Opening a file where it was left, 600 lines down, tokenized those
    # 600 lines before the first frame had any color.
    var text = String("")
    for number in range(500):
        text += String("def f") + String(number) + String("(a):\n    return 'x'\n")
    var registry = GrammarRegistry()
    var speller = Speller()
    var editor = Editor(text)
    editor.file_path = String("big.py")
    editor.flush_highlights(registry, speller, 660, 0, 600)
    assert_true(editor.highlights_pending())
    assert_true(editor._highlight_cache.pending_row < 600)
    # The rows on screen have their colors already — here the right ones,
    # the guess having started at a ``def``…
    var cache = HighlightCache()
    var full = HighlightList()
    sync_highlights(String("py"), editor.buffer.lines, 0, registry, cache, full, -1)
    var shown = 0
    var b = 0
    for highlight_index in range(len(editor.highlights)):
        var h = editor.highlights[highlight_index]
        if h.row < 600 or h.row > 660:
            continue
        while full.row(b) < 600:
            b += 1
        var f = full[b]
        assert_equal(h.row, f.row)
        assert_equal(h.col_start, f.col_start)
        assert_equal(h.col_end, f.col_end)
        assert_true(h.attr == f.attr)
        shown += 1
        b += 1
    assert_true(shown > 100)
    # …and the pass still gets to all of it.
    editor.flush_highlights(registry, speller)
    assert_true(not editor.highlights_pending())
    assert_equal(editor._highlight_cache.full_passes, 1)
    _assert_matches_full_pass(editor, String("py"), registry, 0)
    registry.release()


def test_a_pass_stops_at_the_rows_asked_for_and_resumes() raises:
    # Opening a big file tokenized all of it before the first frame. A
    # paint now asks for the rows on screen; the rest follows.
    var text = String("")
    for number in range(400):
        text += String("def f") + String(number) + String("(a):\n    return 'x'\n")
    var registry = GrammarRegistry()
    var speller = Speller()
    var editor = Editor(text)
    editor.file_path = String("big.py")
    editor.flush_highlights(registry, speller, 40, 0)
    assert_true(editor.highlights_pending())
    assert_equal(editor._highlight_cache.pending_row, 41)
    _assert_first_rows_match_full_pass(editor, String("py"), registry, 40, 0)
    # Nothing below has been touched yet.
    assert_true(editor.highlights.row(len(editor.highlights) - 1) <= 40)
    # The next paints carry on from there, a row at a time with no budget…
    editor.flush_highlights(registry, speller, 40, 0)
    assert_equal(editor._highlight_cache.pending_row, 42)
    # …an edit above the frontier is redone without starting over…
    editor.move_to(10, 4, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    editor.flush_highlights(registry, speller, 40, 0)
    assert_equal(editor._highlight_cache.full_passes, 1)
    _assert_first_rows_match_full_pass(editor, String("py"), registry, 40, 1)
    # …and a caller that asks for everything gets it.
    editor.flush_highlights(registry, speller)
    assert_true(not editor.highlights_pending())
    assert_equal(editor._highlight_cache.full_passes, 1)
    _assert_matches_full_pass(editor, String("py"), registry, 2)
    registry.release()


def test_a_split_or_joined_line_is_not_a_full_pass() raises:
    # Every Enter used to tokenize the whole file again: the cache's rows
    # no longer lined up with the buffer's, and nothing said where the
    # edit was.
    var registry = GrammarRegistry()
    var speller = Speller()
    var editor = Editor(_python_text())
    editor.file_path = String("a.py")
    editor.flush_highlights(registry, speller)
    assert_equal(editor._highlight_cache.full_passes, 1)
    editor.move_to(9, 4, False)
    _ = editor.handle_key(_key(KEY_ENTER), _VIEW)
    editor.flush_highlights(registry, speller)
    _ = editor.handle_key(_key(KEY_BACKSPACE), _VIEW)
    editor.flush_highlights(registry, speller)
    editor.paste_text(String("first = 1\nsecond = 2\nthird = 3\n"))
    editor.flush_highlights(registry, speller)
    assert_equal(editor._highlight_cache.full_passes, 1)
    _assert_matches_full_pass(editor, String("py"), registry, 0)
    # …and undoing and redoing it.
    assert_true(editor.undo())
    editor.flush_highlights(registry, speller)
    assert_true(editor.redo())
    editor.flush_highlights(registry, speller)
    assert_equal(editor._highlight_cache.full_passes, 1)
    _assert_matches_full_pass(editor, String("py"), registry, 1)
    registry.release()


def test_the_buffer_reports_the_rows_an_edit_left_alone() raises:
    var editor = Editor(String("a\nb\nc\nd\ne\nf"))
    _ = editor.buffer.take_edit_span()
    # Nothing since: more rows than there are, top and bottom.
    var none = editor.buffer.take_edit_span()
    assert_true(none[0] > 6 and none[1] > 6)
    # A split: the row and the new one below it are the edit.
    _ = editor.buffer.split(2, 1)
    var split = editor.buffer.take_edit_span()
    assert_equal(split[0], 2)
    assert_equal(split[1], 3)
    # Two edits before the next take: from the upper one to the lower.
    editor.buffer.delete_rows(5, 1)
    editor.buffer.insert(1, 0, String("x"))
    var both = editor.buffer.take_edit_span()
    assert_equal(both[0], 1)
    assert_equal(both[1], 1)
    # A whole new line list: what the two have in common at each end.
    var lines = editor.buffer.lines.copy()
    lines[3] = String("changed")
    editor.buffer.replace_lines(lines^, List[Bool]())
    var swapped = editor.buffer.take_edit_span()
    assert_equal(swapped[0], 3)
    assert_equal(swapped[1], editor.buffer.line_count() - 4)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
