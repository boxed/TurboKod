"""Live test reports: the ``TEST_REPORT_URL`` protocol, its reader
(``TestReport``), the results view, and the test pane's plumbing of the
variable into the child.

Shared fixtures live in ``tests/support.mojo`` and
``scripts/run_tests.sh`` runs every suite.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.testing import (
    TestSuite, assert_equal, assert_false, assert_true,
)

from turbokod.canvas import (
    Canvas, HOST_SPLIT, HOST_TEST_DETAIL, HOST_TEST_HEADER, HOST_TEST_LIST,
)
from turbokod.json import json_get_int, json_get_string
from turbokod.desktop import Desktop, GIT_TESTS_TAG
from turbokod.cell import FONT_TERMINAL, FONT_UI
from turbokod.colors import Attr, PANE_BG, WHITE

comptime _BG = Attr(WHITE, PANE_BG)
from turbokod.events import (
    Event, EVENT_MOUSE, KEY_DOWN, KEY_ENTER, KEY_TAB, KEY_UP, MOD_NONE,
    MOUSE_BUTTON_LEFT,
    MOUSE_WHEEL_UP,
)
from turbokod.file_io import read_file, stat_file, write_file
from turbokod.geometry import Point, Rect
from turbokod.install_runner import InstallResult, InstallRunner
from turbokod.local_changes import LocalChanges
from turbokod.lsp import capture_command
from turbokod.posix import getenv_value, setenv_value, sleep_ms
from turbokod.string_utils import string_list
from turbokod.terminal_pane import TerminalPane
from turbokod.test_pane import TestPane
from turbokod.test_report import (
    OUTCOME_ERROR, OUTCOME_FAILED, OUTCOME_PASSED, OUTCOME_RUNNING,
    OUTCOME_SKIPPED, TEST_REPORT_ENV, reporting_env, TestReport,
)
from turbokod.test_results import (
    clean_output, is_landscape, TestResultsView, wrap_cells,
)

from support import (
    _ensure_dir, _git_argv, _rm_rf, _run_git, _temp_path, setup_test_env,
)


def _key_event(key: UInt32) -> Event:
    return Event.key_event(key, MOD_NONE)


def _feed(mut report: TestReport, text: String):
    report.feed(text.as_bytes())


def _row(canvas: Canvas, y: Int) -> String:
    var out = String("")
    for x in range(canvas.width):
        var g = canvas.get(x, y).glyph
        out += g if len(g.as_bytes()) > 0 else String(" ")
    return out


def _sample_report() -> TestReport:
    var report = TestReport()
    _feed(report, String('{"event": "collected", "total": 4}\n'))
    _feed(report, String('{"event": "start", "id": "t.py::a"}\n'))
    _feed(report, String(
        '{"event": "result", "id": "t.py::a", "outcome": "passed"}\n'
    ))
    _feed(report, String(
        '{"event": "result", "id": "t.py::b", "outcome": "failed",'
        ' "file": "/p/t.py", "line": 7, "message": "assert 1 == 2",'
        ' "output": "  File \\"/p/t.py\\", line 9\\nE   boom\\n"}\n'
    ))
    return report^


# --- the reader -------------------------------------------------------------


def test_report_counts_outcomes_and_keeps_failures() raises:
    var r = _sample_report()
    assert_true(r.reporting())
    assert_equal(r.total, 4)
    assert_equal(r.done(), 2)
    assert_equal(r.count(OUTCOME_PASSED), 1)
    assert_equal(r.failed(), 1)
    # Every test, in the order it appeared.
    assert_equal(len(r.tests), 2)
    assert_equal(r.tests[0].id, String("t.py::a"))
    assert_equal(r.tests[0].outcome, OUTCOME_PASSED)
    ref b = r.tests[1]
    assert_equal(b.id, String("t.py::b"))
    assert_equal(b.outcome, OUTCOME_FAILED)
    assert_equal(b.line, 7)
    assert_equal(b.message, String("assert 1 == 2"))
    assert_true(b.output.startswith('  File "/p/t.py"'))
    # The started test finished, so nothing is in progress.
    assert_equal(r.current, String(""))
    assert_false(r.finished)
    _feed(r, String('{"event": "finish", "exit_code": 1}\n'))
    assert_true(r.finished)
    assert_equal(r.exit_code, 1)


def test_report_waits_for_the_rest_of_a_line() raises:
    """A runner's write can land in two reads; half a line isn't an event."""
    var report = TestReport()
    _feed(report, String('{"event": "start", "id": "t.py::sl'))
    assert_false(report.reporting())
    _feed(report, String('ow"}\n{"event": "res'))
    assert_equal(report.current, String("t.py::slow"))
    assert_equal(report.tests[0].outcome, OUTCOME_RUNNING)
    _feed(report, String('ult", "id": "t.py::slow", "outcome": "skipped"}\n'))
    assert_equal(report.count(OUTCOME_SKIPPED), 1)
    assert_equal(report.current, String(""))


def test_report_skips_lines_it_cannot_read() raises:
    """Garbage, non-objects and unknown events neither count nor wedge
    the reader."""
    var report = TestReport()
    _feed(report, String('not json\n[1, 2]\n{"event": "later-protocol"}\n'))
    assert_false(report.reporting())
    _feed(report, String(
        '{"event": "result", "id": "x", "outcome": "error", "extra": 1}\n'
    ))
    assert_equal(report.count(OUTCOME_ERROR), 1)
    assert_equal(report.failed(), 1)


def test_report_polls_what_the_file_gains() raises:
    var path = _temp_path(String("report.jsonl"))
    _ = write_file(path, String("stale\n"))
    var report = TestReport()
    report.reset(path)
    # A fresh run starts from a clean file.
    assert_false(stat_file(path).ok)
    assert_false(report.poll())
    _ = write_file(path, String('{"event": "collected", "total": 3}\n{"ev'))
    assert_true(report.poll())
    assert_equal(report.total, 3)
    _ = write_file(
        path,
        String(
            '{"event": "collected", "total": 3}\n'
            '{"event": "start", "id": "q"}\n'
        ),
    )
    assert_true(report.poll())
    assert_equal(report.current, String("q"))
    assert_false(report.poll())
    # Re-attaching reads the file again from its start, and keeps it.
    var again = TestReport()
    again.reset(path, fresh=False)
    assert_true(again.poll())
    assert_equal(again.total, 3)
    assert_equal(again.current, String("q"))
    again.discard()
    assert_false(stat_file(path).ok)


def test_report_adds_up_back_to_back_runs() raises:
    """A git hook can run pytest twice, or two hooks can each run it: an
    event after a ``finish`` starts the next run, whose total adds to the
    finished ones' and whose tests join the list. A run that never said
    its total counts the tests it finished."""
    var report = TestReport()
    _feed(report, String('{"event": "collected", "total": 2}\n'))
    _feed(report, String('{"event": "result", "id": "a", "outcome": "passed"}\n'))
    _feed(report, String('{"event": "result", "id": "b", "outcome": "passed"}\n'))
    _feed(report, String('{"event": "finish", "exit_code": 0}\n'))
    assert_true(report.finished)
    assert_equal(report.total, 2)
    # The next run begins: unfinished, its size not known yet.
    _feed(report, String('{"event": "start", "id": "c"}\n'))
    assert_false(report.finished)
    assert_equal(report.total, -1)
    assert_equal(report.progress_suffix(), String(" · 2"))
    _feed(report, String('{"event": "collected", "total": 3}\n'))
    assert_equal(report.total, 5)
    _feed(report, String('{"event": "result", "id": "c", "outcome": "failed"}\n'))
    _feed(report, String('{"event": "finish", "exit_code": 1}\n'))
    assert_true(report.finished)
    assert_equal(report.exit_code, 1)
    assert_equal(len(report.tests), 3)
    assert_equal(report.progress_suffix(), String(" · 3/5 · 1 failed"))
    # A third run that never says its total; then a fourth that does. The
    # first failure's exit code stands.
    _feed(report, String('{"event": "result", "id": "d", "outcome": "passed"}\n'))
    _feed(report, String('{"event": "finish", "exit_code": 0}\n'))
    _feed(report, String('{"event": "collected", "total": 1}\n'))
    # 5 from the first two runs (their totals), 1 the third finished, 1.
    assert_equal(report.total, 7)
    assert_equal(report.exit_code, 1)


def test_one_run_report_starts_over_with_each_run() raises:
    """A terminal's report follows every run in the shell: the next run
    replaces the finished one rather than adding to it, and the view
    forgets the old run's selection."""
    var view = TestResultsView()
    var path = _temp_path(String("one-run.jsonl"))
    view.start(path, one_run=True)
    _ = write_file(path, String(
        '{"event": "collected", "total": 2}\n'
        '{"event": "result", "id": "a", "outcome": "failed"}\n'
        '{"event": "finish", "exit_code": 1}\n'
    ))
    view.poll()
    assert_equal(view.title_suffix(), String(" · 1/2 · 1 failed"))
    var g = view.report.generation
    _ = write_file(path, String(
        '{"event": "collected", "total": 2}\n'
        '{"event": "result", "id": "a", "outcome": "failed"}\n'
        '{"event": "finish", "exit_code": 1}\n'
        '{"event": "collected", "total": 5}\n'
        '{"event": "result", "id": "b", "outcome": "passed"}\n'
    ))
    view.poll()
    assert_true(view.report.generation > g)
    assert_equal(len(view.report.tests), 1)
    assert_equal(view.report.tests[0].id, String("b"))
    assert_equal(view.title_suffix(), String(" · 1/5"))
    assert_false(view.report.finished)
    assert_equal(view.report.exit_code, 0)
    assert_equal(view.selected, -1)
    view.discard()


def test_reporting_env_loads_the_pytest_plugin() raises:
    var env = reporting_env(String("/r.jsonl"), String("/plugin"))
    assert_equal(len(env), 3)
    assert_equal(env[0], TEST_REPORT_ENV + String("=/r.jsonl"))
    assert_true(env[1].startswith("PYTHONPATH=/plugin"))
    assert_true(env[2].startswith("PYTEST_ADDOPTS="))
    assert_true(env[2].endswith("-p turbokod_pytest"))
    # Without the plugin, a runner still gets the file.
    assert_equal(len(reporting_env(String("/r.jsonl"), String(""))), 1)
    assert_equal(len(reporting_env(String(""), String("/plugin"))), 0)


# --- the view ---------------------------------------------------------------


def test_clean_output_strips_escapes_and_wrap_keeps_codepoints() raises:
    assert_equal(
        clean_output(String("\x1b[31mred\x1b[0m\r\n\tx")),
        String("red\n    x"),
    )
    var pieces = wrap_cells(String("abcdéfg"), 3)
    assert_equal(len(pieces), 3)
    assert_equal(pieces[0], String("abc"))
    assert_equal(pieces[1], String("déf"))
    assert_equal(pieces[2], String("g"))
    assert_equal(len(wrap_cells(String(""), 5)), 1)


def test_report_a_second_result_replaces_the_first() raises:
    """A rerun plugin reports a flaky test twice: it's one test, counted
    once, with the last outcome."""
    var report = TestReport()
    _feed(report, String('{"event": "result", "id": "f", "outcome": "failed"}\n'))
    _feed(report, String('{"event": "result", "id": "f", "outcome": "passed"}\n'))
    assert_equal(len(report.tests), 1)
    assert_equal(report.done(), 1)
    assert_equal(report.failed(), 0)
    assert_equal(report.tests[0].outcome, OUTCOME_PASSED)


def _painted_view(w: Int, height: Int) raises -> Tuple[TestResultsView, Canvas]:
    var view = TestResultsView()
    view.report = _sample_report()
    var grid = Canvas(w, height)
    grid.clear(Attr(WHITE, PANE_BG))
    view.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, True, True, False, 0)
    return (view^, grid^)


def test_results_view_splits_side_by_side_when_landscape() raises:
    assert_true(is_landscape(80, 12))
    var painted = _painted_view(80, 12)
    ref grid = painted[1]
    var top = _row(grid, 0)
    assert_true(top.startswith(" 2/4 "))
    assert_true("█" in top)
    assert_true("✓ 1" in top)
    assert_true("✗ 1" in top)
    # The list on the left, the first failure picked, its detail right.
    var r2 = _row(grid, 2)
    assert_true(r2.startswith(" ✓ t.py::a"))
    assert_true("│ ✗ t.py::b" in r2)
    assert_true(_row(grid, 3).startswith(" ✗ t.py::b"))
    assert_true("failed in 0 ms" in _row(grid, 3))
    assert_true("assert 1 == 2" in _row(grid, 5))
    assert_equal(painted[0].selected, 1)
    assert_equal(painted[0].title_suffix(), String(" · 2/4 · 1 failed"))


def test_results_view_stacks_when_portrait() raises:
    assert_false(is_landscape(40, 30))
    var painted = _painted_view(40, 30)
    ref grid = painted[1]
    assert_true(_row(grid, 2).startswith(" ✓ t.py::a"))
    assert_true(_row(grid, 3).startswith(" ✗ t.py::b"))
    # The list takes 2/5 of the 28 rows below the header, then a rule.
    assert_true(_row(grid, 13).startswith("────"))
    assert_true(_row(grid, 14).startswith(" ✗ t.py::b"))


def test_results_view_click_and_keys_pick_a_test() raises:
    var painted = _painted_view(80, 12)
    var v = painted[0].copy()
    var grid = painted[1].copy()
    # Click the first list row.
    var event = Event.mouse_event(Point(3, 2), MOUSE_BUTTON_LEFT, True, False)
    assert_true(v.handle_mouse(event, True))
    assert_equal(v.selected, 0)
    v.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, False, True, True, 1)
    assert_true("✓ t.py::a" in _row(grid, 2))
    assert_true(v.handle_key(Event.key_event(KEY_DOWN)))
    assert_equal(v.selected, 1)
    assert_true(v.handle_key(Event.key_event(KEY_DOWN)))
    assert_equal(v.selected, 1)
    _ = v.handle_key(Event.key_event(KEY_UP))
    assert_equal(v.selected, 0)


def test_results_view_detail_links_open_the_test() raises:
    var painted = _painted_view(80, 12)
    var v = painted[0].copy()
    var grid = painted[1].copy()
    v.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, False, True, True, 1)
    # The detail's header (x 33 = list 32 + rule) opens the test.
    var event = Event.mouse_event(Point(35, 2), MOUSE_BUTTON_LEFT, True, False)
    _ = v.handle_mouse(event, True)
    var link = v.take_link()
    assert_true(Bool(link))
    assert_equal(link.value().path, String("/p/t.py"))
    assert_equal(link.value().line, 7)
    assert_false(Bool(v.take_link()))
    # The traceback's ``File "...", line N`` is a link too (row 7).
    var e2 = Event.mouse_event(Point(40, 7), MOUSE_BUTTON_LEFT, True, False)
    _ = v.handle_mouse(e2, True)
    var link2 = v.take_link()
    assert_true(Bool(link2))
    assert_equal(link2.value().line, 9)


def test_results_view_list_double_click_opens_the_test() raises:
    var painted = _painted_view(80, 12)
    var v = painted[0].copy()
    # The second list row (t.py::b), double-clicked: picked and opened.
    var at = Point(4, 3)
    _ = v.handle_mouse(
        Event.mouse_event(at, MOUSE_BUTTON_LEFT, True, False, click_count=1),
        True,
    )
    assert_false(Bool(v.take_link()))
    _ = v.handle_mouse(
        Event.mouse_event(at, MOUSE_BUTTON_LEFT, True, False, click_count=2),
        True,
    )
    assert_equal(v.selected, 1)
    var link = v.take_link()
    assert_true(Bool(link))
    assert_equal(link.value().path, String("/p/t.py"))
    assert_equal(link.value().line, 7)


def test_results_view_detail_text_selects() raises:
    var painted = _painted_view(80, 12)
    var v = painted[0].copy()
    var grid = painted[1].copy()
    v.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, False, True, True, 1)
    # The message "assert 1 == 2" is detail row 5, its text from x 34.
    assert_true("assert 1 == 2" in _row(grid, 5))
    assert_equal(grid.get(34, 5).glyph, String("a"))
    _ = v.handle_mouse(
        Event.mouse_event(Point(34, 5), MOUSE_BUTTON_LEFT, True, False,
                          click_count=1), True,
    )
    _ = v.handle_mouse(
        Event.mouse_event(Point(40, 5), MOUSE_BUTTON_LEFT, True, True), True,
    )
    # Releasing outside the pane still ends the drag.
    _ = v.handle_mouse(
        Event.mouse_event(Point(40, 5), MOUSE_BUTTON_LEFT, False, False), False,
    )
    assert_true(v.has_selection())
    assert_equal(v.selected_text(), String("assert"))
    assert_false(Bool(v.take_link()))
    v.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, False, True, True, 1)
    var plain = grid.get(40, 5).attr
    var picked = grid.get(34, 5).attr
    assert_equal(picked.fg, plain.bg)
    assert_equal(picked.bg, plain.fg)
    # Double click: the word; triple click: the line.
    _ = v.handle_mouse(
        Event.mouse_event(Point(41, 5), MOUSE_BUTTON_LEFT, True, False,
                          click_count=2), True,
    )
    _ = v.handle_mouse(
        Event.mouse_event(Point(43, 5), MOUSE_BUTTON_LEFT, False, False), True,
    )
    assert_equal(v.selected_text(), String("1"))
    _ = v.handle_mouse(
        Event.mouse_event(Point(43, 5), MOUSE_BUTTON_LEFT, True, False,
                          click_count=3), True,
    )
    _ = v.handle_mouse(
        Event.mouse_event(Point(43, 5), MOUSE_BUTTON_LEFT, False, False), True,
    )
    assert_equal(v.selected_text(), String("assert 1 == 2"))
    # Picking another test drops it.
    _ = v.handle_key(Event.key_event(KEY_UP))
    assert_false(v.has_selection())


def test_results_view_chrome_is_ui_when_the_terminal_font_is_sized() raises:
    """With the terminal font at a size of its own only the detail's text
    is a grid of its cells; the header, list, divider and scroll bars are
    the screen's, in the UI font — and a click on the detail maps into
    its grid."""
    var view = TestResultsView()
    view.report = _sample_report()
    var canvas = Canvas(90, 20)
    canvas.area_scale[2 * Int(FONT_TERMINAL)] = 500
    canvas.area_scale[2 * Int(FONT_TERMINAL) + 1] = 500
    var area = Rect(10, 6, 90, 20)
    view.paint(canvas, area, _BG, FONT_TERMINAL, False, True, True, 1)
    assert_equal(len(canvas.sub_grids), 1)
    var div = view.split_wide.divider_rect()
    assert_false(div.is_empty())
    assert_equal(canvas.get(div.a.x, div.a.y).font, FONT_UI)
    assert_equal(canvas.get(div.a.x, div.a.y).glyph, String("│"))
    assert_equal(canvas.get(11, 6).font, FONT_UI)
    assert_equal(canvas.get(11, 8).font, FONT_UI)
    assert_equal(canvas.get(11, 8).glyph, String("✓"))
    assert_equal(canvas.get(89, 10).font, FONT_UI)
    # The detail's header row opens the test: grid row 0, from its
    # column 1, half a screen cell each — so the top of screen row 8.
    var event = Event.mouse_event(
        Point(div.b.x + 2, 8), MOUSE_BUTTON_LEFT, True, False,
    )
    event.fine = Point((div.b.x + 2) * 1000 + 200, 8 * 1000 + 200)
    _ = view.handle_mouse(event, True)
    var link = view.take_link()
    assert_true(Bool(link))
    assert_equal(link.value().line, 7)


def test_results_view_list_follows_the_run_until_scrolled() raises:
    """With nothing failed (so nothing selected) the list shows the newest
    tests; scrolling it by hand stops that."""
    var view = TestResultsView()
    for number in range(20):
        _feed(view.report, String('{"event": "result", "id": "t') + String(number)
            + String('", "outcome": "passed"}\n'))
    var grid = Canvas(80, 8)
    view.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, True, True, False, 0)
    assert_true(_row(grid, 7).startswith(" ✓ t19"))
    var wheel = Event.mouse_event(Point(3, 4), MOUSE_WHEEL_UP, True, False)
    _ = view.handle_mouse(wheel, True)
    _feed(view.report, String('{"event": "start", "id": "t20"}\n'))
    view.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, True, True, False, 0)
    assert_true(_row(grid, 7).startswith(" ✓ t16"))


def test_results_split_drags_through_the_desktop() raises:
    """The results view's divider, driven the way the app drives it: the
    cursor flips over it, a drag through ``Desktop.handle_event`` moves
    it, and the new position lands in the config every pane follows."""
    var desktop = Desktop()
    desktop.test_pane.results.report = _sample_report()
    desktop.test_pane.started = True
    desktop.test_pane.exited = True
    desktop._test_output_held = True
    var screen = Rect(0, 0, 120, 40)
    desktop.dap_tick(screen)
    var canvas = Canvas(120, 40)
    canvas.clear(Attr(WHITE, PANE_BG))
    desktop.paint(canvas, screen)
    var div = desktop.test_pane.results.split_wide.divider_rect()
    assert_false(div.is_empty())
    var x = div.a.x
    var y = div.a.y + 1
    assert_equal(desktop.pointer_shape_at(Point(x, y), screen), String("ew-resize"))
    assert_equal(
        desktop.pointer_shape_at(Point(x - 3, y), screen) == String("ew-resize"),
        False,
    )
    var before = desktop.config.test_split_wide
    _ = desktop.handle_event(
        Event.mouse_event(Point(x, y), MOUSE_BUTTON_LEFT, True, False), screen,
    )
    _ = desktop.handle_event(
        Event.mouse_event(Point(x + 20, y), MOUSE_BUTTON_LEFT, True, True),
        screen,
    )
    _ = desktop.handle_event(
        Event.mouse_event(Point(x + 20, y), MOUSE_BUTTON_LEFT, False, False),
        screen,
    )
    desktop.dap_tick(screen)
    assert_true(desktop.config.test_split_wide > before)
    desktop.paint(canvas, screen)
    assert_equal(desktop.test_pane.results.split_wide.divider_rect().a.x, div.a.x + 20)


def test_results_view_leaves_its_regions_to_a_host_that_draws() raises:
    """In the native looks the view paints blank cells and says where its
    header, list and detail are (tagged with its pane), the divider being
    the split's own item."""
    var view = TestResultsView()
    view.report = _sample_report()
    view.host_tag = 3
    var grid = Canvas(80, 12)
    grid.host_draws_chrome = True
    view.paint(grid, grid.bounds(), _BG, FONT_TERMINAL, False, True, True, 1)
    var kinds = List[String]()
    for ref host_item in grid.host_items:
        kinds.append(host_item.kind.name())
        if host_item.kind != HOST_SPLIT:
            assert_equal(host_item.tag, 3)
    assert_true(HOST_TEST_HEADER.name() in kinds)
    assert_true(HOST_TEST_LIST.name() in kinds)
    assert_true(HOST_TEST_DETAIL.name() in kinds)
    assert_true(HOST_SPLIT.name() in kinds)
    assert_false("t.py::b" in _row(grid, 2))
    assert_false("█" in _row(grid, 0))


def test_native_state_sends_only_what_changed() raises:
    var view = TestResultsView()
    view.report = _sample_report()
    var first = view.native_state(-1, -1)
    var gen = json_get_int(first, String("generation"), -9)
    var ver = json_get_int(first, String("version"), -9)
    assert_equal(json_get_int(first, String("count"), 0), 2)
    assert_equal(first.object_get(String("rows")).value().array_len(), 2)
    # Nothing new: no rows.
    var same = view.native_state(gen, ver)
    assert_equal(same.object_get(String("rows")).value().array_len(), 0)
    _feed(view.report, String('{"event": "start", "id": "t.py::c"}\n'))
    var next = view.native_state(gen, ver)
    var rows = next.object_get(String("rows")).value().copy()
    assert_equal(rows.array_len(), 1)
    assert_equal(rows.array_at(0).array_at(0).as_int(), 2)
    assert_equal(rows.array_at(0).array_at(1).as_int(), Int(OUTCOME_RUNNING))
    # A new run: everything again.
    view.start(String(""))
    _feed(view.report, String('{"event": "start", "id": "x"}\n'))
    var fresh = view.native_state(gen, json_get_int(next, String("version"), 0))
    assert_equal(fresh.object_get(String("rows")).value().array_len(), 1)


def test_native_detail_carries_text_and_links() raises:
    var view = TestResultsView()
    view.report = _sample_report()
    view.select(1)
    var d = view.native_detail()
    assert_equal(json_get_string(d, String("id")), String("t.py::b"))
    var text = json_get_string(d, String("text"))
    assert_true(text.startswith("assert 1 == 2\n\n"))
    var links = d.object_get(String("links")).value().copy()
    assert_equal(links.array_len(), 1)
    ref l = links.array_at(0)
    assert_equal(l.array_at(0).as_int(), 2)
    assert_equal(l.array_at(3).as_str(), String("/p/t.py"))
    assert_equal(l.array_at(4).as_int(), 9)
    # Opening it, and the test, from the host.
    view.native_act(2, 9, String("/p/t.py"))
    assert_equal(view.take_link().value().line, 9)
    view.native_act(1, 1, String(""))
    assert_equal(view.take_link().value().line, 7)
    view.native_act(0, 0, String(""))
    assert_equal(view.selected, 0)


# --- the pane ---------------------------------------------------------------


def test_test_pane_hands_the_child_the_report_file() raises:
    """Any runner can report: the child gets ``TEST_REPORT_URL`` and
    what it appends there shows up in the pane's report."""
    var pane = TestPane()
    var args = List[String]()
    args.append(String("-c"))
    args.append(String(
        "printf '%s\\n' '{\"event\": \"collected\", \"total\": 1}'"
        " '{\"event\": \"result\", \"id\": \"only\", \"outcome\": \"failed\","
        " \"output\": \"why\"}' >> \"$TEST_REPORT_URL\""
    ))
    var path = _temp_path(String("pane-report.jsonl"))
    pane.run(String("/bin/sh"), args, String("/"), report_path=path)
    # The terminal output until the runner reports, the results after.
    assert_false(pane._showing_results())
    var waited = 0
    while pane.running() and waited < 5000:
        pane.tick()
        sleep_ms(10)
        waited += 10
    assert_false(pane.running())
    assert_equal(pane.results.report.total, 1)
    assert_equal(pane.results.report.failed(), 1)
    assert_equal(pane.results.report.tests[0].output, String("why"))
    assert_true(pane.header_title().endswith(" · 1/1 · 1 failed"))
    assert_true(pane._showing_results())
    pane.close()
    pane.release()
    assert_false(stat_file(path).ok)


def test_install_runner_follows_a_git_hooks_test_report() raises:
    """A git command started with ``report_tests`` hands its hooks the
    report file and the pytest plugin, through git: a pre-commit hook's
    report shows as progress after the label while the commit runs, and
    the file goes when the child is reaped."""
    var dir = _temp_path(String("_hook_report"))
    _rm_rf(dir)
    _ensure_dir(dir)
    assert_equal(_run_git(dir, string_list(String("init"), String("-q"))), 0)
    _ = _run_git(dir, string_list(
        String("config"), String("user.email"), String("test@example.com"),
    ))
    _ = _run_git(dir, string_list(
        String("config"), String("user.name"), String("Test"),
    ))
    # The hook reports two tests (naming the one that ran after what
    # ``PYTEST_ADDOPTS`` it got), then holds the commit until the test
    # says go — bounded, so a failed test can't leave it running.
    var go = dir + String("/go")
    var hook = dir + String("/.git/hooks/pre-commit")
    assert_true(write_file(hook, String(
        "#!/bin/sh\n"
        "printf '%s\\n' '{\"event\": \"collected\", \"total\": 2}'"
        " >> \"$TEST_REPORT_URL\"\n"
        "printf '{\"event\": \"result\", \"id\": \"%s\","
        " \"outcome\": \"passed\"}\\n' \"$PYTEST_ADDOPTS\""
        " >> \"$TEST_REPORT_URL\"\n"
        "i=0\n"
        "while [ ! -e '") + go + String("' ] && [ $i -lt 1000 ]; do"
        " sleep 0.01; i=$((i+1)); done\n"
    )))
    _ = capture_command(string_list(String("chmod"), String("+x"), hook))
    var r = InstallRunner()
    var argv = _git_argv(dir, string_list(
        String("commit"), String("--allow-empty"), String("-q"),
        String("-m"), String("x"),
    ))
    r.start_argv(String("git commit"), argv^, String("Running "),
        report_tests=True)
    var path = r.report.path.copy()
    assert_true(len(path.as_bytes()) > 0)
    var waited = 0
    while r.title_suffix != String(" · 1/2") and waited < 5000:
        _ = r.tick()
        sleep_ms(5)
        waited += 5
    assert_equal(r.title_suffix, String(" · 1/2"))
    assert_true(r.is_active())
    # The hook got the plugin too, so a pytest in it would report.
    assert_true(r.report.tests[0].id.endswith(String("-p turbokod_pytest")))
    assert_true(write_file(go, String("")))
    var result = Optional[InstallResult]()
    waited = 0
    while not result and waited < 10000:
        result = r.tick()
        sleep_ms(5)
        waited += 5
    assert_true(Bool(result))
    assert_true(result.value().ok())
    assert_false(stat_file(path).ok)
    assert_equal(r.title_suffix, String(""))
    _rm_rf(dir)


def test_terminal_shell_reports_its_runs_into_the_title() raises:
    """A terminal's shell gets the report file and the pytest plugin, so
    whatever runs tests in it — the user, Claude, a git hook — shows its
    progress in the pane's title. A plain shell's file goes with the
    pane."""
    var saved_shell = getenv_value(String("SHELL"))
    _ = setenv_value(String("SHELL"), String("/bin/sh"))
    var pane = TerminalPane()
    pane.startup_command = String(
        "case \"$PYTEST_ADDOPTS\" in *turbokod_pytest*)"
        " printf '%s\\n' '{\"event\": \"collected\", \"total\": 3}'"
        " '{\"event\": \"result\", \"id\": \"t\", \"outcome\": \"failed\"}'"
        " >> \"$TEST_REPORT_URL\";; esac"
    )
    pane.ensure_started()
    var path = pane.results.report.path.copy()
    assert_true(len(path.as_bytes()) > 0)
    var waited = 0
    while not pane.header_title().endswith(String(" · 1/3 · 1 failed")) \
            and waited < 5000:
        pane.tick()
        sleep_ms(5)
        waited += 5
    assert_true(pane.header_title().endswith(String(" · 1/3 · 1 failed")))
    assert_true(pane.results.report.one_run)
    pane.close()
    pane.release()
    assert_false(stat_file(path).ok)
    if len(saved_shell.as_bytes()) > 0:
        _ = setenv_value(String("SHELL"), saved_shell)


def test_test_pane_mirrors_a_run_from_elsewhere() raises:
    """The Tests panel shows another run's report as a copy: titled with
    where it runs, always as results, never touching that run's file. A
    change to the same run isn't a new one; a start-over is; a run of
    the pane's own ends the mirror."""
    var pane = TestPane()
    var r = _sample_report()
    r.path = String("/elsewhere/report.jsonl")
    assert_true(pane.mirror(r.path, r.copy(), String("git commit")))
    assert_true(pane.mirroring())
    assert_equal(pane.results.report.path, String(""))
    assert_equal(
        pane.header_title(),
        String("Tests — running (git commit) · 2/4 · 1 failed"),
    )
    assert_true(pane._showing_results())
    var g = pane.results.report.generation
    _feed(r, String('{"event": "finish", "exit_code": 1}\n'))
    assert_false(pane.mirror(r.path, r.copy(), String("git commit")))
    assert_equal(pane.results.report.generation, g)
    assert_true(pane.header_title().startswith(String("Tests — failed (1)")))
    # The same file starting over (a terminal's next run) is a new run.
    r.generation += 1
    assert_true(pane.mirror(r.path, r.copy(), String("git commit")))
    assert_true(pane.results.report.generation > g)
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("true"))
    pane.run(String("/bin/sh"), args, String("/"))
    assert_false(pane.mirroring())
    pane.close()
    pane.release()


def test_desktop_mirrors_outside_runs_into_the_tests_panel() raises:
    """A terminal's run opens the Tests panel and follows it there; a
    finished run that was never shown (a re-attached terminal's last)
    doesn't take the panel; the panel's own run keeps it."""
    var desktop = Desktop()
    var path = _temp_path(String("mirror-term.jsonl"))
    var term = TerminalPane()
    term.results.start(path, one_run=True)
    _ = write_file(path, String(
        '{"event": "collected", "total": 3}\n'
        '{"event": "result", "id": "a", "outcome": "passed"}\n'
    ))
    term.results.poll()
    desktop.terminal_panes.append(term^)
    desktop._mirror_test_runs()
    assert_true(desktop.test_pane.mirroring())
    assert_true(desktop.test_pane.visible)
    assert_true(desktop._test_output_held)
    assert_equal(desktop.test_pane.mirror_label, String("Terminal"))
    assert_equal(desktop.test_pane.results.report.total, 3)
    # Closed by the user: further results of the same run don't reopen it.
    desktop._test_output_held = False
    desktop.test_pane.visible = False
    _ = write_file(path, String(
        '{"event": "collected", "total": 3}\n'
        '{"event": "result", "id": "a", "outcome": "passed"}\n'
        '{"event": "result", "id": "b", "outcome": "failed"}\n'
        '{"event": "finish", "exit_code": 1}\n'
    ))
    desktop.terminal_panes[0].results.poll()
    desktop._mirror_test_runs()
    assert_false(desktop._test_output_held)
    assert_equal(desktop.test_pane.results.report.failed(), 1)
    assert_true(desktop.test_pane.results.report.finished)
    # Another terminal whose report is a finished run: old news.
    var other_path = _temp_path(String("mirror-old.jsonl"))
    var other = TerminalPane()
    other.results.start(other_path, one_run=True)
    _ = write_file(other_path, String(
        '{"event": "collected", "total": 1}\n'
        '{"event": "finish", "exit_code": 0}\n'
    ))
    other.results.poll()
    desktop.terminal_panes.append(other^)
    desktop._mirror_test_runs()
    assert_equal(desktop.test_pane.mirror_source, path)
    # The next run in the first terminal is new: it opens the panel.
    _ = write_file(path, String(
        '{"event": "collected", "total": 3}\n'
        '{"event": "result", "id": "a", "outcome": "passed"}\n'
        '{"event": "result", "id": "b", "outcome": "failed"}\n'
        '{"event": "finish", "exit_code": 1}\n'
        '{"event": "collected", "total": 7}\n'
    ))
    desktop.terminal_panes[0].results.poll()
    desktop._mirror_test_runs()
    assert_true(desktop._test_output_held)
    assert_equal(desktop.test_pane.results.report.total, 7)
    desktop.terminal_panes[0].results.discard()
    desktop.terminal_panes[1].results.discard()


def test_git_view_shows_the_hooks_tests() raises:
    """A git op whose hooks ran tests shows them in the git view itself:
    followed from the runner's report (its final state once reaped), as
    the output overlay's first page, Tab to git's output and back, and
    Enter on a test opens it."""
    var local_changes = LocalChanges()
    local_changes._git_op_label = String("git commit")
    var r = _sample_report()
    r.path = String("/elsewhere/hook.jsonl")
    r.finished = True
    r.exit_code = 1
    local_changes.git_runner.last_report = r^
    local_changes._follow_op_tests()
    assert_equal(local_changes.op_tests.report.failed(), 1)
    assert_equal(local_changes.op_tests.report.path, String(""))
    local_changes._open_output_overlay(String("pytest....Failed\n"))
    assert_true(local_changes._output_shows_tests)
    # A native git window shows the same page over its content.
    assert_equal(local_changes.native_tests(), 2)
    assert_true(local_changes.native_tests_available())
    assert_true(local_changes.native_tests_title().startswith(
        String("git commit — tests failed"),
    ))
    var screen = Rect(0, 0, 100, 30)
    var canvas = Canvas(100, 30)
    local_changes._paint_op_tests(canvas, screen, False)
    assert_true(_row(canvas, 1).find(String("git commit — tests failed · 2/4")).or_else(-1) >= 0)
    _ = local_changes._handle_overlay_key(_key_event(KEY_TAB))
    assert_false(local_changes._output_shows_tests)
    # Git's output: the native window's alert, with a way back.
    assert_equal(local_changes.native_tests(), 0)
    assert_true(local_changes.native_tests_available())
    _ = local_changes._handle_overlay_key(_key_event(KEY_TAB))
    assert_true(local_changes._output_shows_tests)
    # The failure is selected; Enter opens it at its line.
    assert_equal(local_changes.op_tests.selected, 1)
    _ = local_changes._handle_overlay_key(_key_event(KEY_ENTER))
    assert_true(local_changes.submitted)
    assert_equal(local_changes.selected_path, String("/p/t.py"))
    assert_equal(local_changes.selected_line, 7)


def test_native_git_window_reads_the_ops_tests() raises:
    """The native results views reach the git op's tests through their own
    tag, so a git window shows them with the Tests panel's views."""
    var desktop = Desktop()
    desktop.local_changes.op_tests.report = _sample_report()
    var st = desktop.native_test_state(GIT_TESTS_TAG, -1, -1)
    assert_equal(json_get_int(st, String("count"), -1), 2)
    var nothing = desktop.native_test_state(0, -1, -1)
    assert_equal(json_get_int(nothing, String("count"), -1), 0)


def test_test_pane_scrollback_has_a_scroll_bar() raises:
    """The test pane's output reserves the framework scroll bar's column
    and shows the bar once there's history; a press on its up arrow
    scrolls the scrollback."""
    var pane = TestPane()
    pane.visible = True
    var panel = Rect(0, 10, 60, 30)
    var canvas = Canvas(60, 30)
    pane.paint(canvas, panel)
    var cols = pane.vt.cols()
    assert_equal(cols, pane.selection._last_body.width())
    assert_false(pane.scroll_bar.bar.metrics().present)
    for number in range(200):
        pane.vt.feed_string(String("line ") + String(number) + String("\r\n"))
    pane.paint(canvas, panel)
    assert_equal(pane.vt.cols(), cols)
    assert_true(pane.scroll_bar.bar.metrics().present)
    # The bar sits right of the grid.
    var bar_x = pane.scroll_bar.bar.x
    assert_true(bar_x >= pane.selection._last_body.b.x)
    # Its up arrow scrolls one row into history.
    var top = pane.scroll_bar.bar.top
    _ = pane.handle_mouse(
        Event.mouse_event(Point(bar_x, top), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    assert_equal(pane.vt.view_offset(), 1)
    pane.release()


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
