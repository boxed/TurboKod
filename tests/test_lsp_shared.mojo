"""One language server shared by several windows (``lsp_shared.mojo``).

Each test plays two project windows: two ``LspManager``s with the same
``LspPool``, each rooted in its own scratch directory, against
``tests/fixtures/mock_lsp.py``. The mock's request log is what shows the
*server's* side — how many processes were initialized, which folders it was
told about, who answered what.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.file_io import delete_path, read_file, stat_file, write_file
from turbokod.json import JsonValue, parse_json
from turbokod.lsp_dispatch import LspManager
from turbokod.capped_text import CappedText
from turbokod.json import json_int
from turbokod.lsp import LSP_NOTIFICATION, LspIncoming
from turbokod.lsp_shared import (
    _INBOX_MAX, _Session, free_pool, new_pool, pool_at, workspace_folder,
)
from turbokod.posix import getcwd_path, monotonic_ms, which
from turbokod.string_utils import split_lines_no_trailing

from support import _process_dir_name, _sweep_process_dirs, setup_test_env


def _scratch_dir(name: String) -> String:
    """Per-process scratch dir under ``.build`` (see test_lsp_conformance)."""
    var build = getcwd_path() + String("/.build")
    var base = build + String("/lsp_shared")
    var own = base + String("/") + _process_dir_name()
    var dir = own + String("/") + name
    for d in [build, base, own, dir]:
        _ = external_call["mkdir", Int32](
            (d + String("\0")).unsafe_ptr(), UInt32(0o755),
        )
    _sweep_process_dirs(base)
    return dir^


def _mock_argv(scenario: String, log_path: String) -> List[String]:
    """The mock's command line. Identical for both windows of a test — that
    is what makes them the same server to the pool."""
    var argv = List[String]()
    argv.append(which(String("python3")))
    argv.append(getcwd_path() + String("/tests/fixtures/mock_lsp.py"))
    argv.append(getcwd_path() + String("/tests/fixtures/lsp/") + scenario)
    argv.append(log_path)
    return argv^


def _pump(mut a: LspManager, mut b: LspManager, rounds: Int = 60):
    for _ in range(rounds):
        _ = a.tick()
        _ = b.tick()
        _ = external_call["usleep", Int32](UInt32(5_000))


def _tick_before(
    mut a: LspManager, mut b: LspManager, deadline: Int, what: String,
) raises:
    """One wait step: tick both windows, sleep 5 ms, raise if ``deadline``
    (``monotonic_ms``) has passed while still waiting for ``what``."""
    if monotonic_ms() > deadline:
        raise Error(String("timed out waiting for ") + what)
    _ = a.tick()
    _ = b.tick()
    _ = external_call["usleep", Int32](UInt32(5_000))


def _until_ready(mut a: LspManager, mut b: LspManager) raises:
    for _ in range(400):
        _ = a.tick()
        _ = b.tick()
        if a.is_ready() and b.is_ready():
            return
        if a.is_failed() or b.is_failed():
            raise Error(
                String("failed: ") + a.failure_reason + String(" / ")
                + b.failure_reason,
            )
        _ = external_call["usleep", Int32](UInt32(10_000))
    raise Error(String("never ready; stderr=") + a.captured_stderr())


def _sent(log_path: String) raises -> List[JsonValue]:
    """Every message the mock received, parsed."""
    var out = List[JsonValue]()
    if not stat_file(log_path).ok:
        return out^
    var lines = split_lines_no_trailing(read_file(log_path))
    for ref line in lines:
        if len(line.as_bytes()) == 0:
            continue
        try:
            out.append(parse_json(line))
        except:
            continue
    return out^


def _await_count(
    mut a: LspManager, mut b: LspManager, log_path: String, method: String,
    want: Int,
) raises -> Int:
    """How many ``method`` messages the mock has logged, pumping (up to ~3 s)
    until it reaches ``want``. The mock writes its log as it reads, so a
    message the client just sent may not be in it yet."""
    var n = 0
    for _ in range(300):
        n = _count(_sent(log_path), method)
        if n >= want:
            return n
        _ = a.tick()
        _ = b.tick()
        _ = external_call["usleep", Int32](UInt32(10_000))
    return n


def _count(msgs: List[JsonValue], method: String) -> Int:
    var n = 0
    for ref message in msgs:
        var m = message.object_get(String("method"))
        if m and m.value().is_string() and m.value().as_str() == method:
            n += 1
    return n


def _folder_changes(msgs: List[JsonValue], key: String) -> List[String]:
    """URIs listed under ``event.<key>`` ("added" / "removed") across every
    didChangeWorkspaceFolders the server got."""
    var out = List[String]()
    for ref message in msgs:
        var m = message.object_get(String("method"))
        if not m or m.value().as_str() != String(
            "workspace/didChangeWorkspaceFolders",
        ):
            continue
        var event = message.object_get(String("params")).value().object_get(
            String("event"),
        ).value().copy()
        var folders = event.object_get(key).value().copy()
        for ref element in folders.arr_v:
            out.append(
                element.object_get(String("uri")).value().as_str(),
            )
    return out^


def _responses_to(msgs: List[JsonValue], id: Int) -> Int:
    """How many replies the client sent to server request ``id``."""
    var n = 0
    for ref message in msgs:
        if message.object_has(String("method")):
            continue
        var v = message.object_get(String("id"))
        if v and v.value().is_int() and v.value().as_int() == id:
            n += 1
    return n


struct _Fixture:
    var pool: Int
    var log: String
    var root_a: String
    var root_b: String
    var file_a: String
    var file_b: String

    def __init__(out self, name: String) raises:
        self.pool = new_pool()
        var dir = _scratch_dir(name)
        self.log = dir + String("/sent.jsonl")
        _ = delete_path(self.log)
        self.root_a = dir + String("/project_a")
        self.root_b = dir + String("/project_b")
        for d in [self.root_a, self.root_b]:
            _ = external_call["mkdir", Int32](
                (d + String("\0")).unsafe_ptr(), UInt32(0o755),
            )
        self.file_a = self.root_a + String("/a.py")
        self.file_b = self.root_b + String("/b.py")
        assert_true(write_file(self.file_a, String("x = 1\n")))
        assert_true(write_file(self.file_b, String("y = 2\n")))



def test_second_window_joins_the_running_server() raises:
    var fixture = _Fixture(String("join"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    assert_true(a.is_shared() and b.is_shared())
    assert_equal(pool_at(fixture.pool)[].channel_count(), 1)
    # One process, initialized once; the second root arrived as a folder.
    _ = _await_count(
        a, b, fixture.log, String("workspace/didChangeWorkspaceFolders"), 1,
    )
    _ = _await_count(a, b, fixture.log, String("initialized"), 1)
    _pump(a, b, 10)
    var sent = _sent(fixture.log)
    assert_equal(_count(sent, String("initialize")), 1)
    assert_equal(_count(sent, String("initialized")), 1)
    var added = _folder_changes(sent, String("added"))
    assert_equal(len(added), 1)
    assert_equal(added[0], String("file://") + fixture.root_b)
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_each_window_gets_the_diagnostics_and_replies_for_its_own_files() raises:
    var fixture = _Fixture(String("route"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    a.notify_opened(fixture.file_a, String("x = 1\n"))
    b.notify_opened(fixture.file_b, String("y = 2\n"))
    var deadline = monotonic_ms() + 3_000
    while not (
        a.has_unconsumed_diagnostics_for(fixture.file_a)
        and b.has_unconsumed_diagnostics_for(fixture.file_b)
    ):
        _tick_before(a, b, deadline, String("each window's diagnostics"))
    assert_false(a.has_unconsumed_diagnostics_for(fixture.file_b))
    assert_false(b.has_unconsumed_diagnostics_for(fixture.file_a))
    # A reply goes to the window that asked, not whichever ticks first.
    assert_true(b.request_hover(fixture.file_b, 0, 0, String("y = 2\n")))
    deadline = monotonic_ms() + 3_000
    while not b.has_pending_hover():
        _tick_before(a, b, deadline, String("b's hover reply"))
    assert_false(a.has_pending_hover())
    assert_equal(b.take_hover_text(), String("shared hover"))
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_capability_registrations_reach_every_window_and_are_answered_once() raises:
    var fixture = _Fixture(String("register"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    # The mock registers rangeFormatting (request id 10000) on this open.
    a.notify_opened(fixture.file_a, String("x = 1\n"))
    var key = String("documentRangeFormattingProvider")
    var deadline = monotonic_ms() + 3_000
    while not (a.server_supports(key) and b.server_supports(key)):
        _tick_before(a, b, deadline, String("the registration in both windows"))
    while _responses_to(_sent(fixture.log), 10000) == 0:
        _tick_before(a, b, deadline, String("the registration's reply"))
    # Settle briefly so a second (wrong) reply would have reached the log.
    _pump(a, b, 20)
    assert_equal(_responses_to(_sent(fixture.log), 10000), 1)
    # A window that joins afterwards learns it too.
    var c = LspManager()
    var root_c = fixture.root_a + String("/nested_c")
    _ = external_call["mkdir", Int32](
        (root_c + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    c.start_with(String("python"), argv, root_c, pool=fixture.pool)
    _until_ready(a, c)
    assert_true(c.is_shared())
    assert_true(c.server_supports(key))
    a.shutdown()
    b.shutdown()
    c.shutdown()
    free_pool(fixture.pool)


def test_closing_one_window_leaves_the_server_running_for_the_other() raises:
    var fixture = _Fixture(String("close"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    a.notify_opened(fixture.file_a, String("x = 1\n"))
    _pump(a, b)
    # Window A (the one that spawned the server) goes away first.
    a.shutdown()
    _ = _await_count(
        a, b, fixture.log, String("workspace/didChangeWorkspaceFolders"), 2,
    )
    _pump(a, b, 10)
    var sent = _sent(fixture.log)
    assert_equal(_count(sent, String("shutdown")), 0)
    assert_equal(_count(sent, String("textDocument/didClose")), 1)
    var removed = _folder_changes(sent, String("removed"))
    assert_equal(len(removed), 1)
    assert_equal(removed[0], String("file://") + fixture.root_a)
    assert_true(b.is_ready())
    assert_true(b.request_hover(fixture.file_b, 0, 0, String("y = 2\n")))
    var deadline = monotonic_ms() + 3_000
    while not b.has_pending_hover():
        _tick_before(a, b, deadline, String("b's hover reply"))
    # The last one out shuts it down for real, and the pool forgets it.
    b.shutdown()
    sent = _sent(fixture.log)
    assert_equal(_count(sent, String("shutdown")), 1)
    assert_equal(_count(sent, String("exit")), 1)
    assert_equal(pool_at(fixture.pool)[].channel_count(), 0)
    free_pool(fixture.pool)


def test_workspace_symbols_leave_out_other_windows_projects() raises:
    """A shared server searches every folder; each window sees its own
    project's symbols plus library ones, never another project's."""
    var fixture = _Fixture(String("wssym"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    _ = _await_count(
        a, b, fixture.log, String("workspace/didChangeWorkspaceFolders"), 1,
    )
    for which_one in range(2):
        if which_one == 0:
            assert_true(a.request_workspace_symbols(String("In")))
        else:
            assert_true(b.request_workspace_symbols(String("In")))
        for _ in range(100):
            _ = a.tick()
            _ = b.tick()
            if a.has_pending_workspace_symbols() \
                    or b.has_pending_workspace_symbols():
                break
            _ = external_call["usleep", Int32](UInt32(5_000))
        var got = a.take_workspace_symbols() if which_one == 0 \
            else b.take_workspace_symbols()
        var names = List[String]()
        for ref got_item in got:
            names.append(got_item.name)
        assert_equal(len(names), 2)
        assert_equal(
            names[0], String("InFolderA") if which_one == 0 else String("InFolderB"),
        )
        assert_equal(names[1], String("InLibrary"))
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_pop_ups_reach_the_window_they_are_about() raises:
    """``showMessage`` naming a project goes to that project's window; one
    naming none goes to every window. ``showMessageRequest`` (one answer)
    goes to the window it names, else the one the user is working in."""
    var fixture = _Fixture(String("popups"))
    var argv = _mock_argv(String("shared_messages.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    _ = _await_count(
        a, b, fixture.log, String("workspace/didChangeWorkspaceFolders"), 1,
    )
    # Window A is the one the user is working in: it opens a file.
    a.notify_opened(fixture.file_a, String("x = 1\n"))
    for _ in range(200):
        _ = a.tick()
        _ = b.tick()
        if a.has_message_request() and b.has_message_request():
            break
        _ = external_call["usleep", Int32](UInt32(5_000))
    # Messages park the latest one; A only ever got the unnamed one.
    assert_equal(a.take_server_message(), String("python: Indexing finished"))
    assert_equal(
        b.take_server_message(),
        String("python: Invalid config in ") + fixture.root_b
        + String("/pyproject.toml."),
    )
    assert_true(b.has_message_request())
    assert_true(b.message_request_text().startswith(String("Reload ")))
    assert_true(a.has_message_request())
    assert_equal(a.message_request_text(), String("Restart the server?"))
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_a_server_without_multi_root_gets_one_process_per_window() raises:
    var fixture = _Fixture(String("fallback"))
    # Advertises no workspace-folder support.
    var argv = _mock_argv(String("shapes_hover_variants.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool)
    _until_ready(a, b)
    assert_false(b.is_shared())
    assert_equal(_await_count(a, b, fixture.log, String("initialize"), 2), 2)
    assert_equal(len(_folder_changes(_sent(fixture.log), String("added"))), 0)
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_restart_spawns_a_fresh_server_instead_of_joining() raises:
    var fixture = _Fixture(String("fresh"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a, pool=fixture.pool)
    b.start_with(String("python"), argv, fixture.root_b, pool=fixture.pool, fresh=True)
    _until_ready(a, b)
    assert_equal(_await_count(a, b, fixture.log, String("initialize"), 2), 2)
    # The newest is the one offered to the next window.
    assert_equal(pool_at(fixture.pool)[].channel_count(), 1)
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def test_without_a_pool_every_manager_keeps_a_private_server() raises:
    var fixture = _Fixture(String("nopool"))
    var argv = _mock_argv(String("shared_multiroot.json"), fixture.log)
    var a = LspManager()
    var b = LspManager()
    a.start_with(String("python"), argv, fixture.root_a)
    b.start_with(String("python"), argv, fixture.root_b)
    _until_ready(a, b)
    assert_false(a.is_shared() or b.is_shared())
    assert_equal(_await_count(a, b, fixture.log, String("initialize"), 2), 2)
    a.shutdown()
    b.shutdown()
    free_pool(fixture.pool)


def _note(n: Int) -> LspIncoming:
    """A notification tagged ``n`` (in ``params``)."""
    return LspIncoming(
        LSP_NOTIFICATION, Optional[JsonValue](), Optional[String]("x"),
        Optional[JsonValue](json_int(n)), Optional[JsonValue](),
        Optional[JsonValue](),
    )


def _tag(msg: Optional[LspIncoming]) -> Int:
    return msg.value().params.value().as_int()


def test_an_inbox_is_fifo_and_drops_its_oldest_when_full() raises:
    """A session's inbox hands messages out in arrival order with their
    replay flags, and an undrained one (an occluded window) keeps only the
    newest ``_INBOX_MAX`` — across the compactions its read head makes."""
    var s = _Session(1, String("file:///p"))
    s.push(_note(0), False)
    s.push(_note(1), True)
    var replay = False
    assert_equal(_tag(s.take(replay)), 0)
    assert_false(replay)
    s.push(_note(2), False)
    assert_equal(_tag(s.take(replay)), 1)
    assert_true(replay)
    assert_equal(_tag(s.take(replay)), 2)
    assert_false(Bool(s.take(replay)))
    var total = _INBOX_MAX + 300
    for number in range(total):
        s.push(_note(number), False)
    assert_equal(s.pending(), _INBOX_MAX)
    for number in range(total - _INBOX_MAX, total):
        assert_equal(_tag(s.take(replay)), number)
    assert_equal(s.pending(), 0)


def test_capped_text_keeps_the_head_or_the_tail() raises:
    """The one capped-capture rule: a head-keeping capture stops at the cap
    (cutting the last piece on a codepoint boundary, never overshooting);
    a tail-keeping one keeps the newest bytes."""
    var head = CappedText(8, keep_tail=False)
    head.append_line(String("abc"))
    head.append_line(String("dé—f"))
    assert_equal(head.text, String("abc\ndé"))
    assert_true(head.full())
    head.append(String("more"))
    assert_equal(head.text, String("abc\ndé"))
    var tail = CappedText(5, keep_tail=True)
    tail.append(String("abc"))
    tail.append(String("defg"))
    assert_equal(tail.text, String("cdefg"))
    assert_false(tail.full())


def test_capped_text_stays_small_while_a_reader_copies_it() raises:
    """A window mirrors a shared server's stderr by copying the capture
    whenever it grew. Appending to a string a copy shares doubled its
    buffer each time: thirty log lines took a 5 KB capture to gigabytes
    and the app to an ``alloc failed`` abort. Checked every round, so a
    regression fails at a few kilobytes."""
    for keep_tail in [False, True]:
        var log = CappedText(16 * 1024, keep_tail=keep_tail)
        var mirror = CappedText(16 * 1024, keep_tail=keep_tail)
        for _ in range(200):
            log.append_line(String("I[09:03:23.155] --> textDocument/definition(41)"))
            mirror = log.copy()
            assert_true(log.text.capacity_bytes() <= 4 * 16 * 1024)
            assert_true(mirror.text.capacity_bytes() <= 4 * 16 * 1024)
        assert_true(len(log.text.as_bytes()) <= 16 * 1024)
        assert_true(len(mirror.text.as_bytes()) > 0)


def test_a_workspace_folder_is_named_after_its_decoded_root() raises:
    var f = workspace_folder(String("file:///home/me/my%20proj"))
    assert_equal(f.object_get("uri").value().as_str(), "file:///home/me/my%20proj")
    assert_equal(f.object_get("name").value().as_str(), "my proj")


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
