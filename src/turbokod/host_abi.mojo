"""The wire format between the Mojo core and its C-ABI hosts.

``native_api.mojo`` (the core side) and each host — the Swift app and the
``tk-tui`` terminal binary (``app/tui/main.mojo``) — must agree on these
codes and on the packed-cell layout. Both sides import them from here
rather than mirroring them by hand. Deliberately light (canvas / cell /
colors only) so ``tk-tui`` can import it without pulling in ``Desktop``.
"""

from std.collections.list import List

from .canvas import Canvas
from .cell import Cell
from .colors import Attr
from .string_utils import codepoint_at


# Action codes an input entry point returns to the host. Everything else
# is handled inside Desktop.
comptime ACT_NONE                   = Int32(0)
comptime ACT_QUIT                   = Int32(1)
comptime ACT_OPEN_FILE              = Int32(2)
comptime ACT_QUICK_OPEN             = Int32(3)
comptime ACT_OPEN_PROJECT           = Int32(4)
comptime ACT_NEW_WINDOW             = Int32(5)
comptime ACT_CLOSE_WINDOW           = Int32(6)
# 7 was ACT_TOGGLE_FLOATING_PANELS (the all-panels Floating switch, now a
# per-panel dock edge): reserved.
comptime ACT_TOGGLE_FLOATING_GIT    = Int32(8)

# Pointer shapes reported by ``tk_desktop_pointer_shape``.
comptime SHAPE_DEFAULT = Int32(0)
comptime SHAPE_TEXT    = Int32(1)
comptime SHAPE_POINTER = Int32(2)
comptime SHAPE_NS_RESIZE = Int32(3)   # over a pane's top edge / dragging it
comptime SHAPE_EW_RESIZE = Int32(4)   # over the file tree's edge

# ``UInt32`` words per cell in the layout buffer:
# ``[codepoint|font<<21|width<<24|sub<<26, fg|bg<<8|style<<16|color_mode<<24,
# underline_color, fg_rgb, bg_rgb]``. ``app/swift/TurboKod.swift`` reads the
# same layout. ``width`` is the cell's (0, 1 or 2) so a host never recomputes
# it from the codepoint and can't drift from ``char_width``; ``font`` is its
# font slot (``FONT_*`` in ``cell``); ``sub`` is ``Cell.sub``, the sub-grid
# (1-based) the host draws through it.
comptime CELL_WORDS = 5


def shape_code(shape: String) -> Int32:
    """Pointer-shape name (from ``Desktop.pointer_shape_at``) → wire code."""
    if shape == String("text"):
        return SHAPE_TEXT
    if shape == String("pointer"):
        return SHAPE_POINTER
    if shape == String("ns-resize"):
        return SHAPE_NS_RESIZE
    if shape == String("ew-resize"):
        return SHAPE_EW_RESIZE
    return SHAPE_DEFAULT


def shape_name(code: Int32) -> String:
    """Inverse of ``shape_code``."""
    if code == SHAPE_TEXT:
        return String("text")
    if code == SHAPE_POINTER:
        return String("pointer")
    if code == SHAPE_NS_RESIZE:
        return String("ns-resize")
    if code == SHAPE_EW_RESIZE:
        return String("ew-resize")
    return String("default")


def pack_canvas(
    imm canvas: Canvas, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) -> Int:
    """Pack a laid-out canvas into the caller's ``UInt32`` buffer,
    ``CELL_WORDS`` per cell. Returns the number of cells written (clamped
    to ``cap``). The inverse of ``unpack_into``."""
    return pack_cells(canvas.cells, cols * rows, out_ptr, cap)


def pack_cells(imm cells: List[Cell], count: Int, out_ptr: Int, cap: Int) -> Int:
    """``pack_canvas`` for the first ``count`` of ``cells`` (a sub-grid's,
    say)."""
    var out = Pointer[UInt32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    var n = min(count, len(cells))
    if n > cap:
        n = cap
    for cell_index in range(n):
        var base = cell_index * CELL_WORDS
        var cell = cells[cell_index]
        var cp = codepoint_at(cell.glyph, 0)[0]
        if cp <= 0:
            cp = 0x20
        var attr = cell.attr
        var w1 = UInt32(Int(attr.fg)) \
            | (UInt32(Int(attr.bg)) << 8) \
            | (UInt32(Int(attr.style)) << 16) \
            | (UInt32(Int(attr.color_mode)) << 24)
        var w2: UInt32
        if attr.underline_color < 0:
            w2 = UInt32(0xFFFFFFFF)
        else:
            w2 = UInt32(Int(attr.underline_color))
        out.unsafe_offset(base)[] = UInt32(cp) | (UInt32(Int(cell.font) & 0x7) << 21) \
            | (UInt32(cell.width & 0x3) << 24) | (UInt32(Int(cell.sub) & 0x3F) << 26)
        out.unsafe_offset(base + 1)[] = w1
        out.unsafe_offset(base + 2)[] = w2
        out.unsafe_offset(base + 3)[] = attr.fg_rgb
        out.unsafe_offset(base + 4)[] = attr.bg_rgb
    return n


def unpack_into(buf: List[UInt32], n: Int, mut canvas: Canvas):
    """Reconstruct a canvas from a ``pack_canvas`` buffer (the host side).

    Widths come from the pack, so a wide glyph and its width-0 continuation
    arrive exactly as the core painted them — the shape ``Terminal.present``
    expects (it skips width-0 cells and advances two columns for width-2).
    Attr fields are set directly (not via the ``with_*_rgb`` builders) so we
    mirror precisely what the core packed, with no re-derivation."""
    for ci in range(n):
        var base = ci * CELL_WORDS
        var cp = Int(buf[base] & 0x1FFFFF)
        var width = Int((buf[base] >> 24) & 0x3)
        if cp <= 0:
            cp = 0x20
        var w1 = buf[base + 1]
        var w2 = buf[base + 2]
        var attr = Attr()
        attr.fg = UInt8(w1 & 0xFF)
        attr.bg = UInt8((w1 >> 8) & 0xFF)
        attr.style = UInt8((w1 >> 16) & 0xFF)
        attr.color_mode = UInt8((w1 >> 24) & 0xFF)
        if w2 == UInt32(0xFFFFFFFF):
            attr.underline_color = Int16(-1)
        else:
            attr.underline_color = Int16(Int(w2 & 0xFFFF))
        attr.fg_rgb = buf[base + 3]
        attr.bg_rgb = buf[base + 4]
        if width == 0:
            canvas.cells[ci] = Cell(String(""), attr, 0)
        else:
            canvas.cells[ci] = Cell(chr(cp), attr, width)
