"""Per-project stores must not be written before they've been restored:
the on-disk copy is the only one there is until then."""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal
from turbokod.canvas import Canvas
from turbokod.desktop import Desktop, HELP_HOTKEYS
from turbokod.drafts_store import (
    StoredDraft, _drafts_path, load_drafts, save_drafts,
)
from turbokod.file_io import read_file, stat_file, write_file
from turbokod.lsp import capture_command
from turbokod.posix import sleep_ms
from turbokod.session_store import load_session
from turbokod.string_utils import string_list
from turbokod.view_state_store import load_view_states
from turbokod.events import Event, KEY_BACKSPACE, KEY_DOWN
from turbokod.geometry import Rect
from support import _temp_path, setup_test_env


def test_a_focus_out_before_the_first_paint_keeps_the_drafts() raises:
    # opening a project restores its drafts on the next paint; switching
    # away before that used to save the (still empty) set over them
    var root = _temp_path(String("_drafts_focus_out"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32]((root + String("\0")).unsafe_ptr(), Int32(0o755))
    var drafts = List[StoredDraft]()
    var draft = StoredDraft()
    draft.seq = 1
    draft.content = String("unsaved work")
    drafts.append(draft^)
    assert_equal(save_drafts(root, drafts), True)
    var desktop = Desktop()
    desktop.open_project(root)
    _ = desktop.handle_event(Event.focus_event(False), Rect(0, 0, 80, 30))
    var kept = load_drafts(root)
    assert_equal(len(kept), 1)
    assert_equal(kept[0].content, String("unsaved work"))
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_a_draft_comes_back_as_it_was_saved() raises:
    var root = _temp_path(String("_drafts_round_trip"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32]((root + String("\0")).unsafe_ptr(), Int32(0o755))
    var draft = StoredDraft()
    draft.seq = 3
    draft.content = String("line \"one\"\n\ttwo\r\n😀")
    draft.window.rect = Rect(1, 2, 3, 4)
    draft.window.maximized = True
    draft.window.restore_rect = Rect(5, 6, 7, 8)
    draft.window.cursor_row = 9
    draft.window.cursor_col = 10
    draft.window.scroll_x = 11
    draft.window.scroll_y = 12
    draft.window.last_focus_ms = 13
    var drafts = List[StoredDraft]()
    drafts.append(draft)
    assert_equal(save_drafts(root, drafts), True)
    var back = load_drafts(root)
    assert_equal(len(back), 1)
    ref b = back[0]
    assert_equal(b.seq, 3)
    assert_equal(b.content, draft.content)
    assert_equal(b.window.rect == Rect(1, 2, 3, 4), True)
    assert_equal(b.window.restore_rect == Rect(5, 6, 7, 8), True)
    assert_equal(
        [b.window.cursor_row, b.window.cursor_col, b.window.scroll_x, b.window.scroll_y,
         b.window.last_focus_ms],
        [9, 10, 11, 12, 13],
    )
    assert_equal(b.window.maximized, True)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_only_typed_untitled_buffers_are_kept_as_drafts() raises:
    # help, docs and info windows have no file either; kept as drafts, they
    # came back after a restart as unsaved "Untitled" buffers
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    _ = desktop.dispatch_action(HELP_HOTKEYS, screen)
    _ = desktop._add_text_window(String("Language servers"), String("pyright: ready"), screen)
    desktop.new_file(screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), screen)
    var drafts = desktop._snapshot_drafts()
    assert_equal(len(drafts), 1)
    assert_equal(drafts[0].content, String("x"))
    assert_equal(drafts[0].seq, 1)


def test_drafts_are_written_when_a_buffer_changes_and_only_then() raises:
    # Encoding every untitled buffer each paint cost 22 ms with an 8 MB one
    var root = _temp_path(String("_drafts_key"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32]((root + String("\0")).unsafe_ptr(), Int32(0o755))
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    var canvas = Canvas(80, 30)
    desktop.paint(canvas, screen)   # restores the project's drafts, if any
    desktop.new_file(screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("a"))), screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("b"))), screen)
    desktop._save_drafts_if_changed()
    assert_equal(load_drafts(root)[0].content, String("ab"))
    # nothing changed: not encoded or written again
    var path = root + String("/.turbokod/per_user")
    _ = external_call["system", Int32]((String("rm -f '") + path + String("'/*/drafts.json\0")).unsafe_ptr())
    desktop._save_drafts_if_changed()
    assert_equal(len(load_drafts(root)), 0)
    # the same length, other text
    _ = desktop.handle_event(Event.key_event(KEY_BACKSPACE), screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("c"))), screen)
    desktop._save_drafts_if_changed()
    assert_equal(load_drafts(root)[0].content, String("ac"))
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def _quit_with_unsaved(root: String, path: String) raises:
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.config.auto_save = False
    desktop.open_project(root)
    var canvas = Canvas(80, 30)
    desktop.paint(canvas, screen)
    desktop.open_file(path, screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("X"))), screen)
    desktop.begin_shutdown()


def _reopen(root: String) raises -> Desktop:
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    var canvas = Canvas(80, 30)
    desktop.paint(canvas, screen)
    return desktop^


def _fresh(name: String) -> String:
    var root = _temp_path(name)
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'; mkdir -p '") + root + String("'\0")).unsafe_ptr())
    return root^


def test_edits_that_couldnt_be_saved_come_back_after_a_quit() raises:
    # Quitting with auto-save off (or a save failing) can't ask: the
    # edits were gone
    var root = _fresh(String("_file_draft"))
    var path = root + String("/a.txt")
    assert_equal(write_file(path, String("one\n")), True)
    _quit_with_unsaved(root, path)
    assert_equal(read_file(path), String("one\n"))
    var d = _reopen(root)
    var index = d._find_window_for_path(path)
    assert_equal(index >= 0, True)
    assert_equal(d.windows.windows[index].editor.text_snapshot(), String("Xone\n"))
    assert_equal(d.windows.windows[index].editor.dirty, True)
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'\0")).unsafe_ptr())


def test_a_change_on_disk_since_merges_with_the_kept_edits() raises:
    var root = _fresh(String("_file_draft_merge"))
    var path = root + String("/a.txt")
    assert_equal(write_file(path, String("one\ntwo\nthree\n")), True)
    _quit_with_unsaved(root, path)
    assert_equal(write_file(path, String("one\ntwo\nthree\nfour\n")), True)
    var d = _reopen(root)
    var index = d._find_window_for_path(path)
    assert_equal(
        d.windows.windows[index].editor.text_snapshot(),
        String("Xone\ntwo\nthree\nfour\n"),
    )
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'\0")).unsafe_ptr())


def test_kept_edits_of_a_file_since_deleted_come_back_untitled() raises:
    var root = _fresh(String("_file_draft_gone"))
    var path = root + String("/a.txt")
    assert_equal(write_file(path, String("one\n")), True)
    _quit_with_unsaved(root, path)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    var d = _reopen(root)
    var found = False
    for window in d.windows.windows:
        if window.is_editor and window.editor.text_snapshot() == String("Xone\n"):
            found = True
            assert_equal(len(window.editor.file_path.as_bytes()), 0)
    assert_equal(found, True)
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'\0")).unsafe_ptr())


def _per_user_rm(root: String, name: String):
    _ = external_call["system", Int32]((
        String("rm -f '") + root + String("'/.turbokod/per_user/*/") + name
        + String("\0")
    ).unsafe_ptr())


def test_idle_frames_dont_rewrite_the_session_or_drafts() raises:
    # The focused window's "last focused" stamp was refreshed every paint
    # and persisted, so session.json (or drafts.json, for a focused
    # untitled buffer) was rewritten and fsync'd on every frame.
    var root = _fresh(String("_idle_frames"))
    var path = root + String("/a.txt")
    assert_equal(write_file(path, String("one\n")), True)
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    var canvas = Canvas(80, 30)
    desktop.paint(canvas, screen)
    desktop.open_file(path, screen)
    desktop.new_file(screen)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), screen)
    desktop.paint(canvas, screen)
    assert_equal(len(load_drafts(root)), 1)
    assert_equal(len(load_session(root).windows), 1)
    _per_user_rm(root, String("drafts.json"))
    _per_user_rm(root, String("session.json"))
    for _ in range(2):
        sleep_ms(3)
        desktop.paint(canvas, screen)
    assert_equal(len(load_drafts(root)), 0)
    assert_equal(len(load_session(root).windows), 0)
    # Focusing the file window is a change: saved once, then left alone.
    desktop.windows.focus_by_index(desktop._find_window_for_path(path))
    desktop.paint(canvas, screen)
    assert_equal(len(load_session(root).windows), 1)
    _per_user_rm(root, String("session.json"))
    for _ in range(2):
        sleep_ms(3)
        desktop.paint(canvas, screen)
    assert_equal(len(load_session(root).windows), 0)
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'\0")).unsafe_ptr())


def test_cursor_moves_are_written_once_a_second_and_on_close() raises:
    # session.json and view_states.json were rewritten (encode, write,
    # fsync, rename, twice) on every paint the cursor or the scroll had
    # moved in: two files a frame under a held arrow key. A window opening
    # is still written on its paint.
    var root = _fresh(String("_ui_state_pace"))
    var path = root + String("/a.txt")
    assert_equal(write_file(path, String("one\ntwo\nthree\n")), True)
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    var canvas = Canvas(80, 30)
    desktop.paint(canvas, screen)
    desktop.open_file(path, screen)
    desktop.paint(canvas, screen)
    assert_equal(load_session(root).windows[0].window.cursor_row, 0)
    assert_equal(load_view_states(root)[0].cursor_row, 0)
    _ = desktop.handle_event(Event.key_event(KEY_DOWN), screen)
    desktop.paint(canvas, screen)
    # Moved, and not on disk yet…
    assert_equal(desktop.windows.windows[0].editor.selections[0].row, 1)
    assert_equal(load_session(root).windows[0].window.cursor_row, 0)
    assert_equal(load_view_states(root)[0].cursor_row, 0)
    # …until the window closes.
    desktop.shutdown()
    assert_equal(load_session(root).windows[0].window.cursor_row, 1)
    assert_equal(load_view_states(root)[0].cursor_row, 1)
    _ = external_call["system", Int32]((String("rm -rf '") + root + String("'\0")).unsafe_ptr())


def test_per_user_state_stays_out_of_git() raises:
    var root = _temp_path(String("_per_user_git"))
    _ = capture_command(string_list("rm", "-rf", root))
    assert_equal(capture_command(string_list("git", "init", "-q", root)).status, 0)
    var drafts = List[StoredDraft]()
    var draft = StoredDraft()
    draft.content = String("x")
    drafts.append(draft^)
    assert_equal(save_drafts(root, drafts), True)
    # the drafts file is there, and git doesn't list it
    assert_equal(stat_file(_drafts_path(root)).ok, True)
    var status = capture_command(string_list("git", "-C", root, "status", "--porcelain", "-uall"))
    assert_equal(status.status, 0)
    assert_equal(status.stdout, String(""))
    # an edited one is left alone
    assert_equal(write_file(root + "/.turbokod/per_user/.gitignore", String("drafts.json\n")), True)
    assert_equal(save_drafts(root, drafts), True)
    assert_equal(read_file(root + "/.turbokod/per_user/.gitignore"), String("drafts.json\n"))
    _ = capture_command(string_list("rm", "-rf", root))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
