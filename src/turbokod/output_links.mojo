"""Clickable file:line + URL link detection for output panes.

Both the debug/run pane (``debug_pane.mojo``, ``TextLog``-backed) and the
test pane (``test_pane.mojo``, ``Vt``-backed) scan their output lines for
navigable spans — Python tracebacks (``File "<path>", line N``), the bare
``<path>:<N>`` form (pytest / compilers / linters), and ``http(s)://`` URLs
(opened in the system browser). The scanners are pure String→spans functions
with no rendering dependency, so they live here and both panes overlay the
results onto whatever grid they paint into.

``cell_start`` / ``cell_end`` are cell counts (``char_width`` per codepoint)
from the start of the line, matching how ``Canvas.put_text`` advances
columns — callers convert
directly to screen X without redoing the UTF-8 walk.
"""

from std.collections.list import List

from .string_utils import char_width, codepoint_at, scan_decimal
from .geometry import Point
from .canvas import Canvas
from .colors import Attr, LIGHT_BLUE, PANE_BG, STYLE_UNDERLINE


@fieldwise_init
struct OutputLink(ImplicitlyCopyable, Movable):
    """One clickable file:line span painted into an output surface.

    Populated by a pane's ``paint`` whenever a recognized pattern appears
    in a visible line, and consumed by ``handle_mouse`` to map a click back
    to a file-open intent. The rect is in absolute screen coordinates so
    the click test doesn't need to know about the pane's own origin.

    When ``is_url`` is True the span is a web link: ``path`` holds the full
    URL and ``line`` is unused (the click opens it in the system browser
    instead of in the editor).
    """
    var y: Int
    var x_start: Int
    var x_end: Int     # exclusive
    var path: String
    var line: Int      # 1-based; matches Python traceback convention
    var is_url: Bool


struct LinkLatch(Copyable, Movable):
    """A clicked output link waiting for the host: a file location for
    ``open_file_at`` (``take_file``) or a web link for ``open_url``
    (``take_url``). Empty path / URL = nothing pending."""
    var path: String
    var line: Int      # 1-based; 0 with an empty path = none
    var url: String

    def __init__(out self):
        self.path = String("")
        self.line = 0
        self.url = String("")

    def set(mut self, link: OutputLink):
        if link.is_url:
            self.url = link.path
        else:
            self.path = link.path
            self.line = link.line

    def click(mut self, links: List[OutputLink], pos: Point) -> Bool:
        """Latch the link of ``links`` under ``pos``; whether there was one
        (a click on a link opens it rather than starting a selection)."""
        var li = link_at(links, pos)
        if li < 0:
            return False
        self.set(links[li])
        return True

    def take_file(mut self) -> Tuple[String, Int]:
        """``(path, line)`` (1-based) of a pending file link, or
        ``("", 0)``; clears it."""
        var path = self.path^
        var line = self.line
        self.path = String("")
        self.line = 0
        return (path^, line)

    def take_url(mut self) -> String:
        """The pending web link, or ``""``; clears it."""
        var u = self.url^
        self.url = String("")
        return u^


@fieldwise_init
struct LinkHit(ImplicitlyCopyable, Movable):
    """Bytes-resolved match for a single link occurrence. ``cell_start`` /
    ``cell_end`` are cell counts (``char_width`` per codepoint) from the
    start of the line, matching how ``Canvas.put_text`` advances — so callers can convert
    directly to screen X without redoing the UTF-8 walk.

    ``is_url`` True means ``path`` is a ``http(s)://`` URL rather than a
    file path (and ``line`` is unused)."""
    var cell_start: Int
    var cell_end: Int    # exclusive
    var path: String
    var line: Int        # 1-based
    var is_url: Bool


def extract_python_traceback_links(line: String) -> List[LinkHit]:
    """Find every ``File "<path>", line <N>`` span in ``line``.

    Matches Python's traceback format. The trailing ``, in <name>`` is
    optional — the link covers ``File "<path>", line <N>`` itself,
    leaving any ``in module`` suffix unhighlighted so the visual focus
    is on the navigable part. Quoted paths only (no shell-escape
    handling); a literal ``"`` in a path would terminate the match
    early, which is fine for ~all real-world paths.
    """
    var out = List[LinkHit]()
    var bytes = line.as_bytes()
    var length = len(bytes)
    # Walk byte-by-byte, tracking the parallel cell count so we
    # can hand callers cell offsets directly. Continuation bytes
    # (10xx_xxxx) don't bump the cell counter.
    var offset = 0
    var cell = 0
    while offset < length:
        var b = Int(bytes[offset])
        # Probe for the literal ``File "`` prefix on a codepoint
        # boundary. Always ASCII, so a byte compare is correct here.
        if b == 0x46 and offset + 6 <= length \
                and bytes[offset + 1] == 0x69 \
                and bytes[offset + 2] == 0x6C \
                and bytes[offset + 3] == 0x65 \
                and bytes[offset + 4] == 0x20 \
                and bytes[offset + 5] == 0x22:
            var match_start_cell = cell
            var p = offset + 6
            var path_byte_start = p
            # Path runs until the next ``"``. Track cells alongside
            # bytes so the closing quote's cell offset is correct
            # even when the path contains multibyte characters.
            var path_cell_count = 0
            var found_quote = False
            while p < length:
                var previous_byte = Int(bytes[p])
                if previous_byte == 0x22:
                    found_quote = True
                    break
                if (previous_byte & 0xC0) != 0x80:
                    path_cell_count += char_width(codepoint_at(line, p)[0])
                p += 1
            if not found_quote:
                # Drop out — no recognizable link starts here.
                cell += 1
                offset += 1
                continue
            var path_byte_end = p
            # Past the closing quote.
            p += 1
            # Need exactly ``, line ``.
            if p + 7 > length \
                    or bytes[p] != 0x2C \
                    or bytes[p + 1] != 0x20 \
                    or bytes[p + 2] != 0x6C \
                    or bytes[p + 3] != 0x69 \
                    or bytes[p + 4] != 0x6E \
                    or bytes[p + 5] != 0x65 \
                    or bytes[p + 6] != 0x20:
                cell += 1
                offset += 1
                continue
            p += 7
            # One or more ASCII digits — the line number.
            var digit_start = p
            var line_no = scan_decimal(bytes, p)
            if line_no < 0:
                cell += 1
                offset += 1
                continue
            # Slice the path text out without re-decoding.
            var path = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(path_byte_start), length=path_byte_end - path_byte_start)))
            # Cell offsets: prefix ``File "`` is 6 cells (all ASCII),
            # then the path, the closing ``"``, then ``, line `` (7
            # cells), then digit_count cells.
            var digit_count = p - digit_start
            var span_cells = 6 + path_cell_count + 1 + 7 + digit_count
            out.append(LinkHit(
                match_start_cell, match_start_cell + span_cells,
                path, line_no, False,
            ))
            # Advance past the matched span. We've already moved ``p``
            # to the byte after the last digit; sync ``cell`` to the
            # span end (every byte we consumed in the suffix was ASCII
            # except the path body, whose cell count we tracked).
            cell = match_start_cell + span_cells
            offset = p
            continue
        # Default advance: one cell per narrow glyph, two for emoji,
        # counted only on UTF-8 leader bytes.
        if (b & 0xC0) != 0x80:
            cell += char_width(codepoint_at(line, offset)[0])
        offset += 1
    return out^


def _is_path_byte(b: Int) -> Bool:
    """Bytes that may appear inside a bare file path token. Any
    non-ASCII byte (UTF-8 leader or continuation) is allowed so unicode
    filenames survive; the ASCII set is letters, digits, and the handful
    of path punctuation characters that don't act as delimiters."""
    if b >= 0x80:
        return True
    # 0-9
    if b >= 0x30 and b <= 0x39:
        return True
    # A-Z
    if b >= 0x41 and b <= 0x5A:
        return True
    # a-z
    if b >= 0x61 and b <= 0x7A:
        return True
    # . _ - / ~ +
    return b == 0x2E or b == 0x5F or b == 0x2D or b == 0x2F \
        or b == 0x7E or b == 0x2B


def extract_path_line_links(line: String) -> List[LinkHit]:
    """Find every bare ``<path>:<N>`` span in ``line`` — the pytest /
    compiler convention (e.g. ``iommi/declarative/dispatch.py:123``).

    Heuristics keep this from underlining every ``host:port`` or
    ``HH:MM``: the path token must contain a dot whose trailing
    extension is 1–8 ASCII alphanumerics, and must not contain ``//``
    (which would be a URL). The link covers ``<path>:<N>`` only — a
    trailing ``:<col>`` is left for the next scan and never matches
    (the ``col`` token has no extension). Good enough for ~all real
    pytest / lint / grep output.
    """
    var out = List[LinkHit]()
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = 0
    var cell = 0
    # Current path-token state, or tok_start_byte < 0 when between
    # tokens. Cells are tracked alongside bytes so a multibyte filename
    # still yields correct screen offsets.
    var token_start_byte = -1
    var token_start_cell = 0
    var token_has_dot = False
    var token_last_dot_byte = -1
    var token_double_slash = False
    var token_previous_slash = False
    while offset < length:
        var b = Int(bytes[offset])
        if _is_path_byte(b):
            if token_start_byte < 0:
                token_start_byte = offset
                token_start_cell = cell
                token_has_dot = False
                token_last_dot_byte = -1
                token_double_slash = False
                token_previous_slash = False
            if b == 0x2E:  # '.'
                token_has_dot = True
                token_last_dot_byte = offset
            if b == 0x2F:  # '/'
                if token_previous_slash:
                    token_double_slash = True
                token_previous_slash = True
            else:
                token_previous_slash = False
            if (b & 0xC0) != 0x80:
                cell += char_width(codepoint_at(line, offset)[0])
            offset += 1
            continue
        if b == 0x3A and token_start_byte >= 0:  # ':'
            var token_end_byte = offset
            # Extension after the last dot: 1..8 ASCII alphanumerics.
            var ext_ok = False
            if token_has_dot and not token_double_slash \
                    and token_last_dot_byte + 1 < token_end_byte:
                var ext_len = token_end_byte - (token_last_dot_byte + 1)
                if ext_len >= 1 and ext_len <= 8:
                    ext_ok = True
                    for e in range(token_last_dot_byte + 1, token_end_byte):
                        var end_byte = Int(bytes[e])
                        var is_alnum = (end_byte >= 0x30 and end_byte <= 0x39) \
                            or (end_byte >= 0x41 and end_byte <= 0x5A) \
                            or (end_byte >= 0x61 and end_byte <= 0x7A)
                        if not is_alnum:
                            ext_ok = False
                            break
            if ext_ok:
                # Parse the line number after the colon.
                var p = offset + 1
                var digit_start = p
                var line_no = scan_decimal(bytes, p)
                if line_no >= 0:
                    var path = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(token_start_byte), length=token_end_byte - token_start_byte)))
                    # ``cell`` sits on the colon. Span = colon (1) plus
                    # the digits (all ASCII, one cell each).
                    var digit_count = p - digit_start
                    var span_end_cell = cell + 1 + digit_count
                    out.append(LinkHit(
                        token_start_cell, span_end_cell, path, line_no, False,
                    ))
                    cell = span_end_cell
                    offset = p
                    token_start_byte = -1
                    continue
            # Colon that didn't complete a link ends the token.
            token_start_byte = -1
            cell += 1
            offset += 1
            continue
        # Any other byte ends the current token.
        token_start_byte = -1
        if (b & 0xC0) != 0x80:
            cell += char_width(codepoint_at(line, offset)[0])
        offset += 1
    return out^


def _is_url_byte(b: Int) -> Bool:
    """Bytes that may appear inside a URL token. Non-ASCII (UTF-8 leader
    or continuation) is allowed for IRIs; the ASCII set is the unreserved
    + reserved + sub-delim characters that legitimately occur in URLs.
    Notably excludes whitespace, ``<``, ``>``, ``"``, ``{``, ``}``,
    ``|``, ``\\``, ``^`` and backtick, which terminate the link."""
    if b >= 0x80:
        return True
    if b >= 0x30 and b <= 0x39:  # 0-9
        return True
    if b >= 0x41 and b <= 0x5A:  # A-Z
        return True
    if b >= 0x61 and b <= 0x7A:  # a-z
        return True
    # - . _ ~ : / ? # [ ] @ ! $ & ' ( ) * + , ; = %
    return b == 0x2D or b == 0x2E or b == 0x5F or b == 0x7E or b == 0x3A \
        or b == 0x2F or b == 0x3F or b == 0x23 or b == 0x5B or b == 0x5D \
        or b == 0x40 or b == 0x21 or b == 0x24 or b == 0x26 or b == 0x27 \
        or b == 0x28 or b == 0x29 or b == 0x2A or b == 0x2B or b == 0x2C \
        or b == 0x3B or b == 0x3D or b == 0x25


def extract_url_links(line: String) -> List[LinkHit]:
    """Find every ``http://`` / ``https://`` URL span in ``line``.

    The scheme must not be preceded by an alphanumeric (so a stray
    ``xhttp://`` won't match), and the URL body runs across
    ``_is_url_byte`` characters. Trailing prose punctuation
    (``. , ; : ! ?``, ``'`` and an unbalanced ``)``) is trimmed off
    the end so ``(see https://x.com).`` links just the URL. ``LinkHit``s
    are returned with ``is_url=True`` and ``line=-1``.
    """
    var out = List[LinkHit]()
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = 0
    var cell = 0
    while offset < length:
        var b = Int(bytes[offset])
        # Probe for ``http://`` / ``https://`` at a codepoint boundary.
        if b == 0x68:  # 'h'
            # Don't match mid-word (e.g. the "http" inside "xhttp").
            var previous_alnum = False
            if offset > 0:
                var previous_byte = Int(bytes[offset - 1])
                previous_alnum = (previous_byte >= 0x30 and previous_byte <= 0x39) \
                    or (previous_byte >= 0x41 and previous_byte <= 0x5A) \
                    or (previous_byte >= 0x61 and previous_byte <= 0x7A)
            var scheme_len = 0
            if not previous_alnum and offset + 7 <= length \
                    and bytes[offset + 1] == 0x74 and bytes[offset + 2] == 0x74 \
                    and bytes[offset + 3] == 0x70:
                if offset + 8 <= length and bytes[offset + 4] == 0x73 \
                        and bytes[offset + 5] == 0x3A and bytes[offset + 6] == 0x2F \
                        and bytes[offset + 7] == 0x2F:
                    scheme_len = 8   # https://
                elif bytes[offset + 4] == 0x3A and bytes[offset + 5] == 0x2F \
                        and bytes[offset + 6] == 0x2F:
                    scheme_len = 7   # http://
            if scheme_len > 0:
                var match_start_cell = cell
                var body_start = offset + scheme_len
                var p = body_start
                # Scheme is all ASCII, one cell each.
                var url_cell_count = scheme_len
                while p < length and _is_url_byte(Int(bytes[p])):
                    if (Int(bytes[p]) & 0xC0) != 0x80:
                        url_cell_count += char_width(codepoint_at(line, p)[0])
                    p += 1
                # Trim trailing prose punctuation (all ASCII → 1 cell each).
                # A trailing ``)`` is only trimmed when the URL has no
                # ``(`` (so Wikipedia-style balanced parens survive).
                var has_open_paren = False
                for q in range(body_start, p):
                    if Int(bytes[q]) == 0x28:
                        has_open_paren = True
                        break
                while p > body_start:
                    var last_byte = Int(bytes[p - 1])
                    var trim = last_byte == 0x2E or last_byte == 0x2C or last_byte == 0x3B \
                        or last_byte == 0x3A or last_byte == 0x21 or last_byte == 0x3F \
                        or last_byte == 0x27
                    if last_byte == 0x29 and not has_open_paren:
                        trim = True
                    if not trim:
                        break
                    p -= 1
                    url_cell_count -= 1
                # Require at least one character after the scheme.
                if p > body_start:
                    var url = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(offset), length=p - offset)))
                    out.append(LinkHit(
                        match_start_cell, match_start_cell + url_cell_count,
                        url, -1, True,
                    ))
                    cell = match_start_cell + url_cell_count
                    offset = p
                    continue
        if (b & 0xC0) != 0x80:
            cell += char_width(codepoint_at(line, offset)[0])
        offset += 1
    return out^


def extract_all_links(line: String) -> List[LinkHit]:
    """Every clickable span in ``line``: Python traceback frames, bare
    ``path:N`` references and ``http(s)://`` URLs."""
    var hits = extract_python_traceback_links(line)
    hits.extend(extract_path_line_links(line))
    hits.extend(extract_url_links(line))
    return hits^


def link_at(links: List[OutputLink], pos: Point) -> Int:
    """Index of the painted link under screen cell ``pos``, or -1."""
    for link_index in range(len(links)):
        if pos.y == links[link_index].y and pos.x >= links[link_index].x_start \
                and pos.x < links[link_index].x_end:
            return link_index
    return -1


def paint_row_links(
    mut canvas: Canvas, text: String, y: Int, x0: Int, x_max: Int,
    origin: Point, mut links: List[OutputLink],
    seg_lo: Int = 0, seg_hi: Int = 1 << 62,
):
    """Underline the link spans of one painted row and record them for
    click hit-testing. ``text`` is the row's line, painted from cell
    ``x0`` of row ``y`` and clipped at ``x_max``; a wrapped segment shows
    only the line's cells ``[seg_lo, seg_hi)``. Links are recorded at
    ``origin`` plus their canvas cell — the coordinates the pane maps its
    clicks into. Cell offsets from the scanners are cell columns
    (``char_width`` per codepoint). Shared by every pane that shows output."""
    var link_attr = Attr(LIGHT_BLUE, PANE_BG, STYLE_UNDERLINE)
    var hits = extract_all_links(text)
    for hit_index in range(len(hits)):
        ref hit = hits[hit_index]
        var lo = max(hit.cell_start, seg_lo)
        var hi = min(hit.cell_end, seg_hi)
        if hi <= lo:
            continue
        var a = x0 + (lo - seg_lo)
        var b = min(x0 + (hi - seg_lo), x_max)
        if b <= a:
            continue
        for x in range(a, b):
            canvas.set_attr(x, y, link_attr)
        links.append(OutputLink(
            origin.y + y, origin.x + a, origin.x + b,
            hit.path, hit.line, hit.is_url,
        ))
