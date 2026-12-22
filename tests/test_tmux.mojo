"""Terminal and run panes on tmux (``tmux_session.mojo``): readable
session names, re-attaching a project's panes after a close/reopen, and
run panes that report their exit. The live tests need tmux and skip
without it; ``setup_test_env`` points ``TMUX_TMPDIR`` at the scratch
``$HOME``, so they run a server of their own, never the user's."""

from std.collections.list import List
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.canvas import Canvas
from turbokod.desktop import Desktop, PANEL_KIND_TERMINAL
from turbokod.events import (
    Event, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from turbokod.geometry import Point, Rect
from turbokod.lsp import capture_command
from turbokod.posix import getenv_value, monotonic_ms, setenv_value, sleep_ms
from turbokod.project_targets import RunTarget
from turbokod.window import EDGE_FLOAT, EDGE_LEFT, EDGE_RIGHT
from turbokod.tmux_session import (
    new_tmux_session_name, prepare_tmux_socket_dir, tmux_available,
    tmux_binary, tmux_kill_session, tmux_kind, tmux_project_sessions,
    tmux_respawn, tmux_session_names, tmux_socket_path, tmux_stop,
)
from turbokod.tmux_control import TmuxControl, quote_bytes

from support import _ensure_dir, _rm_rf, _temp_path, _test_home, setup_test_env


def _tmux_sessions_settle(mut desktop: Desktop, root: String, want: Int) -> Int:
    """Tick ``desktop``'s panes until ``root`` has ``want`` tmux sessions (the
    client creates its session asynchronously), up to ~5 s."""
    var length = len(tmux_project_sessions(root))
    var waited = 0
    while length != want and waited < 5000:
        desktop.terminal_tick()
        sleep_ms(20)
        waited += 20
        length = len(tmux_project_sessions(root))
    return length

def _pane_shows(mut desktop: Desktop, needle: String) -> Bool:
    """Tick until terminal pane 0's grid contains ``needle``, up to ~5 s."""
    var waited = 0
    while waited < 5000:
        desktop.terminal_tick()
        var rows = desktop.terminal_panes[0].vt.tail_rows(24)
        for ref row in rows:
            if needle in row:
                return True
        sleep_ms(20)
        waited += 20
    return False

def test_tmux_names() raises:
    assert_equal(tmux_kind(String("claude"), String("")), String("claude"))
    assert_equal(tmux_kind(String("npm run dev"), String("")), String("npm"))
    assert_equal(tmux_kind(String(""), String("")), String("shell"))
    assert_equal(tmux_kind(String("x"), String("server")), String("run-server"))
    var none = List[String]()
    assert_equal(
        new_tmux_session_name(String("/p/turbokod"), String("claude"), none),
        String("turbokod-claude"),
    )
    assert_equal(
        new_tmux_session_name(String("/p/turbokod/"), String("shell"), none),
        String("turbokod-shell"),
    )
    # tmux forbids ``.`` and ``:``; spaces would need quoting.
    assert_equal(
        new_tmux_session_name(String("/p/my app.v2"), String("run-dev server"), none),
        String("my-app-v2-run-dev-server"),
    )
    var taken = List[String]()
    taken.append(String("turbokod-claude"))
    taken.append(String("turbokod-claude-2"))
    assert_equal(
        new_tmux_session_name(String("/p/turbokod"), String("claude"), taken),
        String("turbokod-claude-3"),
    )

def test_tmux_panes_reattach() raises:
    """A terminal pane runs in a tmux session filed under its project:
    closing the project (as quitting the app does) only detaches, opening
    it again re-attaches the same session with its startup command, and
    closing the pane ends the session. Skipped without tmux; the server is
    the scratch $HOME's own (``setup_test_env`` sets ``TMUX_TMPDIR``)."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    # Never the user's server: ``setup_test_env`` moved TMUX_TMPDIR.
    assert_true(tmux_socket_path().startswith(_test_home()))
    var root = _temp_path(String("_tmux_panes"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    assert_equal(len(desktop.terminal_panes), 0)
    desktop._open_terminal_pane(String("echo tk-marker"))
    assert_equal(len(desktop.terminal_panes), 1)
    assert_true(desktop.terminal_panes[0].is_tmux())
    var name = desktop.terminal_panes[0].tmux_session
    # Readable: the project dir plus the command's first word.
    assert_true(name.endswith("_tmux_panes-echo"))
    assert_equal(_tmux_sessions_settle(desktop, canonical, 1), 1)
    # The client stays attached and draws the session: the typed startup
    # command's output reaches the pane's grid.
    assert_true(_pane_shows(desktop, String("tk-marker")))
    assert_true(desktop.terminal_panes[0].pty.alive)

    desktop.close_project()
    assert_equal(len(desktop.terminal_panes), 0)
    var still = tmux_project_sessions(canonical)
    assert_equal(len(still), 1)
    assert_equal(still[0].name, name)
    assert_equal(still[0].startup_command, String("echo tk-marker"))
    # Found without a locale too, as in an app launched from the Dock: tmux
    # then prints the listing's tab separators as ``_`` unless told ``-u``.
    var saved = List[String]()
    for v in [String("LC_ALL"), String("LC_CTYPE"), String("LANG")]:
        saved.append(getenv_value(v))
        _ = setenv_value(v, String(""))
    var bare = tmux_project_sessions(canonical)
    var saved_item_index = 0
    for v in [String("LC_ALL"), String("LC_CTYPE"), String("LANG")]:
        _ = setenv_value(v, saved[saved_item_index])
        saved_item_index += 1
    assert_equal(len(bare), 1)
    assert_equal(bare[0].name, name)

    desktop.open_project(root)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_equal(desktop.terminal_panes[0].tmux_session, name)
    assert_equal(desktop.terminal_panes[0].startup_command, String("echo tk-marker"))
    assert_false(desktop.terminal_panes[0].focused)
    # Re-attached, the session's screen comes back.
    assert_true(_pane_shows(desktop, String("tk-marker")))

    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    assert_equal(len(desktop.terminal_panes), 0)
    assert_equal(len(tmux_project_sessions(canonical)), 0)

    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)

def test_tmux_panes_reattach_where_they_docked() raises:
    """Each terminal records its own placement on its session, so after a
    restart one that docked left comes back left and one that floated
    floats, though floating it made float the kind's default since. Skipped without tmux."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_dock"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    desktop._open_terminal_pane()
    assert_equal(_tmux_sessions_settle(desktop, canonical, 1), 1)
    desktop._move_panel_to_edge(PANEL_KIND_TERMINAL, 0, EDGE_LEFT)
    desktop._toggle_auto_hide(PANEL_KIND_TERMINAL, 0)
    desktop._open_terminal_pane()
    # Created while the kind docked left: the session records that at once.
    assert_equal(_tmux_sessions_settle(desktop, canonical, 2), 2)
    desktop._move_panel_to_edge(PANEL_KIND_TERMINAL, 1, EDGE_FLOAT)
    var first = desktop.terminal_panes[0].tmux_session
    var second = desktop.terminal_panes[1].tmux_session

    desktop.close_project()
    desktop.open_project(root)
    assert_equal(len(desktop.terminal_panes), 2)
    for pane_index in range(2):
        ref dock = desktop.terminal_panes[pane_index].dock
        if desktop.terminal_panes[pane_index].tmux_session == first:
            assert_equal(Int(dock.edge), Int(EDGE_LEFT))
            assert_true(dock.auto_hide)
            # Back rolled up, as it was: nothing has the keyboard there.
            assert_true(dock.is_minimized())
        else:
            assert_equal(desktop.terminal_panes[pane_index].tmux_session, second)
            assert_equal(Int(dock.edge), Int(EDGE_FLOAT))
            assert_equal(Int(dock.home_edge), Int(EDGE_LEFT))
            # Opened after auto-hide became the kind's default.
            assert_true(dock.auto_hide)

    # A move between restarts is recorded too.
    var at = 0 if desktop.terminal_panes[0].tmux_session == second else 1
    desktop._move_panel_to_edge(PANEL_KIND_TERMINAL, at, EDGE_RIGHT)
    var sessions = tmux_project_sessions(canonical)
    for ref session in sessions:
        if session.name == second:
            assert_equal(session.dock, String("right"))

    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)

def test_tmux_keeps_a_trailing_semicolon() raises:
    # tmux took a ";" ending an argument as the end of the command: a
    # startup command "echo x;" was kept, and typed, as "echo x"
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    assert_true(tmux_socket_path().startswith(_test_home()))
    var root = _temp_path(String("_tmux_semi"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    desktop._open_terminal_pane(String("echo tk-semi;"))
    assert_equal(_tmux_sessions_settle(desktop, canonical, 1), 1)
    assert_true(_pane_shows(desktop, String("tk-semi")))
    var sessions = tmux_project_sessions(canonical)
    assert_equal(sessions[0].startup_command, String("echo tk-semi;"))
    desktop.close_project()
    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)


def test_tmux_reattaches_a_command_with_newlines() raises:
    # a Claude prompt in paragraphs, sent from the phone: tmux listed the
    # newlines as they were, which split the session's row, so the
    # session was never found and its pane never came back
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    assert_true(tmux_socket_path().startswith(_test_home()))
    var root = _temp_path(String("_tmux_nl"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    var command = String(": 'one\n\ntwo\tthree \\n \\\\ \\x four'")
    desktop._open_terminal_pane(command)
    desktop._open_terminal_pane(String("echo tk-after"))
    assert_equal(_tmux_sessions_settle(desktop, canonical, 2), 2)
    var name = desktop.terminal_panes[0].tmux_session
    desktop.close_project()
    desktop.open_project(root)
    assert_equal(len(desktop.terminal_panes), 2)
    assert_equal(desktop.terminal_panes[0].tmux_session, name)
    assert_equal(desktop.terminal_panes[0].startup_command, command)
    assert_equal(desktop.terminal_panes[1].startup_command, String("echo tk-after"))
    desktop.close_project()
    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)


def _tmux(var words: List[String]) raises -> String:
    var argv = List[String]()
    argv.append(tmux_binary())
    argv.append(String("-S"))
    argv.append(tmux_socket_path())
    for ref word in words:
        argv.append(word)
    return capture_command(argv).stdout


def test_tmux_commands_reach_only_their_own_session() raises:
    # a bare -t name falls back to the first session it starts: with
    # tk-gone gone, closing its pane killed tk-gone-2
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    assert_true(tmux_socket_path().startswith(_test_home()))
    prepare_tmux_socket_dir(tmux_socket_path())
    _ = _tmux([String("-f"), String("/dev/null"), String("new-session"), String("-d"), String("-s"), String("tk-gone-2")])
    tmux_kill_session(String("tk-gone"))
    tmux_stop(String("tk-gone"))
    tmux_respawn(String("tk-gone"))
    assert_equal(tmux_session_names(), [String("tk-gone-2")])
    tmux_kill_session(String("tk-gone-2"))
    assert_equal(len(tmux_session_names()), 0)
    _ = _tmux([String("kill-server")])


def _run_pane_settles(mut desktop: Desktop, index: Int) -> Bool:
    """Tick until run pane ``index`` has seen its process exit, up to ~5 s."""
    var waited = 0
    while waited < 5000:
        desktop.terminal_tick()
        if desktop.terminal_panes[index].run_exited:
            return True
        sleep_ms(20)
        waited += 20
    return False

def _run_pane_runs(mut desktop: Desktop, index: Int, command: String) raises -> Bool:
    """Tick until run pane ``index``'s wrapper shell has started ``command``
    (a child process of that name), up to 5 s. The wrapper sets its
    Ctrl-C trap before it starts the command, so from then on a Stop ends
    the command and not the wrapper."""
    var deadline = monotonic_ms() + 5000
    while monotonic_ms() < deadline:
        desktop.terminal_tick()
        var pid = String(_tmux([
            String("display-message"), String("-p"), String("-t"),
            String("=") + desktop.terminal_panes[index].tmux_session + String(":"),
            String("#{pane_pid}"),
        ]).strip())
        if len(pid.as_bytes()) > 0:
            var pgrep: List[String] = [
                String("/usr/bin/pgrep"), String("-P"), pid, String("-x"),
                command,
            ]
            if capture_command(pgrep).status == 0:
                return True
        sleep_ms(10)
    return False


def _run_pane_rescanned(mut desktop: Desktop, index: Int) -> Bool:
    """Tick until run pane ``index`` has made its scan for an exit line once
    the start's grace window is over (or seen the process exit), up to
    5 s — after it, an old exit line on screen would have been taken."""
    var deadline = monotonic_ms() + 5000
    while monotonic_ms() < deadline:
        desktop.terminal_tick()
        if not desktop.terminal_panes[index].is_running() \
                or not desktop.terminal_panes[index]._run_rescan:
            return True
        sleep_ms(10)
    return False


def test_tmux_run_pane() raises:
    """Ctrl+R with tmux runs the target as its session's process: the env
    and args arrive, the exit status is read off tmux's exit line, the
    dead pane stays (with its output) across a project close/reopen, and
    Restart runs it again in the same session."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    assert_true(tmux_socket_path().startswith(_test_home()))
    var root = _temp_path(String("_tmux_run"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    var target = RunTarget()
    target.name = String("job")
    target.program = String("/bin/sh")
    target.args.append(String("-c"))
    target.args.append(String("echo got-$TK_X-$0; exit 3"))
    target.args.append(String("it's"))
    target.env.append(String("TK_X=yes"))
    desktop._target_run_in_tmux(target)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_true(desktop.terminal_panes[0].is_run())
    assert_false(desktop.terminal_panes[0].focused)
    assert_true(desktop.terminal_panes[0].tmux_session.endswith("_tmux_run-run-job"))
    assert_true(_run_pane_settles(desktop, 0))
    assert_equal(desktop.terminal_panes[0].run_exit_status, String("3"))
    assert_true(_pane_shows(desktop, String("got-yes-it's")))

    desktop.close_project()
    assert_equal(len(desktop.terminal_panes), 0)
    desktop.open_project(root)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_equal(desktop.terminal_panes[0].run_target, String("job"))
    # Re-attached to the dead pane: its exit line is read back.
    assert_true(_run_pane_settles(desktop, 0))
    assert_equal(desktop.terminal_panes[0].run_exit_status, String("3"))

    desktop.terminal_panes[0].respawn()
    assert_false(desktop.terminal_panes[0].run_exited)
    assert_true(_run_pane_settles(desktop, 0))
    assert_equal(desktop.terminal_panes[0].run_exit_status, String("3"))

    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    assert_equal(len(desktop.terminal_panes), 0)
    assert_equal(len(tmux_project_sessions(canonical)), 0)
    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)


def test_tmux_run_stop_and_restart() raises:
    """Stop is a Ctrl-C: the target dies, the pane stays and reports it.
    Restart runs it again, and the previous run's exit line on screen isn't
    taken for this run's."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_stop"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var target = RunTarget()
    target.name = String("server")
    target.program = String("/bin/sleep")
    target.args.append(String("30"))
    desktop._target_run_in_tmux(target)
    # Running, and still running once the exit-line scan has had its look.
    assert_true(_run_pane_runs(desktop, 0, String("sleep")))
    assert_true(_run_pane_rescanned(desktop, 0))
    assert_true(desktop.terminal_panes[0].is_running())
    desktop._stop_debug_and_run()
    assert_true(_run_pane_settles(desktop, 0))
    assert_equal(desktop.terminal_panes[0].run_exit_status, String("130"))
    assert_equal(len(desktop.terminal_panes), 1)

    desktop.terminal_panes[0].respawn()
    assert_true(_run_pane_runs(desktop, 0, String("sleep")))
    assert_true(_run_pane_rescanned(desktop, 0))
    assert_true(desktop.terminal_panes[0].is_running())

    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)


def test_tmux_test_run() raises:
    """Ctrl+T with tmux runs the tests as their own session's process: a
    restart of the app (a project close/reopen) re-attaches the pane as a
    test run, and a target's run and Stop leave the tests alone."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_tests"))
    _rm_rf(root)
    _ensure_dir(root)
    var desktop = Desktop()
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    var canonical = desktop.project.value()
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("sleep 1; echo 'File \"x.py\", line 3'; exit 1"))
    desktop._target_test_in_tmux(String("/bin/sh"), args, canonical)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_true(desktop.terminal_panes[0].tests)
    assert_false(desktop.terminal_panes[0].focused)
    assert_true(desktop.terminal_panes[0].tmux_session.endswith("_tmux_tests-tests"))
    assert_equal(desktop.terminal_panes[0].header_title(), String("Tests — running"))
    # A target's run, and Stop, are the target's business.
    var target = RunTarget()
    target.name = String("tests")
    target.program = String("/bin/sleep")
    target.args.append(String("30"))
    desktop._target_run_in_tmux(target)
    assert_equal(len(desktop.terminal_panes), 2)
    assert_false(desktop.terminal_panes[1].tests)
    # Let the run's shell set up its Ctrl-C trap before Stop sends one: a
    # Ctrl-C that lands first kills the session, and the reopen below
    # then finds one pane, not two.
    assert_true(_run_pane_runs(desktop, 1, String("sleep")))
    desktop._stop_debug_and_run()
    assert_true(_run_pane_settles(desktop, 0))
    assert_equal(desktop.terminal_panes[0].run_exit_status, String("1"))
    assert_equal(desktop.terminal_panes[0].header_title(), String("Tests — failed (1)"))

    desktop.close_project()
    assert_equal(len(desktop.terminal_panes), 0)
    desktop.open_project(root)
    assert_equal(len(desktop.terminal_panes), 2)
    var ti = 0 if desktop.terminal_panes[0].tests else 1
    assert_true(desktop.terminal_panes[ti].tests)
    assert_false(desktop.terminal_panes[1 - ti].tests)
    assert_true(_run_pane_settles(desktop, ti))
    assert_equal(desktop.terminal_panes[ti].header_title(), String("Tests — failed (1)"))

    var kill = List[String]()
    kill.append(tmux_binary())
    kill.append(String("-S"))
    kill.append(tmux_socket_path())
    kill.append(String("kill-server"))
    _ = capture_command(kill)
    desktop.shutdown()
    _rm_rf(root)


def _feed(mut c: TmuxControl, text: String) -> String:
    var out = List[UInt8]()
    c.feed(text.as_bytes(), out)
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def _commands(mut c: TmuxControl) -> String:
    var cmds = c.take_commands()
    return String(StringSpan(unsafe_from_utf8=Span(cmds)))


def test_tmux_control_protocol() raises:
    """The control-mode stream: the attach's own reply (flag 0) isn't one
    of ours, output before the capture is in the capture and is dropped,
    the capture restores the screen, cursor and modes, and live output is
    unescaped and has tmux's passthrough wrapper taken off."""
    var c = TmuxControl.attach(String("p-shell"), 40, 3)
    # Typed before the client reads commands: held.
    c.input(String("ls").as_bytes())
    assert_equal(_commands(c), String(""))
    assert_equal(_feed(c, String("\x1bP1000p%begin 1 10 0\r\n%end 1 10 0\r\n")), String(""))
    var sent = _commands(c)
    assert_true(sent.startswith(String("refresh-client -C 40x3\n")))
    assert_true(String("capture-pane -p -e -J -S - -t =p-shell:\n") in sent)
    # The held input follows the attach commands, as a paste buffer.
    assert_true(sent.endswith(
        String("set-buffer -b tk-p-shell \"ls\" ; paste-buffer -d -r -b tk-p-shell -t =p-shell:\n")
    ))
    var stream = String("%begin 2 11 1\r\n%end 2 11 1\r\n")
    stream += String("%output %0 early\r\n")
    stream += String("%begin 2 12 1\r\n__tk_pane__%0,3,1,0,3,0,0,0,1,0,1,0,1,0,1,0\r\n%end 2 12 1\r\n")
    stream += String("%begin 2 13 1\r\nold\r\n$ ls\r\n%end 2 13 1\r\n")
    var restored = _feed(c, stream)
    assert_false(c.live)
    restored += _feed(c, String("%begin 2 14 1\r\n%error 2 14 1\r\n"))
    assert_true(c.live)
    assert_false(String("early") in restored)
    assert_true(String("\x1b[0mold\r\n\x1b[0m$ ls") in restored)
    assert_true(String("\x1b[2;4H") in restored)
    assert_true(String("\x1b[?1006h") in restored)
    assert_true(String("\x1b[?1h") in restored)
    # A reply's body that looks like a guard line isn't one.
    _ = _feed(c, String("%begin 3 15 1\r\n%end 9 9 9\r\n%end 3 15 1\r\n"))
    # Live output: octal escapes, another pane's output ignored, and a
    # passthrough sequence split across reads.
    assert_equal(
        _feed(c, String("%output %0 hi\\015\\012\\033[31mx\r\n%output %1 no\r\n")),
        String("hi\r\n\x1b[31mx"),
    )
    assert_equal(
        _feed(c, String("%output %0 a\\033Ptm\r\n")), String("a"),
    )
    assert_equal(
        _feed(c, String("%output %0 ux;\\033\\033]7501;state=idle\\007\\033\\134b\r\n")),
        String("\x1b]7501;state=idle\x07b"),
    )
    # Another DCS is left alone.
    assert_equal(
        _feed(c, String("%output %0 \\033Pq#\r\n")), String("\x1bPq#"),
    )
    _ = _feed(c, String("%exit\r\n\x1b\\"))
    assert_true(c.exited)


def test_tmux_control_restores_an_alternate_screen() raises:
    """Attached while a full-screen program runs: the capture is the
    history and then the alternate screen, and the saved capture the
    normal screen, which goes in first."""
    var c = TmuxControl.attach(String("s"), 10, 2)
    _ = _feed(c, String("\x1bP1000p%begin 1 1 0\r\n%end 1 1 0\r\n"))
    var stream = String("%begin 2 2 1\r\n%end 2 2 1\r\n")
    stream += String("%begin 2 3 1\r\n__tk_pane__%3,0,0,1,2,1,0,0,1,0,0,0,1,0,1,0\r\n%end 2 3 1\r\n")
    stream += String("%begin 2 4 1\r\nhist\r\nVIM1\r\nVIM2\r\n%end 2 4 1\r\n")
    stream += String("%begin 2 5 1\r\nsh1\r\nsh2\r\n%end 2 5 1\r\n")
    var out = _feed(c, stream)
    assert_true(c.live)
    var normal = out.find("hist").or_else(-1)
    var sh = out.find("sh2").or_else(-1)
    var alt = out.find("\x1b[?1049h").or_else(-1)
    var vim = out.find("VIM1").or_else(-1)
    assert_true(0 <= normal and normal < sh and sh < alt and alt < vim)
    assert_true(String("\x1b[?1003h") in out)
    assert_equal(
        _feed(c, String("%output %3 x\r\n")), String("x"),
    )


def test_tmux_control_quotes_input() raises:
    assert_equal(
        quote_bytes(String("a b\x1b[A\"$#;~å").as_bytes()),
        String("a\\040b\\033[A\\042\\044\\043\\073\\176\\303\\245"),
    )
    var c = TmuxControl.attach(String("s"), 10, 2)
    _ = _feed(c, String("\x1bP1000p"))
    _ = _feed(c, String("\n"))
    _ = _commands(c)
    c.paste(String("x"))
    assert_true(String(" paste-buffer -d -r -p -b tk-s ") in _commands(c))
    c.resize(12, 2)
    assert_equal(_commands(c), String("refresh-client -C 12x2\n"))
    c.resize(12, 2)
    assert_equal(_commands(c), String(""))


def _open_tmux_pane(
    root: String, command: String, mut desktop: Desktop, panel: Rect,
) raises:
    _rm_rf(root)
    _ensure_dir(root)
    desktop.config.terminal_tmux = True
    desktop.open_project(root)
    desktop._open_terminal_pane(command)
    var canvas = Canvas(panel.width(), panel.height())
    desktop.terminal_panes[0].paint(canvas, panel)


def _close_tmux_pane(mut desktop: Desktop, root: String) raises:
    desktop.terminal_panes[0].dock.request_close()
    desktop.terminal_tick()
    _ = _tmux([String("kill-server")])
    desktop.shutdown()
    _rm_rf(root)


def test_tmux_pane_keeps_its_own_scrollback() raises:
    """The program's output reaches the pane's emulator, so it has the
    history itself: the wheel scrolls it, a drag selects in it, and
    tmux's copy mode never starts. A shell takes no mouse reports."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_scroll"))
    var desktop = Desktop()
    var panel = Rect(0, 0, 60, 16)
    _open_tmux_pane(root, String("seq 1 200"), desktop, panel)
    # (``200`` is on the command line too: wait for the output itself.)
    var waited = 0
    while desktop.terminal_panes[0].vt.scrollback_rows() <= 100 and waited < 5000:
        desktop.terminal_tick()
        sleep_ms(20)
        waited += 20
    ref pane = desktop.terminal_panes[0]
    assert_true(pane.vt.scrollback_rows() > 100)
    assert_false(pane.vt.tracks_mouse())
    var canvas = Canvas(60, 16)
    pane.paint(canvas, panel)
    assert_true(pane.scroll_bar.bar.metrics().present)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(5, 8), MOUSE_WHEEL_UP, True, False), panel,
    )
    assert_equal(pane.vt.view_offset(), 3)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(0, 4), MOUSE_BUTTON_LEFT, True, False), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 5), MOUSE_BUTTON_LEFT, True, True), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 5), MOUSE_BUTTON_LEFT, False, False), panel,
    )
    assert_true(pane.has_selection())
    var mode = _tmux([
        String("display-message"), String("-p"), String("-t"),
        pane.tmux_session, String("#{pane_in_mode}"),
    ])
    assert_equal(mode, String("0\n"))
    _close_tmux_pane(desktop, root)


def test_tmux_fresh_pane_has_no_scrollback() raises:
    """A new session's blank screen isn't history: attaching at one size
    and painting at a smaller one leaves nothing to scroll back to."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_fresh"))
    var desktop = Desktop()
    _open_tmux_pane(root, String("echo tk-fresh"), desktop, Rect(0, 0, 60, 10))
    assert_true(_pane_shows(desktop, String("tk-fresh")))
    for _ in range(20):
        desktop.terminal_tick()
        sleep_ms(20)
    var canvas = Canvas(60, 10)
    desktop.terminal_panes[0].paint(canvas, Rect(0, 0, 60, 10))
    assert_equal(desktop.terminal_panes[0].vt.scrollback_rows(), 0)
    _close_tmux_pane(desktop, root)


def test_tmux_pane_reflows_on_resize_at_once() raises:
    """A resize rewraps the pane's text in the same frame, before tmux has
    said anything: what made a tmux pane lag a drag was waiting for tmux
    to redraw a screen it had cut off at the new width."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _temp_path(String("_tmux_reflow"))
    var desktop = Desktop()
    var panel = Rect(0, 0, 60, 16)
    _open_tmux_pane(root, String("printf 'A%.0s' $(seq 1 50); echo"), desktop, panel)
    var line = String("")
    for _ in range(50):
        line += String("A")
    assert_true(_pane_shows(desktop, line))
    ref pane = desktop.terminal_panes[0]
    var narrow = Rect(0, 0, 31, 16)
    var canvas = Canvas(31, 16)
    pane.paint(canvas, narrow)
    assert_equal(pane.vt.cols(), 30)
    var thirty = String("")
    for _ in range(30):
        thirty += String("A")
    var rows = pane.vt.tail_rows(16)
    var found = -1
    for row_index in range(len(rows) - 1):
        if String(rows[row_index].rstrip()) == thirty:
            found = row_index
    assert_true(found >= 0)
    assert_equal(String(rows[found + 1].rstrip()), String(line[byte=30:]))
    _close_tmux_pane(desktop, root)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
