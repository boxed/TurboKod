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
    Attr, BLACK, DARK_GRAY, LIGHT_GREEN, LIGHT_RED, LIGHT_YELLOW, PANE_BG, PANE_FG,
    WHITE, YELLOW, CYAN,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DELETE, KEY_ENTER,
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE,
)
from .geometry import Point, Rect
from .painter import Painter
from .picker_input import picker_nav_key, picker_wheel_scroll, scroll_to_reveal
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

comptime _DEFAULT_LIST_H: Int = 6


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
    var selected: Int
    var scroll: Int
    var _bar: ScrollBarArea
    var _list_top: Int
    var _list_height: Int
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
        self.selected = 0
        self.scroll = 0
        self._bar = ScrollBarArea()
        self._list_top = 0
        self._list_height = 0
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
        if 0 <= self.selected and self.selected < len(self.rows):
            keep = self.rows[self.selected].path
        var was_current = _current_path(self.rows)
        self.rows = rows^
        var follow = _current_path(self.rows) != was_current
        self.selected = 0
        for i in range(len(self.rows)):
            if (follow and self.rows[i].current) \
                    or (not follow and self.rows[i].path == keep):
                self.selected = i
                break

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

    def selected_row(self) -> Optional[TaskRow]:
        if 0 <= self.selected and self.selected < len(self.rows):
            return self.rows[self.selected].copy()
        return None

    # --- what the user asked for ---------------------------------------

    def request_remove_selected(mut self):
        if 0 <= self.selected and self.selected < len(self.rows):
            self._remove = self.rows[self.selected].path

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
                    self.selected = k

    # --- paint ---------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        self._bar.hide()
        if not self.visible or panel.is_empty():
            return
        var bg = Attr(PANE_FG, PANE_BG)
        var dim = Attr(DARK_GRAY, PANE_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        var body = paint_bottom_dock_chrome(
            canvas, painter, panel, self.header_title(), self.focused,
            self.dock, hotkey_label=String(""),
        )
        if body.is_empty():
            self._list_top = panel.a.y + self.dock.header_rows()
            self._list_height = 0
            return
        self._list_top = body.a.y
        self._list_height = body.b.y - body.a.y
        if len(self.rows) == 0:
            _ = painter.put_text(
                canvas, Point(body.a.x + 1, body.a.y),
                String("Not a git repository."), dim,
            )
            return
        var max_scroll = max(0, len(self.rows) - self._list_height)
        self.scroll = min(max(self.scroll, 0), max_scroll)
        var right = body.b.x - (
            canvas.scroll_bar_cells if len(self.rows) > self._list_height else 0
        )
        for i in range(self._list_height):
            var idx = self.scroll + i
            if idx >= len(self.rows):
                break
            self._paint_row(
                canvas, painter, self.rows[idx], body.a.x, right,
                body.a.y + i, idx == self.selected,
            )
        self._bar.paint(
            canvas, Rect(body.a.x, body.a.y, body.b.x, body.b.y),
            len(self.rows), self.scroll, bg,
        )

    def _paint_row(
        self, mut canvas: Canvas, painter: Painter, row: TaskRow,
        x0: Int, x1: Int, y: Int, selected: Bool,
    ):
        var base = Attr(PANE_FG, PANE_BG)
        if selected:
            base = Attr(BLACK, CYAN) if self.focused else Attr(BLACK, DARK_GRAY)
        painter.fill(canvas, Rect(x0, y, x1, y + 1), String(" "), base)
        var x = x0
        # The mark column: ▶ for this Desktop's task, a dot for pings.
        if row.current:
            _ = painter.put_text(canvas, Point(x, y), String("▶"), base)
        elif row.unseen > 0:
            var ping = base if selected else Attr(LIGHT_YELLOW, PANE_BG)
            _ = painter.put_text(canvas, Point(x, y), String("●"), ping)
        x += 2
        var status = row.status()
        var status_cols = display_columns(status)
        var name_room = x1 - x - (status_cols + 1 if status_cols > 0 else 0)
        var name = row.name
        if row.is_main:
            name += String(" (main)")
        var name_attr = base
        if not row.live and not selected:
            name_attr = Attr(DARK_GRAY, PANE_BG)
        if name_room > 0:
            _ = painter.put_text(
                canvas, Point(x, y), truncate_to_columns(name, name_room),
                name_attr,
            )
        if status_cols > 0 and x1 - status_cols > x:
            var sattr = base
            if not selected:
                if row.claude == TaskClaude.working:
                    sattr = Attr(LIGHT_GREEN, PANE_BG)
                elif row.claude == TaskClaude.blocked \
                        or row.claude == TaskClaude.failed:
                    sattr = Attr(LIGHT_RED, PANE_BG)
                elif row.claude == TaskClaude.idle:
                    sattr = Attr(YELLOW, PANE_BG)
            _ = painter.put_text(
                canvas, Point(x1 - status_cols, y), status, sattr,
            )

    # --- events --------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        if not self.focused or not self.visible or event.kind != EVENT_KEY:
            return False
        var k = event.key
        if picker_nav_key(k, len(self.rows), self.selected):
            var window = self._list_height if self._list_height > 0 \
                else _DEFAULT_LIST_H
            self.scroll = scroll_to_reveal(self.scroll, self.selected, window)
            return True
        if k == KEY_ENTER:
            self._activate(self.selected)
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
        var sb = self._bar.handle_mouse(event)
        if sb >= 0:
            self.scroll = sb
            self.focused = True
            return True
        if not panel.contains(event.pos):
            if event.button != MOUSE_BUTTON_NONE and event.pressed \
                    and not event.motion:
                self.focused = False
            return False
        if event.pressed and not event.motion:
            if picker_wheel_scroll(
                event.button, self.scroll, len(self.rows), self._list_height,
            ):
                self.focused = True
                return True
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed \
                or event.motion:
            return True
        self.focused = True
        if self._list_height <= 0 or event.pos.y < self._list_top \
                or event.pos.y >= self._list_top + self._list_height:
            return True
        var idx = self.scroll + (event.pos.y - self._list_top)
        if 0 <= idx and idx < len(self.rows):
            self.selected = idx
            # One click switches: the list is a switcher, not a document.
            self._activate(idx)
        return True
