"""Clip-aware drawing wrapper for ``Canvas``.

Every widget in the toolkit takes a ``mut Canvas`` and a ``Rect``
describing its area. Without help, each one has to remember to pass
``max_x`` to ``put_text``, intersect rects before ``fill``, and
range-check before ``set`` — and forgetting any of those leaks pixels
into the next widget's space. ``Painter`` packages a clip rect with
clip-correct versions of those primitives so widgets can ignore the
boundary entirely: writes outside the clip are silently dropped, text
that runs past the right edge stops there, and a multi-byte glyph
straddling the boundary doesn't corrupt the cell on the far side.

Pass ``Painter(rect)`` alongside the canvas to widget paint methods.
For nested layouts (frame → interior → row) chain ``sub(inner_rect)`` —
the result clips to the intersection, so a sub-painter can never
escape its parent.

The struct is value-typed and cheap to copy (just a ``Rect``); the
canvas reference flows through method args rather than being captured,
which keeps Painter free of lifetime annotations.
"""

from .canvas import Canvas, TAB_WIDTH, paint_drop_shadow
from .cell import Cell
from .colors import Attr, BLACK, LIGHT_GRAY
from .geometry import Point, Rect
from .string_utils import char_width, codepoint_at, utf8_codepoint_size


struct Painter(Copyable, Movable):
    """A clip rect bound to a Canvas. All drawing is intersected with
    the clip; widgets pass a Painter and forget about boundaries."""
    var clip: Rect

    def __init__(out self, clip: Rect):
        self.clip = clip

    def put_text(
        self,
        mut canvas: Canvas,
        point: Point,
        text: String,
        attr: Attr,
    ) -> Int:
        """Paint ``text`` at ``point``, clipped to ``self.clip`` on all four
        sides. Returns the number of cells advanced inside the clip
        (zero when the row is outside the clip vertically).

        When the start point is left of the clip, leading codepoints
        are walked forward (advancing the canvas's cell counter — tabs
        expand to ``TAB_WIDTH``-aligned spaces, narrow codepoints to
        one cell each) until ``x`` reaches the clip's left edge. The
        right edge is delegated to ``Canvas.put_text``'s ``max_x`` arg,
        which already stops mid-string without splitting a UTF-8
        sequence.
        """
        if point.y < self.clip.a.y or point.y >= self.clip.b.y:
            return 0
        if point.x >= self.clip.b.x:
            return 0
        var bytes = text.as_bytes()
        var length = len(bytes)
        var offset = 0
        var x = point.x
        while x < self.clip.a.x and offset < length:
            var b = Int(bytes[offset])
            if b == 0x09:
                # Tab expands to spaces aligned to a tab stop measured from
                # the paint origin ``point.x`` (not the physical screen edge),
                # so advance ``x`` by however many cells the tab occupies
                # before the clip's left edge — same width / alignment
                # ``Canvas.put_text`` will emit on the far side of the clip.
                x += TAB_WIDTH - ((x - point.x) % TAB_WIDTH)
                offset += 1
            else:
                # Emoji advance two cells, matching ``Canvas.put_text``.
                x += char_width(codepoint_at(text, offset)[0])
                offset += utf8_codepoint_size(b)
        if offset >= length:
            return 0
        # ``tab_base = p.x`` so tabs align to this string's own left edge —
        # editor content sits right of the gutter, and a leading tab there
        # must still expand to a full ``TAB_WIDTH`` to match the cursor's
        # line-relative column model.
        if offset == 0:
            return canvas.put_text(point, text, attr, self.clip.b.x, point.x)
        var sub = String(StringSpan(unsafe_from_utf8=bytes[offset:]))
        return canvas.put_text(Point(x, point.y), sub, attr, self.clip.b.x, point.x)

    def fill(
        self,
        mut canvas: Canvas,
        rect: Rect,
        glyph: String,
        attr: Attr,
    ):
        """Fill the intersection of ``rect`` and ``self.clip``. A rect
        entirely outside the clip is a no-op."""
        var c = rect.intersect(self.clip)
        if c.is_empty():
            return
        canvas.fill(c, glyph, attr)

    def set(
        self,
        mut canvas: Canvas,
        x: Int, y: Int,
        var cell: Cell,
    ):
        if x < self.clip.a.x or x >= self.clip.b.x \
                or y < self.clip.a.y or y >= self.clip.b.y:
            return
        canvas.set(x, y, cell^)

    def set_attr(
        self, mut canvas: Canvas, x: Int, y: Int, attr: Attr,
    ):
        if x < self.clip.a.x or x >= self.clip.b.x \
                or y < self.clip.a.y or y >= self.clip.b.y:
            return
        canvas.set_attr(x, y, attr)

    def draw_box(
        self,
        mut canvas: Canvas,
        rect: Rect,
        attr: Attr,
        double_line: Bool = False,
    ):
        """Draw a box around ``rect``; sides crossing the clip are
        partially drawn, sides fully outside are skipped."""
        if rect.width() < 2 or rect.height() < 2:
            return
        var top_left: String
        var top_right: String
        var bottom_left: String
        var bottom_right: String
        var horizontal: String
        var vt: String
        if double_line:
            top_left = String("╔"); top_right = String("╗")
            bottom_left = String("╚"); bottom_right = String("╝")
            horizontal = String("═"); vt = String("║")
        else:
            top_left = String("┌"); top_right = String("┐")
            bottom_left = String("└"); bottom_right = String("┘")
            horizontal = String("─"); vt = String("│")
        var x0 = rect.a.x
        var y0 = rect.a.y
        var x1 = rect.b.x - 1
        var y1 = rect.b.y - 1
        for x in range(x0 + 1, x1):
            self.set(canvas, x, y0, Cell(horizontal, attr, 1))
            self.set(canvas, x, y1, Cell(horizontal, attr, 1))
        for y in range(y0 + 1, y1):
            self.set(canvas, x0, y, Cell(vt, attr, 1))
            self.set(canvas, x1, y, Cell(vt, attr, 1))
        self.set(canvas, x0, y0, Cell(top_left, attr, 1))
        self.set(canvas, x1, y0, Cell(top_right, attr, 1))
        self.set(canvas, x0, y1, Cell(bottom_left, attr, 1))
        self.set(canvas, x1, y1, Cell(bottom_right, attr, 1))

    def sub(self, rect: Rect) -> Self:
        """A Painter restricted to the intersection of ``rect`` and the
        current clip. Useful when a parent passes a wider painter and
        the child wants to constrain itself to a sub-area."""
        return Self(rect.intersect(self.clip))


def paint_tooltip_popup(
    mut canvas: Canvas, rect: Rect, text: String, shadow: Bool = True,
):
    """Paint a tooltip popup at ``rect``: drop shadow, a filled box with a
    border, and ``text`` wrapped into the interior. The standard chrome
    shared by the status-bar message tooltip and the editor's hover and
    minimap popups; callers own anchor and size computation (via
    ``popup_size_for_text``). ``shadow=False`` when the host draws the
    shadow itself (the macOS app's translucent layer)."""
    var attr = Attr(BLACK, LIGHT_GRAY)
    if shadow:
        paint_drop_shadow(canvas, rect)
    var painter = Painter(rect)
    painter.fill(canvas, rect, String(" "), attr)
    painter.draw_box(canvas, rect, attr, False)
    var inner = Rect(rect.a.x + 2, rect.a.y + 1, rect.b.x - 2, rect.b.y - 1)
    if inner.width() > 0 and inner.height() > 0:
        _ = canvas.put_wrapped_text(inner, text, attr)
