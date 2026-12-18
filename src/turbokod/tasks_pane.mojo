"""TasksPane: the repository's tasks — its worktrees — as a docked list.

One row per worktree, the main checkout first, each with what its Desktop
last published (``TaskRegistry``): Claude working or waiting, unseen
pings, uncommitted and unpushed work. Enter or a click shows a task;
``[New]`` / Cmd+Alt+N makes one and ``[Remove]`` / Delete removes the
selected one. The pane only queues what the user asked for
(``take_switch`` / ``take_remove`` / ``take_new``); the Desktop acts on
it. See docs/tasks.md.

It wraps a ``BottomDockedPanel`` for its chrome like the other tool
panes, so it docks to any edge, floats and auto-hides like them.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas
from .colors import (
    Attr, DARK_GRAY, LIGHT_GREEN, LIGHT_RED, LIGHT_YELLOW, PANE_BG, PANE_FG,
    YELLOW,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DELETE, KEY_ENTER,
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE,
)
from .geometry import Point, Rect
from .list_box import ListBox
from .painter import Painter
from .scrollbar import ScrollBarArea
from .string_utils import display_columns, truncate_to_columns
from .task_registry import TaskClaude
from .window import (
    BottomDockedPanel, TitleCommand, handle_bottom_dock_chrome_mouse,
    paint_bottom_dock_chrome,
)


comptime TASKS_PANE_CLOSE = String("tasks:pane_close")
comptime TASKS_NEW = String("tasks:new")
comptime TASKS_REMOVE = String("tasks:remove")

comptime _INDENT = 1
"""The left margin ``ListBox`` puts before a row's text."""


@fieldwise_init
struct TaskRow(Copyable, Movable):
    """One task as the pane shows it."""

    var path: String
    var name: String
    var is_main: Bool
    var current: Bool
    """The task this Desktop has open."""
    var live: Bool
    """A Desktop has it open (so the state below is known)."""
    var claude: TaskClaude
    var unseen: Int
    var dirty: Bool
    var unpushed: Int

    def status(self) -> String:
        """The right-hand column: ``working`` / ``waiting``, ``*`` for
        uncommitted work, ``↑n`` for unpushed commits."""
        var parts = List[String]()
        if self.claude == TaskClaude.working:
            parts.append(String("working"))
        elif self.claude == TaskClaude.blocked:
            parts.append(String("needs you"))
        elif self.claude == TaskClaude.failed:
            parts.append(String("failed"))
        elif self.claude == TaskClaude.idle:
            parts.append(String("waiting"))
        if self.dirty:
            parts.append(String("*"))
        if self.unpushed > 0:
            parts.append(String("↑") + String(self.unpushed))
        return String(" ").join(parts)

def _current_path(rows: List[TaskRow]) -> String:
    """The path of the row marked current; empty when none is."""
    for i in range(len(rows)):
        if rows[i].current:
            return rows[i].path
    return String("")



struct TasksPane(Movable):
    var visible: Bool
    var focused: Bool
    var dock: BottomDockedPanel
    var rows: List[TaskRow]
    var list: ListBox
    """The framework's list control: selection, scroll, keys, mouse and
    the scroll bar, in the theme's list colors."""
    var _bounds: Rect
    """The list's rect at the last paint (where clicks land)."""
    var _rows_right: Int
    """The right edge of the rows at the last paint: the scroll bar, when
    there is one, starts here."""
    var _switch: String
    var _remove: String
    var _new: Bool

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.visible = False
        self.focused = False
        self.dock = BottomDockedPanel(preferred_height=8)
        self.dock.close_button_id = TASKS_PANE_CLOSE
        var cmds = List[TitleCommand]()
        cmds.append(TitleCommand(String("[New]"), TASKS_NEW))
        cmds.append(TitleCommand(String("[Remove]"), TASKS_REMOVE))
        self.dock.commands = cmds^
        self.rows = List[TaskRow]()
        self.list = ListBox()
        self._bounds = Rect(0, 0, 0, 0)
        self._rows_right = 0
        self._switch = String("")
        self._remove = String("")
        self._new = False

    def open(mut self):
        self.visible = True

    def close(mut self):
        self.visible = False
        self.focused = False

    def set_rows(mut self, var rows: List[TaskRow]):
        """Replace the rows, keeping the selection on the same task — or
        moving it to the current one, the first time and whenever the
        current task changes (a switch in place)."""
        var keep = String("")
        var sel = self.list.selected
        if 0 <= sel and sel < len(self.rows):
            keep = self.rows[sel].path
        var was_current = _current_path(self.rows)
        self.rows = rows^
        var follow = _current_path(self.rows) != was_current
        var pick = 0 if len(self.rows) > 0 else -1
        for i in range(len(self.rows)):
            if (follow and self.rows[i].current) \
                    or (not follow and self.rows[i].path == keep):
                pick = i
                break
        self.list.set_selected(pick)

    def unseen_total(self) -> Int:
        """Pings waiting in the tasks this Desktop doesn't have open."""
        var n = 0
        for i in range(len(self.rows)):
            if not self.rows[i].current:
                n += self.rows[i].unseen
        return n

    def header_title(self) -> String:
        var t = String("Tasks")
        var n = self.unseen_total()
        if n > 0:
            t += String(" (") + String(n) + String(" waiting)")
        return t^

    def consume_command_id(mut self) -> String:
        return self.dock.consume_command_id()

    def selected(self) -> Int:
        """The selected row's index, -1 for none."""
        return self.list.selected

    def selected_row(self) -> Optional[TaskRow]:
        var sel = self.list.selected
        if 0 <= sel and sel < len(self.rows):
            return self.rows[sel].copy()
        return None

    # --- what the user asked for ---------------------------------------

    def request_remove_selected(mut self):
        var sel = self.list.selected
        if 0 <= sel and sel < len(self.rows):
            self._remove = self.rows[sel].path

    def take_switch(mut self) -> String:
        var p = self._switch
        self._switch = String("")
        return p^

    def take_remove(mut self) -> String:
        var p = self._remove
        self._remove = String("")
        return p^

    def take_new(mut self) -> Bool:
        var n = self._new
        self._new = False
        return n

    def _activate(mut self, i: Int):
        """Ask for task ``i``. The selection goes back to this Desktop's
        own task: the switch shows another Desktop (or, in place, makes
        task ``i`` the current one), and this pane should highlight its
        own task when it is on screen again, not the one clicked last."""
        if 0 <= i and i < len(self.rows) and not self.rows[i].current:
            self._switch = self.rows[i].path
            for k in range(len(self.rows)):
                if self.rows[k].current:
                    self.list.set_selected(k)

    # --- paint ---------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        if not self.visible or panel.is_empty():
            self._bounds = Rect(0, 0, 0, 0)
            return
        var bg = Attr(PANE_FG, PANE_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        var body = paint_bottom_dock_chrome(
            canvas, painter, panel, self.header_title(), self.focused,
            self.dock, hotkey_label=String(""),
        )
        self._bounds = body
        if body.is_empty():
            return
        if len(self.rows) == 0:
            self.list.paint_empty_hint(
                canvas, body, String("Not a git repository."),
                Attr(DARK_GRAY, PANE_BG),
            )
            return
        var n = len(self.rows)
        self._rows_right = body.b.x - (
            canvas.scroll_bar_cells if ScrollBarArea.overflows(body, n) else 0
        )
        var width = self._rows_right - body.a.x - _INDENT
        var first = self.list.prepare(body, n)
        var end = min(first + body.height(), n)
        var texts = List[String]()
        for i in range(first, end):
            texts.append(_row_text(self.rows[i], width))
        self.list.paint_rows(canvas, body, texts, self.focused, bg)
        # Color what isn't the selection bar: the ping dot, a task no
        # window has open, and the state of its Claude.
        var rows_painter = Painter(Rect(body.a.x, body.a.y, self._rows_right, body.b.y))
        for i in range(first, end):
            if i == self.list.selected:
                continue
            self._tint_row(
                canvas, rows_painter, self.rows[i], body.a.x + _INDENT,
                self._rows_right, body.a.y + i - first,
            )

    def _tint_row(
        self, mut canvas: Canvas, painter: Painter, row: TaskRow,
        x0: Int, x1: Int, y: Int,
    ):
        if not row.current and row.unseen > 0:
            _ = painter.put_text(
                canvas, Point(x0, y), String("●"), Attr(LIGHT_YELLOW, PANE_BG),
            )
        var status = row.status()
        var status_cols = display_columns(status)
        if not row.live:
            var name_room = x1 - x0 - 2 - (status_cols + 1 if status_cols > 0 else 0)
            if name_room > 0:
                _ = painter.put_text(
                    canvas, Point(x0 + 2, y),
                    truncate_to_columns(_row_name(row), name_room),
                    Attr(DARK_GRAY, PANE_BG),
                )
        if status_cols == 0 or x1 - status_cols <= x0 + 2:
            return
        var fg = PANE_FG
        if row.claude == TaskClaude.working:
            fg = LIGHT_GREEN
        elif row.claude == TaskClaude.blocked \
                or row.claude == TaskClaude.failed:
            fg = LIGHT_RED
        elif row.claude == TaskClaude.idle:
            fg = YELLOW
        _ = painter.put_text(
            canvas, Point(x1 - status_cols, y), status, Attr(fg, PANE_BG),
        )

    # --- events --------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        if not self.focused or not self.visible or event.kind != EVENT_KEY:
            return False
        var k = event.key
        if self.list.handle_nav_key(
            event, len(self.rows), max(self._bounds.height() - 1, 1),
        ):
            return True
        if k == KEY_ENTER:
            self._activate(self.list.selected)
            return True
        if k == KEY_DELETE or k == KEY_BACKSPACE:
            self.request_remove_selected()
            return True
        if k == UInt32(ord("n")) and event.mods == 0:
            self._new = True
            return True
        return False

    def handle_mouse(
        mut self, event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        if event.kind != EVENT_MOUSE:
            return False
        var cr = handle_bottom_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if cr.consumed:
            if cr.focus_request:
                self.focused = True
            return True
        var n = len(self.rows)
        if self.list.handle_mouse_drag(event, self._bounds, n):
            return True
        if not panel.contains(event.pos):
            if event.button != MOUSE_BUTTON_NONE and event.pressed \
                    and not event.motion:
                self.focused = False
            return False
        var on_row = event.button == MOUSE_BUTTON_LEFT and event.pressed \
            and not event.motion and self._bounds.contains(event.pos) \
            and event.pos.x < self._rows_right
        if self.list.handle_mouse_press(event, self._bounds, n):
            self.focused = True
            if on_row and self.list.selected >= 0:
                # One click switches: the list is a switcher, not a document.
                self._activate(self.list.selected)
            return True
        if event.pressed and not event.motion \
                and event.button != MOUSE_BUTTON_NONE:
            self.focused = True
        return True


def _row_name(row: TaskRow) -> String:
    if row.is_main:
        return row.name + String(" (main)")
    return row.name


def _row_text(row: TaskRow, width: Int) -> String:
    """A row as one line of ``width`` columns: the mark (``▶`` for this
    Desktop's task, ``●`` for unseen pings), the name, and the status
    right-aligned."""
    var mark = String("  ")
    if row.current:
        mark = String("▶ ")
    elif row.unseen > 0:
        mark = String("● ")
    var status = row.status()
    var status_cols = display_columns(status)
    var room = width - 2 - (status_cols + 1 if status_cols > 0 else 0)
    if room <= 0:
        return truncate_to_columns(mark + _row_name(row), max(width, 0))
    var name = truncate_to_columns(_row_name(row), room)
    var pad = width - 2 - display_columns(name) - status_cols
    return mark + name + String(" ") * max(pad, 0) + status
