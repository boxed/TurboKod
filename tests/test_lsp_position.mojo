"""Byte columns to and from a language server's UTF-8/16/32 columns: wrong
by one, and every edit a server sends lands in the wrong place."""

from std.testing import TestSuite, assert_equal
from turbokod.lsp_position import (
    LineTable, POS_UTF16, POS_UTF32, POS_UTF8, byte_to_units, encoding_from_name,
    encoding_name, line_units, units_to_byte,
)


def test_the_first_character_past_the_bmp_is_two_utf16_units() raises:
    var line = "a" + chr(0x10000) + "b"  # 1 + 4 + 1 bytes
    assert_equal(byte_to_units(line, 5, POS_UTF16), 3)
    assert_equal(units_to_byte(line, 3, POS_UTF16), 5)
    assert_equal(line_units(line, POS_UTF16), 4)
    assert_equal(line_units(line, POS_UTF32), 3)
    assert_equal(line_units(line, POS_UTF8), 6)
    assert_equal(units_to_byte(line, 2, POS_UTF32), 5)
    var last_bmp = "a" + chr(0xFFFF) + "b"  # 1 + 3 + 1 bytes
    assert_equal(byte_to_units(last_bmp, 4, POS_UTF16), 2)


def test_columns_out_of_range_are_clamped() raises:
    var line = String("aé")  # 3 bytes
    for encoding in [POS_UTF8, POS_UTF16, POS_UTF32]:
        assert_equal(byte_to_units(line, -1, encoding), 0)
        assert_equal(units_to_byte(line, -1, encoding), 0)
        assert_equal(units_to_byte(line, 99, encoding), 3)
    assert_equal(byte_to_units(line, 99, POS_UTF8), 3)
    assert_equal(byte_to_units(line, 99, POS_UTF16), 2)
    # exactly the end, after a multi-byte character
    assert_equal(byte_to_units(line, 3, POS_UTF16), 2)
    assert_equal(units_to_byte(line, 2, POS_UTF16), 3)


def test_a_line_past_the_table() raises:
    var t = LineTable(String("ab\ncd"))
    assert_equal(t.row_count(), 2)
    assert_equal(t.line(1), String("cd"))
    assert_equal(t.line(2), String(""))
    assert_equal(t.line(-1), String(""))


def test_the_table_converts_rows_in_place() raises:
    """``col_to_wire`` / ``wire_to_col`` convert over the row's bytes (no
    line String): CRLF rows, astral characters, and malformed UTF-8 (a
    stray continuation byte and a truncated lead count as one unit each,
    as ``codepoint_at`` decodes them)."""
    var bad = List[UInt8]()
    for c in [0x80, 0xC3, 0xA9, 0xE2]:  # stray, é, truncated lead
        bad.append(UInt8(c))
    var t = LineTable(
        String("x\r\na") + chr(0x1F600) + String("b\n")
        + String(StringSpan(unsafe_from_utf8=Span(bad)))
    )
    assert_equal(t.col_to_wire(0, 1, POS_UTF16), 1)
    assert_equal(t.col_to_wire(1, 5, POS_UTF16), 3)
    assert_equal(t.wire_to_col(1, 3, POS_UTF16), 5)
    assert_equal(t.wire_to_col(1, 2, POS_UTF16), 1)  # inside the pair
    assert_equal(t.col_to_wire(1, 6, POS_UTF32), 3)
    assert_equal(t.col_to_wire(2, 3, POS_UTF16), 2)
    assert_equal(t.col_to_wire(2, 4, POS_UTF16), 3)
    assert_equal(t.wire_to_col(2, 1, POS_UTF16), 1)
    assert_equal(t.wire_to_col(2, 3, POS_UTF16), 4)
    assert_equal(t.col_to_wire(9, 3, POS_UTF16), 0)


def test_position_encoding_names_round_trip() raises:
    """Unknown encodings resolve to utf-16 — the spec default, and far more
    likely than bytes for a server answering something we don't know."""
    assert_equal(Int(encoding_from_name(String("utf-8"))), Int(POS_UTF8))
    assert_equal(Int(encoding_from_name(String("utf-16"))), Int(POS_UTF16))
    assert_equal(Int(encoding_from_name(String("utf-32"))), Int(POS_UTF32))
    assert_equal(Int(encoding_from_name(String("utf-7"))), Int(POS_UTF16))
    assert_equal(Int(encoding_from_name(String(""))), Int(POS_UTF16))
    assert_equal(encoding_name(POS_UTF8), String("utf-8"))
    assert_equal(encoding_name(POS_UTF16), String("utf-16"))
    assert_equal(encoding_name(POS_UTF32), String("utf-32"))


def test_utf16_conversion_counts_em_dash_as_one_unit() raises:
    """An em dash is 3 bytes but 1 UTF-16 code unit, so every column after
    it differs by 2 between the editor's byte model and the wire."""
    var line = String("a—b")
    assert_equal(len(line.as_bytes()), 5)
    assert_equal(line_units(line, POS_UTF16), 3)
    assert_equal(byte_to_units(line, 0, POS_UTF16), 0)
    assert_equal(byte_to_units(line, 1, POS_UTF16), 1)
    assert_equal(byte_to_units(line, 4, POS_UTF16), 2)
    assert_equal(byte_to_units(line, 5, POS_UTF16), 3)
    assert_equal(units_to_byte(line, 0, POS_UTF16), 0)
    assert_equal(units_to_byte(line, 1, POS_UTF16), 1)
    assert_equal(units_to_byte(line, 2, POS_UTF16), 4)
    assert_equal(units_to_byte(line, 3, POS_UTF16), 5)


def test_position_conversion_snaps_inside_a_codepoint() raises:
    """You cannot address half a character in either direction: a byte
    column inside a codepoint snaps to its start, and a UTF-16 offset
    landing between the halves of a surrogate pair does too. A server that
    sends such an offset must not produce a column that splits UTF-8."""
    var line = String("x😀y")
    assert_equal(byte_to_units(line, 2, POS_UTF16), 1)
    assert_equal(byte_to_units(line, 3, POS_UTF16), 1)
    assert_equal(byte_to_units(line, 4, POS_UTF16), 1)
    # unit 2 is the low surrogate — snap back to the emoji's first byte.
    assert_equal(units_to_byte(line, 2, POS_UTF16), 1)


def test_line_table_indexes_rows_and_strips_crlf() raises:
    """The line index feeds every conversion, so its row extraction has to
    handle CRLF (a Windows-authored file) and out-of-range rows (a stale
    response naming a row the buffer no longer has)."""
    var t = LineTable(String("one\r\ntwö—o\nthree"))
    assert_equal(t.row_count(), 3)
    assert_equal(t.line(0), String("one"))
    assert_equal(t.line(1), String("twö—o"))
    assert_equal(t.line(2), String("three"))
    # "twö—o": t w ö(2B) —(3B) o  → 8 bytes, 5 utf-16 units.
    assert_equal(len(t.line(1).as_bytes()), 8)
    assert_equal(t.col_to_wire(1, 8, POS_UTF16), 5)
    assert_equal(t.wire_to_col(1, 4, POS_UTF16), 7)
    # utf-8 short-circuits to the identity without touching the text.
    assert_equal(t.col_to_wire(1, 8, POS_UTF8), 8)
    assert_equal(t.wire_to_col(1, 4, POS_UTF8), 4)


def test_line_table_empty_and_trailing_newline() raises:
    var t = LineTable(String(""))
    assert_equal(t.row_count(), 1)
    assert_equal(t.line(0), String(""))
    var t2 = LineTable(String("a\n"))
    assert_equal(t2.row_count(), 2)
    assert_equal(t2.line(0), String("a"))
    assert_equal(t2.line(1), String(""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
