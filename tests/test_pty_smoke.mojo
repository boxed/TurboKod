"""End-to-end smoke test for the PTY-backed terminal pane.

Spawns ``/bin/echo`` (or ``printf`` for ANSI sequence variants) under
a controlling pty, drains the master fd, feeds the bytes into the
emulator, and checks that the resulting grid matches what a real
terminal would show.

This is the test that catches "everything compiles but nothing works"
regressions — the integration between ``tk_pty_spawn``, the pty's
non-blocking reads, the ``Vt`` parser, and the cell grid. If any
link breaks (fork failure, lost output, parser confusion) you see
mismatched cells here.

Skipped on platforms where ``forkpty``-style spawn isn't available —
but that's anywhere POSIX, which is the platform set we target.

Run with::

    ./run.sh tests/test_pty_smoke.mojo
"""

from std.collections.list import List
from std.testing import TestSuite, assert_equal, assert_true

from turbokod.posix import (
    alloc_zero_buffer, getenv_value, poll_readable, read_into, realpath,
    setenv_value, sleep_ms, waitpid_nohang,
)
from turbokod.pty import PtyProcess
from turbokod.terminal_pane import TerminalPane
from turbokod.vt import Vt

from support import _ensure_dir, _temp_path, setup_test_env


def _drain_until_exit(mut pty: PtyProcess, mut vt: Vt, timeout_ms: Int):
    """Pump bytes off ``pty.master_fd`` into ``vt`` until the child
    exits, with a hard timeout. We poll with a short timeout so the
    loop doesn't spin and so a missing EOF (rare but possible if the
    pty close racy) eventually trips it rather than hanging
    the test."""
    var scratch = alloc_zero_buffer(4096)
    var waited = 0
    while waited < timeout_ms:
        var got_data = poll_readable(pty.master_fd, Int32(20))
        if got_data:
            var n = read_into(pty.master_fd, scratch, 4096)
            if n > 0:
                var span = Span(
                    unsafe_ptr=scratch.unsafe_ptr(), length=n,
                )
                vt.feed(span)
                continue
            # n == 0: EOF on the slave side, child closed its end.
        # No data right now — check whether the child has exited.
        var pair = waitpid_nohang(pty.pid)
        if Int(pair[0]) == Int(pty.pid):
            # Drain one more time in case bytes landed between read
            # and waitpid (the pty's kernel buffer survives the child).
            while poll_readable(pty.master_fd, Int32(0)):
                var n2 = read_into(pty.master_fd, scratch, 4096)
                if n2 <= 0: break
                var span2 = Span(
                    unsafe_ptr=scratch.unsafe_ptr(), length=n2,
                )
                vt.feed(span2)
            return
        waited += 20


def test_pty_echo_writes_into_grid() raises:
    # ``/bin/echo hi`` — the most boring possible child. After it
    # exits, the grid's first row should contain "hi".
    var argv = List[String]()
    argv.append(String("/bin/echo"))
    argv.append(String("hi"))
    var pty = PtyProcess.spawn(argv, cols=40, rows=10)
    assert_true(pty.pid > 0)
    assert_true(pty.master_fd >= 0)
    var vt = Vt(40, 10)
    _drain_until_exit(pty, vt, 2000)
    pty.terminate()
    assert_equal(vt.cell_at(0, 0).glyph, String("h"))
    assert_equal(vt.cell_at(0, 1).glyph, String("i"))


def test_pty_printf_ansi_color_lands_as_red_fg() raises:
    # ``printf '\\e[31mR\\e[0m'`` — exercises the SGR parser at the
    # other end. After draining, cell (0,0) should hold ``R`` with
    # red foreground.
    var argv = List[String]()
    argv.append(String("/usr/bin/printf"))
    argv.append(String("\x1b[31mR\x1b[0m"))
    var pty = PtyProcess.spawn(argv, cols=10, rows=4)
    var vt = Vt(10, 4)
    _drain_until_exit(pty, vt, 2000)
    pty.terminate()
    assert_equal(vt.cell_at(0, 0).glyph, String("R"))
    # RED is palette index 1.
    assert_equal(Int(vt.cell_at(0, 0).attr.fg), Int(UInt8(1)))


def test_pty_child_runs_in_requested_cwd() raises:
    # ``/bin/pwd -P`` prints its physical working directory. Spawned with
    # ``cwd`` set to a scratch dir it must print that dir's real path
    # (on macOS the scratch space sits under the /tmp → /private/tmp
    # symlink). Regression for "new terminal panes should start in the
    # project root, not in the editor's launch dir."
    var dir = _temp_path(String("_pty_cwd"))
    _ensure_dir(dir)
    var want = realpath(dir)
    assert_true(len(want.as_bytes()) > 0)
    var argv = List[String]()
    argv.append(String("/bin/pwd"))
    argv.append(String("-P"))
    var pty = PtyProcess.spawn(argv, cwd=dir, cols=200, rows=4)
    var vt = Vt(200, 4)
    _drain_until_exit(pty, vt, 2000)
    pty.terminate()
    var got = String("")
    for col in range(200):
        var g = vt.cell_at(0, col).glyph
        if g == String("") or g == String(" "):
            break
        got += g
    assert_equal(got, want)


def _wait_for_output(mut pty: PtyProcess, mut vt: Vt, timeout_ms: Int):
    """Pump the master into ``vt`` (flushing queued input as a pane's tick
    does) until the child prints something or the timeout passes."""
    var scratch = alloc_zero_buffer(4096)
    var waited = 0
    while waited < timeout_ms:
        pty.flush()
        if poll_readable(pty.master_fd, Int32(20)):
            var n = read_into(pty.master_fd, scratch, 4096)
            if n > 0:
                vt.feed(Span(
                    unsafe_ptr=scratch.unsafe_ptr(), length=n,
                ))
                return
        waited += 20


def test_pty_input_beyond_the_kernel_queue_is_delivered_whole() raises:
    # macOS's pty input queue holds 1 KB. A bigger paste used to lose
    # everything past the first EAGAIN — a bracketed paste's closing
    # ``ESC[201~`` with it, which left IPython swallowing every later key
    # as more paste. The rest now waits in ``unsent`` for ``flush``.
    var argv = List[String]()
    argv.append(String("/bin/sh"))
    argv.append(String("-c"))
    argv.append(String(
        "stty raw -echo; echo R; sleep 0.3; head -c 5000 | wc -c"
    ))
    var pty = PtyProcess.spawn(argv, cols=40, rows=4)
    var vt = Vt(40, 4)
    _wait_for_output(pty, vt, 2000)     # raw mode is on: no line limit
    assert_equal(vt.cell_at(0, 0).glyph, String("R"))
    var payload = String("")
    for _ in range(5000):
        payload += String("x")
    pty.write_all(payload)
    assert_true(len(pty.unsent) > 0)    # the child isn't reading yet
    var scratch = alloc_zero_buffer(4096)
    var waited = 0
    var done = False
    while waited < 5000 and not done:
        pty.flush()
        if poll_readable(pty.master_fd, Int32(20)):
            var n = read_into(pty.master_fd, scratch, 4096)
            if n > 0:
                vt.feed(Span(
                    unsafe_ptr=scratch.unsafe_ptr(), length=n,
                ))
        var pair = waitpid_nohang(pty.pid)
        if Int(pair[0]) == Int(pty.pid):
            done = True
        waited += 20
    while poll_readable(pty.master_fd, Int32(0)):
        var n2 = read_into(pty.master_fd, scratch, 4096)
        if n2 <= 0:
            break
        vt.feed(Span(
            unsafe_ptr=scratch.unsafe_ptr(), length=n2,
        ))
    pty.terminate()
    assert_equal(len(pty.unsent), 0)
    var row = String("")
    for r in range(4):
        for c in range(40):
            row += vt.cell_at(r, c).glyph
    assert_true(String("5000") in row)


def test_pty_isatty_detected_by_child() raises:
    # The whole point of switching to a pty: ``test -t 0`` (which
    # ``[ -t 0 ]`` in /bin/sh reduces to) must exit 0 when stdin is
    # a tty. With pipes it exited 1, which is what caused ``claude``
    # to fall into ``--print`` mode and time out. We run it under
    # /bin/sh so we get a real exit code we can read back via the
    # output (sh's last-status echo) rather than waitpid (the child's
    # exit is the sh exit, not the test exit).
    var argv = List[String]()
    argv.append(String("/bin/sh"))
    argv.append(String("-c"))
    argv.append(String("[ -t 0 ] && echo TTY || echo PIPE"))
    var pty = PtyProcess.spawn(argv, cols=40, rows=4)
    var vt = Vt(40, 4)
    _drain_until_exit(pty, vt, 2000)
    pty.terminate()
    # First row should be "TTY". A failed isatty would have printed
    # "PIPE" — the prior pipe-backed implementation hit that path.
    assert_equal(vt.cell_at(0, 0).glyph, String("T"))
    assert_equal(vt.cell_at(0, 1).glyph, String("T"))
    assert_equal(vt.cell_at(0, 2).glyph, String("Y"))


def test_pty_output_pending_tracks_what_is_unread() raises:
    """``output_pending`` is what the native host asks to find the window
    a pty wake is for, and again after ticking to learn whether the child
    is outpacing it — so it has to go quiet once the bytes are read, and
    stay quiet on a pty that is no longer ``alive`` (a hung-up master
    polls readable for as long as it is open, which would have the host
    re-ticking a dead pane forever)."""
    var argv = List[String]()
    argv.append(String("/bin/sh"))
    argv.append(String("-c"))
    argv.append(String("echo hi; sleep 30"))
    var process = PtyProcess.spawn(argv)
    var waited = 0
    while not process.output_pending() and waited < 3000:
        sleep_ms(5)
        waited += 5
    assert_true(process.output_pending())
    var scratch = alloc_zero_buffer(4096)
    assert_true(read_into(process.master_fd, scratch, 4096) > 0)
    assert_true(not process.output_pending())
    process.terminate()
    assert_true(not process.output_pending())

    var gone = List[String]()
    gone.append(String("/bin/sh"))
    gone.append(String("-c"))
    gone.append(String("exit 0"))
    var q = PtyProcess.spawn(gone)
    # The EOF is something to read — until the pane has seen it.
    waited = 0
    while not q.output_pending() and waited < 3000:
        sleep_ms(5)
        waited += 5
    assert_true(q.output_pending())
    q.alive = False
    assert_true(not q.output_pending())
    q.terminate()


def test_pty_terminate_reaps_the_child() raises:
    """``terminate`` must actually collect the child, not just signal it.

    It used to issue a single ``waitpid_nohang`` microseconds after the
    ``kill`` — long before the child had been scheduled to die, so it
    always came back empty — and then ``untrack_child`` anyway, which
    took the pid away from the shim's exit reaper too. Every terminal-pane
    close and every test run left a zombie for the life of the process.

    A still-reapable pid after ``terminate`` is exactly that zombie, so
    the second ``waitpid`` below must find nothing.
    """
    var pids = List[Int]()
    for _ in range(3):
        var argv = List[String]()
        argv.append(String("/bin/sh"))
        argv.append(String("-c"))
        argv.append(String("sleep 30"))
        var process = PtyProcess.spawn(argv)
        assert_true(process.pid > 0)
        pids.append(Int(process.pid))
        process.terminate()
        # The master fd must come back too.
        assert_equal(Int(process.master_fd), -1)
    for ref pid in pids:
        var pair = waitpid_nohang(Int32(pid))
        assert_true(Int(pair[0]) != pid)


def test_pty_terminate_after_the_child_exited_on_its_own() raises:
    """A child that exited by itself is still reclaimable.

    ``terminate`` used to open with ``if not self.alive: return``, and
    ``alive`` is cleared from the *outside* — a pane's drain loop latches
    it False the moment its read reports EOF. So a shell the user ended
    with ``exit`` (the normal way to end one) turned every later
    ``terminate`` into an early return, and the master fd, the zombie and
    the shim's tracked-pid entry all survived to process exit. One leaked
    descriptor per shell.

    The guards are now per-resource (``pid > 0``, ``master_fd >= 0``), so
    this sequence — drain to EOF, latch, terminate — reclaims both.
    """
    var argv = List[String]()
    argv.append(String("/bin/sh"))
    argv.append(String("-c"))
    argv.append(String("echo bye"))
    var process = PtyProcess.spawn(argv)
    var pid = process.pid
    assert_true(pid > 0)
    var fd = Int(process.master_fd)
    assert_true(fd >= 0)
    # Exactly what a pane's tick does: read until EOF, then latch ``alive``.
    var scratch = alloc_zero_buffer(4096)
    var spins = 0
    while process.alive and spins < 5000:
        spins += 1
        if not poll_readable(process.master_fd, Int32(20)):
            continue
        var n = read_into(process.master_fd, scratch, 4096)
        if n <= 0:
            process.alive = False
    assert_equal(process.alive, False)
    # The drain loop itself doesn't (and shouldn't) close anything.
    assert_equal(Int(process.master_fd), fd)
    process.terminate()
    assert_equal(Int(process.master_fd), -1)
    assert_true(Int(waitpid_nohang(pid)[0]) != Int(pid))


def test_terminal_pane_reclaims_the_pty_when_the_shell_exits() raises:
    """The pane hands the pty back when its shell exits on its own.

    The pane-level half of the same bug: ``tick`` latched ``alive`` False
    on EOF and stopped there, leaving the fd for a ``close`` that could no
    longer act on it — and for an ``ensure_started`` that would overwrite
    the whole ``PtyProcess`` and make it unreachable.
    """
    var saved_shell = getenv_value(String("SHELL"))
    _ = setenv_value(String("SHELL"), String("/bin/sh"))
    var pane = TerminalPane()
    pane.startup_command = String("exit 0")
    pane.ensure_started()
    var pid = pane.pty.pid
    assert_true(pid > 0)
    assert_true(pane.pty.master_fd >= 0)
    var spins = 0
    while pane.pty.alive and spins < 5000:
        pane.tick()
        spins += 1
    assert_equal(pane.pty.alive, False)
    # Reclaimed by ``tick`` itself, before anyone closes the pane.
    assert_equal(Int(pane.pty.master_fd), -1)
    assert_true(Int(waitpid_nohang(pid)[0]) != Int(pid))
    # Teardown: closing a pane whose pty was already reclaimed.
    pane.close()
    if len(saved_shell.as_bytes()) > 0:
        _ = setenv_value(String("SHELL"), saved_shell)


def test_terminal_pane_keeps_claude_code_on_its_classic_renderer() raises:
    """A pane's programs get ``CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1``,
    so a ``claude`` started in it doesn't switch to its fullscreen
    renderer."""
    var saved_shell = getenv_value(String("SHELL"))
    var saved = getenv_value(String("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"))
    _ = setenv_value(String("SHELL"), String("/bin/sh"))
    _ = setenv_value(String("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"), String(""))
    var pane = TerminalPane()
    pane.startup_command = String(
        "echo classic=$CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN; exit 0",
    )
    pane.ensure_started()
    var spins = 0
    while pane.pty.alive and spins < 5000:
        pane.tick()
        spins += 1
    var seen = False
    for row in pane.vt.tail_rows(pane.vt.rows()):
        if row.strip() == String("classic=1"):
            seen = True
    pane.close()
    _ = setenv_value(String("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"), saved)
    if len(saved_shell.as_bytes()) > 0:
        _ = setenv_value(String("SHELL"), saved_shell)
    assert_true(seen)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
