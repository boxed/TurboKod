"""Spawn a child under a controlling pseudo-terminal.

The terminal pane uses this instead of plain pipes because programs
that need a real TTY (``claude``, ``vim``, ``less``, ``htop``, …)
either refuse to run or silently switch into non-interactive modes
when given a pipe. A pty satisfies their ``isatty(3)`` check and lets
them emit cursor-positioning escapes that a vt100-ish emulator on the
parent side can interpret into the on-screen grid.

The pty itself is a single bidirectional fd on the parent side — the
``master``. Writes go to the child's stdin; reads come from the
child's stdout *and* stderr (the kernel merges them on the slave
side, same as a real terminal does). The actual work of opening the
pty, forking with ``setsid`` + ``TIOCSCTTY``, and ``execvp`` is in
the Rust shim (``app/turbokod-shim``) — see ``tk_pty_spawn`` for why we don't use
``posix_spawn`` here.
"""

from std.collections.list import List
from std.ffi import external_call

from .lsp import build_argv_buffer
from .tmux_control import TmuxControl
from .posix import (
    close_fd, kill_pid, poll_readable, reap_child, SIGTERM, untrack_child,

)


comptime _MAX_UNSENT = 4 * 1024 * 1024
"""How much input ``PtyProcess`` queues for a child that isn't reading
before it drops a write (whole, never a piece of one)."""


struct PtyProcess(Copyable, Movable):
    """A spawned pty child plus the parent-side master fd.

    Bidirectional: read from ``master_fd`` to get the child's combined
    stdout+stderr; write to it to send keystrokes. ``alive`` is the
    same one-shot flag pattern as ``LspProcess`` — set to False from
    outside, by the pane whose drain reads the child's EOF, so the drain
    stops trying (and ``terminate`` skips the signal).

    ``Copyable`` is declared so the containing ``TerminalPane`` can
    satisfy ``Copyable`` itself; the manual ``__copyinit__`` produces a
    fresh inert sentinel rather than aliasing the pid + master fd. Live
    panes should never hit this branch — they grow via ``^`` transfer."""
    var pid: Int32
    var master_fd: Int32
    var alive: Bool
    var unsent: List[UInt8]
    """Bytes the kernel hasn't taken yet: the pty's input queue is only
    1 KB on macOS, so a paste fills it and the rest waits here for
    ``flush`` (the pane's tick) rather than being dropped — dropping it
    lost a bracketed paste's closing ``ESC[201~`` and left the child
    swallowing every later key as more paste."""
    var tmux: TmuxControl
    """On (``tmux.on``) when the child is a tmux client in control mode
    (``tmux_control.mojo``): what's written to the pty is then input for
    the program in the session, sent as tmux commands, and what's read
    from it goes through ``tmux.feed`` before the emulator sees it."""

    def __init__(out self):
        self.pid = -1
        self.master_fd = -1
        self.alive = False
        self.unsent = List[UInt8]()
        self.tmux = TmuxControl()

    def __copyinit__(mut self, copy: Self):
        self.pid = -1
        self.master_fd = -1
        self.alive = False
        self.unsent = List[UInt8]()
        self.tmux = TmuxControl()

    @staticmethod
    def spawn(
        argv: List[String],
        cwd: String = String(""),
        cols: Int = 80,
        rows: Int = 24,
        term: String = String("xterm-256color"),
    ) raises -> Self:
        """Run ``argv`` with stdin/stdout/stderr wired to a fresh pty.

        ``cwd`` (when non-empty) is chdir'd into in the child before
        exec. ``cols`` × ``rows`` is the initial window size — programs
        compute their layout off it on first paint, so passing the
        actual pane size here saves a SIGWINCH redraw cycle. ``term``
        sets ``TERM`` in the child; ``xterm-256color`` is the standard
        baseline that gives us 256 colors + most modern escape
        sequences without requiring a custom terminfo entry.
        """
        if len(argv) == 0:
            raise Error("argv must not be empty")
        # Build the C argv array (NUL-terminated blob + pointer table).
        # Same idiom as ``LspProcess.spawn`` so the lifetime semantics
        # are identical: keep ``argv_buf`` alive until after the
        # external_call returns.
        var argv_buf = build_argv_buffer(argv)
        # Out-params for the shim. We pass two distinct buffers — one
        # for the pid, one for the master fd — rather than a single
        # 8-byte buffer with two pointers into it because Mojo's borrow
        # checker treats aliased pointers into the same backing storage
        # as a write conflict in the ``external_call`` argument list.
        var pid_buf = List[UInt8]()
        for _ in range(4):
            pid_buf.append(0)
        var fd_buf = List[UInt8]()
        for _ in range(4):
            fd_buf.append(0)
        # NUL-terminate the C string args.
        var c_file = argv[0] + String("\0")
        var c_cwd = cwd + String("\0")
        var c_term = term + String("\0")
        var rc = external_call["tk_pty_spawn", Int32](
            c_file.unsafe_ptr(),
            argv_buf.pointers.unsafe_ptr(),
            c_cwd.unsafe_ptr(),
            Int32(cols),
            Int32(rows),
            c_term.unsafe_ptr(),
            pid_buf.unsafe_ptr(),       # *pid_out
            fd_buf.unsafe_ptr(),        # *master_fd_out
        )
        if Int(rc) != 0:
            raise Error("tk_pty_spawn failed")
        var pid_ptr    = pid_buf.unsafe_ptr().unsafe_bitcast[Int32]()
        var master_ptr = fd_buf.unsafe_ptr().unsafe_bitcast[Int32]()
        var proc = PtyProcess()
        proc.pid       = pid_ptr[unsafe_offset=0]
        proc.master_fd = master_ptr[unsafe_offset=0]
        proc.alive     = True
        return proc^

    def output_pending(self) -> Bool:
        """The master has bytes (or the child's EOF) to read right now.
        Never once ``alive`` is off: a hung-up master polls readable for
        as long as it stays open."""
        return self.alive and self.master_fd >= 0 \
            and poll_readable(self.master_fd, 0)

    def set_winsize(mut self, cols: Int, rows: Int) -> Int:
        """Re-send window size to the kernel. The child gets a
        SIGWINCH and (if it handles it) repaints at the new size.
        Returns 0 on success, -1 on failure. A tmux client in control
        mode sizes its session instead."""
        if self.master_fd < 0:
            return -1
        if self.tmux.on:
            self.tmux.resize(cols, rows)
            self.send_tmux_commands()
            return 0
        return Int(external_call["tk_pty_set_winsize", Int32](
            self.master_fd, Int32(cols), Int32(rows),
        ))

    def write_all(mut self, payload: String):
        """Input for the child: written to the master, or — for a tmux
        client in control mode — sent to the program in its session."""
        if self.tmux.on:
            self.tmux.input(payload.as_bytes())
            self.send_tmux_commands()
            return
        self.write_raw(payload)

    def paste(mut self, text: String, bracketed: Bool):
        """Pasted text: wrapped in ``ESC[200~`` / ``ESC[201~`` when
        ``bracketed`` (the program turned bracketed paste on). In a tmux
        session tmux decides, since it saw the program ask."""
        if self.tmux.on:
            self.tmux.paste(text)
            self.send_tmux_commands()
        elif bracketed:
            self.write_raw(String("\x1b[200~") + text + String("\x1b[201~"))
        else:
            self.write_raw(text)

    def send_tmux_commands(mut self):
        """Write what the control-mode protocol has queued for tmux."""
        var cmds = self.tmux.take_commands()
        if len(cmds) > 0:
            self.write_raw(String(StringSpan(unsafe_from_utf8=Span(cmds))))

    def write_raw(mut self, payload: String):
        """Write ``payload`` to the master, in order after anything still
        ``unsent``. What the kernel won't take now (EAGAIN: its pty input
        queue is full, which a paste over 1 KB does on macOS) is queued
        for ``flush`` rather than spun on, which would lock the UI on a
        child that isn't reading. On EPIPE / EBADF (child gone — the next
        tick reaps) the rest is dropped. No-op once the child is gone."""
        if not self.alive or self.master_fd < 0:
            return
        var bytes = payload.as_bytes()
        if len(self.unsent) > 0:
            if len(self.unsent) + len(bytes) <= _MAX_UNSENT:
                self.unsent.extend(bytes)
            self.flush()
            return
        var n = len(bytes)
        var sent = self._send(bytes.unsafe_ptr(), n)
        if sent >= 0 and n - sent <= _MAX_UNSENT:
            self.unsent.extend(bytes[sent:])

    def flush(mut self):
        """Hand the kernel what it can take of ``unsent``. Called from the
        owning pane's tick until the queue is empty."""
        if len(self.unsent) == 0:
            return
        if not self.alive or self.master_fd < 0:
            self.unsent.clear()
            return
        var queue = List[UInt8]()
        swap(queue, self.unsent)
        var sent = self._send(queue.unsafe_ptr(), len(queue))
        if sent >= 0:
            self.unsent = List[UInt8](queue[sent:])

    def _send(self, ptr: Pointer[UInt8, _], n: Int) -> Int:
        """Write ``n`` bytes at ``ptr`` until done or the kernel's queue is
        full: how many went, or -1 when the child is gone."""
        var sent = 0
        while sent < n:
            var rc = self.write_bytes(ptr.unsafe_offset(sent), n - sent)
            if rc < 0:
                return -1
            if rc == 0:
                break
            sent += rc
        return sent

    def write_bytes(self, ptr: Pointer[UInt8, _], n: Int) -> Int:
        """Best-effort non-blocking write to the master. Returns the
        byte count actually written (may be < ``n``). ``tk_write_nb``
        returns 0 on EAGAIN, which we surface to the caller — the
        emulator's input path is keystroke-sized so a partial write
        is essentially never seen in practice, but we want truthful
        return values for any caller that wants to back off."""
        if self.master_fd < 0 or n <= 0:
            return 0
        var rc = external_call["tk_write_nb", Int](
            self.master_fd, ptr, UInt(n),
        )
        if rc < 0:
            return -1
        return Int(rc)

    def terminate(mut self):
        """SIGTERM the child, reap it, and close the master fd. Safe to
        call more than once; subsequent calls are no-ops.

        The reap is ``reap_child`` (a 1 ms sleep between polls, up to its
        budget), not the single
        poll this used to do. A single poll runs microseconds after the
        ``kill``, long before the shell has actually died, so it always
        returned 0 — and since we ``untrack_child`` regardless, the
        shim's exit reaper never revisited it either. Every terminal-pane
        close and every test run left a zombie for the life of the
        process. We can't use ``waitpid_blocking`` here (this runs on the
        UI thread and a wedged child would hang the editor). A child still
        up after the budget is untracked all the same (see the comment at
        the call) and nothing revisits it; the master fd is closed either
        way, which is what makes the child see EOF and quit.

        Each half is guarded by *its own* sentinel (``pid > 0``,
        ``master_fd >= 0``) rather than by ``alive``. ``alive`` answers "is
        the child still running", and it is cleared from the outside — a
        pane's drain loop latches it False the moment it reads EOF — so
        gating the whole teardown on it meant a child that exited on its
        own could never be cleaned up at all: every later ``terminate``
        was an early return, and the fd, the zombie and the shim's
        tracked-pid entry survived to process exit."""
        if self.alive and self.pid > 0:
            _ = kill_pid(self.pid, SIGTERM)
        self.alive = False
        if self.pid > 0:
            _ = reap_child(self.pid)
            # Untracked even if the reap timed out: the shim's exit reaper
            # signals every pid it still holds, and a pid we've given up on
            # may be recycled by then — better to miss a kill than to
            # SIGTERM an unrelated process.
            untrack_child(self.pid)
            self.pid = -1
        if self.master_fd >= 0:
            _ = close_fd(self.master_fd)
            self.master_fd = -1
