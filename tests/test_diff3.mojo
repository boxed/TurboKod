"""3-way merges: when a file changes on disk under unsaved edits, both
sides' changes have to end up in the result, at the end of the file too."""

from std.testing import TestSuite, assert_equal
from std.testing import assert_false, assert_true
from turbokod.events import (
    EVENT_PASTE, KEY_BACKSPACE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC, KEY_HOME, KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP,
    KEY_RIGHT, KEY_TAB, KEY_UP, MOD_CTRL, MOD_NONE, MOD_SHIFT, Event,
)
from turbokod.diff import MergeRegion, diff3_merge, diff3_regions
from turbokod.merge_view import (
    CHOICE_BOTH, CHOICE_DISK, CHOICE_EDIT, CHOICE_LOCAL, CHOICE_NONE, MergeView,
)


def _l(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _joined(lines: List[String]) -> String:
    var out = String("")
    for line_index in range(len(lines)):
        if line_index:
            out += "|"
        out += lines[line_index]
    return out^


def _region(r: MergeRegion) -> String:
    """``stable: a|b`` or ``conflict: ours / theirs / base``."""
    match r:
        case .stable(ref lines):
            return String("stable: ") + _joined(lines)
        case .conflict(ref ours, ref theirs, ref base):
            return String("conflict: ") + _joined(ours) + String(" / ") \
                + _joined(theirs) + String(" / ") + _joined(base)


def test_an_append_on_one_side_survives_an_edit_on_the_other() raises:
    var r = diff3_merge(_l("a", "b"), _l("a", "b", "c"), _l("A", "b"))
    assert_equal(_joined(r.lines), "A|b|c")
    assert_equal(r.conflicts, 0)
    assert_equal(r.first_conflict_row, -1)


def test_a_deletion_at_the_end_is_kept() raises:
    var r = diff3_merge(_l("a", "b"), _l("a", "b"), _l("a"))
    assert_equal(_joined(r.lines), "a")


def test_different_appends_at_the_end_conflict() raises:
    var r = diff3_merge(_l("a"), _l("a", "x"), _l("a", "y"))
    assert_equal(_joined(r.lines), "a|<<<<<<< ours|x|=======|y|>>>>>>> theirs")
    assert_equal(r.conflicts, 1)
    assert_equal(r.first_conflict_row, 1)


def test_an_empty_base() raises:
    assert_equal(_joined(diff3_merge(_l(), _l("x"), _l()).lines), "x")
    assert_equal(diff3_merge(_l(), _l("x"), _l("y")).conflicts, 1)


def test_every_conflict_counts_and_the_first_is_found() raises:
    var r = diff3_merge(_l("a", "m", "b"), _l("A", "m", "B"), _l("Z", "m", "Y"))
    assert_equal(r.conflicts, 2)
    assert_equal(r.first_conflict_row, 0)


def test_multi_line_changes_on_both_sides() raises:
    var r = diff3_merge(
        _l("a", "b", "c", "d", "e"), _l("a", "B", "C", "d", "e"), _l("a", "b", "c", "d", "E", "F"),
    )
    assert_equal(_joined(r.lines), "a|B|C|d|E|F")
    assert_equal(r.conflicts, 0)


def test_the_same_change_on_both_sides_is_taken_once() raises:
    var r = diff3_merge(_l("a", "b", "c"), _l("a", "X", "Y", "c"), _l("a", "X", "Y", "c"))
    assert_equal(_joined(r.lines), "a|X|Y|c")
    assert_equal(r.conflicts, 0)


def test_regions_around_conflicts_at_both_ends() raises:
    var regions = diff3_regions(_l("a", "m", "b"), _l("A", "m", "B"), _l("Z", "m", "Y"))
    assert_equal(len(regions), 3)
    assert_equal(_region(regions[0]), "conflict: A / Z / a")
    assert_equal(_region(regions[1]), "stable: m")
    assert_equal(_region(regions[2]), "conflict: B / Y / b")


def test_regions_of_a_clean_merge_are_one_stable_run() raises:
    var regions = diff3_regions(_l("a", "b"), _l("a", "b", "c"), _l("A", "b"))
    assert_equal(len(regions), 1)
    assert_equal(_region(regions[0]), "stable: A|b|c")


def test_a_single_line_after_the_last_conflict_is_kept() raises:
    var regions = diff3_regions(_l("a", "m"), _l("A", "m"), _l("Z", "m"))
    assert_equal(len(regions), 2)
    assert_equal(_region(regions[1]), "stable: m")


def _view(base: List[String], ours: List[String], theirs: List[String]) -> MergeView:
    var merge_view = MergeView()
    merge_view.open(diff3_regions(base, ours, theirs), 0, "f.txt")
    return merge_view^


def test_each_conflict_resolves_to_its_own_choice() raises:
    var base = _l("a", "m", "b", "n", "c", "o", "d", "p", "e")
    var ours = _l("A1", "m", "B1", "n", "C1", "o", "D1", "p", "E1")
    var theirs = _l("A2", "m", "B2", "n", "C2", "o", "D2", "p", "E2")
    var merge_view = _view(base, ours, theirs)
    assert_equal(merge_view.conflict_count, 5)
    merge_view.states[0].choice = CHOICE_DISK
    merge_view.states[1].choice = CHOICE_LOCAL
    merge_view.states[2].choice = CHOICE_BOTH
    merge_view.states[3].choice = CHOICE_EDIT
    merge_view.states[3].edited_lines = _l("x", "y")
    # the last one is left unpicked: it keeps the local text
    assert_equal(merge_view.resolved_text(), "A2\nm\nB1\nn\nC1\nC2\no\nx\ny\np\nE1")


def test_resolving_keeps_the_agreed_text_between_conflicts() raises:
    var merge_view = _view(_l("a", "b", "c", "d"), _l("A", "b", "c", "D"), _l("Z", "b", "c", "Y", "t"))
    assert_equal(merge_view.conflict_count, 2)
    merge_view.states[0].choice = CHOICE_DISK
    merge_view.states[1].choice = CHOICE_DISK
    assert_equal(merge_view.resolved_text(), "Z\nb\nc\nY\nt")


def _press(mut merge_view: MergeView, key: UInt32, mods: UInt8 = MOD_NONE) raises:
    # the view takes every key while it's open
    assert_true(merge_view.handle_key(Event.key_event(key, mods)))


def _type(mut merge_view: MergeView, text: String) raises:
    for character in text.codepoint_slices():
        _press(merge_view, UInt32(ord(character)))


def _shown(mut merge_view: MergeView) -> String:
    """The rows the view paints, ``|``-joined (empty ones left out)."""
    merge_view._ensure_rows()
    var out = String("")
    for row in merge_view._rows_cache:
        if row.text:
            out += ("|" if out else "") + row.text
    return out^


def _three_conflicts() -> MergeView:
    return _view(_l("a", "m", "b", "n", "c"), _l("A1", "m", "B1", "n", "C1"), _l("A2", "m", "B2", "n", "C2"))


def test_keys_pick_a_side_for_each_conflict() raises:
    var merge_view = _three_conflicts()
    _type(merge_view, "d")
    _press(merge_view, KEY_TAB)
    _type(merge_view, "b")
    _press(merge_view, KEY_TAB)
    _type(merge_view, "L")
    _press(merge_view, KEY_TAB)
    assert_equal(merge_view.current, 0)
    _press(merge_view, KEY_TAB, MOD_SHIFT)
    assert_equal(merge_view.current, 2)
    _press(merge_view, KEY_TAB, MOD_SHIFT)
    assert_equal(merge_view.current, 1)
    _type(merge_view, "B")
    assert_equal(merge_view.resolved_text(), "A2\nm\nB1\nB2\nn\nC1")
    _press(merge_view, KEY_TAB)
    _type(merge_view, "D")
    assert_equal(merge_view.resolved_text(), "A2\nm\nB1\nB2\nn\nC2")
    _type(merge_view, "x")  # not a choice
    assert_equal(merge_view.states[2].choice, CHOICE_DISK)
    _type(merge_view, "l")
    assert_equal(merge_view.states[2].choice, CHOICE_LOCAL)


def test_enter_applies_only_once_every_conflict_is_picked() raises:
    var merge_view = _three_conflicts()
    _press(merge_view, KEY_TAB)
    _type(merge_view, "d")
    _press(merge_view, KEY_TAB)
    _press(merge_view, KEY_ENTER)
    assert_false(merge_view.done)
    assert_equal(merge_view.current, 0)
    _type(merge_view, "l")
    _press(merge_view, KEY_ENTER)
    assert_false(merge_view.done)
    assert_equal(merge_view.current, 2)
    _type(merge_view, "d")
    _press(merge_view, KEY_ENTER)
    assert_true(merge_view.done)
    assert_false(merge_view.cancelled)


def test_escape_cancels_and_other_events_stay_in_the_view() raises:
    var merge_view = _three_conflicts()
    var paste = Event.key_event(UInt32(ord("d")))
    paste.kind = EVENT_PASTE
    assert_true(merge_view.handle_key(paste))
    assert_equal(merge_view.states[0].choice, CHOICE_NONE)
    assert_true(merge_view.handle_key(Event.key_event(UInt32(ord("q")))))
    _press(merge_view, KEY_ESC)
    assert_true(merge_view.cancelled)
    assert_false(merge_view.done)
    merge_view.close()
    assert_false(merge_view.handle_key(Event.key_event(UInt32(ord("d")))))


def test_a_clean_merge_applies_and_ignores_choices() raises:
    var merge_view = _view(_l("a", "b"), _l("a", "b", "c"), _l("A", "b"))
    assert_equal(merge_view.conflict_count, 0)
    _type(merge_view, "d")
    _type(merge_view, "e")
    _press(merge_view, KEY_TAB)
    assert_false(merge_view.edit_mode)
    _press(merge_view, KEY_ENTER)
    assert_true(merge_view.done)
    assert_equal(merge_view.resolved_text(), "A\nb\nc")


def test_scrolling_stops_at_the_top() raises:
    var merge_view = _three_conflicts()
    _press(merge_view, KEY_UP)
    assert_equal(merge_view.scroll, 0)
    _press(merge_view, KEY_PAGEDOWN)
    _press(merge_view, KEY_DOWN)
    assert_equal(merge_view.scroll, 11)
    _press(merge_view, KEY_UP)
    assert_equal(merge_view.scroll, 10)
    _press(merge_view, KEY_PAGEUP)
    _press(merge_view, KEY_PAGEDOWN)
    _press(merge_view, KEY_PAGEUP)
    _press(merge_view, KEY_PAGEUP)
    assert_equal(merge_view.scroll, 0)


def test_editing_a_conflict_by_hand() raises:
    var merge_view = _view(_l("a", "b", "c"), _l("a", "OURS", "c"), _l("a", "THEIRS", "c"))
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──|LOCAL (your edits):|OURS|ON DISK:|THEIRS|c")
    _type(merge_view, "b")
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|LOCAL (your edits):|OURS|ON DISK:|THEIRS|c")
    _type(merge_view, "e")
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURS|THEIRS|c")
    assert_true(merge_view.edit_mode)
    assert_equal(merge_view.states[0].choice, CHOICE_EDIT)
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURS|THEIRS")
    _press(merge_view, KEY_END)
    _type(merge_view, "é")
    assert_equal(merge_view.edit_col, 6)
    _press(merge_view, KEY_LEFT)
    assert_equal(merge_view.edit_col, 4)
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURSé|THEIRS|c")
    _press(merge_view, KEY_ENTER)
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURS|é|THEIRS")
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURS|é|THEIRS|c")
    assert_equal(merge_view.edit_row, 1)
    assert_equal(merge_view.edit_col, 0)
    _press(merge_view, KEY_RIGHT)
    assert_equal(merge_view.edit_col, 2)
    _press(merge_view, KEY_RIGHT)  # at the end already
    assert_equal(merge_view.edit_col, 2)
    _press(merge_view, KEY_DOWN)
    _press(merge_view, KEY_DOWN)  # on the last line already
    _type(merge_view, "x")
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURS|é|THxEIRS")
    _press(merge_view, KEY_UP)
    assert_equal(merge_view.edit_row, 1)
    assert_equal(merge_view.edit_col, 2)  # pulled back to the end of `é`
    _press(merge_view, KEY_HOME)
    _press(merge_view, KEY_LEFT)  # at the start already
    assert_equal(merge_view.edit_col, 0)
    _press(merge_view, KEY_BACKSPACE)  # joins with the line above
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURSé|THxEIRS")
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURSé|THxEIRS|c")
    assert_equal(merge_view.edit_row, 0)
    assert_equal(merge_view.edit_col, 4)
    _press(merge_view, KEY_BACKSPACE)
    assert_equal(merge_view.edit_col, 3)
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURé|THxEIRS|c")
    _press(merge_view, KEY_RIGHT)
    _type(merge_view, "!")
    _press(merge_view, UInt32(ord("z")), MOD_CTRL)  # not typed
    _press(merge_view, KEY_UP)  # on the first line already
    assert_equal(merge_view.edit_row, 0)
    # "l", "d", "b" and "e" are text while editing
    _type(merge_view, "ldbe")
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURé!ldbe|THxEIRS")
    _press(merge_view, KEY_HOME)
    _press(merge_view, KEY_BACKSPACE)  # nothing before the first line
    assert_equal(_joined(merge_view.states[0].edited_lines), "OURé!ldbe|THxEIRS")
    _press(merge_view, KEY_ESC)
    assert_false(merge_view.edit_mode)
    assert_false(merge_view.cancelled)
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|OURé!ldbe|THxEIRS|c")
    assert_equal(merge_view.resolved_text(), "a\nOURé!ldbe\nTHxEIRS\nc")
    _type(merge_view, "l")
    assert_equal(merge_view.resolved_text(), "a\nOURS\nc")
    assert_equal(_shown(merge_view), "a|── Conflict 1/1 ──  ✓|LOCAL (your edits):|OURS|ON DISK:|THEIRS|c")


def test_moving_up_or_down_never_lands_inside_a_character() raises:
    var merge_view = _view(_l("a", "b", "c"), _l("a", "é", "c"), _l("a", "xy", "c"))
    _type(merge_view, "b")
    _type(merge_view, "e")
    _press(merge_view, KEY_DOWN)
    _press(merge_view, KEY_RIGHT)
    _press(merge_view, KEY_UP)
    assert_equal(merge_view.edit_col, 0)
    _type(merge_view, "z")
    assert_equal(_joined(merge_view.states[0].edited_lines), "zé|xy")


def test_editing_a_deletion_starts_from_one_empty_line() raises:
    # ours deleted the line, theirs changed it
    var merge_view = _view(_l("a", "b", "c"), _l("a", "c"), _l("a", "B", "c"))
    _press(merge_view, KEY_ENTER)
    assert_false(merge_view.done)
    _type(merge_view, "e")
    assert_equal(len(merge_view.states[0].edited_lines), 1)
    _type(merge_view, "z")
    _press(merge_view, KEY_ESC)
    _press(merge_view, KEY_ENTER)
    assert_true(merge_view.done)
    assert_equal(merge_view.resolved_text(), "a\nz\nc")


def test_editing_the_second_conflict() raises:
    var merge_view = _three_conflicts()
    _press(merge_view, KEY_TAB)
    _type(merge_view, "d")
    _type(merge_view, "e")
    _type(merge_view, "!")
    _press(merge_view, KEY_ESC)
    _press(merge_view, KEY_TAB)
    _press(merge_view, KEY_TAB)
    _type(merge_view, "e")
    _type(merge_view, "?")
    assert_equal(merge_view.resolved_text(), "?A1\nm\n!B2\nn\nC1")


def test_reopening_starts_over() raises:
    var merge_view = _three_conflicts()
    _press(merge_view, KEY_TAB)
    _type(merge_view, "e")
    _press(merge_view, KEY_DOWN)
    _press(merge_view, KEY_END)
    _press(merge_view, KEY_ESC)
    _press(merge_view, KEY_PAGEDOWN)
    _press(merge_view, KEY_ESC)
    merge_view.done = True
    merge_view.open(diff3_regions(_l("a", "m", "b"), _l("A", "m", "B"), _l("Z", "m", "Y")), 3, "g.txt")
    assert_true(merge_view.active)
    assert_false(merge_view.done)
    assert_false(merge_view.cancelled)
    assert_false(merge_view.edit_mode)
    assert_equal(merge_view.conflict_count, 2)
    assert_equal(len(merge_view.states), 2)
    assert_equal(merge_view.current, 0)
    assert_equal(merge_view.scroll, 0)
    assert_equal(merge_view.target_index, 3)
    assert_equal(merge_view.file_path, "g.txt")
    _type(merge_view, "e")
    _type(merge_view, "!")
    assert_equal(merge_view.edit_row, 0)
    assert_equal(merge_view.edit_col, 1)
    assert_equal(merge_view.resolved_text(), "!A\nm\nB")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
