"""JSON strings: unsaved drafts and the config are stored as JSON, so text
must come back exactly as it went in, and a damaged file must be an error,
not a read past its end."""

from std.testing import TestSuite, assert_equal, assert_raises, assert_true
from turbokod.json import (
    JsonObjectWriter, encode_json, json_str, parse_json, read_int_pair,
    read_int_quad,
)


def _parse_str(text: String) raises -> String:
    return parse_json(text).as_str()


def test_control_characters_are_escaped() raises:
    assert_equal(
        encode_json(json_str("a\x08\x0c\n\r\t\x01\x1f \"\\/b")),
        "\"a\\b\\f\\n\\r\\t\\u0001\\u001f \\\"\\\\/b\"",
    )


def test_every_ascii_character_round_trips() raises:
    var text = String("")
    for c in range(1, 128):
        text += chr(c)
    text += "é — 😀 漢字"
    assert_equal(_parse_str(encode_json(json_str(text))), text)


def test_escapes_are_decoded() raises:
    assert_equal(_parse_str("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\""), "\"\\/\x08\x0c\n\r\t")
    assert_equal(_parse_str("\"\\u00e9\\u2014\""), "é—")


def test_a_surrogate_pair_is_one_character() raises:
    assert_equal(_parse_str("\"\\ud83d\\ude00\""), "😀")
    assert_equal(_parse_str("\"\\ud800\\udc00\""), chr(0x10000))
    assert_equal(_parse_str("\"\\udbff\\udfff\""), chr(0x10FFFF))


def test_a_lone_surrogate_becomes_a_replacement_character() raises:
    assert_equal(_parse_str("\"\\ud83dx\""), "\ufffdx")
    assert_equal(_parse_str("\"\\ud83d\\u0041\""), "\ufffdA")
    assert_equal(_parse_str("\"\\ude00\""), "\ufffd")
    assert_equal(_parse_str("\"\\udfff\""), "\ufffd")
    assert_equal(_parse_str("\"\\udbffx\""), "\ufffdx")
    # just outside the surrogate range
    assert_equal(_parse_str("\"\\ud7ff\\ue000\""), chr(0xD7FF) + chr(0xE000))
    # the edges of the low half
    assert_equal(_parse_str("\"\\udc00\""), "\ufffd")
    assert_equal(_parse_str("\"\\udc00\\udc00\""), "\ufffd\ufffd")
    assert_equal(_parse_str("\"\\ud800\\ue000\""), "\ufffd" + chr(0xE000))
    # what follows a high surrogate is only a low one when it's an escape
    assert_equal(_parse_str("\"\\ud83dxudc00\""), "\ufffdxudc00")
    assert_equal(_parse_str("\"\\ud83dabxyzw\""), "\ufffdabxyzw")


def test_broken_strings_are_errors() raises:
    with assert_raises():
        _ = parse_json("\"abc")
    with assert_raises():
        _ = parse_json("\"\\")
    with assert_raises():
        _ = parse_json("\"\\u00\"")
    with assert_raises():
        _ = parse_json("\"a\nb\"")
    with assert_raises():
        _ = parse_json("{a\": 1}")


def test_truncated_escapes_are_errors() raises:
    with assert_raises():
        _ = parse_json("\"\\u00e")
    with assert_raises():
        _ = parse_json("\"\\ud83d\\ude0")
    with assert_raises():
        _ = parse_json("\"\\ud83d\\u")


def test_windows_line_endings_are_whitespace() raises:
    var value = parse_json("{\r\n  \"a\": [1,\r\n 2]\r\n}\r\n")
    assert_equal(value.object_get("a").value().array_len(), 2)


def test_out_of_range_items_are_null() raises:
    var arr = parse_json("[1, 2]")
    assert_true(arr.array_at(-1).is_null())
    assert_true(arr.array_at(2).is_null())
    assert_equal(arr.array_at(1).as_int(), 2)
    var obj = parse_json("{\"a\": 1, \"b\": 2}")
    assert_equal(obj.object_key_at(-1), "")
    assert_equal(obj.object_key_at(2), "")
    assert_equal(obj.object_key_at(1), "b")
    assert_true(obj.object_value_at(-1).is_null())
    assert_true(obj.object_value_at(2).is_null())
    assert_equal(obj.object_value_at(1).as_int(), 2)


def test_int_pairs_and_quads_fall_back_on_anything_else() raises:
    var obj = parse_json(
        "{\"ok\": [3, 4], \"short\": [3], \"str\": [3, \"4\"], \"str0\": [\"3\", 4], \"num\": 5,"
        " \"q\": [1, 2, 3, 4], \"qa\": [\"1\", 2, 3, 4], \"qb\": [1, \"2\", 3, 4],"
        " \"qc\": [1, 2, \"3\", 4], \"qd\": [1, 2, 3, \"4\"], \"q3\": [1, 2, 3]}"
    )
    assert_equal(read_int_pair(obj, "ok", 0, 0)[1], 4)
    for key in ["short", "str", "str0", "num", "missing"]:
        var got = read_int_pair(obj, key, 7, 8)
        assert_equal(got[0], 7, key)
        assert_equal(got[1], 8, key)
    assert_equal(read_int_quad(obj, "q", 0, 0, 0, 0)[3], 4)
    for key in ["qa", "qb", "qc", "qd", "q3", "ok"]:
        assert_equal(read_int_quad(obj, key, 9, 9, 9, 7)[3], 7, key)


def test_numbers_come_back_as_written() raises:
    var text = String("[0,9,19,-7,1.5,-0.25e+3,2E-3,1e5,3.0e-12,0.9e09,8.09E+90]")
    var value = parse_json(text)
    assert_equal(encode_json(value), text)
    assert_true(value.array_at(1).is_int())
    assert_equal(value.array_at(2).as_int(), 19)
    assert_equal(value.array_at(3).as_int(), -7)
    for number in range(4, 11):
        assert_true(value.array_at(number).is_float(), String(number))
    assert_equal(encode_json(parse_json("{\"a\":-12}")), "{\"a\":-12}")
    with assert_raises():
        _ = parse_json("[1:]")
    with assert_raises():
        _ = parse_json("-")


def test_escapes_anywhere_in_a_long_string_round_trip() raises:
    """The string scans go 32 bytes a step: an escape in every lane, the
    step boundaries and the bytes after the last whole step."""
    for stop in ["\"", "\\", "\n", "\x01", "\x1f"]:
        for at in range(0, 72):
            var text = String("")
            for offset in range(80):
                if offset == at:
                    text += stop
                else:
                    text += chr(0x61 + offset % 26)
            var encoded = encode_json(json_str(text))
            assert_equal(_parse_str(encoded), text, String(at))
            assert_equal(len(encoded.as_bytes()), 82 + (1 if stop == "\"" or stop == "\\" or stop == "\n" else 5), String(at))
    # Nothing to escape: one run, the full length of a step or more.
    for length in [31, 32, 33, 64, 100]:
        var text = String("é") * length
        assert_equal(_parse_str(encode_json(json_str(text))), text)


def test_integers_at_the_edges_of_64_bits() raises:
    var text = String(
        "[0,-0,7,-7,10,-10,999999999999999999,-999999999999999999,"
        "1000000000000000000,-1000000000000000000,"
        "9223372036854775807,-9223372036854775808]"
    )
    var value = parse_json(text)
    assert_equal(value.array_at(6).as_int(), 999999999999999999)
    assert_equal(value.array_at(9).as_int(), -1000000000000000000)
    assert_equal(value.array_at(10).as_int(), 9223372036854775807)
    assert_equal(value.array_at(11).as_int(), -9223372036854775807 - 1)
    assert_equal(encode_json(value), text.replace("-0,", "0,"))
    with assert_raises():
        _ = parse_json("-x")


def test_literals() raises:
    assert_true(parse_json("true").as_bool())
    assert_true(not parse_json("false").as_bool())
    assert_true(parse_json("null").is_null())
    assert_equal(encode_json(parse_json("[true,false,null]")), "[true,false,null]")
    for bad in ["[trux]", "[tsue]", "[xrue]", "[fals]", "[falsy]", "[fblse]", "[nul]", "[nulL]", "[tru]"]:
        with assert_raises():
            _ = parse_json(bad)


def test_a_repeated_key_keeps_its_place_and_the_last_value() raises:
    """Last wins, at the first occurrence's position — in a small object
    (key scan) and a large one (past the parser's key index threshold)."""
    var small = parse_json("{\"a\": 1, \"b\": 2, \"a\": 3}")
    assert_equal(encode_json(small), "{\"a\":3,\"b\":2}")
    var text = String("{")
    for number in range(40):
        text += String("\"k") + String(number) + String("\": ") + String(number) + String(", ")
    text += String("\"k3\": 100, \"k39\": 200, \"new\": 7, \"k0\": -1, \"new\": 8}")
    var big = parse_json(text)
    assert_equal(big.object_len(), 41)
    assert_equal(big.object_key_at(0), "k0")
    assert_equal(big.object_value_at(0).as_int(), -1)
    assert_equal(big.object_value_at(3).as_int(), 100)
    assert_equal(big.object_value_at(39).as_int(), 200)
    assert_equal(big.object_key_at(40), "new")
    assert_equal(big.object_value_at(40).as_int(), 8)
    assert_equal(big.object_value_at(17).as_int(), 17)


def test_object_writer_splices_members_as_encode_json_would() raises:
    """The wire envelopes are written member by member; the bytes must be
    what encoding the equivalent tree gives, escapes and multibyte runs
    included."""
    var params = parse_json("{\"text\": \"é—x\\n\\\"q\\\"\", \"n\": [1, true, null]}")
    var writer = JsonObjectWriter(8)
    writer.put_str("jsonrpc", "2.0")
    writer.put_int("id", 42)
    writer.put_bool("ok", False)
    writer.put_str("method", "a\tb")
    writer.put_value("params", params)
    var bytes = writer^.finish()
    var got = String(StringSpan(unsafe_from_utf8=Span(bytes)))
    assert_equal(
        got,
        String("{\"jsonrpc\":\"2.0\",\"id\":42,\"ok\":false,")
        + String("\"method\":\"a\\tb\",\"params\":") + encode_json(params)
        + String("}"),
    )
    assert_equal(parse_json(got).object_get("params").value().object_get("text").value().as_str(), "é—x\n\"q\"")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
