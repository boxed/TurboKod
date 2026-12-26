"""Markdown as styled lines of text, for a view of cells.

``render_markdown`` turns what Claude writes into ``RichLine``s: a line of
text, the color runs on it, its links, and how far its wrapped rows hang. A
paragraph stays one line, so the view wraps it (and copies it whole); only a
table needs the width, since its columns have to share it.

It covers what chat answers use: headings, lists, quotes, fenced code
(highlighted by its language), tables, rules, and inline code, bold,
italic, strikethrough and links. A line break in a paragraph is kept as
written. Anything else is shown as the text it is.
"""

from std.collections.list import List

from .colors import (
    Attr, ColorRun, DARK_GRAY, LIGHT_BLUE, LIGHT_CYAN, LIGHT_YELLOW, PANE_BG,
    PANE_FG, STYLE_BOLD, STYLE_ITALIC, STYLE_STRIKE, STYLE_UNDERLINE,
)
from .highlight import (
    GrammarRegistry, HighlightCache, highlight_incremental, language_extension,
)
from .string_utils import (
    byte_slice, cells_between, leading_indent_bytes, split_lines, text_cells,
)
from .text_view import VisualLine, wrap_range


@fieldwise_init
struct RichLink(Copyable, ImplicitlyCopyable, Movable):
    """Bytes ``[start, end)`` of a line go to ``target``."""
    var start: Int
    var end: Int
    var target: String


struct RichLine(Copyable, Movable):
    var text: String
    var attr: Attr
    var runs: List[ColorRun]
    var hang: Int
    var links: List[RichLink]

    def __init__(out self, var text: String, attr: Attr, hang: Int = 0):
        self.text = text^
        self.attr = attr
        self.runs = List[ColorRun]()
        self.hang = hang
        self.links = List[RichLink]()

    def add(mut self, text: String, attr: Attr):
        """Append ``text``, in ``attr``."""
        var start = len(self.text.as_bytes())
        self.text += text
        var end = len(self.text.as_bytes())
        if attr != self.attr and end > start:
            self.runs.append(ColorRun(start, end, attr))

    def add_line(mut self, line: RichLine):
        """Append another line's text, runs and links."""
        var shift = len(self.text.as_bytes())
        self.text += line.text
        if line.attr != self.attr and len(line.text.as_bytes()) > 0:
            self.runs.append(ColorRun(shift, len(self.text.as_bytes()), line.attr))
        for ref run in line.runs:
            self.runs.append(ColorRun(run.start + shift, run.end + shift, run.attr))
        for ref link in line.links:
            self.links.append(RichLink(link.start + shift, link.end + shift, link.target))

    def part(self, start: Int, end: Int) -> RichLine:
        """Bytes ``[start, end)`` as a line of its own."""
        var out = RichLine(byte_slice(self.text, start, end), self.attr)
        for ref run in self.runs:
            var lo = max(run.start, start)
            var hi = min(run.end, end)
            if lo < hi:
                out.runs.append(ColorRun(lo - start, hi - start, run.attr))
        for ref link in self.links:
            var lo = max(link.start, start)
            var hi = min(link.end, end)
            if lo < hi:
                out.links.append(RichLink(lo - start, hi - start, link.target))
        return out^


def text_attr() -> Attr:
    return Attr(PANE_FG, PANE_BG)


def muted_attr() -> Attr:
    return Attr(DARK_GRAY, PANE_BG)


def _heading_attr() -> Attr:
    return Attr(LIGHT_YELLOW, PANE_BG, STYLE_BOLD)


def _code_attr() -> Attr:
    return Attr(LIGHT_CYAN, PANE_BG)


# --- inline ---------------------------------------------------------------


def _is_space(b: UInt8) -> Bool:
    return b == 0x20 or b == 0x09


def _is_word(b: UInt8) -> Bool:
    return (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) \
        or (b >= 0x61 and b <= 0x7A) or b == 0x5F or b >= 0x80


def _run_length(bytes: Span[UInt8, _], at: Int, end: Int) -> Int:
    """How many times the byte at ``at`` repeats."""
    var offset = at
    while offset < end and bytes[offset] == bytes[at]:
        offset += 1
    return offset - at


def _find_code_end(bytes: Span[UInt8, _], start: Int, end: Int, ticks: Int) -> Int:
    var offset = start
    while offset < end:
        if bytes[offset] == 0x60:
            var length = _run_length(bytes, offset, end)
            if length == ticks:
                return offset
            offset += length
        else:
            offset += 1
    return -1


def _find_emphasis_end(
    bytes: Span[UInt8, _], start: Int, end: Int, marker: UInt8, length: Int,
) -> Int:
    """Where the ``length`` markers closing an emphasis opened just before
    ``start`` begin, or -1. Code in between doesn't close it."""
    var offset = start
    while offset < end:
        var b = bytes[offset]
        if b == 0x5C:
            offset += 2
            continue
        if b == 0x60:
            var ticks = _run_length(bytes, offset, end)
            var close = _find_code_end(bytes, offset + ticks, end, ticks)
            offset = close + ticks if close >= 0 else offset + ticks
            continue
        if b == marker:
            var found = _run_length(bytes, offset, end)
            if found >= length and offset > start and not _is_space(bytes[offset - 1]):
                # ``**a *b***``: the last ones close the outer.
                var at = offset + found - length if found > length else offset
                if marker != 0x5F or at + length >= end or not _is_word(bytes[at + length]):
                    return at
            offset += found
            continue
        offset += 1
    return -1


def _find_link(bytes: Span[UInt8, _], at: Int, end: Int) -> Tuple[Int, Int]:
    """For the ``[`` at ``at``: where its ``]`` and the ``)`` after it
    are, or (-1, -1) when it isn't a link."""
    var depth = 0
    var offset = at
    while offset < end:
        if bytes[offset] == 0x5B:
            depth += 1
        elif bytes[offset] == 0x5D:
            depth -= 1
            if depth == 0:
                break
        offset += 1
    if offset + 1 >= end or bytes[offset + 1] != 0x28:
        return (-1, -1)
    var parens = 0
    for close in range(offset + 1, end):
        if bytes[close] == 0x28:
            parens += 1
        elif bytes[close] == 0x29:
            parens -= 1
            if parens == 0:
                return (offset, close)
    return (-1, -1)


def _inline(text: String, start: Int, end: Int, attr: Attr, mut out: RichLine):
    """Append bytes ``[start, end)`` of ``text`` to ``out``, its inline
    markup turned into runs over ``attr``."""
    var bytes = text.as_bytes()
    var plain = start
    var offset = start
    while offset < end:
        var b = bytes[offset]
        if b == 0x5C and offset + 1 < end and bytes[offset + 1] < 0x80 \
                and not _is_word(bytes[offset + 1]) and not _is_space(bytes[offset + 1]):
            out.add(byte_slice(text, plain, offset), attr)
            plain = offset + 1
            offset += 2
            continue
        if b == 0x60:
            var ticks = _run_length(bytes, offset, end)
            var close = _find_code_end(bytes, offset + ticks, end, ticks)
            if close < 0:
                offset += ticks
                continue
            out.add(byte_slice(text, plain, offset), attr)
            var code = _code_attr().with_style(attr.style)
            var lo = offset + ticks
            var hi = close
            # The spaces that keep a backtick off the fence.
            if ticks > 1 and hi - lo > 2 and bytes[lo] == 0x20 and bytes[hi - 1] == 0x20:
                lo += 1
                hi -= 1
            out.add(byte_slice(text, lo, hi), code)
            offset = close + ticks
            plain = offset
            continue
        if b == 0x5B:
            var link = _find_link(bytes, offset, end)
            if link[0] >= 0:
                out.add(byte_slice(text, plain, offset), attr)
                var from_byte = len(out.text.as_bytes())
                var link_attr = attr.with_fg(LIGHT_BLUE).add_style(STYLE_UNDERLINE)
                _inline(text, offset + 1, link[0], link_attr, out)
                out.links.append(RichLink(
                    from_byte, len(out.text.as_bytes()),
                    byte_slice(text, link[0] + 2, link[1]),
                ))
                offset = link[1] + 1
                plain = offset
                continue
        if b == 0x2A or b == 0x5F or b == 0x7E:
            var found = _run_length(bytes, offset, end)
            var length = min(found, 2)
            var opens = offset + found < end and not _is_space(bytes[offset + found])
            if b == 0x7E:
                opens = opens and found == 2
            elif b == 0x5F and offset > start and _is_word(bytes[offset - 1]):
                opens = False
            if opens:
                var close = _find_emphasis_end(bytes, offset + length, end, b, length)
                if close > offset + length:
                    out.add(byte_slice(text, plain, offset), attr)
                    var style = STYLE_STRIKE if b == 0x7E \
                        else (STYLE_BOLD if length == 2 else STYLE_ITALIC)
                    _inline(text, offset + length, close, attr.add_style(style), out)
                    offset = close + length
                    plain = offset
                    continue
            offset += found
            continue
        offset += 1
    out.add(byte_slice(text, plain, end), attr)


def inline_markdown(text: String, attr: Attr) -> RichLine:
    """One line of markdown, without looking for blocks."""
    var out = RichLine(String(""), attr)
    _inline(text, 0, len(text.as_bytes()), attr, out)
    return out^


# --- tables ---------------------------------------------------------------


def _table_cells(line: String) -> List[String]:
    """The cells of a table row, trimmed; ``\\|`` and a pipe in code don't
    split."""
    var bytes = line.as_bytes()
    var out = List[String]()
    var start = 0
    var offset = 0
    while offset < len(bytes):
        if bytes[offset] == 0x5C:
            offset += 2
            continue
        if bytes[offset] == 0x60:
            var ticks = _run_length(bytes, offset, len(bytes))
            var close = _find_code_end(bytes, offset + ticks, len(bytes), ticks)
            offset = close + ticks if close >= 0 else offset + ticks
            continue
        if bytes[offset] == 0x7C:
            out.append(String(byte_slice(line, start, offset).strip()))
            start = offset + 1
        offset += 1
    out.append(String(byte_slice(line, start, len(bytes)).strip()))
    # The outer pipes are optional: they give an empty cell each.
    if len(out) > 0 and len(out[0].as_bytes()) == 0:
        _ = out.pop(0)
    if len(out) > 0 and len(out[len(out) - 1].as_bytes()) == 0:
        _ = out.pop()
    return out^


def _is_table_rule(line: String) -> Bool:
    """``|---|:--:|``: the row under a table's header."""
    var dashes = False
    var pipe = False
    for ref b in line.as_bytes():
        if b == 0x2D:
            dashes = True
        elif b == 0x7C:
            pipe = True
        elif b != 0x3A and not _is_space(b):
            return False
    return dashes and pipe


comptime _MIN_COLUMN = 6
"""A column isn't squeezed narrower than this (or than its text)."""


def _fit_columns(var widths: List[Int], room: Int) -> List[Int]:
    """``widths`` cut to share ``room`` cells: always the widest first, so
    a column of short words keeps its width beside one of prose."""
    var total = 0
    for width in widths:
        total += width
    while total > room:
        var widest = 0
        for column in range(len(widths)):
            if widths[column] > widths[widest]:
                widest = column
        if widths[widest] <= _MIN_COLUMN:
            break
        widths[widest] -= 1
        total -= 1
    return widths^


def _render_table(rows: List[String], rule: String, width: Int, mut out: List[RichLine]):
    """``rows`` (the header first) with the columns lined up, each cell
    wrapped in its own."""
    var right = List[Bool]()
    for ref cell in _table_cells(rule):
        right.append(cell.endswith(":") and not cell.startswith(":"))
    var columns = len(right)
    var cells = List[List[RichLine]]()
    var widths = List[Int](length=columns, fill=1)
    for row_index in range(len(rows)):
        var texts = _table_cells(rows[row_index])
        var attr = text_attr().add_style(STYLE_BOLD) if row_index == 0 else text_attr()
        var row = List[RichLine]()
        for column in range(columns):
            var cell = inline_markdown(
                texts[column] if column < len(texts) else String(""), attr,
            )
            widths[column] = max(widths[column], text_cells(cell.text))
            row.append(cell^)
        cells.append(row^)
    widths = _fit_columns(widths^, width - 3 * (columns - 1))
    var rule_line = String("")
    for column in range(columns):
        if column > 0:
            rule_line += String("─┼─")
        for _ in range(widths[column]):
            rule_line += String("─")
    var wrapped = False
    var laid_out = List[List[List[VisualLine]]]()
    for ref row in cells:
        var parts = List[List[VisualLine]]()
        for column in range(columns):
            var lines = List[VisualLine]()
            ref text = row[column].text
            wrap_range(lines, 0, text, 0, len(text.as_bytes()), widths[column])
            wrapped = wrapped or len(lines) > 1
            parts.append(lines^)
        laid_out.append(parts^)
    for row_index in range(len(cells)):
        # Between rows too, once a cell takes several.
        if row_index == 1 or (row_index > 1 and wrapped):
            out.append(RichLine(rule_line, muted_attr()))
        var height = 1
        for ref lines in laid_out[row_index]:
            height = max(height, len(lines))
        for line_index in range(height):
            var line = RichLine(String(""), text_attr())
            for column in range(columns):
                if column > 0:
                    line.add(String(" │ "), muted_attr())
                var part = RichLine(String(""), text_attr())
                ref lines = laid_out[row_index][column]
                if line_index < len(lines):
                    part = cells[row_index][column].part(
                        lines[line_index].byte_start, lines[line_index].byte_end,
                    )
                var padding = String("")
                for _ in range(widths[column] - text_cells(part.text)):
                    padding += String(" ")
                if right[column]:
                    line.add(padding, text_attr())
                line.add_line(part)
                if not right[column] and column + 1 < columns:
                    line.add(padding, text_attr())
            out.append(line^)


# --- blocks ---------------------------------------------------------------


def _list_marker(bytes: Span[UInt8, _], indent: Int) -> Int:
    """The bytes of the list marker at ``indent``, its space included; 0
    for none."""
    var offset = indent
    if offset >= len(bytes):
        return 0
    if bytes[offset] == 0x2D or bytes[offset] == 0x2A or bytes[offset] == 0x2B:
        offset += 1
    else:
        while offset < len(bytes) and bytes[offset] >= 0x30 and bytes[offset] <= 0x39:
            offset += 1
        if offset == indent or offset - indent > 9 or offset >= len(bytes) \
                or (bytes[offset] != 0x2E and bytes[offset] != 0x29):
            return 0
        offset += 1
    if offset >= len(bytes) or bytes[offset] != 0x20:
        return 0
    return offset + 1 - indent


def _is_rule(line: String) -> Bool:
    """``---``, ``***`` or ``___``."""
    var stripped = String(line.strip())
    var bytes = stripped.as_bytes()
    if len(bytes) < 3 or (bytes[0] != 0x2D and bytes[0] != 0x2A and bytes[0] != 0x5F):
        return False
    return _run_length(bytes, 0, len(bytes)) == len(bytes)


def _fence_length(line: String, indent: Int) -> Int:
    var bytes = line.as_bytes()
    if indent >= len(bytes) or (bytes[indent] != 0x60 and bytes[indent] != 0x7E):
        return 0
    var length = _run_length(bytes, indent, len(bytes))
    return length if length >= 3 else 0


def code_lines(
    lines: List[String], extension: String, mut registry: GrammarRegistry,
    prefix: String = String("  "),
) -> List[RichLine]:
    """``lines`` as code in ``extension``'s language (plain when unknown),
    each behind ``prefix``."""
    var out = List[RichLine]()
    for ref text in lines:
        var line = RichLine(prefix, text_attr(), text_cells(prefix))
        line.text += text
        out.append(line^)
    if len(extension.as_bytes()) > 0:
        var cache = HighlightCache()
        var shift = len(prefix.as_bytes())
        for ref found in highlight_incremental(extension, lines, 0, registry, cache):
            if found.row < len(out):
                out[found.row].runs.append(ColorRun(
                    found.col_start + shift, found.col_end + shift,
                    found.attr.with_bg(PANE_BG),
                ))
    return out^


def render_markdown(
    text: String, width: Int, mut registry: GrammarRegistry,
) -> List[RichLine]:
    """``text`` as styled lines for a view ``width`` cells wide."""
    var out = List[RichLine]()
    var lines = split_lines(text)
    var line_index = 0
    while line_index < len(lines):
        ref line = lines[line_index]
        var bytes = line.as_bytes()
        var indent = leading_indent_bytes(line)
        var fence = _fence_length(line, indent)
        if fence > 0:
            var language = String(byte_slice(line, indent + fence, len(bytes)).strip())
            var code = List[String]()
            line_index += 1
            while line_index < len(lines):
                ref inner = lines[line_index]
                var inner_indent = leading_indent_bytes(inner)
                if _fence_length(inner, inner_indent) >= fence \
                        and inner.as_bytes()[inner_indent] == bytes[indent] \
                        and len(inner.strip().as_bytes()) == _fence_length(inner, inner_indent):
                    break
                # A fence in a list item indents its code with it.
                code.append(byte_slice(
                    inner, min(indent, inner_indent), len(inner.as_bytes()),
                ))
                line_index += 1
            line_index += 1
            out.extend(code_lines(code, language_extension(language), registry))
            continue
        if String("|") in line and line_index + 1 < len(lines) \
                and _is_table_rule(lines[line_index + 1]):
            var rows = List[String]()
            rows.append(line)
            var rule = lines[line_index + 1]
            line_index += 2
            while line_index < len(lines) and String("|") in lines[line_index]:
                rows.append(lines[line_index])
                line_index += 1
            _render_table(rows, rule, width, out)
            continue
        line_index += 1
        if _is_rule(line):
            var rule_text = String("")
            for _ in range(min(width, 40)):
                rule_text += String("─")
            out.append(RichLine(rule_text^, muted_attr()))
            continue
        if indent < len(bytes) and bytes[indent] == 0x23:
            var level = _run_length(bytes, indent, len(bytes))
            if level <= 6 and indent + level < len(bytes) and bytes[indent + level] == 0x20:
                out.append(inline_markdown(
                    byte_slice(line, indent + level + 1, len(bytes)), _heading_attr(),
                ))
                continue
        if indent < len(bytes) and bytes[indent] == 0x3E:
            var start = indent + 1
            if start < len(bytes) and bytes[start] == 0x20:
                start += 1
            var quote = RichLine(String(""), text_attr(), 2)
            quote.add(String("│ "), muted_attr())
            _inline(line, start, len(bytes), text_attr().add_style(STYLE_ITALIC), quote)
            out.append(quote^)
            continue
        var marker = _list_marker(bytes, indent)
        var item = RichLine(
            byte_slice(line, 0, indent), text_attr(),
            cells_between(line, 0, indent + marker),
        )
        if marker > 0:
            var bullet = bytes[indent] < 0x30
            item.add(
                String("• ") if bullet else byte_slice(line, indent, indent + marker),
                Attr(LIGHT_YELLOW, PANE_BG),
            )
        _inline(line, indent + marker, len(bytes), text_attr(), item)
        out.append(item^)
    return out^
