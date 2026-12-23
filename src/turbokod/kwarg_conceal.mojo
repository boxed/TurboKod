"""Display-time "soft compress" of redundant keyword arguments.

In Python/Mojo it's idiomatic to forward locals by name — ``foo(a=a, b=b,
c=c, d=4)`` — and the ``name=name`` repetition is pure visual noise. When the
editor option is on, lines that don't hold the caret render the redundant
labels concealed and the separator repainted as ``≡`` (identical-to, U+2261)
so it reads as "value is its own name" rather than a half-finished assignment:
``foo(≡a, ≡b, ≡c, d=4)``. Swift collapses ``foo(a: a)`` → ``foo(≡ a)`` the same
way.

This module is pure data (no TTY / AppKit) so it's unit-testable directly:

* ``kwarg_separator_for_extension`` — which separator (if any) a language uses.
* ``kwarg_conceal_ranges`` — byte ranges of a line to hide.
* ``build_concealed_segment`` — turn a visible byte-slice + its hide ranges
  into the painted string plus a ``byte → cell`` map (the holed analogue of
  ``utf8_byte_cell_map``), so every existing overlay pass keeps aligning.

Detection is deliberately conservative (see ``kwarg_conceal_ranges``): the
label is hidden only when it is byte-identical to a bare-identifier value, the
pair sits at ``(``-depth ≥ 1, and the bytes aren't string/comment. Statement
``x = x`` and mismatched ``foo(a=b)`` are left alone. v1 only matches pairs
that live on a single physical line.
"""

from .canvas import TAB_WIDTH
from .string_utils import (
    char_width, codepoint_at, utf8_codepoint_size,
)


def _is_ident_byte(b: Int) -> Bool:
    # A-Z, a-z, 0-9, '_' or any continuation/lead byte of a multi-byte
    # UTF-8 codepoint (so Unicode identifiers compare byte-wise too).
    return (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A) \
        or (b >= 0x30 and b <= 0x39) or b == 0x5F or b >= 0x80


def _is_space_byte(b: Int) -> Bool:
    return b == 0x20 or b == 0x09  # space / tab


def _in_spans(pos: Int, spans: List[Tuple[Int, Int]]) -> Bool:
    """True when ``pos`` falls inside any half-open ``[lo, hi)`` span."""
    for span in spans:
        if pos >= span[0] and pos < span[1]:
            return True
    return False


def kwarg_separator_for_extension(ext: String) -> Int:
    """Separator byte for keyword arguments, or ``-1`` when the language
    has none we compress. ``=`` for Python/Mojo, ``:`` for Swift."""
    if ext == String("py") or ext == String("pyi") or ext == String("mojo"):
        return 0x3D  # '='
    if ext == String("swift"):
        return 0x3A  # ':'
    return -1


def kwarg_conceal_ranges(
    line: String, sep_byte: Int, string_comment_spans: List[Tuple[Int, Int]],
) -> List[Tuple[Int, Int]]:
    """Byte ranges of ``line`` to hide so that ``label SEP label`` collapses
    to ``SEP label``.

    Single left-to-right pass tracking ``(`` nesting depth (only ``()`` —
    dict/list brackets are ignored so we target call arguments precisely).
    Bytes inside ``string_comment_spans`` are skipped for both paren counting
    and pattern matching. At depth ≥ 1, recognizes

        <boundary> LABEL ws* SEP ws* VALUE <boundary>

    where LABEL and VALUE are byte-identical bare identifiers, SEP is a lone
    separator (``==`` / ``::`` are rejected), the left boundary is ``(`` /
    ``,`` / whitespace and the right boundary is ``,`` / ``)`` / whitespace /
    end-of-line. Emits ``[label_start, sep_pos)`` — the label plus any
    whitespace before the separator.
    """
    var out = List[Tuple[Int, Int]]()
    if sep_byte < 0:
        return out^
    var bytes = line.as_bytes()
    var length = len(bytes)
    var depth = 0
    var offset = 0
    while offset < length:
        if _in_spans(offset, string_comment_spans):
            offset += 1
            continue
        var b = Int(bytes[offset])
        if b == 0x28:  # '('
            depth += 1
            offset += 1
            continue
        if b == 0x29:  # ')'
            if depth > 0:
                depth -= 1
            offset += 1
            continue
        if depth < 1 or not _is_ident_byte(b):
            offset += 1
            continue
        # Left boundary: walking back over any whitespace, the byte that
        # opens this argument must be '(' or ','. Rejects attribute targets
        # ("x.y="), the tail of a longer identifier, and — crucially — an
        # identifier that's only part of a larger expression, e.g. the
        # ``None`` in ``name: str | None = None`` (preceded by '|', not a
        # real keyword-argument boundary).
        if offset > 0:
            var w = offset - 1
            while w >= 0 and _is_space_byte(Int(bytes[w])):
                w -= 1
            if w >= 0:
                var previous = Int(bytes[w])
                if not (previous == 0x28 or previous == 0x2C):
                    # Not an argument start — skip this identifier run.
                    var s = offset + 1
                    while s < length and _is_ident_byte(Int(bytes[s])):
                        s += 1
                    offset = s
                    continue
        # Read the label identifier.
        var label_start = offset
        var scan_offset = offset
        while scan_offset < length and _is_ident_byte(Int(bytes[scan_offset])):
            scan_offset += 1
        var label_end = scan_offset
        # Skip whitespace up to the separator.
        var byte_offset = scan_offset
        while byte_offset < length and _is_space_byte(Int(bytes[byte_offset])):
            byte_offset += 1
        if byte_offset >= length or Int(bytes[byte_offset]) != sep_byte:
            offset = label_end
            continue
        var sep_pos = byte_offset
        # Reject doubled separators ('==', '::').
        if byte_offset + 1 < length and Int(bytes[byte_offset + 1]) == sep_byte:
            offset = byte_offset + 1
            continue
        # Skip whitespace after the separator, then read the value.
        var m = byte_offset + 1
        while m < length and _is_space_byte(Int(bytes[m])):
            m += 1
        var value_start = m
        var p = m
        while p < length and _is_ident_byte(Int(bytes[p])):
            p += 1
        var value_end = p
        if value_end == value_start:
            offset = label_end
            continue
        # Right boundary: end-of-line or ',' / ')' / whitespace.
        if p < length:
            var after = Int(bytes[p])
            if not (after == 0x2C or after == 0x29 or _is_space_byte(after)):
                offset = label_end
                continue
        # Identical name?
        var equal = (label_end - label_start) == (value_end - value_start)
        if equal:
            for t in range(label_end - label_start):
                if bytes[label_start + t] != bytes[value_start + t]:
                    equal = False
                    break
        if equal:
            out.append((label_start, sep_pos))
            offset = value_end
            continue
        offset = label_end
    return out^


def build_concealed_segment(
    seg: String, hide_ranges: List[Tuple[Int, Int]], sep_glyph: String,
) -> Tuple[String, List[Int], Int]:
    """Render ``seg`` with ``hide_ranges`` (byte ranges, in *segment*
    coordinates) removed.

    Each hide range covers ``[label_start, sep_pos)`` — the redundant label up
    to (but not including) the separator. The single byte at ``sep_pos`` (the
    first visible byte after a hidden range) is repainted as ``sep_glyph``
    instead of the literal ``=`` / ``:`` — pass ``"≡"`` to get the
    identical-to marker, or ``""`` to keep the original separator byte.

    Returns ``(display, byte_to_cell, cell_count)``. ``byte_to_cell`` has one
    entry per byte of ``seg`` (matching ``utf8_byte_cell_map``'s contract) so
    overlay passes can index it by raw buffer byte: hidden bytes collapse to
    the current display cell (zero width), visible codepoints advance it. The
    separator byte keeps its single ``byte_to_cell`` entry and advances one
    cell even though ``sep_glyph`` may be multi-byte (``≡`` is 3 UTF-8 bytes,
    one cell). ``cell_count`` is the cell just past the last glyph — the value
    overlays use when a span reaches end-of-segment.
    """
    var bytes = seg.as_bytes()
    var length = len(bytes)
    var byte_to_cell = List[Int]()
    var shown = List[UInt8]()
    var sep_bytes = sep_glyph.as_bytes()
    var cell = 0
    var offset = 0
    var previous_hidden = False
    while offset < length:
        if _in_spans(offset, hide_ranges):
            byte_to_cell.append(cell)  # collapsed — no glyph, no advance
            offset += 1
            previous_hidden = True
            continue
        # The first visible byte after a concealed label is the separator;
        # repaint it as the distinct marker (one cell, possibly multi-byte).
        if previous_hidden and len(sep_bytes) > 0:
            byte_to_cell.append(cell)
            for separator_index in range(len(sep_bytes)):
                shown.append(sep_bytes[separator_index])
            cell += 1
            offset += 1
            previous_hidden = False
            continue
        previous_hidden = False
        var b = Int(bytes[offset])
        if b == 0x09:  # tab expands to the next TAB_WIDTH boundary
            byte_to_cell.append(cell)
            shown.append(bytes[offset])
            cell += TAB_WIDTH - (cell % TAB_WIDTH)
            offset += 1
            continue
        var seq_len = utf8_codepoint_size(b)
        if offset + seq_len > length:
            seq_len = length - offset
        var glyph_start = offset
        for _ in range(seq_len):
            byte_to_cell.append(cell)
            shown.append(bytes[offset])
            offset += 1
        cell += char_width(codepoint_at(seg, glyph_start)[0])
    var display: String
    if len(shown) == 0:
        display = String("")
    else:
        display = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=shown.unsafe_ptr(), length=len(shown))))
    return (display, byte_to_cell^, cell)
