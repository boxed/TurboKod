"""Selection, soft-wrap, and a reusable read-only text-log view.

The Editor builds its own paint/event loop on top of ``Selection`` +
``wrap_lines`` because it has many concerns (gutters, syntax, undo,
…). Read-only views are uniform enough to share the *whole* surface
— that's what ``TextLog`` packages: an appended ``List[String]``, a
selection model with mouse-drag, soft-wrap layout caching, scroll +
autoscroll, paint, and copy. The DebugPane composes a ``TextLog`` for
its Output panel and only adds domain-specific overlays (Python
traceback links) on top.

Exported types:

* ``Selection`` — anchor + cursor in **byte coordinates** within their
  logical line. Byte coords (not codepoints) match the editor's column
  model: every multi-byte codepoint stays at a fixed boundary, and
  ``extracted_text`` can byte-slice without re-walking UTF-8.
* ``VisualLine`` — one painted screen row of the soft-wrap layout, with
  parallel byte and cell offsets so callers can map screen
  position ↔ byte column without re-decoding the line.
* ``wrap_lines`` — the single soft-wrap primitive. Editor passes
  ``indent_size = effective_indent_size`` and ``word_aware = True``;
  read-only consumers default to indent 0 / hard-break.
* ``TextLog`` — the composed view. Owns appended text + selection +
  scroll + paint + mouse drag + copy. Caller layers its own overlays
  by reading the ``last_*`` layout fields after ``paint`` returns.
"""

from std.collections.list import List

from .canvas import Canvas
from .painter import Painter
from .cell import Cell
from .clipboard import clipboard_copy
from .colors import Attr, BLACK, CYAN, ColorRun, parse_sgr
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_END, KEY_HOME, KEY_PAGEDOWN, KEY_PAGEUP,
    MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .string_utils import (
    append_in_place, byte_of_cell_in, byte_slice, cells_between, char_width, codepoint_at,
    is_word_codepoint, leading_indent_bytes, seg_cell_offset, word_range_at,
    TAB_WIDTH,
)


@fieldwise_init
struct VisualLine(ImplicitlyCopyable, Movable):
    """One painted row of a soft-wrapped text view.

    ``byte_start`` / ``byte_end`` are the half-open range inside
    ``lines[line_index]`` to slice for this row. ``cell_start`` /
    ``cell_count`` are the cell offsets the segment occupies on
    screen (after the optional ``indent_cells`` lead-in for
    continuation rows).

    A logical line that fits within the content width produces exactly
    one ``VisualLine`` with ``indent_cells = 0``. Wrapped lines emit one
    row per segment; every continuation has ``indent_cells`` equal to
    the line's leading whitespace plus one indent step (so wrapped
    code stays visually aligned under its parent's indent).
    """
    var line_index: Int      # index into the source ``List[String]``
    var byte_start: Int    # inclusive byte offset within the line
    var byte_end: Int      # exclusive
    var cell_start: Int    # cell offset of this segment
    var cell_count: Int    # cells painted on this row
    var indent_cells: Int  # hanging-indent cells before the text starts


def _string_spans(line: String) -> List[Tuple[Int, Int]]:
    """Byte ranges ``[start, end)`` of *closed* quoted string literals in
    ``line`` (``'`` / ``"`` / `` ` `` delimiters, backslash escapes the next
    byte). Used by the word-aware wrap to treat a quoted string as a single
    token — so ``'foo'`` is never broken into ``'`` + ``foo'``.

    Only quotes that find a matching closer become spans; an unterminated
    quote (e.g. the apostrophe in ``don't``) is left alone so prose still
    wraps normally.
    """
    var bytes = line.as_bytes()
    var length = len(bytes)
    var spans = List[Tuple[Int, Int]]()
    var offset = 0
    while offset < length:
        var ch = Int(bytes[offset])
        if ch == 0x27 or ch == 0x22 or ch == 0x60:  # ' " `
            var byte_offset = offset + 1
            var closed = False
            while byte_offset < length:
                var next_byte = Int(bytes[byte_offset])
                if next_byte == 0x5C:  # backslash escapes the next byte
                    byte_offset += 2
                    continue
                if next_byte == ch:
                    closed = True
                    byte_offset += 1
                    break
                byte_offset += 1
            if closed:
                spans.append((offset, byte_offset))
                offset = byte_offset
                continue
        offset += 1
    return spans^


def _splits_string(spans: List[Tuple[Int, Int]], p: Int) -> Bool:
    """True when a break at byte ``p`` (left ends before ``p``) would land
    *strictly inside* one of ``spans`` — i.e. ``s < p < t``. Breaking right
    before the opening quote (``p == s``) or after the closer (``p == t``)
    keeps the literal whole and is allowed."""
    for span in spans:
        if span[0] < p and p < span[1]:
            return True
    return False


def _slice_runs(runs: List[ColorRun], lo: Int, hi: Int) -> List[ColorRun]:
    """Return the ``runs`` overlapping the half-open byte window ``[lo, hi)``,
    clamped to the window and rebased so offsets are relative to ``lo``. Used
    to split a whole-chunk run list into per-line run lists when ``append``
    breaks the chunk on newlines."""
    var out = List[ColorRun]()
    for run in runs:
        var s = run.start
        var e = run.end
        if e <= lo or s >= hi:
            continue
        if s < lo:
            s = lo
        if e > hi:
            e = hi
        out.append(ColorRun(s - lo, e - lo, run.attr))
    return out^


def _wrap_one_line_into(
    mut out: List[VisualLine],
    line_index: Int,
    line: String,
    seg_lo: Int,
    seg_hi: Int,
    content_w: Int,
    first_indent: Int,
    cont_indent: Int,
    cell_offset_base: Int,
    word_aware: Bool,
    max_rows: Int,
) -> Int:
    """Word-aware wrap of the byte range ``[seg_lo, seg_hi)`` of ``line``,
    appending one ``VisualLine`` per painted row to ``out``. Returns the
    next ``cell_start`` so callers can chain sub-ranges of the same line.

    The first emitted row uses ``first_indent`` hanging-indent cells, each
    continuation uses ``cont_indent``. Both ``wrap_lines`` (whole line,
    ``first_indent = 0``) and ``smart_wrap_lines`` (per delimiter-bounded
    item) share this so the delicate codepoint-walk / word-break / cell
    accounting lives in exactly one place. An empty range emits a single
    zero-width row so it still occupies a screen line. Multibyte glyphs are
    never split. ``max_rows`` (when ``>= 0``) caps total rows in ``out``.
    """
    var bytes = line.as_bytes()
    var lo = seg_lo
    if lo < 0:
        lo = 0
    var hi = seg_hi
    if hi > len(bytes):
        hi = len(bytes)
    var cell_offset = cell_offset_base
    if hi <= lo:
        out.append(VisualLine(line_index, lo, lo, cell_offset, 0, first_indent))
        return cell_offset
    # Quoted-string spans so the word-aware break never splits a literal
    # (``'foo'`` stays whole instead of breaking into ``'`` + ``foo'``).
    # Not one that opened before the range: the range is inside it (an
    # HTML ``style="…"`` value's parts), and it's words that wrap there.
    var spans = List[Tuple[Int, Int]]()
    if word_aware:
        for span in _string_spans(line):
            if span[0] >= lo:
                spans.append(span)
    var c = lo
    var first = True
    while c < hi:
        if max_rows >= 0 and len(out) >= max_rows:
            break
        var indent_cells = first_indent if first else cont_indent
        var seg_w = content_w - indent_cells
        if seg_w < 1:
            seg_w = 1
        # Hard upper bound: at most ``seg_w`` cells from ``c``, walking
        # codepoints so a multi-byte glyph is never split. Emoji take two
        # cells; a glyph that would overflow ends the segment (but a
        # single over-wide glyph on an empty segment is still taken so we
        # make progress on a 1-cell-wide pane).
        var cells = 0
        var e_hard = c
        while e_hard < hi:
            var cw: Int
            var step: Int
            if Int(bytes[e_hard]) == 0x09:
                cw = TAB_WIDTH - (cells % TAB_WIDTH)
                step = 1
            else:
                var info = codepoint_at(line, e_hard)
                cw = char_width(info[0])
                step = info[1]
            if cells + cw > seg_w and e_hard > c:
                break
            e_hard += step
            cells += cw
            if cells >= seg_w:
                break
        if e_hard > hi:
            e_hard = hi
        var e = e_hard
        # Word-aware wrap: walk back to the last non-word ASCII boundary
        # inside ``[c, e_hard)``. Skipped when the caller hard-breaks.
        if word_aware and e_hard < hi:
            var p = e_hard
            while p > c + 1:
                var previous_byte = Int(bytes[p - 1])
                if (
                    previous_byte < 0x80
                    and not is_word_codepoint(previous_byte)
                    and not _splits_string(spans, p)
                ):
                    e = p
                    break
                p -= 1
        # Cell count for this segment — needed for ``cell_count`` in
        # word-aware mode where we walked back past the cells we counted.
        var seg_cells: Int
        if e == e_hard:
            seg_cells = cells
        else:
            seg_cells = cells_between(line, c, e)
        out.append(VisualLine(
            line_index, c, e, cell_offset, seg_cells, indent_cells,
        ))
        cell_offset += seg_cells
        c = e
        first = False
    return cell_offset


def wrap_range(
    mut out: List[VisualLine], line_index: Int, line: String, lo: Int, hi: Int,
    width: Int, hang: Int = 0,
):
    """Wrap bytes ``[lo, hi)`` of ``line`` at words into rows of ``width``
    cells, the ones after the first indented ``hang`` cells: a list item's
    under its text, a table cell's, a paragraph of a text with newlines."""
    var cells = max(width, 1)
    _ = _wrap_one_line_into(
        out, line_index, line, lo, hi, cells, 0, min(hang, cells - 1), 0, True, -1,
    )


def wrap_lines(
    lines: List[String],
    content_w: Int,
    indent_size: Int = 0,
    word_aware: Bool = False,
    start_line: Int = 0,
    max_rows: Int = -1,
    end_line: Int = -1,
) -> List[VisualLine]:
    """Soft-wrap a slice of ``lines`` to ``content_w`` cells per row.

    Parameters that turn the simple variant into the editor variant:

    * ``indent_size`` — when > 0, every continuation row of a wrapped
      line is indented by ``leading_whitespace_cells + indent_size``
      cells. Capped to ``content_w - 1`` so there's always at least one
      cell of text room.
    * ``word_aware`` — when True, a wrap point that lands mid-word
      walks back to the last ASCII non-word byte inside the segment.
      Only ASCII non-word bytes count (multi-byte bytes would land
      mid-codepoint); a single very long unbroken word falls through
      to the hard break.
    * ``start_line`` / ``max_rows`` — crop the output to lines starting
      at ``start_line`` and at most ``max_rows`` rows total. The DebugPane
      passes ``-1`` for "every visual row" (it doesn't crop until paint
      time); the Editor passes ``content_h`` for "exactly the painted
      window" so soft-wrap doesn't allocate rows it won't draw.
    * ``end_line`` — when ``>= 0``, stop before that line (measuring one
      line is ``start_line=i, end_line=i + 1``, no one-line list to build).

    Empty lines still produce one zero-width visual row so they occupy
    a screen line. Multibyte glyphs are never split.
    """
    var out = List[VisualLine]()
    if content_w < 1:
        return out^
    var line_index = start_line
    if line_index < 0:
        line_index = 0
    var n_lines = len(lines)
    if end_line >= 0 and end_line < n_lines:
        n_lines = end_line
    while line_index < n_lines:
        if max_rows >= 0 and len(out) >= max_rows:
            break
        var line = lines[line_index]
        var line_n = len(line.as_bytes())
        if line_n == 0:
            out.append(VisualLine(line_index, 0, 0, 0, 0, 0))
            line_index += 1
            continue
        var cont_indent = 0
        if indent_size > 0:
            cont_indent = _hanging_indent(line, indent_size, content_w)
        _ = _wrap_one_line_into(
            out, line_index, line, 0, line_n, content_w,
            0, cont_indent, 0, word_aware, max_rows,
        )
        line_index += 1
    return out^


def smart_wrap_lines(
    lines: List[String],
    content_w: Int,
    indent_size: Int,
    line_comment: String = String(""),
    start_line: Int = 0,
    max_rows: Int = -1,
    comma_threshold: Int = -1,
    html_attr: Bool = False,
    end_line: Int = -1,
) -> List[VisualLine]:
    """Smart-wrap a slice of ``lines``: a logical line that overflows
    ``content_w`` *and* has bracketed, comma-separated call structure is
    rendered one-item-per-line, e.g.::

        main_image = models.ImageField(
            upload_to='page/images/',
            default='x.png',
            null=True,
            blank=True
        )

    An item that still doesn't fit at its indent breaks the same way, one
    level deeper, and each closing bracket (with whatever follows it) gets
    a row of its own at its opener's indent::

        fill(
            state=create(
                project=project,
                selections={
                    'a': 'b',
                    'c': 'd'
                }
            ),
            project_state=project_state
        )

    A span breaks at its first top-level group that has a comma, or that
    holds such a group (so ``print(call(a, b))`` breaks at ``print(``).

    The break is **visual only** — the buffer keeps the single physical
    line. A line that already fits emits one ``VisualLine`` (no break,
    even with structure). A line with no breakable structure — no
    top-level bracket, no depth-1 comma, or still inside a string at
    end-of-line — falls back to word-aware soft wrap (``_wrap_one_line_into``
    with the same hanging-indent rule as ``wrap_lines``).

    ``line_comment`` (e.g. ``"#"`` / ``"//"`` from
    ``line_comment_for_extension``) stops the structural scan at a trailing
    comment so brackets/commas inside it aren't mistaken for structure.

    ``comma_threshold`` adds a second break trigger independent of width: a
    group with *more than* ``comma_threshold`` separators of its own breaks
    one item per line even when it fits ``content_w``, and so does every
    group around it (its items can't have rows of their own otherwise).
    ``-1`` (the default) disables this — only width triggers a break.
    ``0`` breaks any group with two items; ``2`` breaks calls with 4+
    arguments; and so on.

    ``html_attr`` switches the structural scan to HTML (``_scan_html_groups``):
    a start tag is a group whose items are its attributes, and a quoted
    attribute value one whose items are its ``;``-separated parts
    (``style``, an ``on*`` handler, …). The same layout applies, each level
    breaking only while the one above it doesn't fit::

        <div
            class="card"
            style="
                position: relative;
                width: 100%;
            "
        >Hi</div>

    Byte coverage invariant (required by the editor's caret/selection
    code): a line's segments are byte-contiguous and cover it whole. A
    broken span ``[lo, hi)`` splits into its head ``[lo, first item)``, its
    items ``[start_k, start_k+1)`` and its closer ``[close, hi)``, so the
    pieces tile it exactly — the whitespace after a comma rides the *end*
    of the previous item so item lines render flush with no leading space
    and no dropped bytes.
    """
    var out = List[VisualLine]()
    if content_w < 1:
        return out^
    var line_index = start_line
    if line_index < 0:
        line_index = 0
    var n_lines = len(lines)
    if end_line >= 0 and end_line < n_lines:
        n_lines = end_line
    while line_index < n_lines:
        if max_rows >= 0 and len(out) >= max_rows:
            break
        var line = lines[line_index]
        var bytes = line.as_bytes()
        var line_n = len(bytes)
        if line_n == 0:
            out.append(VisualLine(line_index, 0, 0, 0, 0, 0))
            line_index += 1
            continue
        # Display width in cells: emoji and East-Asian wide text count
        # two, everything else one (``char_width``).
        var cols = cells_between(line, 0, line_n)
        var overflow = cols > content_w
        # Fast path: line fits and the comma trigger is off — emit one row
        # without scanning. When the trigger is on (>= 0) we must scan even a
        # fitting line to count its commas.
        if not overflow and comma_threshold < 0:
            out.append(VisualLine(line_index, 0, line_n, 0, cols, 0))
            line_index += 1
            continue
        var groups = _scan_html_groups(line) if html_attr \
            else _scan_groups(line, line_comment)
        if groups.in_str:
            # Still inside a string at end-of-line: no structure to trust.
            _emit_whole_line(
                out, line_index, line, cols, overflow,
                _hanging_indent(line, indent_size, content_w), content_w,
                max_rows,
            )
            line_index += 1
            continue
        var shape = _SmartShape(
            content_w, indent_size, leading_indent_bytes(line),
            comma_threshold, max_rows,
        )
        _finish_groups(groups, line, comma_threshold)
        _ = _smart_span(out, line_index, line, groups, shape, 0, line_n, -1, 0, 0)
        line_index += 1
    return out^


struct _Groups(Movable):
    """The bracket groups of one line, in opening order (so a group's
    children come after it): where each opens and closes (``-1`` when it
    runs past the end of the line), its enclosing group (``-1`` at top
    level), where its first item starts (``-1``: right after the opener,
    blanks skipped), how many separators are its own, where its items
    after the first start, whether smart wrap can break it, and whether
    the comma trigger breaks it (or a group inside it) even when it fits.
    ``in_str``: the line ends inside a string.

    Code groups are brackets with comma-separated items; HTML groups are
    tags (``<div`` … ``>``, the attributes their items) and quoted
    attribute values with ``;``-separated items. One layout,
    ``_smart_span``, serves both."""
    var open: List[Int]
    var close: List[Int]
    var parent: List[Int]
    var first: List[Int]
    var commas: List[Int]
    var items: List[List[Int]]
    var breakable: List[Bool]
    var triggered: List[Bool]
    var in_str: Bool

    def __init__(out self):
        self.open = List[Int]()
        self.close = List[Int]()
        self.parent = List[Int]()
        self.first = List[Int]()
        self.commas = List[Int]()
        self.items = List[List[Int]]()
        self.breakable = List[Bool]()
        self.triggered = List[Bool]()
        self.in_str = False

    def add(mut self, open: Int, parent: Int) -> Int:
        """A group opening at ``open`` inside ``parent``; its index."""
        self.open.append(open)
        self.close.append(-1)
        self.parent.append(parent)
        self.first.append(-1)
        self.commas.append(0)
        self.items.append(List[Int]())
        return len(self.open) - 1


def _scan_groups(line: String, line_comment: String) -> _Groups:
    """One pass over ``line`` for its bracket groups (see ``_Groups``),
    skipping strings and stopping at a ``line_comment``. A
    closer with no open group (the tail of a call begun on an earlier
    line) is text. A group breaks when it has an item after a comma, or
    holds a group that breaks."""
    var groups = _Groups()
    var bytes = line.as_bytes()
    var length = len(bytes)
    var comment_bytes = line_comment.as_bytes()
    var comment_length = len(comment_bytes)
    var stack = List[Int]()
    var quote = 0
    var offset = 0
    while offset < length:
        var b = Int(bytes[offset])
        if groups.in_str:
            if b == 0x5C:  # backslash escape — skip the next byte
                offset += 2
                continue
            if b == quote:
                groups.in_str = False
            offset += 1
            continue
        if comment_length > 0 and offset + comment_length <= length:
            var matched = True
            for m in range(comment_length):
                if Int(bytes[offset + m]) != Int(comment_bytes[m]):
                    matched = False
                    break
            if matched:
                break
        if b == 0x22 or b == 0x27:  # " or '
            groups.in_str = True
            quote = b
        elif b == 0x28 or b == 0x5B or b == 0x7B:  # ( [ {
            stack.append(
                groups.add(offset, stack[len(stack) - 1] if len(stack) > 0 else -1)
            )
        elif b == 0x29 or b == 0x5D or b == 0x7D:  # ) ] }
            if len(stack) > 0:
                groups.close[stack.pop()] = offset
        elif b == 0x2C and len(stack) > 0:  # ,
            var k = stack[len(stack) - 1]
            groups.commas[k] += 1
            # Item boundary = first non-whitespace byte after the comma.
            var byte_offset = offset + 1
            while byte_offset < length and (Int(bytes[byte_offset]) == 0x20 or Int(bytes[byte_offset]) == 0x09):
                byte_offset += 1
            # Not at/after the close (a trailing comma ``f(a, b,)``)
            # nor the end of the line: that would open an empty item.
            if byte_offset < length and Int(bytes[byte_offset]) != 0x29 and Int(bytes[byte_offset]) != 0x5D \
                    and Int(bytes[byte_offset]) != 0x7D:
                groups.items[k].append(byte_offset)
        offset += 1
    return groups^


def _finish_groups(mut groups: _Groups, line: String, comma_threshold: Int):
    """Where each group's first item starts (right after its opener,
    blanks skipped, unless the scanner said), whether it breaks — it has
    an item after a separator, or holds a group that breaks — and whether
    the comma trigger makes it: more than ``comma_threshold`` separators
    of its own, or a triggered group inside (which can't get rows of its
    own unless this one breaks too)."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    for group_index in range(len(groups.open)):
        if groups.first[group_index] < 0:
            var end = groups.close[group_index] if groups.close[group_index] >= 0 else length
            var f = groups.open[group_index] + 1
            while f < end and (Int(bytes[f]) == 0x20 or Int(bytes[f]) == 0x09):
                f += 1
            groups.first[group_index] = f
        groups.breakable.append(len(groups.items[group_index]) > 0)
        groups.triggered.append(
            comma_threshold >= 0 and groups.commas[group_index] > comma_threshold
            and len(groups.items[group_index]) > 0
        )
    # Children open after their parents: walking back, a group's verdict
    # is final before its parent's is read.
    var group_index = len(groups.open) - 1
    while group_index >= 0:
        var p = groups.parent[group_index]
        if p >= 0:
            if groups.breakable[group_index]:
                groups.breakable[p] = True
            if groups.triggered[group_index]:
                groups.triggered[p] = True
        group_index -= 1


def _is_blank(b: Int) -> Bool:
    return b == 0x20 or b == 0x09


def _is_alpha(b: Int) -> Bool:
    return (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)


def _scan_html_groups(line: String) -> _Groups:
    """The groups of an HTML line (see ``_Groups``): each start tag, its
    attributes as items, and each quoted attribute value, its
    ``;``-separated parts as items (a ``;`` inside ``(...)`` or an inner
    string doesn't separate). A quoted value outside any tag — an
    attribute on its own line inside a tag spread over lines — is a
    top-level group. Comments are skipped."""
    var groups = _Groups()
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        var b = Int(bytes[offset])
        if b == 0x3C and offset + 3 < length and Int(bytes[offset + 1]) == 0x21 \
                and Int(bytes[offset + 2]) == 0x2D and Int(bytes[offset + 3]) == 0x2D:
            # <!-- … -->
            var e = offset + 4
            while e + 2 < length and not (
                Int(bytes[e]) == 0x2D and Int(bytes[e + 1]) == 0x2D
                and Int(bytes[e + 2]) == 0x3E
            ):
                e += 1
            offset = e + 3
            continue
        if b == 0x3C and offset + 1 < length and _is_alpha(Int(bytes[offset + 1])):
            offset = _scan_html_tag(groups, line, offset)
            if groups.in_str:
                return groups^
            continue
        if (b == 0x22 or b == 0x27) and _after_equals(line, offset):
            offset = _scan_html_value(groups, line, offset, -1)
            if groups.in_str:
                return groups^
            continue
        offset += 1
    return groups^


def _after_equals(line: String, q: Int) -> Bool:
    """The quote at ``q`` opens an attribute value: ``=`` before it,
    blanks skipped."""
    var bytes = line.as_bytes()
    var p = q - 1
    while p >= 0 and _is_blank(Int(bytes[p])):
        p -= 1
    return p >= 0 and Int(bytes[p]) == 0x3D


def _scan_html_tag(mut groups: _Groups, line: String, lt: Int) -> Int:
    """The start tag opening at ``lt``: a group whose items are its
    attributes, closing at its ``>`` (at the ``/`` of ``/>``). Returns
    the byte after it."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var t = groups.add(lt, -1)
    var offset = lt + 1
    while offset < length and not _is_blank(Int(bytes[offset])) and Int(bytes[offset]) != 0x3E \
            and Int(bytes[offset]) != 0x2F:
        offset += 1
    var attrs = 0
    while offset < length:
        var b = Int(bytes[offset])
        if _is_blank(b):
            offset += 1
            continue
        if b == 0x3E:
            groups.close[t] = offset
            return offset + 1
        if b == 0x2F and offset + 1 < length and Int(bytes[offset + 1]) == 0x3E:
            groups.close[t] = offset
            return offset + 2
        # An attribute: its name, then ``=`` and a value, maybe.
        if attrs == 0:
            groups.first[t] = offset
        else:
            groups.items[t].append(offset)
            groups.commas[t] += 1
        attrs += 1
        while offset < length:
            var c = Int(bytes[offset])
            if _is_blank(c) or c == 0x3D or c == 0x3E or (
                c == 0x2F and offset + 1 < length and Int(bytes[offset + 1]) == 0x3E
            ):
                break
            offset += 1
        var byte_offset = offset
        while byte_offset < length and _is_blank(Int(bytes[byte_offset])):
            byte_offset += 1
        if byte_offset >= length or Int(bytes[byte_offset]) != 0x3D:
            continue
        offset = byte_offset + 1
        while offset < length and _is_blank(Int(bytes[offset])):
            offset += 1
        if offset < length and (Int(bytes[offset]) == 0x22 or Int(bytes[offset]) == 0x27):
            offset = _scan_html_value(groups, line, offset, t)
            if groups.in_str:
                return length
        else:
            while offset < length and not _is_blank(Int(bytes[offset])) \
                    and Int(bytes[offset]) != 0x3E:
                offset += 1
    if attrs == 0:
        groups.first[t] = length
    return length


def _scan_html_value(mut groups: _Groups, line: String, q: Int, parent: Int) -> Int:
    """The attribute value quoted at ``q``: a group whose items are its
    ``;``-separated parts. Returns the byte after its closing quote; one
    that never closes sets ``in_str``."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var quote = Int(bytes[q])
    var v = groups.add(q, parent)
    var depth = 0
    var inner = 0
    var offset = q + 1
    while offset < length:
        var c = Int(bytes[offset])
        if inner != 0:
            if c == 0x5C:  # backslash escapes the next byte
                offset += 2
                continue
            if c == inner:
                inner = 0
            offset += 1
            continue
        if c == quote:
            groups.close[v] = offset
            break
        if c == 0x22 or c == 0x27:  # an inner string in the other quote
            inner = c
        elif c == 0x28:  # (
            depth += 1
        elif c == 0x29:  # )
            if depth > 0:
                depth -= 1
        elif c == 0x3B and depth == 0:  # ;
            var byte_offset = offset + 1
            while byte_offset < length and _is_blank(Int(bytes[byte_offset])):
                byte_offset += 1
            # Not a ``;`` that ends the value: its item would be empty.
            if byte_offset < length and Int(bytes[byte_offset]) != quote:
                groups.items[v].append(byte_offset)
                groups.commas[v] += 1
        offset += 1
    if groups.close[v] < 0:
        groups.in_str = True
        return length
    return groups.close[v] + 1


@fieldwise_init
struct _SmartShape(ImplicitlyCopyable, Movable):
    """What every span of one smart-wrapped line is laid out against."""
    var content_w: Int
    var indent_size: Int
    var base: Int  # the line's own indent, in cells
    var comma_threshold: Int
    var max_rows: Int

    def indent(self, level: Int) -> Int:
        """Where a row ``level`` groups deep starts, inside the width."""
        return max(0, min(self.base + level * self.indent_size,
                          self.content_w - 1))


def _smart_span(
    mut out: List[VisualLine], line_index: Int, line: String, groups: _Groups,
    shape: _SmartShape, lo: Int, hi: Int, parent: Int, level: Int,
    cell_offset: Int,
) -> Int:
    """Lay out ``line``'s bytes ``[lo, hi)``, whose groups are children of
    ``parent``, ``level`` groups deep. Fitting (and not tripping the comma
    trigger) it's one row; otherwise its first breakable group breaks —
    head here, each item a span one level deeper, the closer and the rest
    a span back at this level — and a span with nothing to break wraps.
    Returns the next ``cell_offset``."""
    if hi <= lo or (shape.max_rows >= 0 and len(out) >= shape.max_rows):
        return cell_offset
    # The line's first row carries its own indent in its bytes.
    var ind = 0 if lo == 0 else shape.indent(level)
    var fits = ind + cells_between(line, lo, _trim_end(line, lo, hi)) \
        <= shape.content_w
    # Too wide: the first group that can break. Fitting: the first one
    # the comma trigger breaks, if any.
    var pick = -1
    for group_index in range(len(groups.open)):
        if groups.parent[group_index] == parent and groups.breakable[group_index] \
                and (not fits or groups.triggered[group_index]) \
                and lo <= groups.open[group_index] and groups.open[group_index] < hi:
            pick = group_index
            break
    if pick < 0:
        return _smart_leaf(out, line_index, line, shape, lo, hi, ind, level, fits,
                           cell_offset)
    var close = groups.close[pick]
    var end = close if close >= 0 else hi
    var first = groups.first[pick]
    var head_fits = ind + cells_between(line, lo, first) <= shape.content_w
    var off = _smart_leaf(out, line_index, line, shape, lo, first, ind, level,
                          head_fits, cell_offset)
    var starts = List[Int]()
    starts.append(first)
    for s in groups.items[pick]:
        if s > starts[len(starts) - 1] and s < end:
            starts.append(s)
    for start_index in range(len(starts)):
        var item_end = starts[start_index + 1] if start_index + 1 < len(starts) else end
        off = _smart_span(out, line_index, line, groups, shape, starts[start_index], item_end,
                          pick, level + 1, off)
    if close >= 0:
        off = _smart_span(out, line_index, line, groups, shape, close, hi, parent, level,
                          off)
    return off


def _smart_leaf(
    mut out: List[VisualLine], line_index: Int, line: String, shape: _SmartShape,
    lo: Int, hi: Int, ind: Int, level: Int, fits: Bool, cell_offset: Int,
) -> Int:
    """``[lo, hi)`` as one row at ``ind`` when it ``fits`` (trailing
    blanks may run past the edge), else word-wrapped with continuations a
    level deeper. Returns the next ``cell_offset``."""
    if hi <= lo or (shape.max_rows >= 0 and len(out) >= shape.max_rows):
        return cell_offset
    if fits:
        var cells = cells_between(line, lo, hi)
        out.append(VisualLine(line_index, lo, hi, cell_offset, cells, ind))
        return cell_offset + cells
    return _wrap_one_line_into(
        out, line_index, line, lo, hi, shape.content_w, ind,
        shape.indent(level + 1), cell_offset, True, shape.max_rows,
    )


def _trim_end(line: String, lo: Int, hi: Int) -> Int:
    """``hi`` moved back over the blanks that end ``[lo, hi)``."""
    var bytes = line.as_bytes()
    var e = hi
    while e > lo and (Int(bytes[e - 1]) == 0x20 or Int(bytes[e - 1]) == 0x09):
        e -= 1
    return e


def _emit_whole_line(
    mut out: List[VisualLine], line_index: Int, line: String, cols: Int,
    overflow: Bool, indent: Int, content_w: Int, max_rows: Int,
):
    """A line with nothing to break at: word-wrapped (continuations at
    ``indent``) when it overflows, one row as-is otherwise."""
    var line_n = len(line.as_bytes())
    if overflow:
        _ = _wrap_one_line_into(
            out, line_index, line, 0, line_n, content_w, 0, indent, 0, True,
            max_rows,
        )
    else:
        out.append(VisualLine(line_index, 0, line_n, 0, cols, 0))


@fieldwise_init
struct Selection(ImplicitlyCopyable, Movable):
    """Anchor + cursor selection in (line, byte_col) coordinates.

    Used by both the Editor (where anchor/cursor track the caret
    directly) and read-only views like the DebugPane output panel
    (where ``dragging`` flips on left-press and motion extends the
    cursor). Endpoints can be in either order; ``normalized()``
    returns them sorted in document order.

    Coordinates are byte offsets matching the Editor's column model.
    A read-only view whose hit-test produces *cell* offsets converts
    via the ``VisualLine`` it landed on (``byte_of_cell_in(line,
    byte_start, byte_end, n)``) before storing into a ``Selection``.
    """
    var active: Bool
    var dragging: Bool
    var anchor_line: Int
    var anchor_col: Int
    var cursor_line: Int
    var cursor_col: Int

    @staticmethod
    def empty() -> Self:
        return Selection(False, False, 0, 0, 0, 0)

    def is_empty(self) -> Bool:
        """True iff there is no selection to copy. Endpoints meeting at
        the same byte counts as empty (no glyphs in between)."""
        if not self.active:
            return True
        return self.anchor_line == self.cursor_line \
            and self.anchor_col == self.cursor_col

    def normalized(self) -> Tuple[Int, Int, Int, Int]:
        """``(s_line, s_col, e_line, e_col)`` sorted in document order."""
        return ordered_span(
            self.anchor_line, self.anchor_col,
            self.cursor_line, self.cursor_col,
        )

    def extracted_text(self, lines: List[String]) -> String:
        """Substring of ``lines`` covered by this selection, joining
        logical-line boundaries with ``\\n``. Byte-slices, so the
        ``col`` offsets must be byte offsets into ``lines[i]``.
        Returns empty when the selection is empty or out of range."""
        if self.is_empty():
            return String("")
        var r = self.normalized()
        var s_line = r[0]; var s_col = r[1]
        var e_line = r[2]; var e_col = r[3]
        if s_line == e_line:
            return byte_slice(lines[s_line], s_col, e_col)
        # Into a byte list: ``out = out + line`` recopies everything so
        # far per line, which is quadratic on a Select All + Copy.
        var out = List[UInt8]()
        var first = lines[s_line].as_bytes()
        for offset in range(s_col, len(first)):
            out.append(first[offset])
        for li in range(s_line + 1, e_line):
            if li < 0 or li >= len(lines):
                continue
            out.append(UInt8(0x0A))
            out.extend(lines[li].as_bytes())
        if 0 <= e_line and e_line < len(lines):
            out.append(UInt8(0x0A))
            out.extend(byte_slice(lines[e_line], 0, e_col).as_bytes())
        return String(StringSpan(unsafe_from_utf8=Span(out)))


# --- paint helpers (shared by Editor and TextLog) -------------------------


def paint_text_segments(
    mut canvas: Canvas,
    view: Rect,
    lines: List[String],
    layout: List[VisualLine],
    first: Int,
    visible: Int,
    line_attrs: List[Attr],
    default_attr: Attr,
    line_runs: List[List[ColorRun]],
):
    """Paint the text content of every visible visual row.

    For row ``visible_row``, slices ``lines[layout[first+visible_row].line_index]`` from
    ``byte_start`` to ``byte_end`` and ``put_text``s it at
    ``view.a.x + layout[visible_row].indent_cells`` on row ``view.a.y + visible_row``.
    The row's base ``Attr`` comes from ``line_attrs[line_index]`` if that
    index is in range, else ``default_attr``. ``view.b.x`` clips
    text that extends past the right margin.

    ``line_runs`` (parallel to ``lines``) overlays sub-line color: after
    the base row is drawn, each run intersecting the row is re-``put_text``
    on top with its own ``Attr`` — gaps keep the base color. Pass an empty
    list for a plain single-color view.
    """
    if visible <= 0:
        return
    var painter = Painter(view)
    for visible_row in range(visible):
        var visual_index = first + visible_row
        if visual_index < 0 or visual_index >= len(layout):
            continue
        var visual_row = layout[visual_index]
        if visual_row.line_index < 0 or visual_row.line_index >= len(lines):
            continue
        var attr = default_attr
        if visual_row.line_index < len(line_attrs):
            attr = line_attrs[visual_row.line_index]
        var line = lines[visual_row.line_index]
        var bytes = line.as_bytes()
        var length = len(bytes)
        var lo = visual_row.byte_start
        var hi = visual_row.byte_end
        if hi > length:
            hi = length
        var seg = String("")
        if lo < length and hi > lo:
            seg = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(lo), length=hi - lo)))
        _ = painter.put_text(
            canvas,
            Point(view.a.x + visual_row.indent_cells, view.a.y + visible_row),
            seg, attr,
        )
        # Overlay SGR color runs falling on this row, on top of the base.
        if visual_row.line_index < len(line_runs) and lo < hi:
            ref runs = line_runs[visual_row.line_index]
            for run_index in range(len(runs)):
                var rs = runs[run_index].start
                var run_col_end = runs[run_index].end
                if run_col_end <= lo or rs >= hi:
                    continue
                if rs < lo:
                    rs = lo
                if run_col_end > hi:
                    run_col_end = hi
                var cell_x = visual_row.indent_cells + cells_between(line, lo, rs)
                var sub = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(rs), length=run_col_end - rs)))
                _ = painter.put_text(
                    canvas,
                    Point(view.a.x + cell_x, view.a.y + visible_row),
                    sub, runs[run_index].attr,
                )


def paint_selection_overlay(
    mut canvas: Canvas,
    view: Rect,
    lines: List[String],
    layout: List[VisualLine],
    first: Int,
    visible: Int,
    selection: Selection,
    selected_attr: Attr,
    extend_past_eol: Bool = False,
):
    """Recolor cells covered by ``selection`` in every visible row.

    Walks the ``[first, first + visible)`` window, intersects the
    selection's byte range with each row's ``[byte_start, byte_end)``,
    and converts the overlap to cell columns via ``VisualLine``'s
    parallel offsets. No-op when the selection isn't active. Editor
    code that paints several selections (one per caret) calls this
    once per caret.

    ``extend_past_eol`` (Editor opt-in): on intermediate rows whose
    selection range collapses to zero (an empty line in the middle of
    a multi-line selection, or a selection whose end byte sits one
    past EOL), paint one extra trailing cell with a space glyph + the
    selection attr so the user can see those rows are part of the
    selection. Read-only views (``TextLog``) leave this off — the
    byte-strict intersect is what matches their copy semantics.
    """
    if not selection.active:
        return
    if visible <= 0:
        return
    var painter = Painter(view)
    var r = selection.normalized()
    var s_line = r[0]; var s_byte = r[1]
    var e_line = r[2]; var e_byte = r[3]
    for visible_row in range(visible):
        var visual_index = first + visible_row
        if visual_index < 0 or visual_index >= len(layout):
            continue
        var visual_row = layout[visual_index]
        if visual_row.line_index < s_line or visual_row.line_index > e_line:
            continue
        if visual_row.line_index < 0 or visual_row.line_index >= len(lines):
            continue
        var line = lines[visual_row.line_index]
        var line_n = len(line.as_bytes())
        var lo_byte = visual_row.byte_start
        var hi_byte = visual_row.byte_end
        if visual_row.line_index == s_line and s_byte > lo_byte:
            lo_byte = s_byte
        if visual_row.line_index == e_line and e_byte < hi_byte:
            hi_byte = e_byte
        # Last visual segment of this buffer row in the painted
        # layout? Only the trailing segment gets the past-EOL marker.
        var is_last_seg = (visual_index + 1 >= len(layout)) or (
            layout[visual_index + 1].line_index != visual_row.line_index
        )
        var line_y = view.a.y + visible_row
        if hi_byte > lo_byte:
            var lo_cell = _row_cell_offset(visual_row, line, lo_byte)
            var hi_cell = _row_cell_offset(visual_row, line, hi_byte)
            var x0 = view.a.x + visual_row.indent_cells + lo_cell
            var x1 = view.a.x + visual_row.indent_cells + hi_cell
            if x1 > view.b.x:
                x1 = view.b.x
            for x in range(x0, x1):
                painter.set_attr(canvas, x, line_y, selected_attr)
        if extend_past_eol and is_last_seg \
                and visual_row.line_index < e_line:
            # The selection continues onto a later line — show the
            # trailing newline as a one-cell marker. ``set`` rather
            # than ``set_attr`` because the byte was past EOL and
            # ``put_text`` left a space (or nothing) there.
            var marker_cell = _row_cell_offset(visual_row, line, line_n)
            var x_marker = view.a.x + visual_row.indent_cells + marker_cell
            if x_marker < view.b.x:
                painter.set(
                    canvas, x_marker, line_y,
                    Cell(String(" "), selected_attr, 1),
                )


# --- text log: append-only, soft-wrapped, selectable, scrollable ----------


def _drop_front[T: Copyable & Deinitable](mut items: List[T], k: Int):
    """Remove the first ``k`` items, moving each survivor once."""
    var length = len(items)
    var d = min(k, length)
    if d <= 0:
        return
    for item_index in range(length - d):
        items.swap_elements(item_index, item_index + d)
    for _ in range(d):
        _ = items.pop()


# A streamed line stops growing here and continues on a new row (see
# ``TextLog.append``).
comptime _MAX_OPEN_LINE_BYTES = 64 * 1024


struct TextLog(Copyable, Movable):
    """A read-only text view with soft-wrap, mouse-drag selection,
    scroll, and clipboard copy. Composed by views like the DebugPane
    output panel — caller appends lines, calls ``paint`` and forwards
    mouse / keyboard events; everything else (wrap layout, selection
    state, autoscroll, copy) lives here.

    Each line carries an ``Attr`` (parallel ``line_attrs``) so the
    caller can color stderr lines red without subclassing or hooking
    a per-line callback. ``default_attr`` applies when the caller
    doesn't supply one.

    Layout-cache fields (``last_*``) are stamped on every ``paint`` so
    callers that need to overlay other things (clickable spans, hover
    state) can iterate the visible part of ``last_visual`` (from
    ``last_first_visual``, ``last_visible_count`` rows) without
    re-running the wrap math.
    """
    var lines: List[String]
    var line_attrs: List[Attr]
    """Parallel to ``lines`` — caller-provided per-line color (e.g.
    stderr red, console gray). When ``len(line_attrs) <= i`` we fall
    back to ``default_attr`` for line ``i``."""
    var line_runs: List[List[ColorRun]]
    """Parallel to ``lines`` — sub-line color spans decoded from ANSI SGR
    escapes in the appended text (``parse_sgr``). The line's ``line_attrs``
    entry is the base color; these runs override it over byte ranges
    (offsets into the *clean*, escape-free ``lines[i]``). Empty list ⇒ a
    plain single-color line. This is what makes ``pytest --color=yes``
    output render colored instead of as raw escape bytes."""
    var default_attr: Attr
    var max_lines: Int
    """Backlog cap. Once the log runs an eighth past it, the front is
    trimmed back to it in one go; selection line
    indices follow the trim and degrade to "no selection" when an
    endpoint falls into the dropped prefix."""

    var selection: Selection
    var _drag_word: Bool
    """True while a double-click drag is in flight: the moving end snaps
    to whole-word boundaries, anchored on the double-clicked word. Same
    gesture the editor and terminal/text-field controls support."""
    var _drag_line: Bool
    """True while a triple-click drag is in flight: the selection grows
    by whole logical lines, anchored on the triple-clicked line."""
    var _double_click_anchor_line: Int
    var _double_click_anchor_lo: Int
    var _double_click_anchor_hi: Int
    """``(line, lo, hi)`` byte bounds of the double-clicked word — the
    fixed end of a word-snapped drag."""
    var _triple_click_anchor_line: Int
    """Line the triple-click landed on — the fixed end of a line drag."""
    var scroll: Int
    """Visual-row index of the bottom visible row when ``autoscroll``
    is False. Wheel ticks move this in visual-row units; soft-wrap
    boundaries are honored automatically."""
    var autoscroll: Bool

    # Layout cache, stamped by the last ``paint`` call.
    var last_visual: List[VisualLine]
    var last_y0: Int
    var last_x0: Int
    var last_x_max: Int
    var last_first_visual: Int
    var last_visible_count: Int
    var _last_line_open: Bool
    """True iff the last line was written by a ``streaming`` append that
    didn't end in ``\\n`` — i.e. it's an unterminated line still being
    built up byte-by-byte. The next streaming append continues it
    instead of starting a fresh row. This is what keeps pytest's
    one-dot-per-test progress (each dot arrives as its own read chunk,
    with no newline between dots) on a single line. Discrete
    (non-streaming) appends — the IDE's own ``$ …`` console banners —
    always start and close their own row and reset this to False."""
    var line_hangs: List[Int]
    """Parallel to ``lines`` in a log written with ``push_rich``: how far
    a line's wrapped rows are indented. Such a log wraps at words."""
    var _layout_w: Int
    """Content width (cells) the cached ``last_visual`` was built for,
    or -1 for "no layout, recompute" (the initial state, and what
    ``clear`` sets). ``append`` / ``_push_line`` / ``_extend_last`` keep
    ``last_visual`` current by wrapping only the new text. When ``paint`` sees
    ``_layout_w == content_w`` it reuses ``last_visual`` instead of
    re-running ``wrap_lines`` over the full backlog. Without this the
    maximized DebugPane re-wrapped its full 500-line stderr backlog
    every frame at ~210 cols and paint cost ~200 ms, which kept the
    main loop from ever hitting its idle-blocking ``poll_readable``
    timeout — CPU pegged at 100 % until the pane was un-maximized."""

    def __init__(out self, default_attr: Attr, max_lines: Int = 500):
        self.lines = List[String]()
        self.line_attrs = List[Attr]()
        self.line_runs = List[List[ColorRun]]()
        self.default_attr = default_attr
        self.max_lines = max_lines
        self.selection = Selection.empty()
        self._drag_word = False
        self._drag_line = False
        self._double_click_anchor_line = 0
        self._double_click_anchor_lo = 0
        self._double_click_anchor_hi = 0
        self._triple_click_anchor_line = 0
        self.scroll = 0
        self.autoscroll = True
        self.last_visual = List[VisualLine]()
        self.last_y0 = 0
        self.last_x0 = 0
        self.last_x_max = 0
        self.last_first_visual = 0
        self.last_visible_count = 0
        self._last_line_open = False
        self.line_hangs = List[Int]()
        self._layout_w = -1

    # --- mutation -------------------------------------------------------

    def append(
        mut self, var text: String, attr: Optional[Attr] = None,
        streaming: Bool = False,
    ):
        """Append ``text``, splitting on ``\\n``. Each split line gets
        its own ``Attr`` — when ``attr`` is None we fall back to
        ``default_attr``. Trims the front past ``max_lines``.

        ``streaming`` controls how a chunk that *doesn't* end in ``\\n``
        is treated. Discrete callers (the default — IDE console banners
        like ``$ …``) push that trailing text as its own row. Streaming
        callers (raw child stdout/stderr) leave the line "open" so the
        next streaming append continues it. The latter is what keeps
        pytest's progress dots — which arrive as separate read chunks
        with no newline between them — on one line instead of one dot
        per row. See ``_last_line_open``."""
        var resolved = self.default_attr
        if attr:
            resolved = attr.value()
        # Decode ANSI SGR over the *whole* chunk first so color state can
        # flow across embedded newlines, then split the escape-free text
        # into rows and hand each row only the runs that fall on it. The
        # base for resets / default-fg is the resolved per-stream attr, so
        # a ``\\x1b[0m`` returns to (say) the stderr red rather than gray.
        var parsed = parse_sgr(text, resolved)
        var clean = parsed[0]
        ref runs = parsed[1]
        var bytes = clean.as_bytes()
        if len(bytes) == 0:
            # An all-escape chunk (e.g. a lone ``\\x1b[2K``) cleans to
            # nothing — append no row and leave the open-line state alone.
            return
        # The first emitted segment continues the previous open line
        # only when both that line and this append are streaming.
        var continue_open = streaming and self._last_line_open and len(self.lines) > 0
        # ...and only while that line is under the cap: output with no
        # newline in it (a ``\\r`` progress bar redrawing itself for an
        # hour) would otherwise grow one line without bound — ``max_lines``
        # counts lines, not bytes. Past the cap it continues on a new row.
        if continue_open and len(
            self.lines[len(self.lines) - 1].as_bytes(),
        ) >= _MAX_OPEN_LINE_BYTES:
            continue_open = False
        var first = True
        var start = 0
        for offset in range(len(bytes)):
            if bytes[offset] == 0x0A:  # '\n'
                var seg = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(start), length=offset - start)))
                var seg_runs = _slice_runs(runs, start, offset)
                if first and continue_open:
                    self._extend_last(seg^, seg_runs^)
                else:
                    self._push_line(seg^, resolved, seg_runs^)
                first = False
                start = offset + 1
        if start < len(bytes):
            var seg = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(start), length=len(bytes) - start)))
            var seg_runs = _slice_runs(runs, start, len(bytes))
            if first and continue_open:
                self._extend_last(seg^, seg_runs^)
            else:
                self._push_line(seg^, resolved, seg_runs^)
        # Line stays "open" only for a streaming chunk that didn't end
        # on a newline; anything else closes the current row so a later
        # streaming append starts fresh rather than gluing onto it.
        self._last_line_open = streaming and bytes[len(bytes) - 1] != 0x0A

    def _extend_last(mut self, var seg: String, var runs: List[ColorRun]):
        """Glue ``seg`` onto the last (open) line in place, keeping the
        incremental layout cache valid by re-wrapping just that one
        logical line — never the full backlog. ``runs`` are segment-relative
        color spans; they're rebased onto the existing clean length so they
        line up with the glued-on text."""
        var index = len(self.lines) - 1
        var base_len = len(self.lines[index].as_bytes())
        for run in runs:
            self.line_runs[index].append(
                ColorRun(run.start + base_len, run.end + base_len, run.attr)
            )
        # Appended in place: ``lines[index] + seg`` copied the whole line
        # per chunk, quadratic in a long streamed line (pytest's dots).
        append_in_place(self.lines[index], seg)
        if self._layout_w >= 0:
            # Re-wrap from the line's last visual row on: the log wraps
            # hard with no indent, so a row's break depends only on where
            # the row starts, and the rows before it stand. Re-wrapping
            # the whole line per chunk was quadratic too.
            var visual_count = len(self.last_visual)
            var lo = 0
            var cell0 = 0
            if visual_count > 0 and self.last_visual[visual_count - 1].line_index == index:
                lo = self.last_visual[visual_count - 1].byte_start
                cell0 = self.last_visual[visual_count - 1].cell_start
                _ = self.last_visual.pop()
            _ = _wrap_one_line_into(
                self.last_visual, index, self.lines[index], lo,
                len(self.lines[index].as_bytes()), self._layout_w,
                0, 0, cell0, False, -1,
            )

    def clear(mut self):
        """Drop all lines and any selection. Scroll resets to top."""
        self.lines = List[String]()
        self.line_attrs = List[Attr]()
        self.line_runs = List[List[ColorRun]]()
        self.selection = Selection.empty()
        self._drag_word = False
        self._drag_line = False
        self.scroll = 0
        self.autoscroll = True
        self.last_visual = List[VisualLine]()
        self._last_line_open = False
        self._layout_w = -1

    def _push_line(mut self, var line: String, attr: Attr,
                   var runs: List[ColorRun]):
        self.lines.append(line^)
        self.line_attrs.append(attr)
        self.line_runs.append(runs^)
        # Incremental cache update: wrap just the newly-appended line
        # and tack its rows onto ``last_visual``. Full re-wraps happen
        # only when the width changes (handled in ``paint``). Without
        # this, a streaming source like Django's stderr would invalidate
        # the cache on every line and force ``paint`` to re-wrap the
        # entire backlog every frame — ~200 ms per frame on a maximized
        # pane, enough to keep the main loop's idle blocking from ever
        # firing.
        if self._layout_w >= 0:
            var new_rows = wrap_lines(
                self.lines, self._layout_w,
                start_line=len(self.lines) - 1,
            )
            for ref new_row in new_rows:
                self.last_visual.append(new_row)
        # Trim in batches: let the backlog run an eighth over the cap, then
        # drop back to it at once. Dropping the one oldest line per append
        # moved (and renumbered) the whole backlog for every line appended
        # to a full log.
        if len(self.lines) > self.max_lines + self.max_lines // 8:
            var drop = len(self.lines) - self.max_lines
            _drop_front(self.lines, drop)
            _drop_front(self.line_attrs, drop)
            _drop_front(self.line_runs, drop)
            # Trim the layout cache symmetrically: drop visual rows for
            # the dropped logical lines (they lead the list, which is in
            # line order), renumber the survivors. Track how many visual
            # rows were dropped so a manually-scrolled log keeps pointing
            # at the same content (autoscroll users don't notice — paint
            # recomputes ``first`` from ``len(last_visual)`` every frame).
            if self._layout_w >= 0:
                var dropped_rows = 0
                while dropped_rows < len(self.last_visual) \
                        and self.last_visual[dropped_rows].line_index < drop:
                    dropped_rows += 1
                _drop_front(self.last_visual, dropped_rows)
                for visual_index in range(len(self.last_visual)):
                    self.last_visual[visual_index].line_index -= drop
                if not self.autoscroll:
                    self.scroll -= dropped_rows
                    if self.scroll < 0:
                        self.scroll = 0
            if self.scroll > self.max_lines:
                self.scroll = self.max_lines - 1
            if self.selection.active:
                self.selection.anchor_line -= drop
                self.selection.cursor_line -= drop
                if self.selection.anchor_line < 0 \
                        or self.selection.cursor_line < 0:
                    self.selection = Selection.empty()

    def push_rich(
        mut self, var line: String, attr: Attr, var runs: List[ColorRun],
        hang: Int = 0,
    ):
        """Append one line as is (no SGR decoding, no trimming), wrapped at
        words with ``hang``: for a view that lays out its own text and
        rewrites its end (``truncate``)."""
        self.lines.append(line^)
        self.line_attrs.append(attr)
        self.line_runs.append(runs^)
        self.line_hangs.append(hang)
        if self._layout_w >= 0:
            self._wrap_rich(len(self.lines) - 1)

    def _wrap_rich(mut self, line_index: Int):
        wrap_range(
            self.last_visual, line_index, self.lines[line_index], 0,
            len(self.lines[line_index].as_bytes()), self._layout_w,
            self.line_hangs[line_index],
        )

    def truncate(mut self, count: Int):
        """Keep the first ``count`` lines of a ``push_rich`` log. A
        selection reaching into the rest is dropped."""
        if count >= len(self.lines):
            return
        self.lines.shrink(count)
        self.line_attrs.shrink(count)
        self.line_runs.shrink(count)
        self.line_hangs.shrink(count)
        var rows = len(self.last_visual)
        while rows > 0 and self.last_visual[rows - 1].line_index >= count:
            rows -= 1
        self.last_visual.shrink(rows)
        if self.selection.anchor_line >= count or self.selection.cursor_line >= count:
            self.selection = Selection.empty()

    # --- query ----------------------------------------------------------

    def has_selection(self) -> Bool:
        return self.selection.active

    def selected_text(self) -> String:
        return self.selection.extracted_text(self.lines)

    def copy_to_clipboard(self) -> Bool:
        var text = self.selected_text()
        if len(text.as_bytes()) == 0:
            return False
        clipboard_copy(text)
        return True

    # --- paint ----------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, view: Rect):
        """Paint soft-wrapped text + selection overlay into ``view``.

        The actual per-row painting is delegated to ``paint_text_segments``
        and ``paint_selection_overlay`` — the same primitives the Editor
        calls. ``TextLog`` only owns the wrap layout cache and the
        scroll/autoscroll math; the visible-row drawing code is single-
        sourced.
        """
        if view.is_empty():
            return
        self.last_y0 = view.a.y
        self.last_x0 = view.a.x
        self.last_x_max = view.b.x
        var content_w = view.b.x - view.a.x
        if content_w < 1:
            content_w = 1
        var rich = len(self.line_hangs) > 0
        if self._layout_w != content_w:
            self._layout_w = content_w
            if rich:
                self.last_visual = List[VisualLine]()
                for line_index in range(len(self.lines)):
                    self._wrap_rich(line_index)
            else:
                self.last_visual = wrap_lines(self.lines, content_w)
        var visible = view.b.y - view.a.y
        if visible < 0:
            visible = 0
        self.last_visible_count = visible
        var first = self.scroll - visible + 1
        if self.autoscroll:
            first = len(self.last_visual) - visible
        elif rich:
            # Its end can have been rewritten shorter.
            first = min(first, len(self.last_visual) - visible)
        if first < 0:
            first = 0
        self.last_first_visual = first
        # Keep ``self.scroll`` (= last visible row) in sync with the
        # actual painted ``first``. Without this, autoscroll lets
        # ``self.scroll`` go stale while new lines arrive, and the
        # next ``scroll_by`` from the user jumps relative to that
        # stale value — wheel-up by 1 from the bottom would warp the
        # view far above the last seen rows instead of just nudging
        # one row up.
        if visible > 0:
            self.scroll = first + visible - 1
        else:
            self.scroll = first
        paint_text_segments(
            canvas, view, self.lines, self.last_visual,
            first, visible, self.line_attrs, self.default_attr,
            self.line_runs,
        )
        paint_selection_overlay(
            canvas, view, self.lines, self.last_visual,
            first, visible, self.selection, Attr(BLACK, CYAN),
        )

    # --- input ----------------------------------------------------------

    def position_at(self, pos: Point) -> Tuple[Int, Int]:
        """Map a screen point to ``(line_index, byte_col)`` using the
        layout the last ``paint`` stamped. Out-of-range clicks clamp
        to the nearest visible row."""
        if len(self.last_visual) == 0 or len(self.lines) == 0:
            return (0, 0)
        var screen_offset = pos.y - self.last_y0
        if screen_offset < 0:
            screen_offset = 0
        var visual_index = self.last_first_visual + screen_offset
        if visual_index >= len(self.last_visual):
            visual_index = len(self.last_visual) - 1
        if visual_index < 0:
            visual_index = 0
        var visual_row = self.last_visual[visual_index]
        var cell_in_seg = pos.x - self.last_x0 - visual_row.indent_cells
        if cell_in_seg < 0:
            cell_in_seg = 0
        if cell_in_seg > visual_row.cell_count:
            cell_in_seg = visual_row.cell_count
        # A click on the right half of a wide glyph (or inside a tab's
        # expansion) snaps to its start.
        var b = byte_of_cell_in(
            self.lines[visual_row.line_index], visual_row.byte_start, visual_row.byte_end,
            cell_in_seg,
        )
        return (visual_row.line_index, b)

    def handle_mouse(mut self, event: Event) -> Bool:
        """Consume mouse events that belong to this view: wheel for
        scroll, left-press to start a drag, motion to extend, release
        to commit. Returns True if the event was handled.

        Caller decides which events to forward — typically every event
        whose ``pos`` falls in the painted rect, plus every event of
        any kind while ``selection.dragging`` is True (so a drag that
        wandered off the rect still extends)."""
        if event.kind != EVENT_MOUSE:
            return False
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if event.pressed:
                var delta = -3 if event.button == MOUSE_WHEEL_UP else 3
                self.scroll_by(delta)
            return True
        if event.button == MOUSE_BUTTON_LEFT and not event.pressed:
            self.selection.dragging = False
            self._drag_word = False
            self._drag_line = False
            return True
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed:
            return False
        if event.motion:
            if self.selection.dragging:
                # Clamp y so a drag past the bottom edge selects
                # through the last visible row instead of wrapping.
                var clamp_y = event.pos.y
                if clamp_y < self.last_y0:
                    clamp_y = self.last_y0
                var pos = self.position_at(Point(event.pos.x, clamp_y))
                # A double-/triple-click drag snaps the moving end to
                # whole-word / whole-line boundaries (same gesture as
                # the editor and terminal panes).
                if self._drag_line:
                    self._extend_line_drag(pos[0])
                elif self._drag_word:
                    self._extend_word_drag(pos[0], pos[1])
                else:
                    self.selection.cursor_line = pos[0]
                    self.selection.cursor_col = pos[1]
                    if self.selection.cursor_line != self.selection.anchor_line \
                            or self.selection.cursor_col != self.selection.anchor_col:
                        self.selection.active = True
                return True
            return False
        # Fresh left-press. ``click_count`` is stamped by the frontend
        # (the same machinery that drives editor / terminal word-select),
        # so 2 = word, 3 = line, anything else = plain caret drag.
        var pos = self.position_at(event.pos)
        if len(self.lines) > 0 and event.click_count == 2:
            self._select_word_at(pos[0], pos[1])
            return True
        if len(self.lines) > 0 and event.click_count >= 3:
            self._select_line_at(pos[0])
            return True
        # Plain press: anchor + start drag, clear any prior selection.
        # The active flag stays False until motion fires — that way a
        # plain click without a drag clears the selection without
        # producing a zero-width new one.
        self._drag_word = False
        self._drag_line = False
        self.selection = Selection(
            False, True, pos[0], pos[1], pos[0], pos[1],
        )
        return True

    def _select_word_at(mut self, line_index: Int, col: Int):
        """Select the word at ``(line_index, col)`` and arm a word-snapped
        drag so a following double-click-drag extends whole word at a
        time. Uses the editor's word definition (``word_range_at``)."""
        var word_range = word_range_at(self.lines[line_index], col)
        self.selection = Selection(
            True, True, line_index, word_range[0], line_index, word_range[1],
        )
        self._drag_word = True
        self._drag_line = False
        self._double_click_anchor_line = line_index
        self._double_click_anchor_lo = word_range[0]
        self._double_click_anchor_hi = word_range[1]

    def _extend_word_drag(mut self, line_index: Int, col: Int):
        """Word-snapped extend: the double-clicked word stays anchored;
        the moving end snaps to whichever word the pointer is over.
        ``Selection.normalized`` sorts endpoints, so we just place the
        two outer edges on the correct sides."""
        var word_range = word_range_at(self.lines[line_index], col)
        var span = word_drag_span(
            self._double_click_anchor_line, self._double_click_anchor_lo, self._double_click_anchor_hi,
            line_index, word_range[0], word_range[1],
        )
        self.selection = Selection(True, True, span[0], span[1], span[2], span[3])

    def _select_line_at(mut self, line_index: Int):
        """Select the whole logical line ``line_index`` (triple-click) and
        arm a line-snapped drag."""
        var length = len(self.lines[line_index].as_bytes())
        self.selection = Selection(True, True, line_index, 0, line_index, length)
        self._drag_line = True
        self._drag_word = False
        self._triple_click_anchor_line = line_index

    def _extend_line_drag(mut self, line_index: Int):
        """Line-snapped extend: whole logical lines from the triple-
        clicked anchor line to the line under the pointer."""
        var al = self._triple_click_anchor_line
        if line_index >= al:
            var length = len(self.lines[line_index].as_bytes())
            self.selection = Selection(True, True, al, 0, line_index, length)
        else:
            var anchor_length = len(self.lines[al].as_bytes())
            self.selection = Selection(True, True, al, anchor_length, line_index, 0)

    def handle_key(mut self, event: Event) -> Bool:
        """Scroll keys: PageUp/PageDown move by 8 visual rows,
        Home/End jump to the top / re-engage autoscroll."""
        if event.kind != EVENT_KEY:
            return False
        if event.key == KEY_PAGEUP:
            self.scroll_by(-8)
            return True
        if event.key == KEY_PAGEDOWN:
            self.scroll_by(8)
            return True
        if event.key == KEY_HOME:
            self.scroll = 0
            self.autoscroll = (len(self.last_visual) <= 1)
            return True
        if event.key == KEY_END:
            self.autoscroll = True
            return True
        return False

    def scroll_by(mut self, delta: Int):
        """Move scroll by ``delta`` visual rows (positive = down).
        Manual scrolls disengage autoscroll until the user reaches
        the bottom row again."""
        var ns = self.scroll + delta
        if ns < 0:
            ns = 0
        var max_s = len(self.last_visual) - 1
        if max_s < 0:
            max_s = 0
        if ns > max_s:
            ns = max_s
        self.autoscroll = (ns >= max_s)
        self.scroll = ns

    def scroll_to_top_row(mut self, top: Int):
        """Set the first visible row to ``top``. Disengages autoscroll
        unless ``top`` would still leave the last visual row visible
        (in which case autoscroll re-engages so new output keeps
        sliding into view).

        ``self.scroll`` is the index of the *last* visible row; this
        helper exists so callers driving the scrollbar can think in
        terms of "top of view" without juggling that detail.
        """
        var last = top + max(self.last_visible_count, 1) - 1
        self.scroll_by(last - self.scroll)


def _hanging_indent(line: String, indent_size: Int, content_w: Int) -> Int:
    """Where a wrapped line's continuation rows start: its own indent plus
    ``indent_size``, kept inside the wrap width."""
    return max(0, min(leading_indent_bytes(line) + indent_size, content_w - 1))


def word_drag_span(
    anchor_line: Int, anchor_lo: Int, anchor_hi: Int,
    line: Int, word_lo: Int, word_hi: Int,
) -> Tuple[Int, Int, Int, Int]:
    """A double-click drag's selection as ``(anchor_line, anchor_col,
    focus_line, focus_col)``: the double-clicked word
    ``[anchor_lo, anchor_hi)`` stays whole, and the moving end takes the
    far edge of the word ``[word_lo, word_hi)`` under the pointer —
    its start when dragging back past the anchor word, else its end."""
    if line < anchor_line or (line == anchor_line and word_hi <= anchor_lo):
        return (anchor_line, anchor_hi, line, word_lo)
    return (anchor_line, anchor_lo, line, word_hi)


def pos_less(a_line: Int, a_col: Int, b_line: Int, b_col: Int) -> Bool:
    """Position ``a`` comes before position ``b`` in the document."""
    return a_line < b_line or (a_line == b_line and a_col < b_col)


def ordered_span(
    a_line: Int, a_col: Int, b_line: Int, b_col: Int,
) -> Tuple[Int, Int, Int, Int]:
    """Two positions as ``(start_line, start_col, end_line, end_col)`` in
    document order — the one normalization behind every selection
    (``Selection``, ``TextSelect``, the editor's carets)."""
    if a_line < b_line or (a_line == b_line and a_col <= b_col):
        return (a_line, a_col, b_line, b_col)
    return (b_line, b_col, a_line, a_col)


# --- internal helpers -----------------------------------------------------


def _row_cell_offset(
    visual_row: VisualLine, line: String, target_byte: Int,
) -> Int:
    """Cells from the row's painted left edge to byte ``target_byte``,
    clamped into the row's segment."""
    return seg_cell_offset(line, visual_row.byte_start, visual_row.byte_end, target_byte)


