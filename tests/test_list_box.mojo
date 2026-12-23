"""``ListBox`` selection: single-select, and the Windows extended-selection
rules for ``multi=True`` (click / Ctrl / Shift / drag / keyboard)."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.events import (
    Event, KEY_DOWN, KEY_END, KEY_HOME, KEY_PAGEDOWN, KEY_SPACE, KEY_UP,
    MOD_CTRL, MOD_META, MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT,
    MOUSE_WHEEL_DOWN,
)
from turbokod.canvas import Canvas
from turbokod.colors import Attr, BLACK, CYAN
from turbokod.geometry import Point, Rect
from turbokod.list_box import ListBox


comptime _BOUNDS = Rect(0, 0, 20, 5)
comptime _N = 20


def _press(mut list_box: ListBox, row: Int, mods: UInt8 = MOD_NONE):
    _ = list_box.handle_mouse_press(
        Event.mouse_event(Point(3, row), MOUSE_BUTTON_LEFT, mods=mods),
        _BOUNDS, _N,
    )


def _drag_to(mut list_box: ListBox, y: Int):
    _ = list_box.handle_mouse_drag(
        Event.mouse_event(Point(3, y), MOUSE_BUTTON_LEFT, True, True),
        _BOUNDS, _N,
    )


def _release(mut list_box: ListBox, y: Int):
    _ = list_box.handle_mouse_drag(
        Event.mouse_event(Point(3, y), MOUSE_BUTTON_LEFT, False),
        _BOUNDS, _N,
    )


def _key(mut list_box: ListBox, key: UInt32, mods: UInt8 = MOD_NONE):
    _ = list_box.handle_nav_key(Event.key_event(key, mods), _N)


def _rows(list_box: ListBox) -> String:
    var out = String("")
    var index = list_box.selected_indices()
    for found_index in range(len(index)):
        if found_index > 0:
            out += String(",")
        out += String(index[found_index])
    return out


def test_single_select_ignores_modifiers() raises:
    var list_box = ListBox()
    _press(list_box, 1)
    _press(list_box, 3, MOD_SHIFT)
    assert_equal(_rows(list_box), String("3"))
    _press(list_box, 4, MOD_CTRL)
    assert_equal(_rows(list_box), String("4"))
    _key(list_box, KEY_DOWN, MOD_SHIFT)
    assert_equal(_rows(list_box), String("5"))
    # Space isn't a list key in single mode: the host keeps it.
    assert_false(list_box.handle_nav_key(Event.key_event(KEY_SPACE), _N))


def test_multi_click_ctrl_shift() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    assert_equal(_rows(list_box), String("1"))
    _press(list_box, 3, MOD_SHIFT)
    assert_equal(_rows(list_box), String("1,2,3"))
    # Shrinking the range back drops what it added.
    _press(list_box, 2, MOD_SHIFT)
    assert_equal(_rows(list_box), String("1,2"))
    # Plain click collapses.
    _press(list_box, 0)
    assert_equal(_rows(list_box), String("0"))
    # Ctrl-click toggles and re-anchors.
    _press(list_box, 2, MOD_CTRL)
    assert_equal(_rows(list_box), String("0,2"))
    _press(list_box, 0, MOD_META)
    assert_equal(_rows(list_box), String("2"))
    _press(list_box, 2, MOD_CTRL)
    assert_equal(_rows(list_box), String(""))
    # Ctrl+Shift-click adds the range to what's already selected.
    _press(list_box, 0)
    _press(list_box, 2, MOD_CTRL)  # {0,2}, anchor 2
    _press(list_box, 4, MOD_CTRL | MOD_SHIFT)  # + 2..4
    assert_equal(_rows(list_box), String("0,2,3,4"))
    _press(list_box, 3, MOD_CTRL | MOD_SHIFT)  # range shrinks, base stays
    assert_equal(_rows(list_box), String("0,2,3"))


def test_ctrl_shift_range_deselects_when_anchor_toggled_off() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 0)
    _press(list_box, 4, MOD_SHIFT)
    assert_equal(list_box.selected_count(), 5)
    # Toggle a row off inside the block, then Ctrl+Shift a range from it.
    _press(list_box, 1, MOD_CTRL)
    _press(list_box, 3, MOD_CTRL | MOD_SHIFT)
    assert_equal(_rows(list_box), String("0,4"))
    # Shrinking the range gives the rows back.
    _press(list_box, 2, MOD_CTRL | MOD_SHIFT)
    assert_equal(_rows(list_box), String("0,3,4"))
    # Toggling a row back on makes the next Ctrl+Shift range select.
    _press(list_box, 2, MOD_CTRL)
    assert_equal(_rows(list_box), String("0,2,3,4"))
    _press(list_box, 1, MOD_CTRL | MOD_SHIFT)
    assert_equal(_rows(list_box), String("0,1,2,3,4"))


def test_multi_click_on_empty_area_changes_nothing() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    _ = list_box.handle_mouse_press(
        Event.mouse_event(Point(3, 4), MOUSE_BUTTON_LEFT), _BOUNDS, 3,
    )
    assert_equal(_rows(list_box), String("1"))


def test_multi_keyboard_arrows() raises:
    var list_box = ListBox(multi=True)
    _key(list_box, KEY_DOWN)  # no caret yet: lands on the first row
    assert_equal(_rows(list_box), String("0"))
    _key(list_box, KEY_DOWN)
    assert_equal(_rows(list_box), String("1"))
    _key(list_box, KEY_DOWN, MOD_SHIFT)
    _key(list_box, KEY_DOWN, MOD_SHIFT)
    assert_equal(_rows(list_box), String("1,2,3"))
    _key(list_box, KEY_UP, MOD_SHIFT)
    assert_equal(_rows(list_box), String("1,2"))
    # Ctrl+arrow moves the caret alone.
    _key(list_box, KEY_DOWN, MOD_CTRL)
    _key(list_box, KEY_DOWN, MOD_CTRL)
    assert_equal(_rows(list_box), String("1,2"))
    assert_equal(list_box.selected, 4)
    # Ctrl+Space toggles the caret row; Space then selects only it.
    _key(list_box, KEY_SPACE, MOD_CTRL)
    assert_equal(_rows(list_box), String("1,2,4"))
    _key(list_box, KEY_SPACE)
    assert_equal(_rows(list_box), String("4"))
    # A plain arrow collapses again.
    _key(list_box, KEY_UP)
    assert_equal(_rows(list_box), String("3"))


def test_multi_home_end_page() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 2)
    _key(list_box, KEY_END, MOD_SHIFT)
    assert_equal(len(list_box.selected_indices()), _N - 2)
    _key(list_box, KEY_HOME, MOD_SHIFT)
    assert_equal(_rows(list_box), String("0,1,2"))
    _key(list_box, KEY_HOME)
    assert_equal(_rows(list_box), String("0"))
    _ = list_box.handle_nav_key(Event.key_event(KEY_PAGEDOWN), _N, 4)
    assert_equal(_rows(list_box), String("4"))
    _key(list_box, KEY_END)
    assert_equal(_rows(list_box), String("19"))


def test_multi_select_all() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    _key(list_box, UInt32(0x61), MOD_CTRL)
    assert_equal(list_box.selected_count(), _N)
    # Cmd+A too, and Shift-extend afterwards replaces it with a range.
    _press(list_box, 2)
    _key(list_box, UInt32(0x41), MOD_META)
    assert_equal(list_box.selected_count(), _N)
    _key(list_box, KEY_DOWN)
    assert_equal(list_box.selected_count(), 1)


def test_multi_drag_selects_range_and_autoscrolls() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    _drag_to(list_box, 3)
    assert_equal(_rows(list_box), String("1,2,3"))
    _drag_to(list_box, 0)
    assert_equal(_rows(list_box), String("0,1"))
    # Past the bottom edge scrolls a row per event and keeps extending.
    _drag_to(list_box, 5)
    _drag_to(list_box, 6)
    assert_equal(list_box._scroll, 2)
    assert_equal(list_box.selected, 6)
    assert_equal(len(list_box.selected_indices()), 6)
    _release(list_box, 6)
    # After the release, motion is not ours any more.
    assert_false(list_box.handle_mouse_drag(
        Event.mouse_event(Point(3, 0), MOUSE_BUTTON_LEFT, True, True),
        _BOUNDS, _N,
    ))


def test_press_after_lost_release_is_still_a_press() raises:
    """A drag whose release never arrived must not swallow the next click."""
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    _drag_to(list_box, 2)
    assert_equal(_rows(list_box), String("1,2"))
    # No release: the next event is a fresh press on row 4. The drag
    # handler sees it first and must hand it on rather than treat it as
    # drag motion.
    var press = Event.mouse_event(Point(3, 4), MOUSE_BUTTON_LEFT)
    assert_false(list_box.handle_mouse_drag(press, _BOUNDS, _N))
    assert_equal(_rows(list_box), String("1,2"))
    assert_true(list_box.handle_mouse_press(press, _BOUNDS, _N))
    assert_equal(_rows(list_box), String("4"))


def test_paint_marks_caret_and_anchor() raises:
    var list_box = ListBox(multi=True)
    var items = List[String]()
    for _ in range(6):
        items.append(String("row"))
    _press(list_box, 1)
    _press(list_box, 3, MOD_SHIFT)  # anchor 1, caret 3
    var canvas = Canvas(20, 5)
    var attr = Attr(BLACK, CYAN)
    list_box.paint(canvas, _BOUNDS, items, True, attr)
    assert_equal(canvas.get(0, 1).glyph, String("◆"))
    assert_equal(canvas.get(0, 3).glyph, String("►"))
    assert_equal(canvas.get(0, 2).glyph, String(" "))
    # Same row: only the caret shows.
    _press(list_box, 2)
    list_box.paint(canvas, _BOUNDS, items, True, attr)
    assert_equal(canvas.get(0, 2).glyph, String("►"))
    # Unfocused: neither.
    list_box.paint(canvas, _BOUNDS, items, False, attr)
    assert_equal(canvas.get(0, 2).glyph, String(" "))


def test_single_drag_follows_pointer() raises:
    var list_box = ListBox()
    _press(list_box, 0)
    _drag_to(list_box, 2)
    assert_equal(_rows(list_box), String("2"))


def test_wheel_scrolls_three_rows_and_leaves_selection() raises:
    var list_box = ListBox(multi=True)
    _press(list_box, 1)
    var down = Event.mouse_event(Point(3, 1), MOUSE_WHEEL_DOWN, True, False)
    _ = list_box.handle_mouse_press(down, _BOUNDS, _N)
    assert_equal(list_box._scroll, 3)
    assert_equal(_rows(list_box), String("1"))


def test_set_selection_remaps_after_rows_move() raises:
    var list_box = ListBox(multi=True)
    var rows = List[Int]()
    rows.append(7)
    rows.append(2)
    rows.append(99)  # out of range: dropped
    list_box.set_selection(rows, 2, 7, 10)
    assert_equal(_rows(list_box), String("2,7"))
    assert_equal(list_box.selected, 2)
    assert_equal(list_box.anchor(), 7)
    # Shift from the restored anchor.
    _ = list_box.handle_nav_key(Event.key_event(KEY_UP, MOD_SHIFT), 10)
    assert_equal(_rows(list_box), String("1,2,3,4,5,6,7"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()


def _items(n: Int) -> List[String]:
    var out = List[String]()
    for number in range(n):
        out.append(String("item ") + String(number))
    return out^


def test_an_overflowing_list_draws_a_scroll_bar_that_scrolls() raises:
    """The framework's lists get a scroll bar with no code in the host:
    drawn on the right column when the items don't fit, and its arrows
    and thumb move the view."""
    var canvas = Canvas(20, 5)
    var list_box = ListBox()
    var items = _items(_N)
    list_box.paint(canvas, _BOUNDS, items, True, Attr(BLACK, CYAN))
    assert_equal(canvas.get(19, 0).glyph, String("▲"))
    assert_equal(canvas.get(19, 4).glyph, String("▼"))
    assert_equal(canvas.get(19, 1).glyph, String("█"))
    # The down arrow scrolls a row; the selection doesn't move.
    _ = list_box.handle_mouse_press(
        Event.mouse_event(Point(19, 4), MOUSE_BUTTON_LEFT), _BOUNDS, _N,
    )
    assert_equal(list_box.prepare(_BOUNDS, _N), 1)
    assert_equal(list_box.selected, -1)
    # Dragging the thumb to the bottom shows the last rows.
    _ = list_box.handle_mouse_press(
        Event.mouse_event(Point(19, 1), MOUSE_BUTTON_LEFT), _BOUNDS, _N,
    )
    _ = list_box.handle_mouse_drag(
        Event.mouse_event(Point(19, 3), MOUSE_BUTTON_LEFT, True, True),
        _BOUNDS, _N,
    )
    _ = list_box.handle_mouse_drag(
        Event.mouse_event(Point(19, 3), MOUSE_BUTTON_LEFT, False),
        _BOUNDS, _N,
    )
    assert_equal(list_box.prepare(_BOUNDS, _N), _N - 5)


def test_a_list_that_fits_has_no_scroll_bar() raises:
    var canvas = Canvas(20, 5)
    var list_box = ListBox()
    var items = _items(3)
    list_box.paint(canvas, _BOUNDS, items, True, Attr(BLACK, CYAN))
    for y in range(5):
        assert_false(canvas.get(19, y).glyph == String("▲"))
        assert_false(canvas.get(19, y).glyph == String("█"))
