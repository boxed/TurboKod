"""Minimal JSON encoder/decoder for everything that speaks JSON here: the
LSP and DAP wire, the config file, the project and per-user stores,
TextMate grammars, the remote API and test reports.

Scope is deliberately narrow. We support objects, arrays, strings (with
the standard escape set + ``\\uXXXX``), integer numbers,
``true``/``false``/``null``. Floats are kept as their verbatim text:
parsed that way, built with ``json_float``, and encoded back unchanged —
the one reader that needs a value (LSP color components) parses the
text itself.

We reach for this hand-written module instead of the third-party
``emberjson`` package because emberjson 0.3.0's source uses
``@register_passable``, ``compile.is_compile_time``, and other APIs
that were removed in the Mojo version this project pins to.

The data model uses the same tagged-union shape as ``Event`` in
``events.mojo`` (one struct, a ``JsonKind`` discriminant, lazy
field access).  Objects keep their insertion order so canonical
encodings stay stable in tests.
"""

from std.collections.dict import Dict
from std.collections.list import List
from std.collections.optional import Optional
from std.math import iota

from .string_utils import append_utf8, hex_digit_byte, hex_digit_value


# --- JsonValue -------------------------------------------------------------

enum JsonKind(ImplicitlyCopyable, Equatable, Writable):
    case null
    case bool
    case int
    case float  # stored as raw text (parsed, or from ``json_float``), encoded verbatim
    case string
    case array
    case object


comptime JSON_NULL = JsonKind.null
comptime JSON_BOOL = JsonKind.bool
comptime JSON_INT = JsonKind.int
comptime JSON_FLOAT = JsonKind.float
comptime JSON_STRING = JsonKind.string
comptime JSON_ARRAY = JsonKind.array
comptime JSON_OBJECT = JsonKind.object


@fieldwise_init
struct JsonMember(Copyable, Movable, Deinitable):
    """A single ``(key, value)`` pair inside a JsonValue object."""
    var key: String
    var value: JsonValue


struct JsonValue(Copyable, Movable, Deinitable):
    """Tagged-union JSON node. Construct via the ``json_*`` factory
    functions and inspect via ``is_*`` predicates + ``as_*`` accessors."""
    var kind: JsonKind
    var bool_v: Bool
    var int_v: Int
    var str_v: String
    var arr_v: List[JsonValue]
    var obj_v: List[JsonMember]

    def __init__(out self):
        self.kind = JSON_NULL
        self.bool_v = False
        self.int_v = 0
        self.str_v = String("")
        self.arr_v = List[JsonValue]()
        self.obj_v = List[JsonMember]()

    def __deinit__(deinit self):
        # Deliberately empty. ``JsonValue`` is recursive (``arr_v`` is a
        # ``List[JsonValue]``), and as of Mojo 1.0 ``List[T]``'s conditional
        # ``Deinitable`` conformance can't be proven for a type while that
        # type's own conformance is still being computed — the cycle makes
        # ``List[JsonValue]`` look non-Deinitable. Declaring ``__deinit__``
        # explicitly breaks the cycle. Fields are still destroyed
        # automatically after this body runs, so there's nothing to do here
        # (verified: nested values inside ``arr_v`` are reclaimed).
        pass

    # --- predicates / accessors --------------------------------------

    def is_null(self) -> Bool:    return self.kind == JSON_NULL
    def is_bool(self) -> Bool:    return self.kind == JSON_BOOL
    def is_int(self) -> Bool:     return self.kind == JSON_INT
    def is_float(self) -> Bool:   return self.kind == JSON_FLOAT
    def is_string(self) -> Bool:  return self.kind == JSON_STRING
    def is_array(self) -> Bool:   return self.kind == JSON_ARRAY
    def is_object(self) -> Bool:  return self.kind == JSON_OBJECT

    def as_bool(self) -> Bool:    return self.bool_v
    def as_int(self) -> Int:      return self.int_v
    def as_str(self) -> String:   return self.str_v

    def array_len(self) -> Int:
        return len(self.arr_v) if self.is_array() else 0

    def array_at(self, index: Int) -> JsonValue:
        if not self.is_array() or index < 0 or index >= len(self.arr_v):
            return json_null()
        return self.arr_v[index].copy()

    def object_get(self, key: String) -> Optional[JsonValue]:
        if not self.is_object():
            return Optional[JsonValue]()
        for ref member in self.obj_v:
            if member.key == key:
                return Optional[JsonValue](member.value.copy())
        return Optional[JsonValue]()

    def object_index(self, key: String) -> Int:
        """Position of ``key``'s member, or -1: a lookup that reads the
        value in place (``obj_v[i].value``) where ``object_get`` would
        copy the whole subtree out."""
        if not self.is_object():
            return -1
        for member_index in range(len(self.obj_v)):
            if self.obj_v[member_index].key == key:
                return member_index
        return -1

    def object_has(self, key: String) -> Bool:
        return self.object_index(key) >= 0

    def object_len(self) -> Int:
        return len(self.obj_v) if self.is_object() else 0

    def object_key_at(self, index: Int) -> String:
        """Key of the ``index``-th member, in insertion order. Paired with
        ``object_value_at`` this walks an object without knowing its keys
        up front — what a generic merge over two objects needs."""
        if not self.is_object() or index < 0 or index >= len(self.obj_v):
            return String("")
        return self.obj_v[index].key

    def object_value_at(self, index: Int) -> JsonValue:
        if not self.is_object() or index < 0 or index >= len(self.obj_v):
            return json_null()
        return self.obj_v[index].value.copy()

    # --- mutators (for object/array construction) --------------------

    def append(mut self, value: JsonValue):
        if self.kind != JSON_ARRAY:
            return
        self.arr_v.append(value.copy())

    def append_owned(mut self, var value: JsonValue):
        """``append`` for a value the caller is done with: moved in, not
        copied."""
        if self.kind != JSON_ARRAY:
            return
        self.arr_v.append(value^)

    def put_owned(mut self, var key: String, var value: JsonValue):
        """``put`` for a value the caller is done with: moved in, not
        copied."""
        if self.kind != JSON_OBJECT:
            return
        for ref member in self.obj_v:
            if member.key == key:
                member.value = value^
                return
        self.obj_v.append(JsonMember(key^, value^))

    def put(mut self, var key: String, value: JsonValue):
        if self.kind != JSON_OBJECT:
            return
        for ref member in self.obj_v:
            if member.key == key:
                member.value = value.copy()
                return
        self.obj_v.append(JsonMember(key^, value.copy()))


# --- builders --------------------------------------------------------------


def json_null() -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_NULL
    return value^


def take_json(mut value: JsonValue) -> JsonValue:
    """Move ``value`` out, leaving null behind — for lifting a subtree out of a
    tree the caller owns without copying it."""
    var out = json_null()
    swap(out, value)
    return out^


def json_bool(b: Bool) -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_BOOL
    value.bool_v = b
    return value^


def json_int(n: Int) -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_INT
    value.int_v = n
    return value^


def json_str(var text: String) -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_STRING
    value.str_v = text^
    return value^


def json_float(var text: String) -> JsonValue:
    """Build a JSON float from its already-formatted decimal ``text``
    (e.g. ``"0.5"``). Floats are stored as verbatim text and ``_encode``
    round-trips that text, so this is the way to emit a non-integer number
    (LSP color components are 0..1 floats)."""
    var value = JsonValue()
    value.kind = JSON_FLOAT
    value.str_v = text^
    return value^


def json_array() -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_ARRAY
    return value^


def json_object() -> JsonValue:
    var value = JsonValue()
    value.kind = JSON_OBJECT
    return value^


def json_int_pair(a: Int, b: Int) -> JsonValue:
    var array = json_array()
    array.append(json_int(a))
    array.append(json_int(b))
    return array^


def json_int_quad(a: Int, b: Int, c: Int, d: Int) -> JsonValue:
    var array = json_array()
    array.append(json_int(a))
    array.append(json_int(b))
    array.append(json_int(c))
    array.append(json_int(d))
    return array^


def read_int_pair(
    obj: JsonValue, key: String, fallback_a: Int, fallback_b: Int,
) -> Tuple[Int, Int]:
    """Read a 2-element int array under ``key``; fall back on any mismatch."""
    var v = obj.object_get(key)
    if v and v.value().is_array() and v.value().array_len() == 2:
        var a_v = v.value().array_at(0)
        var b_v = v.value().array_at(1)
        if a_v.is_int() and b_v.is_int():
            return (a_v.as_int(), b_v.as_int())
    return (fallback_a, fallback_b)


def read_int_quad(
    obj: JsonValue, key: String,
    fa: Int, fb: Int, fc: Int, fd: Int,
) -> Tuple[Int, Int, Int, Int]:
    """Read a 4-element int array under ``key``; fall back on any mismatch."""
    var v = obj.object_get(key)
    if v and v.value().is_array() and v.value().array_len() == 4:
        var a = v.value().array_at(0)
        var b = v.value().array_at(1)
        var c = v.value().array_at(2)
        var d = v.value().array_at(3)
        if a.is_int() and b.is_int() and c.is_int() and d.is_int():
            return (a.as_int(), b.as_int(), c.as_int(), d.as_int())
    return (fa, fb, fc, fd)


# --- typed field accessors -------------------------------------------------
#
# These collapse the very common
#   ``var v = obj.object_get(key); if v and v.value().is_T(): ...``
# pattern down to one call. Each one takes a default for the missing /
# wrong-type case so the call site doesn't have to branch.


def json_get_bool(obj: JsonValue, key: String, default: Bool) -> Bool:
    var member_index = obj.object_index(key)
    if member_index >= 0 and obj.obj_v[member_index].value.is_bool():
        return obj.obj_v[member_index].value.as_bool()
    return default


def json_get_int(obj: JsonValue, key: String, default: Int) -> Int:
    var member_index = obj.object_index(key)
    if member_index >= 0 and obj.obj_v[member_index].value.is_int():
        return obj.obj_v[member_index].value.as_int()
    return default


def json_get_string(
    obj: JsonValue, key: String, default: String = String(""),
) -> String:
    """Return the string at ``key`` or ``default`` if missing / wrong type."""
    var member_index = obj.object_index(key)
    if member_index >= 0 and obj.obj_v[member_index].value.is_string():
        return obj.obj_v[member_index].value.as_str()
    return default


def json_get_string_array(obj: JsonValue, key: String) -> List[String]:
    """Return the array-of-strings at ``key`` or an empty list. Non-string
    array entries are silently skipped."""
    var out = List[String]()
    var at = obj.object_index(key)
    if at < 0 or not obj.obj_v[at].value.is_array():
        return out^
    ref arr = obj.obj_v[at].value
    for ref element in arr.arr_v:
        if element.is_string():
            out.append(element.as_str())
    return out^


def json_string_array(items: Span[String, _]) -> JsonValue:
    """``items`` as a JSON array of strings — the inverse of
    ``json_get_string_array``."""
    var array = json_array()
    for ref item in items:
        array.append_owned(json_str(item))
    return array^


# --- string scanning -------------------------------------------------------


comptime _SCAN_W: Int = 32
"""Bytes per SIMD step of :func:`_string_stop` (as ``FOLD_W`` in
``case_fold.mojo``: one NEON pair / one AVX2 register)."""


@always_inline
def _is_string_stop(c: UInt8) -> Bool:
    return c == 0x22 or c == 0x5C or c < 0x20


def _string_stop(bytes: Span[UInt8, _], start: Int) -> Int:
    """The offset of the first byte at or after ``start`` that a plain
    string run can't contain — ``"``, ``\\`` or a control byte — or
    ``len(bytes)``. Both the parser (where a string ends or needs
    unescaping) and the encoder (what needs escaping) ask exactly this,
    32 bytes a step: a source file's lines, a message's prose."""
    var length = len(bytes)
    var p = bytes.unsafe_ptr()
    var quote = SIMD[DType.uint8, _SCAN_W](0x22)
    var backslash = SIMD[DType.uint8, _SCAN_W](0x5C)
    var space = SIMD[DType.uint8, _SCAN_W](0x20)
    var lanes = iota[DType.uint8, _SCAN_W]()
    var none = SIMD[DType.uint8, _SCAN_W](_SCAN_W)
    var offset = start
    while offset + _SCAN_W <= length:
        var v = p.unsafe_offset(offset).unsafe_load[width=_SCAN_W]()
        var hit = v.eq(quote) | v.eq(backslash) | v.lt(space)
        # The first hit's lane, branch-free: lanes that didn't hit read
        # ``_SCAN_W``, and one horizontal min (``uminv``) picks the rest.
        var lane = Int(hit.select(lanes, none).reduce_min())
        if lane < _SCAN_W:
            return offset + lane
        offset += _SCAN_W
    while offset < length:
        if _is_string_stop(p.unsafe_offset(offset)[]):
            return offset
        offset += 1
    return length


# --- encoder ---------------------------------------------------------------


def encode_json(value: JsonValue) -> String:
    """Encode ``value`` as a single-line JSON document.

    Accumulates into a ``List[UInt8]`` rather than ``out = out + ...`` —
    Mojo's ``String + String`` allocates a fresh String and copies on
    every step, so the obvious encoder is O(N²) and a single large LSP
    payload (didOpen of a long file, an initialize-capabilities
    response, the inbound ``encode_json`` echo used for definition /
    error logging) would dominate the wall clock. Mirror of the same
    trick already used in ``_parse_string``.
    """
    var buffer = List[UInt8]()
    _encode(value, buffer)
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=len(buffer))))








struct JsonObjectWriter(Movable):
    """Writes one JSON object straight to bytes, member by member — for
    wire envelopes (JSON-RPC, DAP) whose payload is an existing tree:
    putting that tree into an envelope ``JsonValue`` deep-copied it (a
    didChange's whole document, a variables response) on every send."""
    var buf: List[UInt8]
    var _first: Bool

    def __init__(out self, capacity: Int = 256):
        self.buf = List[UInt8](capacity=capacity)
        self.buf.append(UInt8(0x7B))  # '{'
        self._first = True

    def key(mut self, k: StringSpan):
        """Open member ``k``; the caller appends its value next."""
        if not self._first:
            self.buf.append(UInt8(0x2C))  # ','
        self._first = False
        _encode_string(k, self.buf)
        self.buf.append(UInt8(0x3A))  # ':'

    def put_str(mut self, k: StringSpan, v: StringSpan):
        self.key(k)
        _encode_string(v, self.buf)

    def put_int(mut self, k: StringSpan, v: Int):
        self.key(k)
        _append_int(self.buf, v)

    def put_bool(mut self, k: StringSpan, v: Bool):
        self.key(k)
        _append_bytes(self.buf, "true" if v else "false")

    def put_value(mut self, k: StringSpan, value: JsonValue):
        self.key(k)
        _encode(value, self.buf)

    def finish(deinit self) -> List[UInt8]:
        self.buf.append(UInt8(0x7D))  # '}'
        return self.buf^


def _encode(value: JsonValue, mut buffer: List[UInt8]):
    if value.is_null():
        _append_bytes(buffer, "null")
        return
    if value.is_bool():
        _append_bytes(buffer, "true" if value.as_bool() else "false")
        return
    if value.is_int():
        _append_int(buffer, value.int_v)
        return
    if value.is_float():
        # Float was preserved verbatim from parse; round-trip the text.
        _append_bytes(buffer, value.str_v)
        return
    if value.is_string():
        _encode_string(value.str_v, buffer)
        return
    if value.is_array():
        buffer.append(UInt8(0x5B))  # '['
        for element_index in range(value.array_len()):
            if element_index > 0:
                buffer.append(UInt8(0x2C))  # ','
            _encode(value.arr_v[element_index], buffer)
        buffer.append(UInt8(0x5D))  # ']'
        return
    if value.is_object():
        buffer.append(UInt8(0x7B))  # '{'
        for member_index in range(len(value.obj_v)):
            if member_index > 0:
                buffer.append(UInt8(0x2C))  # ','
            _encode_string(value.obj_v[member_index].key, buffer)
            buffer.append(UInt8(0x3A))  # ':'
            _encode(value.obj_v[member_index].value, buffer)
        buffer.append(UInt8(0x7D))  # '}'
        return
    _append_bytes(buffer, "null")


def _encode_string(text: StringSpan, mut buffer: List[UInt8]):
    """Append ``text`` as a quoted JSON string. Runs that need no escaping
    (nearly all of a source file) are copied with one ``extend`` each
    rather than byte by byte."""
    buffer.append(UInt8(0x22))  # '"'
    var bytes = text.as_bytes()
    var length = len(bytes)
    buffer.reserve(len(buffer) + length + 2)
    var run = 0
    while True:
        var offset = _string_stop(bytes, run)
        if offset >= length:
            break
        var c = Int(bytes[offset])
        if offset > run:
            buffer.extend(bytes[run:offset])
        run = offset + 1
        buffer.append(UInt8(0x5C))
        if c == 0x22:
            buffer.append(UInt8(0x22))
        elif c == 0x5C:
            buffer.append(UInt8(0x5C))
        elif c == 0x08:
            buffer.append(UInt8(0x62))
        elif c == 0x0C:
            buffer.append(UInt8(0x66))
        elif c == 0x0A:
            buffer.append(UInt8(0x6E))
        elif c == 0x0D:
            buffer.append(UInt8(0x72))
        elif c == 0x09:
            buffer.append(UInt8(0x74))
        else:
            buffer.append(UInt8(0x75)); buffer.append(UInt8(0x30))
            buffer.append(UInt8(0x30))
            buffer.append(UInt8(hex_digit_byte((c >> 4) & 0xF)))
            buffer.append(UInt8(hex_digit_byte(c & 0xF)))
    if length > run:
        buffer.extend(bytes[run:length])
    buffer.append(UInt8(0x22))


def _append_bytes(mut buffer: List[UInt8], text: StringSpan):
    buffer.extend(text.as_bytes())


def _append_int(mut buffer: List[UInt8], n: Int):
    """Append ``n`` in decimal without building a ``String`` for it — a
    semantic-tokens payload is one array of tens of thousands of ints."""
    if n < 0:
        if n < -999_999_999_999_999_999:
            _append_bytes(buffer, String(n))  # ``-n`` may not fit
            return
        buffer.append(UInt8(0x2D))  # '-'
        _append_int(buffer, -n)
        return
    if n < 10:
        buffer.append(UInt8(0x30 + n))
        return
    var digits = 0
    var rest = n
    while rest > 0:
        digits += 1
        rest //= 10
    var at = len(buffer) + digits
    buffer.resize(at, UInt8(0))
    rest = n
    while rest > 0:
        at -= 1
        buffer[at] = UInt8(0x30 + rest % 10)
        rest //= 10


# --- parser ----------------------------------------------------------------
# All parsing functions take ``text: String`` and a byte-index ``pos``.
# Each function calls ``text.as_bytes()`` once at the top — that gives us a
# read-only span tied to ``text``'s lifetime so we don't have to thread a
# ``Span[UInt8, mut=False]`` parameter (which trips Mojo's parameter-order
# rules in some versions).


def parse_json(text: String) raises -> JsonValue:
    """Parse a complete JSON document. Trailing whitespace is allowed; any
    other trailing content raises (matches RFC 8259 strict)."""
    var length = len(text.as_bytes())
    var pos = _skip_ws(text, 0)
    var parsed = _parse_value(text, pos)
    if _skip_ws(text, pos) != length:
        raise _json_error("trailing data after JSON document", text, pos)
    return parsed^


# The container parsers advance ``pos`` in place and return the value
# itself, so a finished child is *moved* into its parent. Returning a
# ``(value, pos)`` tuple forced a deep copy out of the tuple at every
# level — a node at depth d was copied d times, and the document once more.


def _json_error(what: StaticString, text: String, at: Int) -> Error:
    """``what`` and where in ``text`` it went wrong: `` at line L, column
    C`` (1-based; columns count bytes). A broken config file is the case
    this is for: its message lands in a log the user has to act on."""
    var bytes = text.as_bytes()
    var line = 1
    var col = 1
    for offset in range(min(at, len(bytes))):
        if bytes[offset] == 0x0A:
            line += 1
            col = 1
        else:
            col += 1
    return Error(
        String(what) + String(" at line ") + String(line)
        + String(", column ") + String(col)
    )


def _parse_value(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    if pos >= len(bytes):
        raise _json_error("unexpected end of input", text, pos)
    var c = Int(bytes[pos])
    if c == 0x7B:
        return _parse_object(text, pos)
    if c == 0x5B:
        return _parse_array(text, pos)
    if c == 0x22:
        var parsed = _parse_string(text, pos)
        pos = parsed[1]
        return json_str(parsed[0])
    if c == 0x74 or c == 0x66:
        return _parse_bool(text, pos)
    if c == 0x6E:
        return _parse_null(text, pos)
    if c == 0x2D or (0x30 <= c and c <= 0x39):
        return _parse_number(text, pos)
    raise _json_error("unexpected byte starting JSON value", text, pos)


# Object size below which the parser finds a repeated key by scanning.
comptime _SCAN_KEYS = 16


def _parse_object(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    var p = pos + 1
    var obj = json_object()
    # Built only once an object outgrows ``_SCAN_KEYS``: most objects are
    # small, and an empty ``Dict`` still allocates.
    var slots = Optional[Dict[String, Int]]()
    p = _skip_ws(text, p)
    if p < len(bytes) and bytes[p] == 0x7D:
        pos = p + 1
        return obj^
    while True:
        p = _skip_ws(text, p)
        if p >= len(bytes) or bytes[p] != 0x22:
            raise _json_error("expected string key in object", text, p)
        var key_pair = _parse_string(text, p)
        var key = key_pair[0]
        p = _skip_ws(text, key_pair[1])
        if p >= len(bytes) or bytes[p] != 0x3A:
            raise _json_error("expected ':' after object key", text, p)
        p += 1
        p = _skip_ws(text, p)
        var v = _parse_value(text, p)
        # A repeated key replaces the earlier value in place (last wins,
        # as ``put`` does). Small objects scan their keys; past
        # ``_SCAN_KEYS`` members a key → slot index takes over, so a large
        # URI-keyed map (``WorkspaceEdit.changes``, a diagnostics report's
        # ``relatedDocuments``) parses in linear time, not O(k²).
        var length = len(obj.obj_v)
        if length < _SCAN_KEYS:
            var at = -1
            for member_index in range(length):
                if obj.obj_v[member_index].key == key:
                    at = member_index
                    break
            if at >= 0:
                obj.obj_v[at].value = v^
            else:
                obj.obj_v.append(JsonMember(key^, v^))
        else:
            if not slots:
                var index = Dict[String, Int]()
                for member_index in range(length):
                    index[obj.obj_v[member_index].key] = member_index
                slots = Optional(index^)
            var found = slots.value().find(key)
            if found:
                obj.obj_v[found.value()].value = v^
            else:
                slots.value()[key] = length
                obj.obj_v.append(JsonMember(key^, v^))
        p = _skip_ws(text, p)
        if p >= len(bytes):
            raise _json_error("unterminated object", text, p)
        if bytes[p] == 0x2C:
            p += 1
            continue
        if bytes[p] == 0x7D:
            pos = p + 1
            return obj^
        raise _json_error("expected ',' or '}' in object", text, p)


def _parse_array(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    var p = pos + 1
    var array = json_array()
    p = _skip_ws(text, p)
    if p < len(bytes) and bytes[p] == 0x5D:
        pos = p + 1
        return array^
    while True:
        p = _skip_ws(text, p)
        var v = _parse_value(text, p)
        array.append_owned(v^)
        p = _skip_ws(text, p)
        if p >= len(bytes):
            raise _json_error("unterminated array", text, p)
        if bytes[p] == 0x2C:
            p += 1
            continue
        if bytes[p] == 0x5D:
            pos = p + 1
            return array^
        raise _json_error("expected ',' or ']' in array", text, p)


def _parse_string(text: String, pos: Int) raises -> Tuple[String, Int]:
    """Read one JSON-escaped string starting at ``pos``.

    Escaped strings accumulate into a ``List[UInt8]`` rather than
    ``out + chr(c)`` —
    String concat is O(N) per step in Mojo, so a multi-MB JSON value
    (DevDocs ``db.json`` body) would otherwise take O(N²) and turn the
    first ``Cmd+K`` of a session into a multi-minute hang.
    """
    var bytes = text.as_bytes()
    if pos >= len(bytes) or bytes[pos] != 0x22:
        raise _json_error("expected string", text, pos)
    var p = pos + 1
    var length = len(bytes)
    # Fast path: a string with no escapes (nearly every key and value) is
    # one span of ``text`` — scan to its end and build the String from
    # it, with no per-byte append and no intermediate buffer.
    var run = _string_stop(bytes, p)
    if run < length and bytes[run] == 0x22:
        return (
            String(StringSpan(unsafe_from_utf8=bytes[p:run])),
            run + 1,
        )
    var out = List[UInt8](capacity=run - p + 16)
    out.extend(bytes[p:run])
    p = run
    while p < length:
        var c = Int(bytes[p])
        if c == 0x22:
            return (
                String(StringSpan(unsafe_from_utf8=Span(out))),
                p + 1,
            )
        if c == 0x5C:
            if p + 1 >= len(bytes):
                raise _json_error("unterminated escape", text, p)
            var e = Int(bytes[p + 1])
            if e == 0x22:    out.append(0x22); p += 2
            elif e == 0x5C:  out.append(0x5C); p += 2
            elif e == 0x2F:  out.append(0x2F); p += 2
            elif e == 0x62:  out.append(0x08); p += 2
            elif e == 0x66:  out.append(0x0C); p += 2
            elif e == 0x6E:  out.append(0x0A); p += 2
            elif e == 0x72:  out.append(0x0D); p += 2
            elif e == 0x74:  out.append(0x09); p += 2
            elif e == 0x75:
                if p + 5 >= len(bytes):
                    raise _json_error("truncated \\uXXXX escape", text, p)
                var cp = 0
                for digit in range(4):
                    cp = (cp << 4) | _hex_value(Int(bytes[p + 2 + digit]))
                p += 6
                # Combine a UTF-16 surrogate pair into one codepoint, else a
                # non-BMP char (``😀``) would emit two 3-byte WTF-8
                # sequences instead of the 4-byte UTF-8 for U+1F600. An
                # unpaired surrogate degrades to U+FFFD.
                if 0xD800 <= cp and cp <= 0xDBFF:
                    if p + 5 < len(bytes) \
                            and bytes[p] == 0x5C and bytes[p + 1] == 0x75:
                        var lo = 0
                        for digit in range(4):
                            lo = (lo << 4) | _hex_value(Int(bytes[p + 2 + digit]))
                        if 0xDC00 <= lo and lo <= 0xDFFF:
                            cp = 0x10000 + ((cp - 0xD800) << 10) \
                                + (lo - 0xDC00)
                            p += 6
                        else:
                            cp = 0xFFFD
                    else:
                        cp = 0xFFFD
                elif 0xDC00 <= cp and cp <= 0xDFFF:
                    cp = 0xFFFD
                append_utf8(out, cp)
            else:
                raise _json_error("bad string escape", text, p)
            continue
        if c < 0x20:
            raise _json_error("control byte in string", text, p)
        # Copy the unescaped run up to the next quote / escape at once.
        var end = _string_stop(bytes, p + 1)
        out.extend(bytes[p:end])
        p = end
    raise _json_error("unterminated string", text, p)


def _hex_value(c: Int) raises -> Int:
    var v = hex_digit_value(c)
    if v < 0:
        raise Error("bad hex digit")
    return v


def _parse_number(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    var start = pos
    var p = pos
    var is_float = False
    var negative = False
    if p < len(bytes) and bytes[p] == 0x2D:
        negative = True
        p += 1
    # The integer's value is accumulated while its digits are scanned:
    # no token ``String`` and no ``atol`` for the common case (every LSP
    # position, every semantic-tokens entry).
    var magnitude = 0
    var digits_start = p
    while p < len(bytes) and Int(bytes[p]) >= 0x30 and Int(bytes[p]) <= 0x39:
        magnitude = magnitude * 10 + Int(bytes[p]) - 0x30
        p += 1
    var digit_count = p - digits_start
    if p < len(bytes) and bytes[p] == 0x2E:
        is_float = True
        p += 1
        while p < len(bytes) and Int(bytes[p]) >= 0x30 and Int(bytes[p]) <= 0x39:
            p += 1
    if p < len(bytes) and (bytes[p] == 0x65 or bytes[p] == 0x45):
        is_float = True
        p += 1
        if p < len(bytes) and (bytes[p] == 0x2B or bytes[p] == 0x2D):
            p += 1
        while p < len(bytes) and Int(bytes[p]) >= 0x30 and Int(bytes[p]) <= 0x39:
            p += 1
    if p == start:
        raise _json_error("expected number", text, p)
    pos = p
    if is_float:
        var value = JsonValue()
        value.kind = JSON_FLOAT
        value.str_v = String(StringSpan(unsafe_from_utf8=bytes[start:p]))
        return value^
    if digit_count == 0:
        raise _json_error("expected number", text, start)
    if digit_count > 18:
        # Past what can't overflow 64 bits: let ``atol`` decide.
        return json_int(Int(atol(String(StringSpan(unsafe_from_utf8=bytes[start:p])))))
    return json_int(-magnitude if negative else magnitude)


def _parse_bool(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    if pos + 3 < len(bytes) \
            and bytes[pos] == 0x74 and bytes[pos+1] == 0x72 \
            and bytes[pos+2] == 0x75 and bytes[pos+3] == 0x65:
        pos += 4
        return json_bool(True)
    if pos + 4 < len(bytes) \
            and bytes[pos] == 0x66 and bytes[pos+1] == 0x61 \
            and bytes[pos+2] == 0x6C and bytes[pos+3] == 0x73 \
            and bytes[pos+4] == 0x65:
        pos += 5
        return json_bool(False)
    raise _json_error("expected true/false", text, pos)


def _parse_null(text: String, mut pos: Int) raises -> JsonValue:
    var bytes = text.as_bytes()
    if pos + 3 < len(bytes) \
            and bytes[pos] == 0x6E and bytes[pos+1] == 0x75 \
            and bytes[pos+2] == 0x6C and bytes[pos+3] == 0x6C:
        pos += 4
        return json_null()
    raise _json_error("expected null", text, pos)


def _skip_ws(text: String, pos: Int) -> Int:
    var bytes = text.as_bytes()
    var p = pos
    while p < len(bytes):
        var c = bytes[p]
        if c != 0x20 and c != 0x09 and c != 0x0A and c != 0x0D:
            break
        p += 1
    return p
