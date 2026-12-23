"""Desktop shell: windows, navigation, session, projects.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true
from turbokod.canvas import Canvas
from turbokod.claude_detect import CLAUDE_WAITING, CLAUDE_WORKING
from turbokod.colors import default_attr
from turbokod.session_store import (
    Session, SessionWindow, _session_path,
    encode_session, load_session, save_session
)
from turbokod.view_state_store import (
    StoredViewState, _view_states_path, load_view_states, save_view_states
)
from turbokod.drafts_store import StoredDraft, save_drafts
from turbokod.desktop import (
    Desktop, PendingSaveAction, _VIEW_STATES_MAX, _project_menu_labels,
    EDITOR_FIND, EDITOR_NAV_BACK, EDITOR_NAV_FORWARD, EDITOR_NEW,
    EDITOR_REPLACE, EDITOR_SAVE, EDITOR_SAVE_AS, EDITOR_SELECT_ALL,
    PROJECT_CLOSE_ACTION,
    PROJECT_SETTINGS, PROJECT_FIND, PROJECT_OPEN_RECENT_PREFIX,
    PROJECT_REPLACE, WINDOW_CLOSE_ALL, WINDOW_FOCUS_PREFIX
)
from turbokod.file_io import (
    basename, delete_path, find_git_project, join_path, make_parent_dirs,
    project_absolute, project_relative, read_file, stat_file, write_file
)
from turbokod.editor import Editor, TextBuffer
from turbokod.file_tree import FILE_TREE_WIDTH
from turbokod.menu import MENU_MARK_NONE, MENU_MARK_OPEN
from turbokod.onig import onig_global_init, onig_tracked_count
from turbokod.project_targets import (
    ProjectTargets, RunTarget, join_env_field, load_project_targets,
    resolved_cwd, resolved_program, save_active_target, split_env_entry,
    split_env_field, write_all_targets,
)
from turbokod.project_settings import ProjectSettings
from turbokod.ui_grid import GridForm, ui_act, ui_set
from turbokod.project_on_save import (
    load_project_on_save, write_project_on_save
)
from turbokod.install_runner import InstallRunner
from turbokod.json import parse_json
from turbokod.lsp_dispatch import (
    CodeActionFileEdit, CompletionItem, FileLocation, LspManager,
    TextEditEntry, _path_to_uri,
)
from turbokod.lsp import LspProcess
from turbokod.grammar_install import DownloadableGrammar
from turbokod.posix import (
    close_fd, getenv_value, kill_pid, realpath, setenv_value, sleep_ms,
)
from turbokod.project_grammars import GrammarOverride
from turbokod.config import (
    MAX_FONT_SIZE, MIN_FONT_SIZE, OnSaveAction, WRAP_SOFT
)
from turbokod.search_options import SearchOptions
from turbokod.settings import Settings
from turbokod.window import WindowManager
from turbokod.events import (
    Event, EVENT_FOCUS_OUT, EVENT_RESIZE, KEY_END, KEY_ENTER, KEY_ESC,
    KEY_HOME, KEY_TAB, MOD_CTRL, MOD_META, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE
)
from turbokod.geometry import Point, Rect
from turbokod.prompt import (
    SUBMIT_FIND_NEXT, SUBMIT_REPLACE, SUBMIT_REPLACE_ALL
)
from turbokod.terminal_pane import TerminalPane
from turbokod.vt import vt_live_count
from turbokod.view import Fill, Label, centered
from turbokod.window import (
    ATTENTION_FLASH_MS, Window, attention_flash_strength,
    paint_attention_outline,
)

from support import (
    _canvas_row, _document_names, _docs_contains, _ensure_dir, _key, _ps_open,
    _rm_rf, _SCREEN, _temp_path, setup_test_env,
)


def _popup_items_one() -> List[CompletionItem]:
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("foobar"), String("foobar"), 6, String(""), String("foobar"),
        False, 0, 0, 0, 0,
        List[TextEditEntry](),
    ))
    return items^


def test_desktop_take_attention_drains_panes_and_dap() raises:
    """``Desktop.take_attention_events`` sums + clears the Desktop
    counter (debugger stops) and every terminal pane's counter."""
    var desktop = Desktop()
    desktop.attention_events = 1                       # as bumped by dap_tick
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WORKING, 0)
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WAITING, 0)
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WAITING, 2000)
    assert_equal(desktop.take_attention_events(), 2)
    assert_equal(desktop.take_attention_events(), 0)   # drained


def test_attention_stays_unseen_until_seen_then_flashes_its_pane() raises:
    """A drained ping counts toward the badge until the user looks at its
    window; seeing it with ``flash`` outlines the pane it came from, and
    only that pane."""
    var desktop = Desktop()
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes[1]._note_claude_state(CLAUDE_WORKING, 0)
    desktop.terminal_panes[1]._note_claude_state(CLAUDE_WAITING, 0)
    desktop.terminal_panes[1]._note_claude_state(CLAUDE_WAITING, 2000)
    desktop.attention_events = 1                       # a debugger stop
    assert_equal(desktop.take_attention_events(), 2)
    assert_equal(desktop.attention_unseen(), 2)
    assert_equal(desktop.take_attention_events(), 0)
    assert_equal(desktop.attention_unseen(), 2)        # draining isn't seeing
    var screen = Rect(0, 0, 120, 40)
    assert_equal(len(desktop.attention_flashes(screen, False)), 0)
    desktop.mark_attention_seen(True)
    assert_equal(desktop.attention_unseen(), 0)
    var flashes = desktop.attention_flashes(screen, False)
    # The debug pane isn't open, so only the terminal pane shows one.
    assert_equal(len(flashes), 1)
    assert_equal(flashes[0].index, 1)
    assert_true(flashes[0].rect == desktop.terminal_pane_rect(screen, 1))
    # The floating-panels surface doesn't show the docked panes' outline.
    assert_equal(len(desktop.attention_flashes(screen, True)), 0)
    # Past the fade it's gone.
    desktop.terminal_panes[1].dock.flash_start_ms -= ATTENTION_FLASH_MS
    assert_equal(len(desktop.attention_flashes(screen, False)), 0)


def test_attention_seen_while_looking_does_not_flash() raises:
    """A ping the user saw arrive (its window had the focus) is just seen:
    no outline."""
    var desktop = Desktop()
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WORKING, 0)
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WAITING, 0)
    desktop.terminal_panes[0]._note_claude_state(CLAUDE_WAITING, 2000)
    _ = desktop.take_attention_events()
    desktop.mark_attention_seen(False)
    assert_equal(desktop.attention_unseen(), 0)
    desktop.mark_attention_seen(True)                  # nothing left to flash
    assert_equal(len(desktop.attention_flashes(Rect(0, 0, 120, 40), False)), 0)


def test_focus_in_sees_pings_with_an_outline() raises:
    """The terminal frontends' focus-in is the user coming back: unseen
    pings are seen and outlined; focus-out clears ``host_focused``."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 120, 40)
    desktop.terminal_panes.append(TerminalPane())
    _ = desktop.handle_event(Event.focus_event(False), screen)
    assert_false(desktop.host_focused)
    desktop.terminal_panes[0].dock.attention_unseen = 1
    _ = desktop.handle_event(Event.focus_event(True), screen)
    assert_true(desktop.host_focused)
    assert_equal(desktop.attention_unseen(), 0)
    assert_equal(len(desktop.attention_flashes(screen, False)), 1)


def test_attention_outline_retints_the_perimeter_and_fades() raises:
    """The cell outline changes the rect's edge cells, not its inside, and
    is gone at the end of the fade."""
    var palette = Desktop().active_theme.palette.copy()
    var canvas = Canvas(20, 10)
    canvas.clear(default_attr())
    var rect = Rect(2, 2, 12, 8)
    var before = canvas.get(5, 5).attr
    paint_attention_outline(canvas, rect, 0, palette)
    assert_true(canvas.get(2, 2).attr != before)      # header row
    assert_true(canvas.get(2, 5).attr != before)      # left edge
    assert_true(canvas.get(11, 5).attr != before)     # right edge
    assert_true(canvas.get(5, 7).attr != before)      # bottom row
    assert_true(canvas.get(5, 5).attr == before)      # inside untouched
    assert_true(canvas.get(1, 5).attr == before)      # outside untouched
    assert_equal(attention_flash_strength(0), 100)
    assert_true(attention_flash_strength(500) < 100)
    assert_equal(attention_flash_strength(ATTENTION_FLASH_MS), 0)


def test_open_file_at_golden_when_already_open() raises:
    """A deliberate open-at-line jump golden-centers the target whether
    the file is being opened fresh OR is already open in a window. Uses a
    temp file under /tmp (no project root) so ``paint``'s session-restore
    never fires and contaminates the window list."""
    var path = _temp_path(String("_golden.txt"))
    var content = String("L0")
    for number in range(1, 3000):
        content += "\n" + String("L") + String(number)
    assert_true(write_file(path, content))
    var desktop = Desktop()
    var screen = Rect(0, 0, 120, 50)
    # Fresh open at a deep line.
    desktop.open_file_at(path, 1500, 0, screen)
    var index = len(desktop.windows.windows) - 1
    assert_true(desktop.windows.windows[index].is_editor)
    var height = desktop.windows.windows[index].interior().height()
    var above = ((height - 1) * 382) // 1000
    assert_equal(
        desktop.windows.windows[index].editor.selections[0].row
            - desktop.windows.windows[index].editor.scroll_y,
        above,
    )                                            # fresh = golden
    # Jump again to a different deep line — now ALREADY open (same path).
    desktop.open_file_at(path, 2500, 0, screen)
    assert_equal(len(desktop.windows.windows), index + 1)   # no second window
    assert_equal(
        desktop.windows.windows[index].editor.selections[0].row
            - desktop.windows.windows[index].editor.scroll_y,
        above,
    )                                            # already-open = golden too
    # ``_jump_to`` (goto-definition / references / nav) defaults to golden
    # for an already-open file too — the regression the user hit.
    desktop._jump_to(FileLocation(path, 1000, 0), screen)
    assert_equal(len(desktop.windows.windows), index + 1)
    assert_equal(
        desktop.windows.windows[index].editor.selections[0].row
            - desktop.windows.windows[index].editor.scroll_y,
        above,
    )
    # …and the debugger opt-out (``golden=False``) does NOT golden-center:
    # a small step from the current line keeps minimal edge scroll.
    desktop._jump_to(FileLocation(path, 1005, 0), screen, golden=False)
    assert_equal(
        desktop.windows.windows[index].editor.selections[0].row
            - desktop.windows.windows[index].editor.scroll_y,
        above + 5,                               # 5 rows below the golden row
    )
    # Regression: with soft/smart wrap ON (the myapp-project default), an
    # already-open jump still golden-centers rather than falling back to
    # minimal edge scroll. Short lines wrap to one visual row each, so the
    # buffer-row offset equals the visual-row offset = ``above``.
    desktop.windows.windows[index].editor.wrap_mode = WRAP_SOFT
    desktop._jump_to(FileLocation(path, 2000, 0), screen)
    assert_equal(
        desktop.windows.windows[index].editor.selections[0].row
            - desktop.windows.windows[index].editor.scroll_y,
        above,
    )


def test_desktop_project_lifecycle() raises:
    var desktop = Desktop()
    assert_false(desktop.project)
    # The Project menu is created at construction time and is always
    # labeled "Project" — both in the no-project state and once a
    # project is loaded. Right-aligned so it lives on the far right
    # of the menu bar. The empty default config has no recents to
    # show, so the initial item list is empty.
    var index = desktop._project_menu_index
    assert_true(index >= 0)
    assert_true(desktop.menu_bar.menus[index].visible)
    assert_true(desktop.menu_bar.menus[index].right_aligned)
    assert_equal(desktop.menu_bar.menus[index].label, String("Project"))
    assert_equal(len(desktop.menu_bar.menus[index].items), 0)
    desktop.detect_project_from(String("examples/hello.mojo"))
    assert_true(desktop.project)
    assert_true(desktop.menu_bar.menus[index].visible)
    # Label stays "Project" — the project name lives in the window
    # title bar, not the menu label.
    assert_equal(desktop.menu_bar.menus[index].label, String("Project"))
    # Active-project items: Project Settings..., Spelling..., separator,
    # the project list (the active project included, checked), separator,
    # close. (The file-tree cycle lives in the host's View menu, not
    # here.) Separators carry no action.
    assert_equal(
        desktop.menu_bar.menus[index].items[0].action, PROJECT_SETTINGS,
    )
    assert_equal(
        desktop.menu_bar.menus[index].items[1].label, String("Spelling..."),
    )
    assert_true(desktop.menu_bar.menus[index].items[2].is_separator)
    var last = len(desktop.menu_bar.menus[index].items) - 1
    assert_equal(
        desktop.menu_bar.menus[index].items[last].action, PROJECT_CLOSE_ACTION,
    )
    assert_true(desktop.menu_bar.menus[index].items[last - 1].is_separator)
    # The active project is listed and checked rather than skipped —
    # that's what makes the menu say which project this window is.
    assert_equal(
        desktop.menu_bar.menus[index].items[3].action,
        PROJECT_OPEN_RECENT_PREFIX + desktop.project.value(),
    )
    assert_true(desktop.menu_bar.menus[index].items[3].checkable)
    assert_true(desktop.menu_bar.menus[index].items[3].checked)
    assert_equal(
        desktop.menu_bar.menus[index].items[3].label, basename(desktop.project.value()),
    )
    # Detection is sticky: a second call doesn't reset the project.
    var first = desktop.project.value()
    desktop.detect_project_from(String("src/turbokod/desktop.mojo"))
    assert_equal(desktop.project.value(), first)
    # close_project clears project state but keeps the menu visible.
    # The label stays "Project" and the dropdown is just the project
    # list now — including the project we just closed, unchecked, so
    # it's one click to come back to it.
    var was = desktop.project.value()
    desktop.close_project()
    assert_false(desktop.project)
    assert_true(desktop.menu_bar.menus[index].visible)
    assert_equal(desktop.menu_bar.menus[index].label, String("Project"))
    assert_true(len(desktop.menu_bar.menus[index].items) >= 1)
    assert_equal(
        desktop.menu_bar.menus[index].items[0].action,
        PROJECT_OPEN_RECENT_PREFIX + was,
    )
    assert_false(desktop.menu_bar.menus[index].items[0].checked)
    # After closing, detection works again.
    desktop.detect_project_from(String("examples/hello.mojo"))
    assert_true(desktop.project)
    assert_true(desktop.menu_bar.menus[index].visible)
    assert_equal(desktop.menu_bar.menus[index].label, String("Project"))


def test_recent_project_pick_routes_to_new_window_when_host_owns_menu() raises:
    """When ``host_owns_menu`` is on (Swift frontend), picking a recent
    project from the Project menu must stash the path on the Desktop and
    return the ``app.new_window`` sentinel so the host spawns a window
    and reads the path back. With ``host_owns_menu`` off (terminal) the
    same action falls back to swap-in-place — verified by the absence
    of a pending path after dispatch."""
    var desktop = Desktop()
    # Prime recents by detecting and then closing the current project.
    desktop.detect_project_from(String("examples/hello.mojo"))
    var primed = desktop.project.value()
    desktop.close_project()
    # The action carries the project root itself, not its slot in
    # ``config.recent_projects``.
    var action = PROJECT_OPEN_RECENT_PREFIX + primed
    # Host-owned: dispatch returns the host sentinel and stashes the path.
    desktop.host_owns_menu = True
    var screen = Rect(0, 0, 80, 24)
    var result = desktop.dispatch_action(action, screen)
    assert_true(result)
    assert_equal(result.value(), String("app.new_window"))
    assert_true(desktop._pending_new_window_project)
    assert_equal(desktop._pending_new_window_project.value(), primed)
    assert_false(desktop.project)   # didn't open here — host will spawn the window
    # Terminal path: same action swaps in place, no pending path.
    desktop._pending_new_window_project = Optional[String]()
    desktop.host_owns_menu = False
    var r2 = desktop.dispatch_action(action, screen)
    assert_false(r2)
    assert_false(desktop._pending_new_window_project)
    assert_true(desktop.project)
    assert_equal(desktop.project.value(), primed)


def _project_menu_row(imm desktop: Desktop, path: String) -> Int:
    """Index of the Project-menu row that opens ``path``, or -1."""
    var index = desktop._project_menu_index
    ref items = desktop.menu_bar.menus[index].items
    for item_index in range(len(items)):
        if items[item_index].action == PROJECT_OPEN_RECENT_PREFIX + path:
            return item_index
    return -1


def test_project_menu_marks_active_and_open_projects() raises:
    """The Project menu is a list of recent projects that also says which
    of them are open: the window's own project is checked, one open in
    another window is labeled "(open)". Both used to be invisible — the
    active project was skipped outright, and a sibling window's project
    was indistinguishable from a plain recent."""
    var desktop = Desktop()
    desktop.detect_project_from(String("examples/hello.mojo"))
    var root = desktop.project.value()
    # A second project, open in another host window. The host pushes the
    # full set (ours included) every frame; the recents entry is what our
    # ``_poll_config_file`` would have adopted from its config write.
    var other = realpath(String("examples"))
    var open_now = List[String]()
    open_now.append(root)
    open_now.append(other)
    desktop.set_open_projects(open_now^)
    desktop.config.recent_projects.append(other)
    # No project change — the per-frame rebuild is what has to notice.
    desktop._rebuild_project_menu()
    var index = desktop._project_menu_index
    var active_row = _project_menu_row(desktop, root)
    var other_row = _project_menu_row(desktop, other)
    assert_true(active_row >= 0)
    assert_true(other_row >= 0)
    assert_true(desktop.menu_bar.menus[index].items[active_row].checked)
    assert_equal(
        desktop.menu_bar.menus[index].items[active_row].label, basename(root),
    )
    # Open elsewhere: marked, but not checked — only one project is *this*
    # window's. The mark lives in the check column, not the label, so a
    # project's name stays its name.
    assert_false(desktop.menu_bar.menus[index].items[other_row].checked)
    assert_equal(desktop.menu_bar.menus[index].items[other_row].mark, MENU_MARK_OPEN)
    assert_equal(
        desktop.menu_bar.menus[index].items[other_row].label, basename(other),
    )
    # ...and the active row carries no mark of its own — the checkmark is
    # the whole signal there.
    assert_equal(
        desktop.menu_bar.menus[index].items[active_row].mark, MENU_MARK_NONE,
    )
    # Picking the active project is a no-op rather than a close-and-reopen.
    var screen = Rect(0, 0, 80, 24)
    var result = desktop.dispatch_action(
        PROJECT_OPEN_RECENT_PREFIX + root, screen,
    )
    assert_false(result)
    assert_true(desktop.project)
    assert_equal(desktop.project.value(), root)


def test_project_menu_pick_follows_its_label_after_recents_reorder() raises:
    """Regression: the menu used to encode a recent's *slot* in
    ``config.recent_projects``. Opening a project in any other window or
    ``tk-tui`` process promotes it to the front of that shared list, and
    every window adopts the new order through ``_poll_config_file`` — so
    slots renumbered underneath an already-built menu and a click landed
    on a different project than the label named (often one that was
    already open, which looked like nothing happening)."""
    var desktop = Desktop()
    var a = realpath(String("examples"))
    var b = realpath(String("tests"))
    desktop.config.recent_projects.append(a)
    desktop.config.recent_projects.append(b)
    desktop._rebuild_project_menu()
    var row = _project_menu_row(desktop, a)
    assert_true(row >= 0)
    var index = desktop._project_menu_index
    var action = desktop.menu_bar.menus[index].items[row].action.copy()
    assert_equal(desktop.menu_bar.menus[index].items[row].label, basename(a))
    # Another window opens `b`; our next poll adopts its promotion.
    var reordered = List[String]()
    reordered.append(b)
    reordered.append(a)
    desktop.config.recent_projects = reordered^
    # The pick built against the old order still opens what it said.
    desktop.host_owns_menu = True
    var result = desktop.dispatch_action(action, Rect(0, 0, 80, 24))
    assert_true(result)
    assert_equal(result.value(), String("app.new_window"))
    assert_true(desktop._pending_new_window_project)
    assert_equal(desktop._pending_new_window_project.value(), a)


def test_project_menu_labels_disambiguate_shared_directory_names() raises:
    """A project is named by its directory, deepened one component at a
    time only for the entries that would otherwise collide."""
    var paths = List[String]()
    paths.append(String("/home/me/work/api"))
    paths.append(String("/home/me/oss/api"))
    paths.append(String("/home/me/turbokod"))
    var labels = _project_menu_labels(paths)
    assert_equal(labels[0], String("work/api"))
    assert_equal(labels[1], String("oss/api"))
    assert_equal(labels[2], String("turbokod"))
    # Trailing slashes don't produce an empty component.
    var trailing = List[String]()
    trailing.append(String("/home/me/turbokod/"))
    assert_equal(_project_menu_labels(trailing)[0], String("turbokod"))


def test_desktop_file_tree_cycle_shrinks_workspace() raises:
    """The View-menu file-tree item is a three-way cycle:
    hidden → docked right → docked left → hidden. The workspace gives
    up ``FILE_TREE_WIDTH`` columns on whichever side the tree occupies."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 30)
    var ws_no_tree = desktop.workspace_rect(screen)
    assert_equal(ws_no_tree.a.x, 0)
    assert_equal(ws_no_tree.b.x, 100)
    # Detect project, then cycle the tree on via the menu action handler.
    desktop.detect_project_from(String("examples/hello.mojo"))
    desktop._cycle_file_tree()
    assert_true(desktop.file_tree.visible)
    assert_false(desktop.file_tree.dock_left)
    var ws_right = desktop.workspace_rect(screen)
    assert_equal(ws_right.a.x, 0)
    assert_equal(ws_right.b.x, 100 - FILE_TREE_WIDTH)
    assert_equal(desktop.file_tree.rect(screen).a.x, 100 - FILE_TREE_WIDTH)
    # Second step: same tree, docked on the left edge instead.
    desktop._cycle_file_tree()
    assert_true(desktop.file_tree.visible)
    assert_true(desktop.file_tree.dock_left)
    var ws_left = desktop.workspace_rect(screen)
    assert_equal(ws_left.a.x, FILE_TREE_WIDTH)
    assert_equal(ws_left.b.x, 100)
    assert_equal(desktop.file_tree.rect(screen).a.x, 0)
    # Third step: hidden again, workspace back to full width.
    desktop._cycle_file_tree()
    assert_false(desktop.file_tree.visible)
    assert_equal(desktop.workspace_rect(screen).a.x, 0)
    assert_equal(desktop.workspace_rect(screen).b.x, 100)


def test_window_min_size_enforced_at_construction() raises:
    """Framework guarantees the rect is wide enough for close + maximize
    chrome and tall enough to hold both borders, even if the caller
    passed a smaller rect."""
    var window = Window(String("tiny"), Rect(0, 0, 3, 1), List[String]())
    assert_true(window.rect.width() >= 10)
    assert_true(window.rect.height() >= 2)
    var ed = Window.editor_window(String("e"), Rect(5, 5, 8, 6), String(""))
    assert_true(ed.rect.width() >= 10)
    assert_true(ed.rect.height() >= 2)


def test_window_min_size_survives_workspace_shrink() raises:
    """``fit_into`` must not produce a sub-minimum window when scaling
    into a workspace that's smaller than the caller's original."""
    var manager = WindowManager()
    manager.add(Window(String("A"), Rect(0, 0, 80, 24), List[String]()))
    manager.fit_into(Rect(0, 0, 80, 24))
    manager.fit_into(Rect(0, 0, 12, 4))
    assert_true(manager.windows[0].rect.width() >= 10)
    assert_true(manager.windows[0].rect.height() >= 2)


def test_window_manager_fit_into_moves_then_resizes() raises:
    """``fit_into`` prefers moving over resizing; resizes only when the window
    is wider/taller than the new workspace. This is the first ``fit_into``
    after construction, which has no baseline to scale against, so it
    clips and moves rather than scaling."""
    var manager = WindowManager()
    # Window that fits but is past the new right edge — should move left.
    manager.add(Window(String("A"), Rect(70, 5, 90, 15), List[String]()))
    # Window that's wider than the new workspace — should be resized.
    manager.add(Window(String("B"), Rect(5, 5, 95, 15), List[String]()))
    var smaller = Rect(0, 1, 80, 25)
    manager.fit_into(smaller)
    # A: 20 wide, fits in 80; expected to be slid left to (60, 80).
    assert_equal(manager.windows[0].rect.b.x, 80)
    assert_equal(manager.windows[0].rect.width(), 20)
    # B: was 90 wide; gets clipped to workspace width 80.
    assert_equal(manager.windows[1].rect.a.x, 0)
    assert_equal(manager.windows[1].rect.b.x, 80)
    assert_equal(manager.windows[1].rect.width(), 80)


def test_desktop_dispatch_editor_save_is_consumed_when_no_editor() raises:
    """Save with no editor focused should be a no-op intercepted by Desktop —
    the action does not bubble back to the caller."""
    var desktop = Desktop()
    var maybe = desktop.dispatch_action(EDITOR_SAVE, _SCREEN)
    assert_false(Bool(maybe))


def test_desktop_dispatch_passes_through_unknown_actions() raises:
    var desktop = Desktop()
    var maybe = desktop.dispatch_action(String("focus:About"), _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), String("focus:About"))


def test_desktop_dispatch_editor_save_writes_focused_editor() raises:
    var path = _temp_path(String("_dsave.txt"))
    assert_true(write_file(path, String("hello\n")))
    var desktop = Desktop()
    desktop.windows.add(Window.from_file(String("dsave.txt"), Rect(0, 1, 40, 12), path))
    # Mark dirty by appending a char.
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    assert_true(desktop.windows.windows[0].editor.dirty)
    var maybe = desktop.dispatch_action(EDITOR_SAVE, _SCREEN)
    assert_false(Bool(maybe))
    assert_false(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path), String("hello!\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_a_save_that_cant_write_says_so() raises:
    # only the dirty mark showed it
    var dir = _temp_path(String("_dsave_gone"))
    var path = dir + String("/f.txt")
    make_parent_dirs(path)
    assert_true(write_file(path, String("hello\n")))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    assert_true(delete_path(path))
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())
    _ = desktop.dispatch_action(EDITOR_SAVE, _SCREEN)
    assert_true(desktop.windows.windows[0].editor.dirty)
    assert_equal(desktop.status_bar.message, String("Can't save f.txt"))
    # nor did Save As
    desktop.status_bar.set_message(String(""), default_attr())
    desktop.save_as_dialog.open(dir + String("/g.txt"))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(desktop.status_bar.message, String("Can't save g.txt"))
    assert_equal(desktop.windows.windows[0].editor.file_path, path)


def test_window_focus_change_saves_prior_window() raises:
    """Switching focus from window A to window B saves A's dirty
    buffer — the per-window counterpart of ``EVENT_FOCUS_OUT``'s
    app-wide save. Exercises the default (``config.auto_save`` is
    ``True`` out of the box)."""
    var path_a = _temp_path(String("_wfc_a.txt"))
    var path_b = _temp_path(String("_wfc_b.txt"))
    assert_true(write_file(path_a, String("aaa\n")))
    assert_true(write_file(path_b, String("bbb\n")))
    var desktop = Desktop()
    var canvas = Canvas(_SCREEN.width(), _SCREEN.height())
    desktop.windows.add(Window.from_file(String("a"), Rect(0, 1, 40, 12), path_a))
    desktop.windows.add(Window.from_file(String("b"), Rect(40, 1, 80, 12), path_b))
    # Seed the focus tracker with the current focused editor.
    desktop.paint(canvas, _SCREEN)
    # Make A dirty.
    desktop.windows.focus_by_index(0)
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    assert_true(desktop.windows.windows[0].editor.dirty)
    # Run a paint to update the tracker against A.
    desktop.paint(canvas, _SCREEN)
    # Switch focus to B — next paint should save A.
    desktop.windows.focus_by_index(1)
    desktop.paint(canvas, _SCREEN)
    assert_false(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path_a), String("aaa!\n"))
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_window_focus_change_via_dispatch_action_saves() raises:
    """The tab bar click path lands at ``dispatch_action(WINDOW_FOCUS_PREFIX
    + index)``. After the next paint that route must have saved the
    previously focused dirty editor — same as direct ``focus_by_index``."""
    var path_a = _temp_path(String("_wfc_disp_a.txt"))
    var path_b = _temp_path(String("_wfc_disp_b.txt"))
    assert_true(write_file(path_a, String("aaa\n")))
    assert_true(write_file(path_b, String("bbb\n")))
    var desktop = Desktop()
    var canvas = Canvas(_SCREEN.width(), _SCREEN.height())
    desktop.windows.add(Window.from_file(String("a"), Rect(0, 1, 40, 12), path_a))
    desktop.windows.add(Window.from_file(String("b"), Rect(40, 1, 80, 12), path_b))
    desktop.paint(canvas, _SCREEN)
    # Focus A and dirty it.
    _ = desktop.dispatch_action(WINDOW_FOCUS_PREFIX + String(0), _SCREEN)
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    assert_true(desktop.windows.windows[0].editor.dirty)
    desktop.paint(canvas, _SCREEN)
    # Now dispatch the tab-bar route to focus B.
    _ = desktop.dispatch_action(WINDOW_FOCUS_PREFIX + String(1), _SCREEN)
    desktop.paint(canvas, _SCREEN)
    assert_false(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path_a), String("aaa!\n"))
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_window_focus_change_skips_untitled_buffer() raises:
    """An untitled (no backing path) editor losing focus must not be
    saved — same skip rule as ``_autosave_all_dirty``."""
    var path_b = _temp_path(String("_wfc_unt_b.txt"))
    assert_true(write_file(path_b, String("bbb\n")))
    var desktop = Desktop()
    var canvas = Canvas(_SCREEN.width(), _SCREEN.height())
    # Window 0 is an untitled in-memory buffer (no file_path).
    desktop.windows.add(Window.editor_window(
        String("untitled"), Rect(0, 1, 40, 12), String("scratch\n"),
    ))
    desktop.windows.add(Window.from_file(String("b"), Rect(40, 1, 80, 12), path_b))
    desktop.paint(canvas, _SCREEN)
    desktop.windows.focus_by_index(0)
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    assert_true(desktop.windows.windows[0].editor.dirty)
    desktop.paint(canvas, _SCREEN)
    desktop.windows.focus_by_index(1)
    # Should not raise (untitled has no path; tracker skips it).
    desktop.paint(canvas, _SCREEN)
    # Still dirty — untitled buffers are never auto-saved.
    assert_true(desktop.windows.windows[0].editor.dirty)
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_desktop_breakpoint_condition_prompt_keeps_a_path_with_a_pipe() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("a\nb\nc\n"),
    ))
    var path = String("/proj/odd|name.py")
    desktop.windows.windows[0].editor.file_path = path
    desktop.windows.windows[0].editor.move_to(2, 0, False)
    desktop._debug_open_condition_prompt()
    assert_true(desktop.prompt.active)
    desktop.prompt.input.set_text(String("i > 0"))
    desktop.prompt.submitted = True
    _ = desktop._on_prompt_submit()
    assert_equal(desktop.dap.breakpoint_condition(path, 2), String("i > 0"))


def test_desktop_replace_all_button_runs_global_replace() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar foo\n"),
    ))
    # Click "Replace..." — the prompt opens with two input strips.
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    assert_true(desktop.prompt.active)
    assert_true(desktop.prompt.has_second)
    # Fill both fields and fire the Replace All button. Replace All
    # closes the dialog after running.
    desktop.prompt.input.set_text(String("foo"))
    desktop.prompt.second_input.set_text(String("BAR"))
    desktop.prompt.submitted = True
    desktop.prompt.submit_kind = SUBMIT_REPLACE_ALL
    _ = desktop._on_prompt_submit()
    assert_false(desktop.prompt.active)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("BAR bar BAR"))


def test_desktop_replace_button_replaces_current_match_then_advances() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar foo\n"),
    ))
    # Select the first "foo" so it counts as the current match.
    desktop.windows.windows[0].editor.move_to(0, 0, False)
    desktop.windows.windows[0].editor.move_to(0, 3, True)
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    desktop.prompt.input.set_text(String("foo"))
    desktop.prompt.second_input.set_text(String("BAR"))
    desktop.prompt.submitted = True
    desktop.prompt.submit_kind = SUBMIT_REPLACE
    _ = desktop._on_prompt_submit()
    # First "foo" replaced; cursor advanced to the second "foo" (now
    # selected as the next match) and the dialog is still open so the
    # user can keep stepping.
    assert_true(desktop.prompt.active)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("BAR bar foo"))
    assert_equal(desktop.windows.windows[0].editor.selection_text(), String("foo"))


def test_desktop_find_next_button_just_advances() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar foo\n"),
    ))
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    desktop.prompt.input.set_text(String("foo"))
    desktop.prompt.second_input.set_text(String("BAR"))
    desktop.prompt.submitted = True
    desktop.prompt.submit_kind = SUBMIT_FIND_NEXT
    _ = desktop._on_prompt_submit()
    # Buffer untouched; cursor parked on the first "foo"; dialog open.
    assert_true(desktop.prompt.active)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("foo bar foo"))
    assert_equal(desktop.windows.windows[0].editor.selection_text(), String("foo"))


def test_desktop_replace_seeds_find_from_selection() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar baz\n"),
    ))
    # Select "bar" in the editor.
    desktop.windows.windows[0].editor.move_to(0, 4, False)
    desktop.windows.windows[0].editor.move_to(0, 7, True)
    _ = desktop.dispatch_action(EDITOR_REPLACE, _SCREEN)
    assert_true(desktop.prompt.active)
    assert_true(desktop.prompt.has_second)
    # Find prefilled with the selection, fully selected; cursor jumps
    # to the empty Replace field so the next keystroke types the
    # replacement rather than overwriting the seed.
    assert_equal(desktop.prompt.input.text, String("bar"))
    assert_true(desktop.prompt.input.has_selection())
    assert_equal(desktop.prompt.second_input.text, String(""))
    assert_true(desktop.prompt._focus.is_focused(1))


def test_desktop_find_seeds_from_editor_selection() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar baz\n"),
    ))
    # Select "bar" in the editor.
    desktop.windows.windows[0].editor.move_to(0, 4, False)
    desktop.windows.windows[0].editor.move_to(0, 7, True)
    assert_equal(desktop.windows.windows[0].editor.selection_text(), String("bar"))
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.prompt.active)
    # Prefilled with the selection, fully selected so a typed key replaces it.
    assert_equal(desktop.prompt.input.text, String("bar"))
    assert_true(desktop.prompt.input.has_selection())
    assert_equal(desktop.prompt.input.selection_text(), String("bar"))


def test_desktop_find_skips_seed_for_multiline_selection() raises:
    # A find term must be single-line; a multi-line editor selection
    # is not a meaningful default for the prompt.
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo\nbar\nbaz\n"),
    ))
    desktop.windows.windows[0].editor.move_to(0, 0, False)
    desktop.windows.windows[0].editor.move_to(1, 3, True)
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.prompt.active)
    assert_equal(desktop.prompt.input.text, String(""))


def test_desktop_find_no_selection_no_prefill() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar baz\n"),
    ))
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.prompt.active)
    assert_equal(desktop.prompt.input.text, String(""))


def test_desktop_open_file_uses_80_percent_size() raises:
    var path = _temp_path(String("_open80.txt"))
    assert_true(write_file(path, String("hello\n")))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    var ws = desktop.workspace_rect(_SCREEN)
    assert_equal(desktop.windows.windows[0].rect.width(), (ws.width() * 80) // 100)
    assert_equal(desktop.windows.windows[0].rect.height(), (ws.height() * 80) // 100)
    # First open lands at the workspace origin (no cascade yet).
    assert_equal(desktop.windows.windows[0].rect.a.x, ws.a.x)
    assert_equal(desktop.windows.windows[0].rect.a.y, ws.a.y)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_a_file_that_cant_be_read_isnt_opened() raises:
    var path = _temp_path(String("_open_unreadable.txt"))
    assert_true(write_file(path, String("hello\n")))
    _ = external_call["chmod", Int32]((path + String("\0")).unsafe_ptr(), UInt16(0))
    var desktop = Desktop()
    with assert_raises():
        desktop.open_file(path, _SCREEN)
    assert_equal(len(desktop.windows.windows), 0)
    assert_true(desktop.status_bar.message.startswith("Can't read "), desktop.status_bar.message)
    assert_true(desktop.status_bar.message.endswith("_open_unreadable.txt"), desktop.status_bar.message)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_desktop_open_file_cascades_by_one() raises:
    var path_a = _temp_path(String("_cascade_a.txt"))
    var path_b = _temp_path(String("_cascade_b.txt"))
    var path_c = _temp_path(String("_cascade_c.txt"))
    assert_true(write_file(path_a, String("a\n")))
    assert_true(write_file(path_b, String("b\n")))
    assert_true(write_file(path_c, String("c\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    desktop.open_file(path_b, _SCREEN)
    desktop.open_file(path_c, _SCREEN)
    var ws = desktop.workspace_rect(_SCREEN)
    assert_equal(desktop.windows.windows[0].rect.a.x, ws.a.x + 0)
    assert_equal(desktop.windows.windows[0].rect.a.y, ws.a.y + 0)
    assert_equal(desktop.windows.windows[1].rect.a.x, ws.a.x + 1)
    assert_equal(desktop.windows.windows[1].rect.a.y, ws.a.y + 1)
    assert_equal(desktop.windows.windows[2].rect.a.x, ws.a.x + 2)
    assert_equal(desktop.windows.windows[2].rect.a.y, ws.a.y + 2)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_c + String("\0")).unsafe_ptr())


def test_desktop_open_file_focuses_existing() raises:
    """Re-opening an already-open path focuses that window instead of
    creating a duplicate."""
    var path_a = _temp_path(String("_dedup_a.txt"))
    var path_b = _temp_path(String("_dedup_b.txt"))
    assert_true(write_file(path_a, String("a\n")))
    assert_true(write_file(path_b, String("b\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    desktop.open_file(path_b, _SCREEN)
    assert_equal(len(desktop.windows.windows), 2)
    assert_equal(desktop.windows.focused, 1)
    # Re-opening A should focus the existing window, not add a third.
    desktop.open_file(path_a, _SCREEN)
    assert_equal(len(desktop.windows.windows), 2)
    assert_equal(desktop.windows.focused, 0)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_desktop_open_file_inherits_maximize_state() raises:
    var path_a = _temp_path(String("_maxinh_a.txt"))
    var path_b = _temp_path(String("_maxinh_b.txt"))
    assert_true(write_file(path_a, String("m\n")))
    assert_true(write_file(path_b, String("n\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    # Maximize the first window, then open a second (different) file.
    desktop.windows.windows[0].toggle_maximize(desktop.workspace_rect(_SCREEN))
    assert_true(desktop.windows.windows[0].is_maximized)
    desktop.open_file(path_b, _SCREEN)
    # The new window inherits maximized mode but its restore rect is the
    # 80% cascade slot (so toggling brings it back to the right size).
    assert_true(desktop.windows.windows[1].is_maximized)
    var ws = desktop.workspace_rect(_SCREEN)
    assert_true(desktop.windows.windows[1].rect == ws)
    assert_equal(
        desktop.windows.windows[1]._restore_rect.width(), (ws.width() * 80) // 100,
    )
    assert_equal(desktop.windows.windows[1]._restore_rect.a.x, ws.a.x + 1)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_desktop_new_file_creates_untitled_editor_window() raises:
    """``new_file`` opens an empty editor with no backing path so Save
    falls through to Save As, and successive calls get unique titles."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    assert_equal(len(desktop.windows.windows), 1)
    assert_true(desktop.windows.windows[0].is_editor)
    assert_equal(desktop.windows.windows[0].title, String("Untitled"))
    assert_equal(desktop.windows.windows[0].editor.file_path, String(""))
    assert_equal(desktop.windows.windows[0].editor.buffer.line_count(), 1)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String(""))
    desktop.new_file(_SCREEN)
    assert_equal(len(desktop.windows.windows), 2)
    assert_equal(desktop.windows.windows[1].title, String("Untitled 2"))


def test_desktop_dispatch_editor_new_opens_window() raises:
    """The framework intercepts ``EDITOR_NEW`` so apps wired to the action
    don't need any extra handling for File → New."""
    var desktop = Desktop()
    var maybe = desktop.dispatch_action(EDITOR_NEW, _SCREEN)
    assert_false(Bool(maybe))                    # framework consumed the action
    assert_equal(len(desktop.windows.windows), 1)
    assert_true(desktop.windows.windows[0].is_editor)
    assert_equal(desktop.windows.windows[0].editor.file_path, String(""))


def test_desktop_save_as_updates_window_title() raises:
    """After Save As succeeds, the window's title bar reflects the
    just-chosen filename — both when an Untitled buffer is being given
    a name for the first time and when an existing file is saved under
    a new name. Without this the tab strip + title border keep showing
    the pre-save name even though ``editor.file_path`` is already the
    new path."""
    var path_a = _temp_path(String("_saveas_untitled.txt"))
    var path_b = _temp_path(String("_saveas_renamed.txt"))
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    assert_equal(desktop.windows.windows[0].title, String("Untitled"))
    # Untitled → first save under ``path_a``. Seed and submit the
    # dialog directly — same control flow ``EDITOR_SAVE_AS`` triggers.
    desktop.save_as_dialog.open(path_a)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.file_path, path_a)
    assert_equal(desktop.windows.windows[0].title, basename(path_a))
    # Already-named buffer → save under a different name.
    desktop.save_as_dialog.open(path_b)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.file_path, path_b)
    assert_equal(desktop.windows.windows[0].title, basename(path_b))
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_save_as_asks_before_replacing_a_file() raises:
    # the dialog lists only folders: nothing showed the name was taken
    var path = _temp_path(String("_saveas_taken.txt"))
    assert_true(write_file(path, String("keep\n")))
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    desktop.save_as_dialog.open(path)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(desktop.confirm_dialog.active)
    # Enter takes the default, Cancel, which keeps the file
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_false(desktop.confirm_dialog.active)
    assert_equal(read_file(path), String("keep\n"))
    assert_equal(desktop.windows.windows[0].editor.file_path, String(""))
    desktop.save_as_dialog.open(path)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("r"))), _SCREEN)  # Replace
    assert_equal(read_file(path), String("x"))
    assert_equal(desktop.windows.windows[0].editor.file_path, path)
    assert_equal(desktop.windows.windows[0].title, basename(path))
    # saving as the file it already is doesn't ask
    _ = desktop.handle_event(Event.key_event(UInt32(ord("y"))), _SCREEN)
    desktop.save_as_dialog.open(path)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_false(desktop.confirm_dialog.active)
    assert_equal(read_file(path), String("xy"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def _open_dirty_file(mut desktop: Desktop, name: String, auto_save: Bool) raises -> String:
    var path = _temp_path(name)
    assert_true(write_file(path, String("old\n")))
    desktop.config.auto_save = auto_save
    desktop.open_file(path, _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    assert_true(desktop.windows.windows[0].editor.dirty)
    return path^


def test_closing_a_window_saves_its_edits_with_auto_save() raises:
    var desktop = Desktop()
    var path = _open_dirty_file(desktop, String("_close_autosave.txt"), True)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    assert_equal(len(desktop.windows.windows), 0)
    assert_equal(read_file(path), String("xold\n"))


def test_closing_a_window_with_unsaved_edits_asks_first() raises:
    var desktop = Desktop()
    var path = _open_dirty_file(desktop, String("_close_ask.txt"), False)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    assert_true(desktop.confirm_dialog.active)
    _ = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)  # Cancel: keep it
    assert_equal(len(desktop.windows.windows), 1)
    assert_true(desktop.windows.windows[0].editor.dirty)
    # the close button asks the same
    var corner = desktop.windows.windows[0].rect.a
    _ = desktop.handle_event(Event.mouse_event(
        Point(corner.x + 2, corner.y), MOUSE_BUTTON_LEFT, pressed=True, motion=False,
    ), _SCREEN)
    assert_true(desktop.confirm_dialog.active)
    assert_equal(len(desktop.windows.windows), 1)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("d"))), _SCREEN)  # Delete
    assert_equal(len(desktop.windows.windows), 0)
    assert_equal(read_file(path), String("old\n"))


def test_closing_a_window_with_unsaved_edits_can_save_them() raises:
    var desktop = Desktop()
    var path = _open_dirty_file(desktop, String("_close_save.txt"), False)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    assert_true(desktop.confirm_dialog.active)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)  # the default: Save
    assert_false(desktop.confirm_dialog.active)
    assert_equal(len(desktop.windows.windows), 0)
    assert_equal(read_file(path), String("xold\n"))


def test_saving_an_untitled_buffer_on_close_goes_through_save_as() raises:
    var path = _temp_path(String("_close_untitled.txt"))
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("s"))), _SCREEN)
    assert_true(desktop.save_as_dialog.active)
    assert_equal(len(desktop.windows.windows), 1)
    # cancelling the Save As keeps the window, and a later Save As doesn't close it
    _ = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)
    assert_false(desktop.save_as_dialog.active)
    assert_equal(len(desktop.windows.windows), 1)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("s"))), _SCREEN)
    desktop.save_as_dialog.open(path)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(len(desktop.windows.windows), 0)
    assert_equal(read_file(path), String("x"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_closing_a_typed_untitled_buffer_asks_first() raises:
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    assert_equal(len(desktop.windows.windows), 0)  # nothing typed: just closes
    desktop.new_file(_SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("w")), MOD_META), _SCREEN)
    assert_true(desktop.confirm_dialog.active)


def test_close_all_leaves_unsaved_work_open() raises:
    var desktop = Desktop()
    var path = _open_dirty_file(desktop, String("_close_all.txt"), True)
    desktop.new_file(_SCREEN)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("y"))), _SCREEN)
    _ = desktop.dispatch_action(WINDOW_CLOSE_ALL, _SCREEN)
    assert_equal(len(desktop.windows.windows), 1)
    assert_equal(desktop.windows.windows[0].editor.file_path, String(""))
    assert_equal(read_file(path), String("xold\n"))


def test_quitting_saves_edits_with_auto_save() raises:
    var desktop = Desktop()
    var path = _open_dirty_file(desktop, String("_close_quit.txt"), True)
    desktop.shutdown()
    assert_equal(read_file(path), String("xold\n"))


def _park_rename(mut desktop: Desktop, path: String, asked_on: String, col: Int):
    var manager = LspManager()
    var edits = List[TextEditEntry]()
    edits.append(TextEditEntry(0, col, 0, col + 3, String("bar")))
    var file_edits = List[CodeActionFileEdit]()
    file_edits.append(CodeActionFileEdit(_path_to_uri(path), edits^))
    manager._rename.path = path
    manager._rename.text = asked_on
    manager._rename.finish(file_edits^)
    desktop.lsp_managers.append(manager^)


def test_a_rename_answered_after_more_typing_is_dropped() raises:
    var path = _temp_path(String("_rename_stale.py"))
    assert_true(write_file(path, String("def foo(): pass\n")))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    _park_rename(desktop, path, String("def foo(): pass\n"), 4)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("#"))), _SCREEN)
    desktop._drain_rename_edits(_SCREEN)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("#def foo(): pass"))
    assert_true(desktop.status_bar.message.startswith("Not renamed"), desktop.status_bar.message)
    # unchanged, it's applied
    _park_rename(desktop, path, desktop.windows.windows[0].editor.text_snapshot(), 5)
    desktop._drain_rename_edits(_SCREEN)
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("#def bar(): pass"))


def test_on_type_formatting_answered_after_more_typing_is_dropped() raises:
    var path = _temp_path(String("_ontype_stale.c"))
    assert_true(write_file(path, String("x\n")))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    var manager = LspManager()
    manager._on_type.path = path
    manager._on_type.text = desktop.windows.windows[0].editor.text_snapshot()
    manager._on_type.value.append(TextEditEntry(0, 0, 0, 0, String("  ")))
    manager._on_type.ready = True
    desktop.lsp_managers.append(manager^)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("y"))), _SCREEN)
    desktop._drain_on_type()
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("yx"))
    var mi = len(desktop.lsp_managers) - 1  # opening a .c file may have added one
    desktop.lsp_managers[mi]._on_type.text = desktop.windows.windows[0].editor.text_snapshot()
    desktop.lsp_managers[mi]._on_type.value.append(TextEditEntry(0, 0, 0, 0, String("  ")))
    desktop.lsp_managers[mi]._on_type.ready = True
    desktop._drain_on_type()
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("  yx"))


def test_desktop_window_menu_lists_open_windows() raises:
    var desktop = Desktop()
    desktop.windows.add(Window(String("alpha"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("beta"),  Rect(0, 1, 20, 5), List[String]()))
    desktop._rebuild_window_menu()
    var menu = desktop.menu_bar.menus[desktop._window_menu_index].copy()
    # 2 window items + separator + Maximize all + Restore all = 5 items.
    assert_equal(len(menu.items), 5)
    assert_equal(menu.items[0].label, String("alpha"))
    assert_equal(menu.items[0].action, String("window:focus:0"))
    assert_equal(menu.items[1].label, String("beta"))
    assert_equal(menu.items[1].action, String("window:focus:1"))
    assert_true(menu.items[2].is_separator)
    assert_equal(menu.items[3].label, String("Maximize all"))
    assert_equal(menu.items[4].label, String("Restore all"))


def test_desktop_window_menu_when_empty() raises:
    var desktop = Desktop()
    desktop._rebuild_window_menu()
    var menu = desktop.menu_bar.menus[desktop._window_menu_index].copy()
    # No windows: skip the separator, just show the bulk actions.
    assert_equal(len(menu.items), 2)
    assert_equal(menu.items[0].label, String("Maximize all"))
    assert_equal(menu.items[1].label, String("Restore all"))


def test_desktop_window_focus_action_focuses_window() raises:
    var desktop = Desktop()
    desktop.windows.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("c"), Rect(0, 1, 20, 5), List[String]()))
    # Focus the first window via the dynamic action string. The windows list
    # itself stays in insertion order (so menu bindings remain stable); only
    # ``focused`` and the z-order change.
    _ = desktop.dispatch_action(String("window:focus:0"), _SCREEN)
    assert_equal(desktop.windows.focused, 0)
    assert_equal(desktop.windows.windows[0].title, String("a"))
    assert_equal(desktop.windows.windows[1].title, String("b"))
    assert_equal(desktop.windows.windows[2].title, String("c"))
    # Focused window is at the top of z-order.
    assert_equal(desktop.windows.z_order[len(desktop.windows.z_order) - 1], 0)


def test_desktop_maximize_all_and_restore_all() raises:
    var desktop = Desktop()
    desktop.windows.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("b"), Rect(5, 6, 30, 12), List[String]()))
    var ws = desktop.workspace_rect(_SCREEN)
    _ = desktop.dispatch_action(String("window:maximize_all"), _SCREEN)
    for ref current_window in desktop.windows.windows:
        assert_true(current_window.is_maximized)
        assert_true(current_window.rect == ws)
    _ = desktop.dispatch_action(String("window:restore_all"), _SCREEN)
    assert_false(desktop.windows.windows[0].is_maximized)
    assert_false(desktop.windows.windows[1].is_maximized)
    assert_true(desktop.windows.windows[0].rect == Rect(0, 1, 20, 5))
    assert_true(desktop.windows.windows[1].rect == Rect(5, 6, 30, 12))


def test_desktop_project_find_requires_active_project() raises:
    var desktop = Desktop()
    # No project: dispatch is a no-op (the modal stays closed).
    _ = desktop.dispatch_action(PROJECT_FIND, _SCREEN)
    assert_false(desktop.project_find.active)
    # With a project: the Find in Project picker opens.
    desktop.detect_project_from(String("examples/hello.mojo"))
    _ = desktop.dispatch_action(PROJECT_FIND, _SCREEN)
    assert_true(desktop.project_find.active)


def test_desktop_project_replace_opens_find_in_replace_mode() raises:
    var desktop = Desktop()
    # No project: dispatch is a no-op (the modal stays closed).
    _ = desktop.dispatch_action(PROJECT_REPLACE, _SCREEN)
    assert_false(desktop.project_find.active)
    # With a project: Cmd+Shift+R opens the same find surface, in replace
    # mode (a Replace strip + the Replace All action).
    desktop.detect_project_from(String("examples/hello.mojo"))
    _ = desktop.dispatch_action(PROJECT_REPLACE, _SCREEN)
    assert_true(desktop.project_find.active)
    assert_true(desktop.project_find.replace_mode)
    # Plain Find (Cmd+Shift+F) reuses the struct but skips replace mode.
    _ = desktop.dispatch_action(PROJECT_FIND, _SCREEN)
    assert_false(desktop.project_find.replace_mode)


def test_nav_history_records_initial_open() raises:
    """Opening a file seeds the nav stack with the file's starting
    cursor position so the very first Cmd+[ has somewhere to go."""
    var path = _temp_path(String("_nav_init.txt"))
    assert_true(write_file(path, String("alpha\nbeta\ngamma\n")))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 1)
    assert_equal(desktop._nav_pos, 0)
    assert_equal(desktop._nav_stack[0].file_path, path)
    assert_equal(desktop._nav_stack[0].row, 0)
    assert_equal(desktop._nav_stack[0].col, 0)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_nav_history_ignores_small_drift() raises:
    """Movement under the row / col threshold inside the same file
    does not push a new entry — the stack only captures real jumps."""
    var path = _temp_path(String("_nav_drift.txt"))
    var lines = String("")
    for _ in range(50):
        lines = lines + String("x\n")
    assert_true(write_file(path, lines))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 1)
    # Move 5 rows down — under the 10-row threshold; no new entry.
    desktop.windows.windows[0].editor.move_to(5, 0, False, True)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 1)
    # Move another 4 rows — total 9 from the recorded baseline; still no.
    desktop.windows.windows[0].editor.move_to(9, 0, False, True)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 1)
    # Cross the threshold — a new entry lands at the current position.
    desktop.windows.windows[0].editor.move_to(20, 0, False, True)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 2)
    assert_equal(desktop._nav_stack[1].row, 20)
    assert_equal(desktop._nav_pos, 1)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_nav_history_records_file_change() raises:
    """A focus change to a different file always records, regardless of
    where the cursor lands — cross-file motion is what the back button
    is most useful for."""
    var path_a = _temp_path(String("_nav_fa.txt"))
    var path_b = _temp_path(String("_nav_fb.txt"))
    assert_true(write_file(path_a, String("a1\na2\na3\n")))
    assert_true(write_file(path_b, String("b1\nb2\nb3\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    desktop._track_nav_position()
    desktop.open_file(path_b, _SCREEN)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 2)
    assert_equal(desktop._nav_stack[0].file_path, path_a)
    assert_equal(desktop._nav_stack[1].file_path, path_b)
    assert_equal(desktop._nav_pos, 1)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_nav_history_back_and_forward() raises:
    """Cmd+[ steps back through stored entries; Cmd+] returns forward.
    Both bottom-out as no-ops at the ends of the stack."""
    var path_a = _temp_path(String("_nav_ba.txt"))
    var path_b = _temp_path(String("_nav_bb.txt"))
    assert_true(write_file(path_a, String("a1\na2\na3\n")))
    assert_true(write_file(path_b, String("b1\nb2\nb3\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    desktop._track_nav_position()
    desktop.open_file(path_b, _SCREEN)
    desktop._track_nav_position()
    # Two entries: A@0, B@0 — back lands on A.
    desktop.navigate_back(_SCREEN)
    assert_equal(desktop._nav_pos, 0)
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_a)
    # Hitting back again at the bottom is a no-op.
    desktop.navigate_back(_SCREEN)
    assert_equal(desktop._nav_pos, 0)
    # Forward returns to B.
    desktop.navigate_forward(_SCREEN)
    assert_equal(desktop._nav_pos, 1)
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_b)
    # Forward at the top is a no-op.
    desktop.navigate_forward(_SCREEN)
    assert_equal(desktop._nav_pos, 1)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_nav_history_branching_truncates_forward() raises:
    """After going back, a fresh navigation drops the forward portion
    of the stack — same model as edit-after-undo wiping redo."""
    var path = _temp_path(String("_nav_branch.txt"))
    var lines = String("")
    for _ in range(80):
        lines = lines + String("x\n")
    assert_true(write_file(path, lines))
    var desktop = Desktop()
    desktop.open_file(path, _SCREEN)
    desktop._track_nav_position()
    desktop.windows.windows[0].editor.move_to(30, 0, False, True)
    desktop._track_nav_position()
    desktop.windows.windows[0].editor.move_to(60, 0, False, True)
    desktop._track_nav_position()
    # Stack: 0, 30, 60 — go back to 30.
    assert_equal(len(desktop._nav_stack), 3)
    desktop.navigate_back(_SCREEN)
    assert_equal(desktop._nav_pos, 1)
    # New jump to 50: forward portion (entry at 60) gets dropped.
    desktop.windows.windows[0].editor.move_to(50, 0, False, True)
    desktop._track_nav_position()
    assert_equal(len(desktop._nav_stack), 3)
    assert_equal(desktop._nav_pos, 2)
    assert_equal(desktop._nav_stack[2].row, 50)
    # Forward is now a no-op since we're back at the top.
    desktop.navigate_forward(_SCREEN)
    assert_equal(desktop._nav_pos, 2)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_nav_history_back_via_dispatch_action() raises:
    """The Cmd+[ binding routes through ``dispatch_action`` like any
    other framework action — the same call should drive the back step."""
    var path_a = _temp_path(String("_nav_da.txt"))
    var path_b = _temp_path(String("_nav_db.txt"))
    assert_true(write_file(path_a, String("a\n")))
    assert_true(write_file(path_b, String("b\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    desktop._track_nav_position()
    desktop.open_file(path_b, _SCREEN)
    desktop._track_nav_position()
    var maybe = desktop.dispatch_action(EDITOR_NAV_BACK, _SCREEN)
    assert_false(Bool(maybe))   # framework consumed the action
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_a)
    var maybe2 = desktop.dispatch_action(EDITOR_NAV_FORWARD, _SCREEN)
    assert_false(Bool(maybe2))
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_b)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_cmd_a_selects_all_in_focused_editor() raises:
    """⌘A must reach the focused editor. ``Editor.handle_key`` has always
    recognized the chord, but the desktop's global hotkey gate swallowed
    ``(a, MOD_META)`` with a beep because only the ``Ctrl+A`` alias was
    registered — so select-all worked on Linux and did nothing on macOS."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    var index = desktop.windows.focused
    desktop.windows.windows[index].editor.paste_text(String("line one\nline two"))
    desktop.windows.windows[index].editor.move_to(0, 0, False)
    _ = desktop.handle_event(_key(UInt32(ord("a")), MOD_META), _SCREEN)
    var focused_index = desktop.windows.focused
    assert_true(desktop.windows.windows[focused_index].editor.has_selection())
    assert_equal(desktop.windows.windows[focused_index].editor.selections[0].anchor_row, 0)
    assert_equal(desktop.windows.windows[focused_index].editor.selections[0].anchor_col, 0)
    assert_equal(desktop.windows.windows[focused_index].editor.selections[0].row, 1)
    assert_equal(desktop.windows.windows[focused_index].editor.selections[0].col, 8)


def test_ctrl_a_still_selects_all_in_focused_editor() raises:
    """The Linux/Windows alias keeps working — it's the terminal
    frontend's only select-all chord."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    var index = desktop.windows.focused
    desktop.windows.windows[index].editor.paste_text(String("abc"))
    desktop.windows.windows[index].editor.move_to(0, 0, False)
    _ = desktop.handle_event(_key(UInt32(ord("a")), MOD_CTRL), _SCREEN)
    assert_true(desktop.windows.windows[desktop.windows.focused].editor.has_selection())


def test_select_all_action_selects_focused_editor() raises:
    """The Edit-menu / host-⌘A path: AppKit matches the key equivalent and
    calls ``dispatch_action`` directly, bypassing ``handle_event``."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    desktop.windows.windows[desktop.windows.focused].editor.paste_text(String("abc"))
    desktop.windows.windows[desktop.windows.focused].editor.move_to(0, 0, False)
    var left = desktop.dispatch_action(EDITOR_SELECT_ALL, _SCREEN)
    assert_false(Bool(left))   # framework consumed the action
    assert_true(desktop.windows.windows[desktop.windows.focused].editor.has_selection())


def test_select_all_action_routes_into_focused_modal_field() raises:
    """With a modal up, the select-all must land in *its* text field, not
    in the buffer behind the dialog. Same replay path as ⌘C / ⌘V — the
    action is keystroke-equivalent, so ``_action_replay_event`` re-injects
    the chord into the modal."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    desktop.windows.windows[desktop.windows.focused].editor.paste_text(String("abc"))
    desktop.windows.windows[desktop.windows.focused].editor.move_to(0, 0, False)
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    assert_true(desktop.prompt.active)
    desktop.prompt.input.set_text(String("needle"))
    _ = desktop.prompt.input.handle_key(_key(KEY_HOME))
    assert_false(desktop.prompt.input.has_selection())
    _ = desktop.dispatch_action(EDITOR_SELECT_ALL, _SCREEN)
    assert_true(desktop.prompt.input.has_selection())
    assert_equal(desktop.prompt.input.anchor, 0)
    assert_equal(desktop.prompt.input.cursor, 6)
    # The editor behind the dialog is untouched.
    assert_false(desktop.windows.windows[desktop.windows.focused].editor.has_selection())


def test_select_all_keystroke_reaches_modal_field() raises:
    """The terminal frontend's route: the modal stack in ``handle_event``
    consumes the chord in the focused field ahead of the hotkey lookup."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    _ = desktop.dispatch_action(EDITOR_FIND, _SCREEN)
    desktop.prompt.input.set_text(String("needle"))
    _ = desktop.prompt.input.handle_key(_key(KEY_HOME))
    _ = desktop.handle_event(_key(UInt32(ord("a")), MOD_META), _SCREEN)
    assert_true(desktop.prompt.input.has_selection())
    assert_equal(desktop.prompt.input.cursor, 6)


def test_select_all_is_documented_with_both_aliases() raises:
    """The shortcuts page folds ⌘A and Ctrl+A into one "Select all" row —
    the ``doc_only`` Ctrl alias shares the ⌘ binding's ``help`` string."""
    var desktop = Desktop()
    var text = desktop._hotkeys_help_text()
    assert_true(String("Cmd+A / Ctrl+A") in text)


def test_select_all_declines_to_reach_past_a_focused_pane() raises:
    """A focused tool pane owns the keyboard: ⌘A arriving from the host
    menu must not select the buffer in the window behind it."""
    var desktop = Desktop()
    desktop.new_file(_SCREEN)
    desktop.windows.windows[desktop.windows.focused].editor.paste_text(String("abc"))
    desktop.windows.windows[desktop.windows.focused].editor.move_to(0, 0, False)
    desktop.debug_pane.visible = True
    desktop.debug_pane.focused = True
    assert_false(desktop.select_all_in_focus())   # console line isn't up
    assert_false(desktop.windows.windows[desktop.windows.focused].editor.has_selection())
    # With the debugger console up, the pane's input field takes it.
    desktop.debug_pane.repl_enabled = True
    desktop.debug_pane.repl_input.set_text(String("expr"))
    _ = desktop.debug_pane.repl_input.handle_key(_key(KEY_HOME))
    assert_true(desktop.select_all_in_focus())
    assert_true(desktop.debug_pane.repl_input.has_selection())
    assert_equal(desktop.debug_pane.repl_input.cursor, 4)
    assert_false(desktop.windows.windows[desktop.windows.focused].editor.has_selection())


def test_nav_history_cmd_bracket_keys_fire_dispatch() raises:
    """The Cmd+[ event arrives as ``(0x5B, MOD_META)`` — brackets aren't
    letters so the parser doesn't collapse them to ESC, and Cmd is kept
    distinct from Ctrl. The hotkey table must turn those into nav
    actions."""
    var path_a = _temp_path(String("_nav_ka.txt"))
    var path_b = _temp_path(String("_nav_kb.txt"))
    assert_true(write_file(path_a, String("a\n")))
    assert_true(write_file(path_b, String("b\n")))
    var desktop = Desktop()
    desktop.open_file(path_a, _SCREEN)
    # ``handle_event`` runs the per-frame nav tracking via ``paint``
    # in the real loop; in this test we drive the recording manually
    # so the stack reflects the explicit opens.
    desktop._track_nav_position()
    desktop.open_file(path_b, _SCREEN)
    desktop._track_nav_position()
    var back_event = Event.key_event(UInt32(ord("[")), MOD_META)
    _ = desktop.handle_event(back_event, _SCREEN)
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_a)
    var forward_event = Event.key_event(UInt32(ord("]")), MOD_META)
    _ = desktop.handle_event(forward_event, _SCREEN)
    assert_equal(desktop.windows.windows[desktop.windows.focused].editor.file_path, path_b)
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_window_manager_close_focused() raises:
    var manager = WindowManager()
    manager.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("c"), Rect(0, 1, 20, 5), List[String]()))
    assert_equal(manager.focused, 2)
    assert_true(manager.close_focused())
    assert_equal(len(manager.windows), 2)
    assert_equal(manager.focused, 1)
    # Close the remaining two; once empty, focused becomes -1 and the call
    # is a no-op on subsequent invocations.
    assert_true(manager.close_focused())
    assert_true(manager.close_focused())
    assert_false(manager.close_focused())
    assert_equal(manager.focused, -1)


def test_window_manager_rotate_focus_cycles_in_stable_order() raises:
    """Cmd+` rotation walks the windows in insertion order and wraps
    past the end. Reverse rotation walks the same sequence backwards."""
    var manager = WindowManager()
    manager.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("c"), Rect(0, 1, 20, 5), List[String]()))
    manager.focus_by_index(0)
    manager.rotate_focus(True)
    assert_equal(manager.focused, 1)
    manager.rotate_focus(True)
    assert_equal(manager.focused, 2)
    # Wrap past the end.
    manager.rotate_focus(True)
    assert_equal(manager.focused, 0)
    # Reverse rotation wraps before the start.
    manager.rotate_focus(False)
    assert_equal(manager.focused, 2)
    manager.rotate_focus(False)
    assert_equal(manager.focused, 1)
    # Rotation also raises the new window to the top of z-order so a
    # subsequent click-through sees the same window the user is editing.
    assert_equal(manager.z_order[len(manager.z_order) - 1], 1)


def test_window_manager_rotate_focus_noop_when_fewer_than_two_windows() raises:
    """Rotation must do nothing when there's nothing to rotate to —
    no crash, no spurious focus change."""
    var manager0 = WindowManager()
    manager0.rotate_focus(True)  # zero windows: just don't crash
    assert_equal(manager0.focused, -1)
    var manager1 = WindowManager()
    manager1.add(Window(String("only"), Rect(0, 1, 20, 5), List[String]()))
    manager1.rotate_focus(True)
    assert_equal(manager1.focused, 0)
    manager1.rotate_focus(False)
    assert_equal(manager1.focused, 0)


def test_window_menu_items_show_ctrl_n_shortcut() raises:
    """The Window menu items (rebuilt every paint) carry the matching
    Ctrl+N shortcut for the first nine windows."""
    var desktop = Desktop()
    desktop.windows.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    desktop._rebuild_window_menu()
    desktop._refresh_shortcuts()
    var menu = desktop.menu_bar.menus[desktop._window_menu_index].copy()
    assert_equal(menu.items[0].label, String("a"))
    assert_equal(menu.items[0].shortcut, String("Ctrl+1"))
    assert_equal(menu.items[1].label, String("b"))
    assert_equal(menu.items[1].shortcut, String("Ctrl+2"))


def test_project_settings_on_save_seeds_state() raises:
    """Project Settings seeds the On-save section: the union(library,
    project_actions) display list parks selection on row 0, and an enabled
    project copy reads back as ticked."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var pa = List[OnSaveAction]()
    pa.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var ps = _ps_open(library^, pa^)
    assert_true(ps.active)
    assert_equal(ps.section, 0)
    assert_equal(len(ps._on_save_union()), 1)
    assert_equal(ps.selected_on_save_action, 0)
    assert_true(ps._on_save_is_enabled(ps._on_save_union()[0]))


def test_desktop_set_font_maps_default_label_to_empty() raises:
    """``set_font`` stores the built-in default as the empty string (the
    config file stays label-free) and bumps ``font_version`` on every
    change so the Swift host refetches."""
    var desktop = Desktop()
    assert_equal(desktop.font_label(), String("IBM VGA (built-in)"))
    var v0 = desktop.font_version
    desktop.set_font(String("Menlo"))
    assert_equal(desktop.config.font, String("Menlo"))
    assert_equal(desktop.font_label(), String("Menlo"))
    assert_equal(desktop.font_version, v0 + 1)
    desktop.set_font(String("IBM VGA (built-in)"))
    assert_equal(desktop.config.font, String(""))
    assert_equal(desktop.font_version, v0 + 2)


def test_desktop_set_font_maps_chicago_label() raises:
    """The Chicago built-in row stores ``Chicago``, which the Swift host
    draws with Silom, and reads back as its label."""
    var desktop = Desktop()
    desktop.set_font(String("Chicago (built-in)"))
    assert_equal(desktop.config.font, String("Chicago"))
    assert_equal(desktop.font_label(), String("Chicago (built-in)"))


def test_desktop_set_font_size_clamps_and_bumps_version() raises:
    """``set_font_size`` clamps explicit sizes into the sane range, keeps
    0 as "the font's default", and bumps ``font_version`` only on real
    changes so the Swift host refetches exactly when needed."""
    var desktop = Desktop()
    assert_equal(desktop.config.font_size, 0)
    var v0 = desktop.font_version
    desktop.set_font_size(20)
    assert_equal(desktop.config.font_size, 20)
    assert_equal(desktop.font_version, v0 + 1)
    # No-op on the same value.
    desktop.set_font_size(20)
    assert_equal(desktop.font_version, v0 + 1)
    # Clamped at both ends.
    desktop.set_font_size(1)
    assert_equal(desktop.config.font_size, MIN_FONT_SIZE)
    desktop.set_font_size(1000)
    assert_equal(desktop.config.font_size, MAX_FONT_SIZE)
    # 0 restores "default" untouched by the clamp.
    desktop.set_font_size(0)
    assert_equal(desktop.config.font_size, 0)


def test_desktop_routes_alt_tap_to_focused_editor() raises:
    # The native frontend reports bare Alt transitions through
    # tk_desktop_mod_key → Desktop.handle_event(EVENT_MOD_KEY) → the
    # focused editor's handle_mod_key. This guards that routing so the
    # native plumbing can't silently stop reaching the editor.
    from turbokod.events import MOD_KEY_ALT
    var path = _temp_path(String("_dalttap.txt"))
    assert_true(write_file(path, String("alpha\nbeta\ngamma\n")))
    var desktop = Desktop()
    desktop.windows.add(Window.from_file(String("dalttap.txt"), Rect(0, 1, 40, 12), path))
    # Multi-line selection in the focused editor.
    desktop.windows.windows[0].editor.move_to(0, 1, False)
    desktop.windows.windows[0].editor.move_to(2, 1, True)
    assert_true(desktop.windows.windows[0].editor.has_selection())
    # Alt-tap (press + release) routed through the Desktop event entry.
    _ = desktop.handle_event(Event.mod_key_event(MOD_KEY_ALT, True), _SCREEN)
    _ = desktop.handle_event(Event.mod_key_event(MOD_KEY_ALT, False), _SCREEN)
    assert_equal(desktop.windows.windows[0].editor.caret_count(), 3)
    assert_false(desktop.windows.windows[0].editor.has_selection())
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_window_manager_fit_into_keeps_maximized_pinned() raises:
    var manager = WindowManager()
    var window = Window(String("M"), Rect(0, 1, 100, 25), List[String]())
    window.is_maximized = True
    manager.add(window^)
    var smaller = Rect(0, 1, 60, 20)
    manager.fit_into(smaller)
    assert_true(manager.windows[0].rect == smaller)


def test_window_manager_fit_into_scales_side_by_side_on_grow() raises:
    """Two windows tiled side by side covering the workspace must still
    cover it after the terminal grows, with their shared edge staying
    seamless and the width ratio between them preserved."""
    var manager = WindowManager()
    # Workspace is 100x24 (y in [1, 25)); two windows split it 40/60.
    manager.add(Window(String("L"), Rect(0, 1, 40, 25), List[String]()))
    manager.add(Window(String("R"), Rect(40, 1, 100, 25), List[String]()))
    # First call baselines at the original workspace without scaling.
    manager.fit_into(Rect(0, 1, 100, 25))
    # Grow the terminal: width 100 → 200, height stays at 24.
    manager.fit_into(Rect(0, 1, 200, 25))
    # Left edge of L pinned to workspace left edge.
    assert_equal(manager.windows[0].rect.a.x, 0)
    # Right edge of R pinned to workspace right edge — full coverage.
    assert_equal(manager.windows[1].rect.b.x, 200)
    # The seam is seamless: L.b.x == R.a.x.
    assert_equal(manager.windows[0].rect.b.x, manager.windows[1].rect.a.x)
    # Width ratio preserved at 40:60 → 80:120 in a 200-wide workspace.
    assert_equal(manager.windows[0].rect.width(), 80)
    assert_equal(manager.windows[1].rect.width(), 120)
    # y-axis untouched because workspace height didn't change.
    assert_equal(manager.windows[0].rect.a.y, 1)
    assert_equal(manager.windows[0].rect.b.y, 25)


def test_window_manager_fit_into_scales_side_by_side_on_shrink() raises:
    """Same as the grow test, but the terminal shrinks. The shared seam
    and the full-coverage invariant must still hold."""
    var manager = WindowManager()
    manager.add(Window(String("L"), Rect(0, 1, 40, 25), List[String]()))
    manager.add(Window(String("R"), Rect(40, 1, 100, 25), List[String]()))
    manager.fit_into(Rect(0, 1, 100, 25))
    # Shrink: width 100 → 50.
    manager.fit_into(Rect(0, 1, 50, 25))
    assert_equal(manager.windows[0].rect.a.x, 0)
    assert_equal(manager.windows[1].rect.b.x, 50)
    assert_equal(manager.windows[0].rect.b.x, manager.windows[1].rect.a.x)
    # 40:60 of 50 → 20:30.
    assert_equal(manager.windows[0].rect.width(), 20)
    assert_equal(manager.windows[1].rect.width(), 30)


def test_window_manager_fit_into_scales_stacked_on_resize() raises:
    """Same proportional behavior on the y-axis: two windows stacked
    vertically and covering the workspace stay covering it."""
    var manager = WindowManager()
    # Workspace 80x20 (y in [1, 21)); split top 8 rows, bottom 12 rows.
    manager.add(Window(String("T"), Rect(0, 1, 80, 9), List[String]()))
    manager.add(Window(String("B"), Rect(0, 9, 80, 21), List[String]()))
    manager.fit_into(Rect(0, 1, 80, 21))
    # Grow height: 20 → 40 rows (y in [1, 41)).
    manager.fit_into(Rect(0, 1, 80, 41))
    assert_equal(manager.windows[0].rect.a.y, 1)
    assert_equal(manager.windows[1].rect.b.y, 41)
    assert_equal(manager.windows[0].rect.b.y, manager.windows[1].rect.a.y)
    # 8:12 of 40 → 16:24.
    assert_equal(manager.windows[0].rect.height(), 16)
    assert_equal(manager.windows[1].rect.height(), 24)


def test_window_manager_fit_into_proportional_2x2_grid() raises:
    """A 2x2 tile fully covering the workspace stays fully covering it
    after a resize; all four interior seams stay aligned."""
    var manager = WindowManager()
    # Workspace 100x20 (y in [1, 21)); split 50/50 horizontally and
    # 8/12 vertically.
    manager.add(Window(String("TL"), Rect(0, 1, 50, 9), List[String]()))
    manager.add(Window(String("TR"), Rect(50, 1, 100, 9), List[String]()))
    manager.add(Window(String("BL"), Rect(0, 9, 50, 21), List[String]()))
    manager.add(Window(String("BR"), Rect(50, 9, 100, 21), List[String]()))
    manager.fit_into(Rect(0, 1, 100, 21))
    # Grow both axes: 100x20 → 200x40 (y in [1, 41)).
    manager.fit_into(Rect(0, 1, 200, 41))
    # Outer edges cover the new workspace exactly.
    assert_equal(manager.windows[0].rect.a.x, 0)
    assert_equal(manager.windows[0].rect.a.y, 1)
    assert_equal(manager.windows[3].rect.b.x, 200)
    assert_equal(manager.windows[3].rect.b.y, 41)
    # Horizontal seam: TL.b.x == TR.a.x == BL.b.x == BR.a.x.
    assert_equal(manager.windows[0].rect.b.x, manager.windows[1].rect.a.x)
    assert_equal(manager.windows[2].rect.b.x, manager.windows[3].rect.a.x)
    assert_equal(manager.windows[0].rect.b.x, manager.windows[2].rect.b.x)
    # Vertical seam: TL.b.y == BL.a.y == TR.b.y == BR.a.y.
    assert_equal(manager.windows[0].rect.b.y, manager.windows[2].rect.a.y)
    assert_equal(manager.windows[1].rect.b.y, manager.windows[3].rect.a.y)
    assert_equal(manager.windows[0].rect.b.y, manager.windows[1].rect.b.y)


def test_window_manager_note_workspace_suppresses_next_scale() raises:
    """``note_workspace`` rebases the snapshot without touching rects,
    so a workspace change reported via ``note_workspace`` followed by a
    matching ``fit_into`` doesn't trigger proportional scaling — this is
    what session restore relies on after manually assigning rects."""
    var manager = WindowManager()
    manager.add(Window(String("A"), Rect(10, 5, 30, 15), List[String]()))
    # First fit baselines at workspace 80x24.
    manager.fit_into(Rect(0, 1, 80, 25))
    var before = manager.windows[0].rect
    # Restore handler "reapplied" rects to fit a larger workspace, then
    # told the manager about the new workspace.
    manager.note_workspace(Rect(0, 1, 160, 50))
    # Next paint sees the same workspace as the baseline → no scaling.
    manager.fit_into(Rect(0, 1, 160, 50))
    assert_true(manager.windows[0].rect == before)


def test_window_manager_fit_into_round_trip_is_lossless() raises:
    """Two windows split 50/50 covering the workspace must come back to
    exactly 50/50 after a shrink-then-grow round trip. The naive
    "scale the current rect every time" approach accumulates integer
    rounding error and ends up with asymmetric widths; this test pins
    the per-window-baseline path that avoids that drift."""
    var manager = WindowManager()
    # Workspace 101 wide so the half-point doesn't divide evenly —
    # rounding-error accumulation is most visible at odd widths.
    manager.add(Window(String("L"), Rect(0, 1, 50, 25), List[String]()))
    manager.add(Window(String("R"), Rect(50, 1, 101, 25), List[String]()))
    manager.fit_into(Rect(0, 1, 101, 25))
    # Shrink to about half the width.
    manager.fit_into(Rect(0, 1, 50, 25))
    # Grow back to the original.
    manager.fit_into(Rect(0, 1, 101, 25))
    assert_equal(manager.windows[0].rect.a.x, 0)
    assert_equal(manager.windows[0].rect.b.x, 50)
    assert_equal(manager.windows[1].rect.a.x, 50)
    assert_equal(manager.windows[1].rect.b.x, 101)


def test_window_manager_fit_into_user_drag_rebases_baseline() raises:
    """A user edge-drag captured between paints must rebase the
    baseline. Without that, resizing the terminal after the drag would
    scale from the stale pre-drag baseline, undoing the drag."""
    var manager = WindowManager()
    manager.add(Window(String("L"), Rect(0, 1, 50, 25), List[String]()))
    manager.add(Window(String("R"), Rect(50, 1, 100, 25), List[String]()))
    manager.fit_into(Rect(0, 1, 100, 25))
    # Simulate a user drag of L's right edge: rect mutates between
    # paints with the workspace unchanged.
    manager.windows[0].rect = Rect(0, 1, 60, 25)
    # Next paint with the same workspace — manager observes the user
    # change and rebases the baseline.
    manager.fit_into(Rect(0, 1, 100, 25))
    # Now resize the terminal: scaling must come from the rebased
    # baseline (60 wide of 100) not from the original (50 wide of 100).
    manager.fit_into(Rect(0, 1, 200, 25))
    # 60 of 100 → 120 of 200 for the left edge of R / right edge of L.
    assert_equal(manager.windows[0].rect.b.x, 120)


def test_window_manager_fit_into_scales_restore_rect_for_maximized() raises:
    """A maximized window's ``_restore_rect`` is scaled along with the
    workspace so un-maximizing after a terminal resize lands at the
    proportionally-correct place rather than reverting to the
    pre-resize coordinates."""
    var manager = WindowManager()
    var window = Window(String("M"), Rect(0, 1, 100, 25), List[String]())
    window._restore_rect = Rect(10, 5, 50, 15)
    window.is_maximized = True
    manager.add(window^)
    manager.fit_into(Rect(0, 1, 100, 25))
    # Double both axes: width 100→200, height 24→48.
    manager.fit_into(Rect(0, 1, 200, 49))
    # Rect pinned to the new workspace.
    assert_true(manager.windows[0].rect == Rect(0, 1, 200, 49))
    # _restore_rect scaled proportionally: x doubled, y doubled (from
    # the y origin at 1): a.y = 1 + (5-1)*48/24 = 1 + 8 = 9; b.y = 1 +
    # (15-1)*48/24 = 1 + 28 = 29.
    assert_equal(manager.windows[0]._restore_rect.a.x, 20)
    assert_equal(manager.windows[0]._restore_rect.b.x, 100)
    assert_equal(manager.windows[0]._restore_rect.a.y, 9)
    assert_equal(manager.windows[0]._restore_rect.b.y, 29)


def test_window_manager_title_hover_arms_for_editor_with_path() raises:
    """Bare hover over the title bar of a file-backed editor window
    arms the full-path reveal; hovering elsewhere clears it. A
    left-click anywhere also drops the tracker so the title reverts
    to its short name."""
    var manager = WindowManager()
    var window = Window.editor_window(
        String("hello.mojo"), Rect(2, 2, 30, 12), String("body"),
    )
    window.editor.file_path = String("/tmp/proj/hello.mojo")
    manager.add(window^)
    # Hover on the title row (y == rect.a.y == 2), at a column that
    # isn't the close button or the maximize/number indicator.
    var hover = Event.mouse_event(
        Point(15, 2), MOUSE_BUTTON_NONE, pressed=True, motion=True,
    )
    _ = manager.handle_mouse(hover, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, 0)
    # Hover off the title row — body cell at y=5 — clears it.
    var off = Event.mouse_event(
        Point(15, 5), MOUSE_BUTTON_NONE, pressed=True, motion=True,
    )
    _ = manager.handle_mouse(off, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, -1)
    # Re-arm, then a left-click clears it.
    _ = manager.handle_mouse(hover, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, 0)
    var click = Event.mouse_event(
        Point(15, 2), MOUSE_BUTTON_LEFT, pressed=True, motion=False,
    )
    _ = manager.handle_mouse(click, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, -1)


def test_window_manager_title_hover_skips_unbacked_buffers() raises:
    """Untitled / file-less editor windows must not arm the reveal —
    a centered ``Untitled`` title with no path has nothing useful to
    show."""
    var manager = WindowManager()
    var window = Window.editor_window(
        String("Untitled"), Rect(2, 2, 30, 12), String(""),
    )
    # editor.file_path is empty by default for editor_window().
    manager.add(window^)
    var hover = Event.mouse_event(
        Point(15, 2), MOUSE_BUTTON_NONE, pressed=True, motion=True,
    )
    _ = manager.handle_mouse(hover, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, -1)


def test_window_manager_title_hover_reveals_full_path_in_titlebar() raises:
    """While the title label is hovered, ``paint`` swaps the short
    filename for the editor's full path; un-hovered it shows the short
    name only."""
    var manager = WindowManager()
    # Wide enough that the full path fits between the close button and
    # the right-corner indicator once centered.
    var window = Window.editor_window(
        String("hello.mojo"), Rect(2, 2, 52, 12), String("body"),
    )
    window.editor.file_path = String("/tmp/proj/hello.mojo")
    manager.add(window^)
    # No hover: short name on the title row, full path absent.
    var canvas = Canvas(60, 14)
    manager.paint(canvas)
    var row = _canvas_row(canvas, 2, 2, 52)
    assert_true(String("hello.mojo") in row)
    assert_true(String("/tmp/proj/hello.mojo") not in row)
    # Hover the title label, repaint: the full path is now revealed.
    var hover = Event.mouse_event(
        Point(25, 2), MOUSE_BUTTON_NONE, pressed=True, motion=True,
    )
    _ = manager.handle_mouse(hover, Rect(0, 1, 80, 25))
    assert_equal(manager._title_hover_index, 0)
    var c2 = Canvas(60, 14)
    manager.paint(c2)
    var row2 = _canvas_row(c2, 2, 2, 52)
    assert_true(String("/tmp/proj/hello.mojo") in row2)


def test_window_v_scrollbar_hit_arrows_and_thumb() raises:
    var lines = String("")
    for number in range(50):
        lines = lines + String("line ") + String(number) + String("\n")
    var window = Window.editor_window(String("ed"), Rect(0, 0, 30, 10), lines)
    # Geometry: width 30, height 10. Scroll bar is at x = 29.
    # Up arrow at y=1 (border row a.y is 0, so a.y+1=1).
    var hit_up = window.v_scrollbar_hit(Point(29, 1))
    assert_equal(hit_up[0], 1)
    var hit_down = window.v_scrollbar_hit(Point(29, 8))
    assert_equal(hit_down[0], 5)
    # Scroll to the top — thumb sits at the top of the track.
    window.editor.scroll_y = 0
    var hit_thumb_top = window.v_scrollbar_hit(Point(29, 2))
    assert_equal(hit_thumb_top[0], 3)
    # Anything off the v-scrollbar column returns 0.
    var miss = window.v_scrollbar_hit(Point(15, 4))
    assert_equal(miss[0], 0)


def test_window_v_scroll_by_clamps() raises:
    var lines = String("")
    for number in range(50):
        lines = lines + String("L") + String(number) + String("\n")
    var window = Window.editor_window(String("ed"), Rect(0, 0, 30, 10), lines)
    window.editor.scroll_y = 5
    window.v_scroll_by(-1)
    assert_equal(window.editor.scroll_y, 4)
    window.v_scroll_by(100)
    # Buffer = 50 lines + trailing empty = 51; view height = 8; max = 43.
    var view_h = 10 - 2
    var max_y = window.editor.buffer.line_count() - view_h
    assert_equal(window.editor.scroll_y, max_y)
    window.v_scroll_by(-1000)
    assert_equal(window.editor.scroll_y, 0)


def test_window_v_scrollbar_track_click_centers_target() raises:
    """A click in the page area of the v-scrollbar jumps to the
    proportional buffer row and centers it in the view, instead of
    scrolling by one page. With 51 buffer rows in an 8-row view and a
    6-cell track, a click at track row 3 corresponds to row 25 in the
    file; centering puts ``scroll_y`` at ``25 - 8/2 = 21``."""
    var lines = String("")
    for number in range(50):
        lines = lines + String("L") + String(number) + String("\n")
    var window = Window.editor_window(String("ed"), Rect(0, 0, 30, 10), lines)
    # Click below the thumb (part 4): track row 3 of 6.
    var hit = window.v_scrollbar_hit(Point(29, 5))
    assert_equal(hit[0], 4)
    assert_equal(hit[1], 3)
    window.v_scroll_to_track_pos(hit[1])
    assert_equal(window.editor.scroll_y, 21)
    # Click at the very top of the track jumps to row 0 — already at the
    # file's start, so centering can't go negative; ``scroll_y`` clamps
    # to 0.
    window.editor.scroll_y = 30
    window.v_scroll_to_track_pos(0)
    assert_equal(window.editor.scroll_y, 0)
    # Click at the bottom of the track centers a row near the end of the
    # file. Track row 5 of 6 maps to row ``5*51/6 = 42``; centered that
    # leaves ``scroll_y = 42 - 4 = 38``, which is below ``max_scroll``
    # (43) — so the user lands with line 42 in the middle of the view
    # rather than glued to the bottom of the file.
    window.v_scroll_to_track_pos(5)
    assert_equal(window.editor.scroll_y, 38)


def test_window_v_scroll_drag_to_end() raises:
    var lines = String("")
    for number in range(50):
        lines = lines + String("L") + String(number) + String("\n")
    var window = Window.editor_window(String("ed"), Rect(0, 0, 30, 10), lines)
    # Drag the thumb to the very bottom of the track.
    window.v_drag_thumb_to(8, 0)
    var view_h = 10 - 2
    var max_y = window.editor.buffer.line_count() - view_h
    assert_equal(window.editor.scroll_y, max_y)
    # Drag to the top.
    window.v_drag_thumb_to(2, 0)
    assert_equal(window.editor.scroll_y, 0)


# --- Phase-2 LSP plumbing tests --------------------------------------------


def test_desktop_esc_dismisses_completion_popup() raises:
    """ESC routed through the Desktop must close the focused editor's
    completion popup before any other ESC-bound action (menu close /
    multi-caret clear / esc-prefix arm). Without this the popup would
    persist until the user typed past the anchor."""
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar\n"),
    ))
    desktop.windows.windows[0].editor.move_to(0, 3, False)
    desktop.windows.windows[0].editor.set_completions(
        _popup_items_one(), 0, 0,
    )
    assert_true(desktop.windows.windows[0].editor.completion_popup_visible)
    _ = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)
    assert_false(desktop.windows.windows[0].editor.completion_popup_visible)
    # ESC must not have also armed the menu-mnemonic prefix when it was
    # consumed by the popup-close path.
    assert_false(desktop._esc_armed)


def test_desktop_left_click_outside_popup_dismisses_it() raises:
    """A left-click anywhere outside the popup's screen rect dismisses
    it. The click still proceeds to its normal target — the popup is
    just a transient overlay."""
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar\n"),
    ))
    desktop.windows.windows[0].editor.move_to(0, 3, False)
    desktop.windows.windows[0].editor.set_completions(
        _popup_items_one(), 0, 0,
    )
    assert_true(desktop.windows.windows[0].editor.completion_popup_visible)
    # Click somewhere clearly outside the popup (far-right column of
    # the editor's text area; popup is anchored at column 0).
    _ = desktop.handle_event(
        Event.mouse_event(
            Point(35, 10), MOUSE_BUTTON_LEFT, True, False,
        ),
        _SCREEN,
    )
    assert_false(desktop.windows.windows[0].editor.completion_popup_visible)


def test_desktop_left_click_inside_popup_keeps_it_open() raises:
    """A left-click that lands *inside* the popup rect must not dismiss
    it — that lane is reserved for future item-click acceptance."""
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("foo bar\n"),
    ))
    desktop.windows.windows[0].editor.move_to(0, 3, False)
    desktop.windows.windows[0].editor.set_completions(
        _popup_items_one(), 0, 0,
    )
    var interior = desktop.windows.windows[0].interior()
    var maybe_rect = desktop.windows.windows[0] \
        .editor.completion_popup_screen_rect(interior)
    assert_true(Bool(maybe_rect))
    var popup_rect = maybe_rect.value()
    # Click the popup's top-left interior cell.
    _ = desktop.handle_event(
        Event.mouse_event(
            Point(popup_rect.a.x, popup_rect.a.y), MOUSE_BUTTON_LEFT, True, False,
        ),
        _SCREEN,
    )
    assert_true(desktop.windows.windows[0].editor.completion_popup_visible)


def test_project_targets_load_parses_fields() raises:
    """A minimal config with one run-only and one run+debug target
    must round-trip through the loader with all fields populated."""
    var root = _temp_path(String("_targets"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var dir = join_path(root, String(".turbokod"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var path = join_path(dir, String("targets.json"))
    var body = String(
        "{\n"
        + "  \"active\": \"main\",\n"
        + "  \"targets\": [\n"
        + "    {\"name\": \"tests\","
        + " \"program\": \"pixi\", \"args\": [\"run\", \"test\"]},\n"
        + "    {\"name\": \"main\","
        + " \"program\": \"app.py\", \"args\": [\"--verbose\"],"
        + " \"cwd\": \"sub\", \"env\": [\"DEBUG=1\", \"PORT=8000\"],"
        + " \"language\": \"python\"}\n"
        + "  ]\n"
        + "}\n"
    )
    assert_true(write_file(path, body))
    var loaded = load_project_targets(root)
    assert_equal(len(loaded.targets), 2)
    # ``active`` resolved by name to index 1, not the file's order.
    assert_equal(loaded.active, 1)
    assert_equal(loaded.targets[0].name, String("tests"))
    assert_equal(loaded.targets[0].program, String("pixi"))
    assert_equal(len(loaded.targets[0].args), 2)
    assert_equal(loaded.targets[0].args[0], String("run"))
    assert_equal(loaded.targets[0].args[1], String("test"))
    assert_equal(loaded.targets[0].debug_language, String(""))
    assert_equal(len(loaded.targets[0].env), 0)
    assert_equal(loaded.targets[1].name, String("main"))
    assert_equal(len(loaded.targets[1].env), 2)
    assert_equal(loaded.targets[1].env[0], String("DEBUG=1"))
    assert_equal(loaded.targets[1].env[1], String("PORT=8000"))
    assert_equal(loaded.targets[1].program, String("app.py"))
    assert_equal(loaded.targets[1].cwd, String("sub"))
    assert_equal(loaded.targets[1].debug_language, String("python"))
    assert_equal(len(loaded.targets[1].args), 1)
    assert_equal(loaded.targets[1].args[0], String("--verbose"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_project_targets_env_field_split_join() raises:
    """The dialog's semicolon-separated environment line: entries are
    trimmed, empties dropped, values keep their spaces and ``=``; the
    join is the canonical ``A=1; B=2`` spelling; and the key/value
    split (for the DAP ``env`` object) cuts at the first ``=``."""
    var env = split_env_field(String("  DEBUG=1 ;PORT=8000; ;X=a=b c;;"))
    assert_equal(len(env), 3)
    assert_equal(env[0], String("DEBUG=1"))
    assert_equal(env[1], String("PORT=8000"))
    assert_equal(env[2], String("X=a=b c"))
    assert_equal(join_env_field(env), String("DEBUG=1; PORT=8000; X=a=b c"))
    assert_equal(len(split_env_field(String(""))), 0)
    assert_equal(len(split_env_field(String(" ; "))), 0)
    var pair = split_env_entry(String("X=a=b c"))
    assert_equal(pair[0], String("X"))
    assert_equal(pair[1], String("a=b c"))
    var bare = split_env_entry(String("FLAG"))
    assert_equal(bare[0], String("FLAG"))
    assert_equal(bare[1], String(""))


def test_project_targets_env_roundtrips_through_disk() raises:
    """``write_all_targets`` persists ``env`` and the loader reads it
    back; a target without env writes no ``env`` key at all."""
    var root = _temp_path(String("_targets_env"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("plain")
    t1.program = String("echo")
    src.targets.append(t1^)
    var t2 = RunTarget()
    t2.name = String("with-env")
    t2.program = String("echo")
    t2.env.append(String("DEBUG=1"))
    t2.env.append(String("MSG=hello world"))
    src.targets.append(t2^)
    src.active = 1
    assert_true(write_all_targets(root, src))
    var loaded = load_project_targets(root)
    assert_equal(len(loaded.targets), 2)
    assert_equal(len(loaded.targets[0].env), 0)
    assert_equal(len(loaded.targets[1].env), 2)
    assert_equal(loaded.targets[1].env[0], String("DEBUG=1"))
    assert_equal(loaded.targets[1].env[1], String("MSG=hello world"))
    var dir = join_path(root, String(".turbokod"))
    var path = join_path(dir, String("targets.json"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_project_targets_save_roundtrips_active() raises:
    """``save_active_target`` must rewrite the ``active`` pointer
    so the next ``load_project_targets`` returns the new selection."""
    var root = _temp_path(String("_targets_save"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var dir = join_path(root, String(".turbokod"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var path = join_path(dir, String("targets.json"))
    var body = String(
        "{\n"
        + "  \"active\": \"a\",\n"
        + "  \"targets\": [\n"
        + "    {\"name\": \"a\", \"run\": \"echo a\"},\n"
        + "    {\"name\": \"b\", \"run\": \"echo b\"}\n"
        + "  ]\n"
        + "}\n"
    )
    assert_true(write_file(path, body))
    var t = load_project_targets(root)
    assert_equal(t.active, 0)
    assert_true(t.set_active_by_name(String("b")))
    assert_true(save_active_target(root, t))
    var t2 = load_project_targets(root)
    assert_equal(t2.active, 1)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_project_targets_resolve_paths() raises:
    """``resolved_cwd`` anchors relative cwds on the project root.
    ``resolved_program`` mirrors shell semantics: a bare name (no
    slash) is left alone for ``$PATH`` resolution, anything with a
    slash is anchored on the resolved cwd, and absolute paths pass
    through unchanged."""
    var root = String("/proj")
    assert_equal(resolved_cwd(root, String("")), root)
    assert_equal(resolved_cwd(root, String("sub/dir")), String("/proj/sub/dir"))
    assert_equal(resolved_cwd(root, String("/abs")), String("/abs"))
    # Bare name → PATH lookup, untouched.
    assert_equal(
        resolved_program(root, String(""), String("python")),
        String("python"),
    )
    assert_equal(
        resolved_program(root, String("build"), String("make")),
        String("make"),
    )
    # Slash in name → anchored on resolved cwd.
    assert_equal(
        resolved_program(root, String(""), String("bin/app")),
        String("/proj/bin/app"),
    )
    assert_equal(
        resolved_program(root, String("build"), String("./app")),
        String("/proj/build/./app"),
    )
    # Absolute program ignores cwd entirely.
    assert_equal(
        resolved_program(root, String("build"), String("/usr/bin/x")),
        String("/usr/bin/x"),
    )


def test_project_on_save_round_trip() raises:
    """``write_project_on_save`` then ``load_project_on_save`` round-trips
    the enabled set through ``<project>/.turbokod/on_save.json``."""
    var root = _temp_path(String("_psroot"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var args = List[String]()
    args.append(String("--quiet"))
    var actions = List[OnSaveAction]()
    actions.append(OnSaveAction(
        String("python"), String("/usr/bin/black"), args^, String(""),
    ))
    assert_true(write_project_on_save(root, actions))
    var loaded = load_project_on_save(root)
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0].language_id, String("python"))
    assert_equal(loaded[0].program, String("/usr/bin/black"))
    assert_equal(len(loaded[0].args), 1)
    assert_equal(loaded[0].args[0], String("--quiet"))


def test_project_settings_on_save_enable_disable() raises:
    """Ticking a library row copies it into ``project_actions`` (enable);
    unticking removes the matching copy (disable). Both raise dirty."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var ps = _ps_open(library^, List[OnSaveAction]())
    assert_equal(len(ps.project_actions), 0)
    ps._on_save_toggle(0)
    assert_equal(len(ps.project_actions), 1)
    assert_true(ps._on_save_is_enabled(ps._on_save_union()[0]))
    assert_true(ps.on_save_dirty)
    ps._on_save_toggle(0)
    assert_equal(len(ps.project_actions), 0)


def test_project_settings_grammars_add_remove() raises:
    """Project Settings Grammars section: add a mapping, type an extension,
    then remove it — each step raises ``grammars_dirty``."""
    var ps = ProjectSettings()
    ps.open(
        _temp_path(String("_ps_unit")), ProjectTargets(),
        List[GrammarOverride](), List[OnSaveAction](), List[OnSaveAction](),
    )
    ps.ui_set(String("section"), String("2"))  # Grammars
    ps.ui_act(String("grammar_add"))
    assert_equal(len(ps.grammars), 1)
    assert_true(ps.grammars_dirty)
    ps.ui_set(String("grammar_extension"), String("html"))
    assert_equal(ps.grammars[0].ext, String("html"))
    assert_equal(len(ps.grammar_install_queue), 0)   # not on a keystroke
    ps.ui_set(String("grammar_language"), String("1"))
    assert_true(len(ps.grammars[0].language_id.as_bytes()) > 0)
    assert_equal(len(ps.grammar_install_queue), 1)
    ps.ui_act(String("grammar_remove"))
    assert_equal(len(ps.grammars), 0)


def test_project_settings_paint_smoke() raises:
    """Paint each Project Settings tab through the grid projector, on a
    roomy screen and a cramped one — exercises the layout math the
    logic-only tests skip. A crash or out-of-bounds write fails the test."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("tests")
    t1.program = String("pytest")
    src.targets.append(t1^)
    src.active = 0
    var grammars = List[GrammarOverride]()
    grammars.append(GrammarOverride(String("html"), String("django-html")))
    var ps = ProjectSettings()
    ps.open(
        _temp_path(String("_ps_unit")), src^, grammars^, library^,
        List[OnSaveAction](),
    )
    for size in [(100, 40), (60, 16)]:
        var screen = Rect(0, 0, size[0], size[1])
        var grid = GridForm()
        for sec in range(3):
            ps.section = sec
            var canvas = Canvas(size[0], size[1])
            canvas.clear(default_attr())
            grid.paint(ps.ui(), canvas, screen)


def test_session_round_trip() raises:
    """A persisted session should decode to the same fields it was
    encoded from. Covers the full ``encode_session`` → ``parse_json``
    → ``load_session`` path against a temp project root so the test
    doesn't touch the repo's own per-user session file."""
    var root = _temp_path(String("_session_test_round_trip"))
    # Clean up any prior run so a stale ``.turbokod/`` doesn't shadow
    # the empty-state assertion below.
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var session = Session()
    var w0 = SessionWindow()
    w0.path = String("src/turbokod/desktop.mojo")
    w0.window.rect = Rect(5, 3, 75, 28)
    w0.window.maximized = False
    w0.window.restore_rect = Rect(5, 3, 75, 28)
    w0.window.cursor_row = 42
    w0.window.cursor_col = 7
    w0.window.scroll_x = 0
    w0.window.scroll_y = 30
    w0.window.last_focus_ms = 1_700_000_000_123
    session.windows.append(w0^)
    var w1 = SessionWindow()
    w1.path = String("/abs/somewhere/else.txt")
    w1.window.rect = Rect(0, 0, 40, 20)
    w1.window.maximized = True
    w1.window.restore_rect = Rect(10, 4, 60, 22)
    w1.window.cursor_row = 0
    w1.window.cursor_col = 12
    w1.window.scroll_x = 5
    w1.window.scroll_y = 0
    session.windows.append(w1^)
    session.z_order.append(1)
    session.z_order.append(0)
    session.focused = 0
    assert_true(save_session(root, session))
    var loaded = load_session(root)
    assert_equal(len(loaded.windows), 2)
    assert_equal(loaded.windows[0].path, String("src/turbokod/desktop.mojo"))
    assert_equal(loaded.windows[0].window.rect.a.x, 5)
    assert_equal(loaded.windows[0].window.rect.b.y, 28)
    assert_equal(loaded.windows[0].window.cursor_row, 42)
    assert_equal(loaded.windows[0].window.scroll_y, 30)
    assert_equal(loaded.windows[0].window.last_focus_ms, 1_700_000_000_123)
    # A window that never carried a timestamp loads as 0 (epoch).
    assert_equal(loaded.windows[1].window.last_focus_ms, 0)
    assert_false(loaded.windows[0].window.maximized)
    assert_true(loaded.windows[1].window.maximized)
    assert_equal(loaded.windows[1].window.restore_rect.a.x, 10)
    assert_equal(loaded.windows[1].path, String("/abs/somewhere/else.txt"))
    assert_equal(len(loaded.z_order), 2)
    assert_equal(loaded.z_order[0], 1)
    assert_equal(loaded.z_order[1], 0)
    assert_equal(loaded.focused, 0)
    # Cleanup so re-running the test starts from a clean state.
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_session_per_user_path() raises:
    """The on-disk session file lives under ``per_user/<USER>/`` next
    to breakpoints.json / view_states.json — keeps each developer's
    open-window set separate, so an accidental ``git add .turbokod``
    doesn't restore a teammate's layout on this checkout."""
    var root = _temp_path(String("_session_per_user_test"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    # A predictable directory name; ``setenv`` copies, unlike ``putenv``.
    var old_user = getenv_value(String("USER"))
    _ = setenv_value(String("USER"), String("carol_test"))
    var session = Session()
    var w = SessionWindow()
    w.path = String("main.py")
    w.window.rect = Rect(0, 1, 40, 20)
    w.window.restore_rect = Rect(0, 1, 40, 20)
    session.windows.append(w^)
    session.focused = 0
    assert_true(save_session(root, session))
    var expected = root + String(
        "/.turbokod/per_user/carol_test/session.json"
    )
    assert_true(stat_file(expected).ok)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = setenv_value(String("USER"), old_user)


def test_session_load_missing_returns_empty() raises:
    """A project root with no persisted session file should yield an
    empty session — that's the signal ``_restore_session`` uses to
    skip the restore path entirely."""
    var s = load_session(String("/tmp/turbokod_session_does_not_exist_abcxyz"))
    assert_equal(len(s.windows), 0)
    assert_equal(len(s.z_order), 0)
    assert_equal(s.focused, -1)


def test_view_state_store_round_trip() raises:
    """Persisted per-file view states decode back to the same fields.
    Inside-project paths are stored project-relative so the file
    survives moving the project; absolute paths pass through. The
    store keys by absolute path and load reattaches the project root
    to project-relative entries on the way back."""
    var root = _temp_path(String("_vs_test_round_trip"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var views = List[StoredViewState]()
    views.append(StoredViewState(
        root + String("/src/foo.mojo"), 42, 4, 0, 30,
    ))
    views.append(StoredViewState(
        String("/etc/hosts"), 0, 0, 0, 0,
    ))
    assert_true(save_view_states(root, views))
    var loaded = load_view_states(root)
    assert_equal(len(loaded), 2)
    assert_equal(loaded[0].path, root + String("/src/foo.mojo"))
    assert_equal(loaded[0].cursor_row, 42)
    assert_equal(loaded[0].cursor_col, 4)
    assert_equal(loaded[0].scroll_x, 0)
    assert_equal(loaded[0].scroll_y, 30)
    assert_equal(loaded[1].path, String("/etc/hosts"))
    assert_equal(loaded[1].cursor_row, 0)
    assert_equal(loaded[1].scroll_y, 0)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_a_bad_view_state_entry_is_skipped_not_the_rest() raises:
    var root = _temp_path(String("_vs_bad_entry"))
    var path = _view_states_path(root)
    make_parent_dirs(path)
    assert_true(write_file(path, String(
        '{"views": [3, {"path": ""}, {"path": "b.py", "cursor": [4, 2]}]}'
    )))
    var loaded = load_view_states(root)
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0].path, root + String("/b.py"))
    assert_equal(loaded[0].cursor_row, 4)
    assert_equal(loaded[0].cursor_col, 2)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_view_state_store_load_missing_returns_empty() raises:
    """No file → empty list. Same contract as the sibling stores so
    the Desktop can blindly load on every project open."""
    var vs = load_view_states(
        String("/tmp/turbokod_vs_does_not_exist_xyz"),
    )
    assert_equal(len(vs), 0)


def test_view_state_store_per_user_path() raises:
    """The on-disk file lives under ``per_user/<USER>/`` next to
    breakpoints.json — keeps each developer's scroll positions
    separate, so an accidental ``git add .turbokod`` doesn't replace
    a teammate's set."""
    var root = _temp_path(String("_vs_per_user_test"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    # A predictable directory name; ``setenv`` copies, unlike ``putenv``.
    var old_user = getenv_value(String("USER"))
    _ = setenv_value(String("USER"), String("bob_test"))
    var views = List[StoredViewState]()
    views.append(StoredViewState(
        root + String("/main.py"), 12, 0, 0, 5,
    ))
    assert_true(save_view_states(root, views))
    var expected = root + String(
        "/.turbokod/per_user/bob_test/view_states.json"
    )
    assert_true(stat_file(expected).ok)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = setenv_value(String("USER"), old_user)


def test_project_relative_path_round_trip() raises:
    """``project_relative`` strips the project prefix; the inverse
    re-anchors. Files outside the project keep their absolute form
    on the way out and pass through on the way back in."""
    var root = String("/Users/foo/proj")
    var inside = String("/Users/foo/proj/src/main.mojo")
    var outside = String("/etc/hosts")
    var rel_in = project_relative(root, inside)
    assert_equal(rel_in, String("src/main.mojo"))
    var rel_out = project_relative(root, outside)
    assert_equal(rel_out, outside)
    var resolved_in = project_absolute(root, rel_in)
    assert_equal(resolved_in, inside)
    var resolved_out = project_absolute(root, rel_out)
    assert_equal(resolved_out, outside)


def test_desktop_restores_session_from_disk() raises:
    """Open a project that already has a
    ``.turbokod/per_user/<USER>/session.json`` and
    confirm the desktop replays it: a window for the saved file shows
    up, the rect / cursor / scroll are reapplied, and the focused
    index points at the saved entry."""
    var root = _temp_path(String("_session_restore_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var file_path = root + String("/foo.txt")
    assert_true(write_file(file_path, String("alpha\nbeta\ngamma\ndelta\n")))
    # Author a session that places the file at a non-default rect with
    # cursor on row 2 col 3.
    var session = Session()
    var session_window = SessionWindow()
    session_window.path = String("foo.txt")
    session_window.window.rect = Rect(4, 2, 50, 18)
    session_window.window.maximized = False
    session_window.window.restore_rect = Rect(4, 2, 50, 18)
    session_window.window.cursor_row = 2
    session_window.window.cursor_col = 3
    session_window.window.scroll_x = 0
    session_window.window.scroll_y = 0
    session.windows.append(session_window^)
    session.z_order.append(0)
    session.focused = 0
    assert_true(save_session(root, session))
    var desktop = Desktop()
    desktop.open_project(root)
    assert_true(desktop.project)
    assert_true(desktop._pending_restore)
    var screen = Rect(0, 0, 80, 30)
    desktop._pending_restore = False
    desktop._restore_session(screen)
    assert_equal(len(desktop.windows.windows), 1)
    var w0 = desktop.windows.windows[0].copy()
    assert_true(w0.is_editor)
    assert_equal(w0.rect.a.x, 4)
    assert_equal(w0.rect.a.y, 2)
    assert_equal(w0.rect.b.x, 50)
    assert_equal(w0.rect.b.y, 18)
    assert_equal(w0.editor.selections[0].row, 2)
    assert_equal(w0.editor.selections[0].col, 3)
    assert_equal(desktop.windows.focused, 0)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_restores_drafts_from_disk() raises:
    """Open a project with a saved ``drafts.json`` and confirm the
    desktop reopens the untitled buffer: a titled "Untitled" editor
    window shows up with the saved content, the cursor is reapplied, and
    crucially the buffer reports itself as *dirty* (unsaved) even though
    the bytes came off disk — the draft file is an autosave shadow, not
    a real save."""
    var root = _temp_path(String("_drafts_restore_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var drafts = List[StoredDraft]()
    var d0 = StoredDraft()
    d0.seq = 2
    d0.content = String("draft line one\ndraft line two")
    d0.window.rect = Rect(4, 2, 50, 18)
    d0.window.restore_rect = Rect(4, 2, 50, 18)
    d0.window.cursor_row = 1
    d0.window.cursor_col = 5
    drafts.append(d0^)
    assert_true(save_drafts(root, drafts))
    var desktop = Desktop()
    desktop.open_project(root)
    assert_true(desktop.project)
    var screen = Rect(0, 0, 80, 30)
    desktop._pending_restore = False
    desktop._restore_drafts(screen)
    assert_equal(len(desktop.windows.windows), 1)
    var w0 = desktop.windows.windows[0].copy()
    assert_true(w0.is_editor)
    assert_equal(w0.title, String("Untitled 2"))
    assert_equal(len(w0.editor.file_path.as_bytes()), 0)
    assert_true(w0.editor.dirty)
    assert_equal(w0.editor.buffer.line(0), String("draft line one"))
    assert_equal(w0.editor.buffer.line(1), String("draft line two"))
    assert_equal(w0.editor.selections[0].row, 1)
    assert_equal(w0.editor.selections[0].col, 5)
    # The lone restored draft takes focus (a file-less project would
    # otherwise land on a -1 focus).
    assert_equal(desktop.windows.focused, 0)
    # A subsequent new_file must not collide with the restored seq.
    assert_true(desktop._untitled_count >= 2)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_resize_reapplies_clipped_session_rect() raises:
    """When the first restore lands on a smaller-than-saved workspace
    (the host pushes its real dimensions a few ms after startup), the
    saved rects get clipped down. A subsequent resize event must re-
    apply the originally-saved rects against the now-correct
    workspace, instead of leaving windows stuck at their initial
    clip values forever."""
    var root = _temp_path(String("_resize_reapply_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var file_path = root + String("/foo.txt")
    assert_true(write_file(file_path, String("a\nb\nc\n")))
    var session = Session()
    var session_window = SessionWindow()
    session_window.path = String("foo.txt")
    # Saved rect (20, 8, 75, 24) — fits a 100x30 screen, NOT a 80x24 one.
    session_window.window.rect = Rect(20, 8, 75, 24)
    session_window.window.maximized = False
    session_window.window.restore_rect = Rect(20, 8, 75, 24)
    session.windows.append(session_window^)
    session.z_order.append(0)
    session.focused = 0
    assert_true(save_session(root, session))
    var desktop = Desktop()
    desktop.open_project(root)
    # Pin the tab bar off: this test is about session-rect refitting, and
    # the tab bar's row would shift every expected coordinate below.
    desktop.config.tab_bar = False
    desktop._pending_restore = False
    # First restore at the cramped 80x24 workspace clips ay from 8 to 7.
    desktop._restore_session(Rect(0, 0, 80, 24))
    assert_equal(len(desktop.windows.windows), 1)
    var initial = desktop.windows.windows[0].rect
    assert_equal(initial.a.y, 7)
    assert_equal(initial.b.y, 23)
    # The host now pushes the real dimensions — feed an EVENT_RESIZE
    # to the desktop and confirm the saved rect is re-applied at the
    # larger workspace.
    var resize_event = Event.resize_event(100, 30)
    _ = desktop.handle_event(resize_event, Rect(0, 0, 100, 30))
    var refit = desktop.windows.windows[0].rect
    assert_equal(refit.a.x, 20)
    assert_equal(refit.a.y, 8)
    assert_equal(refit.b.x, 75)
    assert_equal(refit.b.y, 24)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_arms_session_restore_when_non_editor_windows_present() raises:
    """``_set_project`` must arm the session restore even when host-added
    placeholder windows are already present. Regression for: a host that
    adds non-file-backed demo windows before opening a file blocked the
    restore path entirely, and the subsequent save then overwrote the
    on-disk session with the cascade-default rect."""
    var root = _temp_path(String("_set_project_arms_restore_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var desktop = Desktop()
    # Host adds a non-editor placeholder window (mimicking demo content)
    # before any project is set.
    var placeholder_lines = List[String]()
    placeholder_lines.append(String("placeholder"))
    desktop.windows.add(Window(
        String("Demo"), Rect(4, 3, 50, 16), placeholder_lines^,
    ))
    assert_equal(len(desktop.windows.windows), 1)
    desktop.open_project(root)
    assert_true(desktop._pending_restore)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_restores_non_maximized_rect_not_restore_rect() raises:
    """When a saved window's ``rect`` differs from its ``restore_rect``
    (e.g. user dragged a non-maximized window after creation, so the
    constructor-stamped ``_restore_rect`` is now stale), restoring it
    must place the window at ``rect`` — the user's last-known position
    — not at ``restore_rect``. Regression for: new windows pulled in
    from session were being constructed with ``restore``, so a moved
    non-maximized window came back at its original cascade slot."""
    var root = _temp_path(String("_restore_rect_vs_rect_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var file_path = root + String("/moved.txt")
    assert_true(write_file(file_path, String("one\ntwo\n")))
    var session = Session()
    var session_window = SessionWindow()
    session_window.path = String("moved.txt")
    # User dragged the window to (20, 8, 80, 28); the stale
    # ``_restore_rect`` is the original cascade slot at (5, 2, 60, 20).
    session_window.window.rect = Rect(20, 8, 80, 28)
    session_window.window.maximized = False
    session_window.window.restore_rect = Rect(5, 2, 60, 20)
    session_window.window.cursor_row = 0
    session_window.window.cursor_col = 0
    session_window.window.scroll_x = 0
    session_window.window.scroll_y = 0
    session.windows.append(session_window^)
    session.z_order.append(0)
    session.focused = 0
    assert_true(save_session(root, session))
    var desktop = Desktop()
    desktop.open_project(root)
    desktop._pending_restore = False
    desktop._restore_session(Rect(0, 0, 100, 30))
    assert_equal(len(desktop.windows.windows), 1)
    var w0 = desktop.windows.windows[0].copy()
    assert_equal(w0.rect.a.x, 20)
    assert_equal(w0.rect.a.y, 8)
    assert_equal(w0.rect.b.x, 80)
    assert_equal(w0.rect.b.y, 28)
    # ``_restore_rect`` should preserve the saved un-maximized rect so
    # a later un-maximize lands the window where the user last left it
    # *before* maximizing — even though we never maximized in this run.
    assert_equal(w0._restore_rect.a.x, 5)
    assert_equal(w0._restore_rect.b.x, 60)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_snapshot_captures_per_window_rects() raises:
    """Each open file-backed window must show up in the snapshot with
    its own rect. Regression guard: a copy bug or wrong loop variable
    would yield identical rects across the session entries."""
    var root = _temp_path(String("_snapshot_rects_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/a.txt"), String("aaa\n")))
    assert_true(write_file(root + String("/b.txt"), String("bbb\n")))
    var desktop = Desktop()
    desktop.open_project(root)
    desktop._pending_restore = False     # skip any auto-restore in this test
    var screen = Rect(0, 0, 80, 30)
    desktop.open_file(root + String("/a.txt"), screen)
    desktop.open_file(root + String("/b.txt"), screen)
    assert_equal(len(desktop.windows.windows), 2)
    # Force the two windows to distinct rects via direct mutation —
    # avoids depending on the cascade default sliding them apart by
    # exactly some specific amount.
    desktop.windows.windows[0].rect = Rect(2, 1, 30, 12)
    desktop.windows.windows[0]._restore_rect = Rect(2, 1, 30, 12)
    desktop.windows.windows[0].is_maximized = False
    desktop.windows.windows[1].rect = Rect(40, 5, 75, 25)
    desktop.windows.windows[1]._restore_rect = Rect(40, 5, 75, 25)
    desktop.windows.windows[1].is_maximized = False
    var session = desktop._snapshot_session()
    assert_equal(len(session.windows), 2)
    # The snapshot should map each window through to its own rect, not
    # a shared one. We don't depend on order — find by path suffix
    # (the snapshot may emit relative or absolute paths depending on
    # whether ``editor.file_path`` is canonical-equal to the
    # project root).
    var index_a = -1
    var index_b = -1
    for window_index in range(len(session.windows)):
        var p = session.windows[window_index].path
        var bytes = p.as_bytes()
        var alen = len(String("a.txt").as_bytes())
        var name_length = len(String("b.txt").as_bytes())
        if len(bytes) >= alen \
                and String(StringSpan(unsafe_from_utf8=bytes[len(bytes) - alen:])) \
                == String("a.txt"):
            index_a = window_index
        if len(bytes) >= name_length \
                and String(StringSpan(unsafe_from_utf8=bytes[len(bytes) - name_length:])) \
                == String("b.txt"):
            index_b = window_index
    assert_true(index_a >= 0)
    assert_true(index_b >= 0)
    assert_equal(session.windows[index_a].window.rect.a.x, 2)
    assert_equal(session.windows[index_a].window.rect.b.x, 30)
    assert_equal(session.windows[index_b].window.rect.a.x, 40)
    assert_equal(session.windows[index_b].window.rect.b.x, 75)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_restores_multiple_windows_at_distinct_positions() raises:
    """Two saved windows must come back at the *two* rects on disk —
    not both at the same position. Regression guard against snapshot
    or restore code accidentally copying one window's rect into the
    others (e.g. a closure-capture or single-Rect-buffer bug)."""
    var root = _temp_path(String("_session_multi_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/foo.txt"), String("a\nb\nc\n")))
    assert_true(write_file(root + String("/bar.txt"), String("x\ny\nz\nw\n")))
    var session = Session()
    var w0 = SessionWindow()
    w0.path = String("foo.txt")
    w0.window.rect = Rect(2, 1, 30, 12)
    w0.window.restore_rect = Rect(2, 1, 30, 12)
    session.windows.append(w0^)
    var w1 = SessionWindow()
    w1.path = String("bar.txt")
    w1.window.rect = Rect(40, 5, 75, 25)
    w1.window.restore_rect = Rect(40, 5, 75, 25)
    w1.window.cursor_row = 1
    w1.window.cursor_col = 2
    session.windows.append(w1^)
    session.z_order.append(0)
    session.z_order.append(1)
    session.focused = 1
    assert_true(save_session(root, session))
    var desktop = Desktop()
    desktop.open_project(root)
    var screen = Rect(0, 0, 80, 30)
    desktop._pending_restore = False
    desktop._restore_session(screen)
    assert_equal(len(desktop.windows.windows), 2)
    # ``open_project`` canonicalizes via ``realpath``, so on macOS the
    # stored project root is ``/private/tmp/...``, not ``/tmp/...``.
    # Compare against the canonical project root rather than the
    # original test path.
    var canonical = desktop.project.value()
    var foo_index = -1
    var bar_index = -1
    for window_index in range(len(desktop.windows.windows)):
        var file_path = desktop.windows.windows[window_index].editor.file_path
        if file_path == canonical + String("/foo.txt"):
            foo_index = window_index
        if file_path == canonical + String("/bar.txt"):
            bar_index = window_index
    assert_true(foo_index >= 0)
    assert_true(bar_index >= 0)
    assert_equal(desktop.windows.windows[foo_index].rect.a.x, 2)
    assert_equal(desktop.windows.windows[foo_index].rect.a.y, 1)
    assert_equal(desktop.windows.windows[foo_index].rect.b.x, 30)
    assert_equal(desktop.windows.windows[foo_index].rect.b.y, 12)
    assert_equal(desktop.windows.windows[bar_index].rect.a.x, 40)
    assert_equal(desktop.windows.windows[bar_index].rect.a.y, 5)
    assert_equal(desktop.windows.windows[bar_index].rect.b.x, 75)
    assert_equal(desktop.windows.windows[bar_index].rect.b.y, 25)
    assert_equal(desktop.windows.windows[bar_index].editor.selections[0].row, 1)
    # column 2 is past the end of "y": kept to the line
    assert_equal(desktop.windows.windows[bar_index].editor.selections[0].col, 1)
    assert_equal(desktop.windows.focused, bar_index)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_restores_maximized_window_keeps_per_window_restore_rect() raises:
    """A saved maximized window must come back maximized AND keep its
    own ``_restore_rect`` so un-maximizing returns to the user's
    pre-max layout — not to the shared workspace rect. Regression for
    the bug where ``toggle_maximize`` clobbered the just-loaded
    ``_restore_rect``."""
    var root = _temp_path(String("_session_max_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/m.txt"), String("m\n")))
    var session = Session()
    var session_window = SessionWindow()
    session_window.path = String("m.txt")
    # Saved state: window is maximized to a 100×30 workspace, but the
    # underlying un-maximized rect is small (8, 4)→(40, 18).
    session_window.window.rect = Rect(0, 1, 100, 28)
    session_window.window.maximized = True
    session_window.window.restore_rect = Rect(8, 4, 40, 18)
    session.windows.append(session_window^)
    session.focused = 0
    assert_true(save_session(root, session))
    var desktop = Desktop()
    desktop.open_project(root)
    var screen = Rect(0, 0, 100, 30)
    desktop._pending_restore = False
    desktop._restore_session(screen)
    assert_equal(len(desktop.windows.windows), 1)
    var w = desktop.windows.windows[0].copy()
    assert_true(w.is_maximized)
    # _restore_rect must reflect the saved un-maximized layout.
    assert_equal(w._restore_rect.a.x, 8)
    assert_equal(w._restore_rect.a.y, 4)
    assert_equal(w._restore_rect.b.x, 40)
    assert_equal(w._restore_rect.b.y, 18)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_save_then_restore_round_trip_through_paint() raises:
    """End-to-end: open two files in a project at distinct rects via
    ``paint`` (which writes the session), then construct a fresh
    ``Desktop`` against the same project and confirm the saved layout
    is restored. Covers the full ``_save_session_if_changed`` →
    ``load_session`` → ``_restore_session`` loop."""
    var root = _temp_path(String("_session_e2e_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/p.txt"), String("p\n")))
    assert_true(write_file(root + String("/q.txt"), String("q\n")))
    var screen = Rect(0, 0, 80, 30)
    var canvas = Canvas(80, 30)

    # --- session 1: open two files, position them, paint to save ---------
    var d1 = Desktop()
    d1.open_project(root)
    d1.open_file(root + String("/p.txt"), screen)
    d1.open_file(root + String("/q.txt"), screen)
    assert_equal(len(d1.windows.windows), 2)
    d1.windows.windows[0].rect = Rect(2, 1, 30, 12)
    d1.windows.windows[0]._restore_rect = Rect(2, 1, 30, 12)
    d1.windows.windows[0].is_maximized = False
    d1.windows.windows[1].rect = Rect(40, 5, 75, 25)
    d1.windows.windows[1]._restore_rect = Rect(40, 5, 75, 25)
    d1.windows.windows[1].is_maximized = False
    d1.windows.focused = 1
    d1.paint(canvas, screen)
    var session_path = _session_path(root)
    assert_true(stat_file(session_path).ok)

    # --- session 2: fresh Desktop, restore via paint ---------------------
    var d2 = Desktop()
    d2.open_project(root)
    assert_true(d2._pending_restore)
    d2.paint(canvas, screen)
    assert_equal(len(d2.windows.windows), 2)
    var p_index = -1
    var q_index = -1
    for window_index in range(len(d2.windows.windows)):
        var file_path = d2.windows.windows[window_index].editor.file_path
        var path_bytes = file_path.as_bytes()
        var suffix_length = len(String("/p.txt").as_bytes())
        if len(path_bytes) >= suffix_length \
                and String(StringSpan(unsafe_from_utf8=path_bytes[len(path_bytes) - suffix_length:])) \
                == String("/p.txt"):
            p_index = window_index
        if len(path_bytes) >= suffix_length \
                and String(StringSpan(unsafe_from_utf8=path_bytes[len(path_bytes) - suffix_length:])) \
                == String("/q.txt"):
            q_index = window_index
    assert_true(p_index >= 0)
    assert_true(q_index >= 0)
    # Each restored window must keep its own saved rect — not collapse
    # to a shared default.
    assert_true(d2.windows.windows[p_index].rect.a.x \
                != d2.windows.windows[q_index].rect.a.x)
    assert_equal(d2.windows.windows[p_index].rect.a.x, 2)
    assert_equal(d2.windows.windows[p_index].rect.b.x, 30)
    assert_equal(d2.windows.windows[q_index].rect.a.x, 40)
    assert_equal(d2.windows.windows[q_index].rect.b.x, 75)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_undo_history_shares_one_budget_across_editors() raises:
    """Every editor's undo history counts against one budget: the excess
    comes off the editors least recently focused, oldest steps first, and
    off the focused one last; each keeps its newest few steps regardless."""
    var chunk = String("")
    for _ in range(64):
        chunk = chunk + String("0123456789abcdef")
    var other_chunk = String("")
    for _ in range(64):
        other_chunk = other_chunk + String("fedcba9876543210")
    var lines = List[String]()
    var other = List[String]()
    for _ in range(100):
        lines.append(chunk)
        other.append(other_chunk)
    var desktop = Desktop()
    for w in range(3):
        desktop.windows.add(Window.editor_window(
            String("w"), Rect(0, 1, 40, 12), String(""),
        ))
        desktop.windows.windows[w]._last_focus_ms = 100 + w
        desktop.windows.windows[w].editor.buffer.lines = lines.copy()
        # Twenty steps that each rewrite the whole 100 KB buffer.
        for round_number in range(20):
            desktop.windows.windows[w].editor._push_undo()
            desktop.windows.windows[w].editor.buffer.lines = \
                other.copy() if round_number % 2 == 0 else lines.copy()
    desktop.windows.focus_by_index(2)
    var per_editor = desktop.windows.windows[0].editor.undo_bytes()
    assert_true(per_editor > 2000000)
    # Within budget: nothing is touched.
    desktop.undo_budget_bytes = 3 * per_editor
    desktop.trim_undo_history()
    for w in range(3):
        assert_equal(len(desktop.windows.windows[w].editor._undo_stack), 20)
    # Half of it: the two unfocused editors are cut to their floor of 8
    # steps, and the focused one gives up only what is still over.
    desktop.undo_budget_bytes = 3 * per_editor // 2
    desktop.trim_undo_history()
    assert_equal(len(desktop.windows.windows[0].editor._undo_stack), 8)
    assert_equal(len(desktop.windows.windows[1].editor._undo_stack), 8)
    var kept = len(desktop.windows.windows[2].editor._undo_stack)
    assert_true(kept > 8 and kept < 20)
    var total = 0
    for w in range(3):
        total += desktop.windows.windows[w].editor.undo_bytes()
    assert_true(total <= desktop.undo_budget_bytes)
    # The steps it kept are the newest: undo goes back one rewrite.
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[0], lines[0])
    assert_true(desktop.windows.windows[0].editor.undo())
    assert_equal(desktop.windows.windows[0].editor.buffer.lines[0], other[0])
    # A redo stack is shed too, from the far end.
    var editor = Editor(String(""))
    editor.buffer.lines = lines.copy()
    for round_number in range(20):
        editor._push_undo()
        editor.buffer.lines = other.copy() if round_number % 2 == 0 else lines.copy()
    for _ in range(20):
        assert_true(editor.undo())
    assert_equal(len(editor._redo_stack), 20)
    var freed = editor.shed_undo(1 << 40)
    assert_true(freed > 0)
    assert_equal(len(editor._redo_stack), 8)
    assert_true(editor.redo())
    desktop.shutdown()


def test_window_cap_evicts_least_recently_used() raises:
    """With ``max_open_windows`` set, opening a document past the cap
    closes the least-recently-focused *clean* document — never the
    focused one, and never one with unsaved changes."""
    var root = _temp_path(String("_window_cap_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/a.txt"), String("a\n")))
    assert_true(write_file(root + String("/b.txt"), String("b\n")))
    assert_true(write_file(root + String("/c.txt"), String("c\n")))
    assert_true(write_file(root + String("/d.txt"), String("d\n")))
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    desktop.config.max_open_windows = 2

    desktop.open_file(root + String("/a.txt"), screen)
    desktop.open_file(root + String("/b.txt"), screen)
    assert_equal(len(_document_names(desktop)), 2)
    # Force a deterministic recency order: a older than b.
    desktop.windows.windows[0]._last_focus_ms = 1000
    desktop.windows.windows[1]._last_focus_ms = 2000

    # Opening c is the 3rd doc → evict the least-recently-used clean doc (a).
    desktop.open_file(root + String("/c.txt"), screen)
    assert_equal(len(_document_names(desktop)), 2)
    assert_false(_docs_contains(desktop, String("a.txt")))
    assert_true(_docs_contains(desktop, String("b.txt")))
    assert_true(_docs_contains(desktop, String("c.txt")))

    # Now mark b (the LRU) dirty and open d. b is protected, so the next
    # least-recently-used *clean* doc (c) is evicted instead.
    for ref window in desktop.windows.windows:
        if basename(window.editor.file_path) == String("b.txt"):
            window._last_focus_ms = 1000
            window.editor.dirty = True
        elif basename(window.editor.file_path) == String("c.txt"):
            window._last_focus_ms = 1500
    desktop.open_file(root + String("/d.txt"), screen)
    assert_equal(len(_document_names(desktop)), 2)
    assert_true(_docs_contains(desktop, String("b.txt")))   # dirty → kept
    assert_false(_docs_contains(desktop, String("c.txt")))  # clean LRU → evicted
    assert_true(_docs_contains(desktop, String("d.txt")))
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_window_cap_disabled_when_zero() raises:
    """``max_open_windows == 0`` means no limit — opening many documents
    never evicts."""
    var root = _temp_path(String("_window_cap_off_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/a.txt"), String("a\n")))
    assert_true(write_file(root + String("/b.txt"), String("b\n")))
    assert_true(write_file(root + String("/c.txt"), String("c\n")))
    var screen = Rect(0, 0, 80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    desktop.config.max_open_windows = 0
    desktop.open_file(root + String("/a.txt"), screen)
    desktop.open_file(root + String("/b.txt"), screen)
    desktop.open_file(root + String("/c.txt"), screen)
    assert_equal(len(_document_names(desktop)), 3)
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_desktop_snapshot_skips_untitled_windows() raises:
    """``_snapshot_session`` filters out non-editor windows and
    file-less editors (Untitled buffers). Only file-backed editors
    show up in the saved session."""
    var desktop = Desktop()
    desktop.detect_project_from(String("examples/hello.mojo"))
    assert_true(desktop.project)
    var screen = Rect(0, 0, 80, 30)
    desktop.new_file(screen)                          # file-less Untitled
    try:
        desktop.open_file(String("examples/hello.mojo"), screen)
    except:
        pass
    var session = desktop._snapshot_session()
    # Only the file-backed window should be in the snapshot.
    assert_equal(len(session.windows), 1)
    var path = session.windows[0].path
    # Stored relative to the project root resolved by
    # ``find_git_project`` — for this checkout that's the repo root,
    # so the path becomes ``examples/hello.mojo``.
    assert_equal(path, String("examples/hello.mojo"))


def test_desktop_confirm_dialog_download_starts_grammar_install() raises:
    """Answering Download on the grammar-install confirm starts the
    download (Cancel leaves exactly the same dialog state, so that alone
    proves nothing). The catalog entry points at a local ``file://`` URL
    so nothing goes over the network."""
    var desktop = Desktop()
    var extensions = List[String]()
    extensions.append(String("elm"))
    desktop._grammar_specs.append(DownloadableGrammar(
        String("elm"), extensions^,
        String("file://") + _temp_path(String("_no_such_grammar.json")),
        String("Elm"),
    ))
    desktop._pending_action = String("grammar:install")
    desktop._pending_arg = String("elm")
    desktop.confirm_dialog.open(String("Download Elm syntax grammar?"), String("Download"))
    assert_true(desktop.confirm_dialog.active)
    _ = desktop.handle_event(
        Event.key_event(UInt32(ord("d"))), Rect(0, 0, 80, 24),
    )
    assert_false(desktop.confirm_dialog.active)
    assert_equal(desktop._pending_action, String(""))
    assert_equal(desktop._pending_arg, String(""))
    assert_true(desktop.install_runner.is_active())
    assert_equal(desktop._install_language, String("elm"))
    desktop.shutdown()
    assert_false(desktop.install_runner.is_active())


def test_desktop_shutdown_releases_its_libonig_handles() raises:
    """``Desktop.shutdown`` is what ``tk_desktop_free`` calls when a
    window closes, and it has to give back everything Mojo's destructor
    can't reach.

    The native app deliberately outlives its windows, so before this
    existed a closed window left its language servers, debug adapter and
    pty shells *running* with their pipes held, plus every compiled
    grammar, git-output matcher and Find regex it had accumulated —
    until the user quit the app entirely.

    Child processes aren't spawned in this test (no servers to talk to),
    so what's asserted is the handle side: painting a buffer compiles a
    grammar, running a Find compiles a searcher, and shutdown must
    return the count to where it started. It must also be safe to call
    twice — the host's teardown ordering makes that reachable.
    """
    onig_global_init()
    # A temp file outside any project root, so ``paint``'s session-restore
    # can't contaminate the window list (same reasoning as the golden-line
    # tests above).
    var path = _temp_path(String("_leak_probe.ts"))
    assert_true(write_file(path, String(
        "interface Foo { bar: string }\nconst x: Foo = { bar: 'hi' };\n",
    )))
    var live = onig_tracked_count()
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 40)
    desktop.open_file(path, screen)
    var canvas = Canvas(100, 40)
    desktop.paint(canvas, screen)
    var index = len(desktop.windows.windows) - 1
    # A Find compiles a regex that lives on the Editor, not the registry —
    # invisible to the grammar release, so it needs its own teardown.
    _ = desktop.windows.windows[index].editor.find_next(String("Foo"))
    assert_true(onig_tracked_count() > live)
    desktop.shutdown()
    assert_equal(onig_tracked_count(), live)
    # Idempotent — the host's teardown ordering makes a second call
    # reachable.
    desktop.shutdown()
    assert_equal(onig_tracked_count(), live)
    _ = delete_path(path)


def test_desktop_shutdown_releases_its_terminal_emulators() raises:
    """Every pty pane owns a libghostty-vt terminal (a few MB with its
    scrollback) that no destructor can free — ``Vt`` copies alias it. The
    test pane has one from the start, each terminal pane brings its own,
    and shutdown has to hand them all back, twice-safely."""
    var live = vt_live_count()
    var desktop = Desktop()
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes.append(TerminalPane())
    assert_true(vt_live_count() >= live + 3)
    desktop.shutdown()
    assert_equal(vt_live_count(), live)
    desktop.shutdown()
    assert_equal(vt_live_count(), live)


def test_closing_a_window_releases_its_find_regex() raises:
    """A window closed mid-session hands its Find regex back.

    ``Desktop.shutdown`` walks the windows that are still *open*, so it
    can't reach the searcher of one already popped off the list — the
    release has to happen on the close path itself (``Window.release``).
    Before it did, every window close stranded ~1 KB of libonig for the
    life of the process, and ``_enforce_window_cap``'s LRU eviction made
    that automatic rather than user-driven.

    Both close paths are covered: ``close_focused`` is Window ▸ Close /
    the ``[■]`` button, ``close_by_index`` is what eviction and the
    delete-file sweep use.
    """
    onig_global_init()
    var a = _temp_path(String("_close_leak_a.ts"))
    var b = _temp_path(String("_close_leak_b.ts"))
    assert_true(write_file(a, String("interface Foo { bar: string }\n")))
    assert_true(write_file(b, String("interface Foo { baz: string }\n")))
    var live = onig_tracked_count()
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 40)
    desktop.open_file(a, screen)
    var index_a = len(desktop.windows.windows) - 1
    desktop.open_file(b, screen)
    var index_b = len(desktop.windows.windows) - 1
    # A Find compiles a regex that lives on the Editor, not on the
    # grammar registry — the default search options are case-*insensitive*,
    # which is precisely the configuration that needs libonig.
    _ = desktop.windows.windows[index_a].editor.find_next(String("Foo"))
    _ = desktop.windows.windows[index_b].editor.find_next(String("Foo"))
    assert_true(onig_tracked_count() > live)
    assert_true(desktop.windows.close_by_index(index_a))
    assert_true(desktop.windows.close_focused())
    # Every window that compiled a regex is gone, so the count is already
    # back at the baseline — shutdown has nothing left to reach.
    assert_equal(onig_tracked_count(), live)
    desktop.shutdown()
    assert_equal(onig_tracked_count(), live)
    _ = delete_path(a)
    _ = delete_path(b)


def test_close_all_editor_windows_releases_their_find_regexes() raises:
    """Closing *every* editor at once releases their Find regexes too.

    ``_close_all_editor_windows`` is a third window-removal path
    alongside ``close_focused`` / ``close_by_index``: it rebuilds the
    window list by assignment rather than popping, so it used to drop
    each editor without the ``Window.release`` the other two do. Both of
    its callers are routine — Window ▸ Close All, and ``close_project``,
    which every project *switch* goes through — and because the windows
    are gone afterwards, no later ``shutdown`` can reach the stranded
    handles: one regex per editor that ran a Find, leaked permanently
    per project switch.
    """
    onig_global_init()
    var a = _temp_path(String("_close_all_leak_a.ts"))
    var b = _temp_path(String("_close_all_leak_b.ts"))
    assert_true(write_file(a, String("interface Foo { bar: string }\n")))
    assert_true(write_file(b, String("interface Foo { baz: string }\n")))
    var live = onig_tracked_count()
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 40)
    desktop.open_file(a, screen)
    desktop.open_file(b, screen)
    var found = 0
    for ref window in desktop.windows.windows:
        if window.is_editor:
            _ = window.editor.find_next(String("Foo"))
            found += 1
    assert_equal(found, 2)
    assert_true(onig_tracked_count() >= live + 2)
    _ = desktop.dispatch_action(WINDOW_CLOSE_ALL, screen)
    # The editors are gone, so their searchers must be too — this is the
    # last moment anything could reach them.
    assert_equal(onig_tracked_count(), live)
    desktop.shutdown()
    assert_equal(onig_tracked_count(), live)
    _ = delete_path(a)
    _ = delete_path(b)


def test_shutdown_reaps_an_in_flight_on_save_child() raises:
    """``shutdown`` has to reap the on-save children too.

    They're the only children cleaned *purely* by a per-frame tick
    (``save_actions_tick``), and a closed window gets no further ticks —
    so before this the child kept running, its two pipe descriptors
    stayed open for the life of the app, and it sat unreaped in our
    process table. Auto-save on focus loss is what spawns them, which is
    exactly the moment a window is closing.

    Asserted through the pid rather than the fds: ``kill(pid, 0)``
    succeeds on a zombie, so its *failure* is what proves the reap
    happened rather than just a SIGTERM.
    """
    var desktop = Desktop()
    var argv = List[String]()
    argv.append(String("/bin/sh"))
    argv.append(String("-c"))
    argv.append(String("sleep 30"))
    var process = LspProcess.spawn(argv)
    if process.stdin_fd >= 0:
        _ = close_fd(process.stdin_fd)
    desktop.pending_save_actions.append(
        PendingSaveAction(
            process.pid, process.stdout_fd, process.stderr_fd,
            String("sleep"), String(""), List[UInt8](), List[UInt8](),
        )
    )
    # Still alive going in, so the assertions below can't pass by accident.
    assert_equal(Int(kill_pid(process.pid, Int32(0))), 0)
    desktop.shutdown()
    assert_equal(len(desktop.pending_save_actions), 0)
    assert_true(Int(kill_pid(process.pid, Int32(0))) != 0)
    # Both pipe ends are ours and were closed — a second close is EBADF.
    assert_true(Int(close_fd(process.stdout_fd)) != 0)
    assert_true(Int(close_fd(process.stderr_fd)) != 0)


def test_find_symbol_answers_from_the_identifier_index() raises:
    """The wiring test: with a warm index the picker must serve a query
    from it, not by spawning ``rg``.

    Both halves matter. If the index never becomes ready the picker
    silently keeps paying the old ~2.7 CPU-seconds per keystroke, and
    nothing else in the suite would notice — the results would be
    identical."""
    var root = _temp_path(String("_fs_index"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/mod.py"), String(
        "import os\n"
        "def indexed_symbol(a, b):\n"
        "    return a + b\n"
    ))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop._open_find_symbol()
    assert_true(desktop.find_symbol.active)

    # Drive frames until the build + revalidation sweep finish. Bounded
    # so a wiring regression fails the test instead of hanging it.
    var frames = 0
    while not desktop.symbol_index.is_ready() and frames < 200:
        desktop._pump_find_symbol()
        frames += 1
    assert_true(desktop.symbol_index.is_ready())

    desktop.find_symbol.query.set_text(String("indexed"))
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()

    assert_true(len(desktop.find_symbol.entries) >= 1)
    assert_equal(desktop.find_symbol.entries[0].name, String("indexed_symbol"))
    assert_equal(desktop.find_symbol.entries[0].line, 2)
    # Served from the index, so no rg child was ever spawned.
    assert_false(desktop.find_symbol.runner.is_active())
    desktop.shutdown()
    _rm_rf(root)


def test_find_symbol_falls_back_to_rg_before_the_index_is_ready() raises:
    """The safety net: a cold index must route to ``rg`` rather than
    return an empty list. This is what makes a staleness or build bug
    cost latency instead of results."""
    var root = _temp_path(String("_fs_cold"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/mod.py"), String("cold_symbol = 1\n"))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop._open_find_symbol()
    # Deliberately do *not* pump the build to completion.
    assert_false(desktop.symbol_index.is_ready())
    desktop.find_symbol.query.set_text(String("cold_sym"))
    desktop.find_symbol.query_dirty = True
    desktop._run_find_symbol_query()
    assert_true(desktop.find_symbol.runner.is_active())
    desktop.shutdown()
    assert_false(desktop.find_symbol.runner.is_active())
    _rm_rf(root)


def test_find_symbol_index_sees_unsaved_buffer_text() raises:
    """Strictly better than the rg path it replaces: rg reads disk, so a
    symbol typed and not yet saved was unfindable."""
    var root = _temp_path(String("_fs_dirty"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/mod.py"), String("saved_symbol = 1\n"))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop.open_file(root + String("/mod.py"), _SCREEN)
    var index = desktop._focused_editor_index()
    assert_true(index >= 0)
    desktop.windows.windows[index].editor.buffer.lines.append(
        String("unsaved_symbol = 2"),
    )
    desktop.windows.windows[index].editor.dirty = True

    desktop._open_find_symbol()
    var frames = 0
    while not desktop.symbol_index.is_ready() and frames < 200:
        desktop._pump_find_symbol()
        frames += 1
    assert_true(desktop.symbol_index.is_ready())

    desktop.find_symbol.query.set_text(String("unsaved_sym"))
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()
    assert_true(len(desktop.find_symbol.entries) >= 1)
    assert_equal(desktop.find_symbol.entries[0].name, String("unsaved_symbol"))
    desktop.shutdown()
    _rm_rf(root)


def test_find_symbol_rg_fallback_seeds_from_the_definition() raises:
    """The cold-index ``rg`` path must agree with the index on *where* a
    name is reported: rg's threads hand back files in arrival order, and
    the changelog mention used to win whenever it arrived first. The
    definition in source has to replace it however the rows arrive."""
    var root = _temp_path(String("_fs_rg_seed"))
    _rm_rf(root)
    _ensure_dir(root + String("/pkg"))
    _ = write_file(root + String("/HISTORY.rst"), String(
        "* `rg_seed_symbol` now resolves later\n"
    ))
    _ = write_file(root + String("/pkg/mod.py"), String(
        "import os\n"
        "class rg_seed_symbol:\n"
        "    pass\n"
    ))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop._open_find_symbol()
    assert_false(desktop.symbol_index.is_ready())
    desktop.find_symbol.query.set_text(String("rg_seed"))
    desktop.find_symbol.query_dirty = True
    desktop._run_find_symbol_query()
    assert_true(desktop.find_symbol.runner.is_active())
    # Drain the runner directly (not via ``_pump_find_symbol``, which
    # would finish the index build and answer from it instead).
    var spins = 0
    while desktop.find_symbol.runner.is_active() and spins < 500:
        desktop.find_symbol.tick()
        sleep_ms(10)
        spins += 1
    assert_false(desktop.find_symbol.runner.is_active())
    assert_equal(len(desktop.find_symbol.entries), 1)
    assert_equal(desktop.find_symbol.entries[0].name, String("rg_seed_symbol"))
    assert_equal(desktop.find_symbol.entries[0].path, root + String("/pkg/mod.py"))
    assert_equal(desktop.find_symbol.entries[0].line, 2)
    assert_equal(desktop.find_symbol.entries[0].column, 7)
    desktop.shutdown()
    _rm_rf(root)


def test_find_symbol_qualified_query_lists_and_jumps_to_class_members() raises:
    """``ActionChain.status`` must list ``ActionChain.status`` and land
    on that class's field. The field is an indented ``status = …``,
    which the index never counts as a definition, so the plain name
    search seeded at some other ``status`` (a ``def status`` view in
    another file) and the qualifier had nothing to narrow to."""
    var root = _temp_path(String("_fs_qualified"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/a_views.py"), String(
        "def status(request):\n"
        "    pass\n"
    ))
    _ = write_file(root + String("/models.py"), String(
        "class Project(Model):\n"
        "    status = CharField()\n"
        "\n"
        "class ActionChain(Model):\n"
        "    order = IntegerField()\n"
        "    status = CharField()\n"
    ))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop._open_find_symbol()
    # Typed before the index is ready: the rg fallback must look for
    # the class and read its body, not list every ``status`` (the
    # ``def status`` view included).
    assert_false(desktop.symbol_index.is_ready())
    desktop.find_symbol.query.set_text(String("ActionChain.status"))
    desktop.find_symbol.query_dirty = True
    desktop._run_find_symbol_query()
    assert_true(desktop.find_symbol.runner.is_active())
    var spins = 0
    while desktop.find_symbol.runner.is_active() and spins < 500:
        desktop.find_symbol.tick()
        sleep_ms(10)
        spins += 1
    assert_equal(len(desktop.find_symbol.entries), 1)
    assert_equal(desktop.find_symbol.entries[0].container, String("ActionChain"))
    assert_equal(desktop.find_symbol.entries[0].line, 6)

    # The index path gives the same answer once it's ready.
    var frames = 0
    while not desktop.symbol_index.is_ready() and frames < 200:
        desktop._pump_find_symbol()
        frames += 1
    assert_true(desktop.symbol_index.is_ready())
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()
    assert_equal(len(desktop.find_symbol.entries), 1)
    var e = desktop.find_symbol.entries[0]
    assert_equal(e.name, String("status"))
    assert_equal(e.container, String("ActionChain"))
    assert_equal(e.path, root + String("/models.py"))
    assert_equal(e.line, 6)

    # No LSP is running; Enter must still land on the field.
    desktop.find_symbol.submit()
    assert_true(desktop.find_symbol.take_submitted())
    desktop._submit_find_symbol(_SCREEN)
    assert_false(desktop.find_symbol.active)
    var index = desktop._focused_editor_index()
    assert_true(index >= 0)
    assert_equal(
        desktop.windows.windows[index].editor.file_path, root + String("/models.py"),
    )
    assert_equal(desktop.windows.windows[index].editor.selections[0].row, 5)

    # A member the class doesn't have lists nothing.
    desktop._open_find_symbol()
    desktop.find_symbol.query.set_text(String("ActionChain.ordering_nope"))
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()
    assert_equal(len(desktop.find_symbol.entries), 0)
    desktop.shutdown()
    _rm_rf(root)


def test_find_symbol_qualified_query_for_absent_member_lists_nothing() raises:
    """``Action.__post_init__`` where ``Action`` exists but declares no
    such member must list nothing, not every other ``__post_init__``.
    An unknown class still falls back to the plain member search."""
    var root = _temp_path(String("_fs_qualified_absent"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/m.py"), String(
        "class Other:\n"
        "    def __post_init__(self):\n"
        "        pass\n"
        "\n"
        "class Action:\n"
        "    name = 1\n"
    ))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop._open_find_symbol()
    var frames = 0
    while not desktop.symbol_index.is_ready() and frames < 200:
        desktop._pump_find_symbol()
        frames += 1
    assert_true(desktop.symbol_index.is_ready())
    desktop.find_symbol.query.set_text(String("Action.__post_init__"))
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()
    assert_equal(len(desktop.find_symbol.entries), 0)
    desktop.find_symbol.query.set_text(String("Nope.__post_init__"))
    desktop.find_symbol.query_dirty = True
    desktop._pump_find_symbol()
    assert_equal(len(desktop.find_symbol.entries), 1)
    desktop.shutdown()
    _rm_rf(root)


def test_project_spelling_dialog_adds_to_project_dictionary() raises:
    """Project ▸ Spelling end to end: the menu offers it, the scan finds
    the project's misspelling, and "Add to Project" writes it to the
    project dictionary so the speller stops flagging it."""
    var root = _temp_path(String("_spelling_dialog"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = write_file(root + String("/mod.py"), String(
        "# the zorblyfrax helper\n"
        "x = 'zorblyfrax again'\n"
    ))
    var desktop = Desktop()
    desktop.project = Optional[String](root)
    desktop.speller.set_project(root)
    desktop._rebuild_project_menu(force=True)
    var found = False
    var items = desktop.menu_bar.menus[desktop._project_menu_index].items.copy()
    for ref item in items:
        if item.label == String("Spelling..."):
            found = True
    assert_true(found)

    desktop._open_spelling_dialog()
    assert_true(desktop.spelling_dialog.active)
    var frames = 0
    while desktop.spelling_dialog.scan.active and frames < 500:
        desktop.spelling_dialog.tick(desktop.speller)
        frames += 1
    desktop.spelling_dialog.tick(desktop.speller)
    var row = -1
    for rank in range(len(desktop.spelling_dialog.order)):
        var w = desktop.spelling_dialog.scan.words[desktop.spelling_dialog.order[rank]]
        if w.key == String("zorblyfrax"):
            row = rank
            assert_equal(w.count, 2)
    assert_true(row >= 0)
    # Select it and press "Add to Project" — through the Desktop's
    # declarative routing, as any projector reports them.
    assert_equal(desktop.ui_surface(), String("spelling"))
    _ = desktop.ui_apply(String("spelling"), [
        ui_set(String("words"), String(row)), ui_act(String("project")),
    ])
    assert_true(desktop.speller.check_word(String("zorblyfrax")))
    var dictionary_text = read_file(root + String("/.turbokod/dictionary.txt"))
    assert_true(String("zorblyfrax") in dictionary_text)
    for ref source_index in desktop.spelling_dialog.order:
        assert_true(
            desktop.spelling_dialog.scan.words[source_index].key
                != String("zorblyfrax"),
        )
    _ = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)
    assert_false(desktop.spelling_dialog.active)
    desktop.shutdown()
    _rm_rf(root)


def test_shutdown_stops_the_search_subprocesses() raises:
    """Find in Project / Find Symbol each stream an ``rg`` child; a
    window closed mid-search used to leave it running with our three
    descriptors held, since ``shutdown`` never cancelled either runner.
    """
    var root = _temp_path(String("_shutdown_rg"))
    _rm_rf(root)
    _ensure_dir(root)
    for number in range(50):
        assert_true(write_file(
            root + String("/m") + String(number) + String(".py"),
            String("class Interface:\n    pass\n"),
        ))
    var desktop = Desktop()
    assert_true(desktop.project_find._runner.start(
        root, String("Interface"), String(""), String(""), SearchOptions(),
    ))
    assert_true(desktop.project_find._runner.is_active())
    var find_pid = desktop.project_find._runner.stream.process.pid
    assert_true(desktop.find_symbol.runner.start(String("interface"), root))
    assert_true(desktop.find_symbol.runner.is_active())
    var symbol_pid = desktop.find_symbol.runner.stream.process.pid
    desktop.shutdown()
    assert_false(desktop.project_find._runner.is_active())
    assert_true(Int(kill_pid(find_pid, Int32(0))) != 0)
    assert_false(desktop.find_symbol.runner.is_active())
    assert_true(Int(kill_pid(symbol_pid, Int32(0))) != 0)
    _rm_rf(root)


def test_desktop_confirm_dialog_cancel_clears_pending_action() raises:
    var desktop = Desktop()
    desktop._pending_action = String("lsp:install")
    desktop._pending_arg = String("rust")
    desktop.confirm_dialog.open(String("Install rust LSP?"), String("Install"))
    _ = desktop.handle_event(
        Event.key_event(UInt32(ord("c"))), Rect(0, 0, 80, 24),
    )
    assert_false(desktop.confirm_dialog.active)
    assert_equal(desktop._pending_action, String(""))
    assert_equal(desktop._pending_arg, String(""))
    # Install runner stays idle — user cancelled.
    assert_false(desktop.install_runner.is_active())


def test_view_states_are_capped_least_recently_used_first() raises:
    """The remembered per-file view states are bounded.

    Nothing used to cap this list: it grew one entry per *distinct file
    ever opened* in the project, held in memory and re-encoded into
    ``view_states.json`` on the paint cadence — so browsing a big repo
    grew both without limit, and made the change-detection encode more
    expensive with every file visited.

    Ordering is least-recently-used first, so the trim drops from the
    front and a file the user keeps returning to survives an arbitrary
    amount of browsing in between.
    """
    var root = _temp_path(String("_vs_test_cap"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var desktop = Desktop()
    desktop.open_project(root)
    assert_true(desktop.project)
    var overflow = 50
    for number in range(_VIEW_STATES_MAX + overflow):
        desktop._view_states.append(StoredViewState(
            root + String("/f") + String(number) + String(".txt"), number, 0, 0, 0,
        ))
    # Reopening f0 is a "use", so it moves to the back and survives the
    # trim, although 549 entries were appended after it.
    desktop._touch_view_state(desktop._find_view_state(root + String("/f0.txt")))
    # The save path is where the trim is wired in.
    desktop._save_view_states_if_changed()
    assert_equal(len(desktop._view_states), _VIEW_STATES_MAX)
    assert_equal(
        desktop._view_states[len(desktop._view_states) - 1].path,
        root + String("/f0.txt"),
    )
    # f1..f50 were the least recently used and went; f51 stayed.
    assert_equal(desktop._find_view_state(root + String("/f1.txt")), -1)
    assert_equal(desktop._find_view_state(root + String("/f50.txt")), -1)
    assert_true(desktop._find_view_state(root + String("/f51.txt")) >= 0)
    desktop.shutdown()
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_fullscreen_modal_paint_is_covered_by_the_modal() raises:
    """``Desktop.paint`` skips the workspace beneath a fullscreen modal,
    which is only sound while the modal really covers every cell.

    Painting it anyway cost ~10 ms a frame with an editor open — the
    editor body and its highlights, the file tree, the panes, the
    chrome, all invisible — which is what backed the event queue up
    under a trackpad flick. This pins the precondition: a full
    ``Desktop.paint`` with the modal up must be cell-for-cell identical
    to the modal painting alone onto a cleared canvas. A modal added to
    ``_fullscreen_modal_active`` that leaves a gap fails here."""
    var desktop = Desktop()
    desktop.windows.add(
        Window.from_file(
            String("desktop.mojo"), Rect(0, 1, _SCREEN.width(), 20),
            String("src/turbokod/desktop.mojo"),
        )
    )
    var full = Canvas(_SCREEN.width(), _SCREEN.height())
    var only = Canvas(_SCREEN.width(), _SCREEN.height())
    # Local changes: point it at this checkout so it has real content.
    desktop.local_changes.open(String("."))
    assert_true(desktop.local_changes.active)
    full.clear(default_attr())
    desktop.paint(full, _SCREEN)
    only.clear(default_attr())
    desktop.local_changes.paint(only, _SCREEN, desktop.grammar_registry)
    _assert_same_cells(full, only)
    desktop.local_changes.close()


def _assert_same_cells(imm a: Canvas, imm b: Canvas) raises:
    assert_equal(len(a.cells), len(b.cells))
    for cell_index in range(len(a.cells)):
        assert_equal(a.cells[cell_index].glyph, b.cells[cell_index].glyph)
        assert_equal(Int(a.cells[cell_index].attr.fg), Int(b.cells[cell_index].attr.fg))
        assert_equal(Int(a.cells[cell_index].attr.bg), Int(b.cells[cell_index].attr.bg))
        assert_equal(Int(a.cells[cell_index].attr.style), Int(b.cells[cell_index].attr.style))


def test_clamp_scroll_still_pulls_back_a_widened_window() raises:
    """The per-frame ``clamp_scroll`` skips its horizontal work at
    ``scroll_x == 0`` — where every step of it is provably a no-op, but
    ``longest_line_width`` walks the whole buffer to get there (3.2 ms a
    frame on a 14k-line file, and ``fit_into`` runs it for every editor
    every frame).

    The case the skip must not break is the one it exists for: scrolled
    right in a narrow window, then widened until the text fits."""
    var e = Editor()
    # Long line first: the re-snap step reads the *cursor* row, so a
    # short row 0 would collapse scroll_x on its own and the clamp
    # under test wouldn't be what moved it.
    e.buffer = TextBuffer(("x" * 200) + String("\nshort\n"))
    var narrow = Rect(0, 0, 40, 10)
    e.scroll_x = 150
    e.clamp_scroll(narrow)
    assert_equal(e.scroll_x, 150)      # still in range while narrow
    # Wide enough for the whole longest line: scroll_x has nowhere to go.
    var wide = Rect(0, 0, 400, 10)
    e.clamp_scroll(wide)
    assert_equal(e.scroll_x, 0)
    # And an already-zero scroll stays zero (the skipped path).
    e.clamp_scroll(narrow)
    assert_equal(e.scroll_x, 0)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
