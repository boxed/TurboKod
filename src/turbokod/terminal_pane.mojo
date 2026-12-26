"""Bottom-docked terminal pane: a long-lived shell on a real pty.

Layout (when active, docked at the bottom above the status bar)::

    ─[■] Terminal ───────────────────────────── - [Clear] [Restart]  T
    $ claude
    ✻ Welcome to Claude Code!
       /help for help
    ╭───────────────────────────────────────────────────────╮
    │ >                                                     │
    ╰───────────────────────────────────────────────────────╯

The pane reuses the same chrome (title bar, min/max state, resize
drag, title-command strip, hotkey hint) as the debug pane
via the shared ``PanelDock`` helpers in ``window.mojo`` — all but the
ESC ladder: ESC goes to the program (``handle_key``). The
body is owned by a ``Vt`` emulator that turns the pty child's output
(including cursor-positioning escapes) into a 2D ``Cell`` grid we
paint each frame.

A single persistent shell subprocess (``$SHELL`` if set, else
``/bin/sh``) is spawned under a controlling pty (``PtyProcess`` →
``tk_pty_spawn``). The child sees a real ``isatty(0)`` and can run
interactive programs — ``claude``, ``vim``, ``less``, ``htop``,
``fzf``, … — that the previous pipe-backed implementation couldn't
host. The pane is a thin shim: drain bytes off the master fd each
tick, feed them into the emulator, paint the grid; forward
keystrokes the other way.

UI intents flow back to ``Desktop`` through the same pattern as the
debug pane: a ``pending_command_id`` latched by chrome clicks, polled
and cleared by the host each tick.
"""

from std.collections.list import List

from .canvas import Canvas, HOST_CHAT, HostItem, SCALE_ONE
from .cell import Cell
from .claude_session import new_claude_session_dir, store_claude_dock
from .claude_view import ClaudeView
from .claude_detect import (
    CLAUDE_CLEAN, CLAUDE_NONE, CLAUDE_WAITING, CLAUDE_WORKING,
    ClaudeState, ClaudeStateTracker, claude_state_label,
)
from .colors import Attr, PANE_BG, WHITE
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, EVENT_PASTE, KEY_ESC, KEY_PAGEDOWN,
    KEY_PAGEUP, MOD_ALT, MOD_META, MOD_NONE,
    MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE, MOUSE_WHEEL_DOWN,
    MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .program_status import ProgramState, ProgramStatus
from .task_registry import TaskClaude
from .output_links import LinkLatch, OutputLink
from .highlight import GrammarRegistry
from .painter import Painter
from .posix import getenv_value, monotonic_ms
from .pty import PtyProcess
from .scrollbar import ScrollBarArea
from .test_report import (
    new_test_report_path, pytest_plugin_dir, reporting_env,
    session_test_report_path,
)
from .test_results import (
    TestResultsView, tests_title,
)
from .tmux_session import (
    prepare_tmux_socket_dir, run_exit_line_prefix, tmux_attach_argv, tmux_binary,
    tmux_kill_session, tmux_respawn, tmux_socket_path, tmux_stop,
)
from .tmux_control import TmuxControl
from .terminal_view import (
    body_without_bar, drain_pty, flush_vt_side_effects, forward_key_to_pty,
    grid_size, GridSelection, cursor_keys_to_click, is_click_press, new_grid, paint_grid,
    paint_grid_links, paint_results_grid, paint_scrollback_bar, paste_to_pty,
    place_grid, results_handle_mouse,
    scrollback_bar_delta, wheel_rows,
)

from .vt import MOUSE_MOTION, MOUSE_PRESS, MOUSE_RELEASE, Vt
from .window import (
    PanelDock, TitleCommand, dock_spec,
    handle_dock_chrome_mouse,
    paint_dock_chrome,
)


comptime _TERMINAL_CLEAR = String("terminal:clear")
comptime _TERMINAL_RESTART = String("terminal:restart")
comptime _TERMINAL_STOP = String("terminal:stop")

comptime _RUN_EXIT_GRACE_MS = 300
"""After a run pane (re)starts, how long its grid may still show the
previous run's exit line before tmux redraws — not read as this run's."""
comptime TERMINAL_PANE_CLOSE = String("terminal:close")
"""Pending-command id dispatched when the pane's window-style ``[■]``
close button (top-LEFT, painted by the shared bottom-dock chrome) is
clicked. Public so the host (``Desktop.terminal_tick``) can recognize
the click and remove the pane from its list — the pane can't pop
itself off a container it doesn't know about."""

comptime TERMINAL_PANE_TO_CHAT = String("terminal:to-chat")
"""``[Chat]`` on a terminal Claude runs in: carry its session on in a chat
pane. The host's, like closing."""
comptime TERMINAL_PANE_FROM_CHAT = String("terminal:from-chat")
"""``[Open in terminal]`` on a chat: the other way."""
comptime TERMINAL_PANE_RENAME_CHAT = String("terminal:rename-chat")
"""``[Rename]`` on a chat: the host asks for the name."""

comptime _CLAUDE_PASTE_TIMEOUT_MS = 30000
"""How long ``send_to_claude`` waits for Claude to start in the pane."""

comptime _CLAUDE_READY_GRACE_MS = 1500
"""How long Claude has to be on screen before a paste goes in without
its prompt having turned bracketed paste on."""

comptime _DONE_DEBOUNCE_MS = 1000
"""Debounce window for the attention ("done") event. A done-worthy
state (``waiting`` / ``clean`` / ``none``) must persist for this long
before an armed pane fires its attention event. The Claude-state
detector is a tail-scan that can momentarily mis-read a spinner frame
as ``waiting`` even past the tracker's working-stickiness window; without
the debounce that transient dropout fires a spurious "done", and a
working→waiting→working→waiting wobble fires several. Requiring the
state to hold for a second collapses each turn to exactly one event."""


struct TerminalPane(Copyable, Movable):
    """Single bottom-docked terminal. Owns one pty child, a ``Vt``
    emulator, and a tiny grid selection state. The shared chrome
    lives in ``dock``."""
    var visible: Bool
    var dock: PanelDock
    var focused: Bool

    var pty: PtyProcess
    """The shell subprocess on a controlling pty. Spawned lazily on
    first ``ensure_started``; a closed process re-spawns on the next
    ``ensure_started``. ``master_fd`` is bidirectional (reads child
    output, writes child input)."""
    var vt: Vt
    """Terminal emulator state. The pane's body is whatever this grid
    says, top-left anchored. Re-sized whenever the body rect changes
    (paint catches that and calls ``vt.resize`` + ``pty.set_winsize``
    so the child sees a SIGWINCH)."""

    # --- selection state (grid coordinates) ----------------------------
    var selection: GridSelection
    """Mouse selection over the ``vt`` grid (cell / word / line drag),
    plus the last-painted body rect for screen→grid mapping. The shared
    ``GridSelection`` machinery is reused by the test pane."""

    var scroll_bar: ScrollBarArea
    """Shown while the view is scrolled back into history."""
    # --- spawn config --------------------------------------------------
    var cwd: String
    """Working directory the shell starts in. Set by the host
    (``Desktop._open_terminal_pane``) to the open project's root so
    new terminals land where the user is editing; empty string means
    "inherit the parent's cwd" (which is usually the directory the
    editor was launched from). Honored on every ``ensure_started`` —
    Restart also lands you back in the project dir."""
    var startup_command: String
    """Optional command typed into the shell right after spawn. Empty
    means "just drop the user at a prompt" (the plain New-terminal
    path). Set to ``claude`` by the Cmd+Alt+C "New Claude pane" path so
    the pane boots straight into a Claude session. We feed it through
    the shell's stdin (rather than ``exec``-ing it directly) so the
    user's full interactive environment — PATH, rc files, shell
    functions — is in place before it runs, and so the prompt returns
    when the command exits instead of the pane dying."""

    var tmux_session: String
    """Name of the tmux session this pane is a client of, or "" for a
    plain shell. Set by the host before ``open`` — see
    ``tmux_session.mojo``. The shell then lives in the tmux server, so
    ``close`` (and an app quit) only detach; ``kill_session`` ends it."""
    var tmux_project: String
    """Project root recorded on the session when it is created, which is
    how a restart finds the pane again."""
    var tmux_create: Bool
    """Create ``tmux_session`` on the next ``ensure_started`` rather than
    attach to it. True for a new pane and after Restart; False for a pane
    re-attached to a session that survived a restart."""
    var run_target: String
    """The project target this pane runs (Ctrl+R with tmux), "" for a
    terminal. ``startup_command`` is then the session's process, not
    something typed into a shell, and the pane outlives its exit."""
    var run_env: List[String]
    """The target's ``K=V`` environment, for creating the session."""
    var tests: Bool
    """A run pane running the project's tests (Ctrl+T with tmux), not a
    target: titled as the test pane is, and left alone by Ctrl+R."""
    var results: TestResultsView
    """The pane's live test report (see ``test_results.mojo``). A tests
    pane's is its run's; a shell's follows every pytest run in it — by
    hand, by Claude, by a git hook — and its progress joins the title."""
    var chat: ClaudeView
    """The conversation a chat pane (``is_chat``) shows instead of a
    terminal: Claude runs behind the relay, not on ``pty``."""
    var _offered_chat: Bool
    """The title strip has ``[Chat]``."""
    var run_exited: Bool
    var run_exit_status: String
    """The exit status the run printed (``128+n`` for a signal)."""
    var _run_exit_event: Bool
    var _run_scan_after_ms: Int
    var _run_rescan: Bool

    # --- paint-time hit-test bookkeeping -------------------------------
    var _last_links: List[OutputLink]
    """A run pane's ``File "...", line N`` / ``path:N`` / URL spans on
    screen, rebuilt each paint (``output_links``)."""
    var link_click: LinkLatch   # a clicked link (file or URL) for the host
    var status: ProgramStatus
    """What the program in the pane last reported (OSC 7501, see
    ``program_status.mojo``). While it has a record, it — not the screen
    scrape below — titles the pane and fires its attention pings."""
    var _status_gen: Int
    """``Vt.status_gen`` when ``status`` was read."""
    var _claude_tracker: ClaudeStateTracker
    """Smooths the Claude-state classification across paints so that a
    single unrecognized spinner-glyph frame doesn't flip the title bar
    from ``working`` to ``waiting``. See ``ClaudeStateTracker`` for
    the smoothing contract."""
    var _claude_title_state: ClaudeState
    """Last Claude state computed by ``tick``'s attention pass. ``paint``
    reads this for the title instead of re-scanning the grid tail and
    re-classifying — ``tick`` already does that work each frame (the loop
    runs ``tick`` before ``paint``). Seeded to ``CLAUDE_NONE`` so the
    title is the plain shell default until the first classification."""
    var _attention_armed: Bool
    """True once a ``CLAUDE_WORKING`` state has been seen by ``tick``.
    When an armed pane settles into ``waiting`` / ``clean`` / ``none``
    (turn finished, permission prompt, or Claude exited), an attention
    event fires and the flag disarms. ``CLAUDE_ACTIVE`` (indeterminate
    mid-conversation) neither fires nor disarms, so a brief
    working→active→waiting wobble still produces exactly one event."""
    var _done_pending: Bool
    """True while a done-worthy state is being debounced — we've seen
    ``waiting`` / ``clean`` / ``none`` on an armed pane but haven't yet
    held it for ``_DONE_DEBOUNCE_MS``. A ``working`` flare clears it
    (Claude resumed; the dropout was transient)."""
    var _done_candidate_ms: Int
    """Monotonic-ms reading when ``_done_pending`` was raised. The
    attention event fires once ``now_ms`` is at least
    ``_DONE_DEBOUNCE_MS`` past this. Meaningless when
    ``_done_pending`` is False."""
    var _claude_paste: String
    """Text queued by ``send_to_claude`` until Claude is reading input."""
    var _claude_paste_deadline_ms: Int
    """When an undelivered ``_claude_paste`` is given up on."""
    var _claude_seen_ms: Int
    """When ``tick`` first saw Claude on screen since it last wasn't, 0
    while it isn't."""
    var attention_events: Int
    """Count of attention-worthy Claude transitions since the host
    last drained via ``take_attention``. The macOS host turns these
    into a Dock bounce + badge when the app isn't frontmost; the
    terminal frontend currently ignores them."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.visible = False
        self.dock = PanelDock(preferred_height=14)
        # Window-style ``[■]`` close button at the top-LEFT, routed
        # back to the host as ``TERMINAL_PANE_CLOSE`` through the same
        # ``pending_command_id`` slot the title-command strip uses.
        self.dock.close_button_id = TERMINAL_PANE_CLOSE
        self.focused = False
        self.pty = PtyProcess()
        # Initial 80×24 is the universal default — programs spawned
        # before the first paint compute their layout off this; the
        # first paint resizes to the actual body dimensions and
        # children get a SIGWINCH.
        self.vt = Vt(80, 24)
        self.selection = GridSelection()
        self.scroll_bar = ScrollBarArea()
        self.cwd = String("")
        self.startup_command = String("")
        self.tmux_session = String("")
        self.tmux_project = String("")
        self.tmux_create = True
        self.run_target = String("")
        self.run_env = List[String]()
        self.tests = False
        self.results = TestResultsView()
        self.chat = ClaudeView()
        self._offered_chat = False
        self.run_exited = False
        self.run_exit_status = String("")
        self._run_exit_event = False
        self._run_scan_after_ms = 0
        self._run_rescan = True
        self._last_links = List[OutputLink]()
        self.link_click = LinkLatch()
        self.status = ProgramStatus.empty()
        self._status_gen = 0
        self._claude_tracker = ClaudeStateTracker()
        self._claude_title_state = CLAUDE_NONE
        self._attention_armed = False
        self._done_pending = False
        self._done_candidate_ms = 0
        self._claude_paste = String("")
        self._claude_paste_deadline_ms = 0
        self._claude_seen_ms = 0
        self.attention_events = 0

    # --- chrome forwarders ---------------------------------------------

    def consume_command_id(mut self) -> String:
        return self.dock.consume_command_id()

    def consume_open_request(mut self) -> Tuple[String, Int]:
        """``(path, line)`` (1-based) of a freshly clicked traceback link
        in a run pane, or ``("", 0)``; clears it."""
        if self.is_chat():
            return self.chat.link_click.take_file()
        return self.link_click.take_file()

    def consume_open_url(mut self) -> String:
        """A freshly clicked URL in a run pane, or ""; clears it."""
        if self.is_chat():
            return self.chat.link_click.take_url()
        return self.link_click.take_url()

    # --- lifecycle -----------------------------------------------------

    def open(mut self):
        """Show the pane and start the shell if needed. Idempotent —
        a second open with the pane already up just refocuses it.
        Called from the menu / hotkey toggle on Desktop."""
        self.visible = True
        self.focused = True
        try:
            self.ensure_started()
        except e:
            # No log to write the error into anymore — the Vt grid is
            # the only output surface. Inject a status line so the
            # user sees what went wrong instead of an empty pane.
            self.vt.feed_string(
                String("[terminal] failed to start shell: ") + String(e)
                + String("\r\n"),
            )

    def close(mut self):
        """Hide the pane and terminate the shell — or, for a tmux pane,
        detach from its session, which keeps running. The grid content is
        preserved (Vt state is intact) so re-opening shows what was on
        screen."""
        self.visible = False
        self.focused = False
        self.pty.terminate()
        if self.is_chat():
            if len(self.tmux_project.as_bytes()) == 0:
                # No project to come back to it with.
                self.chat.session.stop()
            self.chat.session.detach()

    def start_chat(mut self, project: String, cwd: String, resume: String = String("")):
        """Make this a chat pane, on a new session: going on from Claude's
        ``resume`` when that isn't empty. Before ``open``."""
        self.tmux_project = project
        self.chat.session.dir = new_claude_session_dir()
        self.chat.session.project = project
        self.chat.session.cwd = cwd
        self.chat.session.resume = resume

    def attach_chat(mut self, project: String, dir: String):
        """Make this a chat pane on the session in ``dir``."""
        self.tmux_project = project
        self.chat.session.dir = dir
        self.chat.session.project = project

    def is_chat(self) -> Bool:
        return len(self.chat.session.dir.as_bytes()) > 0

    def store_dock(self):
        """Record a chat's placement with its session."""
        store_claude_dock(
            self.chat.session.dir, dock_spec(self.dock.edge, self.dock.home_edge),
            self.dock.auto_hide,
        )

    def is_tmux(self) -> Bool:
        return len(self.tmux_session.as_bytes()) > 0

    def kill_session(mut self):
        """End the tmux session behind the pane — the user closed the pane,
        as opposed to the app detaching on quit. No-op for a plain shell."""
        if self.is_chat():
            self.chat.session.stop()
        if self.is_tmux():
            tmux_kill_session(self.tmux_session)
        # The session's report goes with it; a detach (``release`` alone)
        # keeps it for the re-attach.
        self.results.discard()

    def release(mut self):
        """Free the emulator. ``close`` keeps it so a re-open shows the old
        screen; this is for when the pane itself goes away (its close
        button, or ``Desktop.shutdown``). Call ``close`` first."""
        self.vt.release()
        if not self.is_tmux():
            # A tmux shell's report stays for the re-attach, as the
            # session does; ``kill_session`` deletes it.
            self.results.discard()

    def _shell_report_env(mut self, fresh: Bool) -> List[String]:
        """Point a shell pane's report at its file and return the
        ``K=V`` environment that makes the runs in the shell report
        there (``reporting_env``). A tmux shell's file is named after its
        session, so a pane re-attached to one that outlived the app reads
        it again (``fresh`` False); a plain shell's is new each start."""
        var path: String
        if self.is_tmux():
            path = session_test_report_path(self.tmux_session)
        else:
            path = new_test_report_path(String("term-"))
        if fresh:
            self.results.start(path, one_run=True)
        else:
            self.results.attach(path, one_run=True)
        return reporting_env(path, pytest_plugin_dir())

    def ensure_started(mut self) raises:
        """Spawn the shell if not already running.

        Honors ``$SHELL`` when set (most users want their login
        shell's environment), falling back to ``/bin/sh`` if not.
        With a real pty the child sees ``isatty(0) == True`` so rc
        files run normally — we can pass the shell to itself without
        worrying about shell-specific flags."""
        if self.is_chat():
            if not self.chat.session.stream.is_active():
                self.chat.session.start()
            return
        if self.pty.alive and self.pty.pid > 0:
            return
        if self.is_tmux():
            var tmux = tmux_binary()
            var socket = tmux_socket_path()
            if len(tmux.as_bytes()) > 0 and len(socket.as_bytes()) > 0:
                prepare_tmux_socket_dir(socket)
                var env = self.run_env.copy()
                if not self.is_run():
                    env = self._shell_report_env(self.tmux_create)
                _add_pane_env(env)
                # tmux sends what is on the screen when the client
                # attaches (``TmuxControl``), so the old screen goes.
                self.vt.reset()
                self.pty = PtyProcess.spawn(
                    tmux_attach_argv(
                        tmux, socket, self.tmux_session, self.tmux_create,
                        self.cwd, self.tmux_project, self.startup_command,
                        self.vt.cols(), self.vt.rows(),
                        self.run_target, env, self.tests,
                        dock_spec(self.dock.edge, self.dock.home_edge),
                        self.dock.auto_hide,
                    ),
                    cwd=self.cwd, cols=self.vt.cols(), rows=self.vt.rows(),
                )
                self.pty.tmux = TmuxControl.attach(
                    self.tmux_session, self.vt.cols(), self.vt.rows(),
                )
                self.tmux_create = False
                return
            # tmux went away (uninstalled, $HOME unset): a plain shell.
            self.tmux_session = String("")
        var shell = getenv_value(String("SHELL"))
        if len(shell.as_bytes()) == 0:
            shell = String("/bin/sh")
        var argv = List[String]()
        var env = self._shell_report_env(True)
        _add_pane_env(env)
        if len(env) > 0:
            argv.append(String("/usr/bin/env"))
            argv.extend(env^)
        argv.append(shell)
        # ``-l`` would make the shell run as a login shell (sourcing
        # ~/.profile / ~/.zprofile). We deliberately don't — most users
        # already have an interactive ~/.zshrc / ~/.bashrc that does
        # what they want, and login mode adds startup latency.
        self.pty = PtyProcess.spawn(
            argv, cwd=self.cwd,
            cols=self.vt.cols(), rows=self.vt.rows(),
        )
        if len(self.startup_command.as_bytes()) > 0:
            # Queue the command on the shell's stdin. The bytes sit in
            # the pty input buffer until the shell finishes sourcing its
            # rc files and starts reading, so this runs after the
            # environment is fully set up. ``\r`` is what Enter sends on
            # a real terminal; the pty's cooked mode maps it to newline.
            self.pty.write_all(self.startup_command + String("\r"))

    def is_run(self) -> Bool:
        return len(self.run_target.as_bytes()) > 0

    def is_running(self) -> Bool:
        """A run pane whose process hasn't exited."""
        return self.is_run() and not self.run_exited

    def take_run_exit(mut self) -> Bool:
        """True once per exit of the run pane's process."""
        var fired = self._run_exit_event
        self._run_exit_event = False
        return fired

    def _note_run_start(mut self):
        self.run_exited = False
        self.run_exit_status = String("")
        self._run_exit_event = False
        self._run_scan_after_ms = monotonic_ms() + _RUN_EXIT_GRACE_MS
        self._run_rescan = True

    def _showing_results(self) -> Bool:
        """A tests pane's body is the results view once the runner
        reports; the terminal until then, and for one that never does."""
        return self.tests and self.results.report.reporting()

    def respawn(mut self):
        """A run pane's Restart: the same command again, in the same
        session (``respawn-pane -k``), with the environment it was created
        with — which also holds after a re-attach, when ``run_env`` is
        empty."""
        if self.tests:
            # The same report file, started over.
            var path = self.results.report.path
            self.results.start(path)
        tmux_respawn(self.tmux_session)
        # tmux starts the pane over on a clear screen; so does its
        # emulator here (only output reaches it, not tmux's screen).
        self.vt.reset()
        self._note_run_start()

    def stop(mut self):
        """Ctrl-C a run pane's process. The pane stays, showing the
        output and the exit line."""
        if self.is_running():
            tmux_stop(self.tmux_session)

    def restart(mut self):
        """Kill the current shell and spawn a fresh one. Useful when
        the shell ends up in a wedged state. A tmux pane gets a fresh
        session under the same name."""
        self._note_run_start()
        self.pty.terminate()
        if self.is_tmux():
            tmux_kill_session(self.tmux_session)
            self.tmux_create = True
        # Wipe the grid, scrollback and modes so the new session starts
        # clean (a full reset, as ``ESC c`` would do).
        self.vt.reset()
        try:
            self.ensure_started()
        except e:
            self.vt.feed_string(
                String("[terminal] failed to restart shell: ") + String(e)
                + String("\r\n"),
            )

    # --- scrollback ----------------------------------------------------

    def _view(self) -> Vt:
        """The emulator on screen. A handle, so scrolling the result
        scrolls the pane."""
        return self.vt

    def _scrollback(self) -> Int:
        """Rows above the screen, for the scroll bar."""
        return self.vt.scrollback_rows()

    def _child_tracks_mouse(self) -> Bool:
        """Whether mouse events go to the program rather than to selection
        and scrolling. A tmux pane's emulator sees the program's own
        output, mouse modes included, so this holds for it too."""
        return self.vt.tracks_mouse()

    def scroll_view_by(mut self, delta: Int):
        """Scroll ``delta`` rows into history (negative: toward the live
        screen). A full-screen program's alternate screen has none."""
        self.vt.scroll_view_by(delta)

    def _drag_scroll(mut self):
        """Scroll under a selection drag held past the top or bottom
        edge, a step a tick, so the selection can outgrow the view."""
        var rows = self.selection.edge_scroll(monotonic_ms())
        if rows == 0:
            return
        self.scroll_view_by(rows)
        self.selection.redrag(self._view())

    def clear(mut self):
        """Wipe the visible grid. Doesn't kill the shell — equivalent
        to pressing Ctrl+L in most shells (and what the user expects
        from a Clear button)."""
        self.vt.feed_string(String("\x1b[H\x1b[2J"))

    # --- per-tick drain ------------------------------------------------

    def output_pending(self) -> Bool:
        """The pty has bytes (or an EOF) ``tick`` hasn't read yet."""
        if self.is_chat():
            return self.chat.session.output_pending()
        return self.pty.output_pending()

    def tick(mut self):
        """Drain whatever's on the pty master right now and feed it
        into the emulator. Called by ``Desktop`` each frame so output
        appears live without the user pressing a key. Also flushes
        any DSR/DA/clipboard side-effects the parse may have queued."""
        if self.is_chat():
            self.chat.session.tick()
            self.attention_events += self.chat.session.attention_events
            self.chat.session.attention_events = 0
            return
        self.results.poll()
        self._drag_scroll()
        if not self.pty.alive or self.pty.master_fd < 0:
            return
        self.pty.flush()
        var drained = drain_pty(self.pty, self.vt)
        var total = drained[0]
        if drained[1]:
            # EOF from the slave side closing — the child is gone (the
            # user typed ``exit``, or the shell died). Tear it down here
            # rather than just latching ``alive`` False: nothing else
            # will. ``close`` runs only when the user closes the pane, and
            # the next ``ensure_started`` overwrites this ``PtyProcess``
            # wholesale — either way the master fd and the unreaped child
            # would be unreachable. ``terminate`` skips the SIGTERM now
            # that ``alive`` is False and does the reap + close.
            self.pty.alive = False
            self.pty.terminate()
        # Drain emulator side-effects:
        #   * DSR / DA replies, OSC-with-reply → bytes back to child.
        #   * OSC 52 clipboard writes → system clipboard.
        # Without this, prompts that probe (oh-my-zsh / starship) stall,
        # and ``vim`` / ``tmux`` yank to clipboard silently drops.
        flush_vt_side_effects(self.pty, self.vt)
        if self.is_running() and (total > 0 or self._run_rescan):
            self._scan_run_exit()
        # Attention detection lives here (not in ``paint``) so it keeps
        # running while the pane is minimized or the window is occluded —
        # the whole point is alerting a user who is looking elsewhere.
        # Classification is skipped when nothing arrived and we're not
        # armed: entering ``working`` requires new output, so an idle
        # shell costs nothing; while armed we must keep polling because
        # the tracker's working-stickiness can expire with no new bytes.
        self._poll_status()
        # A program that reports its status (``_poll_status``) isn't
        # guessed at from the screen.
        if not self.status.present() and (total > 0 or self._attention_armed):
            var now = monotonic_ms()
            var state = self._claude_tracker.classify(self.vt.tail_rows(20), now)
            # Cache for ``paint`` to read as the title — same scan/classify
            # it would otherwise redo each frame. When this branch is
            # skipped (idle shell, not armed) the tail is unchanged so the
            # previously-cached state is still current.
            self._claude_title_state = state
            self._note_claude_state(state, now)
        self._deliver_claude_paste()

    def _poll_status(mut self):
        """Pick up a new program status report and ping the user when it
        stops or needs them. A ``done`` that has been seen (the pane has
        the focus) reads as waiting."""
        var gen = self.vt.status_gen()
        if gen != self._status_gen:
            self._status_gen = gen
            var previous_state = self.status.state
            self.status = self.vt.program_status()
            var current_state = self.status.state
            if current_state != previous_state and self.status.wants_user() and (
                current_state != ProgramState.idle or previous_state == ProgramState.working
            ):
                self.attention_events += 1
            if self.status.present():
                self._attention_armed = False
                self._done_pending = False
            else:
                # Back to the screen scrape: re-classify from scratch.
                self._claude_title_state = CLAUDE_NONE
                self._claude_tracker = ClaudeStateTracker()
        if self.focused and self.status.state == ProgramState.done:
            self.status.state = ProgramState.idle
        if self.status.present() and self.status.is_claude():
            self._claude_title_state = (
                CLAUDE_WORKING if self.status.state == ProgramState.working
                else CLAUDE_WAITING
            )

    def claude_state(self) -> ClaudeState:
        """What this pane shows of Claude Code (per the last ``tick``)."""
        if self.is_chat():
            return CLAUDE_WORKING if self.chat.session.busy else CLAUDE_WAITING
        return self._claude_title_state

    def task_claude(self) -> TaskClaude:
        """What this pane's Claude is doing, for a task's state: from its
        status reports (OSC 7501) when it sends them — which tell blocked
        and failed apart — else from its title."""
        if self.is_chat():
            return self.chat.session.task_claude()
        if self.status.present() and self.status.is_claude():
            if self.status.state == ProgramState.blocked:
                return TaskClaude.blocked
            if self.status.state == ProgramState.error:
                return TaskClaude.failed
            if self.status.state == ProgramState.working:
                return TaskClaude.working
            return TaskClaude.idle
        var st = self._claude_title_state
        if st == CLAUDE_WORKING:
            return TaskClaude.working
        if st != CLAUDE_NONE:
            return TaskClaude.idle
        return TaskClaude.none

    def claude_running(self) -> Bool:
        """Claude Code is on screen in this pane (per the last ``tick``)."""
        if self.is_chat():
            return not self.chat.session.gone
        return self._claude_title_state != CLAUDE_NONE

    def send_to_claude(mut self, text: String):
        """Paste ``text`` into Claude's prompt — now if it's reading input,
        otherwise as soon as it is (a pane just started with ``claude``
        is still a shell for the first second or two). Given up on after
        ``_CLAUDE_PASTE_TIMEOUT_MS``."""
        if self.is_chat():
            self.chat.draft.insert(text)
            return
        self._claude_paste = text
        self._claude_paste_deadline_ms = (
            monotonic_ms() + _CLAUDE_PASTE_TIMEOUT_MS
        )
        self._deliver_claude_paste()

    def _deliver_claude_paste(mut self):
        if len(self._claude_paste.as_bytes()) == 0:
            return
        var now = monotonic_ms()
        if not self.claude_running():
            self._claude_seen_ms = 0
            if now > self._claude_paste_deadline_ms:
                self._claude_paste = String("")
            return
        if self._claude_seen_ms == 0:
            self._claude_seen_ms = now
        # Claude's prompt turns bracketed paste on once it reads input;
        # the delay covers a build (or a tmux client) that never says so.
        if not self.vt.bracketed_paste() \
                and now - self._claude_seen_ms < _CLAUDE_READY_GRACE_MS:
            return
        paste_to_pty(self.pty, self.vt, self._claude_paste)
        self._claude_paste = String("")

    def _scan_run_exit(mut self):
        """Look for the ``[<target> exited with …]`` line (see
        ``run_exit_line_prefix``). Runs on new output, and once more after the
        grace window — a run that exits before then may print nothing
        afterwards."""
        var now = monotonic_ms()
        if now < self._run_scan_after_ms:
            return
        self._run_rescan = False
        var prefix = run_exit_line_prefix(self.run_target)
        var rows = self.vt.tail_rows(self.vt.rows())
        for row_index in range(len(rows) - 1, -1, -1):
            var row = String(rows[row_index].strip())
            if not row.startswith(prefix) or not row.endswith("]"):
                continue
            var bytes = row.as_bytes()
            var prefix_length = len(prefix.as_bytes())
            self.run_exit_status = String(
                StringSpan(unsafe_from_utf8=bytes[prefix_length:len(bytes) - 1])
            )
            self.run_exited = True
            self._run_exit_event = True
            return

    def _note_claude_state(mut self, state: ClaudeState, now_ms: Int):
        """Arm on ``working``; fire one attention event when an armed
        pane reaches ``waiting`` (turn finished / permission prompt),
        ``clean`` (cleared), or ``none`` (Claude exited — done).

        The done-worthy state is debounced by ``_DONE_DEBOUNCE_MS``:
        the first such state on an armed pane only starts the timer;
        the event fires only once the state has held for the whole
        window. A ``working`` flare inside the window cancels the
        pending done (Claude resumed — the dropout was a transient
        spinner-frame mis-read), so a working↔waiting wobble produces
        exactly one event per real turn instead of several. ``active``
        (indeterminate mid-conversation) neither fires, arms, nor
        cancels."""
        if state == CLAUDE_WORKING:
            self._attention_armed = True
            self._done_pending = False
            return
        if not self._attention_armed:
            return
        if state == CLAUDE_WAITING or state == CLAUDE_CLEAN \
                or state == CLAUDE_NONE:
            if not self._done_pending:
                self._done_pending = True
                self._done_candidate_ms = now_ms
                return
            if now_ms - self._done_candidate_ms >= _DONE_DEBOUNCE_MS:
                self.attention_events += 1
                self._attention_armed = False
                self._done_pending = False

    def take_attention(mut self) -> Int:
        """Drain and return the pending attention-event count."""
        var n = self.attention_events
        self.attention_events = 0
        return n

    def notify_focus_change(mut self, focused: Bool):
        """Forward the host's focus-in / focus-out to the child when
        the child has enabled focus reporting (``?1004h``). Called by
        ``Desktop`` on ``EVENT_FOCUS_IN/OUT``. The reply is queued in
        the Vt and flushed on the next ``tick``."""
        self.vt.notify_focus_change(focused)

    # --- title strip + chrome commands ---------------------------------

    def build_commands(self) -> List[TitleCommand]:
        """Title-row strip — Clear and Restart. Close lives in the
        dock's own ``[■]`` button at the top-LEFT (see
        ``PanelDock.close_button_id``); both routes dispatch
        through the host on ``TERMINAL_PANE_CLOSE``."""
        var out = List[TitleCommand]()
        if self.is_run():
            out.append(TitleCommand(String("[■ Stop]"), _TERMINAL_STOP))
            out.append(TitleCommand(String("[↻ Restart]"), _TERMINAL_RESTART))
            return out^
        if self.is_chat():
            out.append(TitleCommand(String("[Rename]"), TERMINAL_PANE_RENAME_CHAT))
            out.append(TitleCommand(
                String("[Open in terminal]"), TERMINAL_PANE_FROM_CHAT,
            ))
            return out^
        if self._offered_chat:
            out.append(TitleCommand(String("[Chat]"), TERMINAL_PANE_TO_CHAT))
        out.append(TitleCommand(String("[Clear]"), _TERMINAL_CLEAR))
        out.append(TitleCommand(String("[Restart]"), _TERMINAL_RESTART))
        return out^

    def handle_command(mut self, id: String) -> Bool:
        """Dispatch a title-command id that the host pulled off
        ``consume_command_id``. Returns True if handled."""
        if id == _TERMINAL_CLEAR:
            self.clear()
            return True
        if id == _TERMINAL_RESTART:
            if self.is_run():
                self.respawn()
            else:
                self.restart()
            return True
        if id == _TERMINAL_STOP:
            self.stop()
            return True
        return False

    # --- paint ---------------------------------------------------------

    def test_source_label(self) -> String:
        """What the Tests panel calls a run this pane's shell reported
        (``Desktop._mirror_test_runs``)."""
        if self._claude_title_state != CLAUDE_NONE:
            return String("Claude")
        return String("Terminal")

    def header_title(self) -> String:
        """The header's title: Claude's state, else the OSC title the child
        set, else "Terminal". A run pane says which target, and whether it
        exited."""
        if self.is_chat():
            var state = String("ready")
            var claude = self.chat.session.task_claude()
            if claude == TaskClaude.none:
                state = String("ended")
            elif claude == TaskClaude.blocked:
                state = String("needs you")
            elif claude == TaskClaude.working:
                state = String("working")
            elif claude == TaskClaude.failed:
                state = String("failed")
            var name = self.chat.session.name
            return (name if len(name.as_bytes()) > 0 else String("Claude chat")) \
                + String(" · ") + state
        if self.tests:
            return tests_title(self.run_exited, self.run_exit_status) \
                + self.results.title_suffix()
        if self.is_run():
            var t = String("Run - ") + self.run_target
            if self.run_exited:
                t = t + String(" (exited: ") + self.run_exit_status + String(")")
            return t^
        var displayed_title = String("Terminal")
        var osc_title = self.vt.title()
        if len(osc_title.as_bytes()) > 0:
            displayed_title = osc_title
        # Claude state is classified once per frame by ``tick`` (which the
        # loop runs before ``paint``) and cached in ``_claude_title_state``;
        # reuse it here rather than rescanning the grid tail and
        # re-classifying.
        if self.status.present():
            return self.status.headline(displayed_title) \
                + self.results.title_suffix()
        var claude_state = self._claude_title_state
        if claude_state != CLAUDE_NONE:
            displayed_title = String("Claude · ") \
                + claude_state_label(claude_state)
        # The tests the shell runs (``_shell_report_env``).
        return displayed_title + self.results.title_suffix()

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        """Paint without a grammar registry, so a chat's code is only
        colored for this one frame's cost: for tests."""
        var registry = GrammarRegistry()
        self.paint(canvas, panel, registry)
        registry.release()

    def paint(mut self, mut canvas: Canvas, panel: Rect, mut registry: GrammarRegistry):
        if not self.visible or panel.is_empty():
            return
        var bg = Attr(WHITE, PANE_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        # A tests pane's toggle changes face with the view.
        # Only a tmux pane's Claude session can be told apart from others.
        var offers_chat = self.is_tmux() and not self.is_run() and self.claude_running()
        if len(self.dock.commands) == 0 or self.tests or offers_chat != self._offered_chat:
            self._offered_chat = offers_chat
            self.dock.commands = self.build_commands()
        # Title comes from (in order): Claude state when detected,
        # then the OSC title the child has set, then a static default.
        # Claude wins because users opening a Claude session care
        # more about its state than the shell's PS1-derived title.
        var displayed_title = self.header_title()
        var body = paint_dock_chrome(
            canvas, painter, panel, displayed_title,
            self.focused, self.dock, String("T"),
        )
        if body.is_empty():
            self.selection._last_body = Rect.empty()
            return
        if self.is_chat():
            if canvas.host_draws_chrome:
                canvas.add_host_item(HostItem(
                    HOST_CHAT, (body.a.x - canvas.origin.x) * SCALE_ONE,
                    (body.a.y - canvas.origin.y) * SCALE_ONE,
                    body.width() * SCALE_ONE, body.height() * SCALE_ONE,
                    False, self.focused, 0, 0, bg, 0, self.chat.session.dir,
                ))
                return
            self.chat.paint(canvas, body, self.focused, registry)
            return
        # Sync the emulator's grid size to the body. Anything other
        # than a no-op here ALSO needs to push the new winsize to the
        # child via TIOCSWINSZ so ``claude`` / ``vim`` / ``less``
        # redraw at the new size — without that they'd keep writing
        # at the old dimensions and the layout falls apart.
        # The right column is the scroll bar's, so it never covers output.
        var bar_area = body
        body = body_without_bar(canvas, body)
        # The grid is the body's size in the terminal font's cells, which
        # may be another size than the screen's.
        var dims = grid_size(canvas, body)
        var body_width = dims[0]
        var body_height = dims[1]
        if body_width <= 0 or body_height <= 0:
            self.selection._last_body = Rect.empty()
            return
        if body_width != self.vt.cols() or body_height != self.vt.rows():
            self.vt.resize(body_width, body_height)
            if self.pty.alive:
                _ = self.pty.set_winsize(body_width, body_height)
        self.selection.set_frame(canvas, body, body_width, body_height)
        if self._showing_results():
            # The results take the whole body, scroll-bar column included:
            # they bring their own bar.
            self.scroll_bar.hide()
            self._last_links = List[OutputLink]()
            paint_results_grid(
                canvas, bar_area, bg, self.results,
                self.is_running(), True, self.run_exited,
                _status_code(self.run_exit_status),
            )
            return
        self.results.hide()
        # Grid + selection overlay + cursor caret — shared with the test
        # pane via ``paint_grid``.
        var v = self._view()
        var grid = new_grid(body_width, body_height, bg)
        paint_grid(grid, v, self.selection, self.focused)
        self._last_links = List[OutputLink]()
        if self.is_run():
            self._paint_links(grid, v)
        place_grid(canvas, body, grid^)
        paint_scrollback_bar(
            canvas, painter, self.scroll_bar, bar_area, body, v,
            self._scrollback(),
        )

    def _paint_links(mut self, mut grid: Canvas, v: Vt):
        """Underline a run's traceback / ``path:N`` / URL spans in the
        grid and record them for clicks, as the test pane does — a test
        run or a server's traceback jumps to the source."""
        paint_grid_links(grid, v, self.selection._last_body.a, self._last_links)

    def pointer_shape(self, pos: Point) -> String:
        """The results view's resize cursor over (or while dragging) its
        divider; empty elsewhere. ``pos`` is a screen cell."""
        if not self.visible or not self._showing_results():
            return String("")
        return self.results.pointer_shape(pos)

    # --- copy / selection delegates ------------------------------------

    def selecting(self) -> Bool:
        """A drag that has to keep getting the mouse is in flight."""
        return self.chat.dragging() if self.is_chat() \
            else self.selection.selection_dragging

    def has_selection(self) -> Bool:
        if self.is_chat():
            return self.chat.has_selection()
        if self._showing_results():
            return self.results.has_selection()
        return self.selection.has_selection()

    def selected_text(self) -> String:
        if self.is_chat():
            return self.chat.selected_text()
        if self._showing_results():
            return self.results.selected_text()
        return self.selection.selected_text(self._view())

    def copy_selection_to_clipboard(self) -> Bool:
        if self.is_chat():
            return self.chat.copy_selection_to_clipboard()
        if self._showing_results():
            return self.results.copy_selection_to_clipboard()
        return self.selection.copy_to_clipboard(self._view())

    # --- mouse ---------------------------------------------------------

    def handle_mouse(
        mut self, screen_event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        return self._handle_mouse(screen_event, panel, allow_resize)

    def _handle_mouse(
        mut self, screen_event: Event, panel: Rect, allow_resize: Bool,
    ) -> Bool:
        var event = screen_event
        if event.kind != EVENT_MOUSE:
            return False
        # Chrome wins first — close button, resize edge, etc.
        var chrome_result = handle_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if chrome_result.consumed:
            if chrome_result.focus_request:
                self.focused = True
            return True
        if self.is_chat():
            if not self.chat.dragging() and not panel.contains(event.pos):
                if is_click_press(event):
                    self.focused = False
                return False
            if is_click_press(event):
                self.focused = True
            return self.chat.handle_mouse(event)
        var delta = scrollback_bar_delta(
            self.scroll_bar, event, self._view(), self._scrollback(),
        )
        if delta:
            self.focused = True
            self.scroll_view_by(delta.value())
            return True
        # The results view takes screen cells (it maps its own grid).
        if self._showing_results():
            return results_handle_mouse(
                self.results, event, panel.contains(event.pos), self.focused,
                self.link_click,
            )
        # From here on positions are the grid's (``grid_event``); the
        # panel test below still uses the screen's.
        var screen_pos = event.pos
        event = self.selection.grid_event(event)
        # In-flight drag selection keeps consuming events even past
        # the body edge so the user can drag-select fast without the
        # selection cutting off when they overshoot.
        if self.selection.continue_drag(self._view(), event):
            return True
        if not panel.contains(screen_pos):
            if is_click_press(event):
                self.focused = False
            return False
        # Wheel inside the body: if the child has enabled mouse
        # tracking we forward (apps like ``less`` interpret wheel as
        # cursor moves); otherwise it shifts the scrollback view. The
        # body-relative check above already excluded chrome rows.
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if not event.pressed:
                return True
            self.focused = True
            # A selection drag in flight is ours, so the wheel scrolls
            # under it and the selection grows past the view.
            if (event.mods & MOD_SHIFT) == 0 and not self.selection.selection_dragging \
                    and self._child_tracks_mouse():
                self._forward_mouse_to_pty(event, MOUSE_PRESS)
                return True
            self.scroll_view_by(wheel_rows(event))
            self.selection.redrag(self._view())
            return True
        # Press / release / motion. With tracking on and Shift not
        # held, route the event to the child instead of selection —
        # that's what every modern terminal does. Shift-drag is the
        # universal "I want to select, ignore the child's tracking"
        # override.
        var shift_held = (event.mods & MOD_SHIFT) != 0
        var tracked = self._child_tracks_mouse()
        var routes_to_child = not shift_held and tracked
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion:
            self.focused = True
            if routes_to_child:
                self._forward_mouse_to_pty(event, MOUSE_PRESS)
                return True
            # Option-click moves the cursor there, as in Terminal.app.
            if event.mods == MOD_ALT:
                var keys = cursor_keys_to_click(self.vt, self.selection, event.pos)
                if len(keys.as_bytes()) > 0:
                    self.selection.clear()
                    self.pty.write_all(keys)
                return True
            # A run's traceback link opens its file (a URL the browser)
            # rather than starting a selection.
            if self.link_click.click(self._last_links, event.pos):
                return True
            # Shift+click extends the selection to here — except in a
            # program that takes the mouse, where Shift is what makes the
            # click ours in the first place.
            self.selection.click(self._view(), event, shift_held and not tracked)
            return True
        if routes_to_child:
            # Release / motion / non-left presses. The encoder drops what
            # the child didn't ask for (plain hover when only 1000 is on).
            var action = MOUSE_PRESS
            if event.motion:
                action = MOUSE_MOTION
            elif event.button != MOUSE_BUTTON_NONE and not event.pressed:
                action = MOUSE_RELEASE
            self._forward_mouse_to_pty(event, action)
            return True
        return True

    def _forward_mouse_to_pty(mut self, event: Event, action: Int):
        """Encode a mouse ``Event`` in grid cells
        (``GridSelection.grid_event``; ``action`` a ``MOUSE_*``) via the
        shared view and write it to the pty master.
        No-op outside the body or when the child asked for no report."""
        var encoded = self.selection.encode_mouse_forward(self.vt, event, action)
        if len(encoded.as_bytes()) > 0:
            self.pty.write_all(encoded)

    # --- keys ----------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        if not self.focused:
            return False
        if self.is_chat():
            # Cmd+W closes the pane, as below.
            if event.key == UInt32(ord("w")) and event.mods == MOD_META:
                return False
            return self.chat.handle_key(event)
        if event.kind == EVENT_PASTE:
            # Bracketed paste (DECSET 2004): when the child has enabled
            # it, wrap the payload with ``ESC[200~`` / ``ESC[201~`` so
            # multi-line paste into shells / vim doesn't run each line
            # as a command. Without it the child sees the raw text and
            # treats embedded newlines as Enter.
            paste_to_pty(self.pty, self.vt, event.text)
            return True
        if event.kind != EVENT_KEY:
            return False
        # Decline Cmd+W so it isn't encoded to the shell — it falls
        # through to the global window:close binding, which closes the
        # focused pane (see Desktop's WINDOW_CLOSE handler).
        if event.key == UInt32(ord("w")) and event.mods == MOD_META:
            return False
        # ESC is the program's (vi, less, fzf, Claude Code all need it),
        # as in any terminal: the pane's max → normal → min ladder stays
        # on the mouse and the pane hotkey.
        if event.key == KEY_ESC and event.mods == MOD_NONE:
            self.pty.write_all(String("\x1b"))
            return True
        if self._showing_results() and self.results.handle_key(event):
            return True
        if (event.key == KEY_PAGEUP or event.key == KEY_PAGEDOWN) \
                and (event.mods & MOD_SHIFT) != 0:
            var page = self.vt.rows() - 2
            self.scroll_view_by(page if event.key == KEY_PAGEUP else -page)
            return True
        return forward_key_to_pty(self.pty, self.vt, self.selection, event)


comptime _CLAUDE_CLASSIC_ENV = "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"


def _add_pane_env(mut env: List[String]):
    """What every pane's programs get in their environment, on top of
    ``env``. Claude Code keeps its classic renderer: its fullscreen one
    (the alternate screen) doesn't work well in a pane. A value the user
    set themselves wins."""
    if len(getenv_value(String(_CLAUDE_CLASSIC_ENV)).as_bytes()) == 0:
        env.append(String(_CLAUDE_CLASSIC_ENV) + String("=1"))


def _status_code(status: String) -> Int:
    """A run's printed exit status as a number (-1 if it isn't one)."""
    try:
        return Int(status)
    except:
        return -1
