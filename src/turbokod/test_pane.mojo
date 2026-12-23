"""Bottom-docked test runner pane: pytest on a real pty, rendered
through the ``Vt`` emulator.

Unlike the run/debug pane (``DebugPane``, pipe-backed ``TextLog``), the
test child runs on a controlling pty (``PtyProcess`` → ``tk_pty_spawn``)
so it sees ``isatty(0) == True``: pytest auto-detects color, sizes its
output to the actual pane width (and reflows on a SIGWINCH when the pane
is resized), and its live progress line — which uses ``\\r`` + erase
sequences a plain ``TextLog`` can't interpret — renders correctly
because the ``Vt`` emulator handles those.

The grid view (paint, selection, copy, scrollback, key→pty / mouse→pty
encoding) is the same machinery the shell terminal uses, shared via
``terminal_view.GridSelection`` + ``paint_grid``. On top of that the
pane adds the test-runner concerns the shell terminal doesn't have:
spawning a fixed command, surfacing the child's exit code in the title,
clickable ``File "<path>", line N`` / ``<path>:<N>`` traceback links,
and a Stop / Re-run / Clear command strip.

A run also reports into a ``TestReport`` (``test_report.mojo``) when its
runner speaks that protocol — the bundled pytest plugin does. The title then
shows the progress, and the body is a ``TestResultsView`` instead of the
terminal grid; a run whose runner doesn't report keeps the grid. The
child keeps running on the pty either way.

The pane can also show a run that reports from elsewhere — a git hook
under the git view, a pytest in a terminal pane (``mirror``): its results,
copied from that run's ``TestReport`` each time it changes, with no child of
the pane's own. A run of its own ends that.

UI intents flow back to ``Desktop`` through the same pattern as the
other panes: ``consume_command_id`` for chrome clicks and
``consume_open_request`` for a clicked traceback link, both polled and
cleared by the host each tick.
"""

from std.collections.list import List

from .canvas import Canvas
from .colors import Attr, PANE_BG, WHITE
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, EVENT_PASTE, KEY_ESC, MOD_META, MOD_NONE,
    MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .output_links import LinkLatch, OutputLink
from .painter import Painter
from .posix import close_fd, exit_code_from_status, monotonic_ms, poll_exit
from .pty import PtyProcess
from .test_report import reporting_env, TestReport
from .test_results import (
    TestResultsView, tests_title,
)
from .scrollbar import ScrollBarArea
from .terminal_view import (
    body_without_bar, drain_pty, flush_vt_side_effects, forward_key_to_pty,
    grid_size, GridSelection, is_click_press, new_grid, paint_grid, paint_grid_links,
    paint_results_grid, paint_scrollback_bar, place_grid, paste_to_pty,
    results_handle_mouse, scrollback_bar_delta,
    wheel_rows,
)
from .vt import Vt
from .window import (
    PanelDock, TitleCommand,
    handle_dock_chrome_mouse, handle_dock_esc,
    paint_dock_chrome,
)


comptime TEST_STOP          = String("test:stop")
comptime TEST_RERUN         = String("test:rerun")
comptime TEST_CLEAR_OUTPUT  = String("test:clear_output")
comptime TEST_PANE_CLOSE    = String("test:pane_close")
"""Pending-command ids dispatched to the host. ``TEST_PANE_CLOSE`` is the
window-style ``[■]`` close button; the others are the title strip.
Defined here (the pane owns its command vocabulary) and imported by
``Desktop`` for the dispatch side."""


struct TestPane(Copyable, Movable):
    """Test runner output pane backed by a pty + ``Vt`` emulator."""
    var visible: Bool
    var focused: Bool
    var dock: PanelDock

    var pty: PtyProcess
    """The test child on a controlling pty. Spawned by ``run``; a closed
    process is left as an inert sentinel until the next ``run``."""
    var vt: Vt
    """Terminal emulator state — the pane body is this grid, top-left
    anchored. Resized (+ ``pty.set_winsize``) whenever the body rect
    changes so pytest reflows to the pane width; the emulator reflows the
    output already on screen, so a shrink-then-grow loses nothing even
    after the child has exited."""
    var selection: GridSelection
    """Mouse selection over the grid, shared with the shell terminal."""

    # --- run state -----------------------------------------------------
    var started: Bool
    """True from the first ``run`` until the pane is reset. With
    ``exited`` it forms the lifecycle: not-started → running → exited."""
    var exited: Bool
    var exit_code: Int
    var _eof: Bool
    """Latched once a read returns EOF (child closed its end). We then
    poll ``waitpid`` over subsequent ticks until it reports the exit
    status — EOF on the master can momentarily precede the child's
    actual exit."""

    # --- link bookkeeping (rebuilt each paint) -------------------------
    var _last_links: List[OutputLink]
    var link_click: LinkLatch   # a clicked link (file or URL) for the host

    # --- live results ---------------------------------------------------
    var results: TestResultsView
    """The run's live report and its view."""
    var mirror_label: String
    """What the shown run is, while it's one from elsewhere (``mirror``):
    "git commit", "Terminal". Empty while the pane shows its own."""
    var mirror_source: String
    """The mirrored run's report file: which run it is."""
    var _mirror_generation: Int
    """The mirrored report's ``generation`` when it was last copied."""
    var scroll_bar: ScrollBarArea
    """The scrollback's bar down the body's right edge."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.visible = False
        self.focused = False
        self.dock = PanelDock(preferred_height=14)
        self.dock.close_button_id = TEST_PANE_CLOSE
        self.pty = PtyProcess()
        # Initial 80×24 — the first paint resizes to the real body and
        # the child gets a SIGWINCH. A run before the first paint spawns
        # at this size and reflows on the next frame.
        self.vt = Vt(80, 24)
        self.selection = GridSelection()
        self.started = False
        self.exited = False
        self.exit_code = 0
        self._eof = False
        self._last_links = List[OutputLink]()
        self.link_click = LinkLatch()
        self.results = TestResultsView()
        self.mirror_label = String("")
        self.mirror_source = String("")
        self._mirror_generation = -1
        self.scroll_bar = ScrollBarArea()


    # --- chrome forwarders ---------------------------------------------

    def consume_command_id(mut self) -> String:
        return self.dock.consume_command_id()

    def consume_open_request(mut self) -> Tuple[String, Int]:
        """Returns ``(path, line)`` (1-based) for a freshly clicked
        traceback link, or ``("", 0)`` when nothing is pending. The host
        calls ``open_file_at`` with ``line - 1`` (0-based rows)."""
        return self.link_click.take_file()

    def consume_open_url(mut self) -> String:
        """Return a freshly clicked output URL (and clear the latch), or
        ``""`` when nothing is pending. The host hands it to ``open_url``."""
        return self.link_click.take_url()

    def running(self) -> Bool:
        return self.started and not self.exited

    def mirroring(self) -> Bool:
        """The pane shows a run from elsewhere (``mirror``)."""
        return len(self.mirror_label.as_bytes()) > 0

    def mirror(
        mut self, source: String, var report: TestReport, label: String,
    ) -> Bool:
        """Show ``report``, a run reporting into ``source`` from elsewhere,
        as it is now. Called again each time it changes; a different
        source, or the same one starting over, is a new run (the view
        forgets its selection, and ``generation`` moves on so a native
        host fetches it whole). True for a new run."""
        var new_run = not self.mirroring() or source != self.mirror_source \
            or report.generation != self._mirror_generation
        var generation = self.results.report.generation
        if new_run:
            generation += 1
        var source_generation = report.generation
        # Not ours: nothing here may read or delete the source's file.
        report.path = String("")
        report.generation = generation
        if new_run:
            self.results.show(report^)
        else:
            self.results.report = report^
        self.mirror_label = label
        self.mirror_source = source
        self._mirror_generation = source_generation
        return new_run

    def _showing_results(self) -> Bool:
        """The body is the results view once the runner reports (the
        terminal grid until then, and for a runner that never does); and
        always for a mirrored run, which has no output of the pane's."""
        return self.mirroring() or self.results.report.reporting()

    def _end_mirror(mut self):
        self.mirror_label = String("")
        self.mirror_source = String("")
        self._mirror_generation = -1

    # --- lifecycle -----------------------------------------------------

    def run(
        mut self, program: String, args: List[String], cwd: String,
        report_path: String = String(""),
        pytest_plugin: String = String(""),
    ) raises:
        """Spawn ``program`` + ``args`` on a fresh pty in ``cwd``. Kills
        any prior child first and resets the grid. The child sees a real
        TTY, so no ``--color=yes`` / ``COLUMNS`` plumbing is needed.

        With a ``report_path`` the child gets ``TEST_REPORT_URL``
        pointing at it (and, with ``pytest_plugin``, what loads the bundled
        pytest plugin — see ``reporting_env``), set through ``env`` so the
        ``$`` banner still shows just the command."""
        self.pty.terminate()
        self._end_mirror()
        self.results.start(report_path)
        # A blank grid at the current size (the last paint sized it to the
        # pane; a never-painted pane keeps 80×24 and reflows on the first
        # frame).
        self.vt.reset()
        self.selection.clear()
        self.exited = False
        self._eof = False
        self.exit_code = 0
        self.started = True
        var cmd = program
        for ref argument in args:
            cmd = cmd + String(" ") + argument
        # Echo the command as a banner — a pty child doesn't echo its own
        # argv, and the user wants to see what ran.
        self._emit(String("$ ") + cmd + String("\r\n"))
        var argv = List[String]()
        var env = reporting_env(report_path, pytest_plugin)
        if len(env) > 0:
            argv.append(String("/usr/bin/env"))
            for ref variable in env:
                argv.append(variable)
        argv.append(program)
        for ref argument in args:
            argv.append(argument)
        self.pty = PtyProcess.spawn(
            argv, cwd=cwd, cols=self.vt.cols(), rows=self.vt.rows(),
        )

    def stop(mut self):
        """Stop button / explicit stop: SIGTERM the child and pin the
        pane into the exited state so the output stays readable."""
        if self.running():
            self.pty.terminate()
            self._emit(String("\r\n[tests stopped]\r\n"))
            self.exited = True
            self.exit_code = 128 + 15  # SIGTERM, matches exit_code_from_status

    def close(mut self):
        """Hide the pane and kill any in-flight child. Resets the
        lifecycle so ``running()`` reads False (the host drives
        visibility off ``running() or held``)."""
        self.visible = False
        self.focused = False
        self.pty.terminate()
        self.started = False
        self.exited = False

    def release(mut self):
        """Free the emulator and delete the report file, for
        ``Desktop.shutdown``. ``close`` keeps both: the pane is a fixture
        of the window and its output stays readable across a close and
        re-open."""
        self.vt.release()
        self.results.discard()

    def clear(mut self):
        """Wipe the grid (Clear button). Doesn't kill a running child —
        new output keeps streaming into the blank grid."""
        self.vt.reset()
        self.selection.clear()

    # --- per-tick drain ------------------------------------------------

    def drag_scroll(mut self):
        """Scroll under a selection drag held past the top or bottom
        edge, a step a frame, so the selection can outgrow the view.
        Apart from ``tick``: a finished run's output is still read."""
        var rows = self.selection.edge_scroll(monotonic_ms())
        if rows == 0:
            return
        self.vt.scroll_view_by(rows)
        self.selection.redrag(self.vt)

    def output_pending(self) -> Bool:
        """The pty has bytes ``tick`` hasn't read yet."""
        return self.started and not self.exited and self.pty.output_pending()

    def tick(mut self):
        """Drain the pty into the emulator, flush its side-effects, and
        detect child exit. Called by ``Desktop`` each frame."""
        if not self.started or self.exited:
            return
        self.results.poll()
        if self.pty.master_fd >= 0:
            self.pty.flush()
            if drain_pty(self.pty, self.vt)[1]:
                # EOF — the child closed its end. Reap below.
                self._eof = True
                self.pty.alive = False
        # Flush emulator side-effects (DSR/DA replies, OSC 52 clipboard).
        flush_vt_side_effects(self.pty, self.vt)
        # Once EOF is seen, reap the child to harvest its exit code. The
        # reap can lag a tick or two behind EOF; keep trying until
        # ``waitpid`` reports the pid.
        if self._eof and self.pty.pid > 0:
            var status = poll_exit(self.pty.pid)
            if status:
                # What the runner wrote just before it exited.
                self.results.poll()
                self.exit_code = exit_code_from_status(Int(status.value()))
                # Reaped: forget the pid so a later ``terminate`` can't
                # signal or reap whatever process recycles it.
                self.pty.pid = -1
                self.exited = True
                var tag: String
                if self.exit_code == 0:
                    tag = String("\r\n[tests passed]\r\n")
                else:
                    tag = String("\r\n[tests exited with ") \
                        + String(self.exit_code) + String("]\r\n")
                self._emit(tag)
                if self.pty.master_fd >= 0:
                    _ = close_fd(self.pty.master_fd)
                    self.pty.master_fd = -1

    # --- title strip + chrome commands ---------------------------------

    def build_commands(self) -> List[TitleCommand]:
        """Stop (while running) + Re-run + Clear. After exit there's
        nothing to stop, so Stop drops off. ``TEST_RERUN`` replays the
        last command; the host terminates any in-flight child first."""
        var out = List[TitleCommand]()
        if self.running():
            out.append(TitleCommand(String("[■ Stop]"), TEST_STOP))
        out.append(TitleCommand(String("[↻ Re-run]"), TEST_RERUN))
        out.append(TitleCommand(String("[⌫ Clear]"), TEST_CLEAR_OUTPUT))
        return out^

    # --- paint ---------------------------------------------------------

    def header_title(self) -> String:
        if self.mirroring():
            ref r = self.results.report
            return tests_title(r.finished, String(r.exit_code)) \
                + String(" (") + self.mirror_label + String(")") \
                + self.results.title_suffix()
        if not self.started:
            return String("Tests")
        return tests_title(self.exited, String(self.exit_code)) \
            + self.results.title_suffix()

    def paint(mut self, mut canvas: Canvas, panel: Rect):
        if not self.visible or panel.is_empty():
            return
        var bg = Attr(WHITE, PANE_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        # Reset link bookkeeping — only what's on screen this frame
        # counts for click hit-testing.
        self._last_links = List[OutputLink]()
        # Commands change with run state, so rebuild every frame.
        self.dock.commands = self.build_commands()
        var title = self.header_title()
        var body = paint_dock_chrome(
            canvas, painter, panel, title, self.focused, self.dock,
            String(""),
        )
        if body.is_empty():
            self.selection._last_body = Rect.empty()
            return
        # The right column is the scrollback bar's, so it never covers
        # output; the results view takes it too (it brings its own bars).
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
        # Sync grid size to the body. The emulator reflows the output on
        # resize, so the static post-exit text (nothing repaints it)
        # survives a shrink-then-grow.
        if body_width != self.vt.cols() or body_height != self.vt.rows():
            self.vt.resize(body_width, body_height)
            if self.pty.alive:
                _ = self.pty.set_winsize(body_width, body_height)
        self.selection.set_frame(canvas, body, body_width, body_height)
        if self.mirroring():
            self.scroll_bar.hide()
            ref r = self.results.report
            paint_results_grid(
                canvas, bar_area, bg, self.results,
                not r.finished, True, r.finished, r.exit_code,
            )
            return
        if self._showing_results():
            self.scroll_bar.hide()
            paint_results_grid(
                canvas, bar_area, bg, self.results,
                self.running(), self.started, self.exited, self.exit_code,
            )
            return
        self.results.hide()
        # Grid + selection overlay + cursor caret (shared with the shell
        # terminal). The caret only shows while running so an exited
        # pane reads as static output.
        var grid = new_grid(body_width, body_height, bg)
        paint_grid(grid, self.vt, self.selection, self.focused and self.running())
        # Traceback-link overlay.
        paint_grid_links(grid, self.vt, self.selection._last_body.a, self._last_links)
        place_grid(canvas, body, grid^)
        paint_scrollback_bar(
            canvas, painter, self.scroll_bar, bar_area, body, self.vt,
            self.vt.scrollback_rows(),
        )

    # --- results view --------------------------------------------------

    def pointer_shape(self, pos: Point) -> String:
        """The results view's resize cursor over (or while dragging) its
        divider; empty elsewhere. ``pos`` is a screen cell."""
        if not self.visible or not self._showing_results():
            return String("")
        return self.results.pointer_shape(pos)

    # --- copy / selection delegates ------------------------------------

    def has_selection(self) -> Bool:
        if self._showing_results():
            return self.results.has_selection()
        return self.selection.has_selection()

    def selected_text(self) -> String:
        if self._showing_results():
            return self.results.selected_text()
        return self.selection.selected_text(self.vt)

    def copy_selection_to_clipboard(self) -> Bool:
        if self._showing_results():
            return self.results.copy_selection_to_clipboard()
        return self.selection.copy_to_clipboard(self.vt)

    # --- mouse ---------------------------------------------------------

    def handle_mouse(
        mut self, screen_event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        var event = screen_event
        if event.kind != EVENT_MOUSE:
            return False
        # Chrome wins first — close button, resize edge, title commands.
        var chrome_result = handle_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if chrome_result.consumed:
            if chrome_result.focus_request:
                self.focused = True
            return True
        if not self._showing_results():
            var delta = scrollback_bar_delta(
                self.scroll_bar, event, self.vt, self.vt.scrollback_rows(),
            )
            if delta:
                self.focused = True
                self.vt.scroll_view_by(delta.value())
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
        # In-flight drag selection keeps consuming past the body edge.
        if self.selection.continue_drag(self.vt, event):
            return True
        if not panel.contains(screen_pos):
            if is_click_press(event):
                self.focused = False
            return False
        # Wheel shifts the scrollback view (the body-relative check above
        # already excluded chrome rows).
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            if not event.pressed:
                return True
            self.focused = True
            self.vt.scroll_view_by(wheel_rows(event))
            # Mid-drag, the selection grows with the scroll.
            self.selection.redrag(self.vt)
            return True
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion:
            self.focused = True
            # Link hit-test first — clicking a ``File "...", line N`` span
            # opens the file, a ``http(s)://`` span the browser, rather
            # than starting a selection.
            if self.link_click.click(self._last_links, event.pos):
                return True
            # Shift+click extends the selection to here.
            self.selection.click(self.vt, event, (event.mods & MOD_SHIFT) != 0)
            return True
        return True

    # --- keys ----------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        if not self.focused:
            return False
        if event.kind == EVENT_PASTE:
            paste_to_pty(self.pty, self.vt, event.text)
            return True
        if event.kind != EVENT_KEY:
            return False
        # Decline Cmd+W so it falls through to the global pane-close
        # binding (same as the shell terminal).
        if event.key == UInt32(ord("w")) and event.mods == MOD_META:
            return False
        # ESC steps the chrome ladder (max → normal → min / dismiss).
        # Forward to the child only if the chrome doesn't consume it —
        # rare for a test runner, but keeps e.g. an interactive ``--pdb``
        # session usable.
        if event.key == KEY_ESC and event.mods == MOD_NONE:
            if handle_dock_esc(self.dock):
                return True
            self.pty.write_all(String("\x1b"))
            return True
        if self._showing_results() and self.results.handle_key(event):
            return True
        # Everything else — scrollback, copy, and the keystroke itself
        # (Ctrl+C, ``q`` to quit a pager pytest spawned, pdb input, …).
        return forward_key_to_pty(self.pty, self.vt, self.selection, event)


    # --- output ---------------------------------------------------------

    def _emit(mut self, text: String):
        """Feed a host-generated banner to the emulator."""
        self.vt.feed_string(text)
