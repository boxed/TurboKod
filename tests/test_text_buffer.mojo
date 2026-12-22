"""``TextBuffer``: every edit goes through it, so it must never drop or
duplicate text."""

from std.testing import TestSuite, assert_equal
from turbokod.editor import TextBuffer


def _text(buffer: TextBuffer) -> String:
    var out = String("")
    for row in range(buffer.line_count()):
        if row:
            out += "|"
        out += buffer.line(row)
    return out^


def test_a_new_buffer_has_one_empty_line() raises:
    var buffer = TextBuffer()
    assert_equal(buffer.line_count(), 1)
    assert_equal(buffer.line(0), "")


def test_reading_out_of_range_gives_nothing() raises:
    var buffer = TextBuffer("ab\ncd")
    assert_equal(buffer.line(-1), "")
    assert_equal(buffer.line(2), "")
    assert_equal(buffer.line(1), "cd")
    assert_equal(buffer.line_length(-1), 0)
    assert_equal(buffer.line_length(2), 0)
    assert_equal(buffer.line_length(1), 2)


def test_insert() raises:
    var buffer = TextBuffer("ab\ncd")
    buffer.insert(0, 1, "X")
    buffer.insert(1, 99, "Y")
    buffer.insert(1, -3, "Z")
    assert_equal(_text(buffer), "aXb|ZcdY")
    buffer.insert(2, 0, "nope")
    buffer.insert(-1, 0, "nope")
    assert_equal(_text(buffer), "aXb|ZcdY")


def test_delete_at_removes_one_character() raises:
    var buffer = TextBuffer("aéb")
    buffer.delete_at(0, 1)
    assert_equal(_text(buffer), "ab")


def test_delete_at_the_end_of_a_line_joins_the_next() raises:
    var buffer = TextBuffer("ab\ncd\nef")
    buffer.delete_at(0, 2)
    assert_equal(_text(buffer), "abcd|ef")
    buffer.delete_at(0, 4)
    assert_equal(_text(buffer), "abcdef")
    # the last line has nothing to join
    buffer.delete_at(0, 6)
    assert_equal(_text(buffer), "abcdef")


def test_delete_at_outside_the_buffer_does_nothing() raises:
    var buffer = TextBuffer("ab\ncd")
    buffer.delete_at(2, 0)
    buffer.delete_at(-1, 0)
    assert_equal(_text(buffer), "ab|cd")


def test_delete_before_removes_one_character() raises:
    var buffer = TextBuffer("aéb")
    var cursor = buffer.delete_before(0, 3)
    assert_equal(_text(buffer), "ab")
    assert_equal(cursor[0], 0)
    assert_equal(cursor[1], 1)


def test_delete_before_at_the_start_of_a_line_joins_it_to_the_previous() raises:
    var buffer = TextBuffer("ab\ncd\nef")
    var cursor = buffer.delete_before(1, 0)
    assert_equal(_text(buffer), "abcd|ef")
    assert_equal(cursor[0], 0)
    assert_equal(cursor[1], 2)
    cursor = buffer.delete_before(0, 0)
    assert_equal(_text(buffer), "abcd|ef")
    assert_equal(cursor[0], 0)
    assert_equal(cursor[1], 0)


def test_split() raises:
    var buffer = TextBuffer("abc\nlast")
    var cursor = buffer.split(0, 1)
    assert_equal(_text(buffer), "a|bc|last")
    assert_equal(cursor[0], 1)
    assert_equal(cursor[1], 0)
    _ = buffer.split(1, 0)
    assert_equal(_text(buffer), "a||bc|last")
    _ = buffer.split(3, 99)
    assert_equal(_text(buffer), "a||bc|last|")
    _ = buffer.split(0, -2)
    assert_equal(_text(buffer), "|a||bc|last|")


def test_split_outside_the_buffer_does_nothing() raises:
    var buffer = TextBuffer("ab")
    var cursor = buffer.split(1, 0)
    assert_equal(_text(buffer), "ab")
    assert_equal(cursor[0], 1)
    cursor = buffer.split(-1, 0)
    assert_equal(_text(buffer), "ab")
    assert_equal(cursor[0], -1)


def test_replace_range_splices_across_rows() raises:
    var buffer = TextBuffer("abc\ndef\nghi")
    var end = buffer.replace_range(0, 1, 2, 1, "X\nY\nZ")
    assert_equal(_text(buffer), "aX|Y|Zhi")
    assert_equal(end[0], 2)
    assert_equal(end[1], 1)
    end = buffer.replace_range(1, 0, 2, 1, "")
    assert_equal(_text(buffer), "aX|hi")
    assert_equal(end[0], 1)
    assert_equal(end[1], 0)
    # An end before the start, and columns past the line, are clamped.
    end = buffer.replace_range(0, 9, 0, 0, "!")
    assert_equal(_text(buffer), "aX!|hi")
    assert_equal(end[1], 3)
    _ = buffer.replace_range(5, 0, 5, 0, "nope")
    assert_equal(_text(buffer), "aX!|hi")


def test_replace_range_carries_bookmarks() raises:
    # A multi-row insert at column 0 pushes the line's text, and its
    # bookmark, below the new rows.
    var buffer = TextBuffer("one\ntwo")
    buffer.set_mark(1, True)
    _ = buffer.replace_range(1, 0, 1, 0, "x\ny\n")
    assert_equal(_text(buffer), "one|x|y|two")
    assert_equal(buffer.is_marked(1), False)
    assert_equal(buffer.is_marked(3), True)
    # Deleting a bookmarked line's text and newline takes the bookmark.
    _ = buffer.replace_range(3, 0, 3, 3, "")
    _ = buffer.replace_range(2, 1, 3, 0, "")
    assert_equal(_text(buffer), "one|x|y")
    assert_equal(buffer.mark_count, 0)
    # Joining two rows where both keep text keeps either's mark.
    buffer.set_mark(2, True)
    _ = buffer.replace_range(1, 1, 2, 0, "")
    assert_equal(_text(buffer), "one|xy")
    assert_equal(buffer.is_marked(1), True)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
