"""Tasks: git worktrees as tasks (``worktree.mojo``), the registry their
Desktops share (``task_registry.mojo``), and the Tasks panel."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.desktop import Desktop
from turbokod.file_io import join_path, stat_file, write_file
from turbokod.canvas import Canvas
from turbokod.colors import Attr, LIGHT_GREEN, PANE_BG, PANE_FG
from turbokod.geometry import Point, Rect
from turbokod.list_box import list_row_attr
from turbokod.posix import monotonic_ms, sleep_ms
from turbokod.lsp import capture_command
from turbokod.posix import realpath_or_self
from turbokod.string_utils import string_list
from turbokod.tasks_pane import PANE_UI_TASKS, TaskRow, TasksPane
from turbokod.canvas import HOST_UI
from turbokod.ui_grid import UIEvent
from turbokod.events import Event, KEY_DOWN, KEY_ENTER, MOUSE_BUTTON_LEFT
from turbokod.task_registry import (
    TaskClaude, TaskOp, TaskRegistry, TaskSummary, new_task_registry,
    registry_at,
)
from turbokod.project_tabs import current_project_tab, project_tabs
from support import _canvas_row
from turbokod.worktree import (
    list_worktrees, main_worktree_of, new_task_script, parse_worktree_list,
    project_of, remove_task_argv, task_losses, task_main_of, task_slug,
    task_worktree_path,
    tasks_dir,
)
from support import _ensure_dir, _rm_rf, _run_git, _temp_path, setup_test_env


def test_parse_worktree_list() raises:
    var text = String(
        "worktree /src/app\nHEAD aaaa\nbranch refs/heads/master\n\n"
        "worktree /src/app.tasks/fix-login\nHEAD bbbb\n"
        "branch refs/heads/fix/login\n\n"
        "worktree /src/app.tasks/old\nHEAD cccc\ndetached\n"
        "prunable gitdir file points to non-existent location\n\n"
    )
    var trees = parse_worktree_list(text)
    assert_equal(len(trees), 3)
    assert_equal(trees[0].path, String("/src/app"))
    assert_equal(trees[0].branch, String("master"))
    assert_equal(trees[1].branch, String("fix/login"))
    assert_equal(trees[1].name(), String("fix/login"))
    assert_equal(trees[1].head, String("bbbb"))
    assert_equal(trees[2].branch, String(""))
    assert_equal(trees[2].name(), String("old"))
    assert_true(trees[2].prunable)
    assert_false(trees[0].prunable)


def test_parse_worktree_list_without_trailing_blank_line() raises:
    var trees = parse_worktree_list(String("worktree /a\nHEAD 1\nbare"))
    assert_equal(len(trees), 1)
    assert_true(trees[0].bare)


def test_task_slug() raises:
    assert_equal(task_slug(String("Fix the login bug")), String("fix-the-login-bug"))
    assert_equal(task_slug(String("  PROJ-123: Crash!! ")), String("proj-123-crash"))
    assert_equal(task_slug(String("fix/login")), String("fix/login"))
    assert_equal(task_slug(String("..a..b//c/.")), String("a.b/c"))
    assert_equal(task_slug(String("åäö")), String(""))
    assert_equal(task_slug(String("v1.2 release")), String("v1.2-release"))


def test_task_paths() raises:
    assert_equal(tasks_dir(String("/src/app")), String("/src/app.tasks"))
    assert_equal(
        task_worktree_path(String("/src/app"), String("fix/login")),
        String("/src/app.tasks/fix-login"),
    )


def test_registry_publish_find_forget() raises:
    var r = TaskRegistry()
    var a = r.new_owner()
    var b = r.new_owner()
    assert_true(a != b)
    r.publish(TaskSummary(String("/x"), a, TaskClaude.working, 2, True, 0))
    r.publish(TaskSummary(String("/y"), b, TaskClaude.none, 0, False, 1))
    # An owner that switches projects replaces its own entry.
    r.publish(TaskSummary(String("/z"), a, TaskClaude.idle, 0, False, 0))
    assert_false(Bool(r.find(String("/x"))))
    assert_true(r.find(String("/z")).value().claude == TaskClaude.idle)
    assert_equal(r.find(String("/y")).value().unpushed, 1)
    r.forget(b)
    assert_false(Bool(r.find(String("/y"))))
    assert_equal(len(r.summaries), 1)


def test_registry_requests_and_starts() raises:
    var r = TaskRegistry()
    r.request(TaskOp.show, String("/a"))
    r.request(TaskOp.show, String("/b"))
    # A newer request for the same path replaces the older one.
    r.request(TaskOp.close, String("/a"))
    var first = r.take_request().value().copy()
    assert_equal(first.path, String("/b"))
    var second = r.take_request().value().copy()
    assert_true(second.op == TaskOp.close)
    assert_false(Bool(r.take_request()))
    r.set_start(String("/a"), String("claude 'hi'"))
    assert_equal(r.take_start(String("/b")), String(""))
    assert_equal(r.take_start(String("/a")), String("claude 'hi'"))
    assert_equal(r.take_start(String("/a")), String(""))


def _row(path: String, current: Bool) -> TaskRow:
    return TaskRow(path, path, False, current, True, TaskClaude.none, 0, False, 0)


def test_tasks_pane_selection_returns_to_own_task_after_a_switch() raises:
    """Switching from the panel leaves this pane's selection on its own
    task, so it doesn't show the clicked row highlighted when it's back
    on screen; arrowing without Enter still moves it."""
    var pane = TasksPane()
    pane.open()
    pane.focused = True
    var rows = List[TaskRow]()
    rows.append(_row(String("/a"), False))
    rows.append(_row(String("/b"), True))
    rows.append(_row(String("/c"), False))
    pane.set_rows(rows^)
    assert_equal(pane.selected(), 1)
    _ = pane.handle_key(Event.key_event(KEY_DOWN))
    assert_equal(pane.selected(), 2)
    _ = pane.handle_key(Event.key_event(KEY_ENTER))
    assert_equal(pane.take_switch(), String("/c"))
    assert_equal(pane.selected(), 1)
    # Switched in place: the current task moved, and the selection with it.
    var after = List[TaskRow]()
    after.append(_row(String("/a"), False))
    after.append(_row(String("/b"), False))
    after.append(_row(String("/c"), True))
    pane.set_rows(after^)
    assert_equal(pane.selected(), 2)


def test_tasks_pane_is_a_list_box() raises:
    """The body is a declarative list: in cells, the framework list's
    selection bar, the status as its detail column, and one click on a row
    switches to it."""
    var pane = TasksPane()
    pane.open()
    pane.focused = True
    var rows = List[TaskRow]()
    rows.append(TaskRow(
        String("/a"), String("app"), True, False, True, TaskClaude.working,
        0, False, 0,
    ))
    rows.append(_row(String("/b"), True))
    pane.set_rows(rows^)
    var canvas = Canvas(30, 6)
    var panel = Rect(0, 0, 30, 6)
    pane.paint(canvas, panel)
    var body = pane._bounds
    assert_false(body.is_empty())
    var y = body.a.y
    var line = String("")
    for x in range(body.a.x, body.b.x):
        line += canvas.get(x, y).glyph
    assert_true(line.startswith("   app (main)"))
    assert_true(String(line.rstrip()).endswith("working"))
    # The status is colored by what its Claude does.
    var at = line.find("working").or_else(-1)
    assert_equal(canvas.get(body.a.x + at, y).attr.fg, LIGHT_GREEN)
    # Row 1 is this Desktop's task, selected: the list's selection bar.
    var selection = canvas.get(body.b.x - 1, y + 1).attr
    var want = list_row_attr(True, True, Attr(PANE_FG, PANE_BG))
    assert_equal(selection.fg, want.fg)
    assert_equal(selection.bg, want.bg)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(body.a.x + 3, y), MOUSE_BUTTON_LEFT), panel,
    )
    assert_equal(pane.take_switch(), String("/a"))
    assert_equal(pane.selected(), 1)


def test_tasks_pane_body_is_host_drawn_in_the_native_looks() raises:
    """With host widgets on (the macOS-style and Mac OS 9 looks) the body
    is a ``ui`` host item over blank cells, and what the native list
    reports goes through the same ``ui_set`` / ``ui_act``."""
    var pane = TasksPane()
    pane.open()
    var rows = List[TaskRow]()
    rows.append(_row(String("/a"), False))
    rows.append(_row(String("/b"), True))
    pane.set_rows(rows^)
    var canvas = Canvas(30, 6)
    canvas.host_draws_chrome = True
    pane.paint(canvas, Rect(0, 0, 30, 6))
    assert_equal(len(canvas.host_items), 1)
    assert_equal(canvas.host_items[0].kind, HOST_UI)
    assert_equal(canvas.host_items[0].tag, PANE_UI_TASKS)
    var tree = pane.ui()
    assert_equal(tree.children[0].count, 2)
    assert_equal(tree.children[0].number, 1)
    pane.ui_set(String("tasks"), String("0"))
    pane.ui_act(String("open"))
    assert_equal(pane.take_switch(), String("/a"))
    assert_equal(pane.selected(), 1)


def _make_repo(dir: String) raises:
    _rm_rf(dir)
    _ensure_dir(dir)
    _ = _run_git(dir, string_list(String("init"), String("-q"), String("-b"), String("master")))
    _ = _run_git(dir, string_list(String("config"), String("user.email"), String("t@example.com")))
    _ = _run_git(dir, string_list(String("config"), String("user.name"), String("T")))
    _ = write_file(join_path(dir, String("a.txt")), String("one\n"))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("init")))


def test_new_task_script_makes_worktree_and_runs_setup_hook() raises:
    var base = _temp_path(String("_tasks"))
    _rm_rf(base)
    _ensure_dir(base)
    base = realpath_or_self(base)
    var main = join_path(base, String("app"))
    _make_repo(main)
    # An untracked hook in the main checkout runs in the new worktree,
    # with the main checkout as $1.
    _ensure_dir(join_path(main, String(".turbokod")))
    _ = write_file(
        join_path(main, String(".turbokod/worktree-setup.sh")),
        String("echo \"$1\" > from-hook.txt\n"),
    )
    var path = task_worktree_path(main, String("fix/it's"))
    var result = capture_command(string_list(
        String("sh"), String("-c"),
        new_task_script(main, path, String("fix/it's")),
    ))
    assert_equal(Int(result.status), 0)
    assert_true(stat_file(join_path(path, String("a.txt"))).ok)
    var hook_out = capture_command(string_list(
        String("cat"), join_path(path, String("from-hook.txt")),
    )).stdout
    assert_equal(String(hook_out.strip()), main)
    var trees = list_worktrees(path)
    assert_equal(len(trees), 2)
    assert_equal(trees[0].path, main)
    assert_equal(trees[1].path, path)
    assert_equal(trees[1].branch, String("fix/it's"))
    assert_equal(main_worktree_of(path), main)
    # Without git: a task's .git file names its repository.
    assert_equal(task_main_of(path).value(), main)
    assert_false(Bool(task_main_of(main)))
    assert_false(Bool(task_main_of(base)))
    assert_equal(project_of(path), main)
    assert_equal(project_of(main), main)
    # A fresh task has only the hook's file to lose; then an edit and a
    # commit.
    var l0 = task_losses(path, String("fix/it's"))
    assert_equal(l0.changed, 1)
    assert_equal(l0.unpushed, 0)
    _ = write_file(join_path(path, String("b.txt")), String("new\n"))
    var l1 = task_losses(path, String("fix/it's"))
    assert_equal(l1.changed, 2)  # b.txt and from-hook.txt
    _ = _run_git(path, string_list(String("add"), String("b.txt")))
    _ = _run_git(path, string_list(String("commit"), String("-qm"), String("b")))
    var l2 = task_losses(path, String("fix/it's"))
    assert_equal(l2.unpushed, 1)
    assert_equal(l2.describe(), String("1 uncommitted change and 1 unpushed commit"))
    # Removing it leaves the branch.
    var removal = capture_command(remove_task_argv(main, path))
    assert_equal(Int(removal.status), 0)
    assert_false(stat_file(path).ok)
    assert_equal(len(list_worktrees(main)), 1)
    assert_equal(_run_git(main, string_list(
        String("rev-parse"), String("--verify"), String("--quiet"),
        String("refs/heads/fix/it's"),
    )), 0)
    # Making the task again checks the existing branch out.
    var again = capture_command(string_list(
        String("sh"), String("-c"),
        new_task_script(main, path, String("fix/it's")),
    ))
    assert_equal(Int(again.status), 0)
    assert_true(stat_file(join_path(path, String("b.txt"))).ok)
    _rm_rf(base)


def _tick_until_idle(mut desktop: Desktop) raises:
    """Tick ``desktop`` until its task runner is done (20 s at most)."""
    var screen = Rect(0, 0, 120, 40)
    var deadline = monotonic_ms() + 20000
    desktop.tasks_tick(screen)
    while desktop.task_runner.is_active():
        assert_true(monotonic_ms() < deadline)
        sleep_ms(10)
        desktop.tasks_tick(screen)
    desktop.tasks_tick(screen)


def test_desktop_makes_switches_and_removes_a_task_in_place() raises:
    """With no host registry, a new task is made, switched to in place
    with its first terminal running the task command and prompt, listed
    in the Tasks panel, and removed again — which leaves it for the main
    checkout first."""
    var base = _temp_path(String("_desk_tasks"))
    _rm_rf(base)
    _ensure_dir(base)
    base = realpath_or_self(base)
    var main = join_path(base, String("app"))
    _make_repo(main)
    var desktop = Desktop()
    desktop.config.terminal_tmux = False
    desktop.config.task_command = String("true")
    desktop.open_project(main)
    desktop.open_new_task_dialog()
    assert_true(desktop.new_task_dialog.active)
    desktop.new_task_dialog.ui_set(String("name"), String("Fix it"))
    desktop.new_task_dialog.ui_set(String("prompt"), String("don't panic"))
    desktop.new_task_dialog.ui_act(String("ok"))
    assert_true(desktop.new_task_dialog.submitted)
    desktop._on_new_task_submit()
    assert_false(desktop.new_task_dialog.active)
    _tick_until_idle(desktop)
    var path = join_path(base, String("app.tasks/fix-it"))
    assert_equal(desktop.project.value(), path)
    assert_equal(len(desktop.terminal_panes), 1)
    assert_equal(
        desktop.terminal_panes[0].startup_command, String("true 'don'\\''t panic'"),
    )
    assert_equal(desktop.task_group(), main)
    # The Project menu lists the repository, not the task, and the task
    # isn't recorded as a recent project.
    var listed = desktop._project_menu_paths()
    assert_true(main in listed)
    assert_false(path in listed)
    assert_false(path in desktop.config.recent_projects)
    # The panel lists both, the task as the current one.
    desktop.toggle_tasks_pane()
    assert_true(desktop.tasks_pane.visible)
    assert_equal(len(desktop.tasks_pane.rows), 2)
    assert_true(desktop.tasks_pane.rows[0].is_main)
    assert_false(desktop.tasks_pane.rows[0].current)
    assert_equal(desktop.tasks_pane.rows[1].name, String("fix-it"))
    assert_true(desktop.tasks_pane.rows[1].current)
    assert_true(desktop.tasks_pane.rows[1].live)
    # The native looks get the body through the pane-UI dispatch; a
    # scroll report leaves the focus alone, a selection takes it.
    assert_true(Bool(desktop.pane_ui_tree(PANE_UI_TASKS)))
    assert_false(Bool(desktop.pane_ui_tree(PANE_UI_TASKS + 99)))
    desktop.tasks_pane.focused = False
    var scrolled = List[UIEvent]()
    scrolled.append(UIEvent(False, String("tasks@top"), String("0")))
    desktop.pane_ui_apply(PANE_UI_TASKS, scrolled)
    assert_false(desktop.tasks_pane.focused)
    var picked = List[UIEvent]()
    picked.append(UIEvent(False, String("tasks"), String("0")))
    desktop.pane_ui_apply(PANE_UI_TASKS, picked)
    assert_true(desktop.tasks_pane.focused)
    assert_equal(desktop.tasks_pane.selected(), 0)
    desktop.tasks_pane.ui_set(String("tasks"), String("1"))
    # Making the same task again is refused before anything runs.
    desktop.open_new_task_dialog()
    desktop.new_task_dialog.ui_set(String("name"), String("fix it"))
    desktop.new_task_dialog.ui_act(String("ok"))
    assert_false(desktop.new_task_dialog.submitted)
    assert_true(desktop.new_task_dialog.error.endswith(String("already exists.")))
    desktop.new_task_dialog.ui_act(String("cancel"))
    # Removing the task on screen: confirm, then it goes back to main.
    desktop.tasks_pane.request_remove_selected()
    desktop.tasks_tick(Rect(0, 0, 120, 40))
    assert_true(desktop.confirm_dialog.active)
    desktop.confirm_dialog.confirmed = True
    _ = desktop._on_confirm_submit()
    assert_equal(desktop.project.value(), main)
    _tick_until_idle(desktop)
    assert_false(stat_file(path).ok)
    assert_equal(len(list_worktrees(main)), 1)
    desktop.shutdown()
    _rm_rf(base)


def test_project_tabs_group_a_repository_and_name_the_task_on_show() raises:
    """One tab per repository (its tasks share it, showing the one last in
    front), one per project outside one, one per window with no project;
    folders of one name told apart by their parents."""
    var s = List[TaskSummary]()
    s.append(TaskSummary(
        String("/src/r"), 1, TaskClaude.none, 0, False, 0, String("/src/r"),
        String(""), 5,
    ))
    s.append(TaskSummary(
        String("/src/r.tasks/fix"), 2, TaskClaude.blocked, 0, False, 0,
        String("/src/r"), String(""), 9,
    ))
    s.append(TaskSummary(
        String("/src/p"), 3, TaskClaude.none, 0, False, 0, String(""),
        String(""), 1,
    ))
    s.append(TaskSummary(
        String(""), 4, TaskClaude.none, 1, False, 0, String(""),
        String("notes.txt"), 0,
    ))
    s.append(TaskSummary(
        String("/a/app"), 5, TaskClaude.none, 0, False, 0, String("/a/app"),
    ))
    s.append(TaskSummary(
        String("/b/app"), 6, TaskClaude.none, 0, False, 0, String("/b/app"),
    ))
    var tabs = project_tabs(s, 3)
    assert_equal(len(tabs), 5)
    assert_equal(tabs[0].key, String("/src/r"))
    assert_equal(tabs[0].show_path, String("/src/r.tasks/fix"))
    assert_equal(tabs[0].title, String("r · fix"))
    assert_true(tabs[0].attention)
    assert_equal(tabs[1].title, String("p"))
    assert_true(tabs[1].current)
    assert_false(tabs[1].attention)
    assert_equal(current_project_tab(tabs), 1)
    assert_equal(tabs[2].title, String("notes.txt"))
    assert_equal(tabs[2].show_path, String("#4"))
    assert_true(tabs[2].attention)
    assert_equal(tabs[3].title, String("app (a)"))
    assert_equal(tabs[4].title, String("app (b)"))
    # Asked from the main checkout, its tab shows the main checkout.
    var from_main = project_tabs(s, 1)
    assert_equal(from_main[0].show_path, String("/src/r"))
    assert_equal(from_main[0].title, String("r"))
    assert_true(from_main[0].current)
    # A blank no-project window is Untitled.
    var blank = List[TaskSummary]()
    blank.append(TaskSummary(String(""), 7, TaskClaude.none, 0, False, 0))
    assert_equal(project_tabs(blank, 7)[0].title, String("Untitled"))


def test_project_tabs_row_shows_and_switches_through_the_registry() raises:
    """In the Turbo Vision look the project tabs are cells on the grid's
    top row; a click asks the host, through the shared registry, to show
    the tab's Desktop. Off, or without a host registry, there is no row."""
    var base = _temp_path(String("_ptabs"))
    _rm_rf(base)
    _ensure_dir(base)
    base = realpath_or_self(base)
    var pa = join_path(base, String("alpha"))
    var beta_path = join_path(base, String("beta"))
    _ensure_dir(pa)
    _ensure_dir(beta_path)
    var screen = Rect(0, 0, 80, 24)
    var lone = Desktop()
    lone.host_owns_menu = True
    lone.config.project_tabs = True
    # No host registry: one project per process, no tabs.
    assert_false(lone.project_tabs_on())
    assert_equal(lone._top_rows(), 0)
    lone.shutdown()
    var reg = new_task_registry()
    var a = Desktop()
    var b = Desktop()
    a.config.terminal_tmux = False
    b.config.terminal_tmux = False
    a.set_task_registry(reg)
    b.set_task_registry(reg)
    a.host_owns_menu = True
    b.host_owns_menu = True
    a.open_project(pa)
    b.open_project(beta_path)
    a.tasks_tick(screen)
    b.tasks_tick(screen)
    assert_false(a.project_tabs_on())
    assert_equal(len(a.project_tab_list()), 0)
    a.config.project_tabs = True
    assert_true(a.project_tabs_on())
    assert_true(a.tv_frame())
    assert_equal(a._top_rows(), 1)
    var tabs = a.project_tab_list()
    assert_equal(len(tabs), 2)
    assert_equal(tabs[0].title, String("alpha"))
    assert_true(tabs[0].current)
    assert_equal(tabs[1].title, String("beta"))
    assert_equal(a.project_tab_key(), pa)
    var canvas = Canvas(screen.width(), screen.height())
    a.paint(canvas, screen)
    var row = _canvas_row(canvas, 0, 0, 20)
    assert_true(String(" alpha ") in row)
    assert_true(String(" beta ") in row)
    # A click on the current tab does nothing; on the other, the host is
    # asked to show it.
    _ = a.handle_event(Event.mouse_event(
        Point(3, 0), MOUSE_BUTTON_LEFT, pressed=True, motion=False,
    ), screen)
    assert_false(Bool(registry_at(reg)[].take_request()))
    var x = row.find(String("beta")).or_else(-1)
    assert_true(x > 0)
    _ = a.handle_event(Event.mouse_event(
        Point(x, 0), MOUSE_BUTTON_LEFT, pressed=True, motion=False,
    ), screen)
    var request = registry_at(reg)[].take_request()
    assert_true(Bool(request))
    assert_true(request.value().op == TaskOp.show)
    assert_equal(request.value().path, beta_path)
    # A window with no project is a tab of its own, named by its owner.
    b.close_project()
    b.tasks_tick(screen)
    tabs = a.project_tab_list()
    assert_equal(len(tabs), 2)
    assert_true(tabs[1].show_path.startswith(String("#")))
    assert_equal(tabs[1].show_path, b.project_tab_key())
    a.shutdown()
    b.shutdown()
    _rm_rf(base)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
