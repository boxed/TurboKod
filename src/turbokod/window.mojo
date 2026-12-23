"""Window: a managed sub-window with TV-style chrome (close, resize, move).

A ``Window`` is a value-typed widget: title, rect, and a list of content lines.
A ``WindowManager`` owns a stack of them and handles the tedious bits — z-order,
focus, click-to-front, drag-by-title-bar, resize-by-border, close-by-button — so
the application code only has to construct them and react to higher-level events.

Visual style is hard-coded to classic Turbo Vision: white border on blue, yellow
content text, ``[■]`` close in the top-left, window number in the top-right.
"""

from std.collections.list import List

from .canvas import Canvas, SCALE_ONE, paint_drop_shadow
from .painter import Painter
from .cell import Cell, FONT_CODE
from .colors import (
    Attr, BG_TRUECOLOR, BLACK, BORDER_FOCUS, DARK_GRAY, EDITOR_BG, EDITOR_FG,
    FG_TRUECOLOR, GREEN, LIGHT_GRAY, LIGHT_YELLOW, PANE_BG, PANE_FG, WHITE,
    YELLOW, blend_rgb,
)
from .editor import EXT_CHANGE_CONFLICT, Editor
from .events import (
    Event, EVENT_MOUSE, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE,
    MOUSE_BUTTON_RIGHT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .file_io import basename, parent_path
from .geometry import Point, Rect
from .grid_frame import GridFrame
from .scrollbar import HScrollbar, VScrollbar
from .string_utils import display_columns, tail_to_columns


comptime MIN_WINDOW_W: Int = 10
comptime MIN_WINDOW_H: Int = 2
# MIN_WINDOW_W = 3 (close button [■]) + 5 (single-digit indicator =[▲])
# + 2 borders, so both chrome buttons always fit in a min-width window.
# Two-digit window numbers drop the maximize indicator down to the bare
# number — the dynamic checks in ``Window.paint`` already handle that.
# MIN_WINDOW_H = 2 is the smallest height that can render top + bottom
# borders simultaneously; the interior is empty at that height.


def _grow_to_min(rect: Rect) -> Rect:
    """Extend ``rect`` toward bottom-right so it is at least
    ``MIN_WINDOW_W`` wide and ``MIN_WINDOW_H`` tall. Used at construction
    time, before there's a workspace to clamp against."""
    var right = rect.b.x
    var by = rect.b.y
    if right - rect.a.x < MIN_WINDOW_W:
        right = rect.a.x + MIN_WINDOW_W
    if by - rect.a.y < MIN_WINDOW_H:
        by = rect.a.y + MIN_WINDOW_H
    return Rect(rect.a.x, rect.a.y, right, by)


def _fit_min_in_workspace(rect: Rect, workspace: Rect) -> Rect:
    """Return ``rect`` grown to at least ``MIN_WINDOW_W`` x ``MIN_WINDOW_H``,
    extending toward bottom-right; if that would push past
    ``workspace``, pull the top-left back the rest of the way.
    When ``workspace`` itself is smaller than the minimum along an
    axis, the result is clamped to ``workspace`` along that axis —
    a 5-column terminal can't host a 10-column window, so the
    invariant degrades gracefully rather than crashing."""
    var ax = rect.a.x
    var ay = rect.a.y
    var right = rect.b.x
    var by = rect.b.y
    if right - ax < MIN_WINDOW_W:
        right = ax + MIN_WINDOW_W
        if right > workspace.b.x:
            right = workspace.b.x
            ax = right - MIN_WINDOW_W
            if ax < workspace.a.x:
                ax = workspace.a.x
    if by - ay < MIN_WINDOW_H:
        by = ay + MIN_WINDOW_H
        if by > workspace.b.y:
            by = workspace.b.y
            ay = by - MIN_WINDOW_H
            if ay < workspace.a.y:
                ay = workspace.a.y
    return Rect(ax, ay, right, by)


def _scale_coord(c: Int, old_origin: Int, old_size: Int, new_origin: Int, new_size: Int) -> Int:
    """Map ``c`` from ``[old_origin, old_origin + old_size]`` to
    ``[new_origin, new_origin + new_size]`` with round-half-up. Two
    inputs at the same value map to the same output, which is what
    keeps adjacent-window seams seamless after a workspace rescale."""
    var offset = c - old_origin
    var scaled: Int
    if offset >= 0:
        scaled = (offset * new_size + old_size // 2) // old_size
    else:
        # Negative offsets (windows positioned outside the old workspace)
        # are vanishingly rare but possible during edge transitions —
        # mirror the round-half-up rule symmetrically around zero so the
        # mapping stays monotonic.
        scaled = -((-offset * new_size + old_size // 2) // old_size)
    return new_origin + scaled


def _scale_rect(rect: Rect, old_ws: Rect, new_ws: Rect) -> Rect:
    """Apply ``_scale_coord`` to all four edges of ``rect``, then clamp
    inside ``new_ws`` and guarantee at least one cell along each axis
    so the result is always a non-empty rect."""
    var old_w = old_ws.width()
    var old_h = old_ws.height()
    var new_w = new_ws.width()
    var new_h = new_ws.height()
    var ax = _scale_coord(rect.a.x, old_ws.a.x, old_w, new_ws.a.x, new_w)
    var right = _scale_coord(rect.b.x, old_ws.a.x, old_w, new_ws.a.x, new_w)
    var ay = _scale_coord(rect.a.y, old_ws.a.y, old_h, new_ws.a.y, new_h)
    var by = _scale_coord(rect.b.y, old_ws.a.y, old_h, new_ws.a.y, new_h)
    if ax < new_ws.a.x: ax = new_ws.a.x
    if ay < new_ws.a.y: ay = new_ws.a.y
    if right > new_ws.b.x: right = new_ws.b.x
    if by > new_ws.b.y: by = new_ws.b.y
    if right <= ax: right = ax + 1
    if by <= ay: by = ay + 1
    if right > new_ws.b.x:
        right = new_ws.b.x
        if ax >= right: ax = right - 1
        if ax < new_ws.a.x: ax = new_ws.a.x
    if by > new_ws.b.y:
        by = new_ws.b.y
        if ay >= by: ay = by - 1
        if ay < new_ws.a.y: ay = new_ws.a.y
    return _fit_min_in_workspace(Rect(ax, ay, right, by), new_ws)


def paint_close_button(mut canvas: Canvas, top_left: Point, border: Attr):
    """Draw the ``[■]`` close-button decoration at a frame's top-LEFT
    corner. ``top_left`` is the frame's top-left cell — the bracket
    starts one column in. ``border`` is the frame's existing border
    attr; the brackets reuse it so they blend into the title bar,
    and the green ■ glyph reuses ``border.bg`` so the same helper
    works on any frame color (blue editor windows, light-gray
    dialogs, …) without the caller having to thread a separate
    glyph attr through.

    Framework feature: dialogs as well as windows pull this in so
    the close affordance lives in the same place everywhere.
    """
    var glyph_attr = Attr(GREEN, border.bg, border.style)
    canvas.set(
        top_left.x + 1, top_left.y, Cell(String("["), border, 1),
    )
    canvas.set(
        top_left.x + 2, top_left.y, Cell(String("■"), glyph_attr, 1),
    )
    canvas.set(
        top_left.x + 3, top_left.y, Cell(String("]"), border, 1),
    )


def paint_modal_frame(mut canvas: Canvas, rect: Rect, attr: Attr) -> Painter:
    """Standard modal/dialog chrome: a drop shadow, a filled bordered box,
    and the top-left close button. Returns the Painter bound to ``rect`` so
    the caller can layer its title / body / list on top. Shared by the
    prompt, the confirm and message-request dialogs, the color picker and
    the declarative dialogs' grid projection (``ui_grid``)."""
    paint_drop_shadow(canvas, rect)
    var painter = Painter(rect)
    painter.fill(canvas, rect, String(" "), attr)
    painter.draw_box(canvas, rect, attr, False)
    paint_close_button(canvas, Point(rect.a.x, rect.a.y), attr)
    return painter^


def hit_close_button(top_left: Point, point: Point) -> Bool:
    """Hit-test counterpart for ``paint_close_button``: True iff
    ``point`` lies on any of the three cells the button paints. Named
    ``hit_*`` rather than ``*_hit`` so the free function doesn't
    shadow ``Window.close_button_hit``, which keeps the method
    form for backwards compat with ``WindowManager``.
    """
    return point.y == top_left.y \
        and top_left.x + 1 <= point.x and point.x <= top_left.x + 3


def close_button_clicked(rect: Rect, event: Event) -> Bool:
    """True iff ``event`` is a real left-click (press, not motion) on the
    ``[■]`` close button at ``rect``'s top-left corner.

    Every modal dialog paints the close glyph at ``(rect.a.x, rect.a.y)``
    and then has to write the same press-and-not-motion + ``hit_close_button``
    guard before its button routing. This is that guard, once — a dialog
    just does ``if close_button_clicked(rect, event): self.close()``.
    """
    return event.kind == EVENT_MOUSE \
        and event.button == MOUSE_BUTTON_LEFT and event.pressed \
        and not event.motion \
        and hit_close_button(Point(rect.a.x, rect.a.y), event.pos)


def paint_window_title(
    mut canvas: Canvas, rect: Rect, title: String,
    title_attr: Attr, body_bg: Attr,
):
    """Paint a centered title on the top border row of ``rect``.

    Framework rule: a window's title shares the body's background
    color, so the label blends into the rest of the window instead
    of appearing as a separately-colored bar. The helper composes
    ``Attr(title_attr.fg, body_bg.bg, title_attr.style)`` — callers
    pass whatever foreground/style they want (focus tinting, brighter
    headline color, …) and the framework picks up the bg, so the
    rule can't drift even if a caller's ``title_attr`` carries a stale
    bg from copy-paste.
    """
    var enforced = Attr(title_attr.fg, body_bg.bg, title_attr.style)
    var title_len = display_columns(title)
    if rect.width() < title_len + 2:
        return
    var title_x = rect.a.x + (rect.width() - title_len) // 2
    _ = canvas.put_text(Point(title_x, rect.a.y), title, enforced)


def paint_window_title_at(
    mut canvas: Canvas, point: Point, title: String,
    title_attr: Attr, body_bg: Attr,
):
    """Paint a title at ``point`` instead of centered on a row.

    Same framework rule as ``paint_window_title``: the title's bg is
    forced to ``body_bg.bg``. For windows whose title isn't centered
    on the top edge (e.g. ``InstallRunner``'s left-aligned banner
    paired with a right-aligned spinner).
    """
    var enforced = Attr(title_attr.fg, body_bg.bg, title_attr.style)
    _ = canvas.put_text(point, title, enforced)


@fieldwise_init
struct TitleCommand(ImplicitlyCopyable, Movable):
    """One clickable label rendered on a panel/window's title row,
    after the title and a ``- `` separator.

    ``label`` is painted verbatim — wrap with ``[...]`` for a
    bracketed-button look, or include a leading glyph to mimic
    Turbo Vision's icon-buttons. ``id`` is the caller's discriminant;
    ``hit_title_command`` returns it so the click handler can
    dispatch. Empty ``id`` is reserved (means "no hit"), so callers
    must use a non-empty string for every real command.
    """
    var label: String
    var id: String


@fieldwise_init
struct TitleCommandHit(ImplicitlyCopyable, Movable):
    """Painted-rect record for one ``TitleCommand``. ``y`` is the
    title row, ``x_start`` is inclusive, ``x_end`` is exclusive.
    Returned in paint order from ``paint_title_commands``; commands
    that the helper had to truncate are dropped so a click on a
    half-painted label can't fire."""
    var id: String
    var y: Int
    var x_start: Int
    var x_end: Int


def paint_title_commands(
    mut canvas: Canvas, point: Point,
    commands: List[TitleCommand],
    sep_attr: Attr, cmd_attr: Attr, body_bg: Attr,
    max_x: Int,
) -> List[TitleCommandHit]:
    """Paint a ``- <cmd1> <cmd2>...`` strip starting at ``point``.

    Caller is responsible for painting the title itself; this helper
    only renders the leading ``- `` separator and the commands. The
    framework rule (mirroring ``paint_window_title``) is enforced
    here too: separator and command bg are clamped to ``body_bg.bg``
    so the strip blends into the title row regardless of the focus
    tint the caller passes in.

    A one-cell gap is inserted between consecutive commands. Labels
    that don't fully fit before ``max_x`` are skipped — the returned
    list contains only commands the user can see end-to-end, so a
    click never fires on a label whose hint half is off-screen.
    """
    var hits = List[TitleCommandHit]()
    if len(commands) == 0:
        return hits^
    var enforced_sep = Attr(sep_attr.fg, body_bg.bg, sep_attr.style)
    var enforced_cmd = Attr(cmd_attr.fg, body_bg.bg, cmd_attr.style)
    var x = point.x
    if x + 2 > max_x:
        return hits^
    _ = canvas.put_text(
        Point(x, point.y), String("- "), enforced_sep, max_x,
    )
    x += 2
    for command_index in range(len(commands)):
        var c = commands[command_index]
        var label_cells = display_columns(c.label)
        if x + label_cells > max_x:
            break
        var x0 = x
        var advanced = canvas.put_text(
            Point(x, point.y), c.label, enforced_cmd, max_x,
        )
        if advanced != label_cells:
            break
        x += advanced
        hits.append(TitleCommandHit(c.id, point.y, x0, x))
        if command_index < len(commands) - 1:
            if x + 1 > max_x:
                break
            x += 1
    return hits^


def hit_title_command(
    hits: List[TitleCommandHit], pos: Point,
) -> String:
    """Returns the ``id`` of the command at ``pos``, or empty string
    when ``pos`` falls on no command. Mirror of ``hit_close_button``
    — kept as a free function so callers don't need a struct method
    just to do the contains-check on a list of rects."""
    for ref hit in hits:
        if pos.y == hit.y \
                and pos.x >= hit.x_start \
                and pos.x < hit.x_end:
            return hit.id
    return String("")


# --- panel chrome (min/max/restore) ---------------------------------------
# A "panel" here is a docked widget with a title row that can collapse to
# a single header (MINIMIZED), expand to fill the workspace (MAXIMIZED),
# or sit at its caller-defined size (NORMAL). The state machine + button
# chrome live in window.mojo so every panel — debug pane, git viewer, any
# future docked widget — paints the same affordance in the same slot and
# dispatches clicks the same way.

comptime PANEL_STATE_NORMAL    = UInt8(0)
comptime PANEL_STATE_MINIMIZED = UInt8(1)
comptime PANEL_STATE_MAXIMIZED = UInt8(2)
comptime PANEL_STATE_NONE      = UInt8(255)

"""``PanelDock.yielded`` when the panel isn't yielding."""

# Which edge of the project window a tool panel docks to, or the floating
# panels' window. See docs/dock-edges.md.
comptime EDGE_BOTTOM = UInt8(0)
comptime EDGE_TOP    = UInt8(1)
comptime EDGE_LEFT   = UInt8(2)
comptime EDGE_RIGHT  = UInt8(3)
comptime EDGE_FLOAT  = UInt8(4)
comptime EDGE_COUNT  = 5


def edge_name(edge: UInt8) -> String:
    """The config spelling of ``edge``."""
    if edge == EDGE_TOP:
        return String("top")
    if edge == EDGE_LEFT:
        return String("left")
    if edge == EDGE_RIGHT:
        return String("right")
    if edge == EDGE_FLOAT:
        return String("float")
    return String("bottom")


def edge_title(edge: UInt8) -> String:
    """``edge`` as the user reads it (the docked edges; anything else is
    Bottom)."""
    if edge == EDGE_LEFT:
        return String("Left")
    if edge == EDGE_RIGHT:
        return String("Right")
    if edge == EDGE_TOP:
        return String("Top")
    return String("Bottom")

comptime DOCK_ORDER_DEFAULT = "left,right,top,bottom"
"""The edges' cut order (``config.dock_order``) until the user changes it:
side columns full height, the top region and the bottom stack between
them."""


def dock_order_edges(spec: String) -> List[UInt8]:
    """The four docked edges in the order ``spec`` (comma-separated edge
    names, first cuts first) ranks them. Unknown or repeated names are
    dropped, and edges it leaves out follow in the default order, so any
    string gives all four once."""
    var out = List[UInt8]()
    for part in spec.split(","):
        var name = String(part.strip())
        if name != "left" and name != "right" and name != "top" \
                and name != "bottom":
            continue
        var e = edge_from_name(name)
        var seen = False
        for x in out:
            if x == e:
                seen = True
        if not seen:
            out.append(e)
    for edge in [EDGE_LEFT, EDGE_RIGHT, EDGE_TOP, EDGE_BOTTOM]:
        var seen = False
        for x in out:
            if x == edge:
                seen = True
        if not seen:
            out.append(edge)
    return out^


comptime DOCK_PREVIEW_EDITOR = UInt8(255)
"""``dock_preview_regions``' tag for what's left: the editors."""


def dock_preview_regions(spec: String, area: Rect) -> List[Tuple[UInt8, Rect]]:
    """A miniature of the cut order ``spec``: with a panel on every edge,
    each edge's region of ``area`` (a quarter of its width or height) in
    the order they cut, then the editors' (``DOCK_PREVIEW_EDITOR``). What
    Settings' preview draws, in every projector."""
    var out = List[Tuple[UInt8, Rect]]()
    var r = area
    var side = max(1, area.width() // 4)
    var band = max(1, area.height() // 4)
    for e in dock_order_edges(spec):
        if e == EDGE_LEFT:
            var w = min(side, r.width())
            out.append((e, Rect(r.a.x, r.a.y, r.a.x + w, r.b.y)))
            r = Rect(r.a.x + w, r.a.y, r.b.x, r.b.y)
        elif e == EDGE_RIGHT:
            var w = min(side, r.width())
            out.append((e, Rect(r.b.x - w, r.a.y, r.b.x, r.b.y)))
            r = Rect(r.a.x, r.a.y, r.b.x - w, r.b.y)
        elif e == EDGE_TOP:
            var height = min(band, r.height())
            out.append((e, Rect(r.a.x, r.a.y, r.b.x, r.a.y + height)))
            r = Rect(r.a.x, r.a.y + height, r.b.x, r.b.y)
        else:
            var height = min(band, r.height())
            out.append((e, Rect(r.a.x, r.b.y - height, r.b.x, r.b.y)))
            r = Rect(r.a.x, r.a.y, r.b.x, r.b.y - height)
    out.append((DOCK_PREVIEW_EDITOR, r))
    return out^


def dock_order_spec(edges: List[UInt8]) -> String:
    """``dock_order_edges``' inverse."""
    var out = String("")
    for offset in range(len(edges)):
        if offset > 0:
            out += ","
        out += edge_name(edges[offset])
    return out^


def dock_edge_icon(edge: UInt8) -> String:
    """The SF Symbol a native menu shows beside docking to ``edge``: a
    window with that third filled in, or a window over a window for
    floating."""
    if edge == EDGE_LEFT:
        return String("rectangle.leftthird.inset.filled")
    if edge == EDGE_RIGHT:
        return String("rectangle.rightthird.inset.filled")
    if edge == EDGE_TOP:
        return String("rectangle.topthird.inset.filled")
    if edge == EDGE_FLOAT:
        return String("macwindow.on.rectangle")
    return String("rectangle.bottomthird.inset.filled")


comptime DOCK_AUTO_HIDE_ICON = "rectangle.compress.vertical"
"""The SF Symbol beside a native menu's Auto-hide item."""


def dock_spec(edge: UInt8, home: UInt8) -> String:
    """A panel's placement as the config spells it: the edge's name, or
    ``float:<home>`` for a floating one."""
    if edge == EDGE_FLOAT:
        return String("float:") + edge_name(home)
    return edge_name(edge)


def dock_spec_edge(spec: String) -> UInt8:
    """The edge a ``dock_spec`` names."""
    if spec.startswith("float"):
        return EDGE_FLOAT
    return edge_from_name(spec)


def dock_spec_home(spec: String) -> UInt8:
    """The docked edge a ``dock_spec`` falls back to."""
    if spec.startswith("float:"):
        var bytes = spec.as_bytes()
        var home = edge_from_name(String(StringSpan(
            unsafe_from_utf8=bytes[6:len(bytes)],
        )))
        return home
    if spec.startswith("float"):
        return EDGE_BOTTOM
    return edge_from_name(spec)


def edge_from_name(name: String) -> UInt8:
    """``edge_name``'s inverse; anything unknown is the bottom."""
    if name == "top":
        return EDGE_TOP
    if name == "left":
        return EDGE_LEFT
    if name == "right":
        return EDGE_RIGHT
    if name == "float":
        return EDGE_FLOAT
    return EDGE_BOTTOM


# How long the outline marking where a ping came from takes to fade out
# once the user switches to its window.
comptime ATTENTION_FLASH_MS = 1000


def paint_panel_button(
    mut canvas: Canvas, painter: Painter,
    top_left: Point, border: Attr, glyph: String,
):
    """Three-cell ``[<glyph>]`` chrome button painted in a panel's title
    row. Mirrors ``paint_close_button`` but with a caller-supplied glyph
    so the same helper renders min, max, and restore buttons. Routed
    through ``painter`` so a button drawn near the panel edge clips
    against the panel bounds rather than leaking onto a neighboring
    widget."""
    var glyph_attr = Attr(LIGHT_YELLOW, border.bg, border.style)
    painter.set(canvas, top_left.x, top_left.y, Cell(String("["), border, 1))
    painter.set(canvas, top_left.x + 1, top_left.y, Cell(glyph, glyph_attr, 1))
    painter.set(canvas, top_left.x + 2, top_left.y, Cell(String("]"), border, 1))


@fieldwise_init
struct PanelChromeHits(ImplicitlyCopyable, Movable):
    """Painted-rect record for the panel min/max/close chrome buttons.
    ``-1`` on any x means that button wasn't painted this frame (panel
    too narrow, caller asked for max-only, or close not enabled) —
    hit-tests against ``-1`` always miss. Callers store one of these
    per paint and consult it from ``handle_mouse``."""
    var top_y: Int
    var min_button_x: Int
    var max_button_x: Int
    var close_button_x: Int
    """X of the leading ``[`` cell of a window-style ``[■]`` close
    button painted at the top-LEFT of a docked panel. ``-1``
    when the panel doesn't render one — see ``PanelDock.
    close_button_id``."""

    def __init__(out self):
        self.top_y = -1
        self.min_button_x = -1
        self.max_button_x = -1
        self.close_button_x = -1

    def on_min(self, pos: Point) -> Bool:
        return self.min_button_x >= 0 \
            and pos.y == self.top_y \
            and pos.x >= self.min_button_x \
            and pos.x < self.min_button_x + 3

    def on_max(self, pos: Point) -> Bool:
        return self.max_button_x >= 0 \
            and pos.y == self.top_y \
            and pos.x >= self.max_button_x \
            and pos.x < self.max_button_x + 3

    def on_close(self, pos: Point) -> Bool:
        return self.close_button_x >= 0 \
            and pos.y == self.top_y \
            and pos.x >= self.close_button_x \
            and pos.x < self.close_button_x + 3

    def on_any(self, pos: Point) -> Bool:
        return self.on_min(pos) or self.on_max(pos) or self.on_close(pos)


def paint_panel_window_buttons(
    mut canvas: Canvas, painter: Painter,
    top_y: Int, panel: Rect,
    state: UInt8, border: Attr,
    trailing_reserve: Int = 0,
    show_minimize: Bool = True,
) -> PanelChromeHits:
    """Paint the standard min/max chrome buttons at the right of a
    panel's title row.

    Buttons are 3 cells each. Layout (from the right edge of ``panel``):
    ``[trailing_reserve cells][maximize button][minimize button]``. The
    ``trailing_reserve`` argument lets callers reserve space for a
    keyboard-shortcut hint (the debug pane uses ``2`` for `` 9``).

    Glyphs flip between the action and its reverse so the user always
    sees what the *next* click will do: ``▣`` maximize / ``□`` restore;
    ``▁`` minimize / ``□`` restore. When ``show_minimize`` is False the
    minimize button is omitted (panels that have no meaningful collapsed
    state — e.g. a modal that intercepts all input — still want the
    maximize/restore toggle).

    Returns a ``PanelChromeHits`` recording the painted x positions so
    the caller's ``handle_mouse`` can dispatch clicks. When the panel is
    too narrow to hold the buttons + reserve, returns an empty hit
    record (everything ``-1``) without painting."""
    var hits = PanelChromeHits()
    hits.top_y = top_y
    var pane_w = panel.b.x - panel.a.x
    var slots = 6 if show_minimize else 3
    if pane_w < slots + trailing_reserve:
        return hits^
    var max_x = panel.b.x - 3 - trailing_reserve
    hits.max_button_x = max_x
    var max_glyph: String
    if state == PANEL_STATE_MAXIMIZED:
        max_glyph = String("□")
    else:
        max_glyph = String("▣")
    paint_panel_button(canvas, painter, Point(max_x, top_y), border, max_glyph)
    if show_minimize:
        var min_x = max_x - 3
        hits.min_button_x = min_x
        var min_glyph: String
        if state == PANEL_STATE_MINIMIZED:
            min_glyph = String("□")
        else:
            min_glyph = String("▁")
        paint_panel_button(
            canvas, painter, Point(min_x, top_y), border, min_glyph,
        )
    return hits^


# --- docked panel ---------------------------------------------------------
# A "docked panel" is a single widget pinned to an edge of the workspace
# (the bottom, above the status / tab strip, by default). It owns:
#
#   * the min/max state machine (PANEL_STATE_*)
#   * a user-resizable preferred_height for NORMAL state
#   * a clickable command strip on the title row
#   * the min/max chrome buttons + a single-letter hotkey hint
#   * ESC walks the state ladder (max → normal → min)
#
# Both the debug pane and the docked terminal pane embed one of these to
# avoid duplicating chrome paint, the resize-drag handling, the chrome
# click dispatch, and the ESC ladder.

comptime DOCK_MIN_HEIGHT = 4
"""Smallest NORMAL-state height the user can drag down to — keeps the
title row, the status row, and at least two body rows on screen."""


struct PanelDock(Copyable, Movable):
    """Chrome state + state-machine for a docked panel.

    Embedded by the debug pane and terminal pane (and any future docked
    widget). Holds the bits that the layout helpers in this module need
    to compute geometry and route chrome events; the pane owns its own
    body state (and its own ``focused`` flag) separately.
    """
    var state: UInt8
    """``PANEL_STATE_NORMAL`` (default), ``PANEL_STATE_MINIMIZED``
    (header line only), or ``PANEL_STATE_MAXIMIZED`` (fills the
    workspace above the status / tab strip)."""
    var preferred_height: Int
    """Rendered height when ``state == PANEL_STATE_NORMAL``. The user
    drags the top border to update this; min/max overrides take
    precedence at paint time without mutating it, so restoring to
    NORMAL returns to the previously-chosen size."""
    var commands: List[TitleCommand]
    """Title-row command strip — populated by the host each tick so
    visible labels track the panel's current state."""
    var pending_command_id: String
    """Id of the title-command the user just clicked, or empty when
    nothing is pending. Polled and cleared by the host each tick."""
    var chrome_hits: PanelChromeHits
    """Painted-rect record for the min/max chrome buttons drawn by the
    last ``paint_dock_chrome`` call. Reset every paint and
    consulted by mouse handling."""
    var last_cmd_hits: List[TitleCommandHit]
    """Painted-rect record for each title-command from the last
    paint. Used by the chrome mouse handler to map a click to a
    command id."""
    var resizing: Bool
    """True while the user holds the left button after pressing on the
    panel's top border. Mouse motion in this state updates
    ``preferred_height`` (and rolls the panel up or opens it, see
    ``drag_height``); the next non-pressed event clears it."""
    var close_button_id: String
    """When non-empty, paint a window-style ``[■]`` close button at the
    panel's top-LEFT and dispatch clicks on it by setting
    ``pending_command_id`` to this string. Empty (default) disables the
    button — panels that aren't user-dismissible (e.g. the debug pane,
    which the host owns) leave this unset."""

    var host_chrome: Bool
    """The host draws this panel's header natively (macOS-style UI): the
    core paints the header row blank and arms no button / command hit
    zones on it, so the whole row is the resize handle and the host's
    overlay owns the controls. That header is ``header_rows()`` tall, so
    its buttons are a usable size."""

    var resize_grab: Int
    """Rows between the panel's top and where the resize drag was
    grabbed, so a drag from the second header row doesn't jump."""

    var resize_from: Int
    """``preferred_height`` when the resize drag began: what a drag that
    ends rolled up leaves behind, so restoring brings back the size the
    panel had rather than the minimum it was dragged through."""

    var yielded: UInt8
    """The state to go back to once no other pane in the dock is
    maximized, while this one sits minimized to make room for it —
    ``PANEL_STATE_NONE`` otherwise. See ``coalesce_dock_states``."""

    var max_acked: Bool
    """True once ``coalesce_dock_states`` has seen this panel maximized,
    so a pane maximized after it wins over it."""

    var kept_open: Bool
    """The user dragged this panel open beside a maximized one: it keeps
    the height it was dragged to instead of yielding, and the maximized
    panel fills what is left. Until another pane is maximized, this one
    is rolled up again, or nothing is maximized any more."""

    var max_dragged: Bool
    """Set when a resize drag takes this panel out of MAXIMIZED, for
    ``coalesce_dock_states`` to take: the panes that yielded to it then
    stay rolled up. A flag rather than ``resizing``, which a quick drag
    has already cleared by the next frame."""

    var resize_yielded: UInt8
    """``yielded`` when the resize drag began, which a drag that opens a
    yielded panel and rolls it up again puts back."""

    var attention_unseen: Int
    """Attention events (a Claude turn finishing, a debugger stop) this
    panel raised that the user hasn't seen yet: drained into here by
    ``Desktop.take_attention_events`` and cleared by
    ``Desktop.mark_attention_seen`` once the user is looking at the
    panel's window. The Dock badge counts these."""

    var flash_start_ms: Int
    """``monotonic_ms`` when the "this is where the ping came from"
    outline started, -1 when none is showing. Set when unseen pings
    become seen by the user switching to the window; the outline fades
    out over ``ATTENTION_FLASH_MS``. See ``Desktop.attention_flashes``."""

    var edge: UInt8
    """Where the panel docks: an ``EDGE_*``. ``EDGE_FLOAT`` puts it in
    the floating panels' window while the host allows one
    (``Desktop.effective_edge``)."""

    var home_edge: UInt8
    """The docked edge (never ``EDGE_FLOAT``) the panel goes to when it
    can't float: no panel window in this display configuration, or the
    panel window was closed."""

    var auto_hide: Bool
    """Roll the panel up when an editor gets the focus, and back out when
    the panel does. See ``Desktop._auto_hide_panels``."""

    var hidden_from: UInt8
    """The state auto-hide rolled the panel up from, which focusing it
    puts back; ``PANEL_STATE_NONE`` while it isn't auto-hidden."""

    def __init__(out self, preferred_height: Int = 14):
        self.state = PANEL_STATE_NORMAL
        self.preferred_height = preferred_height
        self.commands = List[TitleCommand]()
        self.pending_command_id = String("")
        self.chrome_hits = PanelChromeHits()
        self.last_cmd_hits = List[TitleCommandHit]()
        self.resizing = False
        self.close_button_id = String("")
        self.host_chrome = False
        self.resize_grab = 0
        self.resize_from = preferred_height
        self.yielded = PANEL_STATE_NONE
        self.max_acked = False
        self.kept_open = False
        self.max_dragged = False
        self.resize_yielded = PANEL_STATE_NONE
        self.attention_unseen = 0
        self.flash_start_ms = -1
        self.edge = EDGE_BOTTOM
        self.home_edge = EDGE_BOTTOM
        self.auto_hide = False
        self.hidden_from = PANEL_STATE_NONE

    def set_edge(mut self, edge: UInt8):
        """Dock to ``edge``. A docked edge is also the one floating falls
        back to. An auto-hidden panel comes back out: it moved because
        the user is working with it."""
        self.edge = edge
        if edge != EDGE_FLOAT:
            self.home_edge = edge
        _ = self.unhide()
        self.resizing = False

    def auto_hide_now(mut self) -> Bool:
        """Roll up for auto-hide, remembering the state to restore. A
        panel minimized to make room for a maximized one restores to the
        state it yielded, and stops yielding so the maximized panel
        losing its state doesn't bring it back. True when it changed."""
        if self.hidden_from != PANEL_STATE_NONE:
            if self.state == PANEL_STATE_MINIMIZED:
                return False
            # Opened some other way (its button, a drag) since it hid.
            self.hidden_from = PANEL_STATE_NONE
        if self.state == PANEL_STATE_MINIMIZED:
            if self.yielded == PANEL_STATE_NONE:
                return False
            self.hidden_from = self.yielded
            self.yielded = PANEL_STATE_NONE
            return True
        self.hidden_from = self.state
        self.kept_open = False
        self.max_acked = False
        self.set_state(PANEL_STATE_MINIMIZED)
        return True

    def unhide(mut self) -> Bool:
        """Put an auto-hidden panel back the way it was. True when it was
        hidden."""
        if self.hidden_from == PANEL_STATE_NONE:
            return False
        var s = self.hidden_from
        self.hidden_from = PANEL_STATE_NONE
        if self.state == PANEL_STATE_MINIMIZED:
            self.set_state(s)
        return True

    def header_rows(self) -> Int:
        """Rows the header takes: one in the grid, two under the host's
        native header (a cell is too short for a clickable toolbar)."""
        return 2 if self.host_chrome else 1

    def is_minimized(self) -> Bool:
        return self.state == PANEL_STATE_MINIMIZED

    def flash_age(mut self, now_ms: Int) -> Int:
        """Milliseconds into this panel's attention outline, or -1 when
        none is showing (an expired one is cleared here)."""
        if self.flash_start_ms < 0:
            return -1
        var age = now_ms - self.flash_start_ms
        if age < 0:
            age = 0
        if age >= ATTENTION_FLASH_MS:
            self.flash_start_ms = -1
            return -1
        return age

    def is_maximized(self) -> Bool:
        return self.state == PANEL_STATE_MAXIMIZED

    def is_resizing(self) -> Bool:
        return self.resizing

    def set_state(mut self, s: UInt8):
        """Mutate ``state`` and clear an in-flight resize drag if the
        new state isn't NORMAL — the top border becomes a button strip
        in min/max, not a draggable handle."""
        self.state = s
        if s != PANEL_STATE_NORMAL:
            self.resizing = False

    def set_commands(mut self, var commands: List[TitleCommand]):
        self.commands = commands^

    def consume_command_id(mut self) -> String:
        var s = self.pending_command_id
        self.pending_command_id = String("")
        return s^

    def request_close(mut self):
        """Latch the close command, exactly as clicking the ``[■]`` button
        does — the keyboard path (Cmd+W) and the chrome click share one
        exit. No-op when the panel has no close button configured."""
        if len(self.close_button_id.as_bytes()) > 0:
            self.pending_command_id = self.close_button_id

    def effective_height(self, container_bounds: Rect, bottom_chrome_h: Int) -> Int:
        """Rendered height accounting for the state machine.
        NORMAL → ``preferred_height``. MINIMIZED → ``header_rows()`` (the
        header only). MAXIMIZED → fill the workspace above the bottom
        chrome."""
        if self.state == PANEL_STATE_MINIMIZED:
            return self.header_rows()
        if self.state == PANEL_STATE_MAXIMIZED:
            var avail = container_bounds.b.y - bottom_chrome_h - 1
            if avail < DOCK_MIN_HEIGHT:
                avail = DOCK_MIN_HEIGHT
            return avail
        return self.preferred_height

    def begin_resize(mut self, grab: Int = 0):
        """Start a resize drag, grabbed ``grab`` rows below the panel's
        top. ``drag_height`` then sizes it until the button is released."""
        self.resizing = True
        self.resize_grab = grab
        self.note_drag_start()

    def note_drag_start(mut self):
        """Remember what a drag that ends rolled up puts back. For the
        panel being dragged and any other a drag may size (the floating
        stack's splitter sizes the panels on both sides of it)."""
        self.resize_from = self.preferred_height
        self.resize_yielded = self.yielded

    def drag_height(mut self, want: Int, hi: Int):
        """Size the panel as a resize drag asks: ``want`` rows, at most
        ``hi``. There is no height between the header and
        ``DOCK_MIN_HEIGHT``, so the drag snaps to the nearer one: dragged
        below halfway the panel rolls up (MINIMIZED, keeping the height
        it had before the drag for the restore), and from there dragging
        back out opens it again. A maximized panel becomes NORMAL at the
        height asked for; the caller leaves it alone until the drag asks
        for less than it has. A panel rolled up beside a maximized one
        opens beside it (``kept_open``): the maximized panel stays
        maximized and fills what is left. Changes ``state`` directly,
        since ``set_state`` would end the drag."""
        if self.state == PANEL_STATE_MAXIMIZED:
            self.max_dragged = True
        if 2 * want < self.header_rows() + DOCK_MIN_HEIGHT:
            self.state = PANEL_STATE_MINIMIZED
            self.preferred_height = self.resize_from
            self.yielded = self.resize_yielded
            self.kept_open = False
            return
        var h = want
        if h > hi:
            h = hi
        if h < DOCK_MIN_HEIGHT:
            h = DOCK_MIN_HEIGHT
        self.state = PANEL_STATE_NORMAL
        self.preferred_height = h
        if self.yielded != PANEL_STATE_NONE:
            self.yielded = PANEL_STATE_NONE
            self.kept_open = True

    def is_on_resize_edge(self, pos: Point, panel: Rect) -> Bool:
        """Hit-test the header — the drag handle in every state: a
        rolled-up panel's opens it, a maximized one's drags it smaller.
        The button cells (top-right) are excluded so the cursor stays
        default over them."""
        if panel.is_empty():
            return False
        if pos.y < panel.a.y or pos.y >= panel.a.y + self.header_rows():
            return False
        if pos.x < panel.a.x or pos.x >= panel.b.x:
            return False
        if self.chrome_hits.on_any(pos):
            return False
        return True


def dock_coalesces(dock: PanelDock) -> Bool:
    """Whether ``coalesce_dock_states`` has anything to do for ``dock``:
    with no pane maximized, yielded or acknowledged it changes nothing."""
    return dock.state == PANEL_STATE_MAXIMIZED \
        or dock.yielded != PANEL_STATE_NONE or dock.max_acked \
        or dock.kept_open or dock.max_dragged


def coalesce_dock_states(mut docks: List[PanelDock]):
    """Keep the bottom dock to at most one maximized pane, with every
    other pane minimized beside it, still in its place in the stack, so
    it stays visible and one click away.

    Run once a frame over the visible panes, after whatever changed
    their states. A pane maximized since the last run wins over one
    maximized before it. The others yield: they minimize and remember
    the state they had, which they get back when nothing is maximized
    any more. Restoring a yielded pane with its button ends the maximize,
    since the user asked to see it.

    Resize drags move only the edge under the pointer. A yielded pane
    dragged open is ``kept_open``: it has its height, the maximized pane
    stays maximized and fills the rest. And a maximized pane dragged
    smaller (``max_dragged``) leaves the panes that yielded to it rolled
    up instead of bringing them back."""
    var length = len(docks)
    var dragged = False
    for dock_index in range(length):
        if docks[dock_index].max_dragged:
            dragged = True
            docks[dock_index].max_dragged = False
    var winner = -1
    for dock_index in range(length):
        if docks[dock_index].state == PANEL_STATE_MAXIMIZED and not docks[dock_index].max_acked:
            winner = dock_index
    # A pane maximized just now: every other pane yields to it, the ones
    # kept open beside the last maximized pane too.
    var fresh = winner >= 0
    if winner < 0:
        for dock_index in range(length):
            if docks[dock_index].state == PANEL_STATE_MAXIMIZED:
                winner = dock_index
                break
    var restored = False
    if winner >= 0:
        for dock_index in range(length):
            if dock_index != winner and docks[dock_index].yielded != PANEL_STATE_NONE \
                    and docks[dock_index].state == PANEL_STATE_NORMAL:
                restored = True
                docks[dock_index].yielded = PANEL_STATE_NONE
        if restored:
            docks[winner].set_state(PANEL_STATE_NORMAL)
            winner = -1
    if winner < 0:
        for dock_index in range(length):
            if docks[dock_index].yielded != PANEL_STATE_NONE:
                if not dragged:
                    docks[dock_index].set_state(docks[dock_index].yielded)
                docks[dock_index].yielded = PANEL_STATE_NONE
            docks[dock_index].max_acked = False
            docks[dock_index].kept_open = False
        return
    docks[winner].kept_open = False
    for dock_index in range(length):
        if dock_index == winner:
            continue
        docks[dock_index].max_acked = False
        if docks[dock_index].kept_open:
            if docks[dock_index].state == PANEL_STATE_NORMAL and not fresh:
                continue
            docks[dock_index].kept_open = False
        if docks[dock_index].state == PANEL_STATE_MAXIMIZED:
            docks[dock_index].yielded = PANEL_STATE_NORMAL
        elif docks[dock_index].state == PANEL_STATE_NORMAL:
            docks[dock_index].yielded = PANEL_STATE_NORMAL
        else:
            continue
        docks[dock_index].set_state(PANEL_STATE_MINIMIZED)
    docks[winner].max_acked = True
    docks[winner].yielded = PANEL_STATE_NONE


def attention_flash_strength(age_ms: Int) -> Int:
    """How strongly (0-100%) the attention outline shows ``age_ms`` into
    its ``ATTENTION_FLASH_MS``: an ease-in, so it holds near full for a
    beat and then falls away — a linear fade reads as already dim."""
    if age_ms < 0 or age_ms >= ATTENTION_FLASH_MS:
        return 0
    return 100 - (age_ms * age_ms * 100) // (
        ATTENTION_FLASH_MS * ATTENTION_FLASH_MS
    )


def _resolved_rgb(
    index: UInt8, truecolor: Bool, rgb: UInt32, palette: List[UInt32],
) -> UInt32:
    if truecolor:
        return rgb
    if Int(index) < len(palette):
        return palette[Int(index)]
    return UInt32(0)


def paint_attention_outline(
    mut canvas: Canvas, rect: Rect, age_ms: Int, palette: List[UInt32],
):
    """The cell-drawn "this is where the ping came from" outline (the
    Turbo Vision look and the terminal frontends; the macOS and Mac OS 9
    looks draw theirs in pixels over the pane): retint the perimeter of
    ``rect`` toward the theme's bright yellow, fading with ``age_ms``.

    Glyphs are kept. The header row also pulls its text toward black so
    the title stays legible on the highlight; the body's edge cells only
    change background. Blends off the resolved palette RGB, so a fade is
    a smooth truecolor ramp in any theme rather than a palette jump."""
    var pct = attention_flash_strength(age_ms)
    if pct <= 0 or rect.is_empty():
        return
    var highlight = _resolved_rgb(LIGHT_YELLOW, False, 0, palette)
    var ink = _resolved_rgb(BLACK, False, 0, palette)
    var r = rect.intersect(canvas.bounds())
    for y in range(r.a.y, r.b.y):
        var edge_row = y == rect.a.y or y == rect.b.y - 1
        for x in range(r.a.x, r.b.x):
            if not edge_row and x != rect.a.x and x != rect.b.x - 1:
                continue
            var a = canvas.get(x, y).attr
            var bg = _resolved_rgb(
                a.bg, (a.color_mode & BG_TRUECOLOR) != 0, a.bg_rgb, palette,
            )
            var out = a.with_bg_rgb(blend_rgb(bg, highlight, pct))
            if y == rect.a.y:
                var fg = _resolved_rgb(
                    a.fg, (a.color_mode & FG_TRUECOLOR) != 0, a.fg_rgb,
                    palette,
                )
                out = out.with_fg_rgb(blend_rgb(fg, ink, pct))
            canvas.set_attr(x, y, out)


def paint_dock_chrome(
    mut canvas: Canvas, painter: Painter, panel: Rect,
    title: String, focused: Bool,
    mut dock: PanelDock,
    hotkey_label: String = String("9"),
) -> Rect:
    """Paint the title row: top border, title text, command strip, min/
    max chrome, and the right-edge hotkey hint. Returns the body rect
    (the panel rows beneath the title row). When the panel is MINIMIZED
    the returned body rect is empty — the caller stops painting after
    the title row.

    Side-effects: refreshes ``dock.chrome_hits`` and ``dock.last_cmd_hits``
    so the chrome mouse handler can dispatch the next click.

    ``hotkey_label`` is the single-letter (or empty) hint painted at
    the right edge so the user can map a keyboard shortcut to the
    panel — the debug pane uses ``"9"`` for Ctrl+9. Pass an empty
    string to skip the hint entirely.
    """
    var border = Attr(PANE_FG, PANE_BG)
    var title_attr = Attr(LIGHT_YELLOW, PANE_BG)
    var body_bg = Attr(WHITE, PANE_BG)
    var top = panel.a.y
    if dock.host_chrome:
        var header_bottom = min(top + dock.header_rows(), panel.b.y)
        for y in range(top, header_bottom):
            for x in range(panel.a.x, panel.b.x):
                painter.set(canvas, x, y, Cell(String(" "), body_bg, 1))
        dock.chrome_hits = PanelChromeHits()
        dock.last_cmd_hits = List[TitleCommandHit]()
        if dock.state == PANEL_STATE_MINIMIZED:
            return Rect.empty()
        return Rect(panel.a.x, header_bottom, panel.b.x, panel.b.y)
    var top_glyph = String("═") if focused else String("─")
    for x in range(panel.a.x, panel.b.x):
        painter.set(canvas, x, top, Cell(top_glyph, border, 1))
    # Optional window-style ``[■]`` close button at the top-LEFT — same
    # affordance as ``Window``'s close button so a user that recognizes
    # it on one will recognize it on the other. Painted only when the
    # caller opted in (``dock.close_button_id`` non-empty); without
    # opt-in the title text starts where it always has.
    var title_x = panel.a.x + 2
    var has_close = False
    if len(dock.close_button_id.as_bytes()) > 0 \
            and panel.b.x - panel.a.x >= 5:
        paint_close_button(canvas, Point(panel.a.x, top), border)
        has_close = True
        title_x = panel.a.x + 5
    var title_text = String(" ") + title + String(" ")
    var title_advanced = painter.put_text(
        canvas, Point(title_x, top), title_text, title_attr,
    )
    # Command strip after the title with a ``- `` separator. Reserve
    # 11 cells on the right for chrome (3 + 3 buttons + a hotkey
    # hint + a breathing cell).
    dock.last_cmd_hits = List[TitleCommandHit]()
    var cmd_x = title_x + title_advanced
    var hint_cells = 0
    var hint_bytes = hotkey_label.as_bytes()
    if len(hint_bytes) > 0:
        hint_cells = display_columns(hotkey_label) + 1  # ` X`
    var cmd_max = panel.b.x - 9 - hint_cells
    if cmd_max < cmd_x:
        cmd_max = cmd_x
    if len(dock.commands) > 0 and cmd_max > cmd_x + 2:
        dock.last_cmd_hits = paint_title_commands(
            canvas, Point(cmd_x, top), dock.commands,
            title_attr, title_attr, body_bg,
            cmd_max,
        )
    # Min/max chrome buttons + the hotkey hint.
    dock.chrome_hits = paint_panel_window_buttons(
        canvas, painter, top, panel, dock.state, border,
        trailing_reserve=hint_cells,
    )
    # ``paint_panel_window_buttons`` resets ``chrome_hits``, so record
    # the close-button x after it returns.
    if has_close:
        dock.chrome_hits.close_button_x = panel.a.x + 1
        dock.chrome_hits.top_y = top
    var pane_w = panel.b.x - panel.a.x
    if len(hint_bytes) > 0:
        if pane_w >= 12:
            _ = painter.put_text(
                canvas,
                Point(panel.b.x - 1 - display_columns(hotkey_label), top),
                String(" ") + hotkey_label, title_attr,
            )
        elif pane_w >= 6:
            _ = painter.put_text(
                canvas,
                Point(panel.b.x - display_columns(hotkey_label), top),
                hotkey_label, title_attr,
            )
    if dock.state == PANEL_STATE_MINIMIZED:
        return Rect.empty()
    return Rect(panel.a.x, top + 1, panel.b.x, panel.b.y)


@fieldwise_init
struct DockChromeMouseResult(Copyable, Movable):
    """Outcome of ``handle_dock_chrome_mouse``.

    ``consumed`` — True iff the event was handled (caller should not
    fall through to body routing). ``focus_request`` — True when the
    user pressed a chrome target (button, command, title row); the
    caller should flip its ``focused`` flag to True.
    """
    var consumed: Bool
    var focus_request: Bool


def handle_dock_chrome_mouse(
    event: Event, panel: Rect, mut dock: PanelDock,
    allow_resize: Bool = True,
) -> DockChromeMouseResult:
    """Process a mouse event against the chrome row or an in-flight
    resize drag.

    Mutates ``dock`` (toggle state, start/end resize drag, update
    preferred_height, set pending_command_id). The resize drag starts on
    a rolled-up panel's header too and can end there: see
    ``PanelDock.drag_height``. Returns
    ``(consumed, focus_request)`` so the caller can apply its own
    focus flag without the helper needing a mut reference to it.

    The pane's own handle_mouse should call this *before* its body
    routing so chrome targets win against overlapping body widgets,
    and *before* the body's own drag-state checks so a resize-in-flight
    can't be hijacked by a wandering selection.

    ``allow_resize`` is True for the docked stack (bottom-anchored: a
    panel's own top border is its drag handle). The floating panel
    window passes False — that stack is top-anchored and stacks
    downward, so a panel's top border is the *splitter with the panel
    above it* and the resize is driven by the host
    (``Desktop._panels_drive_resize``), not the panel itself. With
    ``allow_resize`` False a press on the bare top border just focuses.
    """
    if event.kind != EVENT_MOUSE:
        return DockChromeMouseResult(False, False)
    # Resize-drag in flight owns every event until the button is
    # released — even when the cursor wanders outside the panel rect.
    if dock.resizing:
        if event.button == MOUSE_BUTTON_LEFT and not event.pressed:
            dock.resizing = False
            return DockChromeMouseResult(True, False)
        var want = panel.b.y - event.pos.y + dock.resize_grab
        # A maximized panel stays maximized until it is dragged smaller:
        # a press that doesn't move, or moves up, changes nothing.
        if dock.is_maximized() and want >= panel.height():
            return DockChromeMouseResult(True, False)
        # At most up to 5 rows of workspace left above the panel.
        dock.drag_height(want, panel.b.y - 5)
        return DockChromeMouseResult(True, False)
    if event.button == MOUSE_BUTTON_LEFT and event.pressed and not event.motion:
        if dock.chrome_hits.on_close(event.pos):
            # Window-style ``[■]`` close. Dispatched through the same
            # ``pending_command_id`` channel as the title-command strip
            # so the host only needs to poll one slot per tick.
            dock.pending_command_id = dock.close_button_id
            return DockChromeMouseResult(True, True)
        if dock.chrome_hits.on_min(event.pos):
            if dock.state == PANEL_STATE_MINIMIZED:
                dock.set_state(PANEL_STATE_NORMAL)
            else:
                dock.set_state(PANEL_STATE_MINIMIZED)
            return DockChromeMouseResult(True, True)
        if dock.chrome_hits.on_max(event.pos):
            if dock.state == PANEL_STATE_MAXIMIZED:
                dock.set_state(PANEL_STATE_NORMAL)
            else:
                dock.set_state(PANEL_STATE_MAXIMIZED)
            return DockChromeMouseResult(True, True)
        var cmd_id = hit_title_command(dock.last_cmd_hits, event.pos)
        if len(cmd_id.as_bytes()) > 0:
            dock.pending_command_id = cmd_id^
            return DockChromeMouseResult(True, True)
        # Drag-to-resize needs a caller that allows self-resize; in the
        # floating window, where the host drives splitter resize, the top
        # border is just a chrome strip and clicks there focus the pane.
        var on_header = event.pos.y >= panel.a.y \
            and event.pos.y < panel.a.y + dock.header_rows() \
            and event.pos.x >= panel.a.x and event.pos.x < panel.b.x
        # A double click on the header rolls the pane up to it and back,
        # as the minimize button does (the first click's resize drag
        # ended without moving).
        if on_header and event.click_count == 2:
            if dock.state == PANEL_STATE_MINIMIZED:
                dock.set_state(PANEL_STATE_NORMAL)
            else:
                dock.set_state(PANEL_STATE_MINIMIZED)
            return DockChromeMouseResult(True, True)
        if allow_resize and on_header:
            dock.begin_resize(event.pos.y - panel.a.y)
            # A rolled-up or maximized panel's header press focuses it as
            # well as starting the drag, as it did before it could drag.
            return DockChromeMouseResult(
                True, dock.state != PANEL_STATE_NORMAL,
            )
        if on_header:
            return DockChromeMouseResult(True, True)
    return DockChromeMouseResult(False, False)


def handle_dock_esc(mut dock: PanelDock) -> Bool:
    """ESC walks max → normal → min. Returns True when the state
    changed (so the pane's own ESC handling skips its further branches).
    MINIMIZED is the terminal step — ESC there falls through so the
    host can dismiss the pane entirely if it wants to."""
    if dock.state == PANEL_STATE_MAXIMIZED:
        dock.set_state(PANEL_STATE_NORMAL)
        return True
    if dock.state == PANEL_STATE_NORMAL:
        dock.set_state(PANEL_STATE_MINIMIZED)
        return True
    return False


# --- docked panel stack ---------------------------------------------------
# A "docked panel stack" is a vertical column of N section panels with
# splitters between them — used for the sidebar of a multi-section
# widget (LocalChanges Files/Branches/Commits, file browsers, outline
# views, ...). Each section has its own min/max chrome and renders a
# title bar that stays visible even when collapsed to one row. At most
# one section may be MAXIMIZED; when one is, the others paint as
# MINIMIZED so the user can still see what's there and click to bring
# them back.
#
# This is the framework half of the feature. Hosts (LocalChanges et al)
# add named sections, then on each frame:
#   1. call ``layout(top, bottom)`` to get per-section [top, h] pairs,
#   2. paint each section's body inside the rect they own,
#   3. call ``paint_headers(...)`` once to overlay all title bars +
#      chrome buttons on top of the bodies (so headers always win),
#   4. on a left-click, call ``hit_chrome(pos)`` and route the result
#      back into ``toggle_max(index)`` / ``toggle_min(index)``.


@fieldwise_init
struct DockedSection(ImplicitlyCopyable, Movable):
    """One section in a ``DockedPanelStack``. ``title`` is the bar text;
    ``state`` is the per-section min/max state; ``chrome_hits`` is
    refreshed by ``paint_headers`` so the next click can dispatch."""
    var title: String
    var state: UInt8
    var chrome_hits: PanelChromeHits

    def __init__(out self, var title: String):
        self.title = title^
        self.state = PANEL_STATE_NORMAL
        self.chrome_hits = PanelChromeHits()


@fieldwise_init
struct DockChromeHit(ImplicitlyCopyable, Movable):
    """Result of ``DockedPanelStack.hit_chrome``. ``section_index`` is -1
    on a miss; ``is_max`` distinguishes the maximize vs minimize
    button so the dispatch can call the right toggle."""
    var section_index: Int
    var is_max: Bool

    def __init__(out self):
        self.section_index = -1
        self.is_max = False

    def hit(self) -> Bool:
        return self.section_index >= 0


struct DockedPanelStack(Movable):
    """Stack of vertically-tiled docked panels with min/max chrome.

    Owns the per-section state and produces a state-driven layout.
    State invariants:

    * At most one section may be MAXIMIZED. When one is, the layout
      coalesces the others to MINIMIZED for painting (their stored
      state is preserved so a "restore all" returns them to NORMAL).
    * MIN sections render header-only (height 1).
    * NORMAL sections share the leftover content rows equally.
    """
    var sections: List[DockedSection]

    def __init__(out self):
        self.sections = List[DockedSection]()

    def add(mut self, var title: String) -> Int:
        """Append a section, return its 0-based index."""
        self.sections.append(DockedSection(title^))
        return len(self.sections) - 1

    def state(self, index: Int) -> UInt8:
        if index < 0 or index >= len(self.sections):
            return PANEL_STATE_NORMAL
        return self.sections[index].state

    def effective_states(self) -> List[UInt8]:
        """Resolve visual state per section. If any section is
        MAXIMIZED, the others paint as MINIMIZED regardless of their
        stored state. Otherwise returns each section's stored state
        verbatim."""
        var max_index = -1
        for section_index in range(len(self.sections)):
            if self.sections[section_index].state == PANEL_STATE_MAXIMIZED:
                max_index = section_index
                break
        var out = List[UInt8]()
        for section_index in range(len(self.sections)):
            if max_index >= 0:
                if section_index == max_index:
                    out.append(PANEL_STATE_MAXIMIZED)
                else:
                    out.append(PANEL_STATE_MINIMIZED)
            else:
                out.append(self.sections[section_index].state)
        return out^

    def all_normal(self) -> Bool:
        """True iff every section is in PANEL_STATE_NORMAL — used by
        callers to decide whether splitter-drag should be active."""
        for ref section in self.sections:
            if section.state != PANEL_STATE_NORMAL:
                return False
        return True

    def layout(self, top: Int, bottom: Int) -> List[Int]:
        """Return ``[s0_top, s0_h, s1_top, s1_h, ...]`` — per-section
        ``(top, height)`` pairs. One splitter row between each pair is
        not counted in any section's height; caller paints the splitter
        at ``s_i_top + s_i_h``.

        Section heights honor the effective state machine: MIN → 1,
        NORMAL → equal share of leftover, MAXIMIZED → all remaining
        space after MIN siblings consume their headers."""
        var length = len(self.sections)
        var out = List[Int]()
        if length == 0:
            return out^
        var splitters = length - 1
        if splitters < 0: splitters = 0
        var total = bottom - top
        if total < length:
            total = length
        var content = total - splitters
        if content < length:
            content = length
        var states = self.effective_states()
        var any_non_normal = False
        for state_index in range(length):
            if states[state_index] != PANEL_STATE_NORMAL:
                any_non_normal = True
                break
        var heights = List[Int]()
        for _ in range(length):
            heights.append(0)
        if any_non_normal:
            var n_min = 0
            var n_normal = 0
            for state_index in range(length):
                if states[state_index] == PANEL_STATE_MINIMIZED:
                    n_min += 1
                elif states[state_index] == PANEL_STATE_NORMAL:
                    n_normal += 1
            var leftover = content - n_min
            if leftover < 0: leftover = 0
            var normal_share: Int
            if n_normal > 0:
                normal_share = leftover // n_normal
                if normal_share < 1: normal_share = 1
            else:
                normal_share = 0
            for state_index in range(length):
                if states[state_index] == PANEL_STATE_MINIMIZED:
                    heights[state_index] = 1
                elif states[state_index] == PANEL_STATE_NORMAL:
                    heights[state_index] = normal_share
                else:
                    heights[state_index] = -1  # MAXIMIZED — fill leftover
            var used = 0
            for height_index in range(length):
                if heights[height_index] > 0:
                    used += heights[height_index]
            var remaining = content - used
            if remaining < 1: remaining = 1
            for height_index in range(length):
                if heights[height_index] < 0:
                    heights[height_index] = remaining
                    break
        else:
            var share = content // length
            if share < 1: share = 1
            for height_index in range(length - 1):
                heights[height_index] = share
            var rest = content - share * (length - 1)
            if rest < 1: rest = 1
            heights[length - 1] = rest
        var y = top
        for height_index in range(length):
            out.append(y)
            out.append(heights[height_index])
            y += heights[height_index] + 1  # +1 for splitter between sections
        return out^

    def paint_headers(
        mut self, mut canvas: Canvas,
        left: Int, right_end: Int,
        layout: List[Int],
        section_attr: Attr,
        focused_index: Int = -1,
    ):
        """Paint each section's title bar with a one-row bright fill,
        the centered (via marker) title, and the min/max chrome buttons
        at the right edge. Refreshes ``chrome_hits`` on each section so
        the next click can dispatch.

        ``focused_index`` (default -1) lights the matching section's title
        with a ``> `` marker — pass the host's currently-focused section
        index, or ``-1`` to skip the focus marker entirely.

        The header is painted inside ``[left, right_end)`` and clips
        to that range via a Painter, so a too-narrow column collapses
        the buttons gracefully (they just don't paint).
        """
        var length = len(self.sections)
        var states = self.effective_states()
        for section_index in range(length):
            var top = layout[section_index * 2]
            # Header always paints, even when the section's effective
            # height is 1 (header-only): the title strip is the bit the
            # user clicks to restore.
            var header_rect = Rect(left, top, right_end, top + 1)
            if header_rect.width() < 1:
                continue
            var p = Painter(header_rect)
            p.fill(canvas, header_rect, String(" "), section_attr)
            var marker: String
            if focused_index == section_index:
                marker = String("> ")
            else:
                marker = String("  ")
            _ = p.put_text(
                canvas, Point(left, top),
                marker + self.sections[section_index].title, section_attr,
            )
            self.sections[section_index].chrome_hits = paint_panel_window_buttons(
                canvas, p, top, header_rect,
                states[section_index], section_attr,
            )

    def toggle_max(mut self, index: Int):
        """Click on section ``index``'s maximize/restore button.

        Toggles between MAXIMIZED and NORMAL on ``index``. Setting one to
        MAXIMIZED forces all others to NORMAL (the effective-states
        resolver paints them as MINIMIZED for the duration of the max).
        Restoring from MAXIMIZED resets every section to NORMAL so the
        original splitter-driven layout returns."""
        if index < 0 or index >= len(self.sections):
            return
        if self.sections[index].state == PANEL_STATE_MAXIMIZED:
            for ref section in self.sections:
                section.state = PANEL_STATE_NORMAL
            return
        for ref section in self.sections:
            section.state = PANEL_STATE_NORMAL
        self.sections[index].state = PANEL_STATE_MAXIMIZED

    def toggle_min(mut self, index: Int):
        """Click on section ``index``'s minimize/restore button.

        Toggles between MINIMIZED and NORMAL on the targeted section.
        If a sibling was MAXIMIZED, that maximize is cleared (the user
        is overriding the max state by directly poking a min button).
        Visually-min'd sections of a maximized stack route here too —
        their click acts as "restore everything to NORMAL" since
        clicking restore on a min button on top of a max-collapsed
        sibling is the user's signal to back out of max mode."""
        if index < 0 or index >= len(self.sections):
            return
        var states = self.effective_states()
        var effective = states[index]
        for section_index in range(len(self.sections)):
            if section_index != index and self.sections[section_index].state == PANEL_STATE_MAXIMIZED:
                self.sections[section_index].state = PANEL_STATE_NORMAL
        if effective == PANEL_STATE_MINIMIZED:
            self.sections[index].state = PANEL_STATE_NORMAL
            return
        self.sections[index].state = PANEL_STATE_MINIMIZED

    def reset(mut self):
        """Restore every section to NORMAL. Useful on close/reopen."""
        for ref section in self.sections:
            section.state = PANEL_STATE_NORMAL
            section.chrome_hits = PanelChromeHits()

    def hit_chrome(self, pos: Point) -> DockChromeHit:
        """Return the section + button under ``pos``. Returns a hit
        with ``section_index == -1`` if the click misses every chrome
        button. Hosts call this from ``handle_mouse`` and route to
        ``toggle_max`` / ``toggle_min``."""
        var out = DockChromeHit()
        for section_index in range(len(self.sections)):
            if self.sections[section_index].chrome_hits.on_max(pos):
                out.section_index = section_index
                out.is_max = True
                return out^
            if self.sections[section_index].chrome_hits.on_min(pos):
                out.section_index = section_index
                out.is_max = False
                return out^
        return out^


struct Window(Copyable, Movable):
    var title: String
    var rect: Rect
    var content: List[String]
    var editor: Editor          # only used when ``is_editor`` is True
    var is_editor: Bool
    var is_maximized: Bool
    var _restore_rect: Rect
    var frameless: Bool
    """Tabbed layout: no border, title or shadow — the content fills
    ``rect`` less ``scroll_gutter``, a tab strip (the host's, or the
    in-grid tab bar in the Turbo Vision look) carries the title and
    dirty state, and only a ``grid_bar`` window paints a scroll bar. Set
    by ``WindowManager.tabbed``."""
    var _tab_maximized: Bool
    """Entering the tabbed layout maximized this window, so leaving it
    restores the window's previous rect."""
    var scroll_gutter: Int
    """Columns at the right of a frameless window kept out of its
    content, for a scroll bar: the host's in the Mac OS 9 look (2), the
    window's own ``grid_bar`` one in the Turbo Vision look (1)."""
    var grid_bar: Bool
    """A frameless editor paints its own vertical scroll bar in the
    gutter's last column (the native app's Turbo Vision look), rather
    than leaving the gutter to the host."""
    # Proportional-resize baselines. ``_baseline_rect`` is the rect we
    # want to preserve as the workspace changes, expressed in
    # ``_baseline_ws``; on each terminal resize we scale from this pair
    # (not from the current rect) so a shrink-then-grow round trip
    # lands back exactly where we started instead of accumulating
    # rounding error. ``_has_baseline`` is false until ``WindowManager``
    # observes the workspace for the first time and seeds the baseline
    # — newly-constructed windows don't know what workspace they were
    # created in. ``_last_observed_rect`` is the rect at the end of the
    # previous ``fit_into`` pass; if it differs at the start of the
    # next pass (and the workspace hasn't changed), a user action has
    # mutated the rect and the baseline gets rebased.
    var _baseline_rect: Rect
    var _baseline_ws: Rect
    var _has_baseline: Bool
    var _last_observed_rect: Rect
    # Wall-clock ms (``wall_clock_ms``) of the last time this window
    # gained focus — stamped by ``Desktop._on_focus_change`` when focus
    # moves to it (strictly increasing, so it orders windows by when each
    # last had focus), never per frame. Drives least-recently-used eviction once the
    # per-project open-document cap (``config.max_open_windows``) is hit,
    # and is persisted into ``session.json`` so a restore can reopen the
    # most-recently-used documents first. ``0`` means "never focused".
    var _last_focus_ms: Int
    # True once this editor window has been announced to its language
    # server (``textDocument/didOpen``). Lets session restore skip the
    # expensive per-window LSP startup on the critical first frame and
    # open it lazily when the window is first focused instead.
    var _lsp_opened: Bool
    # ``_transient`` marks a window the host owns ephemerally — currently
    # the synthetic read-only buffers ReviewMode opens for staged/commit
    # changesets (their content is a historical blob, not the file on
    # disk). Excluded from the session snapshot so closing the app mid-
    # review doesn't persist a phantom document, and closed on review exit.
    var _transient: Bool
    var code_scale_x: Int
    var code_scale_y: Int
    """The code font's cell in thousandths of the screen's
    (``Canvas.area_scale``): ``SCALE_ONE`` unless the code font has a size
    of its own, and then the editor lays out a grid of its cells over
    ``interior()`` (``code_frame``)."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self, var title: String, rect: Rect, var content: List[String]):
        self.title = title^
        var sized = _grow_to_min(rect)
        self.rect = sized
        self.content = content^
        self.editor = Editor()
        self.is_editor = False
        self.is_maximized = False
        self._restore_rect = sized
        self.frameless = False
        self._tab_maximized = False
        self.scroll_gutter = 0
        self.grid_bar = False
        self._baseline_rect = sized
        self._baseline_ws = Rect.empty()
        self._has_baseline = False
        self._last_observed_rect = sized
        self._last_focus_ms = 0
        self._lsp_opened = False
        self._transient = False
        self.code_scale_x = SCALE_ONE
        self.code_scale_y = SCALE_ONE

    @staticmethod
    def editor_window(var title: String, rect: Rect, var text: String) -> Self:
        """Convenience constructor for an editable text window."""
        var window = Window(title^, rect, List[String]())
        window.editor = Editor(text^)
        window.is_editor = True
        return window^

    @staticmethod
    def from_file(var title: String, rect: Rect, var path: String) raises -> Self:
        """Open a file as an editor window, with external-change detection."""
        var window = Window(title^, rect, List[String]())
        window.editor = Editor.from_file(path^)
        window.is_editor = True
        return window^

    def release(mut self):
        """Hand back what this window owns that Mojo's destructor can't.

        Today that's the ``Editor``'s compiled Find regex: libonig's
        allocations are owned by the Rust shim's registry, so popping the
        window off ``WindowManager.windows`` reclaims the Mojo value and
        strands the handle. ``Desktop.shutdown`` releases the caches of
        windows that are *still open*, which by definition can't reach one
        that was closed mid-session — so the release has to happen here,
        on the way out.

        Safe against the ``OnigRegex`` aliasing hazard because copying a
        ``SearcherCache`` builds a *fresh* one: no window copy can name the
        same handle.
        Idempotent — a later Find would just recompile.
        """
        self.editor.release_search_cache()

    def interior(self) -> Rect:
        """Region inside the border where content / editor paints. Public
        so hosts can compute view-relative things — e.g. ``reveal_cursor``
        after a goto-definition jump."""
        if self.frameless:
            return Rect(self.rect.a.x, self.rect.a.y,
                        max(self.rect.a.x, self.rect.b.x - self.scroll_gutter),
                        self.rect.b.y)
        return Rect(self.rect.a.x + 1, self.rect.a.y + 1,
                    self.rect.b.x - 1, self.rect.b.y - 1)

    def code_frame(self) -> GridFrame:
        """The editor's grid over ``interior()``: the interior itself
        unless the code font has a size of its own."""
        return GridFrame.laid_out(
            FONT_CODE, self.interior(), self.code_scale_x, self.code_scale_y,
        )

    def editor_view(self) -> Rect:
        """The view the editor lays out, scrolls and hit-tests in: its
        grid's cells (``code_frame``). Every editor call that takes a view
        gets this, never ``interior()``, which is in screen cells."""
        return self.code_frame().grid

    def code_to_screen(self, point: Point) -> Point:
        """A point the editor reported in its own cells (a popup anchor),
        on the screen."""
        return self.code_frame().to_screen(point)

    def handle_key(mut self, event: Event) -> Bool:
        if not self.is_editor:
            return False
        return self.editor.handle_key(event, self.editor_view())

    def handle_mod_key(mut self, event: Event) -> Bool:
        if not self.is_editor:
            return False
        return self.editor.handle_mod_key(event)

    def handle_mouse_in_body(mut self, event: Event) -> Bool:
        """Editor mouse handling for clicks/drags inside the window body."""
        if not self.is_editor:
            return False
        var frame = self.code_frame()
        return self.editor.handle_mouse(frame.map(event), frame.grid)

    def toggle_maximize(mut self, workspace: Rect):
        if self.is_maximized:
            self.rect = self._restore_rect
            self.is_maximized = False
        else:
            self._restore_rect = self.rect
            self.rect = workspace
            self.is_maximized = True

    def paint(
        self, mut canvas: Canvas, display_title: String,
        focused: Bool, number: Int, subdued: Bool = False,
    ):
        var border: Attr
        if subdued:
            # Caller marked this window as "not the user's code" (a file
            # outside the project root, a venv / node_modules buffer,
            # …). DARK_GRAY (ANSI 8) for both focus states — many
            # terminals render LIGHT_GRAY (ANSI 7) indistinguishably from
            # WHITE (ANSI 15), which would otherwise collapse the
            # focused-subdued case onto the focused-prominent case.
            # Focus is still readable via the single-vs-double border.
            border = Attr(DARK_GRAY, EDITOR_BG)
        elif focused:
            border = Attr(BORDER_FOCUS, EDITOR_BG)
        else:
            border = Attr(EDITOR_FG, EDITOR_BG)
        var content_attr = Attr(YELLOW, EDITOR_BG)
        var body_bg = Attr(LIGHT_GRAY, EDITOR_BG)
        if self.frameless:
            self._paint_frameless(canvas, focused, content_attr, body_bg)
            return
        # Bind every write to the window's own rect — chrome (border,
        # title, indicators, scrollbars) sits ON the rect's perimeter,
        # body content fills the interior; either way nothing should
        # leak outside ``self.rect``.
        var painter = Painter(self.rect)
        # TV-style drop shadow under the window, matching dialogs. Painted
        # before the window's own body so it darkens whatever it floats
        # above (the desktop or a lower window in z-order) without touching
        # the window's interior. ``paint_drop_shadow`` composites outside
        # ``self.rect`` only, so it's safe to call before the box fill.
        paint_drop_shadow(canvas, self.rect)
        var interior = self.rect.inset(1, 1)
        if not interior.is_empty():
            painter.fill(canvas, interior, String(" "), body_bg)
        # Focused windows get the classic TV double-line border; others single.
        painter.draw_box(canvas, self.rect, border, focused)
        # Title sits on the top border row through the framework helper:
        # the helper enforces title-bg = body-bg, while ``border`` only
        # contributes its focus-tinted fg. The +6 width gate keeps the
        # centered title from poking under the close button (left, 3
        # cells) or the number/maximize indicator (right) on small
        # windows — those always win the row.
        var title_padded = String(" ") + display_title + String(" ")
        if self.rect.width() >= display_columns(title_padded) + 6:
            paint_window_title(
                canvas, self.rect, title_padded, border, body_bg,
            )
        # Close button [■] at top-LEFT (TV convention). Drawn whether or
        # not the window is focused. Drawing is delegated to
        # ``paint_close_button`` so dialogs can reuse the same chrome
        # without copy-pasting the glyphs.
        if self.rect.width() >= 8:
            paint_close_button(
                canvas, Point(self.rect.a.x, self.rect.a.y), border,
            )
        # Window number plus a maximize/restore button at top-RIGHT, drawn
        # whether or not the window is focused. Format: ``<number>=[▲]`` while
        # normal, ``<number>=[▼]`` while maximized. The bare-number fallback is
        # only used on windows too narrow to fit the indicator.
        var number_str = String(number)
        var number_len = display_columns(number_str)
        if self.rect.width() >= number_len + 9:
            var arrow: String
            if self.is_maximized:
                arrow = String("▼")
            else:
                arrow = String("▲")
            var indicator = number_str + String("=[") + arrow + String("]")
            _ = painter.put_text(
                canvas,
                Point(self.rect.b.x - number_len - 5, self.rect.a.y),
                indicator,
                border,
            )
        elif self.rect.width() >= number_len + 6:
            _ = painter.put_text(
                canvas,
                Point(self.rect.b.x - number_len - 2, self.rect.a.y),
                number_str,
                border,
            )
        if self.is_editor:
            self._paint_editor(canvas, focused)
        else:
            # Content, left-aligned. The painter clips to ``self.rect``
            # on both axes; ``inner_h`` keeps us off the bottom border.
            var inner_h = self.rect.height() - 2
            for content_line_index in range(len(self.content)):
                if content_line_index >= inner_h:
                    break
                _ = painter.put_text(
                    canvas,
                    Point(self.rect.a.x + 2, self.rect.a.y + 1 + content_line_index),
                    self.content[content_line_index],
                    content_attr,
                )
        # Editor windows get scroll bars + a row:col indicator, both integrated
        # into the window border (overlaying the ``─``/``│`` line chars).
        if self.is_editor:
            self._paint_v_scrollbar(canvas, painter, border)
            self._paint_h_scrollbar(canvas, painter, border)
        # Unsaved-changes marker: a green ``*`` at column a.x+2 of the bottom
        # border (skipping the corner ``└`` at a.x and the dash at a.x+1).
        if self.is_editor and self.editor.dirty and self.rect.width() >= 4:
            painter.set(
                canvas,
                self.rect.a.x + 2, self.rect.b.y - 1,
                Cell(String("*"), Attr(GREEN, EDITOR_BG), 1),
            )

    def _paint_editor(self, mut canvas: Canvas, focused: Bool):
        """The editor in the code font; the frame around it stays UI."""
        var previous = canvas.font
        canvas.font = FONT_CODE
        var frame = self.code_frame()
        if frame.scaled():
            var grid = frame.begin(
                canvas, self.interior(), Attr(EDITOR_FG, EDITOR_BG),
            )
            self.editor.paint(grid, frame.grid, focused)
            frame.end(canvas, grid^)
        else:
            self.editor.paint(canvas, self.interior(), focused)
        canvas.font = previous

    def _paint_frameless(
        self, mut canvas: Canvas, focused: Bool, content_attr: Attr,
        body_bg: Attr,
    ):
        var painter = Painter(self.rect)
        painter.fill(canvas, self.rect, String(" "), body_bg)
        if self.is_editor:
            self._paint_editor(canvas, focused)
            var bar_attr = Attr(BORDER_FOCUS, EDITOR_BG) if focused \
                else Attr(EDITOR_FG, EDITOR_BG)
            self._paint_v_scrollbar(canvas, painter, bar_attr)
            return
        for content_line_index in range(len(self.content)):
            if content_line_index >= self.rect.height():
                break
            _ = painter.put_text(
                canvas, Point(self.rect.a.x + 1, self.rect.a.y + content_line_index),
                self.content[content_line_index], content_attr,
            )

    # --- scroll bar geometry ----------------------------------------------
    # Both axes delegate to the reusable ``scrollbar`` primitive.
    # ``_v_scrollbar`` / ``_h_scrollbar`` are the single source of truth
    # for paint + hit-test + drag + track-jump; the public methods are
    # thin wrappers so existing callers (WindowManager mouse routing)
    # don't have to know the primitive exists.

    def _v_scrollbar(self) -> VScrollbar:
        """Vertical scrollbar value for this window's editor pane.

        Returns a degenerate bar (``bottom < top``) — and therefore
        ``metrics().present == False`` — when the window isn't an
        editor or is too short for a meaningful bar.

        ``visible`` is derived from ``editor.max_scroll_y`` so the bar
        reflects the *effective* scrollable range, not just buffer-row
        count vs. view height. Soft-wrap turns each buffer line into
        possibly many visual rows; without this, the bar's max_scroll
        is too small and wheel/drag get stuck before the wrapped tail
        scrolls into view.
        """
        var in_gutter = self.frameless and self.grid_bar and self.scroll_gutter > 0
        if not self.is_editor or (self.frameless and not in_gutter) \
                or self.rect.width() < 2 or self.rect.height() < 5:
            return VScrollbar(0, 0, -1, 0, 0, 0)
        var total = self.editor.buffer.line_count()
        var max_y = self.editor.max_scroll_y(self.editor_view())
        var visible = total - max_y
        if visible < 1:
            visible = 1
        # Framed: over the right border, between the corners. In the gutter:
        # the window's full height.
        var inset = 0 if in_gutter else 1
        return VScrollbar(
            self.rect.b.x - 1, self.rect.a.y + inset, self.rect.b.y - 1 - inset,
            total, visible, self.editor.scroll_y,
        )

    def _h_scrollbar(self) -> HScrollbar:
        """Horizontal scrollbar value. Any wrap mode and too-narrow
        windows produce a degenerate bar (``right < left``)."""
        if not self.is_editor or self.frameless or self.editor._is_wrapping() \
                or self.rect.width() < 14 or self.rect.height() < 2:
            return HScrollbar(0, 0, -1, 0, 0, 0)
        var pos_text = String(self.editor.selections[0].row + 1) \
            + String(":") + String(self.editor.selections[0].col + 1)
        var pos_x = self.rect.a.x + 4
        var pos_len = display_columns(pos_text)
        var bar_left = pos_x + pos_len + 1
        var bar_right = self.rect.b.x - 2
        # ``visible`` is derived from ``max_scroll_x`` (the same content-width
        # range ``clamp_scroll`` uses) — not the raw interior width — so the
        # bar is present exactly when the text overflows the gutters, the thumb
        # sizes to the visible text portion, and a drag/track-jump can reach the
        # last column. Mirrors ``_v_scrollbar``'s ``editor.max_scroll_y`` use.
        var total = self.editor.longest_line_width()
        var visible = total - self.editor.max_scroll_x(self.editor_view())
        if visible < 1:
            visible = 1
        return HScrollbar(
            self.rect.b.y - 1, bar_left, bar_right,
            total, visible, self.editor.scroll_x,
        )

    def _paint_v_scrollbar(
        self, mut canvas: Canvas, painter: Painter, border: Attr,
    ):
        """Vertical scroll bar overlaying the right ``│`` border."""
        self._v_scrollbar().paint(canvas, painter, border)

    def _paint_h_scrollbar(
        self, mut canvas: Canvas, painter: Painter, border: Attr,
    ):
        """Horizontal scroll bar + ``row:col`` indicator on the bottom border.

        Layout (after the ``└`` corner and the dirty-marker slot at ``a.x+2``):
        ``─ROW:COL─◄════════►─┘``. The ``◄░░░█░░►`` portion fills whatever
        space remains between the indicator and the right corner.
        """
        if self.rect.width() < 14 or self.rect.height() < 2:
            return
        var y = self.rect.b.y - 1
        var pos_text = String(self.editor.selections[0].row + 1) \
            + String(":") + String(self.editor.selections[0].col + 1)
        var pos_x = self.rect.a.x + 4
        _ = painter.put_text(canvas, Point(pos_x, y), pos_text, border)
        self._h_scrollbar().paint(canvas, painter, border)

    # --- scroll bar hit-testing & actions ---------------------------------
    # ``part`` codes: 0=none, 1=up/left arrow, 2=above/left of thumb,
    # 3=on thumb, 4=below/right of thumb, 5=down/right arrow.
    # The second tuple element is the track-relative offset of the click
    # for parts 2 / 3 / 4 — used as the drag anchor for thumb (3) and as
    # the jump target for the page areas (2, 4).

    def v_scrollbar_hit(self, point: Point) -> Tuple[Int, Int]:
        return self._v_scrollbar().hit(point)

    def h_scrollbar_hit(self, point: Point) -> Tuple[Int, Int]:
        return self._h_scrollbar().hit(point)

    def v_scroll_by(mut self, lines: Int):
        """Scroll the editor vertically by ``lines`` (negative = up). Cursor
        does not move; same convention as wheel scrolling."""
        if not self.is_editor: return
        var max_y = self.editor.max_scroll_y(self.editor_view())
        var scroll_y = self.editor.scroll_y + lines
        if scroll_y < 0: scroll_y = 0
        if scroll_y > max_y: scroll_y = max_y
        self.editor.scroll_y = scroll_y

    def h_scroll_by(mut self, cols: Int):
        if not self.is_editor: return
        var max_x = self.editor.max_scroll_x(self.editor_view())
        var scroll_x = self.editor.scroll_x + cols
        if scroll_x < 0: scroll_x = 0
        if scroll_x > max_x: scroll_x = max_x
        self.editor.scroll_x = scroll_x

    def v_scroll_to_track_pos(mut self, track_pos: Int):
        """Jump so the buffer row whose minimap projection falls at
        ``track_pos`` (track-relative, 0..track_h) sits centered in the
        editor view. Triggered by clicks in the page-up / page-down zones
        of the vertical scrollbar — the user gets a direct "go here, with
        a screen of context above and below" jump instead of paging."""
        if not self.is_editor: return
        self.editor.scroll_y = self._v_scrollbar().track_jump(track_pos)

    def h_scroll_to_track_pos(mut self, track_pos: Int):
        """Horizontal twin of :func:`v_scroll_to_track_pos` — clicking in
        the page-left / page-right zones jumps to that proportional column
        with the target column horizontally centered in the view."""
        if not self.is_editor: return
        self.editor.scroll_x = self._h_scrollbar().track_jump(track_pos)

    def v_drag_thumb_to(mut self, mouse_y: Int, drag_offset: Int):
        """Reposition ``scroll_y`` so the thumb's top sits at
        ``mouse_y - drag_offset``. Used while dragging the v-thumb."""
        if not self.is_editor: return
        var bar = self._v_scrollbar()
        if not bar.metrics().present: return
        self.editor.scroll_y = bar.drag_to(mouse_y, drag_offset)
        self.editor.scroll_sub = 0
        self.editor.scroll_frac = 0.0

    def v_drag_thumb_to_f(mut self, mouse_y: Float64, drag_offset: Int):
        """Sub-cell variant for the native host: ``mouse_y`` is a fractional
        cell position. We turn the thumb's position into a [0, 1] track
        fraction and scroll proportionally through the smooth-scroll path —
        so a long file scrolls smoothly (sub-row, gliding) instead of
        jumping a whole thumb cell (~150 lines on a 10k-line file)."""
        if not self.is_editor: return
        var bar = self._v_scrollbar()
        var metrics = bar.metrics()
        if not metrics.present: return
        var denom = metrics.track_size - metrics.knob_size
        if denom <= 0: return
        var target = mouse_y - Float64(bar.top + 1) - Float64(drag_offset)
        var f = target / Float64(denom)
        if f < 0.0: f = 0.0
        if f > 1.0: f = 1.0
        self.editor.minimap_to(self.editor_view(), f)

    def h_drag_thumb_to(mut self, mouse_x: Int, drag_offset: Int):
        if not self.is_editor: return
        var bar = self._h_scrollbar()
        if not bar.metrics().present: return
        self.editor.scroll_x = bar.drag_to(mouse_x, drag_offset)

    def close_button_hit(self, point: Point) -> Bool:
        if self.frameless:
            return False
        return hit_close_button(Point(self.rect.a.x, self.rect.a.y), point)

    def maximize_button_hit(self, point: Point) -> Bool:
        # The `[▲]` / `[▼]` triplet sits one cell in from the right corner.
        if self.frameless:
            return False
        return point.y == self.rect.a.y and self.rect.b.x - 4 <= point.x and point.x <= self.rect.b.x - 2

    def title_bar_hit(self, point: Point) -> Bool:
        if self.frameless:
            return False
        return point.y == self.rect.a.y \
            and not self.close_button_hit(point) \
            and not self.maximize_button_hit(point)

    def title_text_hit(self, point: Point, display_title: String) -> Bool:
        """Whether ``point`` lands on the painted title label itself (the
        filename), not just anywhere on the top border row. Mirrors the
        centering math and width gate used to paint the editor title
        (``" " + display_title + " "`` centered via ``paint_window_title``,
        gated by ``rect.width() >= padded_len + 6``) and excludes the one
        cell of padding on each side, so the full-path tooltip arms only
        over the name the user is pointing at."""
        if self.frameless or point.y != self.rect.a.y:
            return False
        if len(display_title.as_bytes()) == 0:
            return False
        var padded_len = display_columns(String(" ") + display_title + String(" "))
        if self.rect.width() < padded_len + 6:
            return False
        var title_x = self.rect.a.x + (self.rect.width() - padded_len) // 2
        var name_start = title_x + 1
        var name_len = display_columns(display_title)
        return name_start <= point.x and point.x < name_start + name_len

    def resize_edges_hit(self, point: Point) -> Tuple[Bool, Bool, Bool]:
        """Which edges of the border ``point`` is on: ``(left, right, bottom)``.

        The top row is reserved for the title bar (drag-to-move), so it never
        counts as a resize edge — even at the top corners.
        """
        if self.frameless or point.y == self.rect.a.y:
            return (False, False, False)
        var left = (point.x == self.rect.a.x)
        var right = (point.x == self.rect.b.x - 1)
        var bottom = (point.y == self.rect.b.y - 1)
        return (left, right, bottom)


def compute_display_titles(windows: List[Window]) -> List[String]:
    """Return a parallel list of display titles for ``windows``. When
    two file-backed windows share a basename but have distinct paths,
    each colliding title is prefixed with its parent-directory
    component (``parent/file.py``) so they're distinguishable in the
    tab bar and on the title border. Non-file-backed windows (and
    windows with no resolvable parent component) keep their original
    title."""
    var titles = List[String](capacity=len(windows))
    var length = len(windows)
    for window_index in range(length):
        titles.append(windows[window_index].title)
    for window_index in range(length):
        if not windows[window_index].is_editor:
            continue
        ref path_i = windows[window_index].editor.file_path
        if len(path_i.as_bytes()) == 0:
            continue
        ref title_i = windows[window_index].title
        var collides = False
        for current_window_index in range(length):
            # Title first: it almost always differs, and that settles it.
            if window_index == current_window_index or not windows[current_window_index].is_editor \
                    or windows[current_window_index].title != title_i:
                continue
            ref path_j = windows[current_window_index].editor.file_path
            if len(path_j.as_bytes()) > 0 and path_j != path_i:
                collides = True
                break
        if not collides:
            continue
        var parent_dir = basename(parent_path(path_i))
        if len(parent_dir.as_bytes()) == 0 or parent_dir == String("/") \
                or parent_dir == String("."):
            continue
        titles[window_index] = parent_dir + String("/") + title_i
    return titles^


def _fit_title_path(path: String, max_cols: Int) -> String:
    """The full ``path`` if it fits in ``max_cols`` display columns,
    else its longest tail that fits behind a leading ``…`` ellipsis.

    The title bar centers ``" " + title + " "`` and only paints it when
    ``rect.width() >= display_columns(title) + 8``; callers pass
    ``rect.width() - 8`` as ``max_cols`` so the revealed path always
    clears that gate. The filename lives at the path's end, so we keep
    the tail (``…src/turbokod/window.mojo``) rather than the head."""
    if max_cols <= 0:
        return String("…")
    if display_columns(path) <= max_cols:
        return path
    return String("…") + tail_to_columns(path, max_cols - 1)


struct WindowManager(Movable):
    """Owns the open windows and their interaction state.

    ``windows`` is the **stable** list — its order is insertion order and
    never changes when focus shifts, so menu items / Ctrl+N bindings keyed
    on the index stay aligned across focus changes.

    ``z_order`` carries the actual painting / hit-test order: it's a list
    of indices into ``windows`` with the topmost window last. Focusing a
    window moves its index to the end of ``z_order`` only — ``windows``
    is untouched. The invariant ``z_order[-1] == focused`` holds whenever
    there is at least one window.
    """
    var windows: List[Window]
    var focused: Int
    var z_order: List[Int]
    var _dragging_index: Int
    var _resizing_index: Int
    var _editor_dragging_index: Int   # window index for in-body editor select-drag
    var _v_scrolling_index: Int       # window index, or -1: dragging the v-thumb
    var _h_scrolling_index: Int       # window index, or -1: dragging the h-thumb
    var _v_drag_offset: Int     # cell offset within the v-thumb at press time
    var _h_drag_offset: Int
    var _resize_left: Bool
    var _resize_right: Bool
    var _resize_bottom: Bool
    var _drag_dx: Int
    var _drag_dy: Int
    # Bare-hover tracker for the title bar's full-path reveal. ``-1``
    # means nothing is hovered; otherwise the index of the editor
    # window whose title *label* the pointer is currently over (and
    # whose ``editor.file_path`` is non-empty). While armed, ``paint``
    # swaps that window's centered title for its full path. Cleared on
    # any non-hover mouse event so a click reverts to the short title.
    var _title_hover_index: Int
    # The workspace last seen by ``fit_into`` — used to scale every
    # window's rect proportionally when the workspace changes (terminal
    # resize, side-panel toggle, …). Unset on a freshly-constructed
    # manager so the first ``fit_into`` falls back to the move-and-clip
    # path; ``note_workspace`` resets the baseline after a manual rect
    # assignment (session restore) so the next scale doesn't act on it.
    var _last_workspace: Rect
    var _has_last_workspace: Bool
    # A click on the close button of a window holding unsaved edits: the
    # window's index, left for the host to save or ask about (``-1``: none).
    var close_requested_index: Int
    var tabbed: Bool
    """Tabbed layout (``Desktop.host_tabs()`` or ``tv_frame()``: the
    native app's macOS-style, Mac OS 9 and Turbo Vision looks): every
    window is frameless and fills the workspace; only the focused one
    paints.
    ``fit_into`` applies it, and undoes it when it's switched off."""
    var scroll_gutter: Int
    """Columns each tabbed window keeps clear at its right for a scroll
    bar (see ``Window.scroll_gutter``)."""
    var grid_bar: Bool
    """Tabbed windows paint their own scroll bar in the gutter (see
    ``Window.grid_bar``)."""
    var code_scale_x: Int
    var code_scale_y: Int
    """Every window's ``Window.code_scale_x`` / ``_y``."""

    def __init__(out self):
        self.windows = List[Window]()
        self.focused = -1
        self.z_order = List[Int]()
        self._dragging_index = -1
        self._resizing_index = -1
        self._editor_dragging_index = -1
        self._v_scrolling_index = -1
        self._h_scrolling_index = -1
        self._v_drag_offset = 0
        self._h_drag_offset = 0
        self._resize_left = False
        self._resize_right = False
        self._resize_bottom = False
        self._drag_dx = 0
        self._drag_dy = 0
        self._title_hover_index = -1
        self._last_workspace = Rect.empty()
        self._has_last_workspace = False
        self.close_requested_index = -1
        self.tabbed = False
        self.scroll_gutter = 0
        self.grid_bar = False
        self.code_scale_x = SCALE_ONE
        self.code_scale_y = SCALE_ONE

    def set_code_scale(mut self, scale_x: Int, scale_y: Int):
        """The code font's cell, in thousandths of the screen's."""
        self.code_scale_x = scale_x
        self.code_scale_y = scale_y
        for ref window in self.windows:
            window.code_scale_x = scale_x
            window.code_scale_y = scale_y

    def add(mut self, var window: Window):
        window.code_scale_x = self.code_scale_x
        window.code_scale_y = self.code_scale_y
        self.windows.append(window^)
        var index = len(self.windows) - 1
        self.z_order.append(index)
        self.focused = index

    def fit_into(mut self, workspace: Rect):
        """Reflow every window into ``workspace`` after it changes.

        The workspace changes for three reasons: terminal resize, a side
        panel (file tree / debug pane) toggling, or a session restore
        rewriting rects from saved positions. The first two should
        preserve the user's layout — two windows tiled side by side
        covering the screen must still cover it after the terminal grows
        — so each non-maximized window's rect is scaled proportionally
        when the workspace differs from the last one seen.

        Crucially, the scale is computed from a **baseline** per window
        (``_baseline_rect`` in ``_baseline_ws``) rather than from the
        window's current rect. This makes shrink-then-grow round trips
        lossless: scaling from the original baseline straight to the
        new workspace dodges the rounding error that would accumulate
        across two integer rescales. The baseline is rebased only when
        a user action (drag, edge resize, maximize toggle, …) changes
        the rect between paints; we detect that by comparing the
        current rect against ``_last_observed_rect`` (the rect at the
        end of the previous pass), and only inside the
        workspace-unchanged branch — a rect that changed because of a
        workspace transition must not pollute the baseline.

        Maximized windows pin to the new workspace; their
        ``_restore_rect`` is scaled along with the workspace so
        un-maximizing after a resize lands proportionally.

        The very first call has no baseline yet (a freshly-constructed
        manager whose windows were created in some unknown workspace),
        so it falls back to a clip-and-move pass that only resizes when
        a window is larger than the workspace along an axis. After that
        pass the baseline is seeded from the resulting rects.

        After fitting, every editor window's scroll offsets get clamped
        against its (possibly resized) interior — a window that was
        scrolled right while narrow must not leave leading text wedged
        off-screen once it's wide enough that the scrollbar disappears.
        """
        self._apply_tabbed(workspace)
        if not self._has_last_workspace:
            self._clip_into(workspace)
            for ref window in self.windows:
                window._baseline_rect = window.rect
                window._baseline_ws = workspace
                window._has_baseline = True
                window._last_observed_rect = window.rect
        elif self._last_workspace != workspace:
            var previous_ws = self._last_workspace
            self._scale_from_baselines(previous_ws, workspace)
        else:
            self._rebase_user_changes(workspace)
        # Always clamp scrolls: layout might be unchanged but a buffer
        # could have shrunk underneath us between paints.
        for ref window in self.windows:
            if window.is_editor:
                window.editor.clamp_scroll(window.editor_view())
        self._last_workspace = workspace
        self._has_last_workspace = True

    def _apply_tabbed(mut self, workspace: Rect):
        for ref window in self.windows:
            window.scroll_gutter = self.scroll_gutter if self.tabbed else 0
            window.grid_bar = self.grid_bar and self.tabbed
            if self.tabbed:
                if not window.frameless:
                    window.frameless = True
                    window._tab_maximized = not window.is_maximized
                    if not window.is_maximized:
                        window.toggle_maximize(workspace)
                window.rect = workspace
            elif window.frameless:
                window.frameless = False
                if window._tab_maximized and window.is_maximized:
                    window.toggle_maximize(workspace)
                window._tab_maximized = False

    def note_workspace(mut self, workspace: Rect):
        """Reset the workspace + every window's baseline without touching
        any rect.

        Called by the desktop after it has manually assigned rects to
        windows (e.g. session restore) so that the next ``fit_into``
        doesn't see the workspace as "changed since last time" and
        scale the just-restored positions away. Re-seeding the per-
        window baselines here means subsequent terminal resizes scale
        from the restored layout instead of from whatever baseline was
        cached pre-restore.
        """
        self._last_workspace = workspace
        self._has_last_workspace = True
        for ref window in self.windows:
            window._baseline_rect = window.rect
            window._baseline_ws = workspace
            window._has_baseline = True
            window._last_observed_rect = window.rect

    def _clip_into(mut self, workspace: Rect):
        """Move-and-clip fallback used on the first ``fit_into`` call,
        before there's a baseline workspace to scale relative to.

        Movement is preferred over resizing: a window only shrinks when
        it's larger than the workspace along an axis. Maximized windows
        pin to the workspace.
        """
        for ref window in self.windows:
            if window.is_maximized:
                window.rect = workspace
            else:
                var w = window.rect.width()
                var height = window.rect.height()
                var ws_w = workspace.width()
                var ws_h = workspace.height()
                if w > ws_w: w = ws_w
                if height > ws_h: height = ws_h
                var ax = window.rect.a.x
                var ay = window.rect.a.y
                if ax < workspace.a.x: ax = workspace.a.x
                if ay < workspace.a.y: ay = workspace.a.y
                if ax + w > workspace.b.x: ax = workspace.b.x - w
                if ay + height > workspace.b.y: ay = workspace.b.y - height
                window.rect = _fit_min_in_workspace(
                    Rect(ax, ay, ax + w, ay + height), workspace,
                )

    def _scale_from_baselines(mut self, previous_ws: Rect, new_ws: Rect):
        """Workspace just changed. Scale every non-maximized window's
        rect from its own baseline pair to ``new_ws``; pin maximized
        windows to ``new_ws`` and proportionally scale their
        ``_restore_rect``. Baselines are not touched here — they are
        the source of truth for the *next* resize.

        Windows whose baseline workspace is empty (created between the
        manager's first ``fit_into`` and now) inherit the previous
        workspace as a fallback baseline so they still scale sensibly
        on this transition.
        """
        for ref window in self.windows:
            if not window._has_baseline:
                window._baseline_rect = window.rect
                window._baseline_ws = previous_ws
                window._has_baseline = True
            var base_ws = window._baseline_ws
            if base_ws.width() <= 0 or base_ws.height() <= 0:
                base_ws = previous_ws
            if window.is_maximized:
                window.rect = new_ws
                window._restore_rect = _scale_rect(
                    window._restore_rect, base_ws, new_ws,
                )
            else:
                window.rect = _scale_rect(
                    window._baseline_rect, base_ws, new_ws,
                )
            window._last_observed_rect = window.rect

    def _rebase_user_changes(mut self, workspace: Rect):
        """Workspace unchanged since last pass. Any window whose rect
        differs from ``_last_observed_rect`` was mutated by user action
        (drag, edge resize, maximize toggle, new-window insertion) —
        capture its new rect as the baseline for the next workspace
        change. Untouched windows have their baseline left alone so
        round-trip resizes can still scale from their original
        precision-preserving anchor.
        """
        for ref window in self.windows:
            if window.rect != window._last_observed_rect:
                window._baseline_rect = window.rect
                window._baseline_ws = workspace
                window._has_baseline = True
            elif not window._has_baseline:
                window._baseline_rect = window.rect
                window._baseline_ws = workspace
                window._has_baseline = True
            window._last_observed_rect = window.rect


    def shown(self, index: Int) -> Bool:
        """Whether window ``index`` is one ``paint`` draws: every window
        when they overlap, only the top one when they are tabs — the
        others are open but out of sight, and what only matters on screen
        (syntax colors, the change gutter) can wait for them."""
        if not self.tabbed:
            return True
        return len(self.z_order) > 0 \
            and self.z_order[len(self.z_order) - 1] == index

    def focus_by_index(mut self, index: Int):
        """Focus window ``index`` and raise it to the top of the z-order.

        Out-of-range indices are silently ignored — useful for stale menu
        clicks where the window has just been closed. ``windows`` itself
        is *not* reordered (so keyboard shortcuts and menu indices stay
        stable across focus changes); only ``z_order`` updates.
        """
        if index < 0 or index >= len(self.windows):
            return
        self.focused = index
        self._raise_in_z(index)

    def rotate_focus(mut self, forward: Bool):
        """Cycle focus to the next (forward) or previous window in the
        stable insertion order. No-op when there are 0 or 1 windows.
        Stable order — not z-order — keeps rotation predictable: the
        sequence is always the same as the numbered window labels."""
        var length = len(self.windows)
        if length <= 1:
            return
        var current = self.focused
        if current < 0 or current >= length:
            current = 0
        var step = 1 if forward else length - 1
        var next_index = (current + step) % length
        self.focused = next_index
        self._raise_in_z(next_index)

    def close_focused(mut self) -> Bool:
        """Close the focused window. Focus moves to whichever window was
        next-most-recently focused (the new top of ``z_order``); ``-1`` when
        the last window is closed. Returns True if a window was closed.
        """
        return self.close_by_index(self.focused)

    def close_by_index(mut self, index: Int) -> Bool:
        """Close an arbitrary window by index (not necessarily the focused
        one). Used by least-recently-used eviction. Focus is preserved on
        whatever window was focused before — its index is shifted down by
        one if it sat above ``index`` — unless ``index`` *was* the focused
        window, in which case focus falls to the new top of ``z_order``.
        Returns True if a window was closed.
        """
        if index < 0 or index >= len(self.windows):
            return False
        var was_focused = self.focused
        self.windows[index].release()
        _ = self.windows.pop(index)
        var new_z = List[Int]()
        for ref window_number in self.z_order:
            var v = window_number
            if v == index:
                continue
            if v > index:
                v = v - 1
            new_z.append(v)
        self.z_order = new_z^
        if was_focused == index:
            if len(self.z_order) > 0:
                self.focused = self.z_order[len(self.z_order) - 1]
            else:
                self.focused = -1
        elif was_focused > index:
            self.focused = was_focused - 1
        else:
            self.focused = was_focused
        return True

    def maximize_all(mut self, workspace: Rect):
        """Maximize every window into ``workspace``. Each window's pre-max
        rect is preserved in ``_restore_rect`` so ``restore_all`` can undo."""
        for ref window in self.windows:
            if not window.is_maximized:
                window.toggle_maximize(workspace)

    def restore_all(mut self):
        """Drop every window out of maximized mode, back to its pre-max rect."""
        for ref window in self.windows:
            if window.is_maximized:
                window.rect = window._restore_rect
                window.is_maximized = False

    def focused_is_editor(self) -> Bool:
        if self.focused < 0 or self.focused >= len(self.windows):
            return False
        return self.windows[self.focused].is_editor

    def check_external_changes(mut self) raises -> List[Int]:
        """Re-stat every file-backed editor window and react to any
        out-of-band write. Returns the list of window indices whose
        merge produced conflicts — the host opens a diff view for
        each. Clean reloads and clean 3-way merges happen silently and
        are not surfaced.
        """
        var conflicts = List[Int]()
        for window_index in range(len(self.windows)):
            if not self.windows[window_index].is_editor:
                continue
            var status = self.windows[window_index].editor.check_for_external_change()
            if status == EXT_CHANGE_CONFLICT:
                conflicts.append(window_index)
        return conflicts^

    def _raise_in_z(mut self, index: Int):
        """Move ``index`` to the end of ``z_order`` (making it the topmost
        window in the paint stack)."""
        var new_z = List[Int]()
        for ref window_number in self.z_order:
            if window_number != index:
                new_z.append(window_number)
        new_z.append(index)
        self.z_order = new_z^

    def paint(
        self, mut canvas: Canvas,
        subdued: List[Bool] = List[Bool](),
        windows_active: Bool = True,
    ):
        """Paint every window in z-order. ``subdued[i]`` toggles the
        dim-chrome style for ``windows[i]`` — the caller (Desktop)
        decides the policy (out-of-project, in a venv, …). An empty
        list means "no window is subdued." ``windows_active=False``
        forces every window to paint as unfocused — used when a
        docked pane (file tree, debug pane, terminal pane) is the
        keyboard-live widget, so the editor border / scrollbar tint
        matches actual focus."""
        var titles = compute_display_titles(self.windows)
        # Tabbed: every window covers the workspace, so only the top one
        # is visible.
        var first = len(self.z_order) - 1 if self.tabbed else 0
        if first < 0:
            first = 0
        for z_index in range(first, len(self.z_order)):
            var window_index = self.z_order[z_index]
            var sub = subdued[window_index] if window_index < len(subdued) else False
            var is_focused = windows_active and (window_index == self.focused)
            var title = titles[window_index]
            # While the pointer is over this window's title label,
            # reveal the file's full path in place of the centered
            # short name (armed in ``handle_mouse``; only file-backed
            # editors arm). The title is centered, so the binding
            # constraint is the wider of the two chrome zones it must
            # clear: the right-corner number/maximize indicator
            # (``<number>=[▲]`` → ``number_len + 5`` cells) beats the 3-cell
            # close button at the left. Reserving that on *each* side
            # (plus the 2 framing spaces ``paint_window_title`` adds)
            # keeps the centered path from being overpainted by the
            # indicator; longer paths tail-truncate with a leading
            # ``…`` so the filename end stays visible.
            if window_index == self._title_hover_index and self.windows[window_index].is_editor:
                var path = self.windows[window_index].editor.file_path
                if len(path.as_bytes()) > 0:
                    var number_len = display_columns(String(window_index + 1))
                    var max_cols = self.windows[window_index].rect.width() \
                        - 2 * (number_len + 5) - 2
                    title = _fit_title_path(path, max_cols)
            self.windows[window_index].paint(
                canvas, title, is_focused, window_index + 1, sub,
            )

    def handle_key(mut self, event: Event) -> Bool:
        """Forward a key event to the focused window's editor (if it has one)."""
        if 0 <= self.focused and self.focused < len(self.windows):
            return self.windows[self.focused].handle_key(event)
        return False

    def handle_mod_key(mut self, event: Event) -> Bool:
        """Forward a bare-modifier transition (``EVENT_MOD_KEY``) to the
        focused editor. The editor uses this to drive its Alt-tap and
        column-mode state machines; non-editor windows ignore it."""
        if 0 <= self.focused and self.focused < len(self.windows):
            return self.windows[self.focused].handle_mod_key(event)
        return False

    def handle_mouse(mut self, event: Event, workspace: Rect) -> Bool:
        if event.kind != EVENT_MOUSE:
            return False
        # Wheel events: scroll the editor under the cursor (top-most hit).
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if not event.pressed:
                return True
            self._title_hover_index = -1
            var z_index = len(self.z_order) - 1
            while z_index >= 0:
                var window_index = self.z_order[z_index]
                if self.windows[window_index].rect.contains(event.pos):
                    return self.windows[window_index].handle_mouse_in_body(event)
                z_index -= 1
            return True
        # Bare hover (button=NONE, motion=True under xterm 1003 mode):
        # forward to the editor body of whichever window the pointer is
        # over so it can drive minimap-tooltip state. Don't touch focus
        # or z-order — the user hasn't clicked. Editors not under the
        # pointer have their hover state cleared so a stale tooltip
        # doesn't linger after the pointer crosses a border.
        if event.button == MOUSE_BUTTON_NONE:
            var k2 = len(self.z_order) - 1
            var hit = -1
            while k2 >= 0:
                var i2 = self.z_order[k2]
                if self.windows[i2].rect.contains(event.pos):
                    hit = i2
                    break
                k2 -= 1
            for window_index in range(len(self.windows)):
                if self.windows[window_index].is_editor and window_index != hit:
                    self.windows[window_index].editor.clear_tooltip()
            # Title-bar full-path reveal: arm only when the pointer is
            # on the topmost window's title *label* (the filename itself,
            # not the whole title row) AND that window is a file-backed
            # editor. ``paint`` swaps the short title for the full path
            # while armed. The body forwards to handle_mouse_in_body
            # below for minimap-hover state, so the two trackers stay
            # independent.
            self._title_hover_index = -1
            if hit >= 0 and self.windows[hit].is_editor \
                    and len(self.windows[hit].editor.file_path.as_bytes()) > 0:
                var titles = compute_display_titles(self.windows)
                if self.windows[hit].title_text_hit(event.pos, titles[hit]):
                    self._title_hover_index = hit
            if hit >= 0 and self.windows[hit].is_editor:
                _ = self.windows[hit].handle_mouse_in_body(event)
            return True
        # Right-click: forward the press to whichever editor body the
        # pointer is over so it can stamp a context-menu request (e.g.
        # the breakpoint-edit dialog on a gutter dot). Don't touch focus
        # or z-order — the resulting modal doesn't depend on focus and
        # silently re-stacking on every right-click would be surprising.
        if event.button == MOUSE_BUTTON_RIGHT:
            if not event.pressed:
                return True
            self._title_hover_index = -1
            var k3 = len(self.z_order) - 1
            while k3 >= 0:
                var i3 = self.z_order[k3]
                if self.windows[i3].rect.contains(event.pos):
                    return self.windows[i3].handle_mouse_in_body(event)
                k3 -= 1
            return True
        if event.button != MOUSE_BUTTON_LEFT:
            return False
        # Any left-button activity (press, drag, release) reverts the
        # title to its short name. Bare hover re-arms the path reveal
        # on the next motion.
        self._title_hover_index = -1
        if event.pressed and not event.motion:
            return self._handle_press(event, workspace)
        elif event.pressed and event.motion:
            return self._handle_motion(event, workspace)
        else:
            self._dragging_index = -1
            self._resizing_index = -1
            self._editor_dragging_index = -1
            self._v_scrolling_index = -1
            self._h_scrolling_index = -1
            self._resize_left = False
            self._resize_right = False
            self._resize_bottom = False
            return True

    def _handle_press(mut self, event: Event, workspace: Rect) -> Bool:
        # Hit-test top-down using ``z_order`` (last entry = topmost window).
        var clicked = -1
        var z_index = len(self.z_order) - 1
        while z_index >= 0:
            var window_index = self.z_order[z_index]
            if self.windows[window_index].rect.contains(event.pos):
                clicked = window_index
                break
            z_index -= 1
        if clicked < 0:
            return False
        self.focused = clicked
        self._raise_in_z(clicked)
        if self.windows[self.focused].close_button_hit(event.pos):
            if self.windows[self.focused].is_editor \
                    and self.windows[self.focused].editor.dirty:
                self.close_requested_index = self.focused
            else:
                _ = self.close_focused()
            return True
        if self.windows[self.focused].maximize_button_hit(event.pos):
            self.windows[self.focused].toggle_maximize(workspace)
            return True
        # Scroll bars overlay the right and bottom borders, so hit-test them
        # before the resize-edge check.
        if self.windows[self.focused].is_editor:
            var vertical_hit = self.windows[self.focused].v_scrollbar_hit(event.pos)
            if vertical_hit[0] != 0:
                if vertical_hit[0] == 1:
                    self.windows[self.focused].v_scroll_by(-1)
                elif vertical_hit[0] == 5:
                    self.windows[self.focused].v_scroll_by(1)
                elif vertical_hit[0] == 2 or vertical_hit[0] == 4:
                    self.windows[self.focused].v_scroll_to_track_pos(vertical_hit[1])
                else:  # 3 — on thumb
                    self._v_scrolling_index = self.focused
                    self._v_drag_offset = vertical_hit[1]
                return True
            var horizontal_hit = self.windows[self.focused].h_scrollbar_hit(event.pos)
            if horizontal_hit[0] != 0:
                if horizontal_hit[0] == 1:
                    self.windows[self.focused].h_scroll_by(-1)
                elif horizontal_hit[0] == 5:
                    self.windows[self.focused].h_scroll_by(1)
                elif horizontal_hit[0] == 2 or horizontal_hit[0] == 4:
                    self.windows[self.focused].h_scroll_to_track_pos(horizontal_hit[1])
                else:
                    self._h_scrolling_index = self.focused
                    self._h_drag_offset = horizontal_hit[1]
                return True
        var edges = self.windows[self.focused].resize_edges_hit(event.pos)
        if edges[0] or edges[1] or edges[2]:
            self._resizing_index = self.focused
            self._resize_left = edges[0]
            self._resize_right = edges[1]
            self._resize_bottom = edges[2]
            return True
        if self.windows[self.focused].title_bar_hit(event.pos):
            self._dragging_index = self.focused
            self._drag_dx = event.pos.x - self.windows[self.focused].rect.a.x
            self._drag_dy = event.pos.y - self.windows[self.focused].rect.a.y
            return True
        # Body click — forward to the editor (if any). A True return means the
        # editor consumed it and we should treat subsequent motion as a drag-
        # extend on the same editor.
        if self.windows[self.focused].handle_mouse_in_body(event):
            self._editor_dragging_index = self.focused
        return True

    def _handle_motion(mut self, event: Event, workspace: Rect) -> Bool:
        if self._dragging_index >= 0:
            var width = self.windows[self._dragging_index].rect.width()
            var height = self.windows[self._dragging_index].rect.height()
            var new_x = event.pos.x - self._drag_dx
            var new_y = event.pos.y - self._drag_dy
            if new_x < workspace.a.x: new_x = workspace.a.x
            if new_y < workspace.a.y: new_y = workspace.a.y
            if new_x + width > workspace.b.x: new_x = workspace.b.x - width
            if new_y + height > workspace.b.y: new_y = workspace.b.y - height
            self.windows[self._dragging_index].rect = Rect(new_x, new_y, new_x + width, new_y + height)
            self.windows[self._dragging_index].is_maximized = False
            return True
        if self._resizing_index >= 0:
            var rect = self.windows[self._resizing_index].rect
            var ax = rect.a.x
            var ay = rect.a.y
            var right = rect.b.x
            var by = rect.b.y
            if self._resize_left:
                ax = event.pos.x
                if ax < workspace.a.x: ax = workspace.a.x
                if right - ax < MIN_WINDOW_W: ax = right - MIN_WINDOW_W
            if self._resize_right:
                right = event.pos.x + 1
                if right > workspace.b.x: right = workspace.b.x
                if right - ax < MIN_WINDOW_W: right = ax + MIN_WINDOW_W
            if self._resize_bottom:
                by = event.pos.y + 1
                if by > workspace.b.y: by = workspace.b.y
                if by - ay < MIN_WINDOW_H: by = ay + MIN_WINDOW_H
            self.windows[self._resizing_index].rect = Rect(ax, ay, right, by)
            self.windows[self._resizing_index].is_maximized = False
            return True
        if self._v_scrolling_index >= 0:
            self.windows[self._v_scrolling_index].v_drag_thumb_to(
                event.pos.y, self._v_drag_offset,
            )
            return True
        if self._h_scrolling_index >= 0:
            self.windows[self._h_scrolling_index].h_drag_thumb_to(
                event.pos.x, self._h_drag_offset,
            )
            return True
        if self._editor_dragging_index >= 0:
            return self.windows[self._editor_dragging_index].handle_mouse_in_body(event)
        return False

    def v_scroll_dragging(self) -> Bool:
        """True while a vertical-scrollbar thumb drag is in progress (set by
        the press hit-test, cleared on release). The native host polls this
        after a mouse-down to decide whether to route subsequent motion
        through the sub-cell ``v_scroll_drag_to_f`` path."""
        return self._v_scrolling_index >= 0

    def v_scroll_drag_to_f(mut self, mouse_y: Float64) -> Bool:
        """Continue the in-progress v-thumb drag at a sub-cell pointer Y.
        Returns False when no v-drag is active."""
        if self._v_scrolling_index < 0:
            return False
        self.windows[self._v_scrolling_index].v_drag_thumb_to_f(
            mouse_y, self._v_drag_offset,
        )
        return True
