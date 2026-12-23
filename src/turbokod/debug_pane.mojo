"""Bottom-docked debug pane: stack, locals tree, watches, output log.

Layout (when active, at the bottom of the workspace, above the status bar)::

    ─ Debug ────────────────────────────────────────────────
    DAP[debugpy]: stopped (breakpoint)
    Stack:              │ Locals:
      ▶ main  foo.py:42 │   x = 42 (int)
        handler foo.py:17│ ▼ obj = <Foo>
                        │     name = "alice" (str)
                        │     age = 30 (int)
                        │ Watches:
                        │   len(items) = 4 (int)
    ─ Output ────────────────────────────────────────────────
    starting up...
    request 1 received
    response 200

The pane is split horizontally: the top portion is the "inspect" view,
which is itself split vertically — Stack on the left, Locals + Watches
on the right. The bottom portion is the output log.
The two inspect columns and the output log scroll independently —
arrow keys / wheel when the pane is focused (focus is on click).
Output autoscrolls to the end whenever new lines arrive *unless* the
user has scrolled up manually.

State model: one flat ``rows`` list for inspect content, with a kind
tag per row (``PANE_ROW_*``) so paint and click-handling can dispatch
without checking type. Output is a ``TextLog`` of its own (``output``)
because its row population pattern (append on every event) is
structurally different from inspect's (rebuilt-from-scratch on stop).

UI intents flow back to Desktop through ``pending_*`` fields the host
polls each frame:

* ``pending_frame_id`` — the user clicked a stack frame; refetch its
  scopes/variables.
* ``pending_expand_ref`` + ``pending_expand_row`` + ``pending_expand_depth``
  — the user clicked a variable's chevron; fetch its children and
  splice them after the row.

The ``pending_*`` fields are plain ``Int`` / ``String`` latches (``-1``
or empty while nothing is pending) that the host reads and clears each
frame through the ``consume_*`` accessors.
"""

from std.collections.list import List

from .lsp_position import POS_UTF16, byte_to_units
from .canvas import Canvas
from .case_fold import fold_byte
from .string_utils import display_columns, truncate_to_columns
from .painter import Painter
from .cell import Cell, FONT_DEBUGGER, FONT_TERMINAL
from .grid_frame import GridFrame
from .colors import (
    Attr, BLACK, DARK_GRAY, LIGHT_GRAY, LIGHT_GREEN, LIGHT_MAGENTA,
    LIGHT_RED,
    LIGHT_YELLOW, PANE_BG, PANE_FG, RED, WHITE, YELLOW,
)
from .dap_dispatch import DapCompletion, DapStackFrame, DapVariable
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_TAB,
    KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC, KEY_HOME, KEY_PAGEDOWN, KEY_PAGEUP,
    KEY_UP, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE, MOUSE_WHEEL_DOWN,
    MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .output_links import (
    extract_path_line_links as _extract_path_line_links, paint_row_links,
    LinkLatch, OutputLink,
)
from .scrollbar import ScrollBarArea
from .text_field import TextField
from .text_view import TextLog
from .window import (
    PanelDock,
    PANEL_STATE_MAXIMIZED, PANEL_STATE_MINIMIZED, PANEL_STATE_NORMAL,
    TitleCommand,
    handle_dock_chrome_mouse, handle_dock_esc,
    paint_dock_chrome,
)
from .file_io import basename
# PANEL_STATE_* constants are re-exported from this module for callers
# that build TitleCommand strips (Desktop) and reason about pane state
# without going through ``window.mojo`` directly.


# --- row kinds ------------------------------------------------------------

enum PaneRowKind(ImplicitlyCopyable, Equatable, Writable):
    """What a ``PaneRow`` shows (the ``PANE_ROW_*`` aliases below say
    more)."""

    case header
    case frame
    case variable
    case watch
    case blank

    def wire(self) -> Int:
        """The number the native host's debug tables know the row by
        (``tk_desktop_debug_*``): 0 header … 4 blank."""
        match self:
            case .header:
                return 0
            case .frame:
                return 1
            case .variable:
                return 2
            case .watch:
                return 3
            case .blank:
                return 4


comptime PANE_ROW_HEADER = PaneRowKind.header
"""Section title (``Stack:``, ``Locals:``, ``Watches:``)."""
comptime PANE_ROW_FRAME = PaneRowKind.frame
"""One stack frame."""
comptime PANE_ROW_VARIABLE = PaneRowKind.variable
"""One variable (or struct field, or array element)."""
comptime PANE_ROW_WATCH = PaneRowKind.watch
"""One watch expression + its current value."""
comptime PANE_ROW_BLANK = PaneRowKind.blank
"""Visual spacer between sections."""

enum PaneOut(ImplicitlyCopyable, Equatable, Writable):
    """Output category: mirrors DAP's category strings (``stdout``,
    ``stderr``, ``console``, ``important``) without dragging the strings
    into render hot paths."""

    case stdout
    case stderr
    case console


comptime PANE_OUT_STDOUT = PaneOut.stdout
comptime PANE_OUT_STDERR = PaneOut.stderr
comptime PANE_OUT_CONSOLE = PaneOut.console


# --- pane mode ------------------------------------------------------------
# DEBUG mode shows the full Stack / Locals / Watches inspect view above
# the Output log — the original ``Debug`` panel. RUN mode is the same
# pane reused for plain ``Ctrl+R`` runs and for the post-run "exited" hold:
# stack / locals are always empty in those states, so we drop the inspect
# section entirely and let Output use the full content height. The title
# also flips ("Run" vs. "Debug") so the user can see at a glance which
# kind of session the pane is showing.

comptime PANE_MODE_DEBUG     = UInt8(0)
comptime PANE_MODE_RUN       = UInt8(1)


# Command id for the pane's standard ``[■]`` close button. Routed back
# to the host through ``PanelDock.pending_command_id`` so the
# host can terminate any active DAP / run session and hide the pane —
# same dispatch slot the title-command strip already uses.
comptime DEBUG_PANE_CLOSE    = String("debug:pane_close")


# --- pane window state ---------------------------------------------------
# Uses the shared framework state machine: ``PANEL_STATE_NORMAL``
# (default — the pane sits at ``preferred_height`` and the user can
# drag its top border to resize), ``PANEL_STATE_MINIMIZED`` (collapses
# to the single header row so title + buttons stay visible and the user
# can restore), ``PANEL_STATE_MAXIMIZED`` (fills the workspace so long
# output is readable). Transitions happen via the header buttons, via
# ESC in ``handle_key``, or by dragging the header: up from MINIMIZED
# opens the pane, down past the minimum height rolls it up, and down
# from MAXIMIZED makes it NORMAL at that height.


@fieldwise_init
struct PaneRow(ImplicitlyCopyable, Movable):
    """One renderable row in the inspect view.

    ``kind`` selects which fields actually mean something:
    * ``PANE_ROW_HEADER``: ``text`` is the title.
    * ``PANE_ROW_FRAME``: ``text`` is ``"name  file:line"`` (the
      name padded or cut to a column) and ``type_name`` the whole
      name (the native table's),
      ``ref`` is the DAP frame id, ``depth`` is the frame index
      (used to highlight the current frame), ``expanded`` carries
      the adapter's "subtle" hint (library / external code) — True
      means paint the row dim so the user can still see it but
      visually tell it apart from their own frames.
    * ``PANE_ROW_VARIABLE``: ``text`` is ``"name = value"``, with
      ``type_name`` painted as a colored ``" (type)"`` suffix at
      paint time. ``ref`` is ``variables_reference`` (0 = leaf),
      ``depth`` is the tree indent level, ``expanded`` distinguishes
      ``▶ obj`` / ``▼ obj`` rendering.
    * ``PANE_ROW_WATCH``: ``text`` is ``"expression = value"``;
      ``ref`` and ``type_name`` are unused.
    * ``PANE_ROW_BLANK``: nothing — paint a blank line.
    """
    var kind: PaneRowKind
    var text: String
    var ref_id: Int    # frame_id / variables_reference / 0
    var depth: Int     # frame_index / tree depth
    var expanded: Bool
    var type_name: String   # variable type for the colored suffix; "" if none


# --- pane -----------------------------------------------------------------


comptime _MAX_OUTPUT_LINES = 5000
"""Output backlog cap. ~5000 lines covers long test/debug runs without
becoming a memory liability for long-lived sessions; older lines drop
off the front. The pane only paints the last few anyway, but keeping
the backlog lets a future ``output:save`` action dump the full log."""


struct DebugPane(Copyable, Movable):
    var visible: Bool
    var dock: PanelDock
    """Shared chrome state: window-state machine, preferred-height,
    resize-drag, title commands, min/max button hit-rects. See
    ``PanelDock`` for the full surface."""
    var status_text: String
    var mode: UInt8
    """``PANE_MODE_DEBUG`` (default) shows Stack/Locals/Watches +
    Output. ``PANE_MODE_RUN`` collapses the pane to Output-only and
    flips the title to "Run". Set by the host on every tick to match
    the active session (or the post-run hold)."""
    var title: String
    """Title-bar label override. Empty (the default) lets ``paint``
    derive "Run"/"Debug" from ``mode``; a non-empty value is painted
    verbatim instead. The host sets this once for a dedicated pane —
    e.g. the test-runner pane labels itself "Tests" regardless of
    mode (it's always output-only / RUN)."""

    var rows: List[PaneRow]
    """Inspect-view rows (status not included). Sectioned via
    ``PANE_ROW_HEADER`` markers."""

    var current_frame_index: Int
    """Which frame is highlighted in the Stack section (the one whose
    locals are showing). Bound to a frame's ``depth`` field, so a
    single int is enough to identify it."""

    var output: TextLog
    """The Output panel — a generic ``TextLog`` (soft-wrap + selection
    + scroll + copy) that the pane composes. Per-line ``Attr`` is the
    only domain coupling: stderr lines come in red, console gray,
    everything else default. ``DebugPane`` adds the Python traceback
    link overlay on top of ``output.paint``."""

    var stack_scroll: Int
    """First left-column (Stack) row to paint. Moved by the wheel over
    the stack column (the arrow keys scroll the right column); Home
    resets it."""
    var right_column_scroll: Int
    """First right-column (Locals/Watches) row to paint. Bumped by
    arrow keys / wheel over the right column."""

    var focused: Bool
    """True when the pane has keyboard focus — the host sets this on
    click. Determines whether arrow keys reach the pane."""

    # --- interactive console (REPL) --------------------------------------
    var repl_enabled: Bool
    """True when the debugger is paused at a frame, so the bottom input
    line is live and ``evaluate`` requests can be issued. The host sets
    this every tick (``dap.is_stopped()`` in DEBUG mode); when False the
    input line isn't painted and keystrokes fall through to scrolling."""
    var repl_input: TextField
    """The ``>>>`` console line. A single-line ``TextField`` (shared
    with every dialog) so caret movement, selection, clipboard, and
    UTF-8 handling come for free."""
    var repl_history: List[String]
    """Submitted expressions, oldest first. Up/Down walk it."""
    var repl_history_index: Int
    """Cursor into ``repl_history`` during Up/Down recall.
    ``len(repl_history)`` is the sentinel for "on the live (un-recalled)
    input line"."""
    var pending_repl_expr: String
    """A just-submitted expression awaiting the host's ``evaluate``
    dispatch. Empty string = nothing pending; drained each tick via
    ``consume_repl_submit``."""
    var _last_repl_y: Int
    """Screen-y of the painted input line, or -1 when it wasn't drawn —
    drives mouse hit-testing without re-deriving the layout."""
    var _last_repl_x0: Int
    """Screen-x where the input strip (after the ``>>>`` prompt) begins."""
    var _last_repl_x_max: Int
    """Screen-x just past the right edge of the input strip."""
    # Console completions (DAP ``completions``). Typing an identifier
    # character or ``.`` latches ``pending_completion`` for the host to send
    # a request; the answer comes back through ``set_completions``. The
    # popup lists the targets matching the word before the cursor, so an
    # answer to a slightly older keystroke still filters correctly.
    var pending_completion: Bool
    var _completion_items: List[DapCompletion]
    var _completion_open: Bool
    var _completion_selected: Int       # index into the *visible* (filtered) list
    var _completion_first_row: Int     # first visible row painted (the list scrolls)
    var _completion_rect: Rect     # popup as last painted; empty when not shown
    # Key completion inside ``expr[`` / ``expr['``: the popup offers the
    # container's keys instead of names. ``_completion_anchor`` is where the typed
    # key starts (the quote, if any) — the span the filter matches and an
    # accept replaces; -1 in plain name mode. ``pending_keys_expr`` asks the
    # host for ``expr``'s keys; ``_keys_for`` / ``_key_names`` cache the
    # answer so typing more of the key just re-filters.
    var _completion_anchor: Int
    var pending_keys_expr: String
    var _keys_for: String
    var _key_names: List[String]

    # --- pending intents -- consumed each frame by Desktop.dap_tick ---
    var pending_frame_id: Int           # -1 = none
    var pending_frame_index: Int        # depth of the clicked frame, for highlight
    var pending_expand_ref: Int         # -1 = none
    var pending_expand_row: Int         # row index of the parent variable
    var pending_expand_depth: Int       # children's indent level
    var pending_collapse_row: Int       # row index for a collapse (no DAP traffic needed)
    var pending_remove_watch: Int       # ordinal of a clicked watch row to remove; -1 = none
    # A clicked output-log link (file or URL) for the host.
    var link_click: LinkLatch

    # --- mouse-mapping bookkeeping ------------------------------------
    var _last_inspect_y0: Int   # screen y of the first inspect row
    var _left_frame: GridFrame
    var _right_frame: GridFrame
    var _out_frame: GridFrame
    """The Stack / Locals columns and the output log as last painted,
    each a grid of its font's cells: map a mouse event into one before
    hit-testing what it painted (``GridFrame.map``)."""
    var _last_divider_x: Int    # screen x of the column divider
    var _left_indices: List[Int]
    """Absolute ``rows`` indices that belong to the left (Stack)
    column, in paint order. Populated by ``paint`` and read by
    ``handle_mouse``."""
    var _right_indices: List[Int]
    """Absolute ``rows`` indices that belong to the right
    (Locals / Watches) column, in paint order."""
    var _last_links: List[OutputLink]
    """Clickable file:line spans painted by the last ``paint`` call,
    in the output log's grid cells (``_out_frame``; a click is
    ``map``ped into them). Rebuilt on every paint so the
    set always reflects what the user can currently see — scrolled-off
    lines drop out automatically."""
    var _output_bar: ScrollBarArea
    """The output log's scroll bar, down the pane's right margin."""
    var host_inspect: Bool
    """The host draws Stack / Locals / Watches natively over
    ``native_rect`` (the macOS-style UI): paint leaves those cells
    blank."""
    var native_rect: Rect
    """The inspect section plus the Output divider row as last painted;
    empty when no inspect section shows."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.visible = False
        self.dock = PanelDock(preferred_height=14)
        # Window-style ``[■]`` close button at the top-LEFT — same chrome
        # as the editor windows, terminal pane, and dialogs. Routes back
        # to the host through ``pending_command_id`` so the host can
        # terminate the active session(s) and hide the pane.
        self.dock.close_button_id = DEBUG_PANE_CLOSE
        self.status_text = String("")
        self.mode = PANE_MODE_DEBUG
        self.title = String("")
        self.rows = List[PaneRow]()
        self.current_frame_index = 0
        self.output = TextLog(
            default_attr=Attr(WHITE, PANE_BG), max_lines=_MAX_OUTPUT_LINES,
        )
        self.stack_scroll = 0
        self.right_column_scroll = 0
        self.focused = False
        self.pending_frame_id = -1
        self.pending_frame_index = -1
        self.pending_expand_ref = -1
        self.pending_expand_row = -1
        self.pending_expand_depth = 0
        self.pending_collapse_row = -1
        self.pending_remove_watch = -1
        self.link_click = LinkLatch()
        self._last_inspect_y0 = 0
        self._left_frame = GridFrame.empty(FONT_DEBUGGER)
        self._right_frame = GridFrame.empty(FONT_DEBUGGER)
        self._out_frame = GridFrame.empty(FONT_TERMINAL)
        self._last_divider_x = 0
        self._left_indices = List[Int]()
        self._right_indices = List[Int]()
        self._last_links = List[OutputLink]()
        self._output_bar = ScrollBarArea()
        self.host_inspect = False
        self.native_rect = Rect.empty()
        self.repl_enabled = False
        self.repl_input = TextField()
        self.repl_history = List[String]()
        self.repl_history_index = 0
        self.pending_repl_expr = String("")
        self.pending_completion = False
        self._completion_items = List[DapCompletion]()
        self._completion_open = False
        self._completion_selected = 0
        self._completion_first_row = 0
        self._completion_rect = Rect.empty()
        self._completion_anchor = -1
        self.pending_keys_expr = String("")
        self._keys_for = String("")
        self._key_names = List[String]()
        self._last_repl_y = -1
        self._last_repl_x0 = 0
        self._last_repl_x_max = 0

    # --- setters (used by Desktop) ---------------------------------------

    def set_status(mut self, var text: String):
        self.status_text = text^

    def set_mode(mut self, mode: UInt8):
        self.mode = mode

    def set_title(mut self, var text: String):
        """Pin the title-bar label. See the ``title`` field docstring."""
        self.title = text^

    def set_commands(mut self, var commands: List[TitleCommand]):
        """Replace the title-row command strip. Called by the host
        each tick so the visible buttons track DAP state — the pane
        just paints what's handed in."""
        self.dock.set_commands(commands^)

    def rebuild_inspect(
        mut self,
        var frames: List[DapStackFrame],
        var locals_label: String,
        var locals: List[DapVariable],
        var watches_label: String,
        var watch_lines: List[String],
        current_frame_index: Int,
    ):
        """Replace the entire inspect view from scratch.

        Called whenever the focus frame changes (initial stop, or user
        click). ``watches`` is passed as already-formatted strings since
        the watch evaluation lives in Desktop and the pane doesn't need
        to know how DAP ``evaluate`` results decode.
        """
        var out = List[PaneRow]()
        out.append(PaneRow(
            PANE_ROW_HEADER, String("Stack"), 0, 0, False, String(""),
        ))
        for frame_index in range(len(frames)):
            var f = frames[frame_index]
            var loc = String("")
            if len(f.path.as_bytes()) > 0:
                loc = basename(f.path) + String(":") + String(f.line + 1)
            var name_pad = _pad_right(f.name, 18)
            out.append(PaneRow(
                PANE_ROW_FRAME,
                name_pad + String("  ") + loc,
                f.id, frame_index, f.subtle, f.name,
            ))
        out.append(PaneRow(PANE_ROW_BLANK, String(""), 0, 0, False, String("")))
        out.append(PaneRow(
            PANE_ROW_HEADER, locals_label^, 0, 0, False, String(""),
        ))
        for ref local in locals:
            out.append(PaneRow(
                PANE_ROW_VARIABLE,
                _format_variable(local.name, local.value),
                local.variables_reference, 0, False, local.type_name,
            ))
        if len(watch_lines) > 0:
            out.append(PaneRow(PANE_ROW_BLANK, String(""), 0, 0, False, String("")))
            out.append(PaneRow(
                PANE_ROW_HEADER, watches_label^, 0, 0, False, String(""),
            ))
            for ref watch_line in watch_lines:
                out.append(PaneRow(
                    PANE_ROW_WATCH, watch_line, 0, 0, False, String(""),
                ))
        self.rows = out^
        self.current_frame_index = current_frame_index
        self.stack_scroll = 0
        self.right_column_scroll = 0

    def splice_children_at(
        mut self, parent_row: Int, child_depth: Int,
        var children: List[DapVariable],
    ):
        """Insert ``children`` immediately after ``parent_row`` at indent
        level ``child_depth`` (= parent's depth + 1). Marks the parent
        ``expanded`` so subsequent paints render it with ``▼`` instead
        of ``▶``."""
        if parent_row < 0 or parent_row >= len(self.rows):
            return
        var p = self.rows[parent_row]
        p.expanded = True
        self.rows[parent_row] = p
        # Mojo's ``List`` lacks a mid-list ``insert`` on every version
        # we support, so rebuild instead.
        var out = List[PaneRow]()
        for row_index in range(len(self.rows)):
            out.append(self.rows[row_index])
            if row_index == parent_row:
                for ref child in children:
                    out.append(PaneRow(
                        PANE_ROW_VARIABLE,
                        _format_variable(child.name, child.value),
                        child.variables_reference, child_depth, False,
                        child.type_name,
                    ))
        self.rows = out^

    def collapse_at(mut self, parent_row: Int):
        """Remove all children of ``parent_row`` (rows whose depth is
        greater than the parent's). Also clears ``expanded`` on the
        parent. Idempotent: collapsing an unexpanded row is a no-op."""
        if parent_row < 0 or parent_row >= len(self.rows):
            return
        var p = self.rows[parent_row]
        if p.kind != PANE_ROW_VARIABLE:
            return
        var parent_depth = p.depth
        p.expanded = False
        self.rows[parent_row] = p
        var out = List[PaneRow]()
        var row_index = 0
        while row_index < len(self.rows):
            out.append(self.rows[row_index])
            if row_index == parent_row:
                # Skip every following row whose depth > parent_depth
                # AND that's a variable. Stop at the first non-child
                # row (different section, or shallower variable).
                var current_row_index = row_index + 1
                while current_row_index < len(self.rows):
                    var r = self.rows[current_row_index]
                    if r.kind == PANE_ROW_VARIABLE and r.depth > parent_depth:
                        current_row_index += 1
                    else:
                        break
                row_index = current_row_index - 1   # ``row_index += 1`` below advances past the last skipped
            row_index += 1
        self.rows = out^

    def append_output(
        mut self, var text: String, category: PaneOut = PANE_OUT_STDOUT,
    ):
        """Append a single output blob, splitting on ``\\n`` so a
        burst that arrives as one DAP event still shows row-by-row.
        The DAP category drives the per-line color (``Attr``); the
        backing ``TextLog`` handles splitting, the backlog cap, and
        the selection-follows-trim bookkeeping.

        stdout/stderr are raw child byte streams, so they append in
        ``streaming`` mode — a chunk with no trailing newline (pytest's
        progress dots, a prompt with no newline) continues the current
        line instead of starting a new row each drain tick. Console
        banners are discrete IDE annotations and keep one-row-per-call
        semantics."""
        var attr = self.output.default_attr
        if category == PANE_OUT_STDERR:
            attr = Attr(LIGHT_RED, PANE_BG)
        elif category == PANE_OUT_CONSOLE:
            attr = Attr(PANE_FG, PANE_BG)
        self.output.append(
            text^, attr, streaming=category != PANE_OUT_CONSOLE,
        )

    def clear(mut self):
        """Wipe inspect state (stack/locals/watches). Called on
        terminate / failure. The Output ``TextLog`` is preserved by
        design — the user often wants to scroll back through the run
        after it ends to see what happened."""
        self.status_text = String("")
        self.rows = List[PaneRow]()
        self.current_frame_index = 0
        self.stack_scroll = 0
        self.right_column_scroll = 0
        self._left_indices = List[Int]()
        self._right_indices = List[Int]()

    def clear_all(mut self):
        """Wipe inspect state *and* the Output log. Called on the start
        of a new run / debug / test session — preserving the previous
        session's output across a fresh launch is more confusing than
        helpful (the user sees stale ``$`` spawn lines and old stdout
        interleaved with the new session)."""
        self.clear()
        self.output.clear()

    def clear_output(mut self):
        """Wipe just the Output log (scrollback). Inspect state
        (stack / locals / watches) is left alone — the user clicks
        Clear to drop noisy backlog, not to lose a paused debugger's
        context."""
        self.output.clear()

    # --- pending-intent accessors ----------------------------------------

    def consume_frame_click(mut self) -> Tuple[Int, Int]:
        """Returns ``(frame_id, frame_index)`` if a frame was just
        clicked, ``(-1, -1)`` otherwise."""
        var fid = self.pending_frame_id
        var index = self.pending_frame_index
        self.pending_frame_id = -1
        self.pending_frame_index = -1
        return (fid, index)

    def consume_expand(mut self) -> Tuple[Int, Int, Int]:
        """Returns ``(variables_reference, parent_row, child_depth)``
        for a freshly clicked expansion, or ``(-1, -1, 0)``."""
        var r = self.pending_expand_ref
        var row = self.pending_expand_row
        var depth = self.pending_expand_depth
        self.pending_expand_ref = -1
        self.pending_expand_row = -1
        self.pending_expand_depth = 0
        return (r, row, depth)

    def consume_collapse(mut self) -> Int:
        var row = self.pending_collapse_row
        self.pending_collapse_row = -1
        return row

    def consume_remove_watch(mut self) -> Int:
        """Returns the ordinal of a freshly clicked watch row to remove,
        or ``-1`` when nothing is pending."""
        var index = self.pending_remove_watch
        self.pending_remove_watch = -1
        return index

    def consume_command_id(mut self) -> String:
        """Returns the id of a freshly clicked title-command (if any)
        and clears the latch. Empty string means no click pending."""
        return self.dock.consume_command_id()

    def consume_open_request(mut self) -> Tuple[String, Int]:
        """Returns ``(path, line)`` (1-based) for a freshly clicked
        output-log link, or ``("", 0)`` when nothing is pending. The
        host calls ``open_file_at`` with ``line - 1`` since
        ``open_file_at`` works in 0-based rows.
        """
        return self.link_click.take_file()

    def consume_open_url(mut self) -> String:
        """Return the URL of a freshly clicked output-log web link (and
        clear the latch), or ``""`` when nothing is pending. The host
        hands it to ``open_url`` to launch the default browser."""
        return self.link_click.take_url()

    # --- interactive console (REPL) --------------------------------------

    def consume_repl_submit(mut self) -> String:
        """Return a just-submitted console expression (and clear the
        latch), or ``""`` when nothing is pending. The host fires the
        ``evaluate`` request and echoes the result into the output log."""
        var e = self.pending_repl_expr
        self.pending_repl_expr = String("")
        return e^

    def select_all_input(mut self) -> Bool:
        """Select the whole REPL input line — the pane's half of the
        framework-wide ``edit:select-all`` action.

        The console line is a real input field, so ``Cmd+A`` while the pane
        is focused belongs to it and must not reach past the pane into the
        editor behind. Returns False when the console isn't up (the pane is
        then pure output, with nothing to select all of).
        """
        if not self.repl_enabled:
            return False
        self.repl_input.select_all()
        return True

    # --- console completions ---------------------------------------------

    def consume_completion_request(mut self) -> Optional[Tuple[String, Int]]:
        """``(text, cursor)`` to ask the adapter to complete — ``cursor`` in
        UTF-16 units, what DAP columns count — or None. Drained per tick."""
        if not self.pending_completion:
            return None
        self.pending_completion = False
        if not self.repl_enabled:
            return None
        return (
            self.repl_input.text.copy(),
            _utf16_len(self.repl_input.text, self.repl_input.cursor),
        )

    def set_completions(
        mut self, text: String, cursor: Int, var items: List[DapCompletion],
    ):
        """Take an adapter answer for ``(text, cursor)``. Dropped unless the
        line still starts with that text (the user only typed on since) —
        an answer for text that was since deleted or changed would offer
        completions for something no longer there."""
        if not self.repl_enabled or self._completion_anchor >= 0:
            return   # gone, or the cursor is in a key position now
        var current = self.repl_input.text.as_bytes()
        var bytes = text.as_bytes()
        if len(bytes) > len(current) or _utf16_len(self.repl_input.text,
                self.repl_input.cursor) < cursor:
            return
        for offset in range(len(bytes)):
            if bytes[offset] != current[offset]:
                return
        self._completion_items = items^
        self._completion_selected = 0
        self._completion_first_row = 0
        self._completion_open = len(self._visible_completions()) > 0

    def consume_keys_request(mut self) -> String:
        """Container expression whose keys the popup wants, or ``""``."""
        var e = self.pending_keys_expr
        self.pending_keys_expr = String("")
        return e^ if self.repl_enabled else String("")

    def set_container_keys(mut self, expr: String, var names: List[String]):
        """Take the keys (adapter child names, i.e. key reprs) of ``expr``.
        Dropped unless the cursor is still in a key position on it."""
        var context = self._key_context()
        if not context or context.value()[0] != expr:
            return
        self._keys_for = expr
        self._key_names = names^
        self._completion_anchor = context.value()[1]
        self._refresh_key_items(context.value()[2])

    def _refresh_key_items(mut self, quote: UInt8):
        """Rebuild the popup from the cached keys for the quote the user
        typed: a string key is shown — and inserted — in that quote, so
        ``foo["`` offers ``"a"`` even though the repr says ``'a'``. Each
        insertion closes the subscript with ``]``."""
        var items = List[DapCompletion]()
        for ref key_name in self._key_names:
            var label = key_name
            var bytes = label.as_bytes()
            if quote != 0 and len(bytes) >= 2 and (bytes[0] == 0x27 or bytes[0] == 0x22) \
                    and bytes[0] != quote:
                var q = String(chr(Int(quote)))
                label = q + String(StringSpan(unsafe_from_utf8=bytes[1:len(bytes) - 1])) + q
            items.append(DapCompletion(
                label, label + String("]"), String("key"), -1, 0,
            ))
        self._completion_items = items^
        self._completion_selected = 0
        self._completion_first_row = 0
        self._completion_open = len(self._visible_completions()) > 0

    def _key_context(self) -> Optional[Tuple[String, Int, UInt8]]:
        """When the cursor sits on a subscript key — ``expr[``, ``expr['ab``,
        ``expr[1`` — return ``(expr, anchor, quote)``: the container
        expression, where the typed key starts, and its opening quote (0 if
        none). None elsewhere, including ``expr[name`` (an index by
        variable, which plain name completion covers)."""
        var bytes = self.repl_input.text.as_bytes()
        var current = min(self.repl_input.cursor, len(bytes))
        var offset = current
        while offset > 0 and bytes[offset - 1] != 0x5B and bytes[offset - 1] != 0x5D \
                and bytes[offset - 1] != 0x27 and bytes[offset - 1] != 0x22:
            offset -= 1
        var quote = UInt8(0)
        if offset > 0 and (bytes[offset - 1] == 0x27 or bytes[offset - 1] == 0x22):
            quote = bytes[offset - 1]
            offset -= 1
        var anchor = offset
        if offset == 0 or bytes[offset - 1] != 0x5B:
            return None
        if quote == 0 and anchor < current:
            var c = bytes[anchor]
            if (c >= 0x61 and c <= 0x7A) or (c >= 0x41 and c <= 0x5A) \
                    or c == 0x5F:
                return None
        var bracket = offset - 1
        var scan_offset = bracket
        while scan_offset > 0:
            var c = bytes[scan_offset - 1]
            if _is_ident_byte(c) or c == 0x2E:
                scan_offset -= 1
            elif c == 0x5D or c == 0x29:   # ] ) — skip a balanced group
                var open = UInt8(0x5B) if c == 0x5D else UInt8(0x28)
                var depth = 0
                var byte_offset = scan_offset - 1
                while byte_offset >= 0:
                    if bytes[byte_offset] == c:
                        depth += 1
                    elif bytes[byte_offset] == open:
                        depth -= 1
                        if depth == 0:
                            break
                    byte_offset -= 1
                if byte_offset < 0:
                    return None
                scan_offset = byte_offset
            else:
                break
        if scan_offset == bracket:
            return None   # ``[`` opens a list literal, not a subscript
        var expr = String(StringSpan(unsafe_from_utf8=bytes[scan_offset:bracket]))
        return (expr^, anchor, quote)

    def _update_completion_mode(mut self):
        """After an edit: in a key position, filter the cached keys (or ask
        for them); otherwise plain name completion as before."""
        var context = self._key_context()
        if context:
            self.pending_completion = False   # a name answer is moot now
            self._completion_anchor = context.value()[1]
            if context.value()[0] != self._keys_for:
                self._close_completions()
                self._completion_anchor = context.value()[1]
                self.pending_keys_expr = context.value()[0]
            else:
                self._refresh_key_items(context.value()[2])
            return
        self.pending_keys_expr = String("")   # left the key position
        if self._completion_anchor >= 0:
            self._close_completions()
            self._keys_for = String("")
        var bytes = self.repl_input.text.as_bytes()
        var c = self.repl_input.cursor
        if c > 0 and c <= len(bytes) \
                and (_is_ident_byte(bytes[c - 1]) or bytes[c - 1] == 0x2E):
            self.pending_completion = True
        else:
            self._close_completions()

    def completion_labels(self) -> List[String]:
        """Labels currently offered by the popup (empty when it's closed)."""
        var out = List[String]()
        if not self._completion_open:
            return out^
        var vis = self._visible_completions()
        for ref visible_row in vis:
            out.append(self._completion_items[visible_row].label)
        return out^

    def _close_completions(mut self):
        self._completion_open = False
        self._completion_items = List[DapCompletion]()
        self._completion_rect = Rect.empty()
        self._completion_anchor = -1

    def _word_start(self) -> Int:
        """Byte offset where the text being completed starts: the key
        anchor in a subscript, else the identifier ending at the cursor."""
        if self._completion_anchor >= 0:
            return min(self._completion_anchor, self.repl_input.cursor)
        var bytes = self.repl_input.text.as_bytes()
        var offset = min(self.repl_input.cursor, len(bytes))
        while offset > 0 and _is_ident_byte(bytes[offset - 1]):
            offset -= 1
        return offset

    def _visible_completions(self) -> List[Int]:
        """Indices of the items matching the word before the cursor
        (case-insensitive prefix of the label)."""
        var out = List[Int]()
        var text_bytes = self.repl_input.text.as_bytes()
        var ws = self._word_start()
        var we = min(self.repl_input.cursor, len(text_bytes))
        for completion_item_index in range(len(self._completion_items)):
            var label_bytes = self._completion_items[completion_item_index].label.as_bytes()
            if len(label_bytes) < we - ws:
                continue
            # Keys match exactly; names case-insensitively (like debugpy).
            var exact = self._completion_anchor >= 0
            var ok = True
            for offset in range(we - ws):
                if (label_bytes[offset] != text_bytes[ws + offset]) if exact \
                        else (fold_byte(label_bytes[offset]) != fold_byte(text_bytes[ws + offset])):
                    ok = False
                    break
            if ok:
                out.append(completion_item_index)
        return out^

    def _accept_completion(mut self):
        """Replace the word before the cursor with the selected target's
        text (or the adapter's own span when it gave one)."""
        var vis = self._visible_completions()
        if self._completion_selected < 0 or self._completion_selected >= len(vis):
            self._close_completions()
            return
        var item = self._completion_items[vis[self._completion_selected]]
        var text_bytes = self.repl_input.text.as_bytes()
        var end = min(self.repl_input.cursor, len(text_bytes))
        # Always the word before the cursor — not the adapter's ``start``:
        # debugpy sends it 0-based where DAP's default is 1-based, so it
        # can't be trusted across adapters, and the user may have typed
        # past the answer's request anyway.
        var start = self._word_start()
        var ins = item.text
        # Don't double a ``]`` the user already typed after the cursor.
        var inserted_bytes = ins.as_bytes()
        if self._completion_anchor >= 0 and end < len(text_bytes) and text_bytes[end] == 0x5D \
                and len(inserted_bytes) > 0 and inserted_bytes[len(inserted_bytes) - 1] == 0x5D:
            var trimmed = String(StringSpan(unsafe_from_utf8=inserted_bytes[0:len(inserted_bytes) - 1]))
            ins = trimmed^
        var new_text = (
            String(StringSpan(unsafe_from_utf8=text_bytes[0:start])) + ins
            + String(StringSpan(unsafe_from_utf8=text_bytes[end:len(text_bytes)]))
        )
        var caret = start + len(item.text.as_bytes())
        if caret > start + len(ins.as_bytes()):
            caret = start + len(ins.as_bytes()) + 1   # step over the ]
        self.repl_input.set_text(new_text^)
        self.repl_input.cursor = caret
        self.repl_input.anchor = caret
        self._close_completions()

    def _completion_key(mut self, event: Event) -> Bool:
        """Keys the open popup claims: Up/Down pick, Tab/Enter accept, Esc
        closes. False when the popup isn't showing anything."""
        if not self._completion_open:
            return False
        var length = len(self._visible_completions())
        if length == 0:
            self._close_completions()
            return False
        if event.key == KEY_UP:
            self._completion_selected = length - 1 if self._completion_selected <= 0 else self._completion_selected - 1
            return True
        if event.key == KEY_DOWN:
            self._completion_selected = 0 if self._completion_selected >= length - 1 else self._completion_selected + 1
            return True
        if event.key == KEY_TAB or event.key == KEY_ENTER:
            self._accept_completion()
            return True
        if event.key == KEY_ESC:
            self._close_completions()
            return True
        return False

    def _submit_repl(mut self):
        """Latch the current input line for the host to evaluate, push
        it onto history, and clear the field. No-op on an empty line."""
        self._close_completions()
        self._keys_for = String("")
        var expr = self.repl_input.text
        if len(expr.as_bytes()) == 0:
            return
        self.pending_repl_expr = expr
        # Skip a consecutive duplicate so Up doesn't step over repeats.
        if len(self.repl_history) == 0 \
                or self.repl_history[len(self.repl_history) - 1] != expr:
            self.repl_history.append(expr)
        self.repl_history_index = len(self.repl_history)
        self.repl_input.clear()

    def _repl_history_previous(mut self):
        """Up: recall an older entry."""
        if len(self.repl_history) == 0:
            return
        if self.repl_history_index > 0:
            self.repl_history_index -= 1
        self.repl_input.set_text(self.repl_history[self.repl_history_index].copy())

    def _repl_history_next(mut self):
        """Down: step toward newer entries; past the newest lands back on
        an empty live line."""
        if len(self.repl_history) == 0:
            return
        if self.repl_history_index < len(self.repl_history) - 1:
            self.repl_history_index += 1
            self.repl_input.set_text(
                self.repl_history[self.repl_history_index].copy()
            )
        else:
            self.repl_history_index = len(self.repl_history)
            self.repl_input.clear()

    # --- paint -----------------------------------------------------------

    def header_title(self) -> String:
        if len(self.title.as_bytes()) > 0:
            return self.title
        return String("Run") if self.mode == PANE_MODE_RUN \
            else String("Debug")

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        """Paint inspect (top) + output (bottom) sections. Stamps the
        screen-y origins so ``handle_mouse`` can later map clicks back
        to row indices.

        All writes are routed through a ``Painter(panel)`` so an
        over-long status string, traceback link, or local-variable
        name can't bleed onto the editor stack below or into a
        neighboring pane on either side."""
        if not self.visible or panel.is_empty():
            return
        var bg = Attr(WHITE, PANE_BG)
        var border = Attr(PANE_FG, PANE_BG)
        var title = Attr(LIGHT_YELLOW, PANE_BG)
        var section = Attr(YELLOW, PANE_BG)
        var current = Attr(BLACK, LIGHT_YELLOW)
        var dim = Attr(PANE_FG, PANE_BG)
        # Frame-specific dim. ANSI 7 (``LIGHT_GRAY``) collides with bright
        # white on many terminals, so non-project frames painted in
        # ``dim`` would read as the same color as user code. ``DARK_GRAY``
        # (ANSI 8) is consistently dimmer across xterm-256 palettes, which
        # is what we want for "you can see it, but it's not your code."
        var subtle_frame = Attr(DARK_GRAY, PANE_BG)
        var painter = Painter(panel)
        # Reset visible-link rects + the scroll bar each paint — only
        # what's currently on screen counts for click hit-testing, so the
        # early-returns below (minimized, zero output) leave a clean state.
        self._last_links = List[OutputLink]()
        if not self._output_bar.dragging:
            self._output_bar.hide()
        self._last_repl_y = -1
        painter.fill(canvas, panel, String(" "), bg)
        var top = panel.a.y
        var title_text = self.header_title()
        var body = paint_dock_chrome(
            canvas, painter, panel, title_text, self.focused, self.dock,
        )
        # In MINIMIZED state we stop after the title bar — the rest of
        # the pane is hidden, the user reads the status in the
        # status-bar / window-tab strip until they restore.
        self.native_rect = Rect.empty()
        if body.is_empty():
            self._last_inspect_y0 = top + self.dock.header_rows()
            self.output.last_y0 = top + self.dock.header_rows()
            self._last_divider_x = panel.a.x
            self._left_indices = List[Int]()
            self._right_indices = List[Int]()
            return
        # Status row (one line). Skipped entirely when there's no
        # status text (e.g. RUN mode while the target is alive — the
        # target name lives in the title) so the row goes back to the
        # content area instead of sitting blank under the title.
        var row_y = body.a.y
        var content_top = row_y
        if len(self.status_text.as_bytes()) > 0:
            var host_status = self.host_inspect \
                and self.mode == PANE_MODE_DEBUG and len(self.rows) > 0
            if row_y < panel.b.y and not host_status:
                _ = painter.put_text(
                    canvas, Point(panel.a.x + 2, row_y), self.status_text, dim,
                )
            content_top = row_y + 1
        # Compute the inspect/output split. In RUN mode the inspect
        # section would always be empty (no DAP stack frames to show),
        # so the pane collapses to Output-only and gives the full
        # content area to the log. Same applies in DEBUG mode while the
        # program is running but not paused — ``rows`` is empty until a
        # ``stopped`` event arrives, so showing the Stack / Locals
        # headers above blank columns just wastes space. In DEBUG mode
        # *with* inspect rows we keep the original 60% / 40% split with
        # at least 2 output rows when the pane is taller than 6.
        var content_h = panel.b.y - content_top
        if content_h < 1:
            return
        var show_inspect = self.mode == PANE_MODE_DEBUG and len(self.rows) > 0
        var output_h: Int
        var inspect_h: Int
        if not show_inspect:
            output_h = content_h
            inspect_h = 0
        else:
            output_h = content_h * 4 // 10
            if output_h < 2 and content_h >= 6:
                output_h = 2
            if output_h > content_h - 2:
                output_h = content_h - 2
            if output_h < 0:
                output_h = 0
            inspect_h = content_h - output_h
        # Recompute the column membership from the row list each
        # paint — ``rows`` is rebuilt wholesale on stop, but expand /
        # collapse splices in place, so we can't rely on a stale
        # cache. Walks once, O(n).
        self._compute_columns()
        # Vertical divider — split panel width in two. Stack frames
        # tend to be shorter than locals, so 40/60 leaves more room
        # for variable trees.
        var pane_width = panel.b.x - panel.a.x
        var left_w = pane_width * 4 // 10
        if left_w < 14:
            left_w = 14 if pane_width >= 28 else pane_width // 2
        if left_w >= pane_width - 2:
            left_w = pane_width - 2
        if left_w < 0:
            left_w = 0
        var div_x = panel.a.x + left_w
        self._last_divider_x = div_x
        self._last_inspect_y0 = content_top
        if show_inspect and self.host_inspect:
            # The host's tables cover these rows and the divider under
            # them; the grid keeps only the output log.
            var native_bottom = content_top + inspect_h
            if output_h > 0:
                native_bottom += 1
            # The status row above them too: the host shows it as a
            # caption.
            self.native_rect = Rect(
                panel.a.x, row_y, panel.b.x,
                min(native_bottom, panel.b.y),
            )
            self._left_indices = List[Int]()
            self._right_indices = List[Int]()
            inspect_h = 0
        # Vertical divider glyph for the inspect rows only (output
        # uses the full width).
        for y in range(content_top, content_top + inspect_h):
            if y < panel.b.y:
                painter.set(canvas, div_x, y, Cell(String("│"), border, 1))
        var left_x_max = div_x
        var right_x0 = div_x + 1
        var right_x_max = panel.b.x
        # Stack and variables in the debugger font, the log in the
        # terminal one, each in a grid of that font's cells (a size of its
        # own makes more or fewer of them; ``GridFrame``); the chrome
        # between them stays UI.
        self._left_frame = GridFrame.empty(FONT_DEBUGGER)
        self._right_frame = GridFrame.empty(FONT_DEBUGGER)
        if inspect_h > 0:
            self._paint_columns(
                canvas, panel, content_top, inspect_h, left_x_max, right_x0,
                right_x_max, bg, section, current, subtle_frame, dim,
            )
        # Inspect / output divider — only meaningful when an inspect
        # section is actually being shown. In RUN mode there's no
        # inspect section to divide off, and likewise in DEBUG mode
        # while the program is running (rows empty), so we drop the
        # divider and output starts immediately under the status row.
        var out_top: Int
        if not self.native_rect.is_empty():
            out_top = self.native_rect.b.y
        elif not show_inspect:
            out_top = content_top
        else:
            var div_y = content_top + inspect_h
            if div_y < panel.b.y and output_h > 0:
                for x in range(panel.a.x, panel.b.x):
                    painter.set(canvas, x, div_y, Cell(String("─"), border, 1))
                _ = painter.put_text(
                    canvas, Point(panel.a.x + 2, div_y), String(" Output "),
                    title,
                )
            out_top = div_y + 1
        # Interactive console: when the debugger is paused, the bottom
        # row of the pane becomes a ``>>>`` input line and the output
        # log shrinks by one row to make room. Only in DEBUG mode (RUN
        # has no frame to evaluate against) and only when there's a row
        # to spare below ``out_top``.
        var show_repl = self.repl_enabled and self.mode == PANE_MODE_DEBUG
        var out_bottom = panel.b.y
        var repl_y = -1
        if show_repl and panel.b.y - 1 > out_top:
            repl_y = panel.b.y - 1
            out_bottom = repl_y
        # Output panel: text + selection overlay are owned by
        # ``self.output`` (a ``TextLog``). We just hand it a rect; it
        # remembers the layout for the post-paint link-overlay pass
        # below and for ``handle_mouse``. The right-hand column of the
        # panel is reserved for the scrollbar — text rect stops one
        # cell short of ``panel.b.x``.
        var out_rect = Rect(
            panel.a.x + 2, out_top, panel.b.x - 1, out_bottom,
        )
        var og = self._out_frame.begin(canvas, out_rect, bg)
        self.output.paint(og, self._out_frame.grid)
        # Scroll bar down the right margin of the output rect, from the
        # layout the log just stamped — present only when it overflows.
        if out_rect.height() >= 3:
            self._output_bar.paint(
                canvas,
                Rect(out_rect.a.x, out_rect.a.y, panel.b.x, out_rect.b.y),
                len(self.output.last_visual),
                self.output.last_first_visual, border,
            )
        # Layer Python ``File "<path>", line N`` traceback links on
        # top — ``TextLog`` is content-agnostic so this domain-specific
        # overlay lives here. We iterate the layout the log just
        # stamped instead of re-running the wrap math.
        for visible_row in range(self.output.last_visible_count):
            var visual_index = self.output.last_first_visual + visible_row
            if visual_index < 0 or visual_index >= len(self.output.last_visual):
                continue
            ref visual_row = self.output.last_visual[visual_index]
            paint_row_links(
                og, self.output.lines[visual_row.line_index],
                self.output.last_y0 + visible_row, self.output.last_x0,
                self.output.last_x_max, Point(0, 0), self._last_links,
                seg_lo=visual_row.cell_start,
                seg_hi=visual_row.cell_start + visual_row.cell_count,
            )

        self._out_frame.end(canvas, og^)
        # Console input line across the bottom row. The ``>>>`` prompt is
        # painted in the pane colors; the editable strip after it reuses
        # ``TextField.paint`` (cyan input idiom) so caret / scroll /
        # selection match every other input field in the app.
        if repl_y >= 0:
            var prompt = String(">>> ")
            var prompt_attr = Attr(LIGHT_GREEN, PANE_BG)
            _ = painter.put_text(
                canvas, Point(panel.a.x + 1, repl_y), prompt, prompt_attr,
            )
            var input_x0 = panel.a.x + 1 + display_columns(prompt)
            self._last_repl_x0 = input_x0
            self._last_repl_x_max = panel.b.x
            if input_x0 < panel.b.x:
                self.repl_input.paint(
                    canvas,
                    Rect(input_x0, repl_y, panel.b.x, repl_y + 1),
                    self.focused,
                )
        self._last_repl_y = repl_y
        self._completion_rect = Rect.empty()
        if repl_y >= 0 and self._completion_open:
            self._paint_completions(canvas, painter, panel, repl_y)

    def _paint_columns(
        mut self, mut canvas: Canvas, panel: Rect, content_top: Int,
        inspect_h: Int, left_x_max: Int, right_x0: Int, right_x_max: Int,
        bg: Attr, section: Attr, current: Attr, subtle_frame: Attr, dim: Attr,
    ):
        """The Stack column (left of the divider) and the Locals / Watches
        one (right of it), each in its own grid of debugger-font cells
        (``_left_frame`` / ``_right_frame``), which also clips a long
        label to its column."""
        var g = self._left_frame.begin(
            canvas, Rect(panel.a.x, content_top, left_x_max, content_top + inspect_h),
            bg,
        )
        var left_p = Painter(self._left_frame.grid)
        var left_visible = self._left_frame.grid.height()
        if left_visible > len(self._left_indices) - self.stack_scroll:
            left_visible = len(self._left_indices) - self.stack_scroll
        if left_visible < 0:
            left_visible = 0
        for visible_row in range(left_visible):
            var row_index = self._left_indices[self.stack_scroll + visible_row]
            var r = self.rows[row_index]
            var y = content_top + visible_row
            if r.kind == PANE_ROW_HEADER:
                _ = left_p.put_text(
                    g, Point(panel.a.x + 2, y), r.text + String(":"),
                    section,
                )
            elif r.kind == PANE_ROW_FRAME:
                var marker = String(" ")
                var attr = bg
                # ``r.expanded`` carries the subtle hint for FRAME rows
                # (see PaneRow docstring) — adapter said this is library
                # / external code, so dim it. The ``current`` highlight
                # still wins when the user is inspecting this frame so
                # the marker stays readable.
                if r.expanded:
                    attr = subtle_frame
                if r.depth == self.current_frame_index:
                    marker = String("▶")
                    attr = current
                _ = left_p.put_text(
                    g, Point(panel.a.x + 2, y),
                    String("  ") + marker + String(" ") + r.text,
                    attr,
                )
        self._left_frame.end(canvas, g^)
        var right_grid = self._right_frame.begin(
            canvas, Rect(right_x0, content_top, right_x_max, content_top + inspect_h),
            bg,
        )
        var right_p = Painter(self._right_frame.grid)
        var right_visible = self._right_frame.grid.height()
        if right_visible > len(self._right_indices) - self.right_column_scroll:
            right_visible = len(self._right_indices) - self.right_column_scroll
        if right_visible < 0:
            right_visible = 0
        for visible_row in range(right_visible):
            var row_index = self._right_indices[self.right_column_scroll + visible_row]
            var r = self.rows[row_index]
            var y = content_top + visible_row
            if r.kind == PANE_ROW_HEADER:
                _ = right_p.put_text(
                    right_grid, Point(right_x0 + 1, y), r.text + String(":"),
                    section,
                )
            elif r.kind == PANE_ROW_VARIABLE:
                var indent = String("")
                for _ in range(r.depth):
                    indent = indent + String("  ")
                var chevron = String("  ")
                if r.ref_id != 0:
                    chevron = String("▼ ") if r.expanded else String("▶ ")
                # Paint name=value first, then layer the colored
                # ``(type)`` suffix on top: gray parens, syntax-colored
                # type word. ``put_text`` returns the cells advanced so
                # we can chain segments without remeasuring.
                var x = right_x0 + 1
                var adv = right_p.put_text(
                    right_grid, Point(x, y),
                    indent + chevron + r.text,
                    bg,
                )
                if len(r.type_name.as_bytes()) > 0:
                    x += adv
                    adv = right_p.put_text(
                        right_grid, Point(x, y), String(" ("), dim,
                    )
                    x += adv
                    adv = right_p.put_text(
                        right_grid, Point(x, y), r.type_name,
                        _type_attr(r.type_name),
                    )
                    x += adv
                    _ = right_p.put_text(
                        right_grid, Point(x, y), String(")"), dim,
                    )
            elif r.kind == PANE_ROW_WATCH:
                # Leading ``✕`` marks the row as click-to-remove (the
                # whole row is the hit target — see ``_on_row_click``).
                var value_x = right_x0 + 1
                var value_advance = right_p.put_text(
                    right_grid, Point(value_x, y), String("✕ "),
                    Attr(LIGHT_RED, PANE_BG),
                )
                _ = right_p.put_text(
                    right_grid, Point(value_x + value_advance, y), r.text, bg,
                )
            elif r.kind == PANE_ROW_BLANK:
                pass
        self._right_frame.end(canvas, right_grid^)

    def _paint_completions(
        mut self, mut canvas: Canvas, painter: Painter, panel: Rect,
        repl_y: Int,
    ):
        """The completion popup, stacked upward from the ``>>>`` line and
        left-aligned on the word being completed."""
        var vis = self._visible_completions()
        var length = len(vis)
        var rows = min(length, 8, repl_y - panel.a.y - 1)
        if rows <= 0:
            return
        if self._completion_selected >= length:
            self._completion_selected = length - 1
        if self._completion_selected < self._completion_first_row:
            self._completion_first_row = self._completion_selected
        if self._completion_selected >= self._completion_first_row + rows:
            self._completion_first_row = self._completion_selected - rows + 1
        var label_w = 0
        var type_w = 0
        for visible_row_index in range(length):
            label_w = max(label_w, display_columns(self._completion_items[vis[visible_row_index]].label))
            type_w = max(type_w, display_columns(self._completion_items[vis[visible_row_index]].type_name))
        var w = label_w + 2 + (type_w + 2 if type_w > 0 else 0)
        w = min(w, panel.width())
        var bytes = self.repl_input.text.as_bytes()
        var x = self._last_repl_x0 + display_columns(
            String(StringSpan(unsafe_from_utf8=bytes[0:self._word_start()])),
        ) - 1
        if x + w > panel.b.x:
            x = panel.b.x - w
        if x < panel.a.x:
            x = panel.a.x
        var rect = Rect(x, repl_y - rows, x + w, repl_y)
        self._completion_rect = rect
        var attr = Attr(BLACK, LIGHT_GRAY)
        var selected_attr = Attr(BLACK, LIGHT_GREEN)
        var type_attr = Attr(WHITE, DARK_GRAY)
        var pop = painter.sub(rect)
        pop.fill(canvas, rect, String(" "), attr)
        var type_x = rect.b.x - type_w - 1
        for row in range(rows):
            var item_index = self._completion_first_row + row
            if item_index >= length:
                break
            var item = self._completion_items[vis[item_index]]
            var y = rect.a.y + row
            var row_attr = selected_attr if item_index == self._completion_selected else attr
            pop.fill(canvas, Rect(rect.a.x, y, rect.b.x, y + 1), String(" "), row_attr)
            _ = pop.put_text(canvas, Point(rect.a.x + 1, y), item.label, row_attr)
            if type_w > 0 and len(item.type_name.as_bytes()) > 0:
                _ = pop.put_text(canvas, Point(type_x, y), item.type_name, type_attr)

    # --- input -----------------------------------------------------------

    def handle_mouse(
        mut self, event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        """Return True if the click landed in the pane (consumed),
        False to let it fall through to the workspace."""
        if event.kind != EVENT_MOUSE:
            return False
        # Chrome (top border + min/max + command strip) gets first dibs
        # — including an in-flight resize drag. Routing through the
        # shared helper keeps title-bar behavior identical with the
        # terminal pane.
        var chrome_result = handle_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if chrome_result.consumed:
            if chrome_result.focus_request:
                self.focused = True
            return True
        # Output-thumb drag in flight — same drag-state-owners-first
        # convention as the resize handle.
        if self._output_bar.dragging:
            var s = self._output_bar.handle_mouse(event)
            if s >= 0:
                self.output.scroll_to_top_row(s)
            return True
        # Selection drag in flight: forward every event to the output
        # ``TextLog`` until release, so a drag that wanders off the
        # pane still extends the selection. Same pattern as resize-
        # drag above — drag-state owners get first dibs.
        if self.output.selection.dragging:
            return self.output.handle_mouse(self._out_frame.map(event))
        if self._completion_open and self._completion_rect.contains(event.pos):
            if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                    and not event.motion:
                self.focused = True
                self._completion_selected = self._completion_first_row + (event.pos.y - self._completion_rect.a.y)
                self._accept_completion()
            elif event.pressed and (event.button == MOUSE_WHEEL_UP
                                    or event.button == MOUSE_WHEEL_DOWN):
                var length = len(self._visible_completions())
                var d = -1 if event.button == MOUSE_WHEEL_UP else 1
                self._completion_selected = max(0, min(length - 1, self._completion_selected + d))
            return True
        if self._completion_open and event.button == MOUSE_BUTTON_LEFT \
                and event.pressed and not event.motion:
            self._close_completions()
        if not panel.contains(event.pos):
            # Bare hover under mouse-mode 1003 must not steal focus.
            if event.button != MOUSE_BUTTON_NONE and event.pressed and not event.motion:
                self.focused = False
            return False
        # Wheel routes to the section under the cursor — independent
        # scroll for the two inspect columns and the output log is
        # what users expect.
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if event.pressed:
                if event.pos.y >= self.output.last_y0:
                    return self.output.handle_mouse(self._out_frame.map(event))
                var delta = -3 if event.button == MOUSE_WHEEL_UP else 3
                if event.pos.x <= self._last_divider_x:
                    self._scroll_stack(delta)
                else:
                    self._scroll_right_column(delta)
            return True
        # Left release outside an in-flight drag is just a no-op.
        if event.button == MOUSE_BUTTON_LEFT and not event.pressed:
            return True
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed:
            return True
        # Drag motion outside an in-flight drag (motion=True with no
        # ``dragging`` flag set) just gets consumed — focus is already
        # where the user pressed.
        if event.motion:
            return True
        self.focused = True
        # Console input line: a click parks the caret in the field.
        if self._last_repl_y >= 0 and event.pos.y == self._last_repl_y:
            _ = self.repl_input.handle_mouse(
                event,
                Rect(self._last_repl_x0, self._last_repl_y,
                     self._last_repl_x_max, self._last_repl_y + 1),
            )
            return True
        # Inspect-area click: map back to a row in the column the
        # click landed in.
        if event.pos.y >= self._last_inspect_y0 \
                and event.pos.y < self.output.last_y0 - 1:
            if event.pos.x <= self._last_divider_x:
                var m = self._left_frame.map(event)
                var stack_row = self.stack_scroll + (m.pos.y - self._last_inspect_y0)
                if stack_row >= 0 and stack_row < len(self._left_indices):
                    self._on_row_click(self._left_indices[stack_row])
            else:
                var m = self._right_frame.map(event)
                var variable_row = self.right_column_scroll + (m.pos.y - self._last_inspect_y0)
                if variable_row >= 0 and variable_row < len(self._right_indices):
                    self._on_row_click(self._right_indices[variable_row])
        elif event.pos.y >= self.output.last_y0:
            # Scrollbar hit-test runs first — a click in the right
            # margin should drive scroll instead of starting a
            # selection drag.
            var s = self._output_bar.handle_mouse(event)
            if s >= 0:
                self.output.scroll_to_top_row(s)
                return True
            # File:line / URL link hit-test runs second — clicking on a
            # ``File "x", line N`` span opens the file, a ``http(s)://``
            # span opens the browser, rather than starting a selection drag.
            var m = self._out_frame.map(event)
            if self.link_click.click(self._last_links, m.pos):
                return True
            # Forward to the log: starts the selection drag.
            return self.output.handle_mouse(m)
        return True

    def handle_key(mut self, event: Event) -> Bool:
        """Arrow keys / PageUp / End scroll the focused pane.
        Returns True if the key was consumed."""
        if not self.focused:
            return False
        if event.kind != EVENT_KEY:
            return False
        # ESC walks the window-state ladder: maximized → normal →
        # minimized. Minimized is the terminal state — the pane has no
        # body to escape out of, and falling further (e.g. dismissing
        # the pane) belongs to the host's own ESC path, so we leave it
        # alone there.
        if self.repl_enabled and self._completion_key(event):
            return True
        if event.key == KEY_ESC:
            return handle_dock_esc(self.dock)
        # Interactive console: while the debugger is paused the bottom
        # input line owns the keyboard. Enter evaluates; Up/Down recall
        # history; PageUp/PageDown scroll the console log; every other
        # key edits the input field (printable, Backspace, Home/End,
        # word-jump, clipboard — all handled by ``TextField``). Keys the
        # field doesn't consume (function keys like F5) fall through to
        # the host's debugger shortcuts.
        if self.repl_enabled:
            if event.key == KEY_ENTER:
                self._submit_repl()
                return True
            if event.key == KEY_TAB and event.mods == 0:
                # Tab with no popup up asks for completions explicitly.
                var context = self._key_context()
                if context:
                    self._completion_anchor = context.value()[1]
                    self.pending_keys_expr = context.value()[0]
                else:
                    self.pending_completion = True
                return True
            if event.key == KEY_UP:
                self._close_completions()
                self._repl_history_previous()
                return True
            if event.key == KEY_DOWN:
                self._close_completions()
                self._repl_history_next()
                return True
            if event.key == KEY_PAGEUP:
                self.output.scroll_by(-8)
                return True
            if event.key == KEY_PAGEDOWN:
                self.output.scroll_by(8)
                return True
            var r = self.repl_input.handle_key(event)
            if r.changed:
                # Typing an identifier character or ``.`` (re)asks the
                # adapter for names; inside ``expr[`` it offers keys;
                # anything else ends the word being completed.
                self._update_completion_mode()
            elif r.consumed:
                self._close_completions()
            return r.consumed
        # Arrow keys drive the right column (locals + watches) since
        # that's where the deep / scrollable content lives. The stack
        # column rarely needs scrolling and reaches the user via
        # mouse wheel when it does.
        if event.key == KEY_UP:
            self._scroll_right_column(-1)
            return True
        if event.key == KEY_DOWN:
            self._scroll_right_column(1)
            return True
        if event.key == KEY_PAGEUP:
            self._scroll_right_column(-8)
            return True
        if event.key == KEY_PAGEDOWN:
            self._scroll_right_column(8)
            return True
        if event.key == KEY_HOME:
            self.stack_scroll = 0
            self.right_column_scroll = 0
            return True
        if event.key == KEY_END:
            self.output.autoscroll = True
            return True
        return False

    def native_act(mut self, op: Int, row_index: Int):
        """A native inspect table's action on ``rows[row_index]``: ``op`` 0
        selects a frame, 1 expands / collapses a variable, 2 removes a
        watch. Stages the same ``pending_*`` a grid click does."""
        if row_index < 0 or row_index >= len(self.rows):
            return
        var kind = self.rows[row_index].kind
        if (op == 0 and kind == PANE_ROW_FRAME) \
                or (op == 1 and kind == PANE_ROW_VARIABLE) \
                or (op == 2 and kind == PANE_ROW_WATCH):
            self._on_row_click(row_index)

    def _on_row_click(mut self, row_index: Int):
        var r = self.rows[row_index]
        if r.kind == PANE_ROW_FRAME:
            self.pending_frame_id = r.ref_id
            self.pending_frame_index = r.depth
            self.current_frame_index = r.depth
        elif r.kind == PANE_ROW_VARIABLE and r.ref_id != 0:
            if r.expanded:
                self.pending_collapse_row = row_index
            else:
                self.pending_expand_ref = r.ref_id
                self.pending_expand_row = row_index
                self.pending_expand_depth = r.depth + 1
        elif r.kind == PANE_ROW_WATCH:
            # Clicking a watch row removes it. Report the ordinal among
            # watch rows (= index into Desktop's parallel expr list)
            # rather than the row text, since the value half can contain
            # ``=``. The leading ``✕`` painted on the row signals this.
            var ordinal = 0
            for earlier_row in range(row_index):
                if self.rows[earlier_row].kind == PANE_ROW_WATCH:
                    ordinal += 1
            self.pending_remove_watch = ordinal

    def _scroll_stack(mut self, delta: Int):
        self.stack_scroll = _scrolled(self.stack_scroll, delta, len(self._left_indices))

    def _scroll_right_column(mut self, delta: Int):
        self.right_column_scroll = _scrolled(self.right_column_scroll, delta, len(self._right_indices))

    def _compute_columns(mut self):
        """Partition ``rows`` into left (Stack) and right
        (Locals / Watches) absolute-index lists. The first HEADER row
        plus its trailing FRAME rows go left; everything else goes
        right. BLANK rows are skipped — column separation already
        delineates sections visually.
        """
        var left = List[Int]()
        var right = List[Int]()
        var seen_first_header = False
        var stack_section = True
        for row_index in range(len(self.rows)):
            var r = self.rows[row_index]
            if r.kind == PANE_ROW_BLANK:
                # Blanks separate sections in the linear layout; in
                # the column layout they're noise.
                continue
            if r.kind == PANE_ROW_HEADER:
                if not seen_first_header:
                    seen_first_header = True
                    left.append(row_index)
                else:
                    stack_section = False
                    right.append(row_index)
            elif r.kind == PANE_ROW_FRAME:
                if stack_section:
                    left.append(row_index)
                else:
                    right.append(row_index)
            else:
                stack_section = False
                right.append(row_index)
        self._left_indices = left^
        self._right_indices = right^

    # --- selection / copy delegations -------------------------------------
    # These exist so the host (Desktop) can keep using the pane-level
    # API surface; everything routes to ``self.output``.

    def has_selection(self) -> Bool:
        return self.output.has_selection()

    def selected_text(self) -> String:
        return self.output.selected_text()

    def copy_selection_to_clipboard(self) -> Bool:
        return self.output.copy_to_clipboard()


# --- formatting helpers ---------------------------------------------------


def _format_variable(name: String, value: String) -> String:
    return name + String(" = ") + value


def _type_attr(type_name: String) -> Attr:
    """Color for a Python/Mojo value type, mirroring what the syntax
    highlighter would paint a literal of that type. ``str``/``bytes``
    take the string-literal color, numerics the number color, bool/None
    the constant-language color, and built-in collections the identifier
    color. Anything else (custom classes, NoneType wrappers from
    third-party libs) falls back to LIGHT_YELLOW so it still stands out
    against the default WHITE row text.
    """
    if type_name == String("str") or type_name == String("bytes") \
            or type_name == String("bytearray"):
        return Attr(RED, PANE_BG)
    if type_name == String("int") or type_name == String("float") \
            or type_name == String("complex"):
        return Attr(PANE_FG, PANE_BG)
    if type_name == String("bool") or type_name == String("NoneType") \
            or type_name == String("None"):
        return Attr(LIGHT_MAGENTA, PANE_BG)
    if type_name == String("list") or type_name == String("dict") \
            or type_name == String("tuple") or type_name == String("set") \
            or type_name == String("frozenset"):
        return Attr(LIGHT_GREEN, PANE_BG)
    return Attr(LIGHT_YELLOW, PANE_BG)


def _pad_right(text: String, width: Int) -> String:
    # Measure + truncate by display columns so a multi-byte frame name pads
    # to the right column count and can't be cut into invalid UTF-8.
    var cols = display_columns(text)
    if cols >= width:
        if cols > width:
            return truncate_to_columns(text, width)
        return text
    var out = text
    for _ in range(width - cols):
        out = out + String(" ")
    return out^


def _is_ident_byte(c: UInt8) -> Bool:
    """Identifier byte for console completion: ASCII letters, digits,
    ``_``, and any non-ASCII (UTF-8) byte."""
    return (c >= 0x61 and c <= 0x7A) or (c >= 0x41 and c <= 0x5A) \
        or (c >= 0x30 and c <= 0x39) or c == 0x5F or c >= 0x80


def _scrolled(scroll: Int, delta: Int, rows: Int) -> Int:
    """``scroll`` moved by ``delta``, kept on one of ``rows`` rows."""
    return max(0, min(scroll + delta, rows - 1))


def _utf16_len(text: String, end_byte: Int) -> Int:
    """UTF-16 code units in ``text[:end_byte]`` — DAP's column unit."""
    return byte_to_units(text, end_byte, POS_UTF16)

