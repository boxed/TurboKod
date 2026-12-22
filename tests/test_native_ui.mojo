"""The macOS-style UI (View ▸ macOS-style UI): the core keeps owning a dialog's
state and submit path, but hands its display to the host as a native sheet.
These pin the core half — what counts as native, that nothing in-grid can
answer a dialog the host is showing, and that a native answer runs the same
handler a click on the in-grid button would."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.spell_menu import spell_menu_items
from turbokod.colors import default_attr
from turbokod.desktop import (
    APP_SETTINGS, DOCK_DEBUG_PANE, DOCK_FIND_RESULTS_PANE, DOCK_TASKS_PANE, Desktop, PROJECT_SETTINGS, EDITOR_FIND, EDITOR_GOTO,
    EDITOR_UNDO,
    EDITOR_REPLACE, GIT_LOCAL_CHANGES, VIEW_CLASSIC_UI, VIEW_NATIVE_UI, VIEW_PLATINUM_UI,
    synth_key_action,
)
from turbokod.search_options import SearchOptions
from turbokod.project import ProjectMatch
from turbokod.color_picker import ColorPickerDialog, MODE_RGB
from turbokod.fill_dialog import FillDialog
from turbokod.project_settings import grammar_options
from turbokod.theme import theme_names
from turbokod.ui_grid import ui_act, ui_set
from turbokod.git_changes import LineHistoryEntry
from turbokod.diff import MergeRegion
from turbokod.merge_view import CHOICE_DISK
from turbokod.events import (
    Event, KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_LEFT, KEY_UP, MOD_ALT,
    MOUSE_BUTTON_RIGHT,
)
from turbokod.terminal_pane import TerminalPane
from turbokod.context_menu import (
    CONTEXT_MENU_ACTION_COPY_LOCATION, CONTEXT_MENU_ACTION_DEFINITION,
    CONTEXT_MENU_ACTION_REFERENCES,
)
from turbokod.anchored_menu import AnchoredMenu, NativeMenuItem
from turbokod.geometry import Point, Rect
from turbokod.window import EDGE_FLOAT, EDGE_LEFT, Window
from turbokod.dap_dispatch import DapStackFrame, DapVariable
from turbokod.file_io import write_file
from turbokod.posix import sleep_ms
from turbokod.string_utils import string_list
from support import _SCREEN, _git_capture, _run_git, _temp_path, setup_test_env


def _native_desktop(text: String) -> Desktop:
    var desktop = Desktop()
    desktop.host_owns_menu = True
    desktop.config.native_ui = True
    desktop.set_settings_detached(True)   # as the macOS host does
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 60, 20), text,
    ))
    return desktop^


def _screen_has(mut desktop: Desktop, needle: String) raises -> Bool:
    """True when ``needle`` appears on some painted row."""
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    for y in range(_SCREEN.b.y):
        var row = String("")
        for x in range(_SCREEN.b.x):
            row += canvas.get(x, y).glyph
        if needle in row:
            return True
    return False


def test_confirm_paints_in_grid_with_native_ui_off() raises:
    var desktop = _native_desktop(String("x\n"))
    desktop.config.native_ui = False
    desktop.confirm_dialog.open(String("Install rust LSP?"), String("Install"))
    assert_true(_screen_has(desktop, String("Install rust LSP?")))


def test_native_ui_needs_a_host_that_owns_the_menu() raises:
    var desktop = Desktop()
    desktop.config.native_ui = True
    assert_false(desktop.native_ui())   # terminal frontend: always in-grid
    desktop.host_owns_menu = True
    assert_true(desktop.native_ui())


def test_view_menu_picks_native_ui() raises:
    var desktop = Desktop()
    desktop.host_owns_menu = True
    assert_false(desktop.config.native_ui)
    _ = desktop.dispatch_action(VIEW_NATIVE_UI, _SCREEN)
    assert_true(desktop.config.native_ui)
    _ = desktop.dispatch_action(VIEW_CLASSIC_UI, _SCREEN)
    assert_false(desktop.config.native_ui)


def test_native_confirm_ignores_grid_keys_and_takes_the_host_answer() raises:
    var desktop = _native_desktop(String("x\n"))
    desktop._pending_action = String("lsp:install")
    desktop._pending_arg = String("rust")
    desktop.confirm_dialog.open(String("Install rust LSP?"), String("Install"))
    assert_true(desktop.native_dialog_active())
    assert_false(_screen_has(desktop, String("Install rust LSP?")))
    # "c" would press Cancel in-grid; behind a native sheet it does nothing.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("c"))), _SCREEN)
    assert_true(desktop.confirm_dialog.active)
    _ = desktop.native_confirm_answer(-1)
    assert_false(desktop.confirm_dialog.active)
    assert_equal(desktop._pending_action, String(""))
    assert_false(desktop.install_runner.is_active())


def test_find_goes_to_the_bar_and_go_to_line_is_a_native_prompt() raises:
    var desktop = _native_desktop(String("a\nb\nc\nd\n"))
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.native_find_request, String("find"))
    _ = desktop.dispatch_action(EDITOR_GOTO, _SCREEN)
    assert_true(desktop.native_dialog_active())
    assert_equal(desktop.native_prompt_action(), String("Go"))


def test_native_go_to_line_answer_runs_the_submit_path() raises:
    var desktop = _native_desktop(String("a\nb\nc\nd\n"))
    _ = desktop.dispatch_action(EDITOR_GOTO, _SCREEN)
    _ = desktop.native_prompt_answer(String("3"), True)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.windows.windows[0].editor.primary_caret().row, 2)


def test_native_prompt_cancel_closes_without_submitting() raises:
    var desktop = _native_desktop(String("a\nb\nc\nd\n"))
    _ = desktop.dispatch_action(EDITOR_GOTO, _SCREEN)
    _ = desktop.native_prompt_answer(String("3"), False)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.windows.windows[0].editor.primary_caret().row, 0)
    # Enter now goes to the editor, not a lingering prompt.
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_false(desktop.native_dialog_active())


def test_native_ui_tabs_fill_the_workspace_frameless() raises:
    var desktop = _native_desktop(String("a\nb\n"))
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    # Framed, overlapping windows are the terminal frontend's: every look
    # in the app is tabbed.
    desktop.host_owns_menu = False
    desktop.paint(canvas, _SCREEN)
    var before = desktop.windows.windows[0].rect
    desktop.host_owns_menu = True
    desktop.paint(canvas, _SCREEN)
    ref window = desktop.windows.windows[0]
    assert_true(window.frameless)
    assert_true(window.rect == desktop.workspace_rect(_SCREEN))
    assert_true(window.interior() == window.rect)
    # The border's hit zones are gone: the top row is editor text.
    assert_false(window.title_bar_hit(window.rect.a))
    assert_false(window.close_button_hit(window.rect.a))
    # The host's tab strip replaces the in-grid one.
    assert_true(desktop.tab_bar_rect(_SCREEN).is_empty())
    # Leaving the tabbed layout restores the framed window where it was.
    desktop.host_owns_menu = False
    desktop.paint(canvas, _SCREEN)
    assert_false(desktop.windows.windows[0].frameless)
    assert_true(desktop.windows.windows[0].rect == before)


def test_tv_look_in_the_app_is_tabbed_inside_the_hosts_frame() raises:
    var text = String("")
    for number in range(100):
        text += String(number) + String("\n")
    var desktop = _native_desktop(text)
    desktop.config.native_ui = False
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.tv_frame())
    ref window = desktop.windows.windows[0]
    assert_true(window.frameless)
    assert_true(window.rect == desktop.workspace_rect(_SCREEN))
    # The last column is the window's own scroll bar, not editor text.
    assert_equal(window.interior().b.x, window.rect.b.x - 1)
    assert_equal(canvas.get(window.rect.b.x - 1, window.rect.a.y).glyph, String("▲"))
    assert_equal(window.v_scrollbar_hit(Point(window.rect.b.x - 1, window.rect.b.y - 1))[0], 5)
    # Bottom up: the status bar and the tab bar (the only way to switch
    # windows), both outside the frame, then the frame's bottom border,
    # then the workspace.
    var y = _SCREEN.b.y
    assert_true(desktop.tab_bar_rect(_SCREEN) == Rect(0, y - 2, _SCREEN.b.x, y - 1))
    assert_equal(desktop.workspace_rect(_SCREEN).b.y, y - 3)
    # Double lines while the window is key, single otherwise.
    assert_true(String("════") in _row_text(canvas, y - 3))
    desktop.host_focused = False
    desktop.paint(canvas, _SCREEN)
    assert_true(String("────") in _row_text(canvas, y - 3))
    desktop.file_tree.visible = True
    desktop.paint(canvas, _SCREEN)
    assert_equal(desktop.file_tree.rect(_SCREEN).b.y, y - 3)


def test_tv_look_keeps_overlapping_windows_in_the_terminal() raises:
    var desktop = _native_desktop(String("a\n"))
    desktop.config.native_ui = False
    desktop.host_owns_menu = False
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_false(desktop.tv_frame())
    assert_false(desktop.windows.windows[0].frameless)
    assert_equal(desktop.workspace_rect(_SCREEN).b.y, _SCREEN.b.y - 2)


def test_tv_frame_title_and_proxy_follow_the_focused_file() raises:
    var desktop = _native_desktop(String("a\n"))
    desktop.config.native_ui = False
    desktop.project = Optional[String](String("/x/proj"))
    desktop.windows.windows[0].editor.file_path = String("/x/proj/a.txt")
    assert_equal(desktop.frame_title(), String("buf — proj"))
    assert_equal(desktop.frame_path(), String("/x/proj/a.txt"))
    var span = desktop.frame_title_span(80)
    assert_true(span[0] >= 0)
    assert_equal(span[1], span[0] + 3)
    assert_equal(span[2] - span[1], 10)
    var canvas = Canvas(80, 30)
    canvas.clear(default_attr())
    desktop.host_focused = True
    desktop.paint_frame(canvas, Rect(0, 0, 80, 30), False)
    assert_equal(canvas.get(0, 0).glyph, String("╔"))
    assert_equal(canvas.get(2, 0).glyph, String("■"))
    assert_equal(canvas.get(77, 0).glyph, String("▲"))
    assert_equal(canvas.get(span[1], 0).glyph, String("b"))
    assert_equal(canvas.get(0, 15).glyph, String("║"))
    # The frame's bottom corners sit above the tab bar and the status bar,
    # whose rows get gray side cells.
    assert_equal(canvas.get(79, 27).glyph, String("╝"))
    assert_equal(canvas.get(79, 28).glyph, String(" "))
    assert_equal(canvas.get(0, 29).glyph, String(" "))
    desktop.paint_frame(canvas, Rect(0, 0, 80, 30), True)
    assert_equal(canvas.get(77, 0).glyph, String("▼"))
    # No file: the project; nothing at all: no icon.
    desktop.windows.windows[0].editor.file_path = String("")
    assert_equal(desktop.frame_path(), String("/x/proj"))
    desktop.project = Optional[String]()
    assert_true(desktop.frame_title_span(80)[0] < 0)
    # Too narrow for the title between the boxes.
    assert_equal(desktop.frame_title_span(12)[1], -1)


def test_tabbed_session_saves_the_framed_layout() raises:
    var desktop = _native_desktop(String("a\n"))
    # Keep the workspace fixed across the switch (the in-grid tab bar's
    # row would otherwise rescale the layout proportionally).
    desktop.config.tab_bar = False
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.host_owns_menu = False
    desktop.paint(canvas, _SCREEN)
    var framed = desktop.windows.windows[0].rect
    desktop.host_owns_menu = True
    desktop.paint(canvas, _SCREEN)
    desktop.project = Optional[String](String("/x"))
    desktop.windows.windows[0].editor.file_path = String("/x/a.txt")
    var snap = desktop._snapshot_session()
    assert_equal(len(snap.windows), 1)
    assert_false(snap.windows[0].window.maximized)
    # The framed rect, scaled to the app's workspace (no menu row), not the
    # tab's whole workspace.
    var saved = snap.windows[0].window.rect
    assert_false(saved == desktop.workspace_rect(_SCREEN))
    assert_equal(saved.a.x, framed.a.x)
    assert_equal(saved.b.x, framed.b.x)


def test_close_tab_asks_before_dropping_unsaved_work() raises:
    var desktop = _native_desktop(String("a\n"))
    desktop.windows.windows[0].editor.dirty = True
    desktop.close_tab(0)
    assert_equal(len(desktop.windows.windows), 1)
    assert_true(desktop.native_dialog_active())
    var labels = desktop.confirm_dialog.labels.copy()
    assert_equal(labels[1], String("Delete"))


def _quick_open_with(mut desktop: Desktop, paths: List[String]):
    """Quick Open up with ``paths`` already indexed (no async indexer)."""
    desktop.quick_open.active = True
    for ref path in paths:
        desktop.quick_open.entries.append(path)
    desktop.quick_open.set_query(String("x"))
    desktop.quick_open.set_query(String(""))


def test_an_open_picker_is_a_declarative_surface_in_every_look() raises:
    """One description of the picker, drawn by whichever projector the
    look uses: the grid included."""
    var desktop = Desktop()
    _quick_open_with(desktop, [String("/a/one.txt"), String("/a/two.txt")])
    assert_equal(desktop.picker_kind(), String("quick_open"))
    assert_equal(desktop.ui_surface(), String("picker"))
    var tree = desktop.ui_tree(String("picker"))
    var list = tree.children[0].children[1].copy()
    assert_equal(list.key, String("results"))
    assert_equal(list.count, 2)
    assert_equal(len(list.rows), 2)
    # Typing in the field and opening go through the same paths.
    _ = desktop.ui_apply(String("picker"), [ui_set(String("query"), String("two"))])
    assert_equal(len(desktop.quick_open.matched), 1)
    desktop.host_owns_menu = True
    desktop.config.native_ui = True
    assert_equal(desktop.picker_kind(), String("quick_open"))
    desktop.picker_close()
    assert_false(desktop.quick_open.active)
    assert_equal(desktop.picker_kind(), String(""))


def test_native_quick_open_filters_and_opens_the_picked_row() raises:
    var a = _temp_path(String("_nqo_alpha.txt"))
    var b = _temp_path(String("_nqo_beta.txt"))
    _ = write_file(a, String("alpha\n"))
    _ = write_file(b, String("beta\n"))
    var desktop = _native_desktop(String("x\n"))
    _quick_open_with(desktop, [a, b])
    assert_equal(len(desktop.quick_open.matched), 2)
    desktop.picker_set(String("query"), String("beta"))
    assert_equal(len(desktop.quick_open.matched), 1)
    _ = desktop.picker_activate(0, 0, _SCREEN)
    assert_false(desktop.quick_open.active)
    var f = desktop.windows.focused
    assert_equal(desktop.windows.windows[f].editor.file_path, b)


def test_quick_open_enter_opens_a_typed_absolute_path() raises:
    var a = _temp_path(String("_nqo_listed.txt"))
    var b = _temp_path(String("_nqo_unlisted.txt"))
    _ = write_file(a, String("alpha\n"))
    _ = write_file(b, String("beta\n"))
    var desktop = _native_desktop(String("x\n"))
    _quick_open_with(desktop, [a])
    # A path to nothing stays a filter: Enter with no rows does nothing.
    desktop.picker_set(String("query"), b + String(".missing"))
    assert_equal(desktop.quick_open.typed_path, String(""))
    _ = desktop.picker_activate(0, 0, _SCREEN)
    assert_true(desktop.quick_open.active)
    # A pasted absolute path (trailing newline and all) to a file the list
    # doesn't hold opens on Enter, and the status line says it will.
    desktop.picker_set(String("query"), String(" ") + b + String("\n"))
    assert_equal(desktop.quick_open.typed_path, b)
    _ = desktop.picker_activate(0, 0, _SCREEN)
    assert_false(desktop.quick_open.active)
    var f = desktop.windows.focused
    assert_equal(desktop.windows.windows[f].editor.file_path, b)


def test_native_project_find_fields_and_toggles_rerun_the_search() raises:
    var desktop = _native_desktop(String("x\n"))
    desktop.project_find.open(String("/nonexistent-root"))
    assert_equal(desktop.picker_kind(), String("project_find"))
    desktop.picker_set(String("query"), String("needle"))
    assert_equal(desktop.project_find.query.text, String("needle"))
    assert_true(desktop.project_find.searching())   # debounce pending
    desktop.picker_set(String("replace"), String("pin"))
    assert_equal(desktop.project_find.replace.text, String("pin"))
    var was_on = desktop.project_find.opts.regex
    desktop.picker_option(String("regex"), not was_on)
    assert_true(desktop.project_find.opts.regex != was_on)
    desktop.picker_option(String("regex"), was_on)   # leave it as found
    # Buttons need results to act on: with none, nothing is docked.
    desktop.picker_action(String("send_to_panel"), _SCREEN)
    assert_true(desktop.project_find.active)
    assert_equal(len(desktop.find_results_pane.matches), 0)
    assert_false(desktop.panel_focus_request)
    # With a result, the set is docked into the results pane, which
    # takes the focus, and the picker closes.
    desktop.project_find.matches.append(ProjectMatch(
        String("/nonexistent-root/a.txt"), String("a.txt"), 3,
        String("a needle here"),
    ))
    desktop.picker_action(String("send_to_panel"), _SCREEN)
    assert_false(desktop.project_find.active)
    assert_equal(len(desktop.find_results_pane.matches), 1)
    assert_equal(desktop.find_results_pane.matches[0].rel, String("a.txt"))
    assert_equal(desktop.find_results_pane.matches[0].line_no, 3)
    assert_equal(desktop.key_target().kind, DOCK_FIND_RESULTS_PANE)
    # Docked, so the floating panels' window isn't made key.
    assert_false(desktop.panel_focus_request)


def test_welcome_choices_apply_live_and_finish_once() raises:
    var desktop = Desktop()
    desktop.host_owns_menu = True
    assert_false(desktop.config.welcome_done)
    desktop.apply_welcome(True, False, String("Dracula"), desktop.font_label(), 13, False)
    assert_true(desktop.config.native_ui)
    assert_equal(desktop.config.theme, String("Dracula"))
    assert_equal(desktop.active_theme.name, String("Dracula"))
    assert_equal(desktop.config.font_size, 13)
    assert_false(desktop.config.welcome_done)   # still choosing
    desktop.apply_welcome(False, True, String("Turbo C++ 3.0"), desktop.font_label(), 0, True)
    assert_false(desktop.config.native_ui)
    assert_true(desktop.platinum_ui())
    assert_true(desktop.settings.config.platinum_ui)
    assert_true(desktop.config.welcome_done)


def test_native_popup_lists_rows_and_dismisses_through_its_handler() raises:
    var desktop = _native_desktop(String("x\n"))
    desktop.spell_menu.open(Point(4, 6), spell_menu_items(False), String("wrod"))
    assert_equal(desktop.native_popup_kind(), String("spell"))
    var items = desktop.native_popup_items()
    assert_equal(len(items), 2)
    assert_true(items[0].enabled)
    assert_false(items[1].enabled)   # no project: project dictionary grayed
    var at = desktop.native_popup_anchor()
    assert_equal(at.x, 4)
    assert_equal(at.y, 6)
    # Grid input can't answer it behind the NSMenu's back.
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(desktop.spell_menu.active)
    _ = desktop.native_popup_choose(0)
    assert_false(desktop.spell_menu.active)
    assert_equal(desktop.native_popup_kind(), String(""))


def _repo_with_a_change() raises -> String:
    """A repo with one committed file, modified in the worktree."""
    var root = _temp_path(String("_native_git"))
    _ = _run_git(String("/"), string_list(String("init"), String("-q"), root))
    # The test $HOME has no git identity; the view's own commit needs one.
    _ = _run_git(root, string_list(String("config"), String("user.email"), String("t@t")))
    _ = _run_git(root, string_list(String("config"), String("user.name"), String("t")))
    _ = write_file(root + String("/a.txt"), String("one\n"))
    _ = _run_git(root, string_list(String("add"), String("a.txt")))
    _ = _run_git(root, string_list(String("commit"), String("-qm"), String("first")))
    _ = write_file(root + String("/a.txt"), String("one\ntwo\n"))
    return root^


def _wait_git(mut desktop: Desktop):
    for _ in range(500):
        desktop.local_changes.tick()
        if not desktop.local_changes.native_busy():
            return
        sleep_ms(10)


def test_native_git_stages_and_commits_through_the_views_own_paths() raises:
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.local_changes.open(root)
    assert_true(desktop.native_git_active())
    assert_equal(len(desktop.local_changes.files), 1)
    desktop.native_git_select(0, 0, _SCREEN)
    assert_true(desktop.local_changes.native_shows_file())
    desktop.native_git_key(0, UInt32(0x20), UInt8(0), _SCREEN)   # Space: stage
    assert_equal(Int(desktop.local_changes.files[0].staged), Int(ord("M")))
    desktop.native_git_key(0, UInt32(ord("c")), UInt8(0), _SCREEN)   # c: commit
    assert_equal(desktop.local_changes.native_overlay_kind(), String("commit"))
    desktop.native_git_answer(String("ok"), String("second"))
    _wait_git(desktop)
    var log = _git_capture(root, string_list(
        String("log"), String("--format=%s"),
    ))
    assert_true(String("second") in log)
    assert_true(desktop.native_git_close())
    assert_false(desktop.native_git_active())


def test_native_git_overlay_cancel_and_status_dismiss() raises:
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.local_changes.open(root)
    desktop.native_git_select(0, 0, _SCREEN)
    # Nothing staged: committing reports instead of opening the prompt.
    desktop.native_git_key(0, UInt32(ord("c")), UInt8(0), _SCREEN)
    assert_equal(desktop.local_changes.native_overlay_kind(), String("status"))
    desktop.native_git_answer(String("ok"), String(""))
    assert_equal(desktop.local_changes.native_overlay_kind(), String(""))
    # ``desktop`` on a file asks first; Cancel leaves the change alone.
    desktop.native_git_key(0, UInt32(ord("d")), UInt8(0), _SCREEN)
    assert_equal(desktop.local_changes.native_overlay_kind(), String("revert"))
    desktop.native_git_answer(String("cancel"), String(""))
    assert_equal(desktop.local_changes.native_overlay_kind(), String(""))
    assert_equal(len(desktop.local_changes.files), 1)
    desktop.local_changes.release()


def test_platinum_git_view_is_the_hosts_too() raises:
    """The Mac OS 9 look draws the git view as a Platinum window from the
    same state, so the grid neither paints it nor takes its input."""
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.config.native_ui = False
    desktop.config.platinum_ui = True
    desktop.local_changes.open(root)
    assert_true(desktop.native_git_active())
    desktop.native_git_select(0, 0, _SCREEN)
    desktop.native_git_key(0, UInt32(0x20), UInt8(0), _SCREEN)   # Space: stage
    assert_equal(Int(desktop.local_changes.files[0].staged), Int(ord("M")))
    _ = desktop.dispatch_action(VIEW_CLASSIC_UI, _SCREEN)
    assert_false(desktop.native_git_active())   # back in the grid
    assert_true(desktop.local_changes.active)
    desktop.local_changes.release()


def test_git_view_is_a_window_beside_a_live_project_window() raises:
    """In the native app the git view is a window of its own, not a
    modal: the project window keeps its input, a file the view opens
    opens there with the view staying up, and the title names the
    project so several open windows can be told apart."""
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.project = root
    _ = desktop.dispatch_action(GIT_LOCAL_CHANGES, _SCREEN)
    assert_true(desktop.native_git_active())
    var title = desktop.git_window_title()
    assert_true(title.startswith(String("Local changes — turbokod_test_")))
    assert_true(title.endswith(String("_native_git")))
    _ = desktop.handle_event(Event.key_event(UInt32(ord("z"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[0], String("zx"))
    # Git ▸ Local changes again raises the window rather than reopening.
    assert_false(desktop.consume_git_front_request())
    _ = desktop.dispatch_action(GIT_LOCAL_CHANGES, _SCREEN)
    assert_true(desktop.consume_git_front_request())
    desktop.native_git_select(0, 0, _SCREEN)
    desktop.native_git_open(0, 0, _SCREEN)
    assert_true(desktop.local_changes.active)
    assert_true(desktop.consume_main_focus_request())
    desktop.close_project()
    assert_false(desktop.local_changes.active)
    desktop.local_changes.release()


def test_git_view_is_its_own_cell_window_in_the_turbo_vision_look() raises:
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.config.native_ui = False
    desktop.local_changes.open(root)
    assert_true(desktop.git_window_open())
    assert_false(desktop.native_git_active())
    assert_equal(desktop.dialog_window(), String(""))
    # The workspace is live behind it.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("z"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[0], String("zx"))
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint_git_window(canvas, _SCREEN)
    desktop.handle_git_window_event(Event.key_event(KEY_ESC), _SCREEN)
    assert_false(desktop.git_window_open())
    desktop.local_changes.release()


def test_git_view_stays_modal_in_the_terminal() raises:
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.host_owns_menu = False
    desktop.local_changes.open(root)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("z"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[0], String("x"))
    desktop.local_changes.release()


def test_native_replace_asks_for_the_bar_instead_of_the_prompt() raises:
    var desktop = _native_desktop(String("foo\nbar\nfoo\n"))
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.native_find_request, String("replace"))


def test_native_find_bar_steps_replaces_and_remembers_the_needle() raises:
    var desktop = _native_desktop(String("foo\nbar\nfoo\n"))
    var opts = SearchOptions()
    desktop.native_find(String("next"), String("foo"), String(""), opts)
    assert_equal(desktop._last_search, String("foo"))   # F3 repeats it
    var first = desktop.windows.windows[0].editor.primary_caret().row
    desktop.native_find(String("next"), String("foo"), String(""), opts)
    assert_true(desktop.windows.windows[0].editor.primary_caret().row != first)
    desktop.native_find(String("replace_all"), String("foo"), String("baz"), opts)
    var text = desktop.windows.windows[0].editor.text_snapshot()
    assert_false(String("foo") in text)
    assert_true(String("baz") in text)


def test_native_color_pick_is_written_in_the_chosen_notation() raises:
    var cp = ColorPickerDialog()
    cp.open(UInt32(0xFF0000))
    assert_equal(cp.current_rgb_packed(), 0xFF0000)
    cp.native_apply(0x00FF00, MODE_RGB)
    assert_true(cp.accepted)
    assert_true(cp.submitted)
    assert_equal(cp.result_text, String("rgb(0, 255, 0)"))


def test_native_tree_rows_open_and_arm_the_menu() raises:
    var root = _temp_path(String("_native_tree"))
    _ = _run_git(String("/"), string_list(String("init"), String("-q"), root))
    _ = write_file(root + String("/b.txt"), String("b\n"))
    _ = _run_git(String("/"), string_list(String("-C"), root, String("status")))
    var desktop = _native_desktop(String("x\n"))
    desktop.file_tree.open(root)
    desktop.file_tree.visible = True
    assert_true(desktop.native_tree_shown())
    var r = desktop.file_tree.content_rect(_SCREEN)
    assert_true(r.width() == desktop.file_tree.width - 1)   # separator stays core's
    var index = -1
    for entry_index in range(len(desktop.file_tree.entries)):
        if desktop.file_tree.entries[entry_index].name == String("b.txt"):
            index = entry_index
    assert_true(index >= 0)
    desktop.file_tree.native_open(index)
    var opened = desktop.file_tree.consume_open()
    assert_true(Bool(opened))
    assert_true(opened.value().endswith(String("/b.txt")))
    desktop.native_tree_menu(index, Point(2, 3))
    assert_equal(desktop.native_popup_kind(), String("tab_context"))


def test_native_fill_answer_generates_like_the_grid_dialog() raises:
    var f = FillDialog()
    f.open(3)
    f.native_answer(True, 1, String(""), String("5"), String("2"), False, 0)
    assert_true(f.submitted)
    assert_true(f.confirmed())
    var out = f.generate(3)
    assert_equal(out[0], String("5"))
    assert_equal(out[2], String("9"))


def test_native_fill_answer_with_a_bad_number_stays_open() raises:
    var f = FillDialog()
    f.open(2)
    f.native_answer(True, 1, String(""), String("x"), String("1"), False, 0)
    assert_false(f.submitted)   # the sheet comes back for a fix


def test_native_settings_edit_the_same_state_and_sync_into_config() raises:
    var desktop = _native_desktop(String("x\n"))
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    assert_true(desktop.settings.active)
    assert_true(desktop.settings_native())
    # Its own window, not a modal: the workspace stays usable.
    assert_equal(len(desktop.ui_surfaces()), 0)
    assert_false(desktop.native_ui_surface_active())
    assert_equal(len(desktop.settings_surfaces()), 1)
    var was = desktop.config.trim_trailing_whitespace
    var themes = theme_names()
    var dracula = 0
    for theme_index in range(len(themes)):
        if themes[theme_index] == String("Dracula"):
            dracula = theme_index
    _ = desktop.ui_apply(String("settings"), [
        ui_set(String("trim_trailing_whitespace"), String("0") if was else String("1")),
        ui_set(String("theme"), String(dracula)),
        ui_set(String("max_open_windows"), String("7")),
    ])
    assert_true(desktop.config.trim_trailing_whitespace != was)
    assert_equal(desktop.config.theme, String("Dracula"))
    assert_equal(desktop.config.max_open_windows, 7)


def test_a_look_changed_from_the_menu_survives_an_edit_in_settings() raises:
    # Settings has its own window, so the View menu stays usable while it's
    # open; its next edit wrote back the look it had when it opened
    var desktop = _native_desktop(String("x\n"))
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    var was = desktop.config.native_ui
    _ = desktop.dispatch_action(VIEW_CLASSIC_UI if was else VIEW_NATIVE_UI, _SCREEN)
    assert_equal(desktop.config.native_ui, not was)
    _ = desktop.ui_apply(String("settings"), [
        ui_set(String("cursor_blink"), String("0") if desktop.config.cursor_blink else String("1")),
    ])
    assert_equal(desktop.config.native_ui, not was)


def test_a_lower_window_limit_closes_documents_when_settings_closes() raises:
    # Applied as typed, "12" over "20" was 1 first: every clean document
    # but one closed
    var desktop = Desktop()
    for name in ["_cap_a.txt", "_cap_b.txt", "_cap_c.txt"]:
        var path = _temp_path(String(name))
        _ = write_file(path, String("x\n"))
        desktop.open_file(path, _SCREEN)
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("max_open_windows"), String("1"))])
    _ = desktop.ui_apply(String("settings"), [ui_set(String("max_open_windows"), String("12"))])
    assert_equal(len(desktop.windows.windows), 3)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("max_open_windows"), String("2"))])
    assert_equal(len(desktop.windows.windows), 3)
    _ = desktop.ui_apply(String("settings"), [ui_act(String("close"))])
    assert_false(desktop.settings.active)
    assert_equal(len(desktop.windows.windows), 2)
    assert_equal(desktop.config.max_open_windows, 2)
    # the same through the window's own close button
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("max_open_windows"), String("1"))])
    assert_equal(len(desktop.windows.windows), 2)
    desktop.close_settings()
    assert_false(desktop.settings.active)
    assert_equal(len(desktop.windows.windows), 1)


def _platinum_desktop(text: String) -> Desktop:
    var desktop = _native_desktop(text)
    desktop.config.native_ui = False
    desktop.config.platinum_ui = True
    return desktop^


def test_platinum_ui_needs_a_host_and_yields_to_native_ui() raises:
    var desktop = Desktop()
    desktop.config.platinum_ui = True
    assert_false(desktop.platinum_ui())   # terminal frontend: always the grid
    desktop.host_owns_menu = True
    assert_true(desktop.platinum_ui())
    assert_false(desktop.native_ui())
    desktop.config.native_ui = True
    assert_false(desktop.platinum_ui())


def test_view_menu_looks_are_one_choice() raises:
    var desktop = Desktop()
    desktop.host_owns_menu = True
    _ = desktop.dispatch_action(VIEW_PLATINUM_UI, _SCREEN)
    assert_true(desktop.platinum_ui())
    _ = desktop.dispatch_action(VIEW_NATIVE_UI, _SCREEN)
    assert_true(desktop.native_ui())
    assert_false(desktop.config.platinum_ui)
    _ = desktop.dispatch_action(VIEW_PLATINUM_UI, _SCREEN)
    assert_true(desktop.platinum_ui())
    assert_false(desktop.config.native_ui)
    # Picking the current look again keeps it, like a radio group.
    _ = desktop.dispatch_action(VIEW_PLATINUM_UI, _SCREEN)
    assert_true(desktop.platinum_ui())
    _ = desktop.dispatch_action(VIEW_CLASSIC_UI, _SCREEN)
    assert_false(desktop.platinum_ui())
    assert_false(desktop.native_ui())


def test_settings_look_choice_sets_the_look() raises:
    var desktop = _native_desktop(String("x\n"))
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("look"), String("2"))])
    assert_true(desktop.config.platinum_ui)
    assert_false(desktop.config.native_ui)
    assert_equal(desktop.settings._look_index(), 2)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("look"), String("1"))])
    assert_true(desktop.config.native_ui)
    assert_false(desktop.config.platinum_ui)
    _ = desktop.ui_apply(String("settings"), [ui_set(String("look"), String("0"))])
    assert_false(desktop.config.native_ui)
    assert_false(desktop.config.platinum_ui)


def test_platinum_dialogs_go_to_the_host_and_ignore_grid_keys() raises:
    var desktop = _platinum_desktop(String("x\n"))
    desktop.fill_dialog.open(2)
    assert_true(desktop.native_ui_surface_active())
    assert_false(_screen_has(desktop, String("Fill 2 cursors")))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(desktop.fill_dialog.active)
    # Settings opens in the host's window, Platinum-drawn.
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    assert_true(desktop.settings_native())


def test_platinum_takes_the_confirm_prompts_find_and_popups() raises:
    var desktop = _platinum_desktop(String("a\nb\n"))
    desktop.confirm_dialog.open(String("Install rust LSP?"), String("Install"))
    assert_true(desktop.native_dialog_active())
    assert_false(_screen_has(desktop, String("Install rust LSP?")))
    _ = desktop.native_confirm_answer(-1)
    assert_false(desktop.confirm_dialog.active)
    _ = desktop.dispatch_action(EDITOR_GOTO, _SCREEN)
    assert_true(desktop.native_dialog_active())
    assert_false(_screen_has(desktop, String("Go to line")))
    _ = desktop.native_prompt_answer(String(""), False)
    assert_false(desktop.prompt.active)
    # Find is the host's Platinum find window, not the grid prompt.
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.native_find_request, String("find"))
    # A popup is the host's Platinum menu.
    desktop.spell_menu.open(Point(4, 6), spell_menu_items(False), String("wrod"))
    assert_equal(desktop.native_popup_kind(), String("spell"))


def test_platinum_tabs_keep_a_gutter_for_the_scroll_bar() raises:
    var desktop = _platinum_desktop(String("a\nb\n"))
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    ref window = desktop.windows.windows[0]
    assert_true(window.frameless)
    assert_true(window.rect == desktop.workspace_rect(_SCREEN))
    # Two columns at the right are the host's 16-point scroll bar's.
    assert_equal(window.interior().b.x, window.rect.b.x - 2)
    assert_true(desktop.tab_bar_rect(_SCREEN).is_empty())
    # The macOS-style UI's overlay scroller needs no gutter.
    desktop.config.platinum_ui = False
    desktop.config.native_ui = True
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.windows.windows[0].interior() == desktop.windows.windows[0].rect)


def test_settings_follow_a_look_changed_from_inside_them() raises:
    # Settings is where the look changes: the open Settings has to move
    # into the new look's window, not stay in the one it opened in.
    var desktop = _native_desktop(String("x\n"))
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    assert_true(desktop.settings_native())
    _ = desktop.ui_apply(String("settings"), [ui_set(String("look"), String("0"))])
    assert_false(desktop.config.native_ui)
    assert_true(desktop.settings.active)
    assert_false(desktop.settings_native())
    _ = desktop.ui_apply(String("settings"), [ui_set(String("look"), String("2"))])
    assert_true(desktop.config.platinum_ui)
    assert_true(desktop.settings_native())


def test_settings_stay_in_grid_without_native_ui() raises:
    var desktop = Desktop()
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    assert_true(desktop.settings.active)
    assert_false(desktop.settings_native())


def test_find_is_a_dialog_window_in_the_turbo_vision_look() raises:
    """In the native app's Turbo Vision look Find and Replace are a
    declarative dialog — so a window of their own — that stays open while
    its buttons step through the matches, through ``native_find``."""
    var desktop = _native_desktop(String("one\ntwo\none\n"))
    desktop.config.native_ui = False
    assert_true(desktop.tv_frame())
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.find_dialog.active)
    assert_false(desktop.prompt.active)
    assert_equal(desktop.dialog_window(), String("find"))
    _ = desktop.ui_apply(String("find"), [
        ui_set(String("find"), String("one")), ui_act(String("next")),
    ])
    assert_true(desktop.find_dialog.active)
    assert_equal(desktop.windows.windows[0].editor.primary_caret().row, 2)
    _ = desktop.ui_apply(String("find"), [ui_act(String("prev"))])
    assert_equal(desktop.windows.windows[0].editor.primary_caret().row, 0)
    _ = desktop.ui_apply(String("find"), [ui_act(String("done"))])
    assert_false(desktop.find_dialog.active)
    # Replace: the same dialog with the second field.
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    assert_true(desktop.find_dialog.replacing)
    _ = desktop.ui_apply(String("find"), [
        ui_set(String("replace"), String("1")), ui_act(String("replace_all")),
    ])
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[2], String("1"))


def test_spelling_is_a_declarative_dialog() raises:
    """Project ▸ Spelling is a declarative surface: natively it comes over
    ``tk_desktop_ui`` like the other dialogs, and grid input can't reach
    it behind the sheet."""
    var desktop = _native_desktop(String("x\n"))
    desktop.spelling_dialog.open(List[String](), False)
    assert_equal(desktop.ui_surface(), String("spelling"))
    assert_true(desktop.native_ui_surface_active())
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(desktop.spelling_dialog.active)
    # Nothing selected: Add is a no-op.
    _ = desktop.ui_apply(String("spelling"), [ui_act(String("user"))])
    assert_true(desktop.spelling_dialog.active)
    _ = desktop.ui_apply(String("spelling"), [ui_act(String("close"))])
    assert_false(desktop.spelling_dialog.active)


def test_native_history_selects_and_hides_the_tree_overlay() raises:
    var desktop = _native_desktop(String("x\n"))
    desktop.file_tree.visible = True
    assert_true(desktop.native_tree_shown())
    var es = List[LineHistoryEntry]()
    es.append(LineHistoryEntry(
        String("aaa1111"), String("Ann"), String("2026-10-01"),
        String("first"), String("+a\n"), True,
    ))
    es.append(LineHistoryEntry(
        String("bbb2222"), String("Bo"), String("2026-10-02"),
        String("second"), String("+b\n"), False,
    ))
    desktop.history.open(String("a.txt"), es^)
    assert_true(desktop.native_history_active())
    # The source list must not float over the full-screen history.
    assert_false(desktop.native_tree_shown())
    desktop.native_history_select(1)
    assert_equal(desktop.history.list.selected, 1)
    desktop.history.close()
    assert_true(desktop.native_tree_shown())


def test_native_merge_applies_only_once_every_change_has_a_choice() raises:
    # Staged the way conflict detection leaves it: the buffer holds local
    # edits, the disk holds the other change, and the editor remembers
    # that disk text as the merge's other side.
    var path = _temp_path(String("_native_merge.txt"))
    _ = write_file(path, String("top\ndisk\n"))
    var desktop = _native_desktop(String("top\nmine\n"))
    desktop.windows.windows[0].editor.file_path = path
    desktop.windows.windows[0].editor._conflict_disk_text = String("top\ndisk\n")
    var regions = List[MergeRegion]()
    regions.append(MergeRegion.stable([String("top")]))
    regions.append(MergeRegion.conflict(
        [String("mine")], [String("disk")], [String("base")],
    ))
    desktop.merge_view.open(regions^, 0, path)
    assert_true(desktop.native_merge_active())
    assert_false(desktop.native_merge_finish(True, _SCREEN))   # nothing chosen yet
    assert_true(desktop.merge_view.active)
    desktop.merge_view.native_choose(0, CHOICE_DISK, List[String]())
    assert_true(desktop.native_merge_finish(True, _SCREEN))
    assert_false(desktop.merge_view.active)
    assert_true(String("disk") in desktop.windows.windows[0].editor.text_snapshot())


def test_native_review_picks_navigates_and_ends() raises:
    var root = _repo_with_a_change()
    _ = write_file(root + String("/b.txt"), String("new\n"))   # untracked
    var desktop = _native_desktop(String("x\n"))
    desktop.project = Optional[String](root)
    desktop.review.open(root)
    assert_true(desktop.native_review_picker())
    # The picker is a modal sheet: grid input can't pick behind it.
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(desktop.native_review_picker())
    desktop.native_review_pick(0)          # "Unstaged changes"
    assert_true(desktop.native_review_reviewing())
    assert_equal(desktop.review.file_count(), 2)
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    desktop.paint(canvas, _SCREEN)
    desktop.paint(canvas, _SCREEN)
    # On a.txt's one change: one changed line of the changeset's two.
    assert_equal(desktop.review.current_path(), String("a.txt"))
    var p = desktop.native_review_progress()
    assert_equal(p[0], 1)
    assert_equal(p[1], 2)
    # Next change: a.txt has no more, so it rolls into b.txt.
    desktop.native_review_nav(1)
    desktop.paint(canvas, _SCREEN)
    desktop.paint(canvas, _SCREEN)
    assert_equal(desktop.review.current_path(), String("b.txt"))
    p = desktop.native_review_progress()
    assert_equal(p[0], 2)
    assert_equal(p[1], 2)
    desktop.native_review_close()
    assert_false(desktop.review.active)


def test_native_settings_language_editor_stacks_on_the_settings_window() raises:
    """Settings ▸ Languages ▸ Add opens the language editor over the
    Settings window (its window stack), and its Save lands an override."""
    var desktop = _native_desktop(String("x\n"))
    _ = desktop.dispatch_action(APP_SETTINGS, _SCREEN)
    _ = desktop.ui_apply(String("settings"), [ui_act(String("lang_add"))])
    assert_equal(len(desktop.settings_surfaces()), 2)
    assert_false(desktop.native_ui_surface_active())
    _ = desktop.ui_apply(String("language_editor"), [
        ui_set(String("language_id"), String("zzlang")),
        ui_set(String("file_types"), String("zz zzz")),
        ui_set(String("command"), String("zz-ls --stdio")),
        ui_act(String("add")),
        ui_act(String("save")),
    ])
    assert_equal(len(desktop.settings_surfaces()), 1)
    var found = False
    for ref server in desktop.config.language_servers:
        if server.language_id == String("zzlang"):
            found = True
            assert_equal(len(server.file_types), 2)
    assert_true(found)
    _ = desktop.ui_apply(String("settings"), [ui_act(String("close"))])
    assert_false(desktop.settings.active)


def test_native_pane_headers_take_over_the_header_row() raises:
    var desktop = _native_desktop(String("x\n"))
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.debug_pane.dock.host_chrome)
    desktop.native_pane_act(DOCK_DEBUG_PANE, 0, 2, String(""))
    assert_true(desktop.debug_pane.dock.is_minimized())
    desktop.native_pane_act(DOCK_DEBUG_PANE, 0, 2, String(""))
    assert_false(desktop.debug_pane.dock.is_minimized())
    desktop.native_pane_act(DOCK_DEBUG_PANE, 0, 4, String("debug:stop"))
    assert_equal(desktop.debug_pane.dock.consume_command_id(), String("debug:stop"))
    desktop.config.native_ui = False
    desktop.paint(canvas, _SCREEN)
    assert_false(desktop.debug_pane.dock.host_chrome)


def _row_text(canvas: Canvas, y: Int) -> String:
    var text = String("")
    for x in range(canvas.width):
        text += canvas.get(x, y).glyph
    return text^


def test_native_debug_inspect_hands_the_columns_to_the_host() raises:
    """Under the macOS-style UI the Stack / Locals / Watches cells are
    left blank for the host's tables (``native_rect``), the output log
    starts under them, and a table action stages what a grid click does."""
    var desktop = _native_desktop(String("x\n"))
    desktop.debug_pane.visible = True
    desktop.debug_pane.set_status(String("DAP[x]: stopped"))
    var frames = List[DapStackFrame]()
    frames.append(DapStackFrame(
        7, String("a_rather_long_function_name"), String("/p/a.py"), 3, 0, False,
    ))
    frames.append(DapStackFrame(8, String("main"), String("/p/a.py"), 9, 0, True))
    var locals = List[DapVariable]()
    locals.append(DapVariable(String("obj"), String("<Obj>"), String("Obj"), 42))
    desktop.debug_pane.rebuild_inspect(
        frames^, String("Locals"), locals^, String("Watches"),
        [String("len(x) = 3")], 0,
    )
    desktop.debug_pane.append_output(String("hello from the log"))
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.debug_pane.host_inspect)
    var r = desktop.debug_pane.native_rect
    assert_false(r.is_empty())
    # Nothing of the columns or the status is painted under the host's view.
    for y in range(r.a.y, r.b.y):
        var row = _row_text(canvas, y)
        assert_equal(row.find(String("main")).or_else(-1), -1)
        assert_equal(row.find(String("obj")).or_else(-1), -1)
        assert_equal(row.find(String("stopped")).or_else(-1), -1)
    # The log follows right under it.
    assert_true(String("hello from the log") in _row_text(canvas, r.b.y))
    # Frames keep their whole name for the native table.
    assert_equal(desktop.debug_pane.rows[1].type_name, String("a_rather_long_function_name"))
    # Select the second frame, expand obj, remove the watch, add one.
    desktop.native_debug_act(0, 2, String(""))
    assert_equal(desktop.debug_pane.pending_frame_id, 8)
    assert_true(desktop.debug_pane.focused)
    var obj_row = -1
    var watch_row = -1
    for row_index in range(len(desktop.debug_pane.rows)):
        if desktop.debug_pane.rows[row_index].text.startswith(String("obj")):
            obj_row = row_index
        if desktop.debug_pane.rows[row_index].text.startswith(String("len(x)")):
            watch_row = row_index
    desktop.native_debug_act(0, obj_row, String(""))     # op 0 only selects frames
    assert_equal(desktop.debug_pane.pending_expand_ref, -1)
    desktop.native_debug_act(1, obj_row, String(""))
    assert_equal(desktop.debug_pane.pending_expand_ref, 42)
    desktop.native_debug_act(2, watch_row, String(""))
    assert_equal(desktop.debug_pane.pending_remove_watch, 0)
    desktop.native_debug_act(3, -1, String("y + 1"))
    assert_equal(desktop._dap_watch_exprs[len(desktop._dap_watch_exprs) - 1], String("y + 1"))
    # Floating panels: the panel window's paint hands them over too.
    desktop.float_all_panels(True)
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, _SCREEN)
    assert_true(desktop.debug_pane.dock.host_chrome)
    assert_true(desktop.debug_pane.host_inspect)
    assert_false(desktop.debug_pane.native_rect.is_empty())
    desktop.float_all_panels(False)
    # Retro: the grid paints the columns again.
    desktop.config.native_ui = False
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.debug_pane.native_rect.is_empty())
    var seen = False
    for y in range(canvas.height):
        if String("y + 1 =") in _row_text(canvas, y):
            seen = True
    assert_true(seen)


def test_platinum_pane_headers_are_the_hosts_but_the_inspect_stays_grid() raises:
    """The Mac OS 9 look draws the tool panes' headers, docked and
    floating, but keeps the debug pane's stack and variables on the grid."""
    var desktop = _platinum_desktop(String("x\n"))
    desktop.debug_pane.visible = True
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    canvas.clear(default_attr())
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.host_docked_pane_headers())
    assert_true(desktop.debug_pane.dock.host_chrome)
    assert_false(desktop.debug_pane.host_inspect)
    desktop.float_all_panels(True)
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, _SCREEN)
    assert_true(desktop.host_floating_pane_headers())
    assert_true(desktop.debug_pane.dock.host_chrome)
    assert_false(desktop.debug_pane.host_inspect)
    # The Turbo Vision look: the grid's own header.
    desktop.config.platinum_ui = False
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, _SCREEN)
    assert_false(desktop.debug_pane.dock.host_chrome)


def test_native_project_settings_edit_through_the_sections_and_sync() raises:
    var root = _repo_with_a_change()
    var desktop = _native_desktop(String("x\n"))
    desktop.open_project(root)
    _ = desktop.dispatch_action(PROJECT_SETTINGS, _SCREEN)
    assert_true(desktop.project_settings.active)
    assert_true(desktop.native_ui_surface_active())
    assert_equal(desktop.ui_surface(), String("project_settings"))
    var name = String("project_settings")
    _ = desktop.ui_apply(name, [ui_act(String("target_add"))])
    _ = desktop.ui_apply(name, [
        ui_set(String("target_name"), String("app")),
        ui_set(String("target_program"), String("python3")),
        ui_set(String("target_args"), String("main.py --fast")),
        ui_set(String("target_env"), String("A=1")),
    ])
    _ = desktop.ui_apply(name, [ui_act(String("grammar_add")), ui_set(String("grammar_extension"), String("tmpl"))])
    var opts = grammar_options()
    var html = 0
    for option_index in range(len(opts)):
        if opts[option_index] == String("html"):
            html = option_index
    _ = desktop.ui_apply(name, [ui_set(String("grammar_language"), String(html))])
    # Add opens the action editor on top; its Save lands in the library.
    _ = desktop.ui_apply(name, [ui_act(String("on_save_add"))])
    assert_equal(len(desktop.ui_surfaces()), 2)
    assert_equal(desktop.ui_surface(), String("action_editor"))
    _ = desktop.ui_apply(String("action_editor"), [
        ui_set(String("program"), String("/bin/echo")),
        ui_set(String("args"), String("hi")),
        ui_act(String("save")),
    ])
    assert_equal(desktop.ui_surface(), String("project_settings"))
    _ = desktop.ui_apply(name, [ui_act(String("close"))])   # syncs, then closes
    assert_false(desktop.project_settings.active)
    var found = False
    for ref target in desktop.targets.targets:
        if target.name == String("app"):
            found = True
            assert_equal(len(target.args), 2)
    assert_true(found)
    var mapped = False
    for ref override in desktop.grammar_registry.overrides:
        if override.ext == String("tmpl"):
            mapped = True
    assert_true(mapped)
    assert_true(len(desktop.project_on_save) >= 1)


def test_dialogs_in_their_own_windows_leave_the_project_windows_paste_alone() raises:
    """Turbo Vision look: Find / Replace and Settings stay open in windows
    of their own. Paste in the project window goes to its editor; only
    with the dialog's window key does the dialog own it."""
    var desktop = _native_desktop(String("x"))
    desktop.config.native_ui = False          # the Turbo Vision look
    assert_true(desktop.dialogs_windowed())
    var f = desktop.windows.focused
    desktop.find_dialog.open(False, String("needle"), SearchOptions())
    desktop.project_window_key = True
    assert_true(desktop.paste_text_into_focus(String("ab")))
    assert_true(String("ab") in desktop.windows.windows[f].editor.text_snapshot())
    desktop.project_window_key = False        # the Find window has the keyboard
    assert_false(desktop.paste_text_into_focus(String("cd")))
    desktop.find_dialog.close()
    desktop.settings.active = True
    desktop.project_window_key = True
    assert_true(desktop.paste_text_into_focus(String("ef")))
    desktop.project_window_key = False
    assert_false(desktop.paste_text_into_focus(String("gh")))
    desktop.shutdown()


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()


def test_gutter_right_click_opens_the_gutter_menu() raises:
    var desktop = _native_desktop(String("one\ntwo\nthree\n"))
    desktop.windows.windows[0].editor.line_numbers = True
    var view = desktop.windows.windows[0].interior()
    _ = desktop.handle_event(
        Event.mouse_event(
            Point(view.a.x, view.a.y + 1), MOUSE_BUTTON_RIGHT, True, False,
        ),
        _SCREEN,
    )
    assert_equal(desktop.native_popup_kind(), String("context"))
    var items = desktop.native_popup_items()
    # No file path: nothing to copy or set a breakpoint in.
    assert_equal(len(items), 3)
    assert_equal(items[0].label, String("Show Blame"))
    assert_true(items[1].is_separator())
    assert_equal(items[2].label, String("Toggle Bookmark"))
    _ = desktop.native_popup_choose(items[2].code)
    assert_false(desktop.editor_context_menu.active)
    assert_true(desktop.windows.windows[0].editor.buffer.is_marked(1))
    assert_false(desktop.windows.windows[0].editor.buffer.is_marked(0))


def test_context_menu_separators_divide_groups_and_are_skipped() raises:
    """A separator per group is dropped where it would lead, trail or
    double up; the arrows step over the ones left, and Enter can't pick
    one."""
    var items = List[NativeMenuItem]()
    items.append(NativeMenuItem.separator())
    items.append(NativeMenuItem(
        String("Go to Definition"), CONTEXT_MENU_ACTION_DEFINITION, True,
    ))
    items.append(NativeMenuItem.separator())
    items.append(NativeMenuItem.separator())
    items.append(NativeMenuItem(
        String("Find References"), CONTEXT_MENU_ACTION_REFERENCES, True,
    ))
    items.append(NativeMenuItem.separator())
    var menu = AnchoredMenu()
    menu.open(Point(0, 0), items^)
    assert_equal(len(menu.items), 3)
    assert_equal(menu.items[0].code, CONTEXT_MENU_ACTION_DEFINITION)
    assert_true(menu.items[1].is_separator())
    assert_equal(menu.items[2].code, CONTEXT_MENU_ACTION_REFERENCES)
    assert_true(menu.native_items()[1].is_separator())
    _ = menu.handle_key(Event.key_event(KEY_DOWN))
    assert_equal(menu.selected, 2)
    _ = menu.handle_key(Event.key_event(KEY_UP))
    assert_equal(menu.selected, 0)
    _ = menu.handle_key(Event.key_event(KEY_UP))     # wraps past the start, to the last item
    assert_equal(menu.selected, 2)
    menu.selected = 1
    _ = menu.handle_key(Event.key_event(KEY_ENTER))
    assert_false(menu.submitted)


def test_alt_enter_menu_has_line_and_location_groups() raises:
    """Alt+Enter opens the context menu on a word and off one alike; off
    a word only the line and location groups are there."""
    var desktop = _native_desktop(String("value = 1\n\n"))
    desktop.windows.windows[0].editor.file_path = String("/proj/src/a.py")
    desktop.project = Optional[String](String("/proj"))
    desktop.windows.windows[0].editor.move_to(1, 0, False)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER, MOD_ALT), _SCREEN)
    assert_equal(desktop.native_popup_kind(), String("context"))
    var items = desktop.native_popup_items()
    var labels = List[String]()
    for ref item in items:
        labels.append(
            String("-") if item.is_separator() else item.label
        )
    assert_equal(len(labels), 5)
    assert_equal(labels[0], String("Toggle Bookmark"))
    assert_equal(labels[1], String("Toggle Breakpoint"))
    assert_equal(labels[2], String("-"))
    assert_equal(labels[3], String("Copy Location"))
    assert_equal(labels[4], String("Send Location to Claude"))
    _ = desktop.native_popup_choose(0)
    desktop.windows.windows[0].editor.move_to(0, 2, False)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER, MOD_ALT), _SCREEN)
    items = desktop.native_popup_items()
    assert_equal(items[0].code, CONTEXT_MENU_ACTION_DEFINITION)
    var has_copy = False
    for ref item in items:
        if item.code == CONTEXT_MENU_ACTION_COPY_LOCATION:
            has_copy = True
    assert_true(has_copy)
    _ = desktop.native_popup_choose(0)
    desktop.shutdown()


def test_claude_location_is_project_relative_with_the_selected_lines() raises:
    var desktop = _native_desktop(String("a\nb\nc\nd\n"))
    desktop.windows.windows[0].editor.file_path = String("/proj/src/a.py")
    desktop.project = Optional[String](String("/proj"))
    assert_equal(desktop._claude_location(0, 1), String("@src/a.py#L2"))
    # A selection over rows 1-2 (ending at the start of row 3) that
    # takes in the menu's row names the range.
    desktop.windows.windows[0].editor.move_to(1, 0, False)
    desktop.windows.windows[0].editor.move_to(3, 0, True)
    assert_equal(desktop._claude_location(0, 2), String("@src/a.py#L2-3"))
    # A row outside the selection is named alone.
    assert_equal(desktop._claude_location(0, 0), String("@src/a.py#L1"))
    desktop.project = Optional[String]()
    assert_equal(desktop._claude_location(0, 0), String("@/proj/src/a.py#L1"))
    desktop.shutdown()


def test_menu_replayed_word_left_goes_to_a_focused_terminal() raises:
    """Option+Left reaches the core as Edit ▸ Word Left from the native
    menu; with a terminal pane focused it's the shell's word left, and
    the editor's caret stays put."""
    var desktop = _native_desktop(String("alpha beta"))
    desktop.windows.windows[0].editor.move_to(0, 10, False)
    var pane = TerminalPane()
    pane.visible = True
    desktop.terminal_panes.append(pane^)
    desktop.terminal_panes[0].focused = True
    _ = desktop.dispatch_action(synth_key_action(KEY_LEFT, MOD_ALT), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.selections[0].col, 10)
    # Unfocused, the same action is the editor's.
    desktop.terminal_panes[0].focused = False
    _ = desktop.dispatch_action(synth_key_action(KEY_LEFT, MOD_ALT), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.selections[0].col, 6)
    desktop.shutdown()


def test_a_docked_pane_given_the_keyboard_keys_the_project_window() raises:
    """A pane given the keyboard on purpose (Tasks here; a new terminal
    goes the same way) makes the window it is in key. Docked, with the
    floating panels' window key, that is the project window: keying the
    panels' window instead (as it once did) left the keys with no pane
    there to take them, and they were dropped."""
    var desktop = _native_desktop(String("x"))
    desktop.float_allowed = True
    desktop.tasks_pane.dock.set_edge(EDGE_LEFT)
    desktop.panels_window_key = True
    desktop.toggle_tasks_pane()
    assert_false(desktop.consume_panel_focus_request())
    assert_true(desktop.consume_main_focus_request())
    assert_equal(desktop.key_target().kind, DOCK_TASKS_PANE)
    # Floating, the panels' window is the one to key.
    desktop.toggle_tasks_pane()
    desktop.tasks_pane.dock.set_edge(EDGE_FLOAT)
    desktop.toggle_tasks_pane()
    assert_true(desktop.consume_panel_focus_request())
    assert_false(desktop.consume_main_focus_request())
    desktop.shutdown()


def test_a_floating_terminal_has_the_keyboard_only_in_its_own_window() raises:
    """With the panels floating, a terminal stays the focused pane while
    the user works in the project window. Typed keys, menu chords and
    Paste there are the editor's; in the panels' window they're the
    terminal's, and nothing reaches the editor behind it."""
    var desktop = _native_desktop(String("alpha beta"))
    desktop.windows.windows[0].editor.move_to(0, 10, False)
    var pane = TerminalPane()
    pane.visible = True
    desktop.terminal_panes.append(pane^)
    desktop.terminal_panes[0].focused = True
    desktop.float_all_panels(True)
    # A key typed in the project window.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("!"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("alpha beta!"))
    # A menu chord and Paste with the project window key.
    desktop.panels_window_key = False
    _ = desktop.dispatch_action(synth_key_action(KEY_LEFT, MOD_ALT), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.selections[0].col, 10)
    assert_true(desktop.paste_text_into_focus(String("x")))
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("alpha betax!"))
    # The same with the panels' window key: the editor is left alone.
    desktop.panels_window_key = True
    _ = desktop.dispatch_action(synth_key_action(KEY_LEFT, MOD_ALT), _SCREEN)
    _ = desktop.paste_text_into_focus(String("y"))
    _ = desktop.dispatch_action(EDITOR_UNDO, _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("alpha betax!"))
    assert_equal(desktop.windows.windows[0].editor.selections[0].col, 11)
    # A key typed in the panels' window with no pane focused there goes
    # nowhere, not to the editor.
    desktop.terminal_panes[0].focused = False
    _ = desktop.handle_panels_event(Event.key_event(UInt32(ord("z"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("alpha betax!"))
    desktop.shutdown()


def test_a_key_a_focused_pane_declines_never_reaches_the_editor() raises:
    """A docked pane that has the keyboard and doesn't use a key (Find
    Results and a letter) drops it: it isn't typed into the editor
    behind. Undo there leaves the editor alone too."""
    var desktop = _native_desktop(String("abc"))
    desktop.windows.windows[0].editor.move_to(0, 3, False)
    _ = desktop.paste_text_into_focus(String("d"))
    desktop.find_results_pane.visible = True
    desktop.find_results_pane.focused = True
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    _ = desktop.dispatch_action(EDITOR_UNDO, _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("abcd"))
    # Hidden, its stale focus flag no longer holds the keyboard.
    desktop.find_results_pane.visible = False
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.text_snapshot(), String("abcdx"))
    desktop.shutdown()
