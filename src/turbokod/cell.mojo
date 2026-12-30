"""Screen cells: one logical character of output, with attribute and width.

A `Cell` carries one Unicode codepoint plus its display attribute. We store the
codepoint as a `String` rather than a fixed-width int so that grapheme clusters
(combining marks, emoji ZWJ sequences) can be handled at this layer later — for
now we treat each cell as exactly one Mojo `String` value, which the writer is
responsible for keeping to one or two terminal columns.

`width` is the number of terminal columns the glyph occupies: ``1`` for
normal cells, ``2`` for wide glyphs — emoji, CJK — (the continuation half is a
``width=0`` blank), ``0`` for the empty continuation cell itself. Width is
derived from the glyph by `cell_width()` below, which delegates to
`char_width` so it stays in lock step with `Canvas.put_text`. Zero-width
combining marks are not modeled: each still gets a cell of its own.
"""

from .colors import Attr, default_attr
from .string_utils import char_width, codepoint_at


# Font slots: which of the user's fonts a cell is drawn with (the native
# macOS frontend; the terminal frontends leave the font to the terminal).
# ``Canvas.font`` stamps the slot on every cell it writes, so a view paints
# in a slot by switching it around its content. Three bits on the wire
# (``pack_canvas``).
comptime FONT_UI: UInt8 = 0
comptime FONT_CODE: UInt8 = 1
comptime FONT_TERMINAL: UInt8 = 2
comptime FONT_DEBUGGER: UInt8 = 3
comptime FONT_SLOTS = 4


struct Cell(ImplicitlyCopyable, Movable):
    var glyph: String
    var attr: Attr
    var width: Int
    var font: UInt8
    """The font slot (``FONT_*``). Not part of ``==``: the terminal
    frontend's diff ignores it, as the terminal does."""
    var sub: UInt8
    """1 + the index of the ``Canvas`` sub-grid that shows through this
    cell, 0 for none (``Canvas.place_sub_grid``). Any write clears it, so
    whatever is painted over a sub-grid later stays on top of it. Not part
    of ``==`` either."""
    var host: UInt16
    """1 + the index of the ``Canvas`` host item (``HostItem``) drawn over
    this cell, 0 for none (``Canvas.add_host_item``). Any write clears it,
    as ``sub``: the host draws an item only over the cells still carrying
    its tag (``Canvas.settle_host_items``), so a popup or a dialog painted
    over it later stays on top. Not part of ``==``."""

    def __init__(out self):
        self.glyph = String(" ")
        self.attr = default_attr()
        self.width = 1
        self.font = FONT_UI
        self.sub = 0
        self.host = 0

    def __init__(out self, glyph: String, attr: Attr):
        self.glyph = glyph
        self.attr = attr
        self.width = cell_width(glyph)
        self.font = FONT_UI
        self.sub = 0
        self.host = 0

    def __init__(out self, glyph: String, attr: Attr, width: Int, font: UInt8 = FONT_UI):
        self.glyph = glyph
        self.attr = attr
        self.width = width
        self.font = font
        self.sub = 0
        self.host = 0

    def __eq__(self, other: Cell) -> Bool:
        return self.glyph == other.glyph and self.attr == other.attr and self.width == other.width

    def __ne__(self, other: Cell) -> Bool:
        return not (self == other)


def cell_width(glyph: String) -> Int:
    """Terminal column width for a single grapheme: ``0`` for empty (the
    continuation half of a wide glyph), ``2`` for emoji and East-Asian
    wide text, ``1`` otherwise.

    Delegates to ``char_width`` on the first codepoint so widths stay
    consistent with ``Canvas.put_text`` and the editor's cell maps.
    Zero-width combiners are still unmodeled.
    """
    if glyph.byte_length() == 0:
        return 0
    return char_width(codepoint_at(glyph, 0)[0])


def blank_cell() -> Cell:
    return Cell(String(" "), default_attr(), 1)
