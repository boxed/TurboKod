"""Per-area fonts: code, terminal-like panes, debugger and UI each draw
their cells in a font slot, which the native host maps to a face.

Shared fixtures live in ``tests/support.mojo`` and
``scripts/run_tests.sh`` runs every suite.
"""

from std.testing import TestSuite, assert_equal, assert_true
from turbokod.canvas import Canvas, SCALE_ONE
from turbokod.claude_view import ClaudeView
from turbokod.highlight import GrammarRegistry
from turbokod.json import parse_json
from turbokod.scrollbar import ScrollBarArea
from turbokod.text_field import TextField
from turbokod.cell import Cell, FONT_CODE, FONT_DEBUGGER, FONT_TERMINAL, FONT_UI
from turbokod.colors import default_attr
from turbokod.config import (
    AREA_BUNDLED_FONT, CHICAGO_FONT, TurbokodConfig, _config_from_json,
    _config_to_json, chicago_font_label, default_font_label, same_as_font_label,
)
from turbokod.debug_pane import DebugPane
from turbokod.desktop import Desktop
from turbokod.grid_frame import GridFrame
from turbokod.events import Event, MOUSE_BUTTON_LEFT
from turbokod.geometry import Point, Rect
from turbokod.json import json_get_int
from turbokod.host_abi import CELL_WORDS, pack_canvas
from turbokod.settings import Settings
from turbokod.terminal_pane import TerminalPane
from turbokod.ui_tree import UINode
from turbokod.window import Window

from support import setup_test_env


def test_canvas_stamps_its_font_slot_on_what_it_writes() raises:
    var canvas = Canvas(10, 2)
    canvas.font = FONT_CODE
    _ = canvas.put_text(Point(0, 0), String("ab"), default_attr())
    canvas.set(5, 0, Cell(String("x"), default_attr(), 1))
    canvas.fill(Rect(0, 1, 2, 2), String("-"), default_attr())
    canvas.font = FONT_UI
    _ = canvas.put_text(Point(2, 0), String("c"), default_attr())
    assert_equal(Int(canvas.get(0, 0).font), Int(FONT_CODE))
    assert_equal(Int(canvas.get(1, 0).font), Int(FONT_CODE))
    assert_equal(Int(canvas.get(5, 0).font), Int(FONT_CODE))
    assert_equal(Int(canvas.get(0, 1).font), Int(FONT_CODE))
    assert_equal(Int(canvas.get(2, 0).font), Int(FONT_UI))
    # Recoloring keeps the slot of the glyph underneath.
    canvas.set_attr(0, 0, default_attr())
    canvas.darken_rect(Rect(1, 0, 2, 1))
    assert_equal(Int(canvas.get(0, 0).font), Int(FONT_CODE))
    assert_equal(Int(canvas.get(1, 0).font), Int(FONT_CODE))


def test_pack_canvas_carries_the_slot_beside_codepoint_and_width() raises:
    var canvas = Canvas(3, 1)
    canvas.font = FONT_DEBUGGER
    _ = canvas.put_text(Point(0, 0), String("é"), default_attr())
    var buf = List[UInt32](length=3 * CELL_WORDS, fill=UInt32(0))
    _ = pack_canvas(canvas, 3, 1, Int(buf.unsafe_ptr()), 3)
    assert_equal(Int(buf[0] & 0x1FFFFF), 0xE9)
    assert_equal(Int((buf[0] >> 21) & 0x7), Int(FONT_DEBUGGER))
    assert_equal(Int(buf[0] >> 24), 1)


def test_editor_text_paints_in_the_code_slot_inside_a_ui_frame() raises:
    var window = Window.editor_window(
        String("t"), Rect(0, 0, 20, 6), String("hello"),
    )
    var canvas = Canvas(20, 6)
    window.paint(canvas, String("t"), True, 1)
    assert_equal(Int(canvas.get(0, 0).font), Int(FONT_UI))   # border
    var interior = window.interior()
    var found = False
    for x in range(interior.a.x, interior.b.x):
        if canvas.get(x, interior.a.y).glyph == String("h"):
            assert_equal(Int(canvas.get(x, interior.a.y).font), Int(FONT_CODE))
            found = True
    assert_true(found)
    assert_equal(Int(canvas.font), Int(FONT_UI))   # restored


def test_area_fonts_round_trip_and_default_to_the_font() raises:
    var config = TurbokodConfig()
    config.font = String("Menlo")
    config.area_fonts[Int(FONT_TERMINAL)] = String(AREA_BUNDLED_FONT)
    var back = _config_from_json(_config_to_json(config))
    assert_equal(back.area_fonts[Int(FONT_TERMINAL)], String(AREA_BUNDLED_FONT))
    assert_equal(back.area_fonts[Int(FONT_DEBUGGER)], String(""))
    var desktop = Desktop()
    desktop.config = back.copy()
    assert_equal(desktop.area_font(Int(FONT_CODE)), String("Menlo"))   # the Font
    assert_equal(desktop.area_font(Int(FONT_TERMINAL)), String(""))   # bundled VGA
    assert_equal(desktop.area_font(Int(FONT_DEBUGGER)), String("Menlo"))
    assert_equal(desktop.area_font_label(Int(FONT_TERMINAL)), default_font_label())
    assert_equal(desktop.area_font_label(Int(FONT_DEBUGGER)), same_as_font_label())
    var v = desktop.font_version
    desktop.set_area_font(Int(FONT_DEBUGGER), chicago_font_label())
    assert_equal(desktop.config.area_fonts[Int(FONT_DEBUGGER)], String(CHICAGO_FONT))
    assert_true(desktop.font_version > v)
    desktop.set_area_font(Int(FONT_DEBUGGER), same_as_font_label())
    assert_equal(desktop.config.area_fonts[Int(FONT_DEBUGGER)], String(""))
    desktop.shutdown()


def test_the_retired_classic_font_reads_as_the_vga_font() raises:
    var config = _config_from_json(parse_json(String(
        '{"font": "Px437 IBM VGA 8x16", "font_terminal": "Px437 IBM VGA 8x16"}'
    )))
    assert_equal(config.font, String(""))
    assert_equal(config.area_fonts[Int(FONT_TERMINAL)], String(AREA_BUNDLED_FONT))


def test_turbo_vision_look_draws_its_ui_in_the_vga_font_at_its_ideal_size() raises:
    var desktop = Desktop()
    desktop.host_owns_menu = True             # the native app, Turbo Vision look
    desktop.config.font = String("Menlo")
    desktop.config.font_size = 20
    desktop.config.area_fonts[Int(FONT_UI)] = String("Monaco")
    assert_equal(desktop.cell_font(), String(""))
    assert_equal(desktop.cell_font_size(), 0)
    assert_equal(desktop.area_font(Int(FONT_UI)), String(""))
    assert_equal(desktop.area_font(Int(FONT_CODE)), String("Menlo"))
    desktop.config.native_ui = True           # the macOS look: the Font sets the cell
    assert_equal(desktop.cell_font(), String("Menlo"))
    assert_equal(desktop.cell_font_size(), 20)
    assert_equal(desktop.area_font(Int(FONT_UI)), String("Monaco"))
    desktop.shutdown()


def test_settings_chooses_fonts_by_searching() raises:
    var settings = Settings()
    settings.offer_native_ui = True
    var names = List[String]()
    names.append(default_font_label())
    names.append(String("Menlo"))
    names.append(String("Monaco"))
    names.append(String("Helvetica"))
    settings._font_names = names^
    # Turbo Vision look: no size, no UI font.
    assert_true(_has_key(settings._appearance_ui(), String("pick_font_2")))
    assert_true(not _has_key(settings._appearance_ui(), String("pick_font_0")))
    assert_true(not _has_key(settings._appearance_ui(), String("font_larger")))
    settings.config.native_ui = True
    assert_true(_has_key(settings._appearance_ui(), String("pick_font_0")))
    assert_true(_has_key(settings._appearance_ui(), String("font_larger")))
    settings.ui_act(String("pick_font_2"))
    assert_true(settings.font_chooser.active)
    assert_equal(len(settings.font_chooser.matched), 5)    # "Same as Font" + 4
    settings.font_chooser.ui_set(String("query"), String("mon"))
    assert_equal(len(settings.font_chooser.matched), 1)    # Monaco, any case
    settings.font_chooser.ui_act(String("choose"))
    settings.consume_font_chooser()
    assert_true(not settings.font_chooser.active)
    assert_equal(settings.area_font_choices[2], String("Monaco"))
    assert_true(settings.dirty)
    settings.ui_act(String("pick_font"))
    settings.font_chooser.ui_set(String("query"), String("helv"))
    settings.font_chooser.ui_act(String("choose"))
    settings.consume_font_chooser()
    assert_equal(settings.font_choice, String("Helvetica"))


def _half_size_terminal(mut canvas: Canvas):
    """A terminal font whose cells are half the screen's each way."""
    canvas.area_scale[2 * Int(FONT_TERMINAL)] = 500
    canvas.area_scale[2 * Int(FONT_TERMINAL) + 1] = 500


def test_a_grid_at_the_screens_cell_size_is_copied_in() raises:
    var canvas = Canvas(10, 4)
    var g = Canvas(3, 2)
    g.font = FONT_TERMINAL
    _ = g.put_text(Point(0, 1), String("abc"), default_attr())
    assert_equal(canvas.sub_grid_size(FONT_TERMINAL, Rect(2, 1, 5, 3))[0], 3)
    canvas.place_sub_grid(FONT_TERMINAL, Rect(2, 1, 5, 3), g^)
    assert_equal(len(canvas.sub_grids), 0)
    assert_equal(canvas.get(2, 2).glyph, String("a"))
    assert_equal(canvas.get(4, 2).glyph, String("c"))
    assert_equal(Int(canvas.get(2, 2).font), Int(FONT_TERMINAL))
    assert_equal(Int(canvas.get(2, 2).sub), 0)


def test_an_area_with_a_size_of_its_own_gets_a_sub_grid() raises:
    var canvas = Canvas(10, 4)
    _half_size_terminal(canvas)
    var rect = Rect(1, 1, 6, 3)
    var dims = canvas.sub_grid_size(FONT_TERMINAL, rect)
    assert_equal(dims[0], 10)    # twice as many, half the size
    assert_equal(dims[1], 4)
    assert_equal(canvas.sub_grid_size(FONT_CODE, rect)[0], 5)
    var g = Canvas(dims[0], dims[1])
    _ = g.put_text(Point(9, 3), String("z"), default_attr())
    canvas.place_sub_grid(FONT_TERMINAL, rect, g^)
    assert_equal(len(canvas.sub_grids), 1)
    assert_equal(canvas.sub_grids[0].cols, 10)
    assert_equal(canvas.sub_grids[0].cells[3 * 10 + 9].glyph, String("z"))
    assert_equal(Int(canvas.get(1, 1).sub), 1)
    assert_equal(Int(canvas.get(5, 2).sub), 1)
    assert_equal(Int(canvas.get(6, 2).sub), 0)
    # Whatever is painted over it later (a popup) stays on top.
    canvas.set(2, 1, Cell(String("x"), default_attr(), 1))
    assert_equal(Int(canvas.get(2, 1).sub), 0)
    var buf = List[UInt32](length=10 * 4 * CELL_WORDS, fill=UInt32(0))
    _ = pack_canvas(canvas, 10, 4, Int(buf.unsafe_ptr()), 40)
    var w0 = buf[(1 * 10 + 1) * CELL_WORDS]
    assert_equal(Int((w0 >> 26) & 0x3F), 1)
    assert_equal(Int((w0 >> 24) & 0x3), 1)
    canvas.clear()
    assert_equal(len(canvas.sub_grids), 0)


def test_a_terminal_pane_lays_out_its_grid_in_the_terminal_fonts_cells() raises:
    var pane = TerminalPane()
    pane.visible = True
    var panel = Rect(0, 0, 40, 12)
    var canvas = Canvas(40, 12)
    _half_size_terminal(canvas)
    pane.paint(canvas, panel)
    assert_equal(len(canvas.sub_grids), 1)
    assert_equal(canvas.misplaced_chrome, 0)
    var g = canvas.sub_grids[0].copy()
    assert_equal(pane.vt.cols(), g.cols)
    assert_equal(pane.vt.rows(), g.rows)
    assert_equal(g.cols, 2 * g.rect.width())
    assert_equal(g.rows, 2 * g.rect.height())
    # A click two-thirds into a screen cell is in that cell's second grid
    # column; the selection starts there.
    var at = Point(g.rect.a.x + 1, g.rect.a.y + 1)
    var event = Event.mouse_event(at, MOUSE_BUTTON_LEFT, True, False, 0, 1)
    event.fine = Point(at.x * 1000 + 700, at.y * 1000 + 200)
    assert_true(pane.handle_mouse(event, panel))
    assert_equal(pane.selection.selection_anchor_c, 3)
    var ge = pane.selection.grid_event(event)
    assert_equal(ge.pos.x, g.rect.a.x + 3)
    assert_equal(ge.pos.y, g.rect.a.y + 2)
    # A pos rewritten without its fine position maps from the cell's middle.
    var moved = event
    moved.pos = Point(at.x + 1, at.y)
    assert_equal(pane.selection.grid_event(moved).pos.x, g.rect.a.x + 5)


def test_a_grid_frame_paints_and_maps_in_its_own_coordinates() raises:
    var canvas = Canvas(20, 10)
    _half_size_terminal(canvas)
    var f = GridFrame.empty(FONT_TERMINAL)
    var g = f.begin(canvas, Rect(4, 2, 8, 5), default_attr())
    assert_true(f.grid == Rect(4, 2, 12, 8))    # 8 x 6 cells from (4, 2)
    _ = g.put_text(Point(11, 7), String("q"), default_attr())
    f.end(canvas, g^)
    assert_equal(canvas.sub_grids[0].cells[5 * 8 + 7].glyph, String("q"))
    var event = Event.mouse_event(Point(5, 3), MOUSE_BUTTON_LEFT)
    event.fine = Point(5900, 3100)
    assert_true(f.map(event).pos == Point(4 + 3, 2 + 2))
    assert_true(f.contains(event))


def test_the_debug_panes_log_wraps_to_the_terminal_fonts_grid() raises:
    var pane = DebugPane()
    pane.visible = True
    var line = String("")
    for digit in range(110):
        line += String(digit % 10)
    pane.append_output(line + String("\n"))
    var canvas = Canvas(80, 20)
    pane.paint(canvas, Rect(0, 0, 80, 20))
    var narrow = len(pane.output.last_visual)
    var h = Canvas(80, 20)
    _half_size_terminal(h)
    pane.paint(h, Rect(0, 0, 80, 20))
    assert_equal(len(h.sub_grids), 1)
    assert_equal(h.misplaced_chrome, 0)
    assert_equal(Int(h.sub_grids[0].slot), Int(FONT_TERMINAL))
    assert_equal(narrow, 2)
    assert_equal(len(pane.output.last_visual), 1)


def test_chrome_is_drawn_in_the_ui_font_and_counted_when_misplaced() raises:
    """Framework chrome (inputs, scroll bars, split dividers) draws in the
    UI's font whatever slot the canvas is in, and painted into an area's
    content — a sub-grid included — it counts as ``misplaced_chrome``,
    which the frame's canvas collects."""
    var canvas = Canvas(30, 6)
    var field = TextField()
    field.set_text(String("ab"))
    field.paint(canvas, Rect(0, 0, 10, 1), False)
    assert_equal(canvas.misplaced_chrome, 0)
    canvas.font = FONT_TERMINAL
    field.paint(canvas, Rect(0, 1, 10, 2), False)
    assert_equal(Int(canvas.get(0, 1).font), Int(FONT_UI))
    assert_equal(Int(canvas.font), Int(FONT_TERMINAL))
    assert_equal(canvas.misplaced_chrome, 1)
    canvas.font = FONT_UI
    var frame = GridFrame.empty(FONT_TERMINAL)
    var grid = frame.begin(canvas, Rect(0, 2, 30, 6), default_attr())
    var bar = ScrollBarArea()
    bar.paint(grid, frame.grid, 50, 0, default_attr())
    frame.end(canvas, grid^)
    assert_equal(canvas.misplaced_chrome, 2)


def test_the_chat_draws_only_its_transcript_in_the_terminal_font() raises:
    """A Claude chat's transcript is the terminal font's; its chrome — the
    rule, the input, the footer, the scroll bar — is the UI's, in the
    screen's cells, whatever size the terminal font has (in the Turbo
    Vision look that's the built-in VGA font, like the rest of the UI)."""
    var view = ClaudeView()
    view.session.heard(parse_json(String('{"type":"relay","event":"said","text":"Hi"}')))
    view.session.heard(parse_json(String('{"type":"relay","event":"live","next":2}')))
    for scale in [SCALE_ONE, 500]:
        var registry = GrammarRegistry()
        var canvas = Canvas(60, 20)
        canvas.area_scale[2 * Int(FONT_TERMINAL)] = scale
        canvas.area_scale[2 * Int(FONT_TERMINAL) + 1] = scale
        view.paint(canvas, Rect(2, 2, 60, 20), True, registry)
        registry.release()
        assert_equal(canvas.misplaced_chrome, 0)
        assert_equal(len(canvas.sub_grids), 0 if scale == SCALE_ONE else 1)
        if scale == SCALE_ONE:
            assert_equal(canvas.get(2, 2).glyph, String(">"))
            assert_equal(Int(canvas.get(2, 2).font), Int(FONT_TERMINAL))
        # Footer, input, "Working…" and rule, bottom up.
        assert_equal(Int(canvas.get(2, 19).font), Int(FONT_UI))
        assert_equal(canvas.get(2, 18).glyph, String(">"))
        assert_equal(Int(canvas.get(2, 18).font), Int(FONT_UI))
        assert_equal(Int(canvas.get(4, 18).font), Int(FONT_UI))
        assert_equal(canvas.get(2, 17).glyph, String("W"))
        assert_equal(Int(canvas.get(2, 17).font), Int(FONT_UI))
        assert_equal(canvas.get(5, 16).glyph, String("─"))
        assert_equal(Int(canvas.get(5, 16).font), Int(FONT_UI))


def test_area_font_sizes_round_trip_clamped() raises:
    var config = TurbokodConfig()
    config.area_font_sizes[Int(FONT_TERMINAL)] = 12
    config.area_font_sizes[Int(FONT_DEBUGGER)] = 2
    var back = _config_from_json(_config_to_json(config))
    assert_equal(back.area_font_sizes[Int(FONT_TERMINAL)], 12)
    assert_equal(back.area_font_sizes[Int(FONT_DEBUGGER)], 6)
    assert_equal(back.area_font_sizes[Int(FONT_UI)], 0)
    var desktop = Desktop()
    desktop.config = back.copy()
    assert_equal(desktop.area_font_size(Int(FONT_TERMINAL)), 12)
    assert_equal(desktop.area_font_size(Int(FONT_CODE)), 0)
    var v = desktop.font_version
    desktop.set_area_font_size(Int(FONT_TERMINAL), 0)
    assert_equal(desktop.config.area_font_sizes[Int(FONT_TERMINAL)], 0)
    assert_true(desktop.font_version > v)
    desktop.shutdown()


def test_settings_steps_an_areas_font_size_from_the_fonts() raises:
    var settings = Settings()
    settings.offer_native_ui = True
    var names = List[String]()
    names.append(default_font_label())
    settings._font_names = names^
    assert_true(_has_key(settings._appearance_ui(), String("area_larger_2")))
    assert_true(_has_key(settings._appearance_ui(), String("area_larger_3")))
    settings._font_effective_size = 16
    settings.ui_act(String("area_smaller_2"))
    assert_equal(settings.config.area_font_sizes[2], 15)
    assert_true(settings.dirty)
    settings.ui_act(String("area_larger_2"))
    settings.ui_act(String("area_larger_2"))
    assert_equal(settings.config.area_font_sizes[2], 17)
    settings.ui_act(String("area_same_2"))
    assert_equal(settings.config.area_font_sizes[2], 0)


def _half_size_code(mut window: Window):
    """A code font whose cells are half the screen's each way."""
    window.code_scale_x = 500
    window.code_scale_y = 500


def test_the_code_font_size_round_trips_under_its_own_key() raises:
    var config = TurbokodConfig()
    config.area_font_sizes[Int(FONT_CODE)] = 12
    var text = _config_to_json(config)
    assert_equal(json_get_int(text, String("font_code_size"), 0), 12)
    var back = _config_from_json(text)
    assert_equal(back.area_font_sizes[Int(FONT_CODE)], 12)
    assert_equal(back.font, config.font)


def test_the_code_has_a_size_of_its_own_only_in_the_turbo_vision_look() raises:
    var desktop = Desktop()
    desktop.config.area_font_sizes[Int(FONT_CODE)] = 12
    assert_equal(desktop.area_font_size(Int(FONT_CODE)), 0)    # terminal frontend
    desktop.host_owns_menu = True             # the native app, Turbo Vision look
    assert_equal(desktop.area_font_size(Int(FONT_CODE)), 12)
    desktop.config.native_ui = True           # the macOS look: the Font sets the cell
    assert_equal(desktop.area_font_size(Int(FONT_CODE)), 0)
    desktop.shutdown()


def test_the_host_scale_reaches_every_editor_window() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("a"), Rect(0, 0, 20, 6), String("x"),
    ))
    desktop.set_area_scale(Int(FONT_CODE), 500, 750)
    assert_equal(desktop.windows.windows[0].code_scale_x, 500)
    assert_equal(desktop.windows.windows[0].code_scale_y, 750)
    desktop.windows.add(Window.editor_window(
        String("b"), Rect(0, 0, 20, 6), String("y"),
    ))
    assert_equal(desktop.windows.windows[1].code_scale_x, 500)
    desktop.set_area_scale(Int(FONT_TERMINAL), 900, 900)
    assert_equal(desktop.windows.windows[1].code_scale_x, 500)
    desktop.shutdown()


def test_an_editor_lays_out_its_grid_in_the_code_fonts_cells() raises:
    var window = Window.editor_window(
        String("t"), Rect(0, 0, 20, 6), String("hello"),
    )
    _half_size_code(window)
    var canvas = Canvas(20, 6)
    canvas.area_scale[2 * Int(FONT_CODE)] = 500
    canvas.area_scale[2 * Int(FONT_CODE) + 1] = 500
    window.paint(canvas, String("t"), True, 1)
    var interior = window.interior()
    var view = window.editor_view()
    assert_true(view.a == interior.a)
    assert_equal(view.width(), 2 * interior.width())
    assert_equal(view.height(), 2 * interior.height())
    assert_equal(len(canvas.sub_grids), 1)
    var g = canvas.sub_grids[0].copy()
    assert_equal(Int(g.slot), Int(FONT_CODE))
    assert_true(g.rect == interior)
    assert_equal(g.cols, view.width())
    assert_equal(g.rows, view.height())
    var found = False
    for cell_index in range(g.cols):
        if g.cells[cell_index].glyph == String("h"):
            found = True
    assert_true(found)
    assert_equal(Int(canvas.get(0, 0).sub), 0)       # the frame stays on screen
    assert_equal(Int(canvas.get(interior.a.x, interior.a.y).sub), 1)


def test_a_click_lands_on_the_code_grids_cell_under_the_pointer() raises:
    var text = String("abcdefghijklmnopqrstuvwxyz0123456789abcdefghij")
    # The same 36 x 8 view at the screen's cell size, for reference.
    var plain = Window.editor_window(String("p"), Rect(0, 0, 38, 10), text)
    var window = Window.editor_window(String("t"), Rect(0, 0, 20, 6), text)
    _half_size_code(window)
    assert_true(window.editor_view() == plain.editor_view())
    var target = Point(1 + 25, 1)
    var click = Event.mouse_event(target, MOUSE_BUTTON_LEFT, True, False, 0, 1)
    assert_true(plain.handle_mouse_in_body(click))
    # On screen that grid cell is the right half of screen cell 1 + 12.
    var event = Event.mouse_event(
        Point(1 + 12, 1), MOUSE_BUTTON_LEFT, True, False, 0, 1,
    )
    event.fine = Point(13 * 1000 + 750, 1 * 1000 + 250)
    assert_true(window.handle_mouse_in_body(event))
    assert_equal(window.editor.selections[0].col, plain.editor.selections[0].col)
    assert_equal(window.editor.selections[0].row, 0)
    # A popup anchored there opens over the same screen cell.
    assert_true(window.code_to_screen(target) == Point(13, 1))


def test_settings_offers_the_code_a_size_in_the_turbo_vision_look() raises:
    var settings = Settings()
    settings.offer_native_ui = True
    var names = List[String]()
    names.append(default_font_label())
    settings._font_names = names^
    settings._font_effective_size = 16
    assert_true(_has_key(settings._appearance_ui(), String("area_larger_1")))
    assert_true(not _has_key(settings._appearance_ui(), String("font_larger")))
    settings.ui_act(String("area_larger_1"))
    assert_equal(settings.config.area_font_sizes[1], 17)
    settings.ui_act(String("area_same_1"))
    assert_equal(settings.config.area_font_sizes[1], 0)
    settings.config.native_ui = True                  # the macOS look: the Font sets the cell
    assert_true(not _has_key(settings._appearance_ui(), String("area_larger_1")))
    assert_true(_has_key(settings._appearance_ui(), String("font_larger")))


def _has_key(node: UINode, key: String) -> Bool:
    if node.key == key:
        return True
    for ref child in node.children:
        if _has_key(child, key):
            return True
    return False


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
