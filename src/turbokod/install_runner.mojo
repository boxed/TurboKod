"""Run an LSP install command in the background, with a non-modal popup.

The user is asked "Install <lang> LSP? '<hint>'" (Cancel / Install) when they open
a file in a language whose server isn't on ``$PATH``. Installing used to
just copy the hint to the clipboard — useful, but friction. This module
runs the hint as ``sh -c <hint>`` directly: stdout + stderr are captured,
a small bottom-right window shows a spinner and the last 5 lines of
output, and on exit the runner emits an ``InstallResult`` the host can
react to (status-bar success message, or open a new editor window with
the full output on failure).

The runner spawns through ``LspProcess.spawn`` so the env allowlist (PATH,
PIXI / CONDA roots, etc.) matches everything else we exec — ``brew`` or
``pip install`` finds its toolchain the same way the LSP would.

Sudo / interactive prompts genuinely don't work from a non-TTY child;
those still need the user to paste-and-run in a real shell. The clipboard
copy is preserved as a fallback path for that case.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas, paint_drop_shadow
from .painter import Painter
from .colors import Attr, BLACK, LIGHT_GRAY, YELLOW
from .geometry import Point, Rect
from .lsp import LspProcess
from .string_utils import display_columns, string_list, utf8_suffix
from .test_report import (
    new_test_report_path, pytest_plugin_dir, reporting_env, TestReport,
)
from .window import paint_window_title_at
from .posix import drain_fd, exit_code_from_status, monotonic_ms, poll_exit


# Spinner frames. Cycled at ~10 Hz off ``monotonic_ms`` — slow enough to
# read each frame, fast enough to feel alive while a long ``brew install``
# grinds away.
comptime _SPINNER_FRAMES = String("|/-\\")
comptime _SPINNER_PERIOD_MS: Int = 100

# Hard cap on the captured combined output. brew / pip install can emit
# multi-megabyte logs (tarball extraction, post-install hooks); we keep
# the last ``_OUTPUT_CAP`` bytes so the failure-window editor doesn't
# choke on a huge buffer. Last bytes, not first — the failure message is
# at the bottom of the log.
comptime _OUTPUT_CAP: Int = 256 * 1024

comptime _LAST_LINES: Int = 5


@fieldwise_init
struct InstallResult(ImplicitlyCopyable, Movable):
    """Outcome of one install run, surfaced to the host on completion.

    ``status`` is the raw ``waitpid`` value — decoded via
    ``exit_code_from_status`` (WEXITSTATUS, or 128 + signal on a signal
    death). ``output`` is the combined stdout+stderr capture (last
    ``_OUTPUT_CAP`` bytes if the child was chatty)."""
    var label: String
    var command: String
    var status: Int32
    var output: String

    def exit_code(self) -> Int:
        return exit_code_from_status(Int(self.status))

    def ok(self) -> Bool:
        return self.exit_code() == 0


struct InstallRunner(Movable):
    var active: Bool
    var label: String           # short label shown in the popup ("rust LSP")
    var command: String         # the shell command we're running (display only)
    var title_prefix: String    # popup title prefix ("Installing ", "Running ", …)
    # Shown after the label in the title: the progress of the tests the
    # child runs (" · 45/120 · 1 failed"), when it was started with
    # ``report_tests`` and something in it — a git hook running pytest —
    # reports. Empty otherwise.
    var title_suffix: String
    # Where such a child reports (``test_report.mojo``); the file is
    # deleted when the child is reaped or terminated.
    var report: TestReport
    # ``report`` as it was when the last child went, kept past the reset
    # so the Tests panel's mirror of it (``Desktop._mirror_test_runs``)
    # gets its final results; finished, even if the run never said so.
    var last_report: TestReport
    var process: LspProcess     # owns pid + stdin/stdout/stderr fds
    var output: String          # rolling capture (capped at _OUTPUT_CAP)
    # When set, ``paint`` fills the container instead of tucking a 60x7
    # box into the bottom-right corner. The host turns this on when the
    # child turns out to be saying something worth reading — a remote
    # streaming back a deploy log, say — so a two-minute build is
    # watchable instead of scrolling past five lines at a time. Cleared
    # on every ``start``; the host re-decides per run.
    var full_screen: Bool
    var _spinner_anchor_ms: Int

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.label = String("")
        self.command = String("")
        self.title_prefix = String("Installing ")
        self.title_suffix = String("")
        self.report = TestReport()
        self.last_report = TestReport()
        self.process = LspProcess()
        self.output = String("")
        self.full_screen = False
        self._spinner_anchor_ms = 0

    def is_active(self) -> Bool:
        return self.active

    def start(mut self, var label: String, var command: String) raises:
        """Spawn ``sh -c command`` and start tracking it. Raises if a run
        is already in flight (single-slot — host should check first)."""
        if self.active:
            raise Error("install runner already active")
        self.process = LspProcess.spawn(
            string_list(String("sh"), String("-c"), command),
        )
        self._arm(label^, command^, String("Installing "))

    def _arm(
        mut self, var label: String, var command: String,
        var title_prefix: String,
    ):
        """Start tracking the just-spawned ``process``."""
        self.label = label^
        self.command = command^
        self.title_prefix = title_prefix^
        self.title_suffix = String("")
        self.output = String("")
        self.full_screen = False
        self._spinner_anchor_ms = monotonic_ms()
        self.active = True

    def start_argv(
        mut self, var label: String, var argv: List[String],
        var title_prefix: String, report_tests: Bool = False,
    ) raises:
        """Spawn ``argv`` directly (no shell wrap) and start tracking it.
        Use this for commands whose arguments must not go through shell
        quoting — e.g. ``git commit -m <user-supplied message>``.

        ``title_prefix`` is the popup title verb ("Running ", "Pushing ",
        …) — concatenated with ``label`` for the title row.

        With ``report_tests`` the child gets ``TEST_REPORT_URL`` and
        the bundled pytest plugin (``reporting_env``, through
        ``/usr/bin/env``, on top of the allowlist ``LspProcess.spawn``
        passes on), and ``tick`` follows the report into ``title_suffix``: a
        git command whose hook runs the tests shows their progress."""
        if self.active:
            raise Error("install runner already active")
        if len(argv) == 0:
            raise Error("argv must not be empty")
        # Display ``command`` as a shell-y rendering of argv; only used
        # as the ``$ <command>`` header if a failure window gets opened.
        var command = String(" ").join(argv)
        var report_path = String("")
        var env = List[String]()
        if report_tests:
            report_path = new_test_report_path(String("run-"))
            env = reporting_env(report_path, pytest_plugin_dir())
        # Before the spawn: ``reset`` clears out the path, and the child
        # may write to it straight away.
        self.report.reset(report_path)
        if len(env) > 0:
            var full = string_list(String("/usr/bin/env"))
            full.extend(env.copy())
            full.extend(argv^)
            self.process = LspProcess.spawn(full)
        else:
            self.process = LspProcess.spawn(argv)
        self._arm(label^, command^, title_prefix^)

    def tick(mut self) -> Optional[InstallResult]:
        """Drain whatever's available on the child's stdout / stderr and
        check whether it has exited. Returns the ``InstallResult`` once
        on the tick where the child reaps; ``None`` on every other tick.

        ``poll_exit`` rather than ``LspProcess.try_reap``: we need the raw
        status for the exit code, and ``try_reap`` discards it.
        """
        if not self.active:
            return Optional[InstallResult]()
        # Drain both pipes opportunistically — a chatty child shouldn't
        # backpressure us into a deadlock on its stderr write.
        self._drain_fd(self.process.stdout_fd)
        self._drain_fd(self.process.stderr_fd)
        self._poll_report()
        var exited = poll_exit(self.process.pid)
        if not exited:
            return Optional[InstallResult]()
        self.process.alive = False
        # Child reaped. Drain once more so we don't miss the last write
        # that landed between the previous drain and the EOF.
        self._drain_fd(self.process.stdout_fd)
        self._drain_fd(self.process.stderr_fd)
        self._poll_report()
        var status = exited.value()
        var result = InstallResult(
            self.label, self.command, status, self.output,
        )
        self._reset()
        return Optional[InstallResult](result^)

    def _poll_report(mut self):
        """Read what the child's tests reported since the last tick."""
        if self.report.poll():
            self.title_suffix = self.report.progress_suffix()

    def _drain_fd(mut self, fd: Int32):
        """Read everything currently available on ``fd`` into ``output``.
        Both pipes are non-blocking (``LspProcess.spawn`` set that up),
        so we loop until ``poll`` says no more data or ``read`` returns
        ≤ 0 (EOF / EAGAIN)."""
        if fd < 0:
            return
        # Accumulate this drain's reads into a local buffer and append to
        # self.output once — concatenating per 4 KB chunk re-copied the whole
        # (persisted, up-to-256 KB) output every read.
        var chunk = List[UInt8]()
        _ = drain_fd(fd, chunk, 65536)
        if len(chunk) > 0:
            self.output = self.output + String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=chunk.unsafe_ptr(), length=len(chunk))))
        if len(self.output.as_bytes()) > _OUTPUT_CAP:
            # Keep the *tail*: install failures put the diagnostic at the
            # bottom of the log, and silently dropping the head is much
            # less misleading than dropping a multi-megabyte tail.
            # On a codepoint boundary, as ``CappedText`` cuts. Built before
            # the assignment: the suffix borrows ``self.output``.
            var tail = utf8_suffix(self.output, _OUTPUT_CAP)
            self.output = tail^

    def terminate(mut self):
        """Kill an in-flight install and release its pipes. Idempotent.

        Teardown path (``Desktop.shutdown``): ``tick`` only reclaims the
        child when it exits on its own, so a window closed mid-install
        would otherwise leave the installer running with our three
        descriptors held."""
        if self.active:
            self._reset()

    def _reset(mut self):
        """Back to idle: stop the child if it still runs (bounded, see
        ``LspProcess.terminate``), release its pipes, and drop the run's
        state. ``tick`` marks a child it reaped dead first, so its pid —
        maybe someone else's by now — is never signaled."""
        self.process.terminate()
        self.report.discard()
        var last = self.report.copy()
        if last.reporting() and not last.finished:
            # Gone without a ``finish``: killed, or a hook that died.
            # pytest's "interrupted".
            last.finished = True
            if last.exit_code == 0:
                last.exit_code = 2
            last.version += 1
        self = InstallRunner()
        self.last_report = last^

    # --- paint ------------------------------------------------------------

    def paint(self, mut canvas: Canvas, container_bounds: Rect):
        """Render the bottom-right progress popup. No-op when inactive.

        The popup is non-modal: it overlays whatever's underneath, and
        events pass through to the windows below. It paints *after* the
        status bar but *above* the workspace, so it sits between the
        workspace and the modal dialogs.
        """
        if not self.active:
            return
        var rect: Rect
        if self.full_screen:
            # Fill the container, inset by two columns / one row so the
            # drop shadow and the view underneath still read as layered.
            rect = Rect(
                container_bounds.a.x + 2, container_bounds.a.y + 1,
                container_bounds.b.x - 2, container_bounds.b.y - 1,
            )
            if rect.width() < 20 or rect.height() < 4:
                return
        else:
            var width = 60
            # Top border row (also carries the title), one row per output
            # line, bottom border row.
            var height = _LAST_LINES + 2
            if width > container_bounds.b.x - 2:
                width = container_bounds.b.x - 2
            if height > container_bounds.b.y - 2:
                height = container_bounds.b.y - 2
            if width < 20 or height < 4:
                return
            # Bottom-right, one row above the status bar, two cols off
            # the edge.
            var x = container_bounds.b.x - width - 2
            var y = container_bounds.b.y - height - 1
            if x < 1: x = 1
            if y < 1: y = 1
            rect = Rect(x, y, x + width, y + height)
        var bg = Attr(BLACK, LIGHT_GRAY)
        var spin_attr = Attr(YELLOW, LIGHT_GRAY)
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), bg)
        painter.draw_box(canvas, rect, bg, False)
        # Title row: `Installing <label>… [spinner]`. Routed through the
        # framework helper (left-aligned variant) since the spinner needs
        # the right end of the row.
        var spin = self._spinner_glyph()
        var title = String(" ") + self.title_prefix + self.label \
            + self.title_suffix + String(" ")
        var text_x = rect.a.x + 1
        paint_window_title_at(canvas, Point(text_x, rect.a.y), title, bg, bg)
        var spinner_x = rect.b.x - 3
        if spinner_x > text_x + display_columns(title):
            _ = painter.put_text(canvas, Point(spinner_x, rect.a.y), spin, spin_attr)
        # Last N lines of output, top-down — as many as the box has room
        # for, so the full-screen mode actually shows a log rather than
        # five lines in a big frame. Truncated to the popup width by the
        # painter's clip.
        var room = rect.height() - 2
        var want = room if self.full_screen else _LAST_LINES
        if want > room:
            want = room
        if want < 1:
            want = 1
        var tail = _last_lines(self.output, want)
        var inner_top = rect.a.y + 1
        var inner_left = rect.a.x + 2
        for tail_item_index in range(len(tail)):
            _ = painter.put_text(
                canvas, Point(inner_left, inner_top + tail_item_index), tail[tail_item_index], bg,
            )

    def _spinner_glyph(self) -> String:
        var elapsed = monotonic_ms() - self._spinner_anchor_ms
        if elapsed < 0:
            elapsed = 0
        var bytes = _SPINNER_FRAMES.as_bytes()
        var length = len(bytes)
        if length == 0:
            return String(" ")
        var index = (elapsed // _SPINNER_PERIOD_MS) % length
        return String(StringSpan(unsafe_from_utf8=bytes[index:index + 1]))


# --- helpers ----------------------------------------------------------------


def _last_lines(text: String, n: Int) -> List[String]:
    """Return the last ``n`` non-empty lines of ``text``, oldest first.

    Trailing whitespace is stripped per line so a stray ``\\r`` (CRLF
    output from a Windows-style installer) doesn't blow up the rightmost
    column with a control char.
    """
    # Walked back from the end: this runs every frame while the child
    # does, and splitting the whole capture (up to 256 KB) to show a
    # handful of lines was most of that frame.
    var bytes = text.as_bytes()
    var newest_first = List[String]()
    var end = len(bytes)
    while end > 0 and len(newest_first) < n:
        var start = end
        while start > 0 and bytes[start - 1] != 0x0A:
            start -= 1
        # Strip trailing CR / spaces / tabs.
        var t = String(
            String(StringSpan(unsafe_from_utf8=bytes[start:end])).rstrip(),
        )
        if len(t.as_bytes()) > 0:
            newest_first.append(t^)
        end = start - 1
    var lines = List[String]()
    for commit_index in range(len(newest_first)):
        lines.append(newest_first[len(newest_first) - 1 - commit_index])
    return lines^
