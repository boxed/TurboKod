"""Remote access: what ``remote_respond`` answers a client about the
Desktops a host holds (``remote_api.mojo``, docs/remote.md). The socket
itself is the shim's and is driven from a ``ctypes`` host instead."""

from std.ffi import external_call
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.claude_detect import CLAUDE_WAITING
from turbokod.colors import PANE_BG
from turbokod.desktop import Desktop
from turbokod.file_io import delete_path, join_path, parent_path, read_file, stat_file, write_file
from turbokod.geometry import Rect
from turbokod.json import (
    JsonValue, json_get_bool, json_get_int, json_get_string, parse_json,
)
from turbokod.claude_session import stop_claude_session
from turbokod.open_url import opens_in_viewer
from turbokod.posix import monotonic_ms, realpath_or_self, setenv_value, sleep_ms
from turbokod.remote_api import REMOTE_PROTOCOL, push_registry_path, remote_respond
from turbokod.string_utils import starts_with, string_list
from turbokod.terminal_pane import TerminalPane
from turbokod.tmux_session import tmux_available, tmux_kill_session
from support import _ensure_dir, _rm_rf, _run_git, _temp_path, _test_home, setup_test_env


def _heap_desktop() -> Int:
    """A Desktop on the heap, as the hosts hold them: ``remote_respond``
    takes their addresses."""
    var addr = external_call["malloc", Int](size_of[Desktop]())
    var p = Pointer[Desktop, MutUnsafeUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_write(Desktop())
    p[].config.terminal_tmux = False
    return addr


def _desk(handle: Int) -> Pointer[Desktop, MutUnsafeUntrackedOrigin]:
    return Pointer[Desktop, MutUnsafeUntrackedOrigin](unsafe_from_address=handle)


def _free_desktop(handle: Int):
    _desk(handle)[].shutdown()
    _desk(handle).unsafe_deinit_pointee()
    _ = external_call["free", Int](handle)


def _make_repo(dir: String) raises:
    _rm_rf(dir)
    _ensure_dir(dir)
    _ = _run_git(dir, string_list(String("init"), String("-q"), String("-b"), String("main")))
    _ = _run_git(dir, string_list(String("config"), String("user.email"), String("t@example.com")))
    _ = _run_git(dir, string_list(String("config"), String("user.name"), String("T")))
    _ = write_file(join_path(dir, String(".gitignore")), String("build/\n"))
    _ = write_file(
        join_path(dir, String("app.py")),
        String("def greet(name):\n    return \"hi \" + name\n"),
    )
    _ensure_dir(join_path(dir, String("src")))
    _ensure_dir(join_path(dir, String("build")))
    _ = write_file(join_path(dir, String("src/x.txt")), String("x\n"))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("init")))


def _project(name: String) raises -> String:
    var base = _temp_path(name)
    _rm_rf(base)
    _ensure_dir(base)
    base = realpath_or_self(base)
    var root = join_path(base, String("app"))
    _make_repo(root)
    return root


def _ask(desks: List[Int], req: String) raises -> JsonValue:
    return parse_json(remote_respond(desks, req))


def _result(desks: List[Int], req: String) raises -> JsonValue:
    """The result of a request that must succeed."""
    var a = _ask(desks, req)
    if not json_get_bool(a, String("ok"), False):
        raise Error("request failed: " + json_get_string(a, String("error")))
    return a.object_get(String("result")).value().copy()


def _q(text: String) -> String:
    """``text`` as a JSON string literal (the paths here need no escaping)."""
    return String("\"") + text + String("\"")


def test_hello_names_the_protocol_and_echoes_the_id() raises:
    var a = _ask(List[Int](), String("{\"id\": 7, \"op\": \"hello\"}"))
    assert_equal(json_get_int(a, String("id"), -1), 7)
    assert_true(json_get_bool(a, String("ok"), False))
    var r = a.object_get(String("result")).value().copy()
    assert_equal(json_get_string(r, String("app")), String("turbokod"))
    assert_equal(json_get_int(r, String("protocol"), 0), REMOTE_PROTOCOL)
    assert_true(len(json_get_string(r, String("hostname")).as_bytes()) > 0)


def test_bad_requests_are_answered_with_an_error() raises:
    var a = _ask(List[Int](), String("not json"))
    assert_false(json_get_bool(a, String("ok"), True))
    assert_equal(json_get_int(a, String("id"), 0), -1)
    var b = _ask(List[Int](), String("{\"id\": 3, \"op\": \"frobnicate\"}"))
    assert_false(json_get_bool(b, String("ok"), True))
    assert_equal(json_get_int(b, String("id"), 0), 3)
    assert_true("frobnicate" in json_get_string(b, String("error")))
    var c = _ask(
        List[Int](), String("{\"id\": 4, \"op\": \"editors\", \"project\": \"/nope\"}"),
    )
    assert_false(json_get_bool(c, String("ok"), True))
    assert_true("not open" in json_get_string(c, String("error")))


def test_projects_lists_the_open_ones_and_skips_desktops_without() raises:
    var root = _project(String("_remote_projects"))
    var empty = _heap_desktop()
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(empty)
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"projects\"}"))
    assert_equal(result.array_len(), 1)
    var p = result.array_at(0)
    assert_equal(json_get_string(p, String("root")), root)
    assert_equal(json_get_string(p, String("name")), String("app"))
    assert_equal(json_get_string(p, String("group")), root)
    assert_equal(json_get_string(p, String("claude")), String("none"))
    # The main checkout is the one task, live because a Desktop has it.
    var t = _result(desks, String("{\"id\": 2, \"op\": \"tasks\", \"group\": ") + _q(root) + String("}"))
    assert_equal(t.array_len(), 1)
    assert_true(json_get_bool(t.array_at(0), String("main"), False))
    assert_true(json_get_bool(t.array_at(0), String("live"), False))
    assert_equal(json_get_string(t.array_at(0), String("name")), String("main"))
    _free_desktop(empty)
    _free_desktop(handle)


def test_theme_sends_the_ansi_colors_and_pane_defaults() raises:
    var handle = _heap_desktop()
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"theme\"}"))
    var ansi = result.object_get(String("ansi")).value().copy()
    assert_equal(ansi.array_len(), 16)
    ref p = _desk(handle)[].active_theme.palette
    assert_equal(ansi.array_at(1).as_int(), Int(p[1]))
    assert_equal(json_get_int(result, String("pane_bg"), -1), Int(p[Int(PANE_BG)]))
    assert_equal(json_get_string(result, String("name")), _desk(handle)[].active_theme.name)
    var palette = result.object_get(String("palette")).value().copy()
    assert_equal(palette.array_len(), 256)
    assert_equal(palette.array_at(16).as_int(), Int(p[16]))
    _free_desktop(handle)


def test_ls_lists_like_the_file_tree() raises:
    var root = _project(String("_remote_ls"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"ls\", \"project\": ") + _q(root) + String("}"))
    # Directories first, .git and the ignored build/ left out.
    var names = List[String]()
    for ref element in result.arr_v:
        names.append(json_get_string(element, String("name")))
    assert_equal(len(names), 3)
    assert_equal(names[0], String("src"))
    assert_true(json_get_bool(result.array_at(0), String("dir"), False))
    assert_true(String("build") not in names)
    assert_true(String(".git") not in names)
    var sub = _result(desks, String("{\"id\": 2, \"op\": \"ls\", \"project\": ") + _q(root) + String(", \"dir\": \"src\"}"))
    assert_equal(sub.array_len(), 1)
    assert_equal(json_get_string(sub.array_at(0), String("name")), String("x.txt"))
    _free_desktop(handle)


def test_read_a_file_on_disk_sends_its_text_and_the_view() raises:
    var root = _project(String("_remote_read"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    _desk(handle)[].config.wrap_mode = 2
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"read\", \"project\": ") + _q(root) + String(", \"path\": \"app.py\"}"))
    assert_equal(json_get_string(result, String("path")), join_path(root, String("app.py")))
    assert_false(json_get_bool(result, String("open"), True))
    var text = json_get_string(result, String("text"))
    assert_true(starts_with(text, String("def greet(name):\n")))
    assert_equal(json_get_int(result, String("row"), -1), 0)
    var view = result.object_get(String("view")).value().copy()
    assert_equal(json_get_int(view, String("wrap_mode"), -1), 2)
    assert_equal(json_get_int(view, String("indent_size"), -1), 4)
    _free_desktop(handle)


def test_read_an_open_file_sends_the_unsaved_buffer() raises:
    var root = _project(String("_remote_read_open"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var path = join_path(root, String("app.py"))
    _desk(handle)[].open_file(path, Rect(0, 0, 120, 40))
    _desk(handle)[].windows.windows[_desk(handle)[].windows.focused].editor.paste_text(String("# new\n"))
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"read\", \"project\": ") + _q(root) + String(", \"path\": ") + _q(path) + String("}"))
    assert_true(json_get_bool(result, String("open"), False))
    assert_true(json_get_bool(result, String("dirty"), False))
    assert_true(starts_with(json_get_string(result, String("text")), String("# new\n")))
    assert_equal(json_get_int(result, String("row"), -1), 1)
    var e = _result(desks, String("{\"id\": 2, \"op\": \"editors\", \"project\": ") + _q(root) + String("}"))
    assert_equal(e.array_len(), 1)
    assert_equal(json_get_string(e.array_at(0), String("path")), path)
    assert_true(json_get_bool(e.array_at(0), String("focused"), False))
    assert_equal(json_get_int(e.array_at(0), String("row"), -1), 1)
    _free_desktop(handle)


def test_an_image_is_not_opened_as_text() raises:
    """A PNG a chat links to: on the Mac it goes to the system's viewer
    (no editor window of garbage), and the phone's ``read`` refuses it
    rather than send bytes that aren't UTF-8 as JSON text."""
    var root = _project(String("_remote_image"))
    var path = join_path(root, String("shot.png"))
    _ = write_file(path, String("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var before = len(_desk(handle)[].windows.windows)
    _desk(handle)[].open_file_at(String("shot.png"), 0, 0, Rect(0, 0, 120, 40))
    _desk(handle)[].open_file_at(path, 0, 0, Rect(0, 0, 120, 40))
    assert_equal(len(_desk(handle)[].windows.windows), before)
    assert_equal(_desk(handle)[].viewer_opened, path)
    _desk(handle)[].open_file(join_path(root, String("missing.png")), Rect(0, 0, 120, 40))
    assert_equal(_desk(handle)[].viewer_opened, path)
    assert_equal(len(_desk(handle)[].windows.windows), before)
    var desks = List[Int]()
    desks.append(handle)
    var a = _ask(desks, String("{\"id\": 1, \"op\": \"read\", \"project\": ") + _q(root) + String(", \"path\": \"shot.png\"}"))
    assert_false(json_get_bool(a, String("ok"), True))
    assert_true("not a text file" in json_get_string(a, String("error")))
    _free_desktop(handle)
    # Only documents: ``open`` would run an app or a script.
    assert_true(opens_in_viewer(String("/a/B.PNG")))
    assert_true(opens_in_viewer(String("doc.pdf")))
    for path_text in ["/a/Tool.app", "run.command", "/a/x.png/tool", "Makefile", "/a.png.sh"]:
        assert_false(opens_in_viewer(String(path_text)), path_text)


def test_terminals_of_a_project_without_tmux_are_none() raises:
    var root = _project(String("_remote_terms"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"terminals\", \"project\": ") + _q(root) + String("}"))
    assert_equal(result.array_len(), 0)
    # A pane the phone couldn't reach isn't opened for it.
    var n = _ask(desks, String("{\"id\": 2, \"op\": \"new_terminal\", \"claude\": true, \"project\": ") + _q(root) + String("}"))
    assert_false(json_get_bool(n, String("ok"), True))
    assert_true("tmux" in json_get_string(n, String("error")))
    assert_equal(len(_desk(handle)[].terminal_panes), 0)
    _free_desktop(handle)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()


def test_recent_projects_are_the_project_menus() raises:
    var root = _project(String("_remote_recent"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"recent_projects\"}"))
    var found = False
    for ref element in result.arr_v:
        if json_get_string(element, String("root")) == root:
            assert_true(json_get_bool(element, String("open"), False))
            assert_equal(json_get_string(element, String("name")), String("app"))
            found = True
    assert_true(found)
    _free_desktop(handle)


def test_browse_lists_folders_anywhere() raises:
    var root = _project(String("_remote_browse"))
    var base = parent_path(root)
    _ensure_dir(join_path(base, String("Plain")))
    _ensure_dir(join_path(base, String(".hidden")))
    _ = write_file(join_path(base, String("file.txt")), String("x"))
    var desks = List[Int]()
    var result = _result(desks, String("{\"id\": 1, \"op\": \"browse\", \"dir\": ") + _q(base) + String("}"))
    assert_equal(json_get_string(result, String("dir")), base)
    assert_equal(json_get_string(result, String("parent")), parent_path(base))
    var entries = result.object_get(String("entries")).value().copy()
    # Folders only, no dotfolders, case-insensitive order; a checkout is
    # marked.
    assert_equal(entries.array_len(), 2)
    assert_equal(json_get_string(entries.array_at(0), String("name")), String("app"))
    assert_true(json_get_bool(entries.array_at(0), String("git"), False))
    assert_equal(json_get_string(entries.array_at(1), String("name")), String("Plain"))
    assert_false(json_get_bool(entries.array_at(1), String("git"), True))


def test_open_project_queues_it_for_the_host() raises:
    var root = _project(String("_remote_open"))
    var desks = List[Int]()
    var result = _result(desks, String("{\"id\": 1, \"op\": \"open_project\", \"path\": ") + _q(root) + String("}"))
    assert_equal(json_get_string(result, String("root")), root)
    var buffer = List[UInt8](length=4096, fill=UInt8(0))
    var n = Int(external_call["tk_rsock_take_open", Int](buffer.unsafe_ptr(), 4096))
    assert_equal(n, len(root.as_bytes()))
    assert_equal(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n))), root)
    assert_equal(Int(external_call["tk_rsock_take_open", Int](buffer.unsafe_ptr(), 4096)), -1)
    var bad = _ask(desks, String("{\"id\": 2, \"op\": \"open_project\", \"path\": \"/nope/missing\"}"))
    assert_false(json_get_bool(bad, String("ok"), True))


def _take_closes() -> List[String]:
    var out = List[String]()
    var buffer = List[UInt8](length=4096, fill=UInt8(0))
    while True:
        var n = Int(external_call["tk_rsock_take_close", Int](buffer.unsafe_ptr(), 4096))
        if n < 0:
            break
        out.append(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n))))
    return out^


def test_close_project_queues_its_windows_for_the_host() raises:
    """``close_project`` queues the window on a root for the host to close;
    with ``repo``, every window of the repository, its tasks' too. Another
    repository's window, and a root no window has, aren't queued."""
    var root = _project(String("_remote_close"))
    var task = join_path(parent_path(root), String("app.tasks/fix"))
    _ = _run_git(root, string_list(String("worktree"), String("add"), String("-q"), String("-b"), String("fix"), task))
    var other = _project(String("_remote_close_other"))
    var main = _heap_desktop()
    _desk(main)[].open_project(root)
    var tasked = _heap_desktop()
    _desk(tasked)[].open_project(task)
    var elsewhere = _heap_desktop()
    _desk(elsewhere)[].open_project(other)
    var desks = List[Int]()
    desks.append(main)
    desks.append(tasked)
    desks.append(elsewhere)
    var one = _result(desks, String("{\"id\": 1, \"op\": \"close_project\", \"path\": ") + _q(task) + String("}"))
    assert_equal(one.object_get(String("closing")).value().array_len(), 1)
    var closes = _take_closes()
    assert_equal(len(closes), 1)
    assert_equal(closes[0], task)
    _ = _result(desks, String("{\"id\": 2, \"op\": \"close_project\", \"path\": ") + _q(root) + String(", \"repo\": true}"))
    closes = _take_closes()
    assert_equal(len(closes), 2)
    assert_equal(closes[0], root)
    assert_equal(closes[1], task)
    # Without ``repo`` the main checkout's root is only its own window.
    _ = _result(desks, String("{\"id\": 3, \"op\": \"close_project\", \"path\": ") + _q(root) + String("}"))
    closes = _take_closes()
    assert_equal(len(closes), 1)
    var missing = _ask(desks, String("{\"id\": 4, \"op\": \"close_project\", \"path\": \"/nope\", \"repo\": true}"))
    assert_true("not open" in json_get_string(missing, String("error")))
    assert_equal(len(_take_closes()), 0)
    _free_desktop(main)
    _free_desktop(tasked)
    _free_desktop(elsewhere)


def test_new_project_makes_a_repository_and_queues_it() raises:
    """``new_project`` makes the folder, a git repository by default (so
    it opens as itself, not as a checkout it's inside), and queues it for
    the host as ``open_project`` does. What's there is never touched."""
    var base = parent_path(_project(String("_remote_new_project")))
    var desks = List[Int]()
    var request = String("{\"id\": 1, \"op\": \"new_project\", \"dir\": ") + _q(base) + String(", \"name\": \"fresh\"}")
    var result = _result(desks, request)
    var path = join_path(base, String("fresh"))
    assert_equal(json_get_string(result, String("root")), path)
    assert_true(stat_file(join_path(path, String(".git"))).ok)
    var buffer = List[UInt8](length=4096, fill=UInt8(0))
    var n = Int(external_call["tk_rsock_take_open", Int](buffer.unsafe_ptr(), 4096))
    assert_equal(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n))), path)
    var again = _ask(desks, request)
    assert_true("already exists" in json_get_string(again, String("error")))
    var plain = _result(desks, String("{\"id\": 2, \"op\": \"new_project\", \"dir\": ") + _q(base) + String(", \"name\": \"plain\", \"git\": false}"))
    assert_false(stat_file(join_path(json_get_string(plain, String("root")), String(".git"))).ok)
    _ = external_call["tk_rsock_take_open", Int](buffer.unsafe_ptr(), 4096)
    for name in [String("a/b"), String(".hidden"), String("  ")]:
        var no = _ask(desks, String("{\"id\": 3, \"op\": \"new_project\", \"dir\": ") + _q(base) + String(", \"name\": ") + _q(name) + String("}"))
        assert_true("not a folder name" in json_get_string(no, String("error")))
    assert_equal(Int(external_call["tk_rsock_take_open", Int](buffer.unsafe_ptr(), 4096)), -1)


def test_symbols_build_the_index_across_requests() raises:
    var root = _project(String("remote_symbols"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var request = (
        String("{\"id\": 1, \"op\": \"symbols\", \"fresh\": true, \"query\": \"gree\", \"project\": ")
        + _q(root) + String("}")
    )
    var result = _result(desks, request)
    var tries = 0
    while not json_get_bool(result, String("ready"), False) and tries < 100:
        result = _result(desks, request.replace(String("true"), String("false")))
        tries += 1
    assert_true(json_get_bool(result, String("ready"), False))
    var hits = result.object_get(String("hits")).value().copy()
    assert_equal(hits.array_len(), 1)
    var hit = hits.array_at(0)
    assert_equal(json_get_string(hit, String("name")), String("greet"))
    assert_equal(json_get_string(hit, String("path")), join_path(root, String("app.py")))
    assert_equal(json_get_int(hit, String("line"), 0), 1)
    _free_desktop(handle)


def _projects_unseen(desks: List[Int]) raises -> Int:
    var projects = _result(desks, String("{\"id\": 1, \"op\": \"projects\"}"))
    return json_get_int(projects.array_at(0), String("unseen"), -1)


def test_terminal_seen_clears_the_pings_of_that_terminal() raises:
    """Looking at a terminal on the phone takes its pings off the project's
    bell; another terminal's stay."""
    var root = _project(String("remote_seen"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    for name in ["app-claude", "app-shell"]:
        var pane = TerminalPane()
        pane.tmux_session = String(name)
        pane.attention_events = 1
        _desk(handle)[].terminal_panes.append(pane^)
    assert_equal(_desk(handle)[].take_attention_events(), 2)
    assert_equal(_projects_unseen(desks), 2)
    _ = _result(desks, String("{\"id\": 2, \"op\": \"terminal_seen\", \"session\": \"app-claude\"}"))
    assert_equal(_projects_unseen(desks), 1)
    assert_equal(_desk(handle)[].terminal_panes[0].dock.attention_unseen, 0)
    assert_equal(_desk(handle)[].terminal_panes[1].dock.attention_unseen, 1)
    # A session no pane shows changes nothing, and none at all is an error.
    _ = _result(desks, String("{\"id\": 3, \"op\": \"terminal_seen\", \"session\": \"gone\"}"))
    assert_equal(_projects_unseen(desks), 1)
    var none = _ask(desks, String("{\"id\": 4, \"op\": \"terminal_seen\"}"))
    assert_false(json_get_bool(none, String("ok"), True))
    _free_desktop(handle)


def test_terminals_say_which_one_pinged() raises:
    """A terminal's unseen pings are in its row of ``terminals``: the bell
    on the project leads to it. Skipped without tmux; the server is the
    scratch ``$HOME``'s own (``setup_test_env``)."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _project(String("remote_pinged"))
    var handle = _heap_desktop()
    _desk(handle)[].config.terminal_tmux = True
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    _desk(handle)[]._open_terminal_pane(String("cat"))
    _desk(handle)[]._open_terminal_pane(String("true"))
    var request = String("{\"id\": 1, \"op\": \"terminals\", \"project\": ") + _q(root) + String("}")
    var terminals = _result(desks, request)
    var deadline = monotonic_ms() + 10000
    while terminals.array_len() < 2:
        assert_true(monotonic_ms() < deadline)
        _desk(handle)[].terminal_tick()
        sleep_ms(20)
        terminals = _result(desks, request)
    _desk(handle)[].terminal_panes[0].attention_events = 1
    _ = _desk(handle)[].take_attention_events()
    var pinged = _desk(handle)[].terminal_panes[0].tmux_session
    var quiet = _desk(handle)[].terminal_panes[1].tmux_session
    terminals = _result(desks, request)
    for ref terminal in terminals.arr_v:
        var session = json_get_string(terminal, String("session"))
        assert_true(session == pinged or session == quiet)
        assert_equal(json_get_int(terminal, String("unseen"), -1), 1 if session == pinged else 0)
    _ = tmux_kill_session(pinged)
    _ = tmux_kill_session(quiet)
    _free_desktop(handle)


def test_claude_sessions_lists_none_without_claude_panes() raises:
    var root = _project(String("remote_claude"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var result = _result(desks, String("{\"id\": 1, \"op\": \"claude_sessions\"}"))
    assert_true(result.is_array())
    assert_equal(result.array_len(), 0)
    _free_desktop(handle)


def test_claude_sessions_say_which_pinged() raises:
    """A Claude pane's unseen pings are in its row of ``claude_sessions``:
    a Claude waiting since before anyone looked isn't "Needs you", one
    that just finished a turn is, until ``terminal_seen``. Skipped
    without tmux."""
    if not tmux_available():
        print("SKIP: tmux is not installed")
        return
    var root = _project(String("remote_claude_pinged"))
    var handle = _heap_desktop()
    _desk(handle)[].config.terminal_tmux = True
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    _desk(handle)[]._open_terminal_pane(String("cat"))
    _desk(handle)[].terminal_panes[0]._claude_title_state = CLAUDE_WAITING
    var session = _desk(handle)[].terminal_panes[0].tmux_session
    var request = String("{\"id\": 1, \"op\": \"claude_sessions\"}")
    var sessions = _result(desks, request)
    assert_equal(sessions.array_len(), 1)
    assert_equal(json_get_string(sessions.arr_v[0], String("claude")), String("idle"))
    assert_equal(json_get_int(sessions.arr_v[0], String("unseen"), -1), 0)
    _desk(handle)[].terminal_panes[0].attention_events = 1
    _ = _desk(handle)[].take_attention_events()
    sessions = _result(desks, request)
    assert_equal(json_get_int(sessions.arr_v[0], String("unseen"), -1), 1)
    _ = _result(
        desks, String("{\"id\": 2, \"op\": \"terminal_seen\", \"session\": ") + _q(session) + "}",
    )
    sessions = _result(desks, request)
    assert_equal(json_get_int(sessions.arr_v[0], String("unseen"), -1), 0)
    _ = tmux_kill_session(session)
    _free_desktop(handle)


def test_a_chat_from_the_phone() raises:
    """``new_chat`` starts one on a message; ``chats`` says what it's about,
    what Claude wants, and which one pinged; ``chat_seen`` clears that."""
    _ = setenv_value(String("TK_CLAUDE"), realpath_or_self(String("tests/fixtures/fake_claude.py")))
    var root = _project(String("remote_chat"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var made = _result(
        desks, String("{\"id\": 1, \"op\": \"new_chat\", \"prompt\": \"permission\", \"project\": ") + _q(root) + "}",
    )
    var dir = json_get_string(made, String("dir"))
    assert_true(starts_with(dir, String("/")))
    var deadline = monotonic_ms() + 10000
    var chat = made.copy()
    while json_get_string(chat, String("claude")) != "blocked":
        assert_true(monotonic_ms() < deadline)
        _desk(handle)[].terminal_tick()
        _ = _desk(handle)[].take_attention_events()
        sleep_ms(10)
        chat = _result(desks, String("{\"id\": 2, \"op\": \"chats\"}")).array_at(0)
    assert_equal(json_get_string(chat, String("dir")), dir)
    assert_equal(json_get_string(chat, String("root")), root)
    assert_equal(json_get_string(chat, String("title")), String("permission"))
    assert_equal(json_get_string(chat, String("detail")), String("Bash: rm -rf build"))
    assert_equal(json_get_int(chat, String("unseen"), -1), 1)
    _ = _result(desks, String("{\"id\": 3, \"op\": \"chat_seen\", \"dir\": ") + _q(dir) + "}")
    assert_equal(_projects_unseen(desks), 0)
    var elsewhere = _result(desks, String("{\"id\": 4, \"op\": \"chats\", \"project\": \"/nowhere\"}"))
    assert_equal(elsewhere.array_len(), 0)
    stop_claude_session(dir)
    _free_desktop(handle)


def test_follow_sends_the_focused_editor_and_its_text_when_changed() raises:
    var root = _project(String("remote_follow"))
    var handle = _heap_desktop()
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var request = String("{\"id\": 1, \"op\": \"follow\", \"project\": ") + _q(root) + String("}")
    var none = _result(desks, request)
    assert_equal(json_get_string(none, String("path")), String(""))
    var app = join_path(root, String("app.py"))
    _desk(handle)[].open_file(app, Rect(0, 0, 120, 40))
    var first = _result(desks, request)
    assert_equal(json_get_string(first, String("path")), app)
    var change = json_get_int(first, String("change"), -1)
    var file = first.object_get(String("file")).value().copy()
    assert_true(starts_with(json_get_string(file, String("text")), String("def greet")))
    # Up to date: no text again.
    var same = _result(desks, String("{\"id\": 2, \"op\": \"follow\", \"project\": ") + _q(root)
        + String(", \"path\": ") + _q(app) + String(", \"change\": ") + String(change) + String("}"))
    assert_true(same.object_index(String("file")) < 0)
    # An edit: the text comes again.
    _desk(handle)[].windows.windows[_desk(handle)[].windows.focused].editor.paste_text(String("# edited\n"))
    var after = _result(desks, String("{\"id\": 3, \"op\": \"follow\", \"project\": ") + _q(root)
        + String(", \"path\": ") + _q(app) + String(", \"change\": ") + String(change) + String("}"))
    assert_true(json_get_int(after, String("change"), -1) != change)
    var edited = after.object_get(String("file")).value().copy()
    assert_true(starts_with(json_get_string(edited, String("text")), String("# edited")))
    _free_desktop(handle)


def test_register_push_keeps_one_entry_per_phone() raises:
    _ = delete_path(push_registry_path())
    var desks = List[Int]()
    var first = _result(desks, String(
        "{\"id\": 1, \"op\": \"register_push\", \"phone\": \"A\", \"device\": \"d1\", \"env\": \"sandbox\"}"
    ))
    assert_equal(json_get_int(first, String("phones"), -1), 1)
    _ = _result(desks, String("{\"id\": 2, \"op\": \"register_push\", \"phone\": \"B\", \"device\": \"d2\"}"))
    # A again, now with its Live Activity's token: replaced, not added.
    var again = _result(desks, String(
        "{\"id\": 3, \"op\": \"register_push\", \"phone\": \"A\", \"device\": \"d1\", \"activity\": \"t1\"}"
    ))
    assert_equal(json_get_int(again, String("phones"), -1), 2)
    var saved = parse_json(read_file(push_registry_path())).object_get(String("phones")).value().copy()
    assert_equal(saved.array_len(), 2)
    assert_equal(json_get_string(saved.array_at(0), String("phone")), String("B"))
    assert_equal(json_get_string(saved.array_at(1), String("activity")), String("t1"))
    var bad = _ask(desks, String("{\"id\": 4, \"op\": \"register_push\"}"))
    assert_false(json_get_bool(bad, String("ok"), True))


def test_new_task_makes_the_worktree_in_the_repositorys_desktop() raises:
    """``new_task`` makes a task as the New Task dialog does: the worktree
    off the UI thread, then the task with Claude (here ``true``) started
    on the prompt. A name that gives no branch, an existing one and a
    repository with no window are refused."""
    var root = _project(String("_remote_new_task"))
    var handle = _heap_desktop()
    _desk(handle)[].config.task_command = String("true")
    _desk(handle)[].open_project(root)
    var desks = List[Int]()
    desks.append(handle)
    var request = String("{\"id\": 1, \"op\": \"new_task\", \"group\": ") + _q(root) \
        + String(", \"name\": \"Fix it\", \"prompt\": \"go\"}")
    var result = _result(desks, request)
    var path = join_path(parent_path(root), String("app.tasks/fix-it"))
    assert_equal(json_get_string(result, String("path")), path)
    assert_equal(json_get_string(result, String("name")), String("fix-it"))
    # One at a time, as in the dialog.
    var busy = _ask(desks, request)
    assert_false(json_get_bool(busy, String("ok"), True))
    var screen = Rect(0, 0, 120, 40)
    var deadline = monotonic_ms() + 20000
    _desk(handle)[].tasks_tick(screen)
    while _desk(handle)[].task_runner.is_active():
        assert_true(monotonic_ms() < deadline)
        sleep_ms(10)
        _desk(handle)[].tasks_tick(screen)
    # No host registry here, so the Desktop switched to it in place.
    assert_equal(_desk(handle)[].project.value(), path)
    assert_equal(_desk(handle)[].terminal_panes[0].startup_command, String("true 'go'"))
    var t = _result(desks, String("{\"id\": 2, \"op\": \"tasks\", \"group\": ") + _q(root) + String("}"))
    assert_equal(t.array_len(), 2)
    assert_equal(json_get_string(t.array_at(1), String("name")), String("fix-it"))
    assert_true(json_get_bool(t.array_at(1), String("live"), False))
    # The task's own Desktop answers for its repository too.
    var again = _ask(desks, request)
    assert_true("already exists" in json_get_string(again, String("error")))
    var blank = _ask(desks, String("{\"id\": 3, \"op\": \"new_task\", \"group\": ") + _q(root) + String(", \"name\": \"--\"}"))
    assert_true("name" in json_get_string(blank, String("error")))
    var nowhere = _ask(desks, String("{\"id\": 4, \"op\": \"new_task\", \"group\": \"/nope\", \"name\": \"x\"}"))
    assert_true("no window" in json_get_string(nowhere, String("error")))
    _free_desktop(handle)


def test_keychain_says_whether_it_is_locked_and_wants_a_password() raises:
    """``keychain`` answers the login keychain's state (whatever it is
    here); ``unlock_keychain`` without a password is refused before
    macOS is asked. A real unlock isn't tried on the user's keychain:
    ``scripts/keychain_check.py`` checks the shim on a scratch one."""
    var desks = List[Int]()
    var k = _result(desks, String("{\"id\": 1, \"op\": \"keychain\"}"))
    assert_true(json_get_bool(k, String("known"), False))
    # Locked is either lock; the push goes by the login keychain's alone.
    if json_get_bool(k, String("login_locked"), True):
        assert_true(json_get_bool(k, String("locked"), False))
    assert_true(Bool(k.object_get(String("locked"))))
    var no = _ask(desks, String("{\"id\": 2, \"op\": \"unlock_keychain\", \"password\": \"\"}"))
    assert_false(json_get_bool(no, String("ok"), True))
    assert_true("no password" in json_get_string(no, String("error")))


def test_stats_say_how_busy_the_mac_is() raises:
    """``stats``: the shim's sampler starts on the first request, which
    may answer ``ready: false``, and has the CPU a second later; the
    startup disk is there by its volume name, the busiest processes by
    their program's name, and ``claude`` is the relay's ``limits.json``
    as it is."""
    var desks = List[Int]()
    var claude_dir = join_path(_test_home(), String(".config/turbokod/claude"))
    _ensure_dir(claude_dir)
    var limits = join_path(claude_dir, String("limits.json"))
    _ = delete_path(limits)
    var before = _result(desks, String("{\"id\": 1, \"op\": \"stats\"}"))
    assert_true(before.object_get(String("claude")).value().is_null())
    _ = write_file(limits, String(
        "{\"at\":1798440000,\"limits\":[{\"kind\":\"five_hour\",\"utilization\":0.25,"
        + "\"resets_at\":1798443000,\"status\":\"allowed\"}]}"
    ))
    var deadline = monotonic_ms() + 5000
    var s = _result(desks, String("{\"id\": 2, \"op\": \"stats\"}"))
    while (
        not json_get_bool(s, String("ready"), False)
        or s.object_get(String("cpu")).value().is_null()
    ) and monotonic_ms() < deadline:
        sleep_ms(100)
        s = _result(desks, String("{\"id\": 3, \"op\": \"stats\"}"))
    var cpu = s.object_get(String("cpu")).value().copy()
    assert_true(cpu.is_float() or cpu.is_int())
    assert_true(json_get_int(s, String("cores"), 0) > 0)
    var found_root = False
    for ref disk in s.object_get(String("disks")).value().arr_v:
        if json_get_string(disk, String("path")) == String("/"):
            found_root = True
            var total = json_get_int(disk, String("total"), 0)
            var free = json_get_int(disk, String("free"), -1)
            assert_true(total > 0 and free >= 0 and free <= total)
            var name = json_get_string(disk, String("name"))
            assert_true(len(name.as_bytes()) > 0 and name != String("/"))
    assert_true(found_root)
    for ref process in s.object_get(String("top")).value().arr_v:
        var name = json_get_string(process, String("name"))
        assert_true(len(name.as_bytes()) > 0 and not ("/" in name))
        assert_true(json_get_int(process, String("pid"), 0) > 0)
    var claude = s.object_get(String("claude")).value().copy()
    assert_equal(json_get_int(claude, String("at"), 0), 1798440000)
    var first = claude.object_get(String("limits")).value().array_at(0)
    assert_equal(json_get_string(first, String("kind")), String("five_hour"))
    assert_equal(json_get_int(first, String("resets_at"), 0), 1798443000)
