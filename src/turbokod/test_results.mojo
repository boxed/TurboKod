"""The test panes' results view: a run's live report, laid out.

Shared by the two panes that run tests — ``TestPane`` (the pty-backed pane)
and the tmux tests pane (``TerminalPane`` with ``tests``) — which own the
child and the terminal grid and hand their body to this view once the
runner reports. The view owns the
``TestReport`` the runner writes (see ``test_report.mojo``), and paints:

* row 0, a progress bar with the counts per outcome;
* row 1, the test in progress, or how the run ended;
* below, split in two: the **list** of every test with an icon for its
  state, and the **detail** of the selected one — its id (a link to the
  test), outcome and duration, message, and the traceback and captured
  output, wrapped, with ``File "...", line N`` / ``path:N`` spans clickable
  like the terminal grid's. A landscape body (wider than tall, in pixels:
  cells are twice as tall as wide) puts the list on the left and the detail
  on the right; a portrait one the list on top. The divider is a
  ``SplitArea``, so it drags (a double click resets it), with each
  orientation's position remembered on its own (the host keeps them in
  ``config.test_split_wide`` / ``test_split_tall``). Each half scrolls with
  its own ``ScrollBarArea``.

Until the user picks a test the first failure is selected as soon as it
arrives. Up / Down move the selection, Page Up / Down scroll the detail,
Home / End go to the first / last test and Enter (or a double click in the
list) opens the selected one. The detail's text selects like the terminal
grid's — drag, double click a word, triple click a line, Shift+click to
extend — and Cmd+C (or Edit ▸ Copy, through the pane) copies it, a wrapped
line joined back into one.

The view paints on the screen canvas, its chrome — the header, the list,
the divider and the scroll bars — in the UI's cells and font like any
other pane's, and only the detail's text in a ``GridFrame`` of the content
font (the test panes': the terminal font, which may have a size of its
own). Its coordinates are the screen's, but for the detail's, which are
that grid's (``_detail_frame.map``).

In the macOS-style and Mac OS 9 looks (``Canvas.host_draws_chrome``) the view
paints only blank cells and leaves itself to the host: three ``HostItem``s
(``HOST_TEST_HEADER`` / ``_LIST`` / ``_DETAIL``, tagged ``host_tag``) say
where its regions are, ``native_state`` / ``native_detail`` what's in them
— the list incrementally, by each test's ``stamp`` — and ``native_act``
takes the host's clicks back. The split divider stays the core's.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import (
    Canvas, HOST_TEST_DETAIL, HOST_TEST_HEADER, HOST_TEST_LIST, HostItem,
    HostKind,
    SCALE_ONE,
)
from .json import JsonValue, json_array, json_bool, json_int, json_object, json_str
from .cell import Cell, FONT_TERMINAL
from .colors import (
    Attr, BLACK, DARK_GRAY, LIGHT_CYAN, LIGHT_GRAY, LIGHT_GREEN,
    LIGHT_MAGENTA, LIGHT_RED, LIGHT_YELLOW, PANE_BG, PANE_FG, STYLE_BOLD,
    WHITE,
)
from .events import (
    Event, EVENT_KEY, KEY_DOWN, KEY_END, KEY_ENTER, KEY_HOME, KEY_PAGEDOWN,
    KEY_PAGEUP, KEY_UP, MOD_META, MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT,
    MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .grid_frame import GridFrame
from .output_links import extract_all_links, link_at, OutputLink, paint_row_links
from .scrollbar import ScrollBarArea
from .split_area import SplitArea
from .clipboard import clipboard_copy
from .string_utils import (
    byte_of_cell_in, char_width, codepoint_at, display_columns, text_cells,
)
from .test_report import (
    OUTCOME_ERROR, OUTCOME_FAILED, OUTCOME_PASSED, OUTCOME_RUNNING,
    OUTCOME_SKIPPED, OUTCOME_XFAILED, OUTCOME_XPASSED, TestReport,
)




def outcome_icon(outcome: UInt8) -> Tuple[String, UInt8]:
    """The list's icon for a test's state, and its color."""
    if outcome == OUTCOME_PASSED:
        return (String("✓"), LIGHT_GREEN)
    if outcome == OUTCOME_FAILED:
        return (String("✗"), LIGHT_RED)
    if outcome == OUTCOME_ERROR:
        return (String("⚠"), LIGHT_MAGENTA)
    if outcome == OUTCOME_SKIPPED:
        return (String("↷"), LIGHT_YELLOW)
    if outcome == OUTCOME_XFAILED:
        return (String("x"), LIGHT_GRAY)
    if outcome == OUTCOME_XPASSED:
        return (String("!"), LIGHT_YELLOW)
    return (String("▸"), LIGHT_CYAN)


def outcome_name(outcome: UInt8) -> String:
    if outcome == OUTCOME_PASSED:
        return String("passed")
    if outcome == OUTCOME_FAILED:
        return String("failed")
    if outcome == OUTCOME_ERROR:
        return String("error")
    if outcome == OUTCOME_SKIPPED:
        return String("skipped")
    if outcome == OUTCOME_XFAILED:
        return String("expected failure")
    if outcome == OUTCOME_XPASSED:
        return String("unexpectedly passed")
    return String("running")


comptime DEFAULT_SPLIT = 400
"""The list's share of the split (thousandths) until the user drags it."""


def is_landscape(width: Int, height: Int) -> Bool:
    """Whether a ``width`` x ``height`` cell area is wider than tall on
    screen — a cell is half as wide as it is tall."""
    return width >= 2 * height


struct TestResultsView(Copyable, Movable):
    var report: TestReport
    """What the runner reported about the current run (nothing, for a
    runner that doesn't speak the protocol)."""
    var selected: Int
    """``report.tests`` position of the test the detail shows; -1 none."""
    var _picked: Bool
    """The user chose ``selected``; until then it follows the first
    failure."""
    var _reveal: Bool
    """Scroll the list to ``selected`` on the next paint."""
    var split_wide: SplitArea
    """The divider of the side-by-side layout (list left)."""
    var split_tall: SplitArea
    """The divider of the stacked layout (list on top)."""
    var _list_scroll: Int
    var _list_moved: Bool
    """The user scrolled the list. Until then, while nothing is selected,
    it follows the newest test."""
    var _list_bar: ScrollBarArea
    var _list_rect: Rect
    """Where the list was last painted, in screen cells (``Rect.empty``
    when it wasn't)."""
    var _detail_scroll: Int
    var _detail_bar: ScrollBarArea
    var _detail_rect: Rect
    """The detail's half of the split, scroll bar included."""
    var _detail_frame: GridFrame
    """The detail's text, in the content font's cells (``paint``'s
    ``content_font``): its own size when that font has one."""
    var _rows: List[ResultRow]
    """The detail laid out for ``_rows_width`` columns from report
    ``_rows_version`` and test ``_rows_selected``; rebuilt when any
    changes."""
    var _rows_version: Int
    var _rows_width: Int
    var _rows_selected: Int
    var _last_links: List[OutputLink]
    var _clicked: Optional[OutputLink]
    var _selection_anchor: Point
    """Where the detail's text selection starts: ``y`` a ``_rows`` index,
    ``x`` a cell column of that row's text."""
    var _selection_focus: Point
    """Where it ends — the end that moves while dragging."""
    var _selection_dragging: Bool
    """Between a press in the detail and its release."""
    var _selection_placed: Bool
    """A press put the anchor down (so a Shift+click has a place to
    extend from); dropped when the rows it points into go."""
    var host_tag: Int
    """The pane this view belongs to, on its host items (0 the test pane,
    1 + i the tmux tests pane ``terminal_panes[i]``). Set by the host."""
    var _running: Bool
    var _started: Bool
    var _exited: Bool
    var _exit_code: Int
    """The run's state as of the last paint, for ``native_state``."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.report = TestReport()
        self.selected = -1
        self._picked = False
        self._reveal = False
        self.split_wide = SplitArea(
            DEFAULT_SPLIT, min_first=12, min_second=16,
        )
        self.split_tall = SplitArea(DEFAULT_SPLIT, min_first=2, min_second=3)
        self._list_scroll = 0
        self._list_moved = False
        self._list_bar = ScrollBarArea()
        self._list_rect = Rect.empty()
        self._detail_scroll = 0
        self._detail_bar = ScrollBarArea()
        self._detail_rect = Rect.empty()
        self._detail_frame = GridFrame.empty(FONT_TERMINAL)
        self._rows = List[ResultRow]()
        self._rows_version = -1
        self._rows_width = -1
        self._rows_selected = -1
        self._last_links = List[OutputLink]()
        self._clicked = Optional[OutputLink]()
        self._selection_anchor = Point(0, 0)
        self._selection_focus = Point(0, 0)
        self._selection_dragging = False
        self._selection_placed = False
        self.host_tag = 0
        self._running = False
        self._started = False
        self._exited = False
        self._exit_code = 0

    def _forget_view(mut self):
        self.selected = -1
        self._picked = False
        self._list_scroll = 0
        self._list_moved = False
        self._detail_scroll = 0
        self.clear_selection()

    def start(mut self, report_path: String, one_run: Bool = False):
        """A new run, reporting into ``report_path`` (empty: not at all).
        ``one_run``: see ``TestReport.one_run``."""
        self.report.reset(report_path, one_run=one_run)
        self._forget_view()

    def attach(mut self, report_path: String, one_run: Bool = False):
        """Follow a run already in progress (a tmux session that outlived
        the app): read its report from the start, keeping the file."""
        self.report.reset(report_path, fresh=False, one_run=one_run)
        self._forget_view()

    def show(mut self, var report: TestReport):
        """Show ``report``, a new run's, in place of the one shown."""
        self.report = report^
        self._forget_view()

    def poll(mut self):
        var g = self.report.generation
        _ = self.report.poll()
        if self.report.generation != g:
            # A ``one_run`` report started over: its tests are new ones.
            self._forget_view()

    def discard(mut self):
        self.report.discard()

    def set_splits(mut self, wide: Int, tall: Int):
        """Put the dividers where the host remembers them (thousandths),
        unless one is being dragged."""
        if not self.split_wide.dragging:
            self.split_wide.fraction = wide
        if not self.split_tall.dragging:
            self.split_tall.fraction = tall

    def take_split_change(mut self) -> Bool:
        """True once after the user moved a divider."""
        var a = self.split_wide.take_changed()
        var b = self.split_tall.take_changed()
        return a or b

    def pointer_shape(self, pos: Point) -> String:
        """The resize cursor over a divider (``pos`` a screen cell);
        empty elsewhere."""
        var s = self.split_wide.pointer_shape(pos)
        if len(s.as_bytes()) > 0:
            return s
        return self.split_tall.pointer_shape(pos)

    def hide(mut self):
        """The view isn't on screen this frame."""
        self.split_wide.hide()
        self.split_tall.hide()
        self._list_bar.hide()
        self._detail_bar.hide()
        self._list_rect = Rect.empty()
        self._detail_rect = Rect.empty()
        self._detail_frame.rect = Rect.empty()
        self._detail_frame.grid = Rect.empty()
        self._last_links = List[OutputLink]()

    def take_link(mut self) -> Optional[OutputLink]:
        """The link clicked (or opened with Enter) since the last call."""
        var l = self._clicked
        self._clicked = Optional[OutputLink]()
        return l

    def title_suffix(self) -> String:
        """`` · 45/120 · 3 failed`` for the pane's title; empty while the
        runner hasn't reported."""
        return self.report.progress_suffix()

    # --- selection ------------------------------------------------------

    def select(mut self, index: Int):
        """Show test ``index`` (clamped) — the user's pick from now on."""
        var length = len(self.report.tests)
        if length == 0:
            return
        var test_index = max(0, min(index, length - 1))
        if test_index != self.selected:
            self._detail_scroll = 0
            self.clear_selection()
        self.selected = test_index
        self._picked = True
        self._reveal = True

    def _follow_first_failure(mut self):
        if self._picked:
            return
        ref tests = self.report.tests
        for test_index in range(len(tests)):
            if tests[test_index].outcome == OUTCOME_FAILED \
                    or tests[test_index].outcome == OUTCOME_ERROR:
                if self.selected != test_index:
                    self.selected = test_index
                    self._detail_scroll = 0
                    self.clear_selection()
                    self._reveal = True
                return

    # --- paint ----------------------------------------------------------

    def paint(
        mut self, mut canvas: Canvas, area: Rect, bg: Attr,
        content_font: UInt8, running: Bool, started: Bool, exited: Bool,
        exit_code: Int,
    ):
        """Paint the view over ``area`` of the screen ``canvas``. The
        chrome — header, list, divider, scroll bars — is the canvas's own
        (UI) cells; the detail's text is a grid in ``content_font``'s
        (the test panes': the terminal font, at its own size if it has
        one)."""
        self._last_links = List[OutputLink]()
        self._running = running
        self._started = started
        self._exited = exited
        self._exit_code = exit_code
        canvas.fill(area, String(" "), bg)
        if canvas.host_draws_chrome:
            self._paint_for_host(canvas, area)
            return
        var w = area.width()
        var height = area.height()
        self._paint_progress(canvas, area, running, started)
        if height >= 2:
            var status = self._status_line(running, exited, exit_code)
            _ = canvas.put_text(
                Point(area.a.x + 1, area.a.y + 1), status[0], status[1],
                max_x=area.b.x,
            )
        var top = 2 if height > 2 else height
        if height - top <= 0 or w < 4:
            self.hide()
            return
        self._follow_first_failure()
        var body = Rect(area.a.x, area.a.y + top, area.b.x, area.b.y)
        var halves: Tuple[Rect, Rect]
        if is_landscape(w, height - top):
            self.split_tall.hide()
            halves = self.split_wide.layout(body, True)
            self.split_wide.paint(canvas)
        else:
            self.split_wide.hide()
            halves = self.split_tall.layout(body, False)
            self.split_tall.paint(canvas)
        self._list_rect = halves[0]
        self._detail_rect = halves[1]
        self._paint_list(canvas)
        if self._detail_rect.is_empty():
            self._detail_bar.hide()
            self._detail_frame.rect = Rect.empty()
            self._detail_frame.grid = Rect.empty()
        else:
            self._paint_detail(canvas, bg, content_font)

    def _paint_for_host(mut self, mut canvas: Canvas, area: Rect):
        """The native looks: the same layout, the regions as host items
        over blank cells, the divider the split's own item."""
        var w = area.width()
        var height = area.height()
        self._list_bar.hide()
        self._detail_bar.hide()
        self._follow_first_failure()
        var top = min(2, height)
        self._host_region(
            canvas, HOST_TEST_HEADER,
            Rect(area.a.x, area.a.y, area.b.x, area.a.y + top),
        )
        if height - top <= 0 or w < 4:
            self.split_wide.hide()
            self.split_tall.hide()
            self._list_rect = Rect.empty()
            self._detail_rect = Rect.empty()
            return
        var body = Rect(area.a.x, area.a.y + top, area.b.x, area.b.y)
        var halves: Tuple[Rect, Rect]
        if is_landscape(w, height - top):
            self.split_tall.hide()
            halves = self.split_wide.layout(body, True)
            self.split_wide.paint(canvas)
        else:
            self.split_wide.hide()
            halves = self.split_tall.layout(body, False)
            self.split_tall.paint(canvas)
        self._list_rect = halves[0]
        self._detail_rect = halves[1]
        self._host_region(canvas, HOST_TEST_LIST, halves[0])
        if not halves[1].is_empty():
            self._host_region(canvas, HOST_TEST_DETAIL, halves[1])

    def _host_region(self, mut canvas: Canvas, kind: HostKind, rect: Rect):
        canvas.add_host_item(HostItem(
            kind, (rect.a.x - canvas.origin.x) * SCALE_ONE,
            (rect.a.y - canvas.origin.y) * SCALE_ONE,
            rect.width() * SCALE_ONE, rect.height() * SCALE_ONE, False, False,
            0, 0, Attr(WHITE, PANE_BG), self.host_tag, String(""),
        ))

    # --- the host's side (native looks) ---------------------------------

    def native_state(self, generation: Int, version: Int) -> JsonValue:
        """What the native header and list show: ``{generation, version,
        count, rows: [[index, outcome, id]], selected, picked, reporting,
        total, done, failed, counts, status, tone, waiting}``. ``rows`` are
        the tests changed since ``version`` of run ``generation`` — all of
        them when the host has another run's. ``outcome`` is an
        ``OUTCOME_*`` (6 running); ``tone`` 0 neutral, 1 good, 2 bad."""
        ref report = self.report
        var object = json_object()
        object.put(String("generation"), json_int(report.generation))
        object.put(String("version"), json_int(report.version))
        object.put(String("count"), json_int(len(report.tests)))
        var all = generation != report.generation
        var rows = json_array()
        for test_index in range(len(report.tests)):
            ref t = report.tests[test_index]
            if not all and t.stamp <= version:
                continue
            var row = json_array()
            row.append(json_int(test_index))
            row.append(json_int(Int(t.outcome)))
            row.append(json_str(t.id))
            rows.append(row)
        object.put(String("rows"), rows)
        object.put(String("selected"), json_int(self.selected))
        object.put(String("picked"), json_bool(self._picked))
        object.put(String("reporting"), json_bool(report.reporting()))
        object.put(String("total"), json_int(report.total))
        object.put(String("done"), json_int(report.done()))
        object.put(String("failed"), json_int(report.failed()))
        var counts = json_array()
        for ref count in report.counts:
            counts.append(json_int(count))
        object.put(String("counts"), counts)
        var st = self._status_line(self._running, self._exited, self._exit_code)
        object.put(String("status"), json_str(st[0]))
        var tone = 0
        if st[1].fg == LIGHT_GREEN:
            tone = 1
        elif st[1].fg == LIGHT_RED:
            tone = 2
        object.put(String("tone"), json_int(tone))
        object.put(String("waiting"), json_str(
            String("") if report.reporting()
            else _waiting_message(self._running, self._started)
        ))
        return object^

    def native_detail(self) -> JsonValue:
        """The selected test for the native detail: ``{index, outcome, id,
        file, line, state, text, links: [[line, start, end, path, n,
        url]]}`` — ``text`` the message and output (escape sequences
        removed), ``links`` the spans in it to make clickable (0-based
        line, cell columns, the target's 1-based line ``n``).
        ``index`` -1 when nothing is selected."""
        var object = json_object()
        ref tests = self.report.tests
        if self.selected < 0 or self.selected >= len(tests):
            object.put(String("index"), json_int(-1))
            object.put(String("hint"), json_str(
                String("Select a test to see its output.") if len(tests) > 0
                else String("")
            ))
            return object^
        ref t = tests[self.selected]
        object.put(String("index"), json_int(self.selected))
        object.put(String("outcome"), json_int(Int(t.outcome)))
        object.put(String("id"), json_str(t.id))
        object.put(String("file"), json_str(t.file))
        object.put(String("line"), json_int(t.line))
        var state = outcome_name(t.outcome)
        if t.outcome != OUTCOME_RUNNING:
            state = state + String(" in ") + _duration(t.duration_ms)
        object.put(String("state"), json_str(state))
        var text = clean_output(t.message)
        var out = clean_output(t.output)
        if len(out.as_bytes()) > 0:
            if len(text.as_bytes()) > 0:
                text = text + String("\n\n")
            text = text + out
        object.put(String("text"), json_str(text))
        var links = json_array()
        var lines = List(text.split("\n"))
        for line_index in range(len(lines)):
            var hits = extract_all_links(String(lines[line_index]))
            for ref hit in hits:
                var l = json_array()
                l.append(json_int(line_index))
                l.append(json_int(hit.cell_start))
                l.append(json_int(hit.cell_end))
                l.append(json_str(hit.path))
                l.append(json_int(hit.line))
                l.append(json_bool(hit.is_url))
                links.append(l)
        object.put(String("links"), links)
        return object^

    def native_act(mut self, op: Int, index: Int, text: String):
        """A native view's action: ``op`` 0 select test ``index``, 1 open
        test ``index``, 2 open file ``text`` at line ``index``, 3 open URL
        ``text``. An open waits in ``take_link``."""
        if op == 0:
            self.select(index)
        elif op == 1:
            if index >= 0 and index < len(self.report.tests):
                ref t = self.report.tests[index]
                if len(t.file.as_bytes()) > 0:
                    self._clicked = Optional[OutputLink](OutputLink(
                        0, 0, 0, t.file, max(t.line, 1), False,
                    ))
        elif op == 2 and len(text.as_bytes()) > 0:
            self._clicked = Optional[OutputLink](OutputLink(
                0, 0, 0, text, max(index, 1), False,
            ))
        elif op == 3 and len(text.as_bytes()) > 0:
            self._clicked = Optional[OutputLink](OutputLink(
                0, 0, 0, text, 0, True,
            ))

    def _paint_list(mut self, mut canvas: Canvas):
        var area = self._list_rect
        var rows = area.height()
        ref tests = self.report.tests
        var length = len(tests)
        if self._reveal and self.selected >= 0:
            if self.selected < self._list_scroll:
                self._list_scroll = self.selected
            elif self.selected >= self._list_scroll + rows:
                self._list_scroll = self.selected - rows + 1
            self._reveal = False
        elif self.selected < 0 and not self._list_moved:
            self._list_scroll = length - rows
        self._list_scroll = max(0, min(self._list_scroll, length - rows))
        var right = area.b.x - canvas.scroll_bar_cells  # the scroll bar's
        for visible_row in range(rows):
            var ti = self._list_scroll + visible_row
            if ti >= length:
                break
            var y = area.a.y + visible_row
            var icon = outcome_icon(tests[ti].outcome)
            var selection = ti == self.selected
            var text_attr = Attr(BLACK, LIGHT_GRAY) if selection \
                else Attr(WHITE, PANE_BG)
            if selection:
                for x in range(area.a.x, right):
                    canvas.set(x, y, Cell(String(" "), text_attr))
            var icon_attr = Attr(icon[1], LIGHT_GRAY if selection else PANE_BG)
            if selection and icon[1] == LIGHT_GRAY:
                icon_attr = Attr(BLACK, LIGHT_GRAY)
            _ = canvas.put_text(Point(area.a.x + 1, y), icon[0], icon_attr, max_x=right)
            _ = canvas.put_text(
                Point(area.a.x + 3, y), tests[ti].id, text_attr, max_x=right,
            )
        self._list_bar.paint(
            canvas, area, length, self._list_scroll, Attr(PANE_FG, PANE_BG),
        )

    def _paint_detail(mut self, mut canvas: Canvas, bg: Attr, font: UInt8):
        var area = self._detail_rect
        var text_rect = Rect(
            area.a.x, area.a.y, area.b.x - canvas.scroll_bar_cells, area.b.y,
        )
        self._detail_frame.slot = font
        var grid = self._detail_frame.begin(canvas, text_rect, bg)
        var g = self._detail_frame.grid
        var rows = g.height()
        var x0 = g.a.x + 1
        var right = g.b.x
        self._layout_detail(right - x0)
        var total = len(self._rows)
        self._detail_scroll = max(0, min(self._detail_scroll, total - rows))
        for visible_row in range(rows):
            var detail_row = self._detail_scroll + visible_row
            if detail_row >= total:
                break
            ref row = self._rows[detail_row]
            var y = g.a.y + visible_row
            var adv = grid.put_text(Point(x0, y), row.text, row.attr, max_x=right)
            var span = self._selected_cells(detail_row)
            for x in range(x0 + span[0], min(x0 + span[1], right)):
                var c = grid.get(x, y)
                c.attr = Attr(c.attr.bg, c.attr.fg, c.attr.style)
                grid.set(x, y, c^)
            # Links are hit-tested in the grid's coordinates, which
            # ``_detail_frame.map`` takes a click into.
            if len(row.path.as_bytes()) > 0:
                self._last_links.append(OutputLink(
                    y, x0, x0 + adv, row.path, max(row.line, 1), False,
                ))
                continue
            paint_row_links(
                grid, row.text, y, x0, right, Point(0, 0), self._last_links,
            )
        self._detail_frame.end(canvas, grid^)
        self._detail_bar.paint(
            canvas, area, total, self._detail_scroll, Attr(PANE_FG, PANE_BG),
        )

    def _layout_detail(mut self, width: Int):
        """Lay the selected test out as detail rows ``width`` columns
        wide, unless nothing changed since the last layout."""
        if self._rows_version == self.report.version \
                and self._rows_width == width \
                and self._rows_selected == self.selected:
            return
        if self._rows_width != width or self._rows_selected != self.selected:
            # The rows the selection points into are going.
            self.clear_selection()
        self._rows_version = self.report.version
        self._rows_width = width
        self._rows_selected = self.selected
        self._rows = List[ResultRow]()
        if width <= 2:
            return
        var dim = Attr(LIGHT_GRAY, PANE_BG)
        if self.selected < 0 or self.selected >= len(self.report.tests):
            if len(self.report.tests) > 0:
                self._rows.append(ResultRow(
                    String("Select a test to see its output."), dim,
                    String(""), 0, False,
                ))
            return
        ref t = self.report.tests[self.selected]
        var icon = outcome_icon(t.outcome)
        self._rows.append(ResultRow(
            icon[0] + String(" ") + t.id, Attr(icon[1], PANE_BG, STYLE_BOLD),
            t.file, t.line, False,
        ))
        var state = outcome_name(t.outcome)
        if t.outcome != OUTCOME_RUNNING:
            state = state + String(" in ") + _duration(t.duration_ms)
        self._rows.append(
            ResultRow(String("  ") + state, dim, String(""), 0, False)
        )
        if len(t.message.as_bytes()) > 0:
            self._rows.append(ResultRow(String(""), dim, String(""), 0, False))
            _append_wrapped(
                self._rows, t.message, String(""), width, Attr(WHITE, PANE_BG),
            )
        if len(t.output.as_bytes()) > 0:
            self._rows.append(ResultRow(String(""), dim, String(""), 0, False))
            _append_wrapped(self._rows, t.output, String(""), width, dim)

    def _paint_progress(
        self, mut canvas: Canvas, area: Rect, running: Bool, started: Bool,
    ):
        """The first row: ``45/120 [█████░░░░] ✓ 40  ✗ 3  ↷ 2``."""
        ref report = self.report
        var x0 = area.a.x
        var y = area.a.y
        var right_edge = area.b.x
        if not report.reporting():
            var msg = _waiting_message(running, started)
            _ = canvas.put_text(
                Point(x0 + 1, y), msg, Attr(LIGHT_GRAY, PANE_BG), max_x=right_edge,
            )
            return
        var segs = List[Tuple[String, Attr]]()
        _count_seg(segs, OUTCOME_PASSED, report.count(OUTCOME_PASSED))
        _count_seg(segs, OUTCOME_FAILED, report.count(OUTCOME_FAILED))
        _count_seg(segs, OUTCOME_ERROR, report.count(OUTCOME_ERROR))
        _count_seg(segs, OUTCOME_SKIPPED, report.count(OUTCOME_SKIPPED))
        _count_seg(segs, OUTCOME_XFAILED, report.count(OUTCOME_XFAILED))
        _count_seg(segs, OUTCOME_XPASSED, report.count(OUTCOME_XPASSED))
        var right_w = 0
        for ref segment in segs:
            right_w += display_columns(segment[0]) + 2
        var done = report.done()
        var left = String(" ") + String(done)
        if report.total >= 0:
            left = left + String("/") + String(report.total)
        left = left + String(" ")
        var x = x0 + canvas.put_text(
            Point(x0, y), left, Attr(WHITE, PANE_BG, STYLE_BOLD), max_x=right_edge,
        )
        var bar_w = right_edge - x - right_w - 1
        if report.total > 0 and bar_w >= 4:
            var fill = min(done, report.total) * bar_w // report.total
            var fg = LIGHT_RED if report.failed() > 0 else LIGHT_GREEN
            for filled_cells in range(bar_w):
                if filled_cells < fill:
                    canvas.set(x + filled_cells, y, Cell(String("█"), Attr(fg, PANE_BG)))
                else:
                    canvas.set(x + filled_cells, y, Cell(String("░"), Attr(DARK_GRAY, PANE_BG)))
            x += bar_w + 1
        for ref segment in segs:
            x += canvas.put_text(Point(x, y), segment[0], segment[1], max_x=right_edge)
            x += 2

    def _status_line(
        self, running: Bool, exited: Bool, exit_code: Int,
    ) -> Tuple[String, Attr]:
        """Row 1: the test in progress, or how the run ended."""
        ref report = self.report
        if running:
            if len(report.current.as_bytes()) > 0:
                return (String("▸ ") + report.current, Attr(LIGHT_GRAY, PANE_BG))
            if report.reporting():
                return (String("Running…"), Attr(LIGHT_GRAY, PANE_BG))
            return (String(""), Attr(LIGHT_GRAY, PANE_BG))
        if not exited or not report.reporting():
            return (String(""), Attr(LIGHT_GRAY, PANE_BG))
        if report.failed() == 0 and exit_code == 0:
            return (
                String("All ") + String(report.done()) + String(" tests passed"),
                Attr(LIGHT_GREEN, PANE_BG),
            )
        if report.failed() == 0:
            return (
                String("Exited with ") + String(exit_code),
                Attr(LIGHT_RED, PANE_BG),
            )
        return (
            String(report.failed()) + String(" of ") + String(report.done())
                + String(" tests failed"),
            Attr(LIGHT_RED, PANE_BG),
        )

    # --- input ----------------------------------------------------------

    def handle_mouse(mut self, event: Event, inside: Bool) -> Bool:
        """The scroll bars, the wheel, picking a test in the list, and
        clicks on the detail's links and text. ``event`` is in screen
        cells; ``inside`` whether it is over the pane. False for a press
        outside it, which takes focus away. A clicked link waits in
        ``take_link``."""
        # The detail's text is in its own cells.
        var d = self._detail_frame.map(event)
        if self.split_wide.handle_mouse(event) \
                or self.split_tall.handle_mouse(event):
            return True
        var s = self._list_bar.handle_mouse(event)
        if s >= 0:
            self._list_scroll = s
            self._list_moved = True
            return True
        s = self._detail_bar.handle_mouse(event)
        if s >= 0:
            self._detail_scroll = s
            return True
        # A selection drag keeps going past the pane's edge.
        if self._selection_dragging:
            if event.button == MOUSE_BUTTON_LEFT and not event.pressed:
                self._selection_focus = self._detail_pos(d.pos, True)
                self._selection_dragging = False
                return True
            if event.motion:
                self._selection_focus = self._detail_pos(d.pos, True)
                return True
        if not inside:
            return False
        var in_list = self._list_rect.contains(event.pos)
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if event.pressed:
                var step = -3 if event.button == MOUSE_WHEEL_UP else 3
                if in_list:
                    self._list_scroll = max(0, self._list_scroll + step)
                    self._list_moved = True
                else:
                    self.scroll_by(step)
            return True
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion:
            if in_list:
                var row = self._list_scroll + event.pos.y - self._list_rect.a.y
                if row < len(self.report.tests):
                    self.select(row)
                    # A double click opens the test, as Enter does.
                    if event.click_count >= 2:
                        _ = self._open_selected()
                return True
            if not self._detail_frame.rect.contains(event.pos):
                return True
            var li = link_at(self._last_links, d.pos)
            if li >= 0:
                self._clicked = Optional[OutputLink](self._last_links[li])
                return True
            self._detail_press(
                d.pos, Int(event.click_count), (event.mods & MOD_SHIFT) != 0,
            )
        return True

    def scroll_by(mut self, delta: Int):
        """Scroll the detail."""
        self._detail_scroll = max(0, self._detail_scroll + delta)

    def handle_key(mut self, event: Event) -> Bool:
        """Up / Down pick the previous / next test, Home / End the first /
        last, Page Up / Down scroll the detail, Enter opens the selected
        test, Cmd+C copies the detail's selection. False for the rest, which
        go to the child as usual."""
        if event.kind != EVENT_KEY:
            return False
        if event.key == UInt32(ord("c")) and event.mods == MOD_META \
                and self.has_selection():
            _ = self.copy_selection_to_clipboard()
            return True
        if event.mods != MOD_NONE:
            return False
        var page = max(self._detail_frame.grid.height() - 1, 1)
        if event.key == KEY_UP:
            self.select(self.selected - 1 if self.selected > 0 else 0)
            return True
        if event.key == KEY_DOWN:
            self.select(self.selected + 1)
            return True
        if event.key == KEY_HOME:
            self.select(0)
            return True
        if event.key == KEY_END:
            self.select(len(self.report.tests) - 1)
            return True
        if event.key == KEY_PAGEUP:
            self.scroll_by(-page)
            return True
        if event.key == KEY_PAGEDOWN:
            self.scroll_by(page)
            return True
        if event.key == KEY_ENTER:
            return self._open_selected()
        return False

    def _open_selected(mut self) -> Bool:
        """Open the selected test where it's defined (``take_link``).
        False when nothing is selected."""
        if self.selected < 0 or self.selected >= len(self.report.tests):
            return False
        ref t = self.report.tests[self.selected]
        if len(t.file.as_bytes()) > 0:
            self._clicked = Optional[OutputLink](OutputLink(
                0, 0, 0, t.file, max(t.line, 1), False,
            ))
        return True

    # --- the detail's text selection -------------------------------------

    def has_selection(self) -> Bool:
        """Some of the detail's text is selected."""
        return self._selection_placed and not self._selection_dragging \
            and self._selection_anchor != self._selection_focus

    def clear_selection(mut self):
        self._selection_placed = False
        self._selection_dragging = False
        self._selection_anchor = Point(0, 0)
        self._selection_focus = Point(0, 0)

    def _selection_ordered(self) -> Tuple[Point, Point]:
        """The selection's ends in reading order."""
        var a = self._selection_anchor
        var b = self._selection_focus
        if b.y < a.y or (b.y == a.y and b.x < a.x):
            return (b, a)
        return (a, b)

    def _selected_cells(self, row: Int) -> Tuple[Int, Int]:
        """The cell columns ``[lo, hi)`` of ``_rows[row]`` that are
        selected; ``lo == hi`` for none."""
        if not self._selection_placed or self._selection_anchor == self._selection_focus:
            return (0, 0)
        var ends = self._selection_ordered()
        if row < ends[0].y or row > ends[1].y:
            return (0, 0)
        var cells = text_cells(self._rows[row].text)
        var lo = ends[0].x if row == ends[0].y else 0
        var hi = ends[1].x if row == ends[1].y else cells
        return (min(lo, cells), min(hi, cells))

    def selected_text(self) -> String:
        """The selected text, a wrapped line joined back into one."""
        if not self.has_selection():
            return String("")
        var ends = self._selection_ordered()
        var out = String("")
        for row in range(ends[0].y, min(ends[1].y + 1, len(self._rows))):
            ref text = self._rows[row].text
            if row > ends[0].y and not self._rows[row].joined:
                out += String("\n")
            var span = self._selected_cells(row)
            var length = len(text.as_bytes())
            var a = byte_of_cell_in(text, 0, length, span[0])
            var b = byte_of_cell_in(text, 0, length, span[1])
            out += String(StringSpan(unsafe_from_utf8=text.as_bytes()[a:b]))
        return out^

    def copy_selection_to_clipboard(self) -> Bool:
        var text = self.selected_text()
        if len(text.as_bytes()) == 0:
            return False
        clipboard_copy(text)
        return True

    def _detail_pos(mut self, point: Point, drag: Bool) -> Point:
        """The detail position (``_rows`` index, cell column) under
        ``point``, in the detail grid's cells (``_detail_frame.map``).
        ``drag``: past the top or bottom edge, scroll a row that way and
        take the row that comes in."""
        var area = self._detail_frame.grid
        var total = len(self._rows)
        if total == 0 or area.is_empty():
            return Point(0, 0)
        var rows = area.height()
        var y = point.y
        var x = point.x - (area.a.x + 1)
        if y < area.a.y:
            if drag and self._detail_scroll > 0:
                self._detail_scroll -= 1
            y = area.a.y
            x = 0
        elif y >= area.b.y:
            if drag and self._detail_scroll + rows < total:
                self._detail_scroll += 1
            y = area.b.y - 1
            x = 1 << 30
        var row = max(0, min(self._detail_scroll + y - area.a.y, total - 1))
        var cells = text_cells(self._rows[row].text)
        return Point(max(0, min(x, cells)), row)

    def _detail_press(mut self, point: Point, clicks: Int, extend: Bool):
        """A left press on the detail's text: a single click starts a
        drag (Shift: extends from the anchor), a double click selects
        the word, a triple click the whole (unwrapped) line."""
        if len(self._rows) == 0:
            return
        var at = self._detail_pos(point, False)
        if clicks >= 3:
            var first = at.y
            while first > 0 and self._rows[first].joined:
                first -= 1
            var last = at.y
            while last + 1 < len(self._rows) and self._rows[last + 1].joined:
                last += 1
            self._selection_anchor = Point(0, first)
            self._selection_focus = Point(text_cells(self._rows[last].text), last)
        elif clicks == 2:
            var w = _word_cells(self._rows[at.y].text, at.x)
            self._selection_anchor = Point(w[0], at.y)
            self._selection_focus = Point(w[1], at.y)
        elif extend and self._selection_placed:
            self._selection_focus = at
        else:
            self._selection_anchor = at
            self._selection_focus = at
        self._selection_placed = True
        # A word or line stays as picked; the release mustn't move it.
        self._selection_dragging = clicks < 2


def _waiting_message(running: Bool, started: Bool) -> String:
    """What the progress row says while the runner hasn't reported."""
    if running:
        return String("Waiting for test results…")
    if started:
        return String(
            "This runner didn't report results — [▤ Output] has its output."
        )
    return String("No test run yet.")


def _duration(ms: Int) -> String:
    if ms < 1000:
        return String(ms) + String(" ms")
    var tenths = ms // 100
    return String(tenths // 10) + String(".") + String(tenths % 10) + String(" s")


def _word_cells(text: String, col: Int) -> Tuple[Int, Int]:
    """The cell columns ``[lo, hi)`` of the word in ``text`` at cell
    ``col`` — letters, digits and ``_`` (any non-ASCII counts as a
    letter); just that one glyph when it isn't part of a word."""
    var starts = List[Int]()
    var widths = List[Int]()
    var word = List[Bool]()
    var bytes = text.as_bytes()
    var offset = 0
    var cell = 0
    while offset < len(bytes):
        var cp = codepoint_at(text, offset)
        var c = cp[0]
        var width = char_width(c)
        starts.append(cell)
        widths.append(width)
        word.append(
            c >= 0x80 or c == 0x5F or (c >= 0x30 and c <= 0x39)
            or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
        )
        cell += width
        offset += cp[1]
    var k = -1
    for start_index in range(len(starts)):
        if starts[start_index] <= col and col < starts[start_index] + widths[start_index]:
            k = start_index
            break
    if k < 0:
        return (col, col)
    if not word[k]:
        return (starts[k], starts[k] + widths[k])
    var lo = k
    while lo > 0 and word[lo - 1]:
        lo -= 1
    var hi = k
    while hi + 1 < len(starts) and word[hi + 1]:
        hi += 1
    return (starts[lo], starts[hi] + widths[hi])


@fieldwise_init
struct ResultRow(Copyable, Movable):
    """One row of the detail. A row with a ``path`` is the test's header
    and opens it at ``line``; the others are scanned for links."""
    var text: String
    var attr: Attr
    var path: String
    var line: Int
    var joined: Bool
    """The row continues the one above (the rest of a wrapped line), so a
    copy joins the two without a newline."""


def _count_seg(mut segs: List[Tuple[String, Attr]], outcome: UInt8, n: Int):
    if n > 0:
        var icon = outcome_icon(outcome)
        segs.append((icon[0] + String(" ") + String(n), Attr(icon[1], PANE_BG)))


def clean_output(text: String) -> String:
    """``text`` as plain lines for the results list: ANSI escape sequences
    and carriage returns removed, tabs as four spaces."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var offset = 0
    while offset < len(bytes):
        var c = bytes[offset]
        if c == 0x1B:
            # CSI: ESC [ params… final (0x40..0x7E); anything else: ESC x.
            if offset + 1 < len(bytes) and bytes[offset + 1] == 0x5B:
                offset += 2
                while offset < len(bytes) and (bytes[offset] < 0x40 or bytes[offset] > 0x7E):
                    offset += 1
                offset += 1
            else:
                offset += 2
            continue
        if c == 0x0D:
            offset += 1
            continue
        if c == 0x09:
            for _ in range(4):
                out.append(0x20)
            offset += 1
            continue
        out.append(c)
        offset += 1
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def tests_title(exited: Bool, status: String) -> String:
    """A test run's pane title: running, else passed (exit ``status`` "0")
    or failed with it."""
    if not exited:
        return String("Tests — running")
    if status == String("0"):
        return String("Tests — passed")
    return String("Tests — failed (") + status + String(")")


def wrap_cells(line: String, width: Int) -> List[String]:
    """``line`` cut into pieces at most ``width`` cells wide (at least one
    piece, empty for an empty line). Never splits a codepoint."""
    var out = List[String]()
    var bytes = line.as_bytes()
    if width <= 0 or len(bytes) == 0:
        out.append(String(""))
        return out^
    var start = 0
    var cells = 0
    var offset = 0
    while offset < len(bytes):
        var cp = codepoint_at(line, offset)
        var step = cp[1]
        var codepoint_width = char_width(cp[0])
        if cells + codepoint_width > width and offset > start:
            out.append(String(StringSpan(unsafe_from_utf8=bytes[start:offset])))
            start = offset
            cells = 0
        cells += codepoint_width
        offset += step
    out.append(String(StringSpan(unsafe_from_utf8=bytes[start:len(bytes)])))
    return out^


def _append_wrapped(
    mut rows: List[ResultRow], text: String, indent: String, width: Int,
    attr: Attr,
):
    """Each line of ``text`` (cleaned), indented and wrapped to ``width``."""
    var avail = width - display_columns(indent)
    if avail < 1:
        avail = 1
    var clean = clean_output(text)
    # Drop trailing blank lines: the list puts its own gap after a failure.
    var lines = List(clean.split("\n"))
    var length = len(lines)
    while length > 0 and len(String(lines[length - 1]).strip().as_bytes()) == 0:
        length -= 1
    for line_index in range(length):
        var pieces = wrap_cells(String(lines[line_index]), avail)
        for piece_index in range(len(pieces)):
            rows.append(ResultRow(
                indent + pieces[piece_index], attr, String(""), 0, piece_index > 0,
            ))

