"""One region of a view drawn in an area's own cells.

An area whose font has a size of its own (Settings ▸ Terminal / Debugger
font ▸ Size) lays out a grid of that font's cells in each region of a view
that paints in it: a ``Canvas`` of those cells, placed on the frame with
``Canvas.place_sub_grid``. A ``GridFrame`` is that region's bookkeeping.

The grid's coordinates are anchored at the region's top-left: grid cell
``(c, r)`` is ``(rect.a.x + c, rect.a.y + r)``. So a view paints the grid
canvas (whose ``origin`` is the corner) exactly as it would paint the
screen, keeps hit-testing what it painted in those coordinates, and maps a
mouse event into them with ``map``. At the screen's cell size the grid is
the region itself and ``map`` changes nothing.
"""

from .canvas import Canvas, HostItem, SCALE_ONE, SubGrid, grid_dims
from .cell import Cell, FONT_SLOTS
from .colors import Attr
from .events import Event
from .geometry import Point, Rect


@fieldwise_init
struct GridFrame(Copyable, ImplicitlyCopyable, Movable):
    var slot: UInt8
    var rect: Rect
    """The region, in screen cells."""
    var grid: Rect
    """The grid's cells in its own coordinates (anchored at ``rect.a``);
    the same as ``rect`` at the screen's cell size."""
    var scale_x: Int
    var scale_y: Int
    """The grid's cell in thousandths of a screen cell."""

    @staticmethod
    def empty(slot: UInt8) -> GridFrame:
        return GridFrame(slot, Rect.empty(), Rect.empty(), SCALE_ONE, SCALE_ONE)

    @staticmethod
    def laid_out(slot: UInt8, rect: Rect, scale_x: Int, scale_y: Int) -> GridFrame:
        """The frame ``begin`` would lay out for ``rect`` at that scale,
        for a view that handles events between paints."""
        var dims = grid_dims(rect, scale_x, scale_y)
        return GridFrame(
            slot, rect,
            Rect(rect.a.x, rect.a.y, rect.a.x + dims[0], rect.a.y + dims[1]),
            scale_x, scale_y,
        )

    def scaled(self) -> Bool:
        return self.scale_x != SCALE_ONE or self.scale_y != SCALE_ONE

    def begin(mut self, canvas: Canvas, rect: Rect, bg: Attr) -> Canvas:
        """Lay out the grid for ``rect`` and return its canvas, in this
        frame's font slot and cleared to ``bg``; hand it to ``end``."""
        var dims = canvas.sub_grid_size(self.slot, rect)
        var scale = canvas.scale_of(self.slot)
        self.rect = rect
        self.grid = Rect(rect.a.x, rect.a.y, rect.a.x + dims[0], rect.a.y + dims[1])
        self.scale_x = scale[0]
        self.scale_y = scale[1]
        # Built already cleared to ``bg`` in the slot's font (the plain
        # constructor and then ``clear`` wrote every cell twice).
        return Canvas(
            width=dims[0], height=dims[1],
            cells=List[Cell](
                length=max(0, dims[0] * dims[1]),
                fill=Cell(String(" "), bg, 1, self.slot),
            ),
            font=self.slot,
            area_scale=List[Int](length=2 * FONT_SLOTS, fill=SCALE_ONE),
            sub_grids=List[SubGrid](),
            origin=rect.a,
            host_draws_chrome=canvas.host_draws_chrome,
            host_items=List[HostItem](),
            host_draws_images=canvas.host_draws_images,
            scroll_bar_cells=canvas.scroll_bar_cells,
            caret_on=canvas.caret_on,
            misplaced_chrome=0,
        )

    def end(self, mut canvas: Canvas, var grid: Canvas):
        canvas.place_sub_grid(self.slot, self.rect, grid^)

    def contains(self, event: Event) -> Bool:
        """Whether ``event`` (in screen cells) is over the region."""
        return self.rect.contains(event.pos)

    def map(self, event: Event) -> Event:
        """``event`` with ``pos`` in the grid's coordinates, from its fine
        position; unchanged at the screen's cell size."""
        if self.scale_x == SCALE_ONE and self.scale_y == SCALE_ONE:
            return event
        if self.rect.is_empty():
            return event
        var fine_pos = event.fine_pos()
        var e = event
        e.pos = Point(
            self.rect.a.x + floor_div(fine_pos.x - self.rect.a.x * 1000, self.scale_x),
            self.rect.a.y + floor_div(fine_pos.y - self.rect.a.y * 1000, self.scale_y),
        )
        return e


    def to_screen(self, point: Point) -> Point:
        """The screen cell under the middle of grid cell ``point``: where a
        popup anchored at something painted in the grid goes."""
        if not self.scaled():
            return point
        return Point(
            self.rect.a.x + floor_div(
                (2 * (point.x - self.rect.a.x) + 1) * self.scale_x, 2 * SCALE_ONE,
            ),
            self.rect.a.y + floor_div(
                (2 * (point.y - self.rect.a.y) + 1) * self.scale_y, 2 * SCALE_ONE,
            ),
        )


def floor_div(a: Int, b: Int) -> Int:
    """``a / b`` rounded down, for ``b > 0`` (a drag past the region's
    top-left gives a negative ``a``)."""
    var d = max(1, b)
    if a >= 0:
        return a // d
    return -((-a + d - 1) // d)
