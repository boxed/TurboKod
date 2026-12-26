"""Tiny byte-level string helpers shared across modules.

These exist because we deliberately work in ``as_bytes()`` slices for
ASCII-prefix / digit / line-split work — the byte-wise form is faster
than a codepoint walk and avoids depending on whichever ``String`` API
shape ships in the current Mojo. Keeping all the duplicates in one
place stops them from drifting (the editorconfig copy used to differ
from the desktop copy by exactly one ``<`` vs. ``<=`` in a bounds check).
"""

from std.collections.list import List
from std.ffi import external_call


# Number of cells a tab byte expands to. ``Canvas.put_text`` aligns each
# tab to the next multiple of this width, and so must every byte↔cell
# converter below it (otherwise the painted glyph column and the cursor's
# computed column drift apart on any line containing a ``\t`` — the
# makefile / Go indentation case). Defined here, in the lowest layer, so
# both ``canvas.mojo`` (which re-exports it) and the converters share one
# value. Tab width is *column-dependent* — unlike ``char_width`` it can't
# be answered per-codepoint, so the converters thread the running column.
comptime TAB_WIDTH: Int = 4


def byte_slice(text: String, start: Int, end: Int) -> String:
    """Byte-range substring (no UTF-8 decoding). Tolerates out-of-range
    bounds, returning ``""`` when the range is empty or inverted."""
    var bytes = text.as_bytes()
    var s_start = start
    var s_end = end
    if s_start < 0:
        s_start = 0
    if s_end > len(bytes):
        s_end = len(bytes)
    if s_start >= s_end:
        return String("")
    return String(StringSpan(unsafe_from_utf8=bytes[s_start:s_end]))


def append_in_place(mut text: String, t: String):
    """``s += t`` for a string that lives on and is appended to again and
    again (a log, a streamed line), safe when something holds a copy of it.

    A ``String`` copy shares its bytes, and in this Mojo version ``+=`` on
    a string that shares them reallocates to *twice the capacity* every
    time, whether or not the text needed the room. Append, copy, append,
    copy — a capture some reader snapshots after each chunk — doubled a
    5 KB log's buffer per chunk: gigabytes after thirty lines, and an
    ``alloc failed`` abort soon after. An unshared string never has more
    than twice its length in capacity, so more than that means the append
    went through the shared path, and the bytes are copied out at their
    own size."""
    text += t
    var n = text.byte_length()
    if text.capacity_bytes() > 2 * n + 64:
        # Built before the assignment: the span borrows ``text``.
        var exact = byte_slice(text, 0, n)
        text = exact^


def utf8_prefix(text: String, max_bytes: Int) -> String:
    """The longest prefix of ``text`` of at most ``max_bytes`` bytes that ends
    on a codepoint boundary — a byte cap that can't split a character."""
    var bytes = text.as_bytes()
    if len(bytes) <= max_bytes:
        return text
    var end = max(0, max_bytes)
    while end > 0 and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return byte_slice(text, 0, end)


def utf8_floor(text: String, col: Int) -> Int:
    """``col`` moved back to the start of the codepoint it falls inside
    (clamped to ``[0, len(s)]``), so a slice there can't split one."""
    var bytes = text.as_bytes()
    var c = min(max(col, 0), len(bytes))
    while c > 0 and c < len(bytes) and (bytes[c] & 0xC0) == 0x80:
        c -= 1
    return c


def utf8_suffix(text: String, max_bytes: Int) -> String:
    """The longest suffix of ``text`` of at most ``max_bytes`` bytes that
    starts on a codepoint boundary."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    if length <= max_bytes:
        return text
    var start = length - max(0, max_bytes)
    while start < length and (bytes[start] & 0xC0) == 0x80:
        start += 1
    return byte_slice(text, start, length)


def starts_with(text: String, prefix: String) -> Bool:
    """``True`` iff ``text`` begins with ``prefix`` byte-for-byte."""
    var s_bytes = text.as_bytes()
    var prefix_bytes = prefix.as_bytes()
    if len(prefix_bytes) > len(s_bytes):
        return False
    for offset in range(len(prefix_bytes)):
        if s_bytes[offset] != prefix_bytes[offset]:
            return False
    return True


def is_ascii_digit(b: UInt8) -> Bool:
    """``[0-9]``."""
    return b >= 0x30 and b <= 0x39


def is_ascii_ident_start(b: UInt8) -> Bool:
    """``[A-Za-z_]`` — a byte that can open an ASCII identifier."""
    return (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A) \
        or b == 0x5F


def is_ascii_ident_byte(b: UInt8) -> Bool:
    """``[A-Za-z0-9_]`` — the ASCII identifier alphabet.

    One definition on purpose: the symbol index decides what gets indexed
    with it and Find Symbol decides what it extracts from a line with it,
    and a disagreement shows up as a picker entry that cannot be navigated
    to."""
    return is_ascii_ident_start(b) or is_ascii_digit(b)


def split_lines(text: String) -> List[String]:
    """Split on ``\\n``, keeping a final empty entry when ``text`` ends
    with a newline. This matches ``TextBuffer``'s "trailing newline →
    empty final line" convention used by the diff renderer and most of
    the editor surface."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    var offset = 0
    while offset < len(bytes):
        if bytes[offset] == 0x0A:
            out.append(String(StringSpan(unsafe_from_utf8=bytes[start:offset])))
            start = offset + 1
        offset += 1
    out.append(String(StringSpan(unsafe_from_utf8=bytes[start:len(bytes)])))
    return out^


def split_lines_no_trailing(text: String) -> List[String]:
    """Split on ``\\n``, dropping a trailing-newline-only empty line.
    Use for line-oriented external command output (``git`` porcelain,
    ``ls``-style) where every record is newline-terminated and a phantom
    blank entry at the end is undesirable."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var s = 0
    for offset in range(len(bytes)):
        if bytes[offset] == 0x0A:
            out.append(String(StringSpan(unsafe_from_utf8=bytes[s:offset])))
            s = offset + 1
    if s < len(bytes):
        out.append(String(StringSpan(unsafe_from_utf8=bytes[s:len(bytes)])))
    return out^


def string_list(*items: String) -> List[String]:
    """A ``List[String]`` of the arguments — for literal tables."""
    var out = List[String]()
    for x in items:
        out.append(String(x))
    return out^


def strip_trailing_newlines(text: String) -> String:
    """``text`` without any trailing ``\\r`` / ``\\n`` — for turning a line of
    captured output into one log / status line."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    while end > 0 and (bytes[end - 1] == 0x0A or bytes[end - 1] == 0x0D):
        end -= 1
    return text if end == len(bytes) else byte_slice(text, 0, end)


def split_whitespace(text: String) -> List[String]:
    """Split on runs of ASCII whitespace (space, tab, CR, LF), dropping
    empty pieces — ``"  a b\t c "`` → ``["a", "b", "c"]``."""
    var bytes = text.as_bytes()
    var out = List[String]()
    var start = -1
    for offset in range(len(bytes) + 1):
        var ws = offset == len(bytes) or bytes[offset] == 0x20 or bytes[offset] == 0x09 \
            or bytes[offset] == 0x0A or bytes[offset] == 0x0D
        if ws:
            if start >= 0:
                out.append(byte_slice(text, start, offset))
                start = -1
        elif start < 0:
            start = offset
    return out^


def split_args(text: String) -> List[String]:
    """Shell-style argv tokenizer: split on whitespace, but treat
    ``"..."`` and ``'...'`` as a single token whose interior whitespace
    is preserved (the quote characters themselves are stripped). Adjacent
    quoted/unquoted runs concatenate, mirroring POSIX shell — so
    ``foo"a b"`` becomes one token ``fooa b``. Crucial for LSP commands
    like ``iommi-lsp --ty-command "/path/to/ty server"`` where the
    second flag's value must reach the child as one argv entry.
    """
    var out = List[String]()
    var bytes = text.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        # Skip leading whitespace between tokens.
        while offset < length and (bytes[offset] == 0x20 or bytes[offset] == 0x09):
            offset += 1
        if offset >= length:
            break
        # Accumulate one token, honoring quotes.
        var token = List[UInt8]()
        var has_content = False
        while offset < length:
            var c = bytes[offset]
            if c == 0x20 or c == 0x09:
                break
            if c == 0x22:  # double quote
                offset += 1
                has_content = True
                while offset < length and bytes[offset] != 0x22:
                    # Inside ``"…"`` only ``\"`` and ``\\`` are escapes;
                    # leave other backslashes literal so a Windows path
                    # like ``"C:\\Users\\…"`` isn't mangled.
                    if bytes[offset] == 0x5C and offset + 1 < length \
                            and (bytes[offset + 1] == 0x22 or bytes[offset + 1] == 0x5C):
                        token.append(bytes[offset + 1])
                        offset += 2
                        continue
                    token.append(bytes[offset])
                    offset += 1
                if offset < length:  # consume closing quote
                    offset += 1
                continue
            if c == 0x27:  # single quote
                offset += 1
                has_content = True
                while offset < length and bytes[offset] != 0x27:
                    token.append(bytes[offset])
                    offset += 1
                if offset < length:
                    offset += 1
                continue
            token.append(c)
            has_content = True
            offset += 1
        if has_content:
            out.append(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=token.unsafe_ptr(), length=len(token)))))
    return out^


def join_args(argv: List[String]) -> String:
    """Round-trip-safe join: wrap tokens with shell-significant
    characters (spaces, tabs, or pre-existing quotes) in double quotes
    so the re-parser in ``split_args`` reconstructs
    the same argv. Without the re-quoting, editing a saved
    ``--ty-command "/path/to/ty server"`` would silently lose the
    grouping the next time the dialog opened.
    """
    var out = String("")
    for argument_index in range(len(argv)):
        if argument_index > 0:
            out = out + String(" ")
        out = out + _shell_quote(argv[argument_index])
    return out^


def _shell_quote(text: String) -> String:
    """Return ``text`` unchanged when it contains no shell-significant
    bytes; otherwise wrap it in double quotes with embedded ``"`` and
    ``\\`` escaped. Single quotes are passed through inside ``"…"``
    so they don't need their own handling. Empty input is rendered as
    ``""`` so it survives a re-split as a real (empty) token rather
    than getting dropped."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return String("\"\"")
    var needs_quote = False
    for ref byte in bytes:
        if byte == 0x20 or byte == 0x09 or byte == 0x22 or byte == 0x27 \
                or byte == 0x5C:
            needs_quote = True
            break
    if not needs_quote:
        return text
    var buffer = List[UInt8]()
    buffer.append(0x22)  # opening "
    for ref c in bytes:
        if c == 0x22 or c == 0x5C:
            buffer.append(0x5C)
        buffer.append(c)
    buffer.append(0x22)  # closing "
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=len(buffer))))


def shell_escape_path(path: String) -> String:
    """Backslash-escape the shell-significant ASCII characters in ``path`` so a
    file path dragged onto a terminal pane reaches the program running there
    intact — the same transformation a terminal emulator applies on
    drag-to-insert. Only the ASCII metacharacters are escaped; multi-byte
    UTF-8 bytes (>= 0x80) pass through untouched."""
    var specials = String(" \t\n\\'\"`$()[]{}<>|;&#*?!~").as_bytes()
    var bytes = path.as_bytes()
    var out = List[UInt8]()
    for ref byte in bytes:
        var special = False
        for ref current_byte in specials:
            if current_byte == byte:
                special = True
                break
        if special:
            out.append(0x5C)  # backslash
        out.append(byte)
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def shell_fetch(dest: String, url: String) -> String:
    """``curl`` of ``url`` to ``dest.part``, for an ``sh -c`` line under
    ``set -e``; ``shell_move_into_place(dest)`` finishes it. ``curl -o``
    writes as the bytes arrive, so a download cut off halfway, written to
    ``dest`` itself, was left there looking installed."""
    return String("curl -fsSL -o ") + shell_single_quote(dest + String(".part")) \
        + String(" ") + shell_single_quote(url)


def shell_move_into_place(dest: String) -> String:
    """The ``mv`` that puts ``shell_fetch``'s whole download at ``dest``."""
    return String("mv -f ") + shell_single_quote(dest + String(".part")) \
        + String(" ") + shell_single_quote(dest)


def shell_single_quote(text: String) -> String:
    """Wrap ``text`` in single quotes for ``/bin/sh``, turning each embedded
    ``'`` into the standard ``'\\''`` close/escape/reopen sequence. Works on
    raw bytes so multibyte UTF-8 passes through intact."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    out.append(0x27)
    for ref byte in bytes:
        if byte == 0x27:
            out.append(0x27)
            out.append(0x5C)
            out.append(0x27)
            out.append(0x27)
        else:
            out.append(byte)
    out.append(0x27)
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def shell_command(program: String, args: List[String]) -> String:
    """``program`` and ``args`` as one ``/bin/sh`` command line, each
    single-quoted."""
    var out = shell_single_quote(program)
    for arg in args:
        out += String(" ") + shell_single_quote(arg)
    return out^


def escape_drop_paths(paths: String) -> String:
    """Turn a newline-separated list of dropped file paths into the text a
    terminal pane should receive: each path shell-escaped (``shell_escape_path``),
    joined by single spaces, with a trailing space — matching a terminal
    emulator's drop, which leaves the cursor ready for the next token. Blank
    entries are skipped; an all-blank input yields the empty string."""
    var out = String("")
    var lines = split_lines_no_trailing(paths)
    for ref line in lines:
        if len(line.as_bytes()) == 0:
            continue
        if len(out.as_bytes()) > 0:
            out += " "
        out += shell_escape_path(line)
    if len(out.as_bytes()) > 0:
        out += " "
    return out


def is_printable_text_key(key: UInt32) -> Bool:
    """Is ``key`` a codepoint that should be *typed into text*?

    ASCII 0x20-0x7E, the non-ASCII BMP from 0xA0 up to the surrogates,
    and everything above the BMP private-use area (which is what lets
    emoji, U+1F600…, through). Excluded, each for a reason:

    * ``< 0x20``, ``0x7F``, ``0x80-0x9F`` — the C0/C1 control ranges.
    * ``0xD800-0xDFFF`` — surrogates; ``chr()`` on a lone one aborts the
      process in this toolchain.
    * ``0xE000-0xF8FF`` — the PUA block our ``KEY_*`` special-key
      sentinels live in. A PUA glyph (a Nerd Font icon) therefore can't
      be typed directly, though it still pastes.

    The single source of truth for the rule, because it was written out
    three times — ``editor``, ``merge_view``, and a fourth site,
    ``text_field``, that only ever had the ASCII half and so silently
    dropped every accented letter typed into a dialog. Type-ahead list
    jumping is a different question and keeps its own
    ``is_printable_ascii``."""
    return (UInt32(0x20) <= key and key < UInt32(0x7F)) \
        or (UInt32(0xA0) <= key and key < UInt32(0xD800)) \
        or key > UInt32(0xF8FF)


def char_width(cp: Int) -> Int:
    """Cells a single codepoint occupies: ``2`` for wide codepoints (emoji,
    CJK and other East Asian wide / fullwidth text), ``1`` for everything
    else.

    This is the single source of truth for cell width. Every loop that
    converts between a byte/codepoint position and a screen column — in
    ``Canvas.put_text``, the soft-wrap segmenter, the editor's
    byte↔cell converters, the overlay cell maps — funnels through it, so
    the layout the editor reasons about always matches what is painted.
    The Swift renderer doesn't recompute it: ``pack_canvas`` sends each
    cell's width along.

    The table is Ghostty's (``ghostty_unicode_codepoint_width``), the same
    one the terminal panes lay out their output with, so an editor and a
    terminal agree on where a glyph lands. Two deliberate departures, both
    because every codepoint here gets a cell of its own:

    * Ghostty's zero-width codepoints (combining marks, ZWJ, variation
      selectors, controls) count as 1. A terminal attaches them to the
      previous cell; we don't model grapheme clusters, so they keep a
      cell rather than collapsing onto a neighbor.
    * Regional-indicator letters (``0x1F1E6..0x1F1FF``) stay 1, so a
      two-codepoint flag reserves two cells, as most terminals render it,
      instead of four."""
    # Fast path: the first wide codepoint is U+1100 (Hangul Jamo), so
    # ASCII, Latin, Greek, Cyrillic, Hebrew, Arabic, Indic … are all one
    # cell without a call.
    if cp < 0x1100:
        return 1
    if 0x1F1E6 <= cp and cp <= 0x1F1FF:
        return 1
    var w = Int(external_call["ghostty_unicode_codepoint_width", UInt8](
        UInt32(cp)
    ))
    return 2 if w == 2 else 1


def display_columns(text: String) -> Int:
    """Count terminal cells ``text`` occupies when painted by
    ``Canvas.put_text`` — wide glyphs (emoji, CJK) count 2, everything
    else 1 (see ``char_width``), a tab included. ``put_text`` expands a
    tab to the next ``TAB_WIDTH`` stop, so measure text that can hold one
    with ``text_cells``.

    Use this (not ``len(s.as_bytes())``) anywhere the result is fed
    into layout: dropdown widths, title-bar offsets, status-bar
    right-alignment, ``put_text`` start positions computed by
    subtracting label width from a right edge. Byte length over-counts
    multi-byte glyphs (an em dash adds 3, ``ä`` adds 2), which used to
    reserve too many cells for non-ASCII labels and — in the menu's
    per-byte paint loop — emit one cell per continuation byte.

    ASCII text — nearly every label and line — is one cell a byte and
    is recognized 32 bytes at a time (``_one_cell_run``)."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var offset = 0
    var cols = 0
    while offset < length:
        var run = _one_cell_run(bytes, offset, length, False)
        cols += run - offset
        offset = run
        if offset >= length:
            break
        var info = codepoint_at(text, offset)
        cols += char_width(info[0])
        offset += info[1]
    return cols


def truncate_to_columns(text: String, max_cols: Int) -> String:
    """Longest codepoint-aligned *prefix* of ``text`` that fits in ``max_cols``
    display columns (``char_width``).

    Use this instead of slicing ``as_bytes()`` at a column offset: byte
    slicing over-counts multi-byte glyphs (so a label that would fit gets
    truncated early) and can cut mid-codepoint, producing invalid UTF-8 when
    the fragment is handed to ``StringSpan(unsafe_from_utf8=...)``. Returns
    ``""`` for ``max_cols <= 0`` and ``text`` unchanged when it already fits."""
    if max_cols <= 0:
        return String("")
    var bytes = text.as_bytes()
    var length = len(bytes)
    var cols = 0
    var offset = 0
    while offset < length:
        var info = codepoint_at(text, offset)
        var width = char_width(info[0])
        if cols + width > max_cols:
            break
        cols += width
        offset += info[1]
    if offset >= length:
        return text
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr(), length=offset)))


def tail_to_columns(text: String, max_cols: Int) -> String:
    """Longest codepoint-aligned *suffix* of ``text`` that fits in ``max_cols``
    display columns.

    The right-aligned-truncation counterpart of ``truncate_to_columns``: use
    for paths and branch names shown with the tail visible, instead of a raw
    ``start = len(bytes) - max_cols`` byte offset (which over-counts wide
    glyphs and can slice mid-codepoint). Returns ``""`` for ``max_cols <= 0``
    and ``text`` unchanged when it already fits."""
    if max_cols <= 0:
        return String("")
    var bytes = text.as_bytes()
    var length = len(bytes)
    var total = display_columns(text)
    if total <= max_cols:
        return text
    var offset = 0
    while offset < length and total > max_cols:
        var info = codepoint_at(text, offset)
        total -= char_width(info[0])
        offset += info[1]
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(offset), length=length - offset)))


def same_text(a: String, b: String) -> Bool:
    """``a == b``, settled by a pointer compare when the two share their
    bytes — an unchanged copy of a line does, strings being copy-on-write.
    Two heap strings at the same address with the same length *are* the
    same bytes: a copy holding a reference keeps the buffer from being
    freed or written in place."""
    var a_bytes = a.as_bytes()
    var b_bytes = b.as_bytes()
    if len(a_bytes) != len(b_bytes):
        return False
    if a_bytes.unsafe_ptr() == b_bytes.unsafe_ptr():
        return True
    return a == b


def string_from_address(ptr: Int, n: Int) -> String:
    """A copy of the ``n`` bytes at ``ptr`` (what a C caller, or a C
    library, handed over) as a ``String``; empty for a null pointer."""
    if ptr == 0 or n <= 0:
        return String("")
    var p = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=ptr)
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=p, length=n)))


def scan_decimal(bytes: Span[UInt8, _], mut p: Int) -> Int:
    """The ASCII decimal at ``bytes[p:]``, advancing ``p`` past it; -1
    (``p`` unchanged) when there's no digit there."""
    var start = p
    var v = 0
    while p < len(bytes) and is_ascii_digit(bytes[p]):
        v = v * 10 + Int(bytes[p] - 0x30)
        p += 1
    return v if p > start else -1


def parse_uint_range(bytes: Span[UInt8, _], start: Int, end: Int) -> Int:
    """Parse ``bytes[start:end]`` as a non-negative decimal; ``-1`` when the
    range is empty or holds a non-digit."""
    if end <= start:
        return -1
    var n = 0
    for offset in range(start, end):
        if not is_ascii_digit(bytes[offset]):
            return -1
        n = n * 10 + Int(bytes[offset] - 0x30)
    return n


def parse_int_all(text: String) -> Int:
    """Parse ``text`` as a non-negative decimal; return ``-1`` if any byte
    isn't a digit or the string is empty."""
    return parse_uint_range(text.as_bytes(), 0, len(text.as_bytes()))


def codepoint_at(text: String, col: Int) -> Tuple[Int, Int]:
    """Decode one UTF-8 codepoint at byte ``col`` in ``text``.

    Returns ``(codepoint, byte_size)``. Past-EOL or truncated UTF-8
    returns ``(0, 1)`` so callers can advance one byte and try again
    rather than looping forever on malformed input."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    if col < 0 or col >= length:
        return (0, 1)
    var c = Int(bytes[col])
    if c < 0x80:
        return (c, 1)
    var size = 1
    if (c & 0xE0) == 0xC0:
        size = 2
    elif (c & 0xF0) == 0xE0:
        size = 3
    elif (c & 0xF8) == 0xF0:
        size = 4
    if size == 1 or col + size > length:
        return (c, 1)
    # Validate the expected continuation bytes. A malformed sequence decodes
    # as the lead byte alone (advance 1) rather than masking garbage and
    # swallowing the following valid bytes, which would skew the cell↔byte map.
    for byte_index in range(1, size):
        if (Int(bytes[col + byte_index]) & 0xC0) != 0x80:
            return (c, 1)
    if size == 2:
        return (((c & 0x1F) << 6) | (Int(bytes[col + 1]) & 0x3F), 2)
    if size == 3:
        return (
            ((c & 0x0F) << 12)
            | ((Int(bytes[col + 1]) & 0x3F) << 6)
            | (Int(bytes[col + 2]) & 0x3F),
            3,
        )
    return (
        ((c & 0x07) << 18)
        | ((Int(bytes[col + 1]) & 0x3F) << 12)
        | ((Int(bytes[col + 2]) & 0x3F) << 6)
        | (Int(bytes[col + 3]) & 0x3F),
        4,
    )


def is_word_codepoint(cp: Int) -> Bool:
    """``True`` if ``cp`` should be treated as part of a word — for
    word-left/right movement, double-click selection, and spell-check
    tokenization. The three sites used to each have their own ASCII-only
    check, which split ``Godkänn`` into ``Godk``/``ä``/``nn`` because
    ``ä`` is two non-letter UTF-8 bytes; this helper unifies them on a
    pragmatic Unicode-letter set.

    Includes:

    * ASCII alphanumeric and underscore.
    * Latin-1 letters (À-ÿ, skipping ``×`` and ``÷``).
    * Latin Extended-A/B and IPA (0x100–0x2AF).
    * Greek (0x370–0x3FF), Cyrillic (0x400–0x4FF).
    * The bulk of the BMP letter range — Armenian / Hebrew / Arabic /
      Devanagari / Thai / Georgian / etc. (0x500–0x1FFF).
    * Hiragana, Katakana, CJK ideographs, Hangul (0x3040–0xD7AF) and
      CJK compatibility ideographs (0xF900–0xFAFF).

    Excluded: Latin-1 punctuation (¡-¿), math signs, NBSP, the rest of
    the BMP symbol/punctuation blocks, and everything in the SMP
    (emoji, less common scripts) — the SMP exclusion makes word
    boundaries break around emoji, which is what users expect."""
    if cp == 0x5F:
        return True
    if 0x30 <= cp and cp <= 0x39:
        return True
    if 0x41 <= cp and cp <= 0x5A:
        return True
    if 0x61 <= cp and cp <= 0x7A:
        return True
    if 0xC0 <= cp and cp <= 0xFF:
        return cp != 0xD7 and cp != 0xF7
    if 0x100 <= cp and cp <= 0x2AF:
        return True
    if 0x370 <= cp and cp <= 0x3FF:
        return True
    if 0x400 <= cp and cp <= 0x4FF:
        return True
    if 0x500 <= cp and cp <= 0x1FFF:
        return True
    if 0x3040 <= cp and cp <= 0xD7AF:
        return True
    if 0xF900 <= cp and cp <= 0xFAFF:
        return True
    return False


def is_space_codepoint(cp: Int) -> Bool:
    """``True`` for an inline whitespace codepoint (space or tab). Used by
    word-movement to skip whitespace without treating it as a token."""
    return cp == 0x20 or cp == 0x09


def word_char_step(text: String, col: Int) -> Tuple[Bool, Int]:
    """``(is_word_char, byte_advance)`` for the codepoint at byte ``col``.

    advance is the UTF-8 byte length of the codepoint, so callers walk
    a byte array one codepoint at a time:

    .. code-block:: mojo

        var c = col
        while c < n:
            var step = word_char_step(line, c)
            if not step[0]: break
            c += step[1]

    Past-EOL or invalid UTF-8 returns ``(False, 1)`` so a broken
    sequence advances one byte and the loop terminates."""
    var info = codepoint_at(text, col)
    return (is_word_codepoint(info[0]), info[1])


def word_start_before(line: String, col: Int) -> Int:
    """Where the run of word codepoints ending at ``col`` starts — ``col``
    itself when the codepoint before it isn't one. By codepoint, so
    ``Godkänn`` is one word."""
    var c = col
    while c > 0:
        var previous = previous_codepoint_start(line, c)
        if not is_word_codepoint(codepoint_at(line, previous)[0]):
            break
        c = previous
    return c


def word_end_from(line: String, col: Int) -> Int:
    """Where the run of word codepoints starting at ``col`` ends — ``col``
    itself when the codepoint there isn't one."""
    var length = len(line.as_bytes())
    var c = col
    while c < length:
        var info = codepoint_at(line, c)
        if not is_word_codepoint(info[0]):
            break
        c += info[1]
    return c


def next_token_end(line: String, col: Int) -> Int:
    """Byte offset of the end of the next token in ``line`` from ``col``
    — the word-right motion of the editor and of text fields.

    A token is either a maximal run of word codepoints (``span``,
    ``Godkänn``) or a maximal run of one repeated punctuation codepoint
    (``{{`` is one token, ``="`` is two). Leading whitespace is skipped,
    so one press lands on the end of the next meaningful run —
    ``<span class="`` stops after ``<``, after ``span``, after ``class``,
    after ``=``, after ``"``, … Walks by UTF-8 codepoint, so boundaries
    land on character edges in non-ASCII text."""
    var length = len(line.as_bytes())
    if col >= length:
        return length
    var c = max(col, 0)
    while c < length:
        var info = codepoint_at(line, c)
        if not is_space_codepoint(info[0]):
            break
        c += info[1]
    if c >= length:
        return c
    var first = codepoint_at(line, c)
    if is_word_codepoint(first[0]):
        while c < length:
            var step = word_char_step(line, c)
            if not step[0]:
                break
            c += step[1]
    else:
        while c < length:
            var info = codepoint_at(line, c)
            if info[0] != first[0]:
                break
            c += info[1]
    return c


def previous_token_start(line: String, col: Int) -> Int:
    """Mirror of ``next_token_end`` going left: the start of the previous
    token (word run or repeated-punctuation run), after skipping any
    whitespace to the left of ``col``."""
    var c = min(col, len(line.as_bytes()))
    while c > 0:
        var previous = previous_codepoint_start(line, c)
        if not is_space_codepoint(codepoint_at(line, previous)[0]):
            break
        c = previous
    if c <= 0:
        return 0
    var first = codepoint_at(line, previous_codepoint_start(line, c))
    var word = is_word_codepoint(first[0])
    while c > 0:
        var previous = previous_codepoint_start(line, c)
        var cp = codepoint_at(line, previous)[0]
        if word:
            if not is_word_codepoint(cp):
                break
        elif cp != first[0]:
            break
        c = previous
    return c


def previous_codepoint_start(text: String, col: Int) -> Int:
    """Byte offset of the codepoint that ends at ``col``. Use to walk
    a byte array backwards one codepoint at a time. ``col == 0`` returns
    ``0``.

    ``col`` is clamped to ``len(s)`` — the backward mirror of
    ``utf8_step_forward``'s forward clamp, and the same past-EOL
    tolerance ``codepoint_at`` has. A ``col`` past the end (a caret
    column left over from a longer version of the line, a multi-caret
    ``column_shift`` that overshot) then walks back from the last byte
    instead of indexing out of bounds, which aborts the process."""
    if col <= 0:
        return 0
    var bytes = text.as_bytes()
    var length = len(bytes)
    if length == 0:
        return 0
    var c = col - 1
    if c > length - 1:
        c = length - 1
    while c > 0 and (Int(bytes[c]) & 0xC0) == 0x80:
        c -= 1
    return c


comptime _SIMD_WIDTH: Int = 32
"""Bytes per SIMD step of ``_one_cell_run`` (as ``case_fold.FOLD_W``)."""


def _one_cell_run(
    bytes: Span[UInt8, _], lo: Int, hi: Int, tabs_expand: Bool,
) -> Int:
    """The first index in ``bytes[lo:hi]`` whose byte is not exactly one cell
    — not ASCII, or (with ``tabs_expand``) a tab — or ``hi``. Checked 32
    bytes at a time, so the caller's per-codepoint loop only handles the
    bytes that need it. Most text needs none: measuring every line of a
    19k-line file took 555 us a byte at a time and takes 180 this way
    (1160 us to 173 for ``display_columns``, which decoded every
    codepoint)."""
    var p = bytes.unsafe_ptr()
    var high = SIMD[DType.uint8, _SIMD_WIDTH](0x80)
    var tab = SIMD[DType.uint8, _SIMD_WIDTH](0x09)
    var offset = lo
    while offset + _SIMD_WIDTH <= hi:
        var v = p.unsafe_offset(offset).unsafe_load[width=_SIMD_WIDTH]()
        var odd = v.ge(high)
        if tabs_expand:
            odd = odd | v.eq(tab)
        if odd.reduce_or():
            break  # the loop below finds which of these 32 it is
        offset += _SIMD_WIDTH
    while offset < hi:
        var c = p.unsafe_offset(offset)[]
        if c >= 0x80 or (tabs_expand and c == 0x09):
            return offset
        offset += 1
    return hi


def cells_between(line: String, lo: Int, hi: Int) -> Int:
    """Display columns spanned by ``line``'s bytes ``[lo, hi)``, starting
    from column 0 at ``lo``: codepoints are walked summing ``char_width``
    (emoji count two) and a tab advances to the next ``TAB_WIDTH``
    boundary, as ``Canvas.put_text`` paints them. The one loop behind
    every byte → cell conversion."""
    var bytes = line.as_bytes()
    var end = min(hi, len(bytes))
    var offset = max(lo, 0)
    var cells = 0
    while offset < end:
        # ASCII is one cell a byte: no decoding, 32 at a time.
        var run = _one_cell_run(bytes, offset, end, True)
        cells += run - offset
        offset = run
        if offset >= end:
            break
        if bytes[offset] == 0x09:
            cells += TAB_WIDTH - (cells % TAB_WIDTH)
            offset += 1
            continue
        var info = codepoint_at(line, offset)
        cells += char_width(info[0])
        offset += info[1]
    return cells


def text_cells(text: String) -> Int:
    """Cells ``Canvas.put_text(text)`` paints from column 0: wide glyphs
    two, a tab to the next ``TAB_WIDTH`` stop (``cells_between`` over the
    whole string)."""
    return cells_between(text, 0, len(text.as_bytes()))


def seg_cell_offset(
    line: String, seg_start: Int, seg_end: Int, target_byte: Int,
) -> Int:
    """Cells from the left edge of ``line``'s segment ``[seg_start,
    seg_end)`` to ``target_byte``, clamped into the segment — what a wrap
    row or a horizontally scrolled row needs to place a caret or a span."""
    if target_byte <= seg_start:
        return 0
    return cells_between(line, seg_start, min(target_byte, seg_end))


def byte_of_cell_in(
    line: String, seg_start: Int, seg_end: Int, cell_col: Int,
) -> Int:
    """Byte offset inside ``[seg_start, seg_end]`` at cell column
    ``cell_col`` counted from ``seg_start`` — the inverse of
    ``seg_cell_offset``, clamped to ``seg_end`` (and the line's end).
    A column inside a wide glyph — the right half of an emoji, or
    within a tab's expansion — has no codepoint of its own, so it snaps
    to the start of that glyph."""
    if cell_col <= 0:
        return seg_start
    var bytes = line.as_bytes()
    var end = min(seg_end, len(bytes))
    var cell = 0
    var offset = seg_start
    while offset < end and cell < cell_col:
        var b = Int(bytes[offset])
        var w: Int
        var step: Int
        if b == 0x09:
            w = TAB_WIDTH - (cell % TAB_WIDTH)
            step = 1
        elif b < 0x80:
            w = 1
            step = 1
        else:
            var info = codepoint_at(line, offset)
            w = char_width(info[0])
            step = info[1]
        if cell + w > cell_col:
            break
        cell += w
        offset += step
    return offset


def utf8_cell_of_byte(line: String, byte_col: Int) -> Int:
    """Cell column for byte offset ``byte_col`` in ``line``
    (``cells_between`` from the start); past-EOL bytes consume one
    virtual cell each so cursors parked to the right of the last character
    stay distinguishable in vertical-movement bookkeeping."""
    if byte_col <= 0:
        return 0
    var length = len(line.as_bytes())
    var cell = cells_between(line, 0, byte_col)
    if byte_col > length:
        cell += byte_col - length
    return cell


def utf8_byte_of_cell(line: String, cell_col: Int) -> Int:
    """Byte offset of the codepoint at cell column ``cell_col`` in ``line``,
    clamped to ``len(line)``. Used to translate a remembered cell column from
    one row to another during vertical movement, and to resolve a click's
    cell column to a byte. When ``cell_col`` lands inside a wide glyph — the
    right half of an emoji or anywhere within a tab's expansion — there is no
    codepoint to point at, so we snap to the start of that glyph."""
    return byte_of_cell_in(line, 0, len(line.as_bytes()), cell_col)


def char_class(cp: Int) -> Int:
    """Three-way character class used by ``word_range_at``. Word chars
    cluster, whitespace clusters, everything else clusters as "punctuation"
    — so a double-click on punctuation selects the run of punctuation, not
    just the single byte. Operates on a codepoint (not a byte) so non-ASCII
    letters cluster correctly with their ASCII neighbors (``ä`` and ``n``
    end up in the same word)."""
    if is_word_codepoint(cp):
        return 1
    if cp == 0x20 or cp == 0x09:
        return 2
    return 3


def word_range_at(line: String, col: Int) -> Tuple[Int, Int]:
    """Return the (start, end) byte range of the contiguous run of the same
    character class around ``col``. Empty range when ``col`` is at or past
    end of line. Walks by UTF-8 codepoint so a multibyte letter (``ä``)
    groups with its ASCII neighbors instead of breaking the selection in
    the middle of the codepoint."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    if col < 0 or col >= length:
        return (col, col)
    var here = codepoint_at(line, col)
    var cls = char_class(here[0])
    var start = col
    while start > 0:
        var previous = previous_codepoint_start(line, start)
        var info = codepoint_at(line, previous)
        if char_class(info[0]) != cls:
            break
        start = previous
    var end = col + here[1]
    while end < length:
        var info = codepoint_at(line, end)
        if char_class(info[0]) != cls:
            break
        end += info[1]
    return (start, end)


def utf8_codepoint_size(b: Int) -> Int:
    """Byte length of a UTF-8 codepoint with lead byte ``b``. Returns 1
    on invalid leads / continuation bytes so a stray byte never traps a
    walker in an infinite no-op loop. Single source for both editor
    cursor stepping and ``text_view`` soft-wrap segmentation."""
    if b < 0x80:
        return 1
    if (b & 0xE0) == 0xC0:
        return 2
    if (b & 0xF0) == 0xE0:
        return 3
    if (b & 0xF8) == 0xF0:
        return 4
    return 1


def utf8_step_forward(text: String, col: Int) -> Int:
    """Byte offset of the codepoint boundary one step forward from ``col``,
    clamped to ``len(s)``. Single source for the editor and text-field
    forward-by-one-codepoint cursor steps."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    if col >= length:
        return length
    var next_position = col + utf8_codepoint_size(Int(bytes[col]))
    if next_position > length:
        next_position = length
    return next_position


def past_empty_match(text: Span[UInt8, _], at: Int) -> Int:
    """Where to search next after an empty regex match at byte ``at``: past
    the whole character there, as a search starting inside one can match
    inside it (and a replacement would split it); past the end at the end,
    so a ``while pos <= len`` walk stops."""
    if at >= len(text):
        return at + 1
    return min(at + utf8_codepoint_size(Int(text[at])), len(text))


def leading_indent_bytes(line: String) -> Int:
    """Byte count of leading ASCII spaces and tabs. A byte count, not a
    cell width: a tab is one byte but expands to the next ``TAB_WIDTH``
    stop (use ``cells_between(line, 0, n)`` for cells). Used by
    soft-wrap to compute hanging indent and by the editor's
    smart-indent paths to copy a parent line's indentation."""
    var bytes = line.as_bytes()
    var offset = 0
    while offset < len(bytes) and (bytes[offset] == 0x20 or bytes[offset] == 0x09):
        offset += 1
    return offset


def trailing_ws_start(line: String, end: Int) -> Int:
    """Where the run of ASCII spaces / tabs ending at byte ``end`` begins —
    ``end`` itself when ``line[end - 1]`` isn't whitespace. The mirror of
    ``leading_indent_bytes``."""
    var bytes = line.as_bytes()
    var p = min(end, len(bytes))
    while p > 0 and (bytes[p - 1] == 0x20 or bytes[p - 1] == 0x09):
        p -= 1
    return p


def parse_int_prefix(text: String, start: Int, stop: Int) -> Int:
    """Parse digits in ``text[start:stop]`` until the first non-digit (or
    ``stop``). Returns ``-1`` when ``start`` is already past a non-digit
    so callers can distinguish "no number" from "number that happens to
    be 0"."""
    var bytes = text.as_bytes()
    var offset = start
    var n = 0
    var saw = False
    while offset < stop and offset < len(bytes):
        var c = Int(bytes[offset])
        if c < 0x30 or c > 0x39:
            break
        n = n * 10 + (c - 0x30)
        saw = True
        offset += 1
    if not saw:
        return -1
    return n


def percent_encode_uri_path(text: String) -> String:
    """Percent-encode ``text`` for use as a URI path, keeping the RFC 3986
    unreserved set (``A-Z a-z 0-9 - _ . ~``) and ``/`` literal.

    ``/`` stays unescaped because every caller is encoding something that
    is *already* a path: a filesystem path for a ``file://`` URI, or a git
    branch name like ``feature/thing`` whose slashes are real separators in
    the forge URL. Everything else — spaces, ``#``, ``?``, any non-ASCII
    byte — becomes ``%XX`` with uppercase hex, which is what spec-compliant
    servers and language servers expect.
    """
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    for ref byte in bytes:
        var c = Int(byte)
        var unreserved = (0x41 <= c and c <= 0x5A) \
            or (0x61 <= c and c <= 0x7A) \
            or (0x30 <= c and c <= 0x39) \
            or c == 0x2D or c == 0x5F or c == 0x2E or c == 0x7E \
            or c == 0x2F
        if unreserved:
            out.append(byte)
        else:
            var hi = (c >> 4) & 0xF
            var lo = c & 0xF
            out.append(0x25)            # '%'
            out.append(UInt8(0x30 + hi) if hi < 10 else UInt8(0x41 + hi - 10))
            out.append(UInt8(0x30 + lo) if lo < 10 else UInt8(0x41 + lo - 10))
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=len(out))))


def split_open_arg(arg: String) -> Tuple[String, Int]:
    """Split a launcher open-arg ``<path>[\\x1f<line>]`` into
    ``(path, line)``, ``line`` 1-based or 0 when absent / malformed. The
    native wrapper and a second ``tk`` invocation append ``\\x1f<line>``
    when forwarding a ``turbokod://open?...&line=N`` URL; plain paths come
    through unchanged."""
    var bytes = arg.as_bytes()
    for offset in range(len(bytes)):
        if bytes[offset] == 0x1F:
            var line = parse_int_prefix(arg, offset + 1, len(bytes))
            return (byte_slice(arg, 0, offset), line if line > 0 else 0)
    return (arg, 0)


def append_utf8(mut out: List[UInt8], cp: Int):
    """Append ``cp``'s UTF-8 encoding to ``out``. Handles the full
    1- to 4-byte range so any normalized codepoint round-trips
    cleanly. Negative / oversized inputs are clamped to ``?``
    rather than emitted as malformed UTF-8."""
    if cp < 0 or cp > 0x10FFFF:
        out.append(UInt8(0x3F))
        return
    if cp < 0x80:
        out.append(UInt8(cp))
        return
    if cp < 0x800:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
        return
    if cp < 0x10000:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
        return
    out.append(UInt8(0xF0 | (cp >> 18)))
    out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
    out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
    out.append(UInt8(0x80 | (cp & 0x3F)))


def hex_digit_value(b: Int) -> Int:
    """Value of ASCII hex digit ``b`` (either case), or ``-1``."""
    if 0x30 <= b and b <= 0x39:
        return b - 0x30
    if 0x41 <= b and b <= 0x46:
        return b - 0x41 + 10
    if 0x61 <= b and b <= 0x66:
        return b - 0x61 + 10
    return -1


def hex_digit_byte(n: Int) -> Int:
    """Lowercase ASCII hex digit for nibble ``n`` (0..15)."""
    return 0x30 + n if n < 10 else 0x61 + (n - 10)


def fnv32(text: String) -> UInt32:
    """32-bit FNV-1a of ``text``'s bytes — for bucketing a short key (a
    word, an author's name)."""
    var h = UInt32(2166136261)
    for byte in text.as_bytes():
        h = (h ^ UInt32(byte)) * UInt32(16777619)
    return h


def fnv_start() -> UInt64:
    """The FNV-1a offset basis: where a ``fnv_int`` / ``fnv_str`` chain
    starts. For a cheap "did any of this change?" fingerprint of state
    that would otherwise be serialized just to be compared."""
    return UInt64(0xCBF29CE484222325)


def fnv_int(h: UInt64, v: Int) -> UInt64:
    """``h`` with the integer ``v`` mixed in."""
    return (h ^ UInt64(v)) * UInt64(0x100000001B3)


def fnv_str(h: UInt64, text: String) -> UInt64:
    """``h`` with ``text``'s bytes, then its length, mixed in (the length
    keeps ``"ab", "c"`` apart from ``"a", "bc"``)."""
    var out = h
    var bytes = text.as_bytes()
    for ref byte in bytes:
        out = (out ^ UInt64(byte)) * UInt64(0x100000001B3)
    return fnv_int(out, len(bytes))
