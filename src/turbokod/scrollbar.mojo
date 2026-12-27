"""Reusable scrollbar primitive.

Anything that paints scrollable content into a fixed rect can drop a
``VScrollbar`` (vertical) or ``HScrollbar`` (horizontal) into its paint
path and get the same look + behavior as the editor windows: ▲▼ end
arrows, █ thumb, ░ rail, click-on-arrow / click-on-rail / drag-thumb
hit-testing, and "centered jump" when the user clicks above or below
the thumb.

The struct is value-typed and cheap — caller constructs one each
paint with the current ``total`` / ``visible`` / ``scroll`` numbers,
calls ``paint`` once, and reuses the same value for hit-testing on
the next mouse event. No persistent state lives in the scrollbar
itself; the owning view stores ``scroll`` (and a drag-offset, when
the user is dragging the thumb).

Hit codes returned by ``hit``:

* ``0`` — none (click is off the scrollbar entirely).
* ``1`` — leading arrow (▲ for V, ◄ for H). Caller scrolls by -1.
* ``2`` — page-up zone (above the thumb). Caller calls
  ``track_jump(rel)`` to center the target row in view.
* ``3`` — on thumb. Caller starts a drag using the returned ``rel``
  as the drag-anchor offset, and on each motion event calls
  ``drag_to(mouse_pos, drag_offset)`` to compute the new ``scroll``.
* ``4`` — page-down zone (below the thumb). Same as ``2`` but below.
* ``5`` — trailing arrow (▼ for V, ► for H). Caller scrolls by +1.

For a scrollable area, use ``ScrollBarArea`` rather than the bare
``VScrollbar``: it keeps the bar it last painted plus the thumb drag, so
a view gets the bar, its hit-testing and the drag from two calls —
``paint`` after the content and ``handle_mouse`` before the view's own
mouse handling. ``ListBox`` has one built in, so every framework list
scrolls with a bar for free.

Geometry conventions: ``top``/``bottom`` (V) and ``left``/``right``
(H) are *inclusive* — the arrow glyphs sit on those exact cells and
the track fills the cells in between.
"""

from .canvas import Canvas, HOST_HSCROLL, HOST_VSCROLL, HostItem, SCALE_ONE
from .cell import Cell
from .colors import Attr
from .events import Event, EVENT_MOUSE, MOUSE_BUTTON_LEFT
from .geometry import Point, Rect
from .painter import Painter


@fieldwise_init
struct ScrollbarMetrics(ImplicitlyCopyable, Movable):
    """Geometry of a scrollbar at a given (total, visible, scroll).

    ``present=False`` means the bar is hidden — content fits, or the
    physical bar is too short to draw arrows + at least one track
    cell. Callers should early-out without painting or hit-testing
    when this is False.
    """
    var present: Bool
    var track_size: Int
    """Number of track cells between the arrows (exclusive)."""
    var knob_off: Int
    """Track-relative offset of the thumb's leading cell."""
    var knob_size: Int
    """Number of cells the thumb occupies."""
    var max_scroll: Int
    """Maximum value of ``scroll`` (i.e. ``total - visible``)."""


def _metrics(
    bar_size: Int, total: Int, visible: Int, scroll: Int,
) -> ScrollbarMetrics:
    """Pure-math scrollbar geometry.

    ``bar_size`` is the physical size of the bar (arrows + track).
    Returns ``present=False`` unless ``bar_size >= 3`` AND content
    overflows the view.
    """
    if bar_size < 3:
        return ScrollbarMetrics(False, 0, 0, 0, 0)
    var v = visible
    if v < 1:
        v = 1
    if total <= v:
        return ScrollbarMetrics(False, 0, 0, 0, 0)
    var track_size = bar_size - 2
    var max_scroll = total - v
    var knob_size = (track_size * v) // total
    if knob_size < 1:
        knob_size = 1
    if knob_size > track_size:
        knob_size = track_size
    var denom = track_size - knob_size
    var knob_off = 0
    if denom > 0 and max_scroll > 0:
        var s = scroll
        if s < 0:
            s = 0
        if s > max_scroll:
            s = max_scroll
        knob_off = (s * denom) // max_scroll
    if knob_off < 0:
        knob_off = 0
    if knob_off > denom:
        knob_off = denom
    return ScrollbarMetrics(True, track_size, knob_off, knob_size, max_scroll)


def _hit_axis(
    pos: Int, axis_start: Int, axis_end: Int, metrics: ScrollbarMetrics,
) -> Tuple[Int, Int]:
    """Map a 1D position along the scrollbar axis to ``(part, rel)``.
    See module docstring for ``part`` codes."""
    if not metrics.present:
        return (0, 0)
    if pos < axis_start or pos > axis_end:
        return (0, 0)
    if pos == axis_start:
        return (1, 0)
    if pos == axis_end:
        return (5, 0)
    var rel = pos - (axis_start + 1)
    if rel < 0 or rel >= metrics.track_size:
        return (0, 0)
    if rel < metrics.knob_off:
        return (2, rel)
    if rel >= metrics.knob_off + metrics.knob_size:
        return (4, rel)
    return (3, rel - metrics.knob_off)


def _drag_to_axis(
    pos: Int, axis_start: Int, drag_offset: Int, metrics: ScrollbarMetrics,
) -> Int:
    """New ``scroll`` value when the user drags the thumb so its
    leading cell sits at ``pos - drag_offset``."""
    if not metrics.present:
        return 0
    var denom = metrics.track_size - metrics.knob_size
    if metrics.max_scroll == 0 or denom <= 0:
        return 0
    var track_start = axis_start + 1
    var target = pos - track_start - drag_offset
    if target < 0:
        target = 0
    if target > denom:
        target = denom
    var ns = (target * metrics.max_scroll + denom // 2) // denom
    if ns < 0:
        ns = 0
    if ns > metrics.max_scroll:
        ns = metrics.max_scroll
    return ns


def _track_jump_axis(
    track_pos: Int, visible: Int, metrics: ScrollbarMetrics,
) -> Int:
    """New ``scroll`` value for a click in the page-up/page-down zone
    that centers the target row inside the visible area."""
    if not metrics.present:
        return 0
    var v = visible
    if v < 1:
        v = 1
    var total = metrics.max_scroll + v
    var rel = track_pos
    if rel < 0:
        rel = 0
    if rel >= metrics.track_size:
        rel = metrics.track_size - 1
    var target_row = (rel * total) // metrics.track_size
    var ns = target_row - (v // 2)
    if ns < 0:
        ns = 0
    if ns > metrics.max_scroll:
        ns = metrics.max_scroll
    return ns


struct VScrollbar(ImplicitlyCopyable, Movable):
    """Vertical scrollbar at column ``x`` from row ``top`` to ``bottom``
    (both inclusive). ``total`` is the total number of scrollable rows,
    ``visible`` is the number of rows visible in the view at once, and
    ``scroll`` is the index of the first visible row. ``cells`` columns
    thick from ``x`` (``Canvas.scroll_bar_cells``: 2 in the Mac OS 9 look).
    """
    var x: Int
    var top: Int
    var bottom: Int
    var total: Int
    var visible: Int
    var scroll: Int
    var cells: Int

    def __init__(
        out self, x: Int, top: Int, bottom: Int, total: Int, visible: Int,
        scroll: Int, cells: Int = 1,
    ):
        self.x = x
        self.top = top
        self.bottom = bottom
        self.total = total
        self.visible = visible
        self.scroll = scroll
        self.cells = max(1, cells)

    def metrics(self) -> ScrollbarMetrics:
        return _metrics(
            self.bottom - self.top + 1, self.total, self.visible, self.scroll,
        )

    def paint(self, mut canvas: Canvas, painter: Painter, attr: Attr):
        """The bar in cells — or, when the host draws framework chrome
        (``canvas.host_draws_chrome``: the macOS-style and Mac OS 9 looks), a
        ``HOST_VSCROLL`` item over blank cells, which keep the mouse, so
        ``hit`` / ``drag_to`` answer as in every other look. In the UI's
        font (``Canvas.begin_chrome``)."""
        var font = canvas.begin_chrome()
        self._paint(canvas, painter, attr)
        canvas.font = font

    def _paint(self, mut canvas: Canvas, painter: Painter, attr: Attr):
        var metrics = self.metrics()
        if not metrics.present:
            return
        var bar = Rect(self.x, self.top, self.x + self.cells, self.bottom + 1)
        if canvas.host_draws_chrome and _host_can_draw(canvas, painter, bar):
            _blank(canvas, bar, attr)
            var y0 = (self.top - canvas.origin.y + 1 + metrics.knob_off) * SCALE_ONE
            canvas.add_host_item(HostItem(
                HOST_VSCROLL,
                (self.x - canvas.origin.x) * SCALE_ONE,
                (self.top - canvas.origin.y) * SCALE_ONE,
                bar.width() * SCALE_ONE, bar.height() * SCALE_ONE, False, False,
                y0, y0 + metrics.knob_size * SCALE_ONE, attr, 0, String(""),
            ))
            return
        for c in range(self.cells):
            var x = self.x + c
            painter.set(canvas, x, self.top, Cell(String("▲"), attr, 1))
            painter.set(canvas, x, self.bottom, Cell(String("▼"), attr, 1))
            var track_y0 = self.top + 1
            for track_offset in range(metrics.track_size):
                var ch: String
                if metrics.knob_off <= track_offset and track_offset < metrics.knob_off + metrics.knob_size:
                    ch = String("█")
                else:
                    ch = String("░")
                painter.set(canvas, x, track_y0 + track_offset, Cell(ch, attr, 1))

    def hit(self, point: Point) -> Tuple[Int, Int]:
        if point.x < self.x or point.x >= self.x + self.cells:
            return (0, 0)
        return _hit_axis(point.y, self.top, self.bottom, self.metrics())

    def drag_to(self, mouse_y: Int, drag_offset: Int) -> Int:
        return _drag_to_axis(mouse_y, self.top, drag_offset, self.metrics())

    def track_jump(self, track_pos: Int) -> Int:
        return _track_jump_axis(track_pos, self.visible, self.metrics())


struct HScrollbar(ImplicitlyCopyable, Movable):
    """Horizontal scrollbar at row ``y`` from column ``left`` to
    ``right`` (both inclusive). Same axis convention as ``VScrollbar``,
    rotated 90°; ``cells`` rows thick from ``y``."""
    var y: Int
    var left: Int
    var right: Int
    var total: Int
    var visible: Int
    var scroll: Int
    var cells: Int

    def __init__(
        out self, y: Int, left: Int, right: Int, total: Int, visible: Int,
        scroll: Int, cells: Int = 1,
    ):
        self.y = y
        self.left = left
        self.right = right
        self.total = total
        self.visible = visible
        self.scroll = scroll
        self.cells = max(1, cells)

    def metrics(self) -> ScrollbarMetrics:
        return _metrics(
            self.right - self.left + 1, self.total, self.visible, self.scroll,
        )

    def paint(self, mut canvas: Canvas, painter: Painter, attr: Attr):
        """The bar in cells, or a ``HOST_HSCROLL`` item (see
        ``VScrollbar.paint``)."""
        var font = canvas.begin_chrome()
        self._paint(canvas, painter, attr)
        canvas.font = font

    def _paint(self, mut canvas: Canvas, painter: Painter, attr: Attr):
        var metrics = self.metrics()
        if not metrics.present:
            return
        var bar = Rect(self.left, self.y, self.right + 1, self.y + self.cells)
        if canvas.host_draws_chrome and _host_can_draw(canvas, painter, bar):
            _blank(canvas, bar, attr)
            var x0 = (self.left - canvas.origin.x + 1 + metrics.knob_off) * SCALE_ONE
            canvas.add_host_item(HostItem(
                HOST_HSCROLL,
                (self.left - canvas.origin.x) * SCALE_ONE,
                (self.y - canvas.origin.y) * SCALE_ONE,
                bar.width() * SCALE_ONE, bar.height() * SCALE_ONE, True, False,
                x0, x0 + metrics.knob_size * SCALE_ONE, attr, 0, String(""),
            ))
            return
        for c in range(self.cells):
            var y = self.y + c
            painter.set(canvas, self.left, y, Cell(String("◄"), attr, 1))
            painter.set(canvas, self.right, y, Cell(String("►"), attr, 1))
            var track_x0 = self.left + 1
            for track_offset in range(metrics.track_size):
                var ch: String
                if metrics.knob_off <= track_offset and track_offset < metrics.knob_off + metrics.knob_size:
                    ch = String("█")
                else:
                    ch = String("░")
                painter.set(canvas, track_x0 + track_offset, y, Cell(ch, attr, 1))

    def hit(self, point: Point) -> Tuple[Int, Int]:
        if point.y < self.y or point.y >= self.y + self.cells:
            return (0, 0)
        return _hit_axis(point.x, self.left, self.right, self.metrics())

    def drag_to(self, mouse_x: Int, drag_offset: Int) -> Int:
        return _drag_to_axis(mouse_x, self.left, drag_offset, self.metrics())

    def track_jump(self, track_pos: Int) -> Int:
        return _track_jump_axis(track_pos, self.visible, self.metrics())


def _host_can_draw(canvas: Canvas, painter: Painter, bar: Rect) -> Bool:
    """A host-drawn bar has to be whole: one the clip or the canvas cuts
    into (an overlapping window, the screen's edge) stays in cells."""
    var shown = bar.intersect(painter.clip).intersect(canvas.bounds())
    return shown.width() == bar.width() and shown.height() == bar.height()


def _blank(mut canvas: Canvas, bar: Rect, attr: Attr):
    for y in range(bar.a.y, bar.b.y):
        for x in range(bar.a.x, bar.b.x):
            canvas.set(x, y, Cell(String(" "), attr, 1))


struct ScrollBarArea(Copyable, Movable):
    """The vertical scroll bar of one scrollable area, owned by the view
    that scrolls. ``paint`` draws it down the area's right column when
    the content overflows (nothing otherwise) and remembers it;
    ``handle_mouse`` turns a press on an arrow, the track or the thumb,
    and the drag that follows, into the area's new scroll offset."""
    var bar: VScrollbar
    """The bar as last painted; ``metrics().present`` is False when it
    wasn't drawn."""
    var dragging: Bool
    var drag_offset: Int

    def __init__(out self):
        self.bar = VScrollbar(0, 0, -1, 0, 0, 0)
        self.dragging = False
        self.drag_offset = 0

    @staticmethod
    def overflows(area: Rect, total: Int) -> Bool:
        """Whether ``paint`` will draw a bar over ``area`` — so the view
        can lay its rows out ``canvas.scroll_bar_cells`` columns narrower."""
        return area.height() >= 3 and total > area.height()

    def paint(
        mut self, mut canvas: Canvas, area: Rect, total: Int, scroll: Int,
        attr: Attr,
    ):
        """Draw the bar down ``area``'s right edge (rows top to bottom) if
        ``total`` rows don't fit its height — ``canvas.scroll_bar_cells``
        columns of it. Paint it after the content: it takes them over."""
        if area.width() < 1 or area.height() < 1:
            self.bar = VScrollbar(0, 0, -1, 0, 0, 0)
            return
        var cells = min(canvas.scroll_bar_cells, area.width())
        self.bar = VScrollbar(
            area.b.x - cells, area.a.y, area.b.y - 1, total, area.height(),
            scroll, cells,
        )
        self.bar.paint(canvas, Painter(area), attr)

    def hide(mut self):
        """The area isn't on screen: no bar to hit."""
        self.bar = VScrollbar(0, 0, -1, 0, 0, 0)
        self.dragging = False

    def handle_mouse(mut self, event: Event) -> Int:
        """The scroll offset ``event`` asks for, or -1 when it isn't the
        bar's. A press on an arrow scrolls a row, one on the track pages
        (centering the clicked spot), one on the thumb starts a drag
        that takes every event up to the release."""
        var s = self._answer(event)
        if s >= 0:
            # Until the next paint, the bar is where it just sent the
            # view: a release (or a second click) answers from there.
            self.bar.scroll = s
        return s

    def _answer(mut self, event: Event) -> Int:
        if event.kind != EVENT_MOUSE:
            return -1
        if self.dragging:
            if not event.pressed:
                self.dragging = False
            elif event.motion:
                return self.bar.drag_to(event.pos.y, self.drag_offset)
            return self.bar.scroll
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed \
                or event.motion:
            return -1
        var hit = self.bar.hit(event.pos)
        var m = self.bar.metrics()
        if hit[0] == 0:
            return -1
        if hit[0] == 1:
            return max(0, self.bar.scroll - 1)
        if hit[0] == 5:
            return min(m.max_scroll, self.bar.scroll + 1)
        if hit[0] == 3:
            self.dragging = True
            self.drag_offset = hit[1]
            return self.bar.scroll
        return self.bar.track_jump(hit[1])
