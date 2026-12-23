"""TasksPane: the repository's tasks — its worktrees — as a docked list.

One row per worktree, the main checkout first, each with what its Desktop
last published (``TaskRegistry``): Claude working or waiting, unseen
pings, uncommitted and unpushed work. Enter or a click shows a task;
``[New]`` / Cmd+Alt+N makes one and ``[Remove]`` / Delete removes the
selected one. The pane only queues what the user asked for
(``take_switch`` / ``take_remove`` / ``take_new``); the Desktop acts on
it. See docs/tasks.md.

It wraps a ``PanelDock`` for its chrome like the other tool
panes, so it docks to any edge, floats and auto-hides like them.

Its body is declarative (``ui`` / ``ui_set`` / ``ui_act``, see
docs/declarative-ui.md): a ``ui_list`` that the grid projector draws in
cells (``GridForm.embedded``) and the native looks as their own list
(``HOST_UI``), so it looks like every other list in whichever look is on.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas, HOST_UI, HostItem, SCALE_ONE
from .colors import Attr, PANE_BG, PANE_FG
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DELETE, KEY_DOWN,
    KEY_END, KEY_ENTER, KEY_HOME, KEY_PAGEDOWN, KEY_PAGEUP, KEY_UP,
    MOUSE_BUTTON_NONE,
)
from .geometry import Rect
from .painter import Painter
from .task_registry import TaskClaude
from .ui_grid import GridForm, apply_ui_events
from .ui_tree import (
    TONE_ATTENTION, TONE_BAD, TONE_DIM, TONE_GOOD, TONE_WARN, UIDialog,
    UINode, UISpan, UI_CLICK, UI_SECONDARY, UI_TONE, ui_dialog, ui_label,
    ui_list, ui_list_row,
)
from .window import (
    PanelDock, TitleCommand, handle_dock_chrome_mouse,
    paint_dock_chrome,
)


comptime TASKS_PANE_CLOSE = String("tasks:pane_close")
comptime TASKS_NEW = String("tasks:new")
comptime TASKS_REMOVE = String("tasks:remove")

comptime PANE_UI_TASKS = 1
"""The Tasks pane's ``HOST_UI`` tag (``Desktop.pane_ui_tree``)."""

comptime _LIST_KEY = "tasks"
comptime _OPEN = "open"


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
    for ref row in rows:
        if row.current:
            return row.path
    return String("")



struct TasksPane(Movable, UIDialog):
    var visible: Bool
    var focused: Bool
    var dock: PanelDock
    var rows: List[TaskRow]
    var _selected: Int
    """The selected row, -1 for none: the list's selection, which every
    projector reports through ``ui_set``."""
    var form: GridForm
    """The grid projection of the body (embedded in the pane)."""
    var _bounds: Rect
    """The body's rect at the last paint (where clicks land)."""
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
        self.dock = PanelDock(preferred_height=8)
        self.dock.close_button_id = TASKS_PANE_CLOSE
        var cmds = List[TitleCommand]()
        cmds.append(TitleCommand(String("[New]"), TASKS_NEW))
        cmds.append(TitleCommand(String("[Remove]"), TASKS_REMOVE))
        self.dock.commands = cmds^
        self.rows = List[TaskRow]()
        self._selected = -1
        self.form = GridForm()
        self.form.embedded = True
        self._bounds = Rect(0, 0, 0, 0)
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
        var selection = self._selected
        if 0 <= selection and selection < len(self.rows):
            keep = self.rows[selection].path
        var was_current = _current_path(self.rows)
        self.rows = rows^
        var follow = _current_path(self.rows) != was_current
        var pick = 0 if len(self.rows) > 0 else -1
        for row_index in range(len(self.rows)):
            if (follow and self.rows[row_index].current) \
                    or (not follow and self.rows[row_index].path == keep):
                pick = row_index
                break
        self._selected = pick

    def unseen_total(self) -> Int:
        """Pings waiting in the tasks this Desktop doesn't have open."""
        var n = 0
        for ref row in self.rows:
            if not row.current:
                n += row.unseen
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
        return self._selected

    def selected_row(self) -> Optional[TaskRow]:
        var selection = self._selected
        if 0 <= selection and selection < len(self.rows):
            return self.rows[selection].copy()
        return None

    # --- what the user asked for ---------------------------------------

    def request_remove_selected(mut self):
        var selection = self._selected
        if 0 <= selection and selection < len(self.rows):
            self._remove = self.rows[selection].path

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

    def _activate(mut self, index: Int):
        """Ask for task ``index``. The selection goes back to this Desktop's
        own task: the switch shows another Desktop (or, in place, makes
        task ``index`` the current one), and this pane should highlight its
        own task when it is on screen again, not the one clicked last."""
        if 0 <= index and index < len(self.rows) and not self.rows[index].current:
            self._switch = self.rows[index].path
            for row_index in range(len(self.rows)):
                if self.rows[row_index].current:
                    self._selected = row_index

    # --- the body, declaratively -----------------------------------------

    def ui(self) -> UINode:
        """The body: one row per task — the mark (``▶`` this Desktop's
        task, ``●`` unseen pings) and name, then its status as the detail,
        colored by what its Claude is doing. A click switches."""
        if len(self.rows) == 0:
            return ui_dialog(String(""), String(""), ui_label(
                String("Not a git repository."), UI_SECONDARY,
            ))
        var rows = List[List[String]]()
        var spans = List[UISpan]()
        for row_index in range(len(self.rows)):
            ref row = self.rows[row_index]
            var mark = String("  ")
            if row.current:
                mark = String("▶ ")
            elif row.unseen > 0:
                mark = String("● ")
                spans.append(UISpan(
                    row_index, 0, 0, len(String("●").as_bytes()), UI_TONE | TONE_ATTENTION, -1,
                ))
            var name = _row_name(row)
            if not row.live:
                var at = len(mark.as_bytes())
                spans.append(UISpan(
                    row_index, 0, at, at + len(name.as_bytes()), UI_TONE | TONE_DIM, -1,
                ))
            var status = row.status()
            var tone = _status_tone(row.claude)
            if tone > 0 and len(status.as_bytes()) > 0:
                spans.append(UISpan(
                    row_index, 1, 0, len(status.as_bytes()), UI_TONE | tone, -1,
                ))
            var cells = List[String]()
            cells.append(mark + name)
            cells.append(status)
            rows.append(cells^)
        var length = len(rows)
        return ui_dialog(String(""), String(""), ui_list(
            String(_LIST_KEY), length, 0, rows^, String(self._selected),
            String(_OPEN), height=max(length, 1), flags=UI_CLICK, spans=spans^,
        ))

    def ui_set(mut self, key: String, value: String):
        if key == String(_LIST_KEY):
            var r = ui_list_row(value)
            if 0 <= r and r < len(self.rows):
                self._selected = r

    def ui_act(mut self, id: String):
        if id == String(_OPEN):
            self._activate(self._selected)

    # --- paint ---------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        if not self.visible or panel.is_empty():
            self._bounds = Rect(0, 0, 0, 0)
            return
        var bg = Attr(PANE_FG, PANE_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        var body = paint_dock_chrome(
            canvas, painter, panel, self.header_title(), self.focused,
            self.dock, hotkey_label=String(""),
        )
        self._bounds = body
        if body.is_empty():
            return
        if canvas.host_draws_chrome:
            # The host draws the body in its look (``HOST_UI``).
            canvas.add_host_item(HostItem(
                HOST_UI, (body.a.x - canvas.origin.x) * SCALE_ONE,
                (body.a.y - canvas.origin.y) * SCALE_ONE,
                body.width() * SCALE_ONE, body.height() * SCALE_ONE,
                False, self.focused, 0, 0, bg, PANE_UI_TASKS, String(""),
            ))
            return
        self.form.paint(self.ui(), canvas, body, active=self.focused)

    # --- events --------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        if not self.focused or not self.visible or event.kind != EVENT_KEY:
            return False
        var key = event.key
        if key == KEY_DELETE or key == KEY_BACKSPACE:
            self.request_remove_selected()
            return True
        if key == UInt32(ord("n")) and event.mods == 0:
            self._new = True
            return True
        if key == KEY_ENTER:
            # Straight to the action: in the native looks the host's list
            # has the selection and hands Return on (no grid form).
            self._activate(self._selected)
            return True
        if key == KEY_UP or key == KEY_DOWN or key == KEY_PAGEUP \
                or key == KEY_PAGEDOWN or key == KEY_HOME or key == KEY_END:
            var events = self.form.handle_event(self.ui(), event, self._bounds)
            apply_ui_events(self, events)
            return True
        return False

    def handle_mouse(
        mut self, event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        if event.kind != EVENT_MOUSE:
            return False
        var chrome_result = handle_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if chrome_result.consumed:
            if chrome_result.focus_request:
                self.focused = True
            return True
        if not panel.contains(event.pos) and not self.form.dragging():
            if event.button != MOUSE_BUTTON_NONE and event.pressed \
                    and not event.motion:
                self.focused = False
            return False
        if event.pressed and not event.motion \
                and event.button != MOUSE_BUTTON_NONE:
            self.focused = True
        if not self._bounds.is_empty():
            var events = self.form.handle_event(self.ui(), event, self._bounds)
            apply_ui_events(self, events)
        return True


def _row_name(row: TaskRow) -> String:
    if row.is_main:
        return row.name + String(" (main)")
    return row.name


def _status_tone(c: TaskClaude) -> Int:
    """The ``TONE_*`` of a task's status, 0 for the list's own color."""
    if c == TaskClaude.working:
        return TONE_GOOD
    if c == TaskClaude.blocked or c == TaskClaude.failed:
        return TONE_BAD
    if c == TaskClaude.idle:
        return TONE_WARN
    return 0
