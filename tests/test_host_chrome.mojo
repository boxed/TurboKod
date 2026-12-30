"""Framework chrome the host draws in its look (``Canvas.host_draws_chrome``,
``HostItem``): scroll bars hand themselves to the host in the macOS-style
and Mac OS 9 looks, keep their hit-testing, and stay cells anywhere else.
The split divider's half lives in ``test_split_area.mojo``.

Shared fixtures live in ``tests/support.mojo`` and
``scripts/run_tests.sh`` runs every suite.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.canvas import (
    Canvas, HOST_HSCROLL, HOST_IMAGE, HOST_SURFACE_MAIN, HOST_SURFACE_SETTINGS,
    HOST_VSCROLL, HostItem, SCALE_ONE,
)
from turbokod.cell import Cell
from turbokod.cell import FONT_TERMINAL, FONT_UI
from turbokod.colors import Attr, BLACK, BLUE, WHITE, default_attr
from turbokod.grid_frame import GridFrame
from turbokod.desktop import Desktop
from turbokod.geometry import Point, Rect
from turbokod.painter import Painter
from turbokod.scrollbar import HScrollbar, ScrollBarArea, VScrollbar

from support import setup_test_env


def test_vertical_bar_becomes_a_host_item_where_the_host_draws() raises:
    var canvas = Canvas(20, 12)
    canvas.host_draws_chrome = True
    # 100 rows, 10 visible, scrolled to 45: a bar down column 19.
    var bar = VScrollbar(19, 1, 10, 100, 10, 45)
    var attr = Attr(WHITE, BLACK)
    bar.paint(canvas, Painter(canvas.bounds()), attr)
    assert_equal(len(canvas.host_items), 1)
    ref it = canvas.host_items[0]
    assert_equal(it.kind, HOST_VSCROLL)
    assert_equal(it.x, 19000)
    assert_equal(it.y, 1000)
    assert_equal(it.h, 10000)
    # The thumb span is the core's, which hit-testing still answers from.
    var metrics = bar.metrics()
    assert_equal(it.knob_a, (2 + metrics.knob_off) * 1000)
    assert_equal(it.knob_b, it.knob_a + metrics.knob_size * 1000)
    assert_equal(canvas.get(19, 1).glyph, String(" "))
    assert_equal(canvas.get(19, 2 + metrics.knob_off).glyph, String(" "))
    assert_equal(bar.hit(Point(19, 1))[0], 1)
    assert_equal(bar.hit(Point(19, 2 + metrics.knob_off))[0], 3)


def test_horizontal_bar_becomes_a_host_item() raises:
    var canvas = Canvas(30, 5)
    canvas.host_draws_chrome = True
    var bar = HScrollbar(4, 2, 21, 200, 20, 0)
    bar.paint(canvas, Painter(canvas.bounds()), Attr(WHITE, BLACK))
    assert_equal(len(canvas.host_items), 1)
    assert_equal(canvas.host_items[0].kind, HOST_HSCROLL)
    assert_equal(canvas.host_items[0].w, 20000)
    assert_equal(canvas.host_items[0].knob_a, 3000)


def test_bars_stay_cells_without_a_host_or_when_clipped() raises:
    var plain = Canvas(20, 12)
    var bar = VScrollbar(19, 1, 10, 100, 10, 0)
    bar.paint(plain, Painter(plain.bounds()), Attr(WHITE, BLACK))
    assert_equal(len(plain.host_items), 0)
    assert_equal(plain.get(19, 1).glyph, String("▲"))
    # Half the bar under another window: the host can't draw a part of a
    # bar, so the cells do.
    var canvas = Canvas(20, 12)
    canvas.host_draws_chrome = True
    bar.paint(canvas, Painter(Rect(0, 0, 20, 6)), Attr(WHITE, BLACK))
    assert_equal(len(canvas.host_items), 0)
    assert_equal(canvas.get(19, 1).glyph, String("▲"))


def test_frame_canvas_hands_chrome_to_the_host_only_in_its_looks() raises:
    var desktop = Desktop()
    assert_false(desktop.frame_canvas(10, 10).host_draws_chrome)
    # The terminal frontends never own the menu, whatever the setting.
    desktop.config.platinum_ui = True
    assert_false(desktop.frame_canvas(10, 10).host_draws_chrome)
    desktop.host_owns_menu = True
    assert_true(desktop.frame_canvas(10, 10).host_draws_chrome)
    desktop.config.platinum_ui = False
    desktop.config.native_ui = True
    assert_true(desktop.frame_canvas(10, 10).host_draws_chrome)
    desktop.config.native_ui = False
    assert_false(desktop.frame_canvas(10, 10).host_draws_chrome)


def test_platinum_bars_are_two_cells_and_hit_across_both() raises:
    """A Platinum scroll bar is 16 points, two cells: ``ScrollBarArea``
    puts it two columns in, the host item is two cells wide, and a press
    on either column is the bar's."""
    var desktop = Desktop()
    desktop.host_owns_menu = True
    desktop.config.platinum_ui = True
    var c = desktop.frame_canvas(20, 12)
    assert_equal(c.scroll_bar_cells, 2)
    desktop.config.platinum_ui = False
    desktop.config.native_ui = True
    assert_equal(desktop.frame_canvas(20, 12).scroll_bar_cells, 1)
    var area = ScrollBarArea()
    area.paint(c, Rect(0, 0, 20, 12), 100, 0, Attr(WHITE, BLACK))
    assert_equal(len(c.host_items), 1)
    assert_equal(c.host_items[0].x, 18000)
    assert_equal(c.host_items[0].w, 2000)
    for x in [18, 19]:
        assert_equal(area.bar.hit(Point(x, 0))[0], 1)
    assert_equal(area.bar.hit(Point(17, 0))[0], 0)
    # A sub-grid placed in it takes the thickness along.
    var g = Canvas(5, 5)
    g.inherit_chrome(c)
    assert_equal(g.scroll_bar_cells, 2)
    assert_true(g.host_draws_chrome)


def test_a_reused_frame_canvas_starts_blank() raises:
    """The host surfaces' canvases are kept between frames: the next one
    must start exactly as a fresh canvas would — blank cells in the UI
    font, no host items, origin at the corner — and track the size."""
    var desktop = Desktop()
    desktop.host_owns_menu = True
    desktop.config.native_ui = True
    desktop.set_area_scale(Int(FONT_TERMINAL), 1500, 2000)
    var c = desktop.take_frame_canvas(HOST_SURFACE_MAIN, 20, 6, True)
    assert_true(c.host_draws_chrome)
    assert_equal(c.scale_of(FONT_TERMINAL)[0], 1500)
    c.font = FONT_TERMINAL
    _ = c.put_text(Point(0, 0), String("dirty"), Attr(WHITE, BLUE), 20)
    VScrollbar(19, 1, 4, 100, 4, 0).paint(c, Painter(c.bounds()), Attr(WHITE, BLACK))
    assert_true(len(c.host_items) > 0)
    desktop.return_frame_canvas(HOST_SURFACE_MAIN, c^)
    desktop.config.native_ui = False
    var again = desktop.take_frame_canvas(HOST_SURFACE_MAIN, 20, 6, True)
    assert_equal(again.get(0, 0).glyph, String(" "))
    assert_true(again.get(0, 0).attr == default_attr())
    assert_equal(again.get(0, 0).font, FONT_UI)
    assert_equal(again.font, FONT_UI)
    assert_equal(len(again.host_items), 0)
    assert_false(again.host_draws_chrome)
    desktop.return_frame_canvas(HOST_SURFACE_MAIN, again^)
    var bigger = desktop.take_frame_canvas(HOST_SURFACE_MAIN, 30, 8, True)
    assert_equal(bigger.width, 30)
    assert_equal(bigger.height, 8)
    assert_equal(len(bigger.cells), 240)
    # A surface without area fonts keeps every scale at one.
    var chrome = desktop.take_frame_canvas(HOST_SURFACE_SETTINGS, 10, 4, False)
    assert_equal(chrome.scale_of(FONT_TERMINAL)[0], SCALE_ONE)


def test_grid_frame_begins_cleared_to_the_background() raises:
    var parent = Canvas(20, 10)
    parent.scroll_bar_cells = 2
    var f = GridFrame.empty(FONT_TERMINAL)
    var bg = Attr(WHITE, BLUE)
    var g = f.begin(parent, Rect(2, 3, 12, 7), bg)
    assert_equal(g.width, 10)
    assert_equal(g.height, 4)
    assert_equal(len(g.cells), 40)
    assert_equal(g.origin.x, 2)
    assert_equal(g.origin.y, 3)
    assert_equal(g.font, FONT_TERMINAL)
    assert_equal(g.scroll_bar_cells, 2)
    for ref cell in g.cells:
        assert_equal(cell.glyph, String(" "))
        assert_true(cell.attr == bg)
        assert_equal(cell.font, FONT_TERMINAL)


def _picture(x: Int, y: Int, w: Int, h: Int) -> HostItem:
    """A ``HOST_IMAGE`` over cells ``x, y`` .. ``x + w, y + h``."""
    return HostItem(
        HOST_IMAGE, x * SCALE_ONE, y * SCALE_ONE, w * SCALE_ONE, h * SCALE_ONE,
        False, False, y * SCALE_ONE, (y + h) * SCALE_ONE, default_attr(), 0,
        String("/p/shot.png"),
    )


def test_a_host_item_nothing_covers_shows_whole() raises:
    var canvas = Canvas(20, 10)
    canvas.add_host_item(_picture(2, 2, 6, 4))
    # Painting beside it doesn't touch it.
    _ = canvas.put_text(Point(0, 0), String("title"), default_attr(), 20)
    canvas.settle_host_items()
    assert_equal(len(canvas.host_items), 1)
    assert_equal(len(canvas.host_items[0].visible), 0)


def test_what_is_painted_over_a_host_item_stays_on_top() raises:
    """A popup painted after a picture covers it: the host draws the
    picture only where its cells weren't painted over."""
    var canvas = Canvas(20, 10)
    canvas.add_host_item(_picture(2, 2, 6, 4))
    # A popup over its right half, rows 3 and 4.
    canvas.fill(Rect(5, 3, 12, 5), String(" "), Attr(WHITE, BLUE))
    canvas.settle_host_items()
    assert_equal(len(canvas.host_items), 1)
    ref visible = canvas.host_items[0].visible
    # The top row whole, the left half of rows 3-4, the bottom row whole.
    assert_equal(len(visible), 3)
    assert_true(visible[0] == Rect(2000, 2000, 8000, 3000))
    assert_true(visible[1] == Rect(2000, 3000, 5000, 5000))
    assert_true(visible[2] == Rect(2000, 5000, 8000, 6000))
    var shown = 0
    for ref part in visible:
        shown += part.width() // SCALE_ONE * (part.height() // SCALE_ONE)
    assert_equal(shown, 24 - 6)


def test_a_host_item_painted_over_entirely_is_dropped() raises:
    var canvas = Canvas(20, 10)
    canvas.add_host_item(_picture(2, 2, 3, 2))
    canvas.add_host_item(_picture(10, 2, 3, 2))
    canvas.darken_rect(Rect(1, 1, 6, 5))
    canvas.set(11, 3, Cell(String("x"), default_attr()))
    canvas.settle_host_items()
    assert_equal(len(canvas.host_items), 1)
    assert_equal(canvas.host_items[0].x, 10000)
    # Around the one cell: the row above, either side of it, nothing below.
    assert_equal(len(canvas.host_items[0].visible), 3)


def test_a_sub_grids_host_items_are_covered_in_the_frame() raises:
    """A pane's grid at the screen's cell size is copied in: its items keep
    their place, what the grid painted over them still hides them, and so
    does what the frame paints over the pane later."""
    var parent = Canvas(20, 10)
    parent.add_host_item(_picture(0, 0, 2, 2))
    var f = GridFrame.empty(FONT_TERMINAL)
    var grid = f.begin(parent, Rect(4, 2, 14, 8), default_attr())
    # Items are placed from the grid's corner (4, 2): cells 5..9 and
    # 10..12 across, 3..5 down.
    grid.add_host_item(_picture(1, 1, 4, 2))
    grid.add_host_item(_picture(6, 1, 2, 2))
    grid.set(11, 4, Cell(String("x"), default_attr()))
    f.end(parent, grid^)
    # A dialog over the first picture's left column.
    parent.fill(Rect(0, 3, 6, 5), String(" "), Attr(WHITE, BLUE))
    parent.settle_host_items()
    assert_equal(len(parent.host_items), 3)
    assert_equal(len(parent.host_items[0].visible), 0)
    assert_equal(parent.host_items[1].x, 5000)
    assert_equal(len(parent.host_items[1].visible), 1)
    assert_true(parent.host_items[1].visible[0] == Rect(6000, 3000, 9000, 5000))
    assert_equal(parent.host_items[2].x, 10000)
    assert_equal(len(parent.host_items[2].visible), 2)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
