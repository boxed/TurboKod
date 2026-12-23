"""LSP position-encoding conversion: byte columns ↔ wire ``character``.

The editor reasons in **byte** columns (``Caret.col`` is a byte
offset into the line; see the cell↔byte converters in ``string_utils``).
LSP's ``Position.character`` is *not* a byte offset — it is an offset in
whatever unit the server and client negotiated:

* ``utf-8``  — code units are bytes. Identity; nothing to convert.
* ``utf-16`` — the **spec default**, and what every server that predates
  3.17's ``general.positionEncodings`` uses. One unit per BMP codepoint,
  **two** for anything astral (emoji, rare CJK, math alphanumerics).
* ``utf-32`` — one unit per codepoint.

Why this module exists: we advertise ``utf-8`` first in
``general.positionEncodings`` (``lsp.mojo``), but that is a *request*, not
a guarantee. A server that never implemented 3.17 capability negotiation
silently keeps ``utf-16``, and then every column we send or receive for a
line containing non-ASCII is off by the byte-vs-unit delta — an em dash in
a comment is 3 bytes but 1 UTF-16 unit, so a hover two tokens after it
asks the server about the wrong identifier, a diagnostic underlines the
wrong span, and a rename ``TextEdit`` splices at the wrong offset and
corrupts the line. Before this module the negotiated encoding was stashed
and *logged* and nothing else — correct only against the subset of servers
that honored the utf-8 request.

The conversion is per line, so callers need the line's text. ``LineTable``
indexes a document's line starts once so remapping a whole ``TextEdit[]``
costs one scan of the text rather than one per edit.

Clamping follows the spec: a ``character`` past the end of the line
"defaults back to the line length", and a value landing inside a
multi-byte codepoint snaps to that codepoint's start — you cannot address
half a character in either direction.
"""

from std.collections.list import List

from .string_utils import byte_slice


comptime POS_UTF8  = UInt8(0)
comptime POS_UTF16 = UInt8(1)
comptime POS_UTF32 = UInt8(2)


def encoding_from_name(name: String) -> UInt8:
    """Map an LSP ``positionEncoding`` capability string to a tag.

    Unknown values fall back to ``utf-16``: that is the spec default, so
    a server answering with something we don't recognize is far more
    likely to be speaking the default than bytes."""
    if name == String("utf-8"):
        return POS_UTF8
    if name == String("utf-32"):
        return POS_UTF32
    return POS_UTF16


def encoding_name(encoding: UInt8) -> String:
    if encoding == POS_UTF8:
        return String("utf-8")
    if encoding == POS_UTF32:
        return String("utf-32")
    return String("utf-16")


def _units_for_codepoint(cp: Int, encoding: UInt8) -> Int:
    """Code units one codepoint occupies in ``encoding``. UTF-16 needs a
    surrogate pair for anything outside the BMP; UTF-32 is always 1."""
    if encoding == POS_UTF32:
        return 1
    if cp >= 0x10000:
        return 2
    return 1


def _step(bytes: Span[UInt8, _], index: Int, encoding: UInt8) -> Tuple[Int, Int]:
    """``(bytes, units)`` of the codepoint at byte ``index`` of ``bytes`` — decoded
    the way ``codepoint_at`` does: a malformed or truncated sequence is
    its lead byte alone (one unit)."""
    var c = Int(bytes[index])
    if c < 0x80:
        return (1, 1)
    var size = 1
    if (c & 0xE0) == 0xC0:
        size = 2
    elif (c & 0xF0) == 0xE0:
        size = 3
    elif (c & 0xF8) == 0xF0:
        size = 4
    if size == 1 or index + size > len(bytes):
        return (1, 1)
    for byte_index in range(1, size):
        if (Int(bytes[index + byte_index]) & 0xC0) != 0x80:
            return (1, 1)
    if size < 4:
        return (size, 1)
    var cp = ((c & 0x07) << 18) | ((Int(bytes[index + 1]) & 0x3F) << 12)
    return (4, _units_for_codepoint(cp, encoding))


def byte_to_units_span(bytes: Span[UInt8, _], byte_col: Int, encoding: UInt8) -> Int:
    """``byte_to_units`` over a line's bytes — no ``String`` per call."""
    var length = len(bytes)
    if byte_col <= 0:
        return 0
    var limit = byte_col
    if limit > length:
        limit = length
    if encoding == POS_UTF8:
        return limit
    var units = 0
    var offset = 0
    while offset < limit:
        if bytes[offset] < 0x80:
            # ASCII: one byte, one unit.
            units += 1
            offset += 1
            continue
        var st = _step(bytes, offset, encoding)
        if offset + st[0] > limit:
            # ``byte_col`` fell inside this codepoint — snap to its start.
            break
        units += st[1]
        offset += st[0]
    return units


def units_to_byte_span(bytes: Span[UInt8, _], units: Int, encoding: UInt8) -> Int:
    """``units_to_byte`` over a line's bytes — no ``String`` per call."""
    var length = len(bytes)
    if units <= 0:
        return 0
    if encoding == POS_UTF8:
        return units if units < length else length
    var seen = 0
    var offset = 0
    while offset < length:
        if seen >= units:
            return offset
        if bytes[offset] < 0x80:
            seen += 1
            offset += 1
            continue
        var st = _step(bytes, offset, encoding)
        if seen + st[1] > units:
            # ``units`` splits a surrogate pair — snap to the codepoint start.
            return offset
        seen += st[1]
        offset += st[0]
    return length


def byte_to_units(line: String, byte_col: Int, encoding: UInt8) -> Int:
    """Convert a byte column on ``line`` to a wire ``character`` offset.

    ``byte_col`` is clamped to the line length; a column landing inside a
    codepoint snaps down to that codepoint's start (its units are not
    counted) so we never report half a character."""
    return byte_to_units_span(line.as_bytes(), byte_col, encoding)


def units_to_byte(line: String, units: Int, encoding: UInt8) -> Int:
    """Convert a wire ``character`` offset on ``line`` to a byte column.

    Past-end offsets clamp to the line length (per spec). An offset that
    lands between the two halves of a UTF-16 surrogate pair snaps to the
    start of that codepoint."""
    return units_to_byte_span(line.as_bytes(), units, encoding)


def line_units(line: String, encoding: UInt8) -> Int:
    """Total code units in ``line`` under ``encoding``."""
    return byte_to_units(line, len(line.as_bytes()), encoding)


struct LineTable(Copyable, Movable):
    """Line-start byte offsets for a document, built in one scan.

    Remapping a response means asking for the text of an arbitrary set of
    rows. Doing that with ``split_lines`` allocates every line of the file
    per lookup; this indexes the ``\\n`` positions once and then slices.
    Line endings are excluded from the returned text, and a trailing
    ``\\r`` is dropped so CRLF documents convert the same as LF ones.
    """
    var text: String
    var starts: List[Int]

    def __init__(out self, var text: String):
        var starts = List[Int]()
        starts.append(0)
        var bytes = text.as_bytes()
        var length = len(bytes)
        for offset in range(length):
            if bytes[offset] == UInt8(0x0A):
                starts.append(offset + 1)
        self.text = text^
        self.starts = starts^

    def row_count(self) -> Int:
        return len(self.starts)

    def _bounds(self, row: Int) -> Tuple[Int, Int]:
        """Byte range of ``row`` without its line terminator; empty for an
        out-of-range row — a stale response referring to a row the buffer
        no longer has must not trap or index out of bounds."""
        if row < 0 or row >= len(self.starts):
            return (0, 0)
        var start = self.starts[row]
        var bytes = self.text.as_bytes()
        var end = len(bytes)
        if row + 1 < len(self.starts):
            end = self.starts[row + 1] - 1  # drop the '\n'
        if end > start and bytes[end - 1] == UInt8(0x0D):
            end -= 1  # drop a CRLF '\r'
        if end < start:
            end = start
        return (start, end)

    def line(self, row: Int) -> String:
        """Text of ``row`` without its line terminator (empty when out of
        range)."""
        var rect = self._bounds(row)
        return byte_slice(self.text, rect[0], rect[1])

    def col_to_wire(self, row: Int, byte_col: Int, encoding: UInt8) -> Int:
        """Byte column on ``row`` → wire ``character``. Identity fast path
        for utf-8 so a remap pass over a big edit list costs nothing when
        the server honored our encoding request. Converts over the row's
        bytes in place: no ``String`` per Position."""
        if encoding == POS_UTF8:
            return byte_col
        var rect = self._bounds(row)
        return byte_to_units_span(self.text.as_bytes()[rect[0]:rect[1]], byte_col, encoding)

    def wire_to_col(self, row: Int, units: Int, encoding: UInt8) -> Int:
        """Wire ``character`` on ``row`` → byte column."""
        if encoding == POS_UTF8:
            return units
        var rect = self._bounds(row)
        return units_to_byte_span(self.text.as_bytes()[rect[0]:rect[1]], units, encoding)
