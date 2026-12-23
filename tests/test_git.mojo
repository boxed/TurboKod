"""Git: diffs, three-way merge, local changes, review mode.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.collections.optional import Optional
from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas
from turbokod.review_mode import ReviewMode
from turbokod.colors import (
    Attr, BLACK, BLUE, LIGHT_BLUE, LIGHT_GRAY, LIGHT_RED, RED,
    STYLE_UNDERLINE, EDITOR_BG, SYN_IDENT,
    SYN_KEYWORD, DIFF_ADD_BG, DIFF_REM_BG, DIFF_ADD_EMPH, DIFF_REM_EMPH,
    FG_TRUECOLOR, BG_TRUECOLOR
)
from turbokod.theme import built_in_themes
from turbokod.diff import (
    OP_DELETE, OP_EQUAL, OP_INSERT, DIFF_ROW_ADDED, DIFF_ROW_CONTEXT, DIFF_ROW_REMOVED, DiffRow, MergeRegion,
    build_diff_rows, diff3_merge,
    diff3_regions, diff_lines, diff_row_emphasis, diff_row_line_label,
    diff_row_partner, intraline_ranges, unified_diff
)
from turbokod.editor import (
    Editor, TextBuffer, _split_buffer_lines, _split_lines_sharing,
)
from turbokod.view_state_store import StoredViewState
from turbokod.desktop import DOCK_FILE_TREE, Desktop, EDITOR_COPY, EDITOR_CUT
from turbokod.file_io import delete_path, join_path, read_file, stat_file, write_file
from turbokod.git_blame import (
    BlameLine, BlameTable, format_commit_time, parse_blame_porcelain,
    tz_offset_seconds,
)
from turbokod.git_changes import (
    FILE_CHANGE_CHANGED, FILE_CHANGE_CREATED, FILE_CHANGE_DELETED,
    GIT_CHANGE_ADDED, GIT_CHANGE_MODIFIED, GIT_CHANGE_NONE,
    changed_paths_between, diff_buffer_against_head, diff_buffer_marks,
    git_head_sha, parse_name_status_z
)
from turbokod.local_changes import (
    LocalChanges, RightPanel, build_minimal_patch, _emit_info,
    _populate_diff_panel, _LINE_CONTEXT, _BURST_GAP_MS, _SETTLE_MS,
    _GITOP_BRANCH_DELETE, _GITOP_CHECKOUT,
    _GITOP_MERGE, _GITOP_NONE, _GITOP_PULL, _GITOP_PUSH, _GITOP_REBASE,
    _OVERLAY_DELETE_BRANCH_CONFIRM, _OVERLAY_DELETE_REMOTE_TYPED,
    _GITOP_REMOTE_BRANCH_DELETE, _GITOP_REWORD, _OVERLAY_EDIT_MSG,
    _OVERLAY_MERGE_CHOICE, _OVERLAY_NONE, _OVERLAY_REMOTE_PICK,
    _OVERLAY_OUTPUT, _OVERLAY_STATUS,
    _PANE_BRANCHES, _PANE_COMMITS, _PANE_FILES, _PANE_RIGHT_STAGED,
    _PANE_RIGHT_INFO, _PANE_RIGHT_UNSTAGED, _LINE_ADD, _LINE_INFO, _LINE_REM
)
from turbokod.git_output import (
    GIT_OUT_BRANCH_DELETE, GIT_OUT_CHECKOUT, GIT_OUT_COMMIT, GIT_OUT_MERGE,
    GIT_OUT_OTHER, GIT_OUT_PULL, GIT_OUT_PUSH, GIT_OUT_REBASE,
    GitOutputMatcher, GitOutputMatchers, complete_lines,
)
from turbokod.project import GitignoreMatcher
from turbokod.string_utils import (
    display_columns, split_lines, split_lines_no_trailing, starts_with,
    string_list,
)
from turbokod.lsp import capture_command
from turbokod.git_changes import (
    GitBranch, GitCommit, GitStateMtimes, apply_patch_to_index,
    branch_is_merged, create_reworded_commit, current_branch_name, fetch_commit_message, fetch_commit_show,
    fetch_file_history, fetch_git_branches, fetch_git_commits,
    fetch_git_remote_branches,
    fetch_git_status, fetch_merged_commits, format_age, git_state_mtimes,
    github_compare_url, github_repo_web_url,
    has_merge_between, head_short_sha, main_line_branch, stage_file,
    unstage_file
)
from turbokod.highlight import (
    GrammarRegistry, Highlight, highlight_for_extension,
    highlight_decorator_attr, highlight_ident_attr, highlight_string_attr
)
from turbokod.onig import onig_global_init, onig_tracked_count
from turbokod.posix import (
    kill_pid, monotonic_ms, sleep_ms, wall_clock_ms, which,
)
from turbokod.config import WRAP_NONE
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC, KEY_HOME,
    KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_SPACE, KEY_TAB,
    KEY_UP,
    MOD_CTRL,
    MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP
)
from turbokod.geometry import Point, Rect
from turbokod.merge_view import (
    CHOICE_BOTH, CHOICE_DISK, CHOICE_LOCAL, MergeView
)
from turbokod.window import Window

from support import (
    _ensure_dir, _git_capture, _git_out, _key, _rm_rf, _run_git,
    _temp_path, _VIEW, setup_test_env,
)



def _conflict_count(regions: List[MergeRegion]) -> Int:
    var n = 0
    for ref region in regions:
        if region.is_conflict():
            n += 1
    return n


def _single_conflict_view() raises -> MergeView:
    """A MergeView seeded from one conflict: base a/b/c, ours edits b to
    OURS, theirs edits b to THEIRS."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nOURS\nc\n"))
    var theirs = split_lines(String("a\nTHEIRS\nc\n"))
    var regions = diff3_regions(base, ours, theirs)
    var merge_view = MergeView()
    merge_view.open(regions^, 0, String("f.txt"))
    return merge_view^



def _screen_text(canvas: Canvas, screen: Rect) -> String:
    """Every glyph on the canvas, one newline-terminated row per line —
    for tests that only care that some string reached the screen."""
    var out = String("")
    for y in range(screen.height()):
        for x in range(screen.width()):
            out += canvas.get(x, y).glyph
        out += String("\n")
    return out


def _diff_row_text(canvas: Canvas, y: Int, x0: Int, w: Int) -> String:
    """Glyphs of canvas row ``y`` from column ``x0``, trailing spaces stripped."""
    var glyphs = List[String]()
    for x in range(x0, w):
        var cell = canvas.get(x, y)
        if cell.width > 0:
            glyphs.append(cell.glyph)
    var end = len(glyphs)
    while end > 0 and glyphs[end - 1] == String(" "):
        end -= 1
    var out = String("")
    for glyph_index in range(end):
        out = out + glyphs[glyph_index]
    return out


def _diff_gutter_has_digit(canvas: Canvas, y: Int, gutter_w: Int) -> Bool:
    """True if any gutter column [0, gutter_w) on row ``y`` holds a digit."""
    for x in range(gutter_w):
        var bytes = canvas.get(x, y).glyph.as_bytes()
        if len(bytes) == 1 and bytes[0] >= UInt8(0x30) and bytes[0] <= UInt8(0x39):
            return True
    return False


def _diff_row_has_red_bar(canvas: Canvas, y: Int, gutter_w: Int) -> Bool:
    """True if a red change bar (▌, LIGHT_RED) sits in the gutter of row ``y``."""
    for x in range(gutter_w):
        var cell = canvas.get(x, y)
        if cell.glyph == String("▌") and cell.attr.fg == LIGHT_RED:
            return True
    return False


def _join_lines(lines: List[String]) -> String:
    var out = String("")
    for line_index in range(len(lines)):
        if line_index > 0:
            out = out + String("\n")
        out = out + lines[line_index]
    return out


def _diff_editor(before: List[String], after: List[String]) -> Editor:
    """Build a review editor: buffer = after-file, baseline pinned to before
    (so git_change_lines marks added/modified), and the removed lines woven in
    as phantom rows — exactly how ``_review_arm_editor`` sets it up. Phantom
    syntax is left empty (real rows fall through to the SYN_IDENT baseline)."""
    var before_text = _join_lines(before)
    var editor = Editor(_join_lines(after))
    editor.review_mode = True
    editor.read_only = True
    editor.line_numbers = True
    editor.wrap_mode = WRAP_NONE
    editor.git_changes_visible = True
    editor.minimap_visible = False   # keep the right edge clean for assertions
    editor.set_git_head_text(before_text, True)
    editor.set_git_changes(diff_buffer_against_head(before_text, after))
    var n_after = len(after)
    var drows = build_diff_rows(before, after)
    var buckets = List[List[Int]]()
    for _ in range(n_after + 1):
        buckets.append(List[Int]())
    var phantom_text = List[String]()
    var phantom_highlights = List[List[Highlight]]()
    var phantom_emphasis = List[List[Tuple[Int, Int]]]()
    var emphasis_by_row = List[List[Tuple[Int, Int]]]()
    for _ in range(n_after):
        emphasis_by_row.append(List[Tuple[Int, Int]]())
    var emphasis = diff_row_emphasis(drows)
    var partner = diff_row_partner(drows)
    var anchor = List[Int]()
    for _ in range(len(drows)):
        anchor.append(0)
    var next_after = n_after
    for display_row_index in range(len(drows) - 1, -1, -1):
        if drows[display_row_index].kind == DIFF_ROW_REMOVED:
            if partner[display_row_index] >= 0:
                anchor[display_row_index] = drows[partner[display_row_index]].after_row
            else:
                anchor[display_row_index] = next_after
        else:
            next_after = drows[display_row_index].after_row
            anchor[display_row_index] = drows[display_row_index].after_row
    for display_row_index in range(len(drows)):
        if drows[display_row_index].kind == DIFF_ROW_REMOVED:
            var pi = len(phantom_text)
            phantom_text.append(drows[display_row_index].text)
            phantom_highlights.append(List[Highlight]())
            phantom_emphasis.append(emphasis[display_row_index].copy())
            var a = anchor[display_row_index]
            if a < 0:
                a = 0
            if a > n_after:
                a = n_after
            buckets[a].append(pi)
        elif drows[display_row_index].after_row >= 0 and drows[display_row_index].after_row < n_after:
            emphasis_by_row[drows[display_row_index].after_row] = emphasis[display_row_index].copy()
    editor.diff_active = True
    editor.diff_phantom_text = phantom_text^
    editor.diff_phantom_highlights = phantom_highlights^
    editor.diff_phantom_buckets = buckets^
    editor.diff_phantom_emphasis = phantom_emphasis^
    editor.diff_emphasis_by_row = emphasis_by_row^
    return editor^


def _not_a_repo() raises -> String:
    """An empty directory outside any repository. A LocalChanges opened on
    it has nothing to list, and whatever git command a test triggers there
    fails rather than touching a real repo."""
    var dir = _temp_path(String("_not_a_repo"))
    _ensure_dir(dir)
    return dir^


def _local_changes_with_branches() raises -> LocalChanges:
    """A LocalChanges pointed at a non-repo directory with a synthetic
    two-branch list (``main`` current, ``feature-x`` not). Keeps the
    branch-pane key tests off any real repository."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    local_changes.branches.append(
        GitBranch(
            String("main"), String("aaa1111"), String("tip"), True, 0,
            String(""),
        ),
    )
    local_changes.branches.append(
        GitBranch(
            String("feature-x"), String("bbb2222"), String("wip"), False, 0, String(""),
        ),
    )
    local_changes.focus = _PANE_BRANCHES
    return local_changes^


def test_git_view_panes_that_overflow_get_scroll_bars() raises:
    """A pane whose rows don't fit gets the framework scroll bar down its
    right column, and the bar scrolls it; one that fits gets none."""
    var local_changes = _local_changes_with_branches()
    for number in range(40):
        local_changes.branches.append(
            GitBranch(
                String("b") + String(number), String("ccc3333"), String("x"),
                False, 0, String(""),
            ),
        )
    var screen = Rect(0, 0, 100, 30)
    var canvas = Canvas(100, 30)
    var registry = GrammarRegistry()
    local_changes.paint(canvas, screen, registry)
    var bounds = screen
    var body = local_changes._pane_body(_PANE_BRANCHES, bounds)
    assert_false(body.is_empty())
    var x = body.b.x - 1
    assert_equal(canvas.get(x, body.a.y).glyph, String("▲"))
    assert_equal(canvas.get(x, body.b.y - 1).glyph, String("▼"))
    # Commits (none) fits: no bar.
    var commits_body = local_changes._pane_body(_PANE_COMMITS, bounds)
    for y in range(commits_body.a.y, commits_body.b.y):
        assert_false(canvas.get(commits_body.b.x - 1, y).glyph == String("▲"))
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x, body.b.y - 1), MOUSE_BUTTON_LEFT),
        screen, registry,
    )
    assert_equal(local_changes.scroll_branches, 1)
    local_changes.release()


def _local_changes_with_commit_url() raises -> LocalChanges:
    """A LocalChanges showing a synthetic ``git show`` whose message body
    carries a URL. ``_right_key`` is pinned to the commit-pane key so the
    paint / mouse paths' ``_ensure_right_panels`` treats the panel as
    already current instead of re-fetching from ``_not_a_repo()`` and
    wiping it."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    local_changes._populate_commit_info(
        String(
            "commit abc1234\nAuthor: A <a@b.c>\n\n"
            "    Fix per https://example.com/issues/7\n"
        ),
        String(""),
        registry,
    )
    local_changes.focus = _PANE_COMMITS
    local_changes.last_sidebar_focus = _PANE_COMMITS
    local_changes._right_key = local_changes._focus_key()
    return local_changes^


def test_diff3_merge_clean_when_only_ours_changed() raises:
    """If theirs equals base, the merge takes ours unmodified."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nB\nc\n"))
    var theirs = split_lines(String("a\nb\nc\n"))
    var merge = diff3_merge(base, ours, theirs)
    assert_equal(merge.conflicts, 0)
    assert_equal(merge.first_conflict_row, -1)
    assert_equal(len(merge.lines), len(ours))
    for our_line_index in range(len(ours)):
        assert_equal(merge.lines[our_line_index], ours[our_line_index])


def test_diff3_merge_clean_when_only_theirs_changed() raises:
    """Symmetric: if ours equals base, the merge takes theirs."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nb\nc\n"))
    var theirs = split_lines(String("a\nB\nc\n"))
    var merge = diff3_merge(base, ours, theirs)
    assert_equal(merge.conflicts, 0)
    for their_line_index in range(len(theirs)):
        assert_equal(merge.lines[their_line_index], theirs[their_line_index])


def test_diff3_merge_clean_when_changes_disjoint() raises:
    """Both sides changed, but in different regions — auto-merges."""
    var base = split_lines(String("a\nb\nc\nd\ne\n"))
    var ours = split_lines(String("A\nb\nc\nd\ne\n"))
    var theirs = split_lines(String("a\nb\nc\nd\nE\n"))
    var merge = diff3_merge(base, ours, theirs)
    assert_equal(merge.conflicts, 0)
    var want = split_lines(String("A\nb\nc\nd\nE\n"))
    assert_equal(len(merge.lines), len(want))
    for expected_index in range(len(want)):
        assert_equal(merge.lines[expected_index], want[expected_index])


def test_diff3_merge_identical_changes_dont_conflict() raises:
    """When both sides edit the same region to the same result, take it."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nB\nc\n"))
    var theirs = split_lines(String("a\nB\nc\n"))
    var merge = diff3_merge(base, ours, theirs)
    assert_equal(merge.conflicts, 0)
    var want = split_lines(String("a\nB\nc\n"))
    for expected_index in range(len(want)):
        assert_equal(merge.lines[expected_index], want[expected_index])


def test_diff3_merge_conflict_when_both_edit_same_line() raises:
    """Same base line, two different changes → conflict markers."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nOURS\nc\n"))
    var theirs = split_lines(String("a\nTHEIRS\nc\n"))
    var merge = diff3_merge(base, ours, theirs,
        String("local"), String("disk"))
    assert_equal(merge.conflicts, 1)
    assert_true(merge.first_conflict_row >= 0)
    # The marker block must be present in order.
    var saw_open = False
    var saw_eq = False
    var saw_close = False
    var open_index = -1
    var equals_index = -1
    var close_index = -1
    for line_index in range(len(merge.lines)):
        if merge.lines[line_index] == String("<<<<<<< local"):
            saw_open = True
            open_index = line_index
        elif merge.lines[line_index] == String("======="):
            saw_eq = True
            equals_index = line_index
        elif merge.lines[line_index] == String(">>>>>>> disk"):
            saw_close = True
            close_index = line_index
    assert_true(saw_open)
    assert_true(saw_eq)
    assert_true(saw_close)
    assert_true(open_index < equals_index)
    assert_true(equals_index < close_index)
    assert_equal(merge.first_conflict_row, open_index)


def test_diff3_regions_all_stable_when_only_ours_changed() raises:
    """Only ours diverged from base → one STABLE region == ours, no
    conflicts."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nB\nc\n"))
    var theirs = split_lines(String("a\nb\nc\n"))
    var regions = diff3_regions(base, ours, theirs)
    assert_equal(_conflict_count(regions), 0)
    # Reassemble the stable text and compare to ours.
    var got = List[String]()
    for ref region in regions:
        assert_false(region.is_conflict())
        if case .stable(ref lines) = region:
            got.extend(lines.copy())
    assert_equal(len(got), len(ours))
    for our_line_index in range(len(ours)):
        assert_equal(got[our_line_index], ours[our_line_index])


def test_diff3_regions_conflict_boundaries() raises:
    """Both sides edit the same middle line → STABLE [a], CONFLICT,
    STABLE [c, ''] (trailing empty line from the final newline)."""
    var base = split_lines(String("a\nb\nc\n"))
    var ours = split_lines(String("a\nOURS\nc\n"))
    var theirs = split_lines(String("a\nTHEIRS\nc\n"))
    var regions = diff3_regions(base, ours, theirs)
    assert_equal(_conflict_count(regions), 1)
    assert_equal(len(regions), 3)
    # Leading stable run.
    guard case .stable(ref first) = regions[0] else:
        raise Error("region 0 should be stable")
    assert_equal(first, [String("a")])
    # Conflict carries both sides + base.
    guard case .conflict(ref ours_r, ref theirs_r, ref base_r) = regions[1] else:
        raise Error("region 1 should be a conflict")
    assert_equal(ours_r, [String("OURS")])
    assert_equal(theirs_r, [String("THEIRS")])
    assert_equal(base_r, [String("b")])
    # Trailing stable run: "c" then the empty final line.
    guard case .stable(ref last) = regions[2] else:
        raise Error("region 2 should be stable")
    assert_equal(last, [String("c"), String("")])


def test_diff3_regions_multiple_conflicts() raises:
    """Two separated conflicts keep the stable text between them."""
    var base = split_lines(String("a\nb\nc\nd\ne\n"))
    var ours = split_lines(String("a\nB1\nc\nD1\ne\n"))
    var theirs = split_lines(String("a\nB2\nc\nD2\ne\n"))
    var regions = diff3_regions(base, ours, theirs)
    assert_equal(_conflict_count(regions), 2)
    # Find the stable region sitting between the two conflicts and
    # confirm it preserved the shared "c" line.
    var saw_c_between = False
    var seen_first_conflict = False
    for ref region in regions:
        if region.is_conflict():
            seen_first_conflict = True
            continue
        if seen_first_conflict:
            if case .stable(ref lines) = region:
                if String("c") in lines:
                    saw_c_between = True
    assert_true(saw_c_between)


def test_merge_view_resolved_text_all_local() raises:
    """Resolving every conflict to Local reproduces ours verbatim."""
    var merge_view = _single_conflict_view()
    assert_equal(merge_view.conflict_count, 1)
    for ref state in merge_view.states:
        state.choice = CHOICE_LOCAL
    assert_equal(merge_view.resolved_text(), String("a\nOURS\nc\n"))


def test_merge_view_resolved_text_all_disk() raises:
    """Resolving every conflict to Disk reproduces theirs verbatim."""
    var merge_view = _single_conflict_view()
    for ref state in merge_view.states:
        state.choice = CHOICE_DISK
    assert_equal(merge_view.resolved_text(), String("a\nTHEIRS\nc\n"))


def test_merge_view_resolved_text_both() raises:
    """Both keeps ours then theirs, surrounded by the stable lines."""
    var merge_view = _single_conflict_view()
    for ref state in merge_view.states:
        state.choice = CHOICE_BOTH
    assert_equal(merge_view.resolved_text(), String("a\nOURS\nTHEIRS\nc\n"))


def test_review_window_does_not_pollute_view_state() raises:
    """A review window is a transient buffer over a real path. It must not
    write its scroll/cursor into the saved view-state: doing so would make a
    later *normal* open of that file land at the review scroll instead of where
    the user actually left it. Normal windows still record; transient ones are
    skipped — pre-existing entries for their path stay untouched."""
    var desktop = Desktop()
    # A normal editor window for X at scroll 5.
    desktop.windows.add(Window.editor_window(
        String("x"), Rect(0, 1, 40, 12), String("x line\n"),
    ))
    desktop.windows.windows[0].editor.file_path = String("/tmp/tk_vs_x.txt")
    desktop.windows.windows[0].editor.scroll_y = 5
    # A transient (review) window for Y, scrolled far down, with a pre-existing
    # saved view-state at the top.
    desktop.windows.add(Window.editor_window(
        String("y"), Rect(0, 1, 40, 12), String("y line\n"),
    ))
    desktop.windows.windows[1].editor.file_path = String("/tmp/tk_vs_y.txt")
    desktop.windows.windows[1].editor.scroll_y = 99
    desktop.windows.windows[1]._transient = True
    desktop._view_states.append(StoredViewState(String("/tmp/tk_vs_y.txt"), 0, 0, 0, 0))
    # A second transient window for Z with no saved entry at all.
    desktop.windows.add(Window.editor_window(
        String("z"), Rect(0, 1, 40, 12), String("z line\n"),
    ))
    desktop.windows.windows[2].editor.file_path = String("/tmp/tk_vs_z.txt")
    desktop.windows.windows[2].editor.scroll_y = 42
    desktop.windows.windows[2]._transient = True

    desktop._refresh_view_states_from_windows()

    # Normal window recorded.
    var x_index = desktop._find_view_state(String("/tmp/tk_vs_x.txt"))
    assert_true(x_index >= 0)
    assert_equal(desktop._view_states[x_index].scroll_y, 5)
    # Transient window's path: existing entry NOT overwritten by review's 99.
    var y_index = desktop._find_view_state(String("/tmp/tk_vs_y.txt"))
    assert_true(y_index >= 0)
    assert_equal(desktop._view_states[y_index].scroll_y, 0)
    # Transient window with no prior entry: none is created.
    assert_equal(desktop._find_view_state(String("/tmp/tk_vs_z.txt")), -1)


def test_review_window_not_counted_as_document() raises:
    """The transient review window must not count toward the open-document cap
    (so hosting it can never evict one of the user's real windows) and must not
    itself be an eviction victim."""
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("normal"), Rect(0, 1, 40, 12), String("hi\n"),
    ))
    desktop.windows.windows[0].editor.file_path = String("/tmp/tk_doc_normal.txt")
    desktop.windows.add(Window.editor_window(
        String("review"), Rect(0, 1, 40, 12), String("hi\n"),
    ))
    desktop.windows.windows[1].editor.file_path = String("/tmp/tk_doc_review.txt")
    desktop.windows.windows[1]._transient = True
    assert_true(desktop._is_document_window(0))
    assert_false(desktop._is_document_window(1))


def test_review_teardown_saves_and_closes_editable_window() raises:
    """Exiting review must leave NO window behind and must not touch the
    scroll of the user's other windows. For an editable (unstaged) review the
    buffer is the live worktree file, so unsaved edits are flushed to disk on
    the way out — editing-in-review persists without a leftover window."""
    var path = _temp_path(String("_review_edit.txt"))
    assert_true(write_file(path, String("original\n")))
    var desktop = Desktop()
    # The user already had a normal window open at scroll 7.
    desktop.windows.add(Window.editor_window(
        String("keep"), Rect(0, 1, 40, 12), String("keep\n"),
    ))
    desktop.windows.windows[0].editor.file_path = String("/tmp/tk_keep.txt")
    desktop.windows.windows[0].editor.scroll_y = 7
    # Review hosts the worktree file in an editable transient window.
    desktop.windows.add(Window.from_file(String("edit"), Rect(0, 1, 40, 12), path))
    var review_index = len(desktop.windows.windows) - 1
    desktop.windows.windows[review_index]._transient = True
    desktop.windows.windows[review_index].editor.review_mode = True
    desktop.windows.windows[review_index].editor.read_only = False
    desktop._review_window_index = review_index
    desktop._review_host_path = path
    # Edit in the review window.
    desktop.windows.focus_by_index(review_index)
    _ = desktop.windows.windows[review_index].editor.handle_key(_key(KEY_END), _VIEW)
    _ = desktop.windows.windows[review_index].editor.handle_key(
        _key(UInt32(ord("!"))), _VIEW,
    )
    assert_true(desktop.windows.windows[review_index].editor.dirty)

    var before_count = len(desktop.windows.windows)
    desktop._review_teardown()

    # No window left behind; review bookkeeping reset.
    assert_equal(len(desktop.windows.windows), before_count - 1)
    assert_equal(desktop._review_window_index, -1)
    # The edit was flushed to disk.
    assert_equal(read_file(path), String("original!\n"))
    # The user's pre-existing window is untouched (scroll preserved).
    assert_equal(desktop.windows.windows[0].editor.scroll_y, 7)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def _review_with_edit(mut desktop: Desktop, path: String) raises -> Int:
    desktop.windows.add(Window.from_file(String("edit"), Rect(0, 1, 40, 12), path))
    var review_index = len(desktop.windows.windows) - 1
    desktop.windows.windows[review_index]._transient = True
    desktop.windows.windows[review_index].editor.review_mode = True
    desktop.windows.windows[review_index].editor.read_only = False
    desktop._review_window_index = review_index
    desktop._review_host_path = path
    desktop.windows.focus_by_index(review_index)
    _ = desktop.windows.windows[review_index].editor.handle_key(_key(KEY_END), _VIEW)
    _ = desktop.windows.windows[review_index].editor.handle_key(_key(UInt32(ord("!"))), _VIEW)
    return review_index


def test_review_edits_merge_with_a_change_written_meanwhile() raises:
    # e.g. saved from the file's own window while reviewing
    var path = _temp_path(String("_review_merge.txt"))
    assert_true(write_file(path, String("a\nm\nz\n")))
    var desktop = Desktop()
    _ = _review_with_edit(desktop, path)
    assert_true(write_file(path, String("a\nm\nz\nadded\n")))
    desktop._review_teardown()
    assert_equal(read_file(path), String("a!\nm\nz\nadded\n"))


def test_review_edits_that_conflict_stay_open() raises:
    var path = _temp_path(String("_review_conflict.txt"))
    assert_true(write_file(path, String("a\n")))
    var desktop = Desktop()
    var review_index = _review_with_edit(desktop, path)
    assert_true(write_file(path, String("b\n")))
    desktop._review_teardown()
    assert_equal(read_file(path), String("b\n"))
    # still there, as an ordinary window, with the edit and the merge to do
    assert_equal(len(desktop.windows.windows), review_index + 1)
    assert_false(desktop.windows.windows[review_index]._transient)
    assert_false(desktop.windows.windows[review_index].editor.review_mode)
    assert_true(desktop.windows.windows[review_index].editor.dirty)
    assert_equal(desktop.windows.windows[review_index].editor.buffer.line(0), String("a!"))


def test_review_goto_change_saves_edits() raises:
    """Navigating to the next change in an editable (unstaged) review flushes
    the current file's edits to disk — editing in review behaves like an
    ordinary editor, persisting as the user moves on rather than only on exit."""
    var path = _temp_path(String("_review_nav_save.txt"))
    assert_true(write_file(path, String("original\n")))
    var desktop = Desktop()
    desktop.windows.add(Window.from_file(String("edit"), Rect(0, 1, 40, 12), path))
    var review_index = len(desktop.windows.windows) - 1
    desktop.windows.windows[review_index]._transient = True
    desktop.windows.windows[review_index].editor.review_mode = True
    desktop.windows.windows[review_index].editor.read_only = False
    desktop._review_window_index = review_index
    desktop._review_host_path = path
    desktop.windows.focus_by_index(review_index)
    _ = desktop.windows.windows[review_index].editor.handle_key(_key(KEY_END), _VIEW)
    _ = desktop.windows.windows[review_index].editor.handle_key(_key(UInt32(ord("!"))), _VIEW)
    assert_true(desktop.windows.windows[review_index].editor.dirty)

    # Navigate to the next change — edits must be written before moving on.
    desktop._review_goto_change(1)

    assert_false(desktop.windows.windows[review_index].editor.dirty)
    assert_equal(read_file(path), String("original!\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_review_progress_spans_whole_changeset() raises:
    """The review progress bar weights the *entire* changeset as one bar: each
    file's share is its added+removed line count and the within-file cumulative
    shares that exact basis, so the bar is monotonic and reaches 100% on the
    last change of the last file. Regression for two bugs: (1) numerator and
    denominator counted different things (added/modified-only vs added+removed),
    so the bar never hit 100% and lurched between files; (2) ``_reset_review``
    didn't clear ``changed_lines``, so a re-opened review accumulated stale
    per-file totals and the denominator ballooned."""
    var paths = List[String]()
    var befores = List[String]()
    var afters = List[String]()
    # File 0: one modified line + one added line (3 changed diff rows).
    paths.append(String("a.txt"))
    befores.append(String("a\nb\nc\n"))
    afters.append(String("a\nB\nc\nd\n"))
    # File 1: one pure deletion (1 changed diff row) — exercises the
    # deletions-counted path the gutter alone would miss.
    paths.append(String("b.txt"))
    befores.append(String("x\ny\nz\n"))
    afters.append(String("x\nz\n"))
    # File 2: two pure additions (2 changed diff rows).
    paths.append(String("c.txt"))
    befores.append(String(""))
    afters.append(String("1\n2\n"))

    var review = ReviewMode()
    review.build_from_pairs(paths, befores, afters)

    # Per-file totals: the denominator pieces.
    assert_equal(review.files[0].changed_lines, 3)
    assert_equal(review.files[1].changed_lines, 1)
    assert_equal(review.files[2].changed_lines, 2)
    var den = review.files[0].changed_lines + review.files[1].changed_lines \
        + review.files[2].changed_lines
    assert_equal(den, 6)

    # For every file, the within-file cumulative is monotonic in the boundary
    # and "through end of file" (-1) equals that file's total exactly — the
    # property that makes numerator and denominator share one basis.
    var fi = 0
    while fi < 3:
        review.current_file = fi
        assert_equal(review.changed_lines_through(-1), review.files[fi].changed_lines)
        var previous = 0
        var b = 0
        while b <= 6:
            var cum = review.changed_lines_through(b)
            assert_true(cum >= previous)               # never decreases
            assert_true(cum <= review.files[fi].changed_lines)  # never overshoots
            previous = cum
            b += 1
        fi += 1

    # Walk the whole changeset forward (file 0 → 1 → 2, each finished at -1)
    # and assert the changeset-wide numerator never goes backward and tops out
    # at the denominator on the final change.
    var prior = 0
    var last_number = 0
    var f = 0
    while f < 3:
        review.current_file = f
        # Stepping through this file's boundaries, then finishing it (-1).
        var b2 = 0
        while b2 <= 6:
            var number = prior + review.changed_lines_through(b2)
            assert_true(number >= last_number)
            assert_true(number <= den)
            last_number = number
            b2 += 1
        var done = prior + review.changed_lines_through(-1)
        assert_true(done >= last_number)
        last_number = done
        prior += review.files[f].changed_lines
        f += 1
    assert_equal(last_number, den)  # 100% on the last change of the last file

    # Re-opening (rebuilding) the changeset must not accumulate stale per-file
    # totals — len(files) stays aligned with the file list.
    review.build_from_pairs(paths, befores, afters)
    assert_equal(len(review.files), len(review.files))
    assert_equal(len(review.files), 3)


def test_review_includes_added_and_deleted_files() raises:
    """The unstaged review must list a brand-new (untracked) file — ``git
    diff`` never reports one — and must offer "Unstaged changes" when that's
    the only change. A deleted file is listed, flagged, hosted read-only (an
    edit+save would resurrect it) and counts as one change rather than
    "0 of 0", even though the gutter has no +/~ chunk for it."""
    var dir = _temp_path(String("_review_add_del"))
    _rm_rf(dir)
    _ensure_dir(dir)
    assert_equal(_run_git(dir, string_list(String("init"), String("-q"))), 0)
    _ = _run_git(dir, string_list(
        String("config"), String("user.email"), String("test@example.com"),
    ))
    _ = _run_git(dir, string_list(String("config"), String("user.name"), String("T")))
    assert_true(write_file(join_path(dir, String("gone.txt")), String("x\ny\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("one")))

    # Only an untracked file: the picker must still offer the unstaged review.
    assert_true(write_file(join_path(dir, String("added.txt")), String("new\n")))
    var review = ReviewMode()
    review.open(dir)
    assert_equal(review.picker_labels[0], String("Unstaged changes"))
    # A click on a picker row (press, then release over it) reviews it.
    var pick_screen = Rect(0, 0, 100, 30)
    var pick_canvas = Canvas(100, 30)
    review.paint(pick_canvas, pick_screen, 1)
    var row = Point(review.picker_list_rect.a.x + 2, review.picker_list_rect.a.y)
    _ = review.handle_event(
        Event.mouse_event(row, MOUSE_BUTTON_LEFT, True, False),
        pick_screen, 1,
    )
    assert_false(review.is_reviewing())
    _ = review.handle_event(
        Event.mouse_event(row, MOUSE_BUTTON_LEFT, False, False),
        pick_screen, 1,
    )
    assert_true(review.is_reviewing())
    assert_equal(review.file_count(), 1)
    review.close()

    _ = external_call["unlink", Int32](
        (join_path(dir, String("gone.txt")) + String("\0")).unsafe_ptr()
    )
    var desktop = Desktop()
    desktop.project = Optional[String](dir)
    desktop.review.open(dir)
    desktop.review.picker_list.selected = 0
    desktop.review._start_review()
    assert_equal(desktop.review.file_count(), 2)
    assert_equal(desktop.review.files[0].path, String("added.txt"))
    assert_equal(desktop.review.files[0].after, String("new\n"))
    assert_false(desktop.review.files[0].deleted)
    assert_equal(desktop.review.files[1].path, String("gone.txt"))
    assert_true(desktop.review.files[1].deleted)

    var screen = Rect(0, 0, 100, 30)
    var canvas = Canvas(100, 30)
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    assert_equal(desktop.review.current_path(), String("added.txt"))
    assert_equal(desktop.review.change_total, 1)
    desktop._review_goto_change(1)
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    assert_equal(desktop.review.current_path(), String("gone.txt"))
    assert_true(desktop.windows.windows[desktop._review_window_index].editor.read_only)
    assert_equal(desktop.review.change_index, 1)
    assert_equal(desktop.review.change_total, 1)
    desktop.review.close()
    desktop._review_teardown()
    _rm_rf(dir)


def test_review_picker_marks_commits_that_are_not_pushed() raises:
    """The picker flags a commit no remote has, like the git view's commit
    list: ``↑`` before the SHA, both red. The pushed commit below it, the
    unstaged row and the branches are left alone."""
    var dir = _init_repo_with_remote_branches()
    assert_true(write_file(join_path(dir, String("local.txt")), String("l\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(
        dir, string_list(String("commit"), String("-qm"), String("local only")),
    )
    assert_true(write_file(join_path(dir, String("local.txt")), String("m\n")))
    var review = ReviewMode()
    review.open(dir)
    assert_equal(review.picker_labels[0], String("Unstaged changes"))
    assert_true(String("local only") in review.picker_labels[1])
    assert_equal(len(review.picker_pushed), len(review.picker_labels))
    assert_true(review.picker_pushed[0])
    assert_false(review.picker_pushed[1])
    for pushed_row_index in range(2, len(review.picker_pushed)):
        assert_true(review.picker_pushed[pushed_row_index])
    var screen = Rect(0, 0, 100, 40)
    var canvas = Canvas(100, 40)
    review.paint(canvas, screen, 1)
    var x = review.picker_list_rect.a.x
    var y = review.picker_list_rect.a.y
    # Row 0 is selected and has no commit; row 1 is the local commit.
    assert_equal(canvas.get(x, y).glyph, String(" "))
    assert_equal(canvas.get(x, y + 1).glyph, String("↑"))
    assert_equal(canvas.attr_at(x, y + 1).fg, RED)
    assert_equal(canvas.attr_at(x + 1, y + 1).fg, RED)
    assert_equal(canvas.attr_at(x + 1, y + 1).bg, LIGHT_GRAY)
    assert_equal(canvas.get(x, y + 2).glyph, String(" "))
    assert_equal(canvas.attr_at(x + 1, y + 2).fg, BLACK)
    # Selected, it keeps the arrow and takes the selection bar's background.
    _ = review.handle_event(Event.key_event(KEY_DOWN), screen, 1)
    review.paint(canvas, screen, 1)
    assert_equal(canvas.get(x, y + 1).glyph, String("↑"))
    assert_equal(canvas.attr_at(x + 1, y + 1).fg, LIGHT_RED)
    assert_equal(canvas.attr_at(x + 1, y + 1).bg, BLUE)
    # No branch row is marked.
    _ = review.handle_event(Event.key_event(KEY_RIGHT), screen, 1)
    assert_true(len(review.picker_pushed) > 0)
    for ref pushed_row in review.picker_pushed:
        assert_true(pushed_row)
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def test_review_keeps_the_keyboard_from_a_pane_focused_before_it() raises:
    """Review covers the docks, so the keyboard is the hosted editor's
    whatever pane had it before: Copy (and Cut, and a typed key) must reach
    the diff, not the file tree or terminal hidden under it. The pane gets
    the keyboard back when the review ends."""
    var dir = _temp_path(String("_review_keys"))
    _rm_rf(dir)
    _ensure_dir(dir)
    assert_equal(_run_git(dir, string_list(String("init"), String("-q"))), 0)
    _ = _run_git(dir, string_list(
        String("config"), String("user.email"), String("test@example.com"),
    ))
    _ = _run_git(dir, string_list(String("config"), String("user.name"), String("T")))
    assert_true(write_file(join_path(dir, String("f.txt")), String("one\ntwo\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("one")))
    assert_true(write_file(join_path(dir, String("f.txt")), String("one\nTWO\n")))

    var desktop = Desktop()
    desktop.project = Optional[String](dir)
    var screen = Rect(0, 0, 100, 30)
    var canvas = Canvas(100, 30)
    desktop.file_tree.visible = True
    desktop._focus_dock(DOCK_FILE_TREE)
    assert_false(desktop.key_target().is_editor())
    desktop.review.open(dir)
    desktop.review.picker_list.selected = 0
    desktop.review._start_review()
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    var review_index = desktop._review_window_index
    assert_true(review_index >= 0)
    assert_true(desktop.key_target().is_editor())
    # Copy with no selection takes the caret's line (and flashes it).
    _ = desktop.dispatch_action(EDITOR_COPY, screen)
    assert_true(desktop.windows.windows[review_index].editor._copy_flash_line >= 0)
    # Cut removes the selection from the (editable, unstaged) buffer.
    desktop.windows.windows[review_index].editor.move_to(0, 0, False)
    desktop.windows.windows[review_index].editor.move_to(0, 3, True)
    _ = desktop.dispatch_action(EDITOR_CUT, screen)
    assert_equal(desktop.windows.windows[review_index].editor.buffer.line(0), String(""))
    # A typed key goes to the editor too, not to the tree under the review.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), screen)
    assert_equal(desktop.windows.windows[review_index].editor.buffer.line(0), String("x"))
    desktop.windows.windows[review_index].editor.dirty = False
    desktop.review.close()
    desktop._review_teardown()
    assert_false(desktop.key_target().is_editor())
    _rm_rf(dir)


def test_review_branches_tab_and_review_file_tree() raises:
    """The picker's Branches tab (Left/Right switch tabs) reviews a whole
    branch against its fork point with the main line. Review's own file
    tree (a separate setting from the main tree) lists just the changeset,
    flags added / deleted files, narrows the hosted editor, and clicking a
    file in it moves review to that file."""
    var dir = _temp_path(String("_review_branch"))
    _rm_rf(dir)
    _ensure_dir(dir)
    assert_equal(_run_git(dir, string_list(String("init"), String("-q"))), 0)
    _ = _run_git(dir, string_list(
        String("config"), String("user.email"), String("test@example.com"),
    ))
    _ = _run_git(dir, string_list(String("config"), String("user.name"), String("T")))
    assert_true(write_file(join_path(dir, String("keep.txt")), String("a\nb\n")))
    assert_true(write_file(join_path(dir, String("gone.txt")), String("x\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("one")))
    _ = _run_git(dir, string_list(String("branch"), String("-M"), String("main")))
    _ = _run_git(dir, string_list(String("checkout"), String("-qb"), String("feature")))
    _ensure_dir(join_path(dir, String("lib")))
    assert_true(write_file(join_path(dir, String("lib/new.txt")), String("n\n")))
    assert_true(write_file(join_path(dir, String("keep.txt")), String("a\nB\n")))
    _ = _run_git(dir, string_list(String("rm"), String("-q"), String("gone.txt")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("feat")))
    _ = _run_git(dir, string_list(String("checkout"), String("-q"), String("main")))
    # A later main-line commit must not show up in the branch's review.
    assert_true(write_file(join_path(dir, String("mainonly.txt")), String("m\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-qm"), String("main2")))

    var desktop = Desktop()
    desktop.project = Optional[String](dir)
    var screen = Rect(0, 0, 100, 30)
    desktop.review.open(dir)
    assert_equal(desktop.review.picker_tab, 0)
    _ = desktop.review.handle_event(Event.key_event(KEY_RIGHT), screen, 1)
    assert_equal(desktop.review.picker_tab, 1)
    assert_equal(len(desktop.review.picker_labels), 1)
    assert_true(starts_with(desktop.review.picker_labels[0], String("feature")))
    _ = desktop.review.handle_event(Event.key_event(KEY_LEFT), screen, 1)
    assert_equal(desktop.review.picker_tab, 0)
    _ = desktop.review.handle_event(Event.key_event(KEY_RIGHT), screen, 1)
    # "feature" isn't checked out: picking it asks to check it out first.
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), screen)
    assert_false(desktop.review.is_reviewing())
    assert_true(desktop.confirm_dialog.active)
    assert_true(starts_with(desktop.confirm_dialog.message, String("Check out feature")))
    # Read-only → review it without switching branches.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("r"))), screen)
    assert_true(desktop.review.is_reviewing())
    assert_false(desktop.review.is_editable())
    assert_equal(current_branch_name(dir), String("main"))
    assert_equal(desktop.review.file_count(), 3)
    assert_equal(desktop.review.files[0].path, String("gone.txt"))
    assert_true(desktop.review.file_is_deleted(0))
    assert_equal(desktop.review.files[1].path, String("keep.txt"))
    # Text is fetched lazily, when a file is first shown — opening a review
    # mustn't cost two git spawns per file. Git's row count stands in until.
    assert_false(desktop.review.files[1].loaded)
    assert_equal(desktop.review.files[1].changed_lines, 2)
    desktop.review.load_file(1)
    assert_true(desktop.review.files[1].loaded)
    assert_equal(desktop.review.files[1].before, String("a\nb\n"))
    assert_equal(desktop.review.files[1].after, String("a\nB\n"))
    assert_equal(desktop.review.files[2].path, String("lib/new.txt"))
    assert_true(desktop.review.file_is_added(2))

    var canvas = Canvas(100, 30)
    desktop.paint(canvas, screen)
    var full_w = desktop.windows.windows[desktop._review_window_index].rect.width()
    # The main tree's setting is untouched by the review tree's.
    desktop._cycle_review_tree()
    desktop.paint(canvas, screen)
    assert_true(desktop.review_tree.visible)
    assert_false(desktop.file_tree.visible)
    assert_equal(
        desktop.windows.windows[desktop._review_window_index].rect.width(),
        full_w - desktop.review_tree.width,
    )
    # gone.txt, keep.txt, lib/, lib/new.txt — lib sorts first (dirs first).
    assert_equal(len(desktop.review_tree.entries), 4)
    assert_equal(desktop.review_tree.entries[0].name, String("lib"))
    assert_equal(desktop.review_tree.added_paths[0], join_path(dir, String("lib/new.txt")))
    assert_equal(desktop.review_tree.removed_paths[0], join_path(dir, String("gone.txt")))
    # Selection follows the file under review.
    assert_equal(
        desktop.review_tree.entries[desktop.review_tree.selected].path,
        join_path(dir, desktop.review.current_path()),
    )
    # A single click on keep.txt moves review to it, on its first change.
    var area = desktop.review_tree.rect(screen)
    var keep_row = -1
    for entry_index in range(len(desktop.review_tree.entries)):
        if desktop.review_tree.entries[entry_index].name == String("keep.txt"):
            keep_row = entry_index
    var click = Event.mouse_event(
        Point(area.a.x + 3, area.a.y + keep_row), MOUSE_BUTTON_LEFT, True, False,
    )
    _ = desktop.handle_event(click, screen)
    assert_equal(desktop.review.current_path(), String("keep.txt"))
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    assert_equal(
        desktop.windows.windows[desktop._review_window_index].editor.file_path,
        join_path(dir, String("keep.txt")),
    )
    # keep.txt's only change is row 1 ("B").
    assert_equal(desktop.windows.windows[desktop._review_window_index].editor.selections[0].row, 1)
    # Clicking the file already under review jumps back to its first change.
    desktop.windows.windows[desktop._review_window_index].editor.move_to(0, 0, False, True)
    _ = desktop.handle_event(click, screen)
    assert_equal(desktop.windows.windows[desktop._review_window_index].editor.selections[0].row, 1)
    # Right → left → hidden.
    desktop._cycle_review_tree()
    desktop.paint(canvas, screen)
    assert_true(desktop.review_tree.dock_left)
    assert_equal(desktop.windows.windows[desktop._review_window_index].rect.a.x, desktop.review_tree.width)
    desktop._cycle_review_tree()
    desktop.paint(canvas, screen)
    assert_false(desktop.review_tree.visible)
    desktop.review.close()
    desktop._review_teardown()

    # Local changes block the checkout: say so, offer read-only; Cancel goes
    # back to the picker.
    assert_true(write_file(join_path(dir, String("keep.txt")), String("dirty\n")))
    desktop.review.open(dir)
    _ = desktop.review.handle_event(Event.key_event(KEY_RIGHT), screen, 1)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), screen)
    assert_true(desktop.confirm_dialog.active)
    assert_true(starts_with(desktop.confirm_dialog.message, String("Can't check out feature")))
    _ = desktop.handle_event(Event.key_event(UInt32(ord("c"))), screen)
    assert_true(desktop.review.active)
    assert_false(desktop.review.is_reviewing())
    assert_equal(current_branch_name(dir), String("main"))
    _ = _run_git(dir, string_list(String("checkout"), String("--"), String("keep.txt")))

    # Clean worktree: Edit checks the branch out and the review is editable,
    # saving straight to the worktree.
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), screen)
    assert_true(starts_with(desktop.confirm_dialog.message, String("Check out feature")))
    _ = desktop.handle_event(Event.key_event(UInt32(ord("e"))), screen)
    assert_equal(current_branch_name(dir), String("feature"))
    assert_true(desktop.review.is_reviewing())
    assert_true(desktop.review.is_editable())
    assert_equal(desktop.review.file_count(), 3)
    var key_index = -1
    for file_index in range(desktop.review.file_count()):
        if desktop.review.files[file_index].path == String("keep.txt"):
            key_index = file_index
    _ = desktop.review.goto_file(key_index)
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    var review_window = desktop._review_window_index
    assert_false(desktop.windows.windows[review_window].editor.read_only)
    desktop.windows.windows[review_window].editor.move_to(0, 0, False, True)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("Z"))), screen)
    desktop._review_flush_edits()
    assert_equal(read_file(join_path(dir, String("keep.txt"))), String("Za\nB\n"))
    desktop.review.close()
    desktop._review_teardown()
    _rm_rf(dir)


def test_git_head_lines_share_the_buffers_strings() raises:
    """The HEAD copy splits exactly as ``_split_buffer_lines`` does, and a
    line the buffer has in the same place — from the top or the bottom —
    is the buffer's own ``String``, not a second copy of its bytes."""
    var long_a = String("a line long enough to live on the heap, not inline")
    var long_b = String("another line that is also too long to be inline..")
    var long_c = String("a third long line, the last one that is unchanged")
    var head = long_a + String("\n") + long_b + String("\nshort\n") + long_c
    var texts = List[String]()
    texts.append(head)
    texts.append(head + String("\n"))
    texts.append(String(""))
    texts.append(String("\n\n"))
    texts.append(long_a + String("\r\n") + long_b + String("\r"))
    texts.append(String("x\ry\n") + long_c)
    var like = _split_buffer_lines(
        String("inserted at the top\n") + long_a + String("\nedited\nshort\n") + long_c,
    )
    for text_index in range(len(texts)):
        var want = _split_buffer_lines(texts[text_index])
        var got = _split_lines_sharing(texts[text_index], like)
        assert_equal(len(got), len(want))
        for expected_index in range(len(want)):
            assert_equal(got[expected_index], want[expected_index])
    # Unmodified: every line is the buffer's.
    var editor = Editor(head)
    editor.set_git_head_text(head, True)
    for git_head_line_index in range(editor.buffer.line_count()):
        assert_true(
            editor._git_head_lines[git_head_line_index].as_bytes().unsafe_ptr()
            == editor.buffer.lines[git_head_line_index].as_bytes().unsafe_ptr()
            or editor.buffer.lines[git_head_line_index].byte_length() < 24
        )
    assert_true(
        editor._git_head_lines[0].as_bytes().unsafe_ptr()
        == editor.buffer.lines[0].as_bytes().unsafe_ptr()
    )
    # A line inserted at the top: the rest still line up from the bottom.
    var ed2 = Editor(String("new first line\n") + head)
    ed2.set_git_head_text(head, True)
    assert_true(
        ed2._git_head_lines[3].as_bytes().unsafe_ptr()
        == ed2.buffer.lines[4].as_bytes().unsafe_ptr()
    )
    # An edit to the buffer leaves the HEAD copy as it was.
    editor.buffer.lines[1] = String("changed")
    assert_equal(editor._git_head_lines[1], long_b)
    assert_equal(editor.git_head_text().value(), head)


def test_git_gutter_no_diff_when_buffer_matches_crlf_head() raises:
    """Opening a CRLF file shouldn't make the git gutter flag every row
    as MODIFIED. The buffer strips trailing ``\\r``; the cached HEAD
    text must do the same on ingress so the diff aligns. Also covers
    the revert path: a revert of an unchanged row would otherwise
    splice raw ``\\r``-laden lines back into the buffer.
    """
    var editor = Editor(String(""))
    # Buffer matches HEAD modulo line endings (CRLF vs LF).
    editor.buffer = TextBuffer(String("alpha\nbeta\ngamma\n"))
    editor.set_git_head_text(String("alpha\r\nbeta\r\ngamma\r\n"), True)
    # The cached text must be normalized — no '\r' bytes left.
    var head_text = editor.git_head_text().value()
    var head_bytes = head_text.as_bytes()
    for ref byte in head_bytes:
        assert_true(Int(byte) != 0x0D)
    # Every buffer row should diff as NONE.
    var diff = diff_buffer_against_head(
        head_text, editor.buffer.lines.copy(),
    )
    for ref diff_line in diff:
        assert_equal(diff_line, GIT_CHANGE_NONE)


def test_gitignore_matches_directory_pattern() raises:
    var m = GitignoreMatcher.from_text(String("tvision/\n"))
    assert_true(m.ignored(String("tvision"), True))
    assert_false(m.ignored(String("tvision"), False))   # dir-only pattern
    assert_true(m.ignored(String("nested/tvision"), True))
    assert_false(m.ignored(String("examples"), True))


def test_gitignore_matches_glob_and_negate() raises:
    var m = GitignoreMatcher.from_text(
        String("# build artifacts\n*.o\n!keep.o\nbuild/\n")
    )
    assert_true(m.ignored(String("foo.o"), False))
    assert_true(m.ignored(String("a/b/c.o"), False))
    # The negation must override the earlier pattern.
    assert_false(m.ignored(String("keep.o"), False))
    assert_true(m.ignored(String("build"), True))
    assert_false(m.ignored(String("hello.mojo"), False))


def test_gitignore_slashes_and_double_stars_mean_what_git_means() raises:
    # "docs/build" hid src/docs/build from the file tree too, and "**"
    # only reached one folder deep
    var m = GitignoreMatcher.from_text(
        String("docs/build\n**/node_modules\nlogs/**\na/**/b\n")
    )
    assert_true(m.ignored(String("docs/build"), True))
    assert_false(m.ignored(String("src/docs/build"), True))
    assert_true(m.ignored(String("node_modules"), True))
    assert_true(m.ignored(String("x/y/node_modules"), True))
    assert_true(m.ignored(String("logs/deep/x.txt"), False))
    assert_false(m.ignored(String("logs"), True))
    assert_true(m.ignored(String("a/b"), True))
    assert_true(m.ignored(String("a/x/y/b"), True))
    assert_false(m.ignored(String("a/x/y/c"), True))


def test_diff_grammar_paints_inserted_deleted_and_hunk_header() raises:
    """The bundled diff TextMate grammar maps ``-`` lines to the string
    color (red), ``+`` lines to the ident color (green), and the
    ``@@`` hunk header to the decorator color (cyan)."""
    var lines = string_list(
        String("--- a/file.txt"),
        String("+++ b/file.txt"),
        String("@@ -1,3 +1,3 @@"),
        String(" context"),
        String("-removed"),
        String("+added"),
    )
    var highlights = highlight_for_extension(String("diff"), lines)
    var saw_deleted = False
    var saw_inserted = False
    var saw_range = False
    for ref highlight in highlights:
        var a = highlight.attr
        if highlight.row == 4 and a == highlight_string_attr():
            saw_deleted = True
        if highlight.row == 5 and a == highlight_ident_attr():
            saw_inserted = True
        if highlight.row == 2 and a == highlight_decorator_attr():
            saw_range = True
    assert_true(saw_deleted)
    assert_true(saw_inserted)
    assert_true(saw_range)


def test_diff_identical_inputs_have_no_hunks() raises:
    """Two identical inputs produce only the file headers — no ``@@``."""
    var same = String("alpha\nbeta\ngamma\n")
    var out = unified_diff(same, same, String("a"), String("b"))
    var index = out.find(String("@@")).or_else(-1)
    assert_equal(index, -1)


def test_diff_lines_pure_insert() raises:
    """Inserting one line in the middle: one delete-free, one insert op."""
    var a = string_list(String("one"), String("three"))
    var b = string_list(String("one"), String("two"), String("three"))
    var ops = diff_lines(a, b)
    var equals = 0
    var inserts = 0
    var deletes = 0
    for ref op in ops:
        if op.kind == OP_EQUAL:
            equals += 1
        elif op.kind == OP_DELETE:
            deletes += 1
        else:
            inserts += 1
    assert_equal(equals, 2)
    assert_equal(inserts, 1)
    assert_equal(deletes, 0)


def test_diff_lines_pure_delete() raises:
    """Removing one line: one delete op, no inserts."""
    var a = string_list(String("one"), String("two"), String("three"))
    var b = string_list(String("one"), String("three"))
    var ops = diff_lines(a, b)
    var equals = 0
    var inserts = 0
    var deletes = 0
    for ref op in ops:
        if op.kind == OP_EQUAL:
            equals += 1
        elif op.kind == OP_DELETE:
            deletes += 1
        else:
            inserts += 1
    assert_equal(equals, 2)
    assert_equal(inserts, 0)
    assert_equal(deletes, 1)


def test_diff_lines_replace_round_trips() raises:
    """Applying the edit script must turn ``a`` into ``b`` exactly."""
    var a = string_list(
        String("the quick brown fox"), String("jumps over"), String("the lazy dog"),
    )
    var b = string_list(
        String("the quick red fox"), String("hops over"), String("the lazy dog"),
        String("end"),
    )
    var ops = diff_lines(a, b)
    # Replay: equal/delete consume from a, insert produces from b. The
    # produced sequence (equal lines from a, plus inserts from b in order)
    # should match b exactly when the script is applied.
    var produced = List[String]()
    for ref op in ops:
        if op.kind == OP_EQUAL:
            produced.append(a[op.a_index])
        elif op.kind == OP_INSERT:
            produced.append(b[op.b_index])
    assert_equal(len(produced), len(b))
    for line_index in range(len(b)):
        assert_equal(produced[line_index], b[line_index])


def test_unified_diff_renders_hunk_header_and_marks() raises:
    """A simple replace: hunk header present, ``-old`` and ``+new`` lines
    emitted, surrounding equals appear with a leading space — exactly
    what ``diff -u`` prints."""
    var a = String("alpha\nbeta\ngamma\n")
    var b = String("alpha\nBETA\ngamma\n")
    var out = unified_diff(a, b, String("old"), String("new"))
    assert_equal(
        out,
        String(
            "--- old\n+++ new\n@@ -1,3 +1,3 @@\n"
            " alpha\n-beta\n+BETA\n gamma\n"
        ),
    )


def test_git_blame_parses_two_line_porcelain() raises:
    """Two source lines, two distinct commits — parser must emit one
    ``BlameLine`` per line with the right short-SHA + author. Each
    record's first occurrence carries metadata; that author should
    propagate to ``BlameLine.author`` for that record.
    """
    var text = (
        String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 1 1 1\n")
        + String("author Alice\n")
        + String("author-mail <alice@example.com>\n")
        + String("summary first line\n")
        + String("\thello\n")
        + String("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb 2 2 1\n")
        + String("author Bob\n")
        + String("author-mail <bob@example.com>\n")
        + String("summary second line\n")
        + String("\tworld\n")
    )
    var lines = parse_blame_porcelain(text)
    assert_equal(len(lines), 2)
    assert_equal(lines[0].short_sha, String("aaaaaaaa"))
    assert_equal(lines[0].author, String("Alice"))
    assert_equal(lines[1].short_sha, String("bbbbbbbb"))
    assert_equal(lines[1].author, String("Bob"))


def test_git_blame_captures_commit_detail_metadata() raises:
    """The click-through popup needs more than sha + author: the full
    sha, the author mail, the authored timestamp + zone, and the subject
    line. ``author-mail`` must not be swallowed by the ``author`` key."""
    var sha = String("abcdef0123456789abcdef0123456789abcdef01")
    var text = (
        sha + String(" 1 1 1\n")
        + String("author Anders Hovmöller\n")
        + String("author-mail <anders@example.com>\n")
        + String("author-time 1755500000\n")
        + String("author-tz +0200\n")
        + String("committer Someone Else\n")
        + String("summary Release the reword editor's search cache\n")
        + String("filename foo.mojo\n")
        + String("\tvar x = 1\n")
    )
    var lines = parse_blame_porcelain(text)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].sha, sha)
    assert_equal(lines[0].short_sha, String("abcdef01"))
    assert_equal(lines[0].author, String("Anders Hovmöller"))
    assert_equal(lines[0].author_mail, String("<anders@example.com>"))
    assert_equal(lines[0].author_time, 1755500000)
    assert_equal(lines[0].author_tz, String("+0200"))
    assert_equal(
        lines[0].summary,
        String("Release the reword editor's search cache"),
    )
    assert_false(lines[0].is_uncommitted())


def test_git_blame_propagates_full_metadata_across_a_group() raises:
    """A same-commit group emits metadata only on its first record; the
    timestamp and summary must reach the later lines too, or clicking the
    second line of a chunk would show a blank popup."""
    var sha = String("dddddddddddddddddddddddddddddddddddddddd")
    var text = (
        sha + String(" 1 1 2\n")
        + String("author Carol\n")
        + String("author-time 1700000000\n")
        + String("author-tz +0000\n")
        + String("summary one commit, two lines\n")
        + String("\tline one\n")
        + sha + String(" 2 2\n")
        + String("\tline two\n")
    )
    var lines = parse_blame_porcelain(text)
    assert_equal(len(lines), 2)
    assert_equal(lines[1].sha, sha)
    assert_equal(lines[1].author_time, 1700000000)
    assert_equal(lines[1].summary, String("one commit, two lines"))


def test_git_blame_time_formats_in_the_authors_zone() raises:
    """``format_commit_time`` renders the author's wall clock, not UTC —
    the same convention ``git log`` follows. 1700000000 is
    2023-11-14 22:13:20 UTC, so +0200 must read 00:13 the next day."""
    assert_equal(
        format_commit_time(1700000000, String("+0000")),
        String("2023-11-14 22:13 +0000"),
    )
    assert_equal(
        format_commit_time(1700000000, String("+0200")),
        String("2023-11-15 00:13 +0200"),
    )
    assert_equal(
        format_commit_time(1700000000, String("-0800")),
        String("2023-11-14 14:13 -0800"),
    )
    # Leap-year end-of-month, the classic off-by-one in civil-date math.
    assert_equal(
        format_commit_time(1709164800, String("+0000")),
        String("2024-02-29 00:00 +0000"),
    )
    # No timestamp (a record git gave us nothing for) renders as nothing
    # rather than as the epoch.
    assert_equal(format_commit_time(0, String("+0000")), String(""))
    assert_equal(tz_offset_seconds(String("-0930")), -34200)
    assert_equal(tz_offset_seconds(String("")), 0)


def test_git_blame_propagates_cached_author_for_repeated_sha() raises:
    """Lines 2..N of a same-commit group only carry ``<sha> <orig> <final>``
    + ``\\t<content>`` — no metadata. The parser must remember the
    author from the first occurrence so the repeated lines still get
    a real name (not "Not Committed Yet")."""
    var sha = String("cccccccccccccccccccccccccccccccccccccccc")
    var input = (
        sha + String(" 1 1 2\n")
        + String("author Carol\n")
        + String("summary same commit, two lines\n")
        + String("\tline one\n")
        + sha + String(" 2 2\n")
        + String("\tline two\n")
    )
    var lines = parse_blame_porcelain(input)
    assert_equal(len(lines), 2)
    assert_equal(lines[0].short_sha, String("cccccccc"))
    assert_equal(lines[0].author, String("Carol"))
    assert_equal(lines[1].short_sha, String("cccccccc"))
    assert_equal(lines[1].author, String("Carol"))


def test_git_blame_marks_uncommitted_with_zero_sha_and_placeholder() raises:
    """Git emits a 40-char zero SHA and ``Not Committed Yet`` author
    for lines that exist only in the worktree. The parser keeps both,
    and ``is_uncommitted`` recognizes the all-zero SHA."""
    var text = (
        String("0000000000000000000000000000000000000000 1 1 1\n")
        + String("author Not Committed Yet\n")
        + String("summary Version of foo from foo.txt\n")
        + String("\tfresh line\n")
    )
    var lines = parse_blame_porcelain(text)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].short_sha, String("00000000"))
    assert_equal(lines[0].author, String("Not Committed Yet"))
    # ``is_uncommitted`` is what stops the popup spawning a ``git log`` for
    # an object that doesn't exist.
    assert_true(lines[0].is_uncommitted())


def test_diff_buffer_against_head_marks_added_and_modified() raises:
    """Diffing the editor's in-memory line list against the HEAD blob
    marks pure inserts as ADDED and inserts paired with deletes as
    MODIFIED. Lines untouched on either side land as NONE."""
    var head = (
        String("alpha\n")
        + String("beta\n")
        + String("gamma\n")
        + String("delta\n")
    )
    var buffer = List[String]()
    buffer.append(String("alpha"))
    buffer.append(String("BETA"))           # modified (replaces "beta")
    buffer.append(String("gamma"))
    buffer.append(String("inserted"))       # pure add
    buffer.append(String("delta"))
    buffer.append(String(""))               # trailing empty (was newline at EOF)
    var marks = diff_buffer_against_head(head, buffer)
    assert_equal(len(marks), len(buffer))
    assert_equal(marks[0], GIT_CHANGE_NONE)
    assert_equal(marks[1], GIT_CHANGE_MODIFIED)
    assert_equal(marks[2], GIT_CHANGE_NONE)
    assert_equal(marks[3], GIT_CHANGE_ADDED)
    assert_equal(marks[4], GIT_CHANGE_NONE)


def test_diff_modified_line_keeps_inserted_block_added() raises:
    """A comment block inserted just before a genuinely-modified line must
    mark the comment lines ADDED and the *changed* line MODIFIED — not the
    first inserted line. Regression: the delete pairs with the most similar
    insert (the changed call), not the top of the run."""
    var head = (
        String("    template = lookup()\n")
        + String("\n")
        + String("    chain = create(template, skip=True, **props)\n")
        + String("    return chain\n")
    )
    var buffer = string_list(String("    template = lookup()"), String(""))
    buffer.append(String("    # explain why we force the flag"))      # inserted
    buffer.append(String("    # second comment line"))                # inserted
    buffer.append(String("    # third comment line"))                 # inserted
    buffer.append(String("    chain = create(template, skip=True, published=False, **props)"))  # modified
    buffer.append(String("    return chain"))                         # unchanged
    buffer.append(String(""))                                         # trailing
    var marks = diff_buffer_against_head(head, buffer)
    assert_equal(len(marks), len(buffer))
    assert_equal(marks[0], GIT_CHANGE_NONE)
    assert_equal(marks[1], GIT_CHANGE_NONE)
    # The inserted comment block stays green (ADDED), not red.
    assert_equal(marks[2], GIT_CHANGE_ADDED)
    assert_equal(marks[3], GIT_CHANGE_ADDED)
    assert_equal(marks[4], GIT_CHANGE_ADDED)
    # Only the line that actually changed is MODIFIED.
    assert_equal(marks[5], GIT_CHANGE_MODIFIED)
    assert_equal(marks[6], GIT_CHANGE_NONE)


def test_diff_buffer_marks_flags_pure_deletion_above() raises:
    """A pure deletion (HEAD lines removed with no replacement) leaves no
    buffer row to color, so ``deleted_below`` flags the row immediately
    above the removed run — and that row's change status stays NONE."""
    var head = (
        String("alpha\n")
        + String("beta\n")
        + String("gamma\n")
        + String("delta\n")
    )
    var buffer = List[String]()
    buffer.append(String("alpha"))
    buffer.append(String("delta"))     # beta + gamma deleted between alpha and delta
    buffer.append(String(""))
    var marks = diff_buffer_marks(head, buffer)
    assert_equal(len(marks.statuses), len(buffer))
    assert_equal(len(marks.deleted_below), len(buffer))
    # No buffer row is added/modified — the change is a deletion only.
    assert_equal(marks.statuses[0], GIT_CHANGE_NONE)
    assert_equal(marks.statuses[1], GIT_CHANGE_NONE)
    # The underscore lands on row 0 (the line above the removed run).
    assert_true(marks.deleted_below[0])
    assert_true(not marks.deleted_below[1])


def test_diff_buffer_marks_modify_is_not_a_deletion() raises:
    """A delete paired with an insert is a MODIFIED line, not a deletion —
    no underscore marker for it."""
    var head = String("alpha\nbeta\ngamma\n")
    var buffer = List[String]()
    buffer.append(String("alpha"))
    buffer.append(String("BETA"))      # modified, not deleted
    buffer.append(String("gamma"))
    buffer.append(String(""))
    var marks = diff_buffer_marks(head, buffer)
    assert_equal(marks.statuses[1], GIT_CHANGE_MODIFIED)
    for ref deleted_line in marks.deleted_below:
        assert_true(not deleted_line)


def test_diff_row_line_label_basics() raises:
    """A row's gutter label is its 1-based after-file number, or empty for a
    removed row (which has no line number)."""
    assert_equal(diff_row_line_label(DiffRow(0, String("x"), DIFF_ROW_CONTEXT, 0)), String("1"))
    assert_equal(diff_row_line_label(DiffRow(41, String("x"), DIFF_ROW_ADDED, 41)), String("42"))
    assert_equal(diff_row_line_label(DiffRow(-1, String("x"), DIFF_ROW_REMOVED, 7)), String(""))


def test_diff_rows_removed_lines_have_no_line_number() raises:
    """A modified line → a removed row (old text, NO line number) then an
    added row (new text, with its after-file number)."""
    var before = string_list(String("a"), String("old line"), String("c"))
    var after = string_list(String("a"), String("new line"), String("c"))
    var rows = build_diff_rows(before, after)
    assert_equal(len(rows), 4)
    assert_equal(rows[0].kind, DIFF_ROW_CONTEXT)
    assert_equal(diff_row_line_label(rows[0]), String("1"))
    assert_equal(rows[1].kind, DIFF_ROW_REMOVED)
    assert_equal(rows[1].after_row, -1)
    assert_equal(rows[1].text, String("old line"))
    assert_equal(diff_row_line_label(rows[1]), String(""))
    assert_equal(rows[2].kind, DIFF_ROW_ADDED)
    assert_equal(rows[2].text, String("new line"))
    assert_equal(diff_row_line_label(rows[2]), String("2"))
    assert_equal(diff_row_line_label(rows[3]), String("3"))


def test_diff_rows_pure_insertion_all_numbered() raises:
    """Pure insertions are ADDED rows — they DO have after-file numbers; no
    removed rows, so the numbering is a clean 1..N."""
    var before = string_list(String("a"), String("b"))
    var after = string_list(String("a"), String("x"), String("y"), String("b"))
    var rows = build_diff_rows(before, after)
    assert_equal(len(rows), 4)
    for ref row in rows:
        assert_true(row.kind != DIFF_ROW_REMOVED)
    assert_equal(diff_row_line_label(rows[1]), String("2"))
    assert_equal(diff_row_line_label(rows[2]), String("3"))


def test_diff_rows_multiline_removal_numbers_skip_removed() raises:
    """Deletions become removed rows with no numbers; context numbers stay
    correct across the un-numbered gap."""
    var before = string_list(String("a"), String("gone1"), String("gone2"), String("b"))
    var after = string_list(String("a"), String("b"))
    var rows = build_diff_rows(before, after)
    assert_equal(len(rows), 4)
    assert_equal(diff_row_line_label(rows[0]), String("1"))
    assert_equal(rows[1].kind, DIFF_ROW_REMOVED)
    assert_equal(diff_row_line_label(rows[1]), String(""))
    assert_equal(rows[2].kind, DIFF_ROW_REMOVED)
    assert_equal(diff_row_line_label(rows[2]), String(""))
    assert_equal(diff_row_line_label(rows[3]), String("2"))


def test_diff_rows_inserted_block_before_modified_line() raises:
    """A comment block inserted before a modified line: comments are added
    (numbered), only the old modified line is un-numbered."""
    var before = string_list(
        String("    template = lookup()"),
        String(""),
        String("    chain = create(template, skip=True, **props)"),
        String("    return chain"),
    )
    var after = string_list(
        String("    template = lookup()"),
        String(""),
        String("    # explain"),
        String("    # second"),
        String("    # third"),
        String("    chain = create(template, skip=True, published=False, **props)"),
        String("    return chain"),
    )
    var rows = build_diff_rows(before, after)
    assert_equal(len(rows), 8)
    assert_equal(diff_row_line_label(rows[0]), String("1"))
    assert_equal(diff_row_line_label(rows[1]), String("2"))
    assert_equal(rows[2].kind, DIFF_ROW_REMOVED)
    assert_equal(diff_row_line_label(rows[2]), String(""))
    assert_equal(rows[3].kind, DIFF_ROW_ADDED)
    assert_equal(diff_row_line_label(rows[3]), String("3"))
    assert_equal(diff_row_line_label(rows[7]), String("7"))


def test_diff_view_renders_removed_rows_without_line_numbers() raises:
    """End-to-end through the NORMAL editor paint: a modified line shows the
    old version as a phantom removed row (present, NO line number, red bar)
    and the new version as a numbered added row. Context rows keep numbers."""
    var editor = _diff_editor(
        string_list(String("alpha"), String("old middle"), String("omega")),
        string_list(String("alpha"), String("new middle"), String("omega")),
    )
    var w = 60
    var h = 10
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Rows: 0 alpha(ctx,#), 1 old(phantom,no#), 2 new(added,#), 3 omega(ctx,#).
    assert_equal(_diff_row_text(canvas, 0, gutter_x, w), String("alpha"))
    assert_true(_diff_gutter_has_digit(canvas, 0, gutter_x))
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("old middle"))
    assert_true(not _diff_gutter_has_digit(canvas, 1, gutter_x))
    assert_true(_diff_row_has_red_bar(canvas, 1, gutter_x))
    assert_equal(_diff_row_text(canvas, 2, gutter_x, w), String("new middle"))
    assert_true(_diff_gutter_has_digit(canvas, 2, gutter_x))
    assert_equal(_diff_row_text(canvas, 3, gutter_x, w), String("omega"))
    assert_true(_diff_gutter_has_digit(canvas, 3, gutter_x))


def test_diff_view_modified_line_shows_old_removed_and_new_added() raises:
    """The porting.py shape: a comment inserted before a modified line. The
    old version of the changed line is matched to its new version (not the
    comment), so the phantom removed row renders directly above the new line —
    the comment floats above the pair, keeping old/new adjacent."""
    var editor = _diff_editor(
        string_list(
            String("    template = lookup()"),
            String("    chain = create(template, skip=True, **props)"),
            String("    return chain"),
        ),
        string_list(
            String("    template = lookup()"),
            String("    # force the flag"),
            String("    chain = create(template, skip=True, published=False, **props)"),
            String("    return chain"),
        ),
    )
    var w = 80
    var h = 12
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Rows: 0 template(#), 1 comment(#), 2 old-chain(phantom,no#), 3 new-chain(#),
    #       4 return(#). The removed line sits right above its matched new line.
    assert_true(_diff_gutter_has_digit(canvas, 0, gutter_x))
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("    # force the flag"))
    assert_true(_diff_gutter_has_digit(canvas, 1, gutter_x))
    assert_equal(
        _diff_row_text(canvas, 2, gutter_x, w),
        String("    chain = create(template, skip=True, **props)"),
    )
    assert_true(not _diff_gutter_has_digit(canvas, 2, gutter_x))
    assert_true(_diff_row_has_red_bar(canvas, 2, gutter_x))
    assert_equal(
        _diff_row_text(canvas, 3, gutter_x, w),
        String("    chain = create(template, skip=True, published=False, **props)"),
    )
    assert_true(_diff_gutter_has_digit(canvas, 3, gutter_x))


def test_diff_view_phantom_syntax_overlay() raises:
    """A removed (phantom) row carries its own before-file syntax: setting a
    keyword span on the phantom recolors those cells while keeping the red
    wash background."""
    var editor = _diff_editor(
        string_list(String("keep"), String("keyword gone")),
        string_list(String("keep")),
    )
    # The single phantom is "keyword gone"; color its first 7 bytes as keyword.
    var highlights = List[Highlight]()
    highlights.append(Highlight(0, 0, 7, Attr(SYN_KEYWORD, EDITOR_BG)))
    editor.diff_phantom_highlights = List[List[Highlight]]()
    editor.diff_phantom_highlights.append(highlights^)
    var w = 60
    var h = 8
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Rows: 0 keep(ctx), 1 "keyword gone"(phantom). Find the phantom row.
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("keyword gone"))
    assert_equal(canvas.get(gutter_x, 1).attr.fg, SYN_KEYWORD)        # 'k'
    assert_equal(canvas.get(gutter_x + 6, 1).attr.fg, SYN_KEYWORD)    # 'd'
    assert_equal(canvas.get(gutter_x, 1).attr.bg, DIFF_REM_BG)        # red wash kept


def test_diff_view_phantom_rows_scroll_horizontally() raises:
    """Removed (phantom) rows scroll horizontally with the code, their syntax
    spans shifted along — before, they stayed pinned at column 0, so the end
    of a long removed line could never be reviewed."""
    var editor = _diff_editor(
        string_list(String("keep"), String("0123456789keyword tail")),
        string_list(String("keep")),
    )
    var highlights = List[Highlight]()
    highlights.append(Highlight(0, 10, 17, Attr(SYN_KEYWORD, EDITOR_BG)))
    editor.diff_phantom_highlights = List[List[Highlight]]()
    editor.diff_phantom_highlights.append(highlights^)
    editor.scroll_x = 10
    var w = 60
    var h = 8
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("keyword tail"))
    assert_equal(canvas.get(gutter_x, 1).attr.fg, SYN_KEYWORD)        # 'k'
    assert_equal(canvas.get(gutter_x + 6, 1).attr.fg, SYN_KEYWORD)    # 'd'
    assert_true(canvas.get(gutter_x + 8, 1).attr.fg != SYN_KEYWORD)   # 't' of tail


def test_diff_view_long_phantom_widens_horizontal_scroll() raises:
    """A removed line wider than every current line sets the scroll range,
    and scrolling to its end sticks even with the caret on a short row
    (the per-frame clamp used to snap ``scroll_x`` back to that row's
    length)."""
    var editor = _diff_editor(
        string_list(String("keep"), String("x") * 100),
        string_list(String("keep")),
    )
    var view = Rect(0, 0, 40, 8)
    var max_x = editor.max_scroll_x(view)
    assert_equal(max_x, 100 - editor._content_width(view))
    editor.scroll_x = max_x
    editor.clamp_scroll(view)
    assert_equal(editor.scroll_x, max_x)


def test_diff_view_unhighlighted_text_uses_identifier_color() raises:
    """Real rows with no syntax spans render in the SYN_IDENT baseline (green),
    matching the normal editor — not white. Regression for the white-variable bug."""
    var editor = _diff_editor(
        string_list(String("keep")),
        string_list(String("keep"), String("foo bar baz")),
    )
    var w = 60
    var h = 8
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Row 1 is the added "foo bar baz" (a real buffer row, no highlights).
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("foo bar baz"))
    assert_equal(canvas.get(gutter_x, 1).attr.fg, SYN_IDENT)
    assert_equal(canvas.get(gutter_x + 4, 1).attr.fg, SYN_IDENT)


def test_diff_view_dims_unchanged_context_lines() raises:
    """Unchanged context rows are faded (fg+bg blended toward black) so the
    changed rows pop — turning their colors truecolor. Regression guard."""
    var editor = _diff_editor(
        string_list(String("ctx"), String("old")),
        string_list(String("ctx"), String("new")),
    )
    editor.review_palette = built_in_themes()[0].palette.copy()
    var w = 40
    var h = 8
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Row 0 is context "ctx": dimmed → truecolor fg + bg.
    var cell_attr = canvas.get(gutter_x, 0).attr
    assert_true((cell_attr.color_mode & FG_TRUECOLOR) != 0)
    assert_true((cell_attr.color_mode & BG_TRUECOLOR) != 0)


def test_diff_row_emphasis_marks_changed_spans() raises:
    """The character-level diff of a modified line marks exactly the changed
    byte span on each side ('foo bar' → 'foo baz': just the last char)."""
    var rows = build_diff_rows(string_list(String("foo bar")), string_list(String("foo baz")))
    # rows: [removed "foo bar", added "foo baz"].
    var emphasis = diff_row_emphasis(rows)
    assert_equal(rows[0].kind, DIFF_ROW_REMOVED)
    assert_equal(len(emphasis[0]), 1)
    assert_equal(emphasis[0][0][0], 6)     # 'r' at byte 6
    assert_equal(emphasis[0][0][1], 7)
    assert_equal(rows[1].kind, DIFF_ROW_ADDED)
    assert_equal(len(emphasis[1]), 1)
    assert_equal(emphasis[1][0][0], 6)     # 'z' at byte 6
    assert_equal(emphasis[1][0][1], 7)
    # A pure direct check of the byte-range helper too.
    var old_ranges = List[Tuple[Int, Int]]()
    var new_ranges = List[Tuple[Int, Int]]()
    intraline_ranges(String("abcXef"), String("abcYef"), old_ranges, new_ranges)
    assert_equal(len(old_ranges), 1)
    assert_equal(old_ranges[0][0], 3)
    assert_equal(old_ranges[0][1], 4)
    assert_equal(new_ranges[0][0], 3)
    assert_equal(new_ranges[0][1], 4)


def test_diff_row_emphasis_pairs_by_similarity() raises:
    """When a comment is inserted above a modified line, the change run is
    [removed code, added comment, added code]. Positional pairing would
    char-diff the code against the comment; similarity pairing matches the
    removed code with the *added code*, so emphasis lands on the real change
    and the comment stays unmarked."""
    var before = List[String]()
    before.append(String("x = foo(a, b)"))
    var after = List[String]()
    after.append(String("# explanatory comment"))
    after.append(String("x = foo(a, c)"))
    var rows = build_diff_rows(before, after)
    # rows: [removed "x = foo(a, b)", added "# ...", added "x = foo(a, c)"].
    assert_equal(rows[0].kind, DIFF_ROW_REMOVED)
    assert_equal(rows[1].kind, DIFF_ROW_ADDED)
    assert_equal(rows[2].kind, DIFF_ROW_ADDED)
    var emphasis = diff_row_emphasis(rows)
    # Removed code paired with added code: 'b'→'c' at byte 11 on each side.
    assert_equal(len(emphasis[0]), 1)
    assert_equal(emphasis[0][0][0], 11)
    assert_equal(emphasis[0][0][1], 12)
    # The comment is not char-diffed against anything.
    assert_equal(len(emphasis[1]), 0)
    assert_equal(len(emphasis[2]), 1)
    assert_equal(emphasis[2][0][0], 11)
    assert_equal(emphasis[2][0][1], 12)


def test_diff_row_partner_matches_across_inserted_comment() raises:
    """A comment inserted above a modified line: the removed code row matches
    the added code row (not the comment), and they point at each other; the
    comment is unmatched."""
    var before = List[String]()
    before.append(String("x = foo(a, b)"))
    var after = List[String]()
    after.append(String("# explanatory comment"))
    after.append(String("x = foo(a, c)"))
    var rows = build_diff_rows(before, after)
    # rows: [0 removed code, 1 added comment, 2 added code].
    var partner = diff_row_partner(rows)
    assert_equal(partner[0], 2)     # removed code → added code
    assert_equal(partner[2], 0)     # and back
    assert_equal(partner[1], -1)    # comment unmatched


def test_diff_row_partner_skips_dissimilar_in_restructure() raises:
    """A restructured block (a list literal rewritten as a dict) used to
    scatter: every removed line shares its deep indentation with every added
    line, so the similarity matcher paired unrelated lines and yanked the old
    rows above mismatched new ones. Now leading whitespace is ignored and weak
    pairs are refused, so only the genuine line modifications pair — the rest
    stays a clean removed-then-added block.

    Mirrors the ``auto__include=[...]`` → ``auto__include=dict(...)`` case."""
    var before = string_list(
        String("    auto__include=["), String("        'project',"),
        String("        'rating',"), String("    ],"),
    )
    before.append(String("        project_customer_journey=dict("))
    var after = List[String]()
    after.append(String("    auto__include=dict("))
    after.append(String("        project=dict(filter__include=True),"))
    after.append(String("        rating={},"))
    after.append(String("        project__customer_journey=dict("))
    var rows = build_diff_rows(before, after)
    # No line is unchanged, so it's one change run: 5 removed rows (before
    # order) then 4 added rows (after order).
    assert_equal(len(rows), 9)
    assert_equal(rows[0].kind, DIFF_ROW_REMOVED)
    assert_equal(rows[0].text, String("    auto__include=["))
    assert_equal(rows[4].text, String("        project_customer_journey=dict("))
    assert_equal(rows[5].kind, DIFF_ROW_ADDED)
    assert_equal(rows[5].text, String("    auto__include=dict("))
    assert_equal(rows[8].text, String("        project__customer_journey=dict("))
    var partner = diff_row_partner(rows)
    # Genuine modifications still pair (and point back at each other):
    # the ``project_customer_journey`` rename ...
    assert_equal(partner[4], 8)
    assert_equal(partner[8], 4)
    # ... and ``auto__include=`` changing its value type.
    assert_equal(partner[0], 5)
    assert_equal(partner[5], 0)
    # Unrelated rows must NOT be dragged onto dict-construction lines:
    # ``'project',`` (row 1) and the closing ``],`` (row 3) stay unmatched.
    assert_equal(partner[1], -1)
    assert_equal(partner[3], -1)


def test_diff_row_partner_big_run_pairs_reindented_lines() raises:
    """A change run too big for the similarity search (here 30 removed x 22
    added) used to be paired by position, so every removed row was placed
    above an unrelated added one and the review editor showed the block as a
    remove/add zigzag. Now the lines that only lost an indent level pair with
    their new selves, and the rest stays unmatched, removed-then-added.

    Mirrors a ``with transaction.atomic():`` block unwrapped in dryft."""
    var before = split_lines_no_trailing(String(
        "        with transaction.atomic():\n"
        "            session = (\n"
        "                ChatSession.objects.only(\n"
        "                    'session_id',\n"
        "                    'run_started_at',\n"
        "                    'agent_kind',\n"
        "                    'project_id',\n"
        "                )\n"
        "                .filter(pk=session_pk)\n"
        "                .first()\n"
        "            )\n"
        "            if session is None or session.run_started_at >= cutoff:\n"
        "                continue\n"
        "\n"
        "            logger.error(\n"
        "                'chat turn remained open after its timeout',\n"
        "                extra={\n"
        "                    'stalled_chat_turn': {\n"
        "                        'session_id': str(session.session_id),\n"
        "                        'session_pk': session.pk,\n"
        "                        'run_started_at': session.run_started_at,\n"
        "                        'agent_kind': session.agent_kind,\n"
        "                        'conversation_type': session.conversation_type,\n"
        "                        'project_pk': session.project_id,\n"
        "                    }\n"
        "                },\n"
        "            )\n"
        "            session.stalled_run_reported_started_at = session.run_started_at\n"
        "            session.save(update_fields=['stalled_run_reported_started_at'])\n"
        "            reported += 1\n"
    ))
    var after = split_lines_no_trailing(String(
        "        session = ChatSession.objects.only('session_id', 'project_id',\n"
        "        ).filter(pk=session_pk).first()\n"
        "        if session is None or session.run_started_at >= cutoff:\n"
        "            continue\n"
        "        # Only if the marker is still the one read.\n"
        "        is_cleared = ChatSession.objects.filter(pk=session.pk).update(run_started_at=None)\n"
        "        if not is_cleared:\n"
        "            continue\n"
        "        logger.error(\n"
        "            'chat turn remained open after its timeout',\n"
        "            extra={\n"
        "                'stalled_chat_turn': {\n"
        "                    'session_id': str(session.session_id),\n"
        "                    'session_pk': session.pk,\n"
        "                    'run_started_at': session.run_started_at,\n"
        "                    'agent_kind': session.agent_kind,\n"
        "                    'conversation_type': session.conversation_type,\n"
        "                    'project_pk': session.project_id,\n"
        "                }\n"
        "            },\n"
        "        )\n"
        "        reported += 1\n"
    ))
    var rows = build_diff_rows(before, after)
    # No line is unchanged: one run, all removed rows then all added rows.
    var removed_count = len(before)
    assert_equal(len(rows), removed_count + len(after))
    assert_true(removed_count * len(after) > 400)
    var partner = diff_row_partner(rows)
    # The re-indented ``logger.error(...)`` block pairs line for line.
    for row in range(13):
        assert_equal(partner[14 + row], removed_count + 8 + row)
        assert_equal(partner[removed_count + 8 + row], 14 + row)
    assert_equal(partner[29], removed_count + 21)       # reported += 1
    # So does the re-indented ``if``, and within the gap above it the
    # ``.filter(...)`` line by similarity.
    assert_equal(partner[11], removed_count + 2)
    assert_equal(partner[8], removed_count + 1)
    # Lines with no counterpart are never paired.
    assert_equal(partner[0], -1)                # with transaction.atomic():
    assert_equal(partner[27], -1)               # session.stalled_... = ...
    assert_equal(partner[28], -1)               # session.save(...)
    assert_equal(partner[removed_count + 5], -1)        # is_cleared = ...


def test_diff_view_intraline_emphasis_render() raises:
    """The rendered diff emphasizes the changed characters: a stronger green
    on the new line's changed bytes and a stronger red on the old (phantom)
    line's, while the unchanged parts keep the faint wash."""
    var editor = _diff_editor(string_list(String("foo bar")), string_list(String("foo baz")))
    var w = 40
    var h = 6
    var canvas = Canvas(w, h)
    editor.paint(canvas, Rect(0, 0, w, h), False)
    var gutter_x = editor._total_gutter()
    # Row 0 = phantom "foo bar": 'r' (byte 6) gets the strong red, 'f' the wash.
    assert_equal(_diff_row_text(canvas, 0, gutter_x, w), String("foo bar"))
    assert_equal(canvas.get(gutter_x, 0).attr.bg, DIFF_REM_BG)
    assert_equal(canvas.get(gutter_x + 6, 0).attr.bg, DIFF_REM_EMPH)
    # Row 1 = added "foo baz": 'z' (byte 6) strong green, 'f' the wash.
    assert_equal(_diff_row_text(canvas, 1, gutter_x, w), String("foo baz"))
    assert_equal(canvas.get(gutter_x, 1).attr.bg, DIFF_ADD_BG)
    assert_equal(canvas.get(gutter_x + 6, 1).attr.bg, DIFF_ADD_EMPH)


def test_goto_change_chunk_navigates_and_builds_preview() raises:
    """Ctrl+Shift+Down/Up walks between change chunks, parking the caret
    at each chunk start and stamping a ``pending_git_revert`` carrying the
    old (HEAD) lines for the inline-diff preview."""
    var head = String("a\nb\nc\nd\ne\nf\n")
    var editor = Editor(String("a\nB\nc\nd\nE\nf\n"))
    editor.git_changes_visible = True
    editor.set_git_head_text(head, True)
    var marks = diff_buffer_against_head(head, editor.buffer.lines)
    editor.set_git_changes(marks^)
    var view = Rect(0, 0, 80, 24)
    # Two modified chunks: row 1 ("B") and row 4 ("E").
    assert_true(editor.goto_change_chunk(1, view))
    assert_equal(editor.selections[0].row, 1)
    var req1 = editor.consume_git_revert_request()
    assert_true(Bool(req1))
    var r1 = req1.value().copy()
    assert_equal(r1.row, 1)
    assert_equal(r1.new_count, 1)
    assert_equal(len(r1.head_lines), 1)
    assert_equal(r1.head_lines[0], String("b"))
    # Next chunk.
    assert_true(editor.goto_change_chunk(1, view))
    assert_equal(editor.selections[0].row, 4)
    var req2 = editor.consume_git_revert_request()
    assert_true(Bool(req2))
    assert_equal(req2.value().head_lines[0], String("e"))
    # No chunk past the last one.
    assert_true(not editor.goto_change_chunk(1, view))
    # Walk back up.
    assert_true(editor.goto_change_chunk(-1, view))
    assert_equal(editor.selections[0].row, 1)


def test_revert_chunk_at_cursor_restores_head() raises:
    """Cmd+Alt+Z reverts the chunk under the caret straight to HEAD."""
    var head = String("a\nb\nc\n")
    var editor = Editor(String("a\nBETA\nc\n"))
    editor.git_changes_visible = True
    editor.set_git_head_text(head, True)
    var marks = diff_buffer_against_head(head, editor.buffer.lines)
    editor.set_git_changes(marks^)
    editor.move_to(1, 0, False)
    assert_true(editor.revert_chunk_at_cursor())
    assert_equal(editor.buffer.line(1), String("b"))
    # A caret on an unchanged line has nothing to revert.
    var ed2 = Editor(String("a\nb\nc\n"))
    ed2.set_git_head_text(String("a\nb\nc\n"), True)
    var marks2 = diff_buffer_against_head(String("a\nb\nc\n"), ed2.buffer.lines)
    ed2.set_git_changes(marks2^)
    ed2.move_to(0, 0, False)
    assert_true(not ed2.revert_chunk_at_cursor())


def test_local_changes_open_records_status_for_non_repo() raises:
    """Pointing the widget at a directory that isn't a git repo makes git
    report nothing; ``open`` should record a
    user-readable status string and end up with no files."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    assert_true(local_changes.active)
    assert_equal(len(local_changes.files), 0)
    assert_true(len(local_changes.status_message.as_bytes()) > 0)
    local_changes.close()
    assert_false(local_changes.active)


def test_local_changes_swallows_unbound_command_chords() raises:
    """Regression: the sidebar's bare-letter git shortcuts matched on the
    key code alone, so an unbound ⌘ chord had its letter read as the
    shortcut while the sidebar owned input — ⌘P ran a pull, ⌘M merged.
    They must be swallowed instead."""
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    _ = local_changes.handle_key(_key(UInt32(0x70), MOD_META), screen, registry)   # ⌘P
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(UInt32(0x4D), MOD_META), screen, registry)   # ⌘M
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(UInt32(0x64), MOD_META), screen, registry)   # ⌘D
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    # Bare 'p' still pulls — the guard must not disarm the real shortcut.
    _ = local_changes.handle_key(_key(UInt32(0x70)), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_PULL)
    local_changes.release()


def test_local_changes_shift_tab_still_cycles_focus_backward() raises:
    """Shift isn't a command modifier, so the chord guard must let
    Shift+Tab through — and capital-letter shortcuts ('M' merge, 'P'
    push) with it."""
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    var local_changes = _local_changes_with_branches()
    # Backward from Branches is the Files group's last stop, Staged.
    _ = local_changes.handle_key(_key(KEY_TAB, MOD_SHIFT), screen, registry)
    assert_equal(local_changes.focus, _PANE_RIGHT_STAGED)
    # Shift+M on a non-current branch asks how to merge it.
    local_changes.focus = _PANE_BRANCHES
    local_changes.selected_branch = 1                       # feature-x
    _ = local_changes.handle_key(_key(UInt32(0x4D), MOD_SHIFT), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_MERGE_CHOICE)
    local_changes.overlay = _OVERLAY_NONE
    # Shift+P pushes.
    _ = local_changes.handle_key(_key(UInt32(0x50), MOD_SHIFT), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_PUSH)
    _drain_git_op(local_changes)
    local_changes.release()


def test_local_changes_space_on_branch_checks_it_out() raises:
    """Space on a non-current branch row spawns ``git checkout <name>``
    through the async runner (recorded as ``_GITOP_CHECKOUT``) rather
    than falling through to the files-pane staging path."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(Event.key_event(KEY_SPACE), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_CHECKOUT)
    assert_true(local_changes.git_runner.is_active())
    # Drain the child so the test doesn't leave a zombie behind. The
    # checkout fails immediately (the directory isn't a repo).
    _drain_git_op(local_changes)
    assert_false(local_changes.git_runner.is_active())


def test_local_changes_space_on_current_branch_is_a_noop() raises:
    """Space on the already-checked-out row reports and spawns nothing —
    no point paying for a git invocation to land where we already are.
    "Already on X" is a success, so it goes to the non-modal sub-title
    flash rather than a box the user has to dismiss."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 0                       # main, is_current
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(Event.key_event(KEY_SPACE), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_true(String("main") in local_changes.flash_message)


def test_local_changes_commit_message_url_is_underlined() raises:
    """A URL in a commit message paints as an underlined blue link so it
    reads as clickable. The rest of the message row keeps the plain info
    color."""
    var local_changes = _local_changes_with_commit_url()
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 200, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var bounds = screen
    # Message body is row 3 of the ``git show`` text; the info panel's
    # body starts one row below its header.
    var y = local_changes._list_top(bounds) + 1 + 3
    var x0 = local_changes._diff_left(bounds) + display_columns(String("    Fix per "))
    var link = canvas.get(x0, y)
    assert_equal(link.glyph, String("h"))
    assert_true((link.attr.style & STYLE_UNDERLINE) != 0)
    assert_equal(link.attr.fg, LIGHT_BLUE)
    # Last character of the URL is underlined; the space before it isn't.
    var last = canvas.get(
        x0 + display_columns(String("https://example.com/issues/7")) - 1, y,
    )
    assert_equal(last.glyph, String("7"))
    assert_true((last.attr.style & STYLE_UNDERLINE) != 0)
    assert_true((canvas.get(x0 - 1, y).attr.style & STYLE_UNDERLINE) == 0)


def test_local_changes_click_on_commit_message_url_opens_browser() raises:
    """Clicking the URL span queues it for ``open_url`` and leaves the
    line cursor alone; clicking one column short of it is an ordinary
    cursor move."""
    var local_changes = _local_changes_with_commit_url()
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 200, 40)
    var bounds = screen
    var y = local_changes._list_top(bounds) + 1 + 3
    var x0 = local_changes._diff_left(bounds) + display_columns(String("    Fix per "))
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 + 4, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(
        local_changes.consume_open_url(), String("https://example.com/issues/7"),
    )
    # Drained by the consume — the desktop must not re-open it next frame.
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    assert_equal(local_changes.info.cursor, 0)
    # Just left of the link: no URL, cursor moves onto the row.
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 - 1, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    assert_equal(local_changes.info.cursor, 3)


def _drag_git_divider(
    mut local_changes: LocalChanges, start: Point, to: Point, screen: Rect,
    mut registry: GrammarRegistry,
) raises:
    _ = local_changes.handle_mouse(
        Event.mouse_event(start, MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    _ = local_changes.handle_mouse(
        Event.mouse_event(to, MOUSE_BUTTON_LEFT, True, True),
        screen, registry,
    )
    _ = local_changes.handle_mouse(
        Event.mouse_event(to, MOUSE_BUTTON_LEFT, False, False),
        screen, registry,
    )


def test_local_changes_sidebar_splitter_drag_resizes_right_pane() raises:
    """Dragging the vertical ``│`` divider moves it with the pointer, from
    a 1-cell sidebar out to nearly the whole width, and the size is a
    fraction: the same drag holds its share of a wider window."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var screen = Rect(0, 0, 200, 40)
    var registry = GrammarRegistry()
    var default_w = local_changes._sidebar_width(screen)
    assert_true(default_w > 2 and default_w < 100)
    assert_equal(local_changes.pointer_shape(Point(default_w, 10)), String(""))
    local_changes._layout_splits(screen)
    assert_equal(
        local_changes.pointer_shape(Point(default_w, 10)), String("ew-resize"),
    )
    _drag_git_divider(local_changes, Point(default_w, 10), Point(30, 10), screen, registry)
    assert_equal(local_changes._sidebar_width(screen), 30)
    _drag_git_divider(local_changes, Point(30, 10), Point(2, 10), screen, registry)
    assert_equal(local_changes._sidebar_width(screen), 2)
    _drag_git_divider(local_changes, Point(2, 10), Point(180, 10), screen, registry)
    assert_equal(local_changes._sidebar_width(screen), 180)
    # Twice as wide: the divider keeps its share of the space.
    var wide = local_changes._sidebar_width(Rect(0, 0, 400, 40))
    assert_true(wide >= 358 and wide <= 362)
    local_changes.close()


def test_local_changes_panel_divider_drag_and_reset() raises:
    """The ``─`` divider under the Files panel drags with the pointer, and
    a double click puts it back."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var screen = Rect(0, 0, 120, 40)
    var registry = GrammarRegistry()
    var rows = local_changes._pane_rows(screen)
    var div_y = rows[0] + rows[1]
    _drag_git_divider(
        local_changes, Point(5, div_y), Point(5, div_y + 6), screen, registry,
    )
    var moved = local_changes._pane_rows(screen)
    assert_equal(moved[0] + moved[1], div_y + 6)
    _ = local_changes.handle_mouse(
        Event.mouse_event(
            Point(5, div_y + 6), MOUSE_BUTTON_LEFT, True, False,
            click_count=2,
        ),
        screen, registry,
    )
    var back = local_changes._pane_rows(screen)
    assert_equal(back[0] + back[1], div_y)
    local_changes.close()


def test_git_state_mtimes_zero_for_non_repo() raises:
    """``git_state_mtimes`` returns zeros for a directory that isn't a
    git repo, and for the empty-string root. The desktop's polling
    loop reads the zero baseline as "no comparison yet" and skips
    invalidation, so this is the contract that keeps non-git projects
    from getting spurious refreshes."""
    var dir = _temp_path(String("_git_mtime_nogit"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var mtimes = git_state_mtimes(dir)
    assert_true(mtimes.is_zero())
    var empty = git_state_mtimes(String(""))
    assert_true(empty.is_zero())
    _rm_rf(dir)


def test_git_state_mtimes_nonzero_after_init_commit() raises:
    """A fresh ``git init`` + commit produces a nonzero fingerprint (HEAD,
    index, and reflog) — the polling loop's "something changed" comparison
    only fires once a real baseline exists — and a second commit changes it."""
    var dir = _temp_path(String("_git_mtime_init"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    var f = join_path(dir, String("a.txt"))
    assert_true(write_file(f, String("hello\n")))
    var add = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit^)
    var mtimes = git_state_mtimes(dir)
    assert_true(mtimes.head_mtime != Int64(0))
    assert_true(mtimes.index_mtime != Int64(0))
    # The HEAD reflog exists after the first commit — it's the field that
    # actually moves on a *subsequent* commit (the ``.git/HEAD`` symref does
    # not), so the poll relies on it to notice commits.
    assert_true(mtimes.reflog_mtime != Int64(0))
    assert_true(mtimes.reflog_size != Int64(0))
    # equals() returns True for itself, False for a zero baseline.
    assert_true(mtimes.equals(mtimes))
    var zero = GitStateMtimes.zero()
    assert_true(not mtimes.equals(zero))
    assert_true(zero.is_zero())
    # Regression: a second commit must change the fingerprint even though
    # ``.git/HEAD`` (the symref) never moves. The reflog grows by one entry,
    # so size alone flips ``equals`` — this is what makes the gutter notice a
    # commit made in the in-app terminal (no host focus-gain to force a
    # refresh).
    assert_true(write_file(f, String("hello\nworld\n")))
    var add2 = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add2^)
    var commit2 = string_list(
        String("commit"), String("-q"), String("-m"), String("second"),
    )
    _ = _run_git(dir, commit2^)
    var later_mtimes = git_state_mtimes(dir)
    assert_true(not later_mtimes.equals(mtimes))
    assert_true(later_mtimes.reflog_size != mtimes.reflog_size)
    _rm_rf(dir)


def _touch_m(path: String, stamp: String) raises:
    """Set ``path``'s mtime to ``stamp`` (``touch -t`` form,
    ``[[CC]YY]MMDDhhmm``)."""
    var argv = string_list(String("touch"), String("-m"), String("-t"), stamp)
    argv.append(path)
    var result = capture_command(argv)
    if result.status != 0:
        raise Error(String("touch failed on ") + path + String(": ") + result.stderr)


def test_git_status_poll_leaves_the_index_alone() raises:
    """A status poll must not rewrite ``.git/index``.

    ``git status`` normally refreshes the index as a side effect of
    stat'ing the worktree and writes it back — which takes
    ``.git/index.lock``. The desktop runs ``git status`` every 2 s for
    the status-bar dirty flag (``GitStatusPoller``) and the Local Changes
    view once a second (``git_status_argv``), so a few times a minute
    *per open window* we were competing
    for that lock with whatever else the user has running in the repo (a
    shell, an agent, a hook), which fails with "Unable to create
    '.../index.lock': File exists". ``git_argv`` passes
    ``--no-optional-locks`` to stop it.

    The observable is the index mtime. We commit (which writes the index),
    backdate the index to 2020 — so a rewrite now would show at ``stat``'s
    one-second granularity — then rewrite the tracked file with identical
    content so its cached stat data (backdated to 2019 before the add)
    goes stale and a refresh would have something to write.
    The worktree is still clean, so the poll's *result* is unchanged
    either way; only the write is at issue."""
    var dir = _temp_path(String("_git_nolock"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    var f = join_path(dir, String("a.txt"))
    assert_true(write_file(f, String("alpha\n")))
    _touch_m(f, String("201901010000"))
    var add = string_list(String("add"), String("a.txt"))
    assert_equal(_run_git(dir, add^), 0)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    assert_equal(_run_git(dir, commit^), 0)
    # Backdate the index so a rewrite would be visible at ``stat``'s
    # one-second resolution, then make the index's stat cache stale.
    _touch_m(join_path(dir, String(".git/index")), String("202001010000"))
    assert_true(write_file(f, String("alpha\n")))
    var before = git_state_mtimes(dir)
    # The backdate took (2020-01-01 in any time zone is before 1.6e9).
    assert_true(before.index_mtime != Int64(0))
    assert_true(before.index_mtime < Int64(1_600_000_000))
    var statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 0)       # same content: nothing to report
    var after = git_state_mtimes(dir)
    assert_equal(Int(after.index_mtime), Int(before.index_mtime))
    _rm_rf(dir)


def test_stage_unstage_round_trip_against_real_git() raises:
    """End-to-end: spin up a throwaway git repo, modify a file, walk it
    through stage_file → fetch_git_status → unstage_file. Asserts the
    porcelain X/Y columns flip the way we expect, which is the contract
    the LocalChanges UI is built on. Line staging has its own suite,
    ``test_line_staging.mojo``."""
    var dir = _temp_path(String("_stage_int"))
    _rm_rf(dir)
    _ensure_dir(dir)
    # ``git init -q`` so we don't pollute test output. Pass ``-b main``
    # to avoid the default-branch warning that newer git emits — we
    # don't care which branch, just that the call succeeds.
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    # Configure user so commit doesn't fail; ``-c`` per-invocation would
    # be cleaner but we'd have to plumb it through every helper call.
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    # Initial commit of a known-content file.
    var f = join_path(dir, String("a.txt"))
    assert_true(write_file(f, String("alpha\nbeta\ngamma\n")))
    var add_initial = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add_initial^)
    var commit_args = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit_args^)
    # Modify the file.
    assert_true(write_file(f, String("alpha\nbeta-modified\ngamma\n")))
    # Status should show ' M a.txt'.
    var statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 1)
    assert_equal(Int(statuses[0].staged), 0x20)
    assert_equal(Int(statuses[0].worktree), 0x4D)    # 'M'
    assert_equal(statuses[0].path, String("a.txt"))
    # Stage the whole file.
    assert_true(stage_file(dir, String("a.txt")))
    statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 1)
    assert_equal(Int(statuses[0].staged), 0x4D)      # 'M'
    assert_equal(Int(statuses[0].worktree), 0x20)
    # Unstage and verify it bounces back.
    assert_true(unstage_file(dir, String("a.txt")))
    statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 1)
    assert_equal(Int(statuses[0].staged), 0x20)
    assert_equal(Int(statuses[0].worktree), 0x4D)
    _rm_rf(dir)


def test_fetch_git_status_expands_untracked_directories() raises:
    """A brand-new folder must show up as one status row per file inside
    it, not as a single collapsed ``dir/`` row.

    Plain ``git status --porcelain`` collapses a wholly-untracked
    directory, and a directory row is useless to the Local-changes view:
    it has no diff, can't be opened, and hides how many files the folder
    brought in. ``fetch_git_status`` passes ``--untracked-files=all`` to
    prevent that; this pins the behavior."""
    var dir = _temp_path(String("_status_uall"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var sub = join_path(dir, String("newdir"))
    _ensure_dir(sub)
    var nested = join_path(sub, String("nested"))
    _ensure_dir(nested)
    assert_true(write_file(join_path(sub, String("one.txt")), String("1\n")))
    assert_true(write_file(join_path(sub, String("two.txt")), String("2\n")))
    assert_true(
        write_file(join_path(nested, String("three.txt")), String("3\n")),
    )
    var statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 3)
    var seen_one = False
    var seen_two = False
    var seen_three = False
    for ref status in statuses:
        # Every row is untracked ('?' in both columns) and names a file
        # — no row may end in '/'.
        assert_equal(Int(status.staged), 0x3F)
        assert_equal(Int(status.worktree), 0x3F)
        var bytes = status.path.as_bytes()
        assert_true(len(bytes) > 0 and bytes[len(bytes) - 1] != 0x2F)
        if status.path == String("newdir/one.txt"):
            seen_one = True
        if status.path == String("newdir/two.txt"):
            seen_two = True
        if status.path == String("newdir/nested/three.txt"):
            seen_three = True
    assert_true(seen_one)
    assert_true(seen_two)
    assert_true(seen_three)
    _rm_rf(dir)


def test_local_changes_files_panel_is_a_tree() raises:
    """The Files panel shows changed paths as a tree: directory rows,
    then their contents indented with basenames only — not one full-path
    row per file. Pins three things: the tree ordering of ``files``
    (dirs first at every level, then case-insensitive, so flat file
    indices walk the painted tree top-to-bottom), the derived
    ``file_rows`` (labels / indents / file back-references), and that
    directory rows carry ``file_index == -1``."""
    var dir = _temp_path(String("_files_tree"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var sub = join_path(dir, String("newdir"))
    _ensure_dir(sub)
    var nested = join_path(sub, String("nested"))
    _ensure_dir(nested)
    assert_true(write_file(join_path(dir, String("a.txt")), String("a\n")))
    assert_true(write_file(join_path(dir, String("zz.txt")), String("z\n")))
    assert_true(write_file(join_path(sub, String("one.txt")), String("1\n")))
    assert_true(write_file(join_path(sub, String("two.txt")), String("2\n")))
    assert_true(
        write_file(join_path(nested, String("three.txt")), String("3\n")),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    # Model order: newdir/ subtree first (dirs before files at the top
    # level), nested/ before newdir's own files, then the root files.
    assert_equal(len(local_changes.files), 5)
    assert_equal(local_changes.files[0].path, String("newdir/nested/three.txt"))
    assert_equal(local_changes.files[1].path, String("newdir/one.txt"))
    assert_equal(local_changes.files[2].path, String("newdir/two.txt"))
    assert_equal(local_changes.files[3].path, String("a.txt"))
    assert_equal(local_changes.files[4].path, String("zz.txt"))
    # Display rows: two directory headers, then basenames at their depth.
    assert_equal(len(local_changes.file_rows), 7)
    assert_equal(local_changes.file_rows[0].file_index, -1)
    assert_equal(local_changes.file_rows[0].indent, 0)
    assert_equal(local_changes.file_rows[0].label, String("newdir/"))
    assert_equal(local_changes.file_rows[1].file_index, -1)
    assert_equal(local_changes.file_rows[1].indent, 1)
    assert_equal(local_changes.file_rows[1].label, String("nested/"))
    assert_equal(local_changes.file_rows[2].file_index, 0)
    assert_equal(local_changes.file_rows[2].indent, 2)
    assert_equal(local_changes.file_rows[2].label, String("three.txt"))
    assert_equal(local_changes.file_rows[3].file_index, 1)
    assert_equal(local_changes.file_rows[3].indent, 1)
    assert_equal(local_changes.file_rows[3].label, String("one.txt"))
    assert_equal(local_changes.file_rows[4].file_index, 2)
    assert_equal(local_changes.file_rows[4].indent, 1)
    assert_equal(local_changes.file_rows[4].label, String("two.txt"))
    assert_equal(local_changes.file_rows[5].file_index, 3)
    assert_equal(local_changes.file_rows[5].indent, 0)
    assert_equal(local_changes.file_rows[5].label, String("a.txt"))
    assert_equal(local_changes.file_rows[6].file_index, 4)
    assert_equal(local_changes.file_rows[6].indent, 0)
    assert_equal(local_changes.file_rows[6].label, String("zz.txt"))
    local_changes.release()
    _rm_rf(dir)


def test_local_changes_untracked_file_shows_its_whole_contents() raises:
    """Selecting an untracked file must fill the Unstaged panel with the
    whole file as ``+`` rows.

    Neither whole-tree fetch can see an untracked file — ``git diff``
    walks the index — so before ``compute_untracked_diff`` the panel held
    nothing but the "press Space to stage it" note. That note stays (the
    file really isn't tracked), followed by the synthesized
    ``/dev/null`` → worktree diff."""
    var dir = _temp_path(String("_untracked_diff"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    # A committed file so HEAD resolves; the untracked one is the subject.
    assert_true(
        write_file(join_path(dir, String("tracked.txt")), String("base\n")),
    )
    var add = string_list(String("add"), String("tracked.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit^)
    assert_true(
        write_file(
            join_path(dir, String("fresh.txt")),
            String("first line\nsecond line\nthird line\n"),
        ),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    # ``??`` in both columns — one row, the untracked file.
    assert_equal(len(local_changes.files), 1)
    assert_equal(local_changes.files[0].path, String("fresh.txt"))
    assert_equal(Int(local_changes.files[0].staged), 0x3F)
    assert_equal(Int(local_changes.files[0].worktree), 0x3F)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    # Every content line shows up as an addition row.
    var want = string_list(
        String("first line"), String("second line"), String("third line"),
    )
    for w in range(len(want)):
        var found = False
        for line_index in range(len(local_changes.unstaged.lines)):
            if local_changes.unstaged.lines[line_index] == want[w] \
                    and local_changes.unstaged.kind[line_index] == _LINE_ADD:
                found = True
                break
        assert_true(found)
    # The hint survives above the diff, and nothing claims there are no
    # unstaged changes.
    var saw_hint = False
    for ref line in local_changes.unstaged.lines:
        if String("untracked") in line:
            saw_hint = True
        assert_false(
            (String("no unstaged changes") in line),
        )
    assert_true(saw_hint)
    # The diff is cached on the entry in git's own new-file shape, so the
    # line-level staging path can build a patch from it.
    var stored = local_changes.files[0].unstaged_diff
    assert_true(String("new file mode") in stored)
    assert_true(String("@@ -0,0 +1,3 @@") in stored)
    # And that patch really applies: staging just ``+second line`` puts
    # that one line in the index and leaves the other two unstaged
    # (status ``AM``). This is the payoff of caching a genuine unified
    # diff rather than only rendering the file's text.
    var diff_lines_of = split_lines(stored)
    var target = -1
    for diff_line_index in range(len(diff_lines_of)):
        if diff_lines_of[diff_line_index] == String("+second line"):
            target = diff_line_index
            break
    assert_true(target > 0)
    var patch = build_minimal_patch(stored, target, False)
    assert_true(len(patch.as_bytes()) > 0)
    assert_true(apply_patch_to_index(dir, patch, False))
    var after = fetch_git_status(dir)
    assert_equal(len(after), 1)
    assert_equal(Int(after[0].staged), 0x41)      # 'A'
    assert_equal(Int(after[0].worktree), 0x4D)    # 'M'
    local_changes.close()
    _rm_rf(dir)


def test_local_changes_fetches_only_the_selected_files_diff() raises:
    """The files list holds the diff of the row that's shown and no
    other, and a staged rename still reads as a rename: its diff is
    limited to both of its paths, not just the new one."""
    var dir = _temp_path(String("_lazy_diff"))
    _init_repo_with_commit(dir)
    _ = _run_git(dir, string_list(String("mv"), String("f.txt"), String("a.txt")))
    assert_true(write_file(join_path(dir, String("z.txt")), String("new\n")))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 2)
    assert_equal(local_changes.files[0].path, String("a.txt"))
    assert_false(local_changes.files[0].diffs_loaded)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    assert_true(local_changes.files[0].diffs_loaded)
    assert_true(String("rename from f.txt") in local_changes.files[0].staged_diff)
    assert_false(String("new file mode") in local_changes.files[0].staged_diff)
    assert_false(local_changes.files[1].diffs_loaded)
    assert_equal(len(local_changes.files[1].unstaged_diff.as_bytes()), 0)
    local_changes.close()
    _rm_rf(dir)


def test_local_changes_untracked_empty_file_has_no_body_rows() raises:
    """A zero-byte untracked file has no content to differ, so git emits
    the ``new file mode`` header and stops — no ``---``/``+++`` pair, no
    hunk. The panel keeps the hint and paints no ``+`` rows rather than
    inventing a phantom line."""
    var dir = _temp_path(String("_untracked_empty"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    assert_true(write_file(join_path(dir, String("empty.txt")), String("")))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 1)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var stored = local_changes.files[0].unstaged_diff
    assert_true(String("new file mode") in stored)
    assert_false(String("@@") in stored)
    var saw_hint = False
    for line_index in range(len(local_changes.unstaged.lines)):
        if String("untracked") in local_changes.unstaged.lines[line_index]:
            saw_hint = True
        assert_true(local_changes.unstaged.kind[line_index] != _LINE_ADD)
    assert_true(saw_hint)
    local_changes.close()
    _rm_rf(dir)


def _init_repo_with_a_merge() raises -> String:
    """Throwaway repo whose ``main`` ends in a real merge commit:

        base ── main work ──── M   (main)
             └ feat one ─ feat two (feature)"""
    var dir = _temp_path(String("_merge_log"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    if _run_git(dir, init_args^) != 0:
        raise Error("git init failed in " + dir)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    _ = _commit_file(
        dir, String("base.txt"), String("base\n"), String("base"),
    )
    _ = _checkout_new(dir, String("feature"))
    _ = _commit_file(
        dir, String("one.txt"), String("one\n"), String("feat one"),
    )
    _ = _commit_file(
        dir, String("two.txt"), String("two\n"), String("feat two"),
    )
    _ = _checkout(dir, String("main"))
    _ = _commit_file(
        dir, String("main.txt"), String("main\n"), String("main work"),
    )
    var m = string_list(
        String("merge"), String("-q"), String("--no-ff"), String("feature"),
        String("-m"), String("Merge feature"),
    )
    if _run_git(dir, m^) != 0:
        raise Error("git merge failed in " + dir)
    return dir^


def test_merge_commit_log_lists_the_commits_it_brought_in() raises:
    """A merge row in the commit log used to be a dead end: ``git show``
    on a merge prints the header and no diff, so selecting the one commit
    you most want to inspect showed nothing but its own message.

    Three things have to hold: the log lists the merged-in commits (git
    does that for us, but ``%p`` parsing must not drop rows), the merge
    row identifies itself as a merge, and the two merge-only fetches
    return the side branch's commits and its diff."""
    var dir = _init_repo_with_a_merge()
    var commits = fetch_git_commits(dir, 50)
    # base, feat one, feat two, main work, M — all five, merge first.
    assert_equal(len(commits), 5)
    assert_equal(commits[0].subject, String("Merge feature"))
    assert_true(commits[0].is_merge())
    var subjects = String("")
    for commit_index in range(len(commits)):
        subjects += commits[commit_index].subject + String("\n")
        # Every non-merge row has exactly one parent (or none, for base).
        if commit_index != 0:
            assert_false(commits[commit_index].is_merge())
    assert_true(String("feat one") in subjects)
    assert_true(String("feat two") in subjects)
    # The merge's first parent is the mainline side, not the branch.
    var mainline = commits[0].first_parent()
    assert_true(len(mainline.as_bytes()) > 0)
    var main_work = String("")
    for ref commit in commits:
        if commit.subject == String("main work"):
            main_work = commit.short_sha
    assert_equal(mainline, main_work)
    # The merged-in list is the side branch only: its two commits, and
    # neither the merge itself nor the mainline commit it landed on.
    var merged = fetch_merged_commits(dir, commits[0].short_sha)
    assert_true(String("feat one") in merged)
    assert_true(String("feat two") in merged)
    assert_false(String("Merge feature") in merged)
    assert_false(String("main work") in merged)
    # And a non-merge commit has nothing behind it.
    assert_equal(len(fetch_merged_commits(dir, main_work).as_bytes()), 0)
    # ``git show --first-parent`` gives the merge a diff: what it brought
    # in. Bare ``git show`` on a merge stops after the header.
    var show = fetch_commit_show(dir, commits[0].short_sha)
    assert_true(String("Merge feature") in show)
    assert_true(String("one.txt") in show)
    assert_true(String("two.txt") in show)
    assert_false(String("main.txt") in show)
    _rm_rf(dir)


def test_merge_commit_info_panel_shows_merged_commits_section() raises:
    """The view side: the merged-in log lands in the info panel between
    the commit metadata and the diff, with a counted header."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    local_changes._populate_commit_info(
        String(
            "commit abc1234\nMerge: 1111111 2222222\n\n"
            "    Merge feature\n"
            "diff --git a/one.txt b/one.txt\n"
            "--- /dev/null\n+++ b/one.txt\n@@ -0,0 +1 @@\n+one\n"
        ),
        String("2222222  2026-08-05  Test\n    feat two\n\n"
               "1111112  2026-08-05  Test\n    feat one\n"),
        registry,
    )
    var joined = String("")
    for ref line in local_changes.info.lines:
        joined += line + String("\n")
    assert_true(String("Merged 2 commits:") in joined)
    assert_true(String("feat one") in joined)
    assert_true(String("feat two") in joined)
    # Section order: metadata, then the merged list, then the diff.
    var metadata_row = -1
    var merged_row = -1
    var diff_row = -1
    for line_index in range(len(local_changes.info.lines)):
        if (String("Merge feature") in local_changes.info.lines[line_index]) and metadata_row < 0:
            metadata_row = line_index
        if String("Merged 2 commits:") in local_changes.info.lines[line_index]:
            merged_row = line_index
        if (String("one.txt") in local_changes.info.lines[line_index]) and diff_row < 0:
            diff_row = line_index
    assert_true(
        metadata_row >= 0 and merged_row > metadata_row
        and diff_row > merged_row
    )


def test_review_mode_builds_changeset_model() raises:
    # Two files, given as explicit before/after texts (the git-free entry
    # point). ReviewMode is now just the changeset model + navigation — the
    # body is a real editor window the host opens per file — so the model
    # carries the per-file before/after text and file-to-file navigation.
    var paths = List[String]()
    var befores = List[String]()
    var afters = List[String]()
    paths.append(String("a.txt"))
    befores.append(String("context one\nold line\ncontext two\ntail\n"))
    afters.append(String("context one\nnew line\ncontext two\ntail\n"))
    paths.append(String("b.txt"))
    befores.append(String("keep\n"))
    afters.append(String("keep\nsecond file add\n"))
    var review = ReviewMode()
    review.build_from_pairs(paths, befores, afters)
    assert_equal(review.file_count(), 2)
    assert_equal(review.current_path(), String("a.txt"))
    assert_equal(
        review.current_before(),
        String("context one\nold line\ncontext two\ntail\n"),
    )
    assert_equal(
        review.current_after(),
        String("context one\nnew line\ncontext two\ntail\n"),
    )
    # Change navigation: Ctrl+Shift+PageDown/PageUp are claimed as review
    # chrome and set a nav intent the host drains (the host walks change
    # chunks in the editor and rolls across files via ``goto_file_rel``).
    review.active = True
    review.mode = 1   # _MODE_REVIEW
    var view = Rect(0, 0, 80, 24)
    var forward = Event.key_event(KEY_PAGEDOWN, MOD_CTRL | MOD_SHIFT)
    var back = Event.key_event(KEY_PAGEUP, MOD_CTRL | MOD_SHIFT)
    assert_true(review.handle_event(forward, view, 0))    # chrome-claimed
    assert_equal(review.consume_nav(), 1)             # forward intent
    assert_equal(review.consume_nav(), 0)             # drained
    assert_true(review.handle_event(back, view, 0))
    assert_equal(review.consume_nav(), -1)            # backward intent
    # Cross-file moves clamp at both ends.
    assert_true(review.goto_file_rel(1))              # 0 -> 1
    assert_equal(review.current_file, 1)
    assert_equal(review.current_path(), String("b.txt"))
    assert_true(not review.goto_file_rel(1))          # clamp at last file
    assert_equal(review.current_file, 1)
    assert_true(review.goto_file_rel(-1))             # 1 -> 0
    assert_equal(review.current_file, 0)
    # A plain arrow key is NOT review chrome — it returns False so the host
    # forwards it to the hosted editor.
    assert_true(not review.handle_event(Event.key_event(KEY_LEFT), view, 0))


def _reword_repo(tag: String) raises -> String:
    """A repo with three commits on ``main``, the middle one carrying a
    multi-paragraph message. Returns the directory."""
    var dir = _temp_path(tag)
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    if _run_git(dir, init_args^) != 0:
        raise Error("git init failed in " + dir)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    var subjects = string_list(
        String("first"), String("second subject\n\nsecond body line"), String("third"),
    )
    for subject_index in range(len(subjects)):
        var f = join_path(dir, String("f") + String(subject_index) + String(".txt"))
        assert_true(write_file(f, String("v") + String(subject_index) + String("\n")))
        var add = string_list(String("add"), String("."))
        _ = _run_git(dir, add^)
        var commit = string_list(
            String("commit"), String("-q"), String("-m"), subjects[subject_index],
        )
        _ = _run_git(dir, commit^)
    return dir^


def test_fetch_commit_message_returns_full_body() raises:
    """``%B``, not ``%s``: the editor prefill has to include the body, or
    saving would silently truncate a multi-paragraph message to its
    subject. The trailing newline git adds is not part of the message."""
    var dir = _reword_repo(String("_reword_msg"))
    var commits = fetch_git_commits(dir, 10)
    assert_equal(len(commits), 3)
    # commits[1] is the middle one — the multi-paragraph message.
    var msg = fetch_commit_message(dir, commits[1].short_sha)
    assert_equal(msg, String("second subject\n\nsecond body line"))
    # Subject-only commits round-trip with no trailing blank line.
    var top = fetch_commit_message(dir, commits[0].short_sha)
    assert_equal(top, String("third"))
    _rm_rf(dir)


def test_fetch_file_history_scopes_to_the_file() raises:
    """Only the commits that touched the file, each with its patch."""
    var dir = _reword_repo(String("_file_history"))
    var entries = fetch_file_history(dir, String("f1.txt"))
    assert_equal(len(entries), 1)
    assert_equal(entries[0].subject, String("second subject"))
    assert_true(String("+v1") in entries[0].patch)
    assert_false(String("f2.txt") in entries[0].patch)
    assert_equal(len(fetch_file_history(dir, String("nope.txt"))), 0)
    _rm_rf(dir)


def test_head_short_sha_matches_the_top_of_the_log() raises:
    var dir = _reword_repo(String("_reword_head"))
    var commits = fetch_git_commits(dir, 10)
    assert_equal(head_short_sha(dir), commits[0].short_sha)
    # And it isn't the older ones — that's the distinction that picks
    # ``--amend`` over the replay path.
    assert_true(head_short_sha(dir) != commits[1].short_sha)
    _rm_rf(dir)


def test_create_reworded_commit_keeps_tree_and_parent() raises:
    """The new object must differ from the original *only* in its message:
    same tree, same parent. That's what makes the subsequent replay
    content-identical and therefore conflict-free."""
    var dir = _reword_repo(String("_reword_obj"))
    var commits = fetch_git_commits(dir, 10)
    var old_sha = commits[1].short_sha
    var new_sha = create_reworded_commit(dir, old_sha, String("rewritten"))
    assert_true(len(new_sha.as_bytes()) > 0)
    # Message changed...
    assert_equal(fetch_commit_message(dir, new_sha), String("rewritten"))
    # ...tree did not.
    var t1 = string_list(String("rev-parse"), old_sha + String("^{tree}"))
    var t2 = string_list(String("rev-parse"), new_sha + String("^{tree}"))
    assert_equal(_git_out(dir, t1^), _git_out(dir, t2^))
    # ...and neither did the parent.
    var p1 = string_list(String("rev-parse"), old_sha + String("^"))
    var p2 = string_list(String("rev-parse"), new_sha + String("^"))
    assert_equal(_git_out(dir, p1^), _git_out(dir, p2^))
    # Nothing moved: HEAD is untouched, so a failure here leaves no mess.
    assert_equal(head_short_sha(dir), commits[0].short_sha)
    _rm_rf(dir)


def test_has_merge_between_is_false_on_a_linear_history() raises:
    var dir = _reword_repo(String("_reword_linear"))
    var commits = fetch_git_commits(dir, 10)
    assert_false(has_merge_between(dir, commits[2].short_sha))
    _rm_rf(dir)


def test_has_merge_between_is_true_when_a_merge_follows_the_commit() raises:
    """The positive half: ``has_merge_between`` answers False on any git
    failure, so the linear-history case alone can't tell it from a stub.
    Below a merge it must say True; from the merge itself (nothing after
    it) False again."""
    var dir = _init_repo_with_a_merge()
    var commits = fetch_git_commits(dir, 50)
    assert_equal(len(commits), 5)
    assert_equal(commits[0].subject, String("Merge feature"))
    var base = String("")
    var main_work = String("")
    for ref commit in commits:
        if commit.subject == String("base"):
            base = commit.short_sha
        elif commit.subject == String("main work"):
            main_work = commit.short_sha
    assert_true(len(base.as_bytes()) > 0)
    assert_true(len(main_work.as_bytes()) > 0)
    assert_true(has_merge_between(dir, base))
    assert_true(has_merge_between(dir, main_work))
    assert_false(has_merge_between(dir, commits[0].short_sha))
    _rm_rf(dir)


def test_local_changes_e_refuses_a_pushed_commit() raises:
    """The guard the whole feature rests on: a commit that's already on a
    remote can't be reworded, because rewriting it would need a
    force-push. No overlay, no git op — just an explanation."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    local_changes.commits.append(
        GitCommit(
            String("aaa1111"), String("A"), String("2026-01-01"),
            String("already pushed"), True, String(""), String("bbb2222"),
        ),
    )
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 0
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)   # 'e'
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_true(String("pushed") in local_changes.overlay_message)


def test_local_changes_e_refuses_a_merge_commit() raises:
    """Rewording a merge would have to go through ``git rebase``, which
    flattens merges — so a message-only edit would restructure history."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    local_changes.commits.append(
        GitCommit(
            String("aaa1111"), String("A"), String("2026-01-01"),
            String("Merge branch 'x'"), False, String(""),
            String("bbb2222 ccc3333"),      # two parents == a merge
        ),
    )
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 0
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_true(String("merge") in local_changes.overlay_message)


def test_local_changes_e_opens_prefilled_editor_and_esc_cancels() raises:
    """``e`` on an unpushed commit opens the multi-line editor loaded with
    the existing message (body included), paints the Save button with its
    shortcut on the face, and ESC backs out without running git."""
    var dir = _reword_repo(String("_reword_open"))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 1                 # the multi-paragraph one
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_EDIT_MSG)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    # Prefilled with the *whole* message, as multiple lines.
    assert_equal(
        local_changes.overlay_editor.text_snapshot(),
        String("second subject\n\nsecond body line"),
    )
    assert_equal(local_changes.overlay_editor.buffer.line_count(), 3)
    # The Save button advertises the chord, since Enter is a newline here.
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var painted = String("")
    for y in range(screen.height()):
        for x in range(screen.width()):
            painted += canvas.get(x, y).glyph
        painted += String("\n")
    assert_true(String("Save") in painted)
    assert_true(String("Ctrl+") in painted)
    assert_true(String("ESC: cancel") in painted)
    # Plain Enter edits rather than submitting.
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_EDIT_MSG)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    # ESC cancels: overlay gone, no git op, message on disk untouched.
    _ = local_changes.handle_key(_key(KEY_ESC), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    var commits = fetch_git_commits(dir, 10)
    assert_equal(
        fetch_commit_message(dir, commits[1].short_sha),
        String("second subject\n\nsecond body line"),
    )
    _rm_rf(dir)


def test_reword_editor_supports_keyboard_selection() raises:
    """The message box is a real ``Editor``, so Shift+arrow selects and
    typing replaces the selection. This is the whole reason it isn't a
    bespoke widget — a hand-rolled input had none of it."""
    var dir = _reword_repo(String("_reword_kbsel"))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 0                 # message is "third"
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_EDIT_MSG)
    assert_false(local_changes.overlay_editor.has_selection())
    # Home, then Shift+Right three times: "thi" is selected.
    _ = local_changes.handle_key(_key(KEY_HOME), screen, registry)
    for _ in range(3):
        _ = local_changes.handle_key(_key(KEY_RIGHT, MOD_SHIFT), screen, registry)
    assert_true(local_changes.overlay_editor.has_selection())
    assert_equal(local_changes.overlay_editor.selection_text(), String("thi"))
    # Typing over a selection replaces it.
    _ = local_changes.handle_key(_key(UInt32(0x58)), screen, registry)     # 'X'
    assert_equal(local_changes.overlay_editor.text_snapshot(), String("Xrd"))
    assert_false(local_changes.overlay_editor.has_selection())
    _rm_rf(dir)


def test_reword_editor_supports_mouse_selection_and_undo() raises:
    """Press-drag-release inside the box selects a range, and undo is the
    editor's own — two more things the message box gets for free by being
    an ``Editor``."""
    var dir = _reword_repo(String("_reword_mousesel"))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 1                 # "second subject\n\nsecond body line"
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    # Paint once so the editor's view rect is recorded for hit-testing.
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var area = local_changes._reword_area_rect
    # Drag across the first six cells of row 0: selects "second".
    var x0 = area.a.x
    var y0 = area.a.y
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0, y0), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 + 6, y0), MOUSE_BUTTON_LEFT, True, True),
        screen, registry,
    )
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 + 6, y0), MOUSE_BUTTON_LEFT, False, False),
        screen, registry,
    )
    assert_true(local_changes.overlay_editor.has_selection())
    assert_equal(local_changes.overlay_editor.selection_text(), String("second"))
    # Delete the selection, then undo restores it — the editor's history,
    # not something reimplemented here.
    _ = local_changes.handle_key(_key(KEY_BACKSPACE), screen, registry)
    assert_true(
        local_changes.overlay_editor.text_snapshot().startswith(String(" subject")),
    )
    _ = local_changes.handle_key(_key(UInt32(0x7A), MOD_META), screen, registry)   # ⌘Z
    assert_true(
        local_changes.overlay_editor.text_snapshot().startswith(String("second subject")),
    )
    _rm_rf(dir)


def test_local_changes_reword_head_amends_the_message() raises:
    """Cmd+Enter on the tip runs ``commit --amend``: the message changes
    and the commit count doesn't."""
    var dir = _reword_repo(String("_reword_amend"))
    # Staged work stays staged: a plain --amend took it into the commit.
    assert_true(write_file(join_path(dir, String("staged.txt")), String("s\n")))
    _ = _run_git(dir, string_list(String("add"), String("staged.txt")))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 0                 # HEAD
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_EDIT_MSG)
    assert_true(local_changes._reword_is_head)
    local_changes.overlay_editor = local_changes._message_editor_for(
        String("amended subject\n\nwith a body"),
    )
    _ = local_changes.handle_key(_key(KEY_ENTER, MOD_META), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_REWORD)
    _drain_git_op(local_changes)
    var commits = fetch_git_commits(dir, 10)
    assert_equal(len(commits), 3)     # amended, not added
    assert_equal(
        fetch_commit_message(dir, commits[0].short_sha),
        String("amended subject\n\nwith a body"),
    )
    assert_equal(
        _git_out(dir, string_list(String("show"), String("--name-only"), String("--format="), String("HEAD"))),
        String("f2.txt"),
    )
    assert_equal(
        _git_out(dir, string_list(String("diff"), String("--cached"), String("--name-only"))),
        String("staged.txt"),
    )
    _rm_rf(dir)


def test_local_changes_reword_older_commit_keeps_its_children() raises:
    """The replay path. Rewording the *middle* commit rewrites it and
    replays the commit above it — the history keeps its shape (same
    count, same order, same file contents) and only the one message
    changes."""
    var dir = _reword_repo(String("_reword_replay"))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 1                 # middle commit, not HEAD
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_EDIT_MSG)
    assert_false(local_changes._reword_is_head)
    local_changes.overlay_editor = local_changes._message_editor_for(String("middle rewritten"))
    _ = local_changes.handle_key(_key(KEY_ENTER, MOD_META), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_REWORD)
    _drain_git_op(local_changes)
    var commits = fetch_git_commits(dir, 10)
    assert_equal(len(commits), 3)
    # The rewritten message is in place...
    assert_equal(
        fetch_commit_message(dir, commits[1].short_sha),
        String("middle rewritten"),
    )
    # ...its child kept its own message and stayed on top...
    assert_equal(
        fetch_commit_message(dir, commits[0].short_sha), String("third"),
    )
    # ...and the first commit is untouched.
    assert_equal(
        fetch_commit_message(dir, commits[2].short_sha), String("first"),
    )
    # Content survived the replay: every file is still there.
    for number in range(3):
        var f = join_path(dir, String("f") + String(number) + String(".txt"))
        assert_true(len(read_file(f).as_bytes()) > 0)
    _rm_rf(dir)


def _select_file(mut local_changes: LocalChanges, path: String) raises:
    for file_index in range(len(local_changes.files)):
        if local_changes.files[file_index].path == path:
            local_changes.selected_file = file_index
            return
    raise Error(String("not listed: ") + path)


def test_file_names_are_names_not_patterns() raises:
    # git read them as pathspecs: discarding a[1].txt also reverted
    # a1.txt, staging b* staged bx, deleting the untracked u? deleted ux
    var dir = _reword_repo(String("_literal_paths"))
    for name in [String("a[1].txt"), String("a1.txt"), String("b*"), String("bx")]:
        assert_true(write_file(join_path(dir, name), String("old\n")))
    _ = _run_git(dir, string_list(String("add"), String(".")))
    _ = _run_git(dir, string_list(String("commit"), String("-q"), String("-m"), String("names")))
    for name in [String("a[1].txt"), String("a1.txt"), String("b*"), String("bx")]:
        assert_true(write_file(join_path(dir, name), String("new\n")))
    for name in [String("u?"), String("ux")]:
        assert_true(write_file(join_path(dir, name), String("mine\n")))
    assert_true(stage_file(dir, String("b*")))
    assert_equal(
        _git_out(dir, string_list(String("diff"), String("--cached"), String("--name-only"))),
        String("b*"),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    _select_file(local_changes, String("a[1].txt"))
    local_changes._confirm_revert()
    _drain_git_op(local_changes)
    assert_equal(read_file(join_path(dir, String("a[1].txt"))), String("old\n"))
    assert_equal(read_file(join_path(dir, String("a1.txt"))), String("new\n"))
    local_changes.open(dir)
    _select_file(local_changes, String("u?"))
    local_changes._confirm_revert()
    _drain_git_op(local_changes)
    assert_false(stat_file(join_path(dir, String("u?"))).ok)
    assert_equal(read_file(join_path(dir, String("ux"))), String("mine\n"))
    _rm_rf(dir)


def test_local_changes_reword_older_commit_keeps_author_and_branch() raises:
    # the copy was made by commit-tree, so it had the user running it as
    # author, dated now; and rebasing "HEAD" left HEAD detached, with the
    # branch still on the old commits
    var dir = _reword_repo(String("_reword_author"))
    _ = _run_git(dir, string_list(
        String("commit"), String("-q"), String("--allow-empty"), String("-m"), String("by orig"),
        String("--author"), String("Orig <orig@example.com>"),
        String("--date"), String("2020-01-02T03:04:05+00:00"),
    ))
    _ = _run_git(dir, string_list(String("commit"), String("-q"), String("--allow-empty"), String("-m"), String("top")))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 1                 # "by orig"
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x65)), screen, registry)
    assert_false(local_changes._reword_is_head)
    local_changes.overlay_editor = local_changes._message_editor_for(String("by orig, reworded"))
    _ = local_changes.handle_key(_key(KEY_ENTER, MOD_META), screen, registry)
    _drain_git_op(local_changes)
    assert_equal(current_branch_name(dir), String("main"))
    assert_equal(
        _git_out(dir, string_list(String("log"), String("-1"), String("--format=%s|%an <%ae>|%aI"), String("main~1"))),
        String("by orig, reworded|Orig <orig@example.com>|2020-01-02T03:04:05Z"),
    )
    assert_equal(_git_out(dir, string_list(String("log"), String("-1"), String("--format=%s"), String("main"))), String("top"))
    _rm_rf(dir)


def _drain_git_op(mut local_changes: LocalChanges) raises:
    """Tick until the in-flight git child reaps, so a test doesn't leave
    a zombie behind. Raises if it hasn't within 10 s."""
    var deadline = monotonic_ms() + 10_000
    while local_changes._git_op != _GITOP_NONE:
        if monotonic_ms() > deadline:
            raise Error(
                String("git op never finished: ") + local_changes._git_op_label,
            )
        local_changes.tick()
        sleep_ms(2)


def _checkout(dir: String, name: String) raises -> Int:
    var a = string_list(String("checkout"), String("-q"), name)
    return _run_git(dir, a^)


def _checkout_new(dir: String, name: String) raises -> Int:
    var a = string_list(String("checkout"), String("-q"), String("-b"), name)
    return _run_git(dir, a^)


def _checkout_new_at(dir: String, name: String, start: String) raises -> Int:
    var a = string_list(String("checkout"), String("-q"), String("-b"), name, start)
    return _run_git(dir, a^)


def _commit_file(
    dir: String, name: String, body: String, message: String,
) raises -> Int:
    if not write_file(join_path(dir, name), body):
        return -1
    var add = string_list(String("add"), String("-A"))
    _ = _run_git(dir, add^)
    var c = string_list(String("commit"), String("-q"), String("-m"), message)
    return _run_git(dir, c^)


def _init_repo_with_branches() raises -> String:
    """Throwaway repo on ``main`` with one commit, plus four branches
    covering every answer ``branch_is_merged`` has to give:

    * ``merged-x``    — same tip as main (plain ancestry).
    * ``rebased-x``   — its commit was replayed onto main under a new
      SHA, so ancestry says no but the patch-id says yes.
    * ``squashed-x``  — two commits squash-merged into one on main, so
      not even the per-commit patch-ids match — only their sum does.
    * ``unmerged-x``  — genuinely not in main."""
    var dir = _temp_path(String("_branch_ops"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    var rc = _run_git(dir, init_args^)
    if rc != 0:
        raise Error("git init failed in " + dir)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    if not write_file(join_path(dir, String("a.txt")), String("one\n")):
        raise Error("write failed in " + dir)
    var add = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit^)
    # merged-x: same tip as main, nothing to lose.
    var branch_args = string_list(String("branch"), String("merged-x"))
    _ = _run_git(dir, branch_args^)
    # rebased-x: one commit, replayed onto a moved main. git rebase
    # gives it a fresh SHA, so only a patch-id comparison finds it.
    _ = _checkout_new(dir, String("rebased-x"))
    _ = _commit_file(dir, String("reb.txt"), String("reb\n"), String("reb"))
    _ = _checkout(dir, String("main"))
    _ = _commit_file(dir, String("moved.txt"), String("m\n"), String("moved"))
    _ = _checkout_new_at(dir, String("_tmp"), String("rebased-x"))
    var reb = string_list(String("rebase"), String("-q"), String("main"))
    _ = _run_git(dir, reb^)
    _ = _checkout(dir, String("main"))
    var merge_args = string_list(
        String("merge"), String("-q"), String("--ff-only"), String("_tmp"),
    )
    _ = _run_git(dir, merge_args^)
    var delete_args = string_list(String("branch"), String("-q"), String("-D"), String("_tmp"))
    _ = _run_git(dir, delete_args^)
    # squashed-x: two commits collapsed into one on main. Per-commit
    # patch-ids all miss; only the combined diff matches.
    _ = _checkout_new_at(dir, String("squashed-x"), String("main"))
    _ = _commit_file(dir, String("s1.txt"), String("s1\n"), String("s1"))
    _ = _commit_file(dir, String("s2.txt"), String("s2\n"), String("s2"))
    _ = _checkout(dir, String("main"))
    var squash_args = string_list(
        String("merge"), String("-q"), String("--squash"), String("squashed-x"),
    )
    _ = _run_git(dir, squash_args^)
    var squash_commit_args = string_list(
        String("commit"), String("-q"), String("-m"), String("squash it"),
    )
    _ = _run_git(dir, squash_commit_args^)
    # unmerged-x: one commit main doesn't have, in any form.
    _ = _checkout_new_at(dir, String("unmerged-x"), String("main"))
    _ = _commit_file(dir, String("b.txt"), String("two\n"), String("wip"))
    _ = _checkout(dir, String("main"))
    return dir^


def _select_branch(mut local_changes: LocalChanges, name: String) -> Bool:
    for branch_index in range(len(local_changes.branches)):
        if local_changes.branches[branch_index].name == name:
            local_changes.selected_branch = branch_index
            return True
    return False


def test_branch_is_merged_sees_through_rebase_and_squash() raises:
    """Ancestry alone would call a rebased or squash-merged branch
    unmerged — its commits are in main only as replayed or collapsed
    copies under different SHAs. The patch-id tiers are what make those
    two answer True, and they're the whole reason this is more useful
    than ``git branch -d``'s own check."""
    var dir = _init_repo_with_branches()
    # Both are invisible to plain ancestry...
    assert_false(_is_ancestor_of_main(dir, String("rebased-x")))
    assert_false(_is_ancestor_of_main(dir, String("squashed-x")))
    # ...and both are recognized anyway.
    assert_true(branch_is_merged(dir, String("rebased-x")))
    assert_true(branch_is_merged(dir, String("squashed-x")))
    # A branch that really isn't in main stays False — the tiers must not
    # be so eager that the confirmation never fires.
    assert_false(branch_is_merged(dir, String("unmerged-x")))
    _rm_rf(dir)


def test_branch_is_merged_says_no_when_git_cant_diff_the_branch() raises:
    # a failed diff of the branch read as an empty one, "nothing to lose",
    # and the branch was deleted without asking
    var dir = _init_repo_with_branches()
    var tree = _git_out(dir, string_list(String("rev-parse"), String("unmerged-x^{tree}")))
    var obj = dir + String("/.git/objects/") + String(tree[byte=0:2]) + String("/") \
        + String(tree[byte=2:tree.byte_length()])
    assert_true(delete_path(obj), obj)
    assert_false(branch_is_merged(dir, String("unmerged-x")))
    _rm_rf(dir)


def _rev_list(dir: String, rev: String) raises -> List[String]:
    """Every commit SHA reachable from ``rev``, newest first."""
    var a = string_list(String("rev-list"), rev)
    return split_lines_no_trailing(_git_capture(dir, a^))



def _is_ancestor_of_main(dir: String, branch: String) raises -> Bool:
    """The plain-ancestry check on its own, so the test above can show
    that it's the one that would have gotten these wrong."""
    var a = string_list(
        String("merge-base"), String("--is-ancestor"), branch, String("main"),
    )
    return _run_git(dir, a^) == 0


def test_branch_is_merged_reads_the_main_line() raises:
    """``branch_is_merged`` is what decides whether ``d`` needs a
    confirmation, so its three "be careful" answers matter as much as the
    happy path: the main branch itself, a non-repo and an unknown branch
    all report False."""
    var dir = _init_repo_with_branches()
    assert_equal(main_line_branch(dir), String("main"))
    assert_true(branch_is_merged(dir, String("merged-x")))
    assert_false(branch_is_merged(dir, String("unmerged-x")))
    # The main branch is trivially its own ancestor; we still say False so
    # deleting it can never skip the confirm.
    assert_false(branch_is_merged(dir, String("main")))
    # Not a repo / unknown branch.
    assert_equal(main_line_branch(String("/tmp")), String(""))
    assert_false(branch_is_merged(String("/tmp"), String("main")))
    assert_false(branch_is_merged(dir, String("no-such-branch")))
    _rm_rf(dir)


def test_local_changes_shift_m_asks_merge_commit_or_straight_history() raises:
    """``M`` on a non-current branch row doesn't run git — it asks which
    shape of history to produce, and only the answer spawns anything."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_MERGE_CHOICE)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())
    # The question names both branches, in the direction the work moves.
    assert_true(String("feature-x") in local_changes.overlay_message)
    assert_true(String("main") in local_changes.overlay_message)
    # Both answers are on screen, with what each one does.
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var painted = String("")
    for y in range(screen.height()):
        for x in range(screen.width()):
            painted += canvas.get(x, y).glyph
        painted += String("\n")
    assert_true(String("[m]") in painted)
    assert_true(String("[r]") in painted)
    assert_true(String("merge commit") in painted)
    assert_true(String("straight history") in painted)
    # A key that isn't an answer leaves the question standing.
    _ = local_changes.handle_key(_key(UInt32(0x78)), screen, registry)   # 'x'
    assert_equal(local_changes.overlay, _OVERLAY_MERGE_CHOICE)
    # ESC backs out without running git.
    _ = local_changes.handle_key(_key(KEY_ESC), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_NONE)


def test_local_changes_merge_choice_m_spawns_a_no_ff_merge() raises:
    """``m`` answers "merge commit": ``git merge --no-ff``, never a bare
    merge — a bare merge fast-forwards when it can, which is the *other*
    answer's outcome and would make the choice a lie."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    _ = local_changes.handle_key(_key(UInt32(0x6D)), screen, registry)   # 'm'
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_MERGE)
    assert_true(local_changes.git_runner.is_active())
    # ``command`` is the runner's shell-y rendering of the argv it spawned.
    var cmd = local_changes.git_runner.command
    assert_true(String("merge") in cmd)
    assert_true(String("--no-ff") in cmd)
    assert_true(String("--no-edit") in cmd)
    assert_true(String("feature-x") in cmd)
    _drain_git_op(local_changes)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())


def test_local_changes_r_on_a_branch_rebases_without_asking() raises:
    """``r`` on a Branches row runs the rebase directly — ``M`` exists to
    ask *whether* to make a merge commit, and ``r`` is that question
    already answered.

    Must produce exactly what the overlay's ``r`` produces, including the
    onto-branch-first argument order (see
    ``test_local_changes_merge_choice_r_spawns_a_rebase``)."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x72)), screen, registry)   # 'r'
    # No question on the way through.
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_REBASE)
    assert_true(local_changes.git_runner.is_active())
    assert_true(String("rebase main feature-x") in local_changes.git_runner.command)
    _drain_git_op(local_changes)
    # The selection is unchanged: 'r' no longer type-jumps on this pane,
    # which is the trade M / d / o already make.
    assert_equal(local_changes.selected_branch, 1)
    registry.release()


def test_local_changes_r_refuses_the_current_branch() raises:
    """``r`` accepts exactly the selections ``M`` accepts — both go
    through ``_pick_integration_source``, so they can't drift.

    Rebasing the checked-out branch onto itself is the case that would
    otherwise spawn a nonsense git command."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 0                       # main, the current branch
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x72)), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())
    # A refusal is modal (``_show_status`` with ok=False) — nothing on
    # screen changed, so a banner that ages out would be missed.
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(String("into itself") in local_changes.overlay_message)
    # Same refusal through M, which never opens the question either.
    local_changes._close_overlay()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(String("into itself") in local_changes.overlay_message)
    registry.release()


def test_local_changes_merge_choice_r_spawns_a_rebase() raises:
    """``r`` answers "straight history" by replaying the *selected*
    branch onto the current one — ``git rebase <current> <branch>``.

    The argument order is the whole point. Bare ``git rebase <branch>``
    from the current branch integrates the same content but rewrites the
    current branch's commits, which for ``main`` means rewriting already
    pushed history. See ``test_rebase_preserves_current_branch_shas``."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    _ = local_changes.handle_key(_key(UInt32(0x72)), screen, registry)   # 'r'
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_REBASE)
    assert_true(local_changes.git_runner.is_active())
    var cmd = local_changes.git_runner.command
    # Onto-branch first, topic branch second — never the bare one-arg form.
    assert_true(String("rebase main feature-x") in cmd)
    assert_false(String("merge") in cmd)
    _drain_git_op(local_changes)
    assert_equal(local_changes._git_op, _GITOP_NONE)


def test_rebase_preserves_current_branch_shas() raises:
    """The regression this exists for: "straight history" must not
    rewrite the branch you're standing on.

    ``main`` has a commit the topic branch doesn't, so the buggy
    direction (``git rebase <branch>`` from main) replays *that* commit
    and gives it a new SHA. In a real repo the rewritten commit is
    usually one that's already been pushed, which leaves the local branch
    diverged from its upstream and makes the next pull report "have
    diverged" and manufacture a merge.

    So: after the operation, main's pre-existing commits must still carry
    the same SHAs, the topic branch's work must be present, and the
    history must be linear (the whole point of the "straight" answer)."""
    var dir = _temp_path(String("_rebase_dir"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    if _run_git(dir, init_args^) != 0:
        _rm_rf(dir)
        return                              # no git on PATH
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)

    _ = _commit_file(dir, String("base.txt"), String("base\n"), String("A"))
    # feature-x branches here, then main moves on — that later commit on
    # main is what the wrong rebase direction rewrites.
    _ = _checkout_new(dir, String("feature-x"))
    _ = _commit_file(dir, String("f.txt"), String("f\n"), String("F"))
    _ = _checkout(dir, String("main"))
    _ = _commit_file(dir, String("m.txt"), String("m\n"), String("B on main"))
    var main_before = _rev_list(dir, String("main"))
    assert_equal(len(main_before), 2)

    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("feature-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    _ = local_changes.handle_key(_key(UInt32(0x72)), screen, registry)   # 'r'
    _drain_git_op(local_changes)
    assert_equal(local_changes._git_op, _GITOP_NONE)

    # Back on main, and every commit main already had kept its SHA.
    assert_equal(current_branch_name(dir), String("main"))
    var main_after = _rev_list(dir, String("main"))
    assert_equal(len(main_after), 3)
    for ref before_line in main_before:
        var kept = False
        for ref after_line in main_after:
            if after_line == before_line:
                kept = True
        assert_true(kept)
    # feature-x's work arrived, and as one line — no merge commit.
    assert_equal(read_file(join_path(dir, String("f.txt"))), String("f\n"))
    var merges = string_list(String("rev-list"), String("--merges"), String("main"))
    assert_equal(
        len(split_lines_no_trailing(_git_capture(dir, merges^))), 0,
    )
    # The branch ref moved with the rewrite, so it's a plain ancestor now.
    var ancestor_args = string_list(
        String("merge-base"), String("--is-ancestor"), String("feature-x"),
        String("main"),
    )
    assert_equal(_run_git(dir, ancestor_args^), 0)
    _rm_rf(dir)


def test_rebase_onto_the_main_line_rewrites_the_topic_branch() raises:
    """On a topic branch with ``main`` selected, ``r`` rebases *your*
    branch onto main — ``git rebase main`` — and main doesn't move.

    This is the everyday "get my branch up to date" direction, and it's
    the one that reads like a mistake if you assume the selected branch
    is always the one replayed: the three-command shape would rewrite
    main's published commits. Which side gets rewritten follows which
    side is the main line, so the topic branch is always the one that
    takes new SHAs."""
    var dir = _temp_path(String("_rebase_onto_main"))
    _init_repo_with_commit(dir)
    _ = _checkout_new(dir, String("forum"))
    _ = _commit_file(dir, String("f.txt"), String("f\n"), String("F on forum"))
    _ = _checkout(dir, String("main"))
    _ = _commit_file(dir, String("m.txt"), String("m\n"), String("B on main"))
    _ = _checkout(dir, String("forum"))
    var main_before = _rev_list(dir, String("main"))
    assert_equal(len(main_before), 2)

    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("main")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x72)), screen, registry)   # 'r'
    assert_equal(local_changes._git_op, _GITOP_REBASE)
    # One command, no chain armed behind it.
    var cmd = local_changes.git_runner.command
    assert_true(String("rebase main") in cmd)
    assert_false(String("rebase forum") in cmd)
    assert_equal(local_changes._rebase_step, 0)
    _drain_git_op(local_changes)
    assert_equal(local_changes._git_op, _GITOP_NONE)

    # Still on forum — no checkout dance — and main is untouched.
    assert_equal(current_branch_name(dir), String("forum"))
    assert_equal(_rev_list(dir, String("main")), main_before)
    # forum now contains main's commit *and* its own, on one line.
    assert_equal(read_file(join_path(dir, String("m.txt"))), String("m\n"))
    assert_equal(read_file(join_path(dir, String("f.txt"))), String("f\n"))
    var merges = string_list(String("rev-list"), String("--merges"), String("forum"))
    assert_equal(
        len(split_lines_no_trailing(_git_capture(dir, merges^))), 0,
    )
    # main is an ancestor of forum now: the branch moved onto it.
    var ancestor_args = string_list(
        String("merge-base"), String("--is-ancestor"), String("main"), String("forum"),
    )
    assert_equal(_run_git(dir, ancestor_args^), 0)
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_merge_choice_box_names_the_branch_that_gets_rewritten() raises:
    """The choice box's ``[r]`` line has to name the branch whose commits
    get new SHAs, and that flips with the direction.

    It used to say "replays <current> onto <selected>" unconditionally —
    backwards for the three-command shape, and the sentence someone
    deciding between the two answers is most likely to trust."""
    var dir = _temp_path(String("_rebase_wording"))
    _init_repo_with_commit(dir)
    _ = _checkout_new(dir, String("forum"))
    _ = _commit_file(dir, String("f.txt"), String("f\n"), String("F"))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    var canvas = Canvas(screen.width(), screen.height())

    # On forum, main selected: forum is rewritten.
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("main")))
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_MERGE_CHOICE)
    assert_true(local_changes._merge_branch_is_main)
    assert_true(String("replays forum onto main") in _painted(local_changes, canvas, screen, registry))
    local_changes._close_overlay()
    local_changes.release()

    # On main, forum selected: forum is still the one rewritten.
    _ = _checkout(dir, String("main"))
    var second_changes = LocalChanges()
    second_changes.open(dir)
    second_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(second_changes, String("forum")))
    _ = second_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    assert_equal(second_changes.overlay, _OVERLAY_MERGE_CHOICE)
    assert_false(second_changes._merge_branch_is_main)
    assert_true(String("replays forum onto main") in _painted(second_changes, canvas, screen, registry))
    second_changes.release()
    registry.release()
    _rm_rf(dir)


def _painted(
    mut local_changes: LocalChanges, mut canvas: Canvas, screen: Rect,
    mut registry: GrammarRegistry,
) -> String:
    """One paint of ``local_changes``, flattened to text for substring assertions."""
    local_changes.paint(canvas, screen, registry)
    var out = String("")
    for y in range(screen.height()):
        for x in range(screen.width()):
            out += canvas.get(x, y).glyph
        out += String("\n")
    return out^


def test_rebase_success_output_is_routine() raises:
    """A finished rebase prints its progress counter and its verdict on one
    ``\\r``-joined line. That has to read as routine, or every successful
    rebase would pop the full-screen log."""
    var matcher = GitOutputMatcher(GIT_OUT_REBASE)
    assert_true(matcher.is_routine(String(
        "Rebasing (1/1)\rSuccessfully rebased and updated refs/heads/main.\n"
    )))
    assert_true(matcher.is_routine(String(
        "Rebasing (1/3)\rRebasing (2/3)\rRebasing (3/3)\r"
        "Successfully rebased and updated refs/heads/feature-x.\n"
    )))
    assert_true(matcher.is_routine(String("Current branch main is up to date.\n")))
    # A rebase that stopped has something to say, and must not be hidden.
    assert_false(matcher.is_routine(String(
        "Rebasing (1/2)\rerror: could not apply 1234abc... feat one\n"
        "hint: Resolve all conflicts manually.\n"
    )))


def test_autostash_pull_output_is_routine() raises:
    """A pull that had to stash dirty changes and put them back is still
    just a pull that worked. Both bodies below are verbatim captures from
    git 2.50 — note that the rebase backend prints ``Applied autostash.``
    at the *tail of the ``\\r`` redraw train* rather than on its own line,
    which is the shape a hand-written pattern gets wrong."""
    var matcher = GitOutputMatcher(GIT_OUT_PULL)
    # merge backend: autostash lines on their own, around the diffstat.
    assert_true(matcher.is_routine(String(
        "From /tmp/up\n"
        "   9cac3e9..07a89b3  main       -> origin/main\n"
        "Updating 9cac3e9..07a89b3\n"
        "Created autostash: 5a6300b\n"
        "Fast-forward\n"
        " f.txt | 1 +\n"
        " 1 file changed, 1 insertion(+)\n"
        "Applied autostash.\n"
    )))
    # rebase backend (``pull.rebase``): redraw train, then the apply
    # notice, then the rebase verdict.
    assert_true(matcher.is_routine(String(
        "Created autostash: 4620858\n"
        "Rebasing (1/3)\rRebasing (2/3)\rRebasing (3/3)\r"
        "Applied autostash.\n"
        "Successfully rebased and updated refs/heads/main.\n"
    )))
    # The one autostash outcome that must still surface: the stash did
    # not go back, the user's changes are sitting in it, and git says so
    # while *still exiting 0* — so the exit code can't catch this and the
    # classifier is the only thing standing between the user and silently
    # losing sight of their work.
    assert_false(matcher.is_routine(String(
        "Created autostash: bdde665\n"
        "Rebasing (1/3)\rRebasing (2/3)\rRebasing (3/3)\r"
        "Applying autostash resulted in conflicts.\n"
        "Your changes are safe in the stash.\n"
        "You can run \"git stash pop\" or \"git stash drop\" at any time.\n"
        "Successfully rebased and updated refs/heads/main.\n"
    )))
    # Fetch pads the local-ref column, so a pull's ref-update summary is
    # spaced differently from the push one the patterns were first
    # written against. Verbatim again, including the ``(none)`` source
    # git prints for a pruned remote branch.
    assert_true(matcher.is_routine(String(
        "From /tmp/up\n"
        " * [new branch]      sidebranch -> origin/sidebranch\n"
        " + f961126...e9952c6 sidebranch -> origin/sidebranch  (forced update)\n"
        " - [deleted]         (none)     -> origin/sidebranch\n"
        "Already up to date.\n"
    )))
    # Same lines are routine for a direct rebase and a direct merge,
    # both of which honor ``--autostash`` too.
    var reb = GitOutputMatcher(GIT_OUT_REBASE)
    assert_true(reb.is_routine(String(
        "Created autostash: 4620858\n"
        "Rebasing (1/1)\rApplied autostash.\n"
        "Successfully rebased and updated refs/heads/feature-x.\n"
    )))
    var merge_matcher = GitOutputMatcher(GIT_OUT_MERGE)
    assert_true(merge_matcher.is_routine(String(
        "Created autostash: 5a6300b\n"
        "Merge made by the 'ort' strategy.\n"
        " 1 file changed, 1 insertion(+)\n"
        "Applied autostash.\n"
    )))


def test_local_changes_shift_m_on_current_branch_is_refused() raises:
    """Merging the checked-out branch into itself is meaningless, so it
    is refused instead of spawning git."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 0                       # main, is_current
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())
    # A refusal, so it's modal — the user asked for something that didn't
    # happen and nothing on screen says so.
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(len(local_changes.overlay_message.as_bytes()) > 0)


def test_local_changes_d_on_current_branch_is_refused() raises:
    """Git won't delete the branch you're standing on, and neither will
    we — with our own message rather than relaying git's."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 0                       # main, is_current
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_false(local_changes.git_runner.is_active())
    # A red status flash, explicitly *not* the delete confirmation —
    # there is no "yes, delete it anyway" answer for this case.
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(String("main") in local_changes.overlay_message)


def test_local_changes_d_on_unmerged_branch_confirms_first() raises:
    """The whole point of the confirmation: a branch that isn't merged
    into main must not vanish on one keystroke. Enter then runs the
    force-delete, since plain ``-d`` would refuse."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("unmerged-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    # Confirmation, not a delete.
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_BRANCH_CONFIRM)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    assert_true(String("unmerged-x") in local_changes.overlay_message)
    assert_true(String("NOT merged") in local_changes.overlay_message)
    # Neither Y nor N answers it; ESC cancels and leaves the branch alone.
    _ = local_changes.handle_key(_key(UInt32(0x79)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_BRANCH_CONFIRM)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(KEY_ESC), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    var still = fetch_git_branches(dir)
    var found = False
    for ref still_open in still:
        if still_open.name == String("unmerged-x"):
            found = True
    assert_true(found)
    # Re-open the confirm; a second 'd' doesn't confirm, Enter does.
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_BRANCH_CONFIRM)
    assert_equal(local_changes.overlay_action, String("delete"))
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_BRANCH_DELETE)
    _drain_git_op(local_changes)
    var after = fetch_git_branches(dir)
    for ref after_line in after:
        assert_true(after_line.name != String("unmerged-x"))
    _rm_rf(dir)


def _init_repo_with_remote_branches() raises -> String:
    """``_init_repo_with_branches`` plus a bare ``origin`` holding
    ``main``, ``merged-x`` and ``unmerged-x``, fetched so the
    remote-tracking refs (and the ``origin/HEAD`` symref) exist locally.
    The bare repo lives in ``<dir>_origin.git``."""
    var dir = _init_repo_with_branches()
    var bare = dir + String("_origin.git")
    _rm_rf(bare)
    _ = _run_git(
        dir, string_list(String("init"), String("-q"), String("--bare"), bare),
    )
    _ = _run_git(
        dir, string_list(String("remote"), String("add"), String("origin"), bare),
    )
    _ = _run_git(
        dir,
        string_list(
            String("push"), String("-q"), String("origin"), String("main"),
            String("merged-x"), String("unmerged-x"),
        ),
    )
    _ = _run_git(
        dir, string_list(String("fetch"), String("-q"), String("origin")),
    )
    _ = _run_git(
        dir,
        string_list(
            String("remote"), String("set-head"), String("origin"),
            String("main"),
        ),
    )
    return dir^


def _has_remote_branch(dir: String, name: String) -> Bool:
    for b in fetch_git_remote_branches(dir):
        if b.name == name:
            return True
    return False


def _type_text(mut local_changes: LocalChanges, text: String) raises:
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    for cp in text.codepoints():
        _ = local_changes.handle_key(_key(UInt32(cp.to_u32())), screen, registry)


def test_fetch_git_remote_branches_skips_head_and_splits_remote() raises:
    var dir = _init_repo_with_remote_branches()
    var remote = fetch_git_remote_branches(dir)
    var names = List[String]()
    for b in remote:
        assert_equal(b.remote, String("origin"))
        assert_false(b.is_current)
        names.append(b.name)
    assert_equal(len(remote), 3)
    assert_true(String("origin/main") in names)
    assert_true(String("origin/unmerged-x") in names)
    assert_false(String("origin/HEAD") in names)
    for b in remote:
        if b.name == String("origin/unmerged-x"):
            assert_equal(b.remote_branch_name(), String("unmerged-x"))
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def test_local_changes_lists_remote_branches_after_local() raises:
    var dir = _init_repo_with_remote_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    var seen_remote = False
    for ref branch in local_changes.branches:
        if branch.is_remote():
            seen_remote = True
        else:
            # No local row after the first remote one.
            assert_false(seen_remote)
    assert_true(seen_remote)
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def test_local_changes_d_on_unmerged_remote_branch_needs_typed_prefix() raises:
    """Deleting unmerged work on the remote can't be a reflexive Enter:
    the first three characters of the name have to be typed."""
    var dir = _init_repo_with_remote_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("origin/unmerged-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_REMOTE_TYPED)
    assert_true(String("NOT merged") in local_changes.overlay_message)
    # ``y`` is just a character here, and the wrong one.
    _ = local_changes.handle_key(_key(UInt32(0x79)), screen, registry)
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_REMOTE_TYPED)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(KEY_BACKSPACE), screen, registry)
    _type_text(local_changes, String("unm"))
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_REMOTE_BRANCH_DELETE)
    _drain_git_op(local_changes)
    assert_false(_has_remote_branch(dir, String("origin/unmerged-x")))
    # Only the remote copy went; the local branch is untouched.
    var local_left = False
    for b in fetch_git_branches(dir):
        if b.name == String("unmerged-x"):
            local_left = True
    assert_true(local_left)
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def test_local_changes_d_on_merged_remote_branch_confirms_first() raises:
    var dir = _init_repo_with_remote_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("origin/merged-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_BRANCH_CONFIRM)
    assert_equal(local_changes._git_op, _GITOP_NONE)
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes._git_op, _GITOP_REMOTE_BRANCH_DELETE)
    _drain_git_op(local_changes)
    assert_false(_has_remote_branch(dir, String("origin/merged-x")))
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def test_local_changes_d_on_remote_main_needs_typed_prefix() raises:
    """``origin/main`` is an ancestor of ``main``, so it looks merged — but
    it's the remote's main line and must take the typed path."""
    var dir = _init_repo_with_remote_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("origin/main")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_DELETE_REMOTE_TYPED)
    _ = local_changes.handle_key(_key(KEY_ESC), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_true(_has_remote_branch(dir, String("origin/main")))
    _rm_rf(dir)
    _rm_rf(dir + String("_origin.git"))


def _panel_row_with(panel: RightPanel, text: String, kind: Int) -> Int:
    for line_index in range(len(panel.lines)):
        if panel.lines[line_index] == text and panel.kind[line_index] == kind:
            return line_index
    return -1


def test_diff_panel_highlights_land_below_a_leading_hint_row() raises:
    """The untracked-file hint sits above the diff; highlights used to be
    placed as if the diff started at row 0, i.e. one row too high."""
    var diff = String(
        "@@ -0,0 +1,2 @@\n+import os\n+x = 1\n"
    )
    var after = String("import os\nx = 1\n")
    var panel = RightPanel()
    _emit_info(panel, String(" (hint)"))
    var reg = GrammarRegistry()
    _populate_diff_panel(
        panel, diff, String("x.py"), String(""), after, 40, reg,
    )
    var saw_import = False
    for highlight in panel.highlights:
        var line = panel.lines[highlight.row]
        assert_true(highlight.col_end <= len(line.as_bytes()))
        if line == String("import os") and highlight.col_start == 0:
            saw_import = True
            assert_equal(highlight.col_end, 6)
    assert_true(saw_import)
    reg.release()


def test_diff_panel_keeps_removed_sql_comment_rows() raises:
    """A removed ``-- note`` arrives as ``--- note``, which looks like a
    diff header; it must stay a body row or every later row slips."""
    var diff = String(
        "--- a/q.sql\n+++ b/q.sql\n@@ -1,2 +1,2 @@\n"
        "--- note\n+++new\n select 1;\n"
    )
    var panel = RightPanel()
    var reg = GrammarRegistry()
    _populate_diff_panel(
        panel, diff, String("q.sql"), String("-- note\nselect 1;\n"),
        String("++new\nselect 1;\n"), 40, reg,
    )
    assert_true(_panel_row_with(panel, String("-- note"), _LINE_REM) >= 0)
    assert_true(_panel_row_with(panel, String("++new"), _LINE_ADD) >= 0)
    assert_true(_panel_row_with(panel, String("select 1;"), _LINE_CONTEXT) >= 0)
    reg.release()


def test_diff_panel_context_rows_take_after_side_colors() raises:
    """Opening a triple-quoted string above unchanged lines turns them
    into string content in the *after* file; the before side's
    tokens (an ``=``, a number) must not be painted over that."""
    var before = String("a = 1\n")
    var after = String("s = \"\"\"\na = 1\n\"\"\"\n")
    var diff = String(
        "@@ -1 +1,3 @@\n+s = \"\"\"\n a = 1\n+\"\"\"\n"
    )
    var panel = RightPanel()
    var reg = GrammarRegistry()
    _populate_diff_panel(
        panel, diff, String("x.py"), before, after, 40, reg,
    )
    var row = _panel_row_with(panel, String("a = 1"), _LINE_CONTEXT)
    assert_true(row >= 0)
    var n = 0
    for highlight in panel.highlights:
        if highlight.row == row:
            n += 1
            assert_true(highlight.attr == highlight_string_attr())
    assert_true(n > 0)
    reg.release()


def test_diff_panel_highlights_a_file_too_big_to_tokenize_whole() raises:
    """Over the whole-file cap the panel tokenizes a window around each
    hunk instead of skipping highlighting (most real JS modules are past
    64 KB)."""
    var before_lines = List[String]()
    for number in range(7000):
        before_lines.append(String("var value") + String(number) + String(" = 1;"))
    var before = String("\n").join(before_lines) + String("\n")
    var after_lines = before_lines.copy()
    after_lines[5000] = String("const changed = 2;")
    var after = String("\n").join(after_lines) + String("\n")
    assert_true(len(after.as_bytes()) > 64 * 1024)
    var diff = String("@@ -5001 +5001 @@\n-") + before_lines[5000] \
        + String("\n+const changed = 2;\n")
    var panel = RightPanel()
    var reg = GrammarRegistry()
    _populate_diff_panel(
        panel, diff, String("big.js"), before, after, 40, reg,
    )
    var add_row = _panel_row_with(panel, String("const changed = 2;"), _LINE_ADD)
    var removed_row = _panel_row_with(panel, before_lines[5000], _LINE_REM)
    var added_highlights = 0
    var removed_highlights = 0
    for highlight in panel.highlights:
        if highlight.row == add_row:
            added_highlights += 1
        if highlight.row == removed_row:
            removed_highlights += 1
    assert_true(added_highlights > 0)
    assert_true(removed_highlights > 0)
    reg.release()


def test_commit_info_diff_is_syntax_highlighted() raises:
    """Clicking a commit used to show its diff uncolored: the panel
    skipped highlighting rather than fetch both blobs per file. It now
    tokenizes the lines the diff carries, so both an added and a removed
    row get color."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    local_changes._populate_commit_info(
        String(
            "commit abc1234\nAuthor: A <a@b.c>\n\n    Change\n"
            "diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n"
            "@@ -1,2 +1,2 @@\n import os\n-x = 1\n+def f(): pass\n"
        ),
        String(""),
        registry,
    )
    var context_row = _panel_row_with(local_changes.info, String("import os"), _LINE_CONTEXT)
    var removed_row = _panel_row_with(local_changes.info, String("x = 1"), _LINE_REM)
    var add_row = _panel_row_with(local_changes.info, String("def f(): pass"), _LINE_ADD)
    assert_true(context_row >= 0 and removed_row >= 0 and add_row >= 0)
    var context_highlights = 0
    var removed_highlights = 0
    var added_highlights = 0
    for highlight in local_changes.info.highlights:
        assert_true(highlight.col_end <= len(local_changes.info.lines[highlight.row].as_bytes()))
        if highlight.row == context_row:
            context_highlights += 1
        if highlight.row == removed_row:
            removed_highlights += 1
        if highlight.row == add_row:
            added_highlights += 1
    assert_true(context_highlights > 0)
    assert_true(removed_highlights > 0)
    assert_true(added_highlights > 0)
    registry.release()


def test_refresh_keeps_selected_commit_by_sha() raises:
    """A commit made elsewhere while the view is open pushes every row
    down; the selection must stay on the commit the user was reading,
    not on whatever now sits at its old index. The list scrolls to the
    top so the new commit is visible."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_true(len(local_changes.commits) >= 2)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 1
    var sha = local_changes.commits[1].short_sha
    assert_equal(
        _commit_file(dir, String("new.txt"), String("x\n"), String("later")),
        0,
    )
    local_changes._refresh_full()
    assert_equal(local_changes.selected_commit, 2)
    assert_equal(local_changes.commits[local_changes.selected_commit].short_sha, sha)
    assert_equal(local_changes.scroll_commits, 0)
    _rm_rf(dir)


def test_refresh_selects_top_when_selected_commit_is_gone() raises:
    """Amending the selected tip replaces it with a new sha; the
    selection falls to the top item instead of clamping an old index."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_true(len(local_changes.commits) >= 2)
    local_changes.focus = _PANE_COMMITS
    local_changes.selected_commit = 0
    var sha = local_changes.commits[0].short_sha
    assert_equal(_run_git(dir, string_list(
        String("commit"), String("-q"), String("--amend"),
        String("-m"), String("amended"),
    )), 0)
    local_changes._refresh_full()
    assert_equal(local_changes.selected_commit, 0)
    assert_equal(local_changes.scroll_commits, 0)
    assert_true(local_changes.commits[0].short_sha != sha)
    _rm_rf(dir)


def test_local_changes_d_on_merged_branch_deletes_immediately() raises:
    """A branch already contained in main loses nothing, so ``d`` acts
    straight away — no overlay in the way."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("merged-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_BRANCH_DELETE)
    _drain_git_op(local_changes)
    var after = fetch_git_branches(dir)
    for ref after_line in after:
        assert_true(after_line.name != String("merged-x"))
    # main survived.
    var has_main = False
    for ref after_line in after:
        if after_line.name == String("main"):
            has_main = True
    assert_true(has_main)
    _rm_rf(dir)


def test_format_age_picks_one_unit() raises:
    """The branch pane's age column: one unit, truncated, and never
    ``m`` for months — minutes already own that letter."""
    assert_equal(format_age(0), String("0s"))
    assert_equal(format_age(-5), String("0s"))          # clock skew
    assert_equal(format_age(59), String("59s"))
    assert_equal(format_age(60), String("1m"))
    assert_equal(format_age(5 * 60 + 30), String("5m"))
    assert_equal(format_age(3599), String("59m"))
    assert_equal(format_age(3600), String("1h"))
    assert_equal(format_age(86399), String("23h"))
    assert_equal(format_age(86400), String("1d"))
    assert_equal(format_age(20 * 86400), String("20d"))
    # 364 days is still days; 365 flips to years.
    assert_equal(format_age(364 * 86400), String("364d"))
    assert_equal(format_age(365 * 86400), String("1y"))
    assert_equal(format_age(800 * 86400), String("2y"))


def test_local_changes_branch_pane_paints_age_column() raises:
    """One leftmost gutter holds *either* the age or the current-branch
    ``*``, right-aligned, with every name starting at the same column."""
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    # Without a timestamp there's no age to show — establishes that the
    # strings below come from the age column and not from some other
    # chrome that happens to contain them.
    var bare = _local_changes_with_branches()
    var bare_canvas = Canvas(screen.width(), screen.height())
    bare.paint(bare_canvas, screen, registry)
    var bare_painted = _screen_text(bare_canvas, screen)
    assert_false(String("37d") in bare_painted)
    assert_false(String("5m") in bare_painted)

    var local_changes = _local_changes_with_branches()
    var now = wall_clock_ms() // 1000
    local_changes.branches[0].committer_unix = now - 37 * 86400      # main, current
    local_changes.branches[1].committer_unix = now - 5 * 60          # feature-x, 5m
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var painted = _screen_text(canvas, screen)
    # The current branch shows the marker and *no* age — you're already
    # there, so its age buys nothing and would widen the gutter.
    assert_true(String(" * main") in painted)
    assert_false(String("37d") in painted)
    # Everyone else shows an age, right-aligned into the same gutter, so
    # both names start at the same column.
    assert_true(String("5m feature-x") in painted)


def test_fetch_git_branches_carries_age_newest_first() raises:
    """Every branch row carries its tip's committer timestamp, and the
    list arrives newest-first — which is what puts the stalest branch at
    the bottom of the pane."""
    var dir = _init_repo_with_branches()
    var branches = fetch_git_branches(dir)
    assert_true(len(branches) > 1)
    var now = wall_clock_ms() // 1000
    var previous = branches[0].committer_unix
    for ref branch in branches:
        # A real ref always has a parseable committer date, and these
        # commits were made moments ago.
        assert_true(branch.committer_unix > 0)
        assert_true(now - branch.committer_unix < 600)
        assert_true(branch.committer_unix <= previous)
        previous = branch.committer_unix
    _rm_rf(dir)


def test_routine_push_output_is_recognized() raises:
    """A plain push to an ordinary remote — including the "create a pull
    request" nudge GitHub adds for a new branch, which is the case that
    makes a blanket ``remote:`` allow-list wrong in one direction and a
    blanket ``remote:`` reject wrong in the other."""
    var matcher = GitOutputMatcher(GIT_OUT_PUSH)
    assert_true(matcher.is_routine(String("")))
    assert_true(matcher.is_routine(String("Everything up-to-date\n")))
    assert_true(matcher.is_routine(String(
        "Enumerating objects: 17, done.\n"
        "Counting objects: 100% (17/17), done.\n"
        "Delta compression uses up to 10 threads\n"
        "Compressing objects: 100% (9/9), done.\n"
        "Writing objects: 100% (9/9), 1.21 KiB | 1.21 MiB/s, done.\n"
        "Total 9 (delta 8), reused 0 (delta 0), pack-reused 0\n"
        "remote: Resolving deltas: 100% (8/8), completed with 8 local objects.\n"
        "To github.com:boxed/TurboKod.git\n"
        "   3fdfe00..bfc8c4a  main -> main\n"
    )))
    assert_true(matcher.is_routine(String(
        "To github.com:boxed/TurboKod.git\n"
        " * [new branch]      feature-x -> feature-x\n"
        "remote: \n"
        "remote: Create a pull request for 'feature-x' on GitHub by visiting:\n"
        "remote:      https://github.com/boxed/TurboKod/pull/new/feature-x\n"
        "remote: \n"
    )))


def test_git_output_matchers_compile_each_kind_once() raises:
    """The per-kind matchers are built once and kept.

    Nothing frees a compiled ``OnigRegex`` — its libonig handles live
    until the process exits — so a fresh ``GitOutputMatcher`` per git
    operation stranded ~25 KB every time the user committed, pushed,
    pulled, checked out, merged or rebased. ``GitOutputMatchers`` bounds
    that at one matcher per kind per session, which is what these counts
    assert.
    """
    var m = GitOutputMatchers()
    assert_equal(len(m.kinds), 0)
    for _ in range(4):
        assert_true(m.is_routine(
            GIT_OUT_PUSH, String("Everything up-to-date\n"),
        ))
        assert_true(m.is_routine(
            GIT_OUT_COMMIT, String("[main abc1234] a subject\n"),
        ))
        assert_false(m.is_routine(
            GIT_OUT_PUSH, String("remote: -----> Building myapp\n"),
        ))
    assert_equal(len(m.kinds), 2)
    assert_equal(len(m.matchers), 2)
    # An unarmed classifier (``GIT_OUT_OTHER``) still means "only silence
    # is routine", the state an idle LocalChanges sits in.
    assert_true(m.is_routine(GIT_OUT_OTHER, String("")))
    assert_false(m.is_routine(GIT_OUT_OTHER, String("anything\n")))
    assert_equal(len(m.kinds), 3)


def test_deploy_log_is_not_routine_push_output() raises:
    """The case this exists for: a Dokku / Heroku remote streaming a build
    back over ``remote:``. Its lines are not among the ones an ordinary
    push prints, so it must classify as worth showing — and it must do so
    from the *first* few lines, since that's what promotes the spinner to
    a full-screen log while the deploy is still running."""
    var matcher = GitOutputMatcher(GIT_OUT_PUSH)
    var head = String(
        "Enumerating objects: 5, done.\n"
        "Counting objects: 100% (5/5), done.\n"
        "remote: -----> Cleaning up...\n"
    )
    assert_false(matcher.is_routine(head))
    assert_false(matcher.is_routine(String(
        "To ssh://dokku@example.com:22/myapp\n"
        "remote: -----> Building myapp from Dockerfile\n"
        "remote:        Step 1/12 : FROM python:3.12-slim\n"
        "remote:         ---> a1b2c3d4e5f6\n"
        "remote: -----> Deploying myapp via Docker...\n"
        "remote: =====> Application deployed:\n"
        "remote:        https://myapp.example.com\n"
        "   abc1234..def5678  main -> main\n"
    )))


def test_routine_output_for_the_other_operations() raises:
    """The remaining ops' boring shapes, and one non-boring counterpart
    each: a talkative hook on commit, and a merge that reports a
    conflict."""
    var commit = GitOutputMatcher(GIT_OUT_COMMIT)
    assert_true(commit.is_routine(String(
        "[main 3fdfe00] Split the tests into per-topic suites\n"
        " 3 files changed, 41 insertions(+), 9 deletions(-)\n"
        " create mode 100644 tests/test_case_fold.mojo\n"
    )))
    # Verbatim from a real ``git commit`` — the first commit in a repo
    # gets an extra ``(root-commit)`` token inside the brackets, which is
    # not a shape you'd think to write by hand.
    assert_true(commit.is_routine(String(
        "[main (root-commit) f9618b8] test subject\n"
        " 1 file changed, 1 insertion(+)\n"
        " create mode 100644 a.txt\n"
    )))
    # Likewise verbatim: a checkout that carried local modifications
    # across, which git reports as tab-separated status lines.
    var checkout_matcher = GitOutputMatcher(GIT_OUT_CHECKOUT)
    assert_true(checkout_matcher.is_routine(String(
        "Already on 'main'\n"
        "M\tsrc/turbokod/local_changes.mojo\n"
        "Your branch is up to date with 'origin/main'.\n"
    )))
    assert_false(commit.is_routine(String(
        "black....................................................Failed\n"
        "- hook id: black\n"
        "[main 3fdfe00] wip\n"
    )))

    var checkout = GitOutputMatcher(GIT_OUT_CHECKOUT)
    assert_true(checkout.is_routine(String(
        "Switched to branch 'main'\n"
        "Your branch is up to date with 'origin/main'.\n"
    )))
    assert_true(checkout.is_routine(String("Already on 'main'\n")))

    var merge = GitOutputMatcher(GIT_OUT_MERGE)
    assert_true(merge.is_routine(String(
        "Updating 3fdfe00..bfc8c4a\n"
        "Fast-forward\n"
        " src/turbokod/git_output.mojo | 12 ++++++++++++\n"
        " 1 file changed, 12 insertions(+)\n"
    )))
    assert_false(merge.is_routine(String(
        "Auto-merging src/turbokod/editor.mojo\n"
        "CONFLICT (content): Merge conflict in src/turbokod/editor.mojo\n"
        "Automatic merge failed; fix conflicts and then commit the result.\n"
    )))

    var delete = GitOutputMatcher(GIT_OUT_BRANCH_DELETE)
    assert_true(delete.is_routine(
        String("Deleted branch merged-x (was 3fdfe00).\n"),
    ))

    # GIT_OUT_OTHER recognizes nothing, so any output at all shows.
    var other = GitOutputMatcher(GIT_OUT_OTHER)
    assert_true(other.is_routine(String("")))
    assert_false(other.is_routine(String("anything at all\n")))


def test_push_past_the_pull_request_rule_is_routine() raises:
    """GitHub tells an admin who pushes to a protected branch that the
    pull-request rule was bypassed. That alone is routine; another bypassed
    rule still shows the log."""
    var matcher = GitOutputMatcher(GIT_OUT_PUSH)
    assert_true(matcher.is_routine(String(
        "remote: Bypassed rule violations for refs/heads/master:\n"
        "remote: \n"
        "remote: - Changes must be made through a pull request\n"
        "remote: \n"
        "To github.com:example/repo.git\n"
        "   abc1234..def5678  master -> master\n"
    )))
    assert_false(matcher.is_routine(String(
        "remote: Bypassed rule violations for refs/heads/master:\n"
        "remote: \n"
        "remote: - Required status check \"ci\" is expected.\n"
        "To github.com:example/repo.git\n"
        "   abc1234..def5678  master -> master\n"
    )))


def test_complete_lines_drops_a_partial_tail() raises:
    """Live classification must only judge whole lines: half of
    ``remote: Resolving deltas`` would not match the pattern that the
    whole line does, and would promote the spinner for nothing."""
    assert_equal(
        complete_lines(String("one\ntwo\nthr")), String("one\ntwo\n"),
    )
    assert_equal(complete_lines(String("one\n")), String("one\n"))
    assert_equal(complete_lines(String("no newline yet")), String(""))
    assert_equal(complete_lines(String("")), String(""))
    # And the partial-line case really would have misfired.
    var matcher = GitOutputMatcher(GIT_OUT_PUSH)
    var partial = String("Everything up-to-date\nremote: Resolving del")
    assert_false(matcher.is_routine(partial))
    assert_true(matcher.is_routine(complete_lines(partial)))


def test_deploy_log_promotes_the_spinner_to_full_screen() raises:
    """A push starts as the corner spinner and only grows into the whole
    view once the remote says something unexpected — which is what makes
    the ordinary push unintrusive and the deploy watchable, from the same
    keystroke. The decision is sticky: routine lines arriving afterwards
    must not shrink a live deploy log back into the corner."""
    var local_changes = _local_changes_with_branches()
    # Stand in for a push in flight; we drive the capture by hand rather
    # than needing a remote.
    local_changes._git_op = _GITOP_PUSH
    local_changes._output_kind = GIT_OUT_PUSH
    local_changes._output_promoted = False
    local_changes.git_runner.output = String("Enumerating objects: 5, done.\n")
    local_changes._promote_if_interesting()
    assert_false(local_changes._output_promoted)
    assert_false(local_changes.git_runner.full_screen)
    # A partial line must not decide anything either way.
    local_changes.git_runner.output += String("remote: -----> Buil")
    local_changes._promote_if_interesting()
    assert_false(local_changes.git_runner.full_screen)
    # Completed, it does.
    local_changes.git_runner.output += String("ding myapp from Dockerfile\n")
    local_changes._promote_if_interesting()
    assert_true(local_changes._output_promoted)
    assert_true(local_changes.git_runner.full_screen)
    # Sticky.
    local_changes.git_runner.output += String("   abc1234..def5678  main -> main\n")
    local_changes._promote_if_interesting()
    assert_true(local_changes.git_runner.full_screen)
    local_changes._git_op = _GITOP_NONE


def test_local_changes_success_flashes_without_a_modal() raises:
    """A successful op must not leave a box in the way. Its summary lands
    on the sub-title row, the overlay stays shut, and the next keystroke
    reaches the view instead of being eaten as a dismissal."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("merged-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    _drain_git_op(local_changes)
    # git printed "Deleted branch merged-x (was …)" — so this is the case
    # a literal "only skip when there's no output" rule would still have
    # popped a modal for.
    assert_true(len(local_changes.flash_message.as_bytes()) > 0)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    # The flash is painted on the sub-title row, in place of the root.
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var bounds = screen
    var row = String("")
    for x in range(bounds.a.x + 1, bounds.b.x - 1):
        row += canvas.get(x, bounds.a.y + 1).glyph
    assert_true(local_changes.flash_message in row)
    # And a keystroke afterwards is handled normally, not swallowed. Park
    # the cursor on row 0 first: the delete left ``selected_branch`` wherever
    # ``merged-x`` used to be, and ``fetch_git_branches`` sorts by
    # committer date — whether the surviving branches' commits land in the
    # same wall-clock second decides the order, so that row is sometimes
    # the last one, where Down legitimately can't move.
    if len(local_changes.branches) > 1:
        local_changes.selected_branch = 0
        _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
        assert_equal(local_changes.selected_branch, 1)
    _rm_rf(dir)


def test_local_changes_failure_shows_the_whole_output() raises:
    """The other half of the rule: an op that didn't produce the routine
    success output stops and shows all of it, because nothing else on
    screen explains what happened. Merging a nonexistent branch is the
    cheapest way to make git exit non-zero with something to say."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x, not a real branch
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x4D)), screen, registry)
    _ = local_changes.handle_key(_key(UInt32(0x6D)), screen, registry)   # 'm': merge commit
    assert_equal(local_changes._git_op, _GITOP_MERGE)
    _drain_git_op(local_changes)
    assert_equal(local_changes.overlay, _OVERLAY_OUTPUT)
    assert_equal(len(local_changes.flash_message.as_bytes()), 0)
    assert_true(len(local_changes.overlay_output.as_bytes()) > 0)
    # Arrows scroll rather than dismiss — a log you can't page through
    # would be worse than the one-liner it replaced.
    _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_OUTPUT)
    # ESC closes.
    _ = local_changes.handle_key(_key(KEY_ESC), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)


def test_local_changes_output_overlay_url_is_clickable() raises:
    """A push whose remote answers with a "create a pull request by
    visiting <url>" line puts that URL in the full-screen output log.
    It has to paint as an underlined blue link and open in the browser
    on click — the log is on screen precisely so the user can act on
    what it says."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 100, 30)
    local_changes._open_output_overlay(
        String(
            "remote: Create a pull request for 'feature-x' by visiting:\n"
            "remote:   https://example.com/o/r/pull/new/feature-x\n"
            "To example.com:o/r.git\n"
        )
    )
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var bounds = screen
    var rect = local_changes._output_overlay_rect(bounds)
    # Three lines in a tall viewport: no scroll, so row N of the text is
    # row N of the body.
    var y = rect.a.y + 1 + 1
    var x0 = rect.a.x + 2 + display_columns(String("remote:   "))
    var link = canvas.get(x0, y)
    assert_equal(link.glyph, String("h"))
    assert_true((link.attr.style & STYLE_UNDERLINE) != 0)
    assert_equal(link.attr.fg, LIGHT_BLUE)
    # The ``remote:`` prefix before it stays plain.
    assert_true((canvas.get(x0 - 1, y).attr.style & STYLE_UNDERLINE) == 0)
    # Clicking anywhere in the span queues the whole URL.
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 + 5, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(
        local_changes.consume_open_url(),
        String("https://example.com/o/r/pull/new/feature-x"),
    )
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    # The overlay stays up — following the link isn't dismissing the log.
    assert_equal(local_changes.overlay, _OVERLAY_OUTPUT)
    # A click off the link is swallowed like every other modal click.
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0 - 1, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)


def test_local_changes_output_overlay_links_follow_the_scroll() raises:
    """Link spans are rebuilt by paint, after the scroll clamp — so a
    scrolled log hit-tests against the rows actually on screen rather
    than the ones that were there when the overlay opened."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    # A short screen so the body viewport is only a handful of rows.
    var screen = Rect(0, 0, 100, 10)
    var text = String("")
    for number in range(20):
        text += String("filler ") + String(number) + String("\n")
    # No trailing newline: ``split_lines`` keeps a final empty entry, and
    # this test wants the URL on the very last row.
    text += String("see https://example.com/done")
    local_changes._open_output_overlay(text^)
    var canvas = Canvas(screen.width(), screen.height())
    # Opens pinned to the bottom, so the URL is on the last body row.
    local_changes.paint(canvas, screen, registry)
    var bounds = screen
    var rect = local_changes._output_overlay_rect(bounds)
    var x0 = rect.a.x + 2 + display_columns(String("see "))
    # Last body row: the frame's bottom two rows are the hint / border.
    var y = rect.a.y + rect.height() - 2
    assert_equal(canvas.get(x0, y).glyph, String("h"))
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(
        local_changes.consume_open_url(), String("https://example.com/done"),
    )
    # Scroll the URL off the bottom; the same screen position must no
    # longer be a link.
    _ = local_changes.handle_key(_key(KEY_UP), screen, registry)
    local_changes.paint(canvas, screen, registry)
    assert_equal(len(local_changes._output_links), 0)
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(x0, y), MOUSE_BUTTON_LEFT, True, False),
        screen, registry,
    )
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)


def test_local_changes_flash_expires_on_its_own() raises:
    """The flash ages out without any input — that's what makes it
    non-blocking rather than just quieter."""
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 0
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(Event.key_event(KEY_SPACE), screen, registry)
    assert_true(len(local_changes.flash_message.as_bytes()) > 0)
    # tick() inside the window leaves it alone...
    local_changes.tick()
    assert_true(len(local_changes.flash_message.as_bytes()) > 0)
    # ...and drops it once the deadline has passed.
    local_changes._flash_until_ms = 0
    local_changes.tick()
    assert_equal(len(local_changes.flash_message.as_bytes()), 0)


def test_local_changes_d_on_rebased_branch_deletes_immediately() raises:
    """The user-visible payoff: a branch whose commits landed in main via
    rebase deletes on ``d`` with no confirmation, even though git itself
    would refuse ``git branch -d`` on it."""
    var dir = _init_repo_with_branches()
    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    assert_true(_select_branch(local_changes, String("rebased-x")))
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(0x64)), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_BRANCH_DELETE)
    _drain_git_op(local_changes)
    var after = fetch_git_branches(dir)
    for ref after_line in after:
        assert_true(after_line.name != String("rebased-x"))
    _rm_rf(dir)


def test_git_view_overlay_editor_releases_its_find_regex() raises:
    """The commit-message editor hands its compiled Find regex back.

    It is the only ``Editor`` in the tree that doesn't live inside a
    ``Window``, so ``Desktop.shutdown``'s per-window walk cannot reach it.
    Nothing runs a Find in it today; this pins the invariant so that stays
    true if Find is ever wired into the reword box, and covers both
    discard points — ``close`` (user closes the view) and ``release``
    (the window is going away).
    """
    onig_global_init()
    var live = onig_tracked_count()
    var local_changes = LocalChanges()
    # The default search options are case-*insensitive*, which is the
    # configuration that has to go through libonig.
    _ = local_changes.overlay_editor.find_next(String("wip"))
    assert_true(onig_tracked_count() > live)
    local_changes.close()
    assert_equal(onig_tracked_count(), live)
    # ``release`` is independently sufficient — ``close`` need not have run.
    _ = local_changes.overlay_editor.find_next(String("wip"))
    assert_true(onig_tracked_count() > live)
    local_changes.release()
    assert_equal(onig_tracked_count(), live)


def test_local_changes_release_stops_an_in_flight_git_child() raises:
    """``release`` is the window-is-going-away path, so it has to stop the
    git child too.

    ``git_runner`` is a second ``InstallRunner`` alongside the one
    ``Desktop`` owns for installs, so ``Desktop.shutdown``'s
    ``install_runner.terminate()`` never reached it: closing a window
    during a push or pull to a slow remote left the git child running
    with our three pipe descriptors held. ``kill(pid, 0)`` failing is
    what proves it was reaped rather than merely signalled — a zombie
    would still answer.
    """
    var local_changes = _local_changes_with_branches()
    local_changes.selected_branch = 1                       # feature-x
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(Event.key_event(KEY_SPACE), screen, registry)
    assert_true(local_changes.git_runner.is_active())
    var pid = local_changes.git_runner.process.pid
    assert_true(pid > 0)
    local_changes.release()
    assert_false(local_changes.git_runner.is_active())
    assert_true(Int(kill_pid(pid, Int32(0))) != 0)
    registry.release()


def test_pull_and_push_work_from_every_pane() raises:
    """``p`` / ``P`` act on the repo rather than on a selection, so they
    fire from Branches and Commits as well as Files — and from the
    right-side unstaged / staged / info subpanes, where they used to be
    gated off and silently ignored.

    They used to sit inside the ``_PANE_FILES`` gate, which meant a push
    after reading the commit log needed a Tab back to Files first — and
    on Branches / Commits the two letters fell through to type-to-jump
    instead, so they looked like they did nothing.
    """
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    var panes = List[Int]()
    panes.append(_PANE_FILES)
    panes.append(_PANE_BRANCHES)
    panes.append(_PANE_COMMITS)
    panes.append(_PANE_RIGHT_UNSTAGED)
    panes.append(_PANE_RIGHT_STAGED)
    panes.append(_PANE_RIGHT_INFO)
    for ref pane in panes:
        for push in range(2):
            var local_changes = _local_changes_with_branches()
            local_changes.focus = pane
            var k = UInt32(0x50) if push == 1 else UInt32(0x70)
            var want = _GITOP_PUSH if push == 1 else _GITOP_PULL
            assert_true(local_changes.handle_key(_key(k), screen, registry))
            assert_equal(local_changes._git_op, want)
            # The keystroke never reached the type-to-jump buffer, so the
            # selection is where it was.
            assert_equal(local_changes.selected_branch, 0)
            local_changes.release()
    registry.release()




def test_parse_name_status_z_maps_statuses_to_lsp_change_types() raises:
    """``A`` → created, ``D`` → deleted, ``M`` / ``T`` → changed; paths
    are joined onto the repo root; a trailing partial record is
    dropped rather than turned into a bogus entry."""
    var out = parse_name_status_z(
        String("M\0pkg/a.py\0A\0new.py\0D\0gone.py\0T\0mode.sh\0M\0"),
        String("/repo"),
    )
    assert_equal(len(out), 4)
    assert_equal(out[0].path, String("/repo/pkg/a.py"))
    assert_equal(out[0].change_type, FILE_CHANGE_CHANGED)
    assert_equal(out[1].path, String("/repo/new.py"))
    assert_equal(out[1].change_type, FILE_CHANGE_CREATED)
    assert_equal(out[2].path, String("/repo/gone.py"))
    assert_equal(out[2].change_type, FILE_CHANGE_DELETED)
    assert_equal(out[3].path, String("/repo/mode.sh"))
    assert_equal(out[3].change_type, FILE_CHANGE_CHANGED)
    assert_equal(len(parse_name_status_z(String(""), String("/repo"))), 0)


def test_changed_paths_between_reports_what_a_branch_switch_rewrote() raises:
    """A branch switch is a HEAD move; the files whose content differs
    between the two commits are what the language servers must be told
    about. Modified, added and deleted each map to their LSP change
    type, paths come back absolute, and the same sha twice is empty."""
    var dir = _temp_path(String("_watched_switch"))
    _init_repo_with_commit(dir)
    assert_true(write_file(join_path(dir, String("b.py")), String("b = 1\n")))
    assert_equal(_commit_file(dir, String("a.py"), String("a = 1\n"), String("base")), 0)
    var base = git_head_sha(dir)
    assert_equal(len(base.as_bytes()), 40)
    var checkout_args = string_list(
        String("checkout"), String("-q"), String("-b"), String("feature"),
    )
    assert_equal(_run_git(dir, checkout_args^), 0)
    var remove_args = string_list(String("rm"), String("-q"), String("b.py"))
    assert_equal(_run_git(dir, remove_args^), 0)
    assert_true(write_file(join_path(dir, String("a.py")), String("a = 2\n")))
    assert_equal(_commit_file(dir, String("c.py"), String("c = 3\n"), String("tip")), 0)
    var tip = git_head_sha(dir)
    assert_equal(len(tip.as_bytes()), 40)
    assert_true(base != tip)
    var changes = changed_paths_between(dir, base, tip)
    assert_equal(len(changes), 3)
    assert_true(changes[0].path.endswith(String("/a.py")))
    assert_equal(changes[0].change_type, FILE_CHANGE_CHANGED)
    assert_true(changes[1].path.endswith(String("/b.py")))
    assert_equal(changes[1].change_type, FILE_CHANGE_DELETED)
    assert_true(changes[2].path.endswith(String("/c.py")))
    assert_equal(changes[2].change_type, FILE_CHANGE_CREATED)
    assert_true(changes[0].path.startswith(String("/")))
    # Switching back is the mirror image.
    var back = changed_paths_between(dir, tip, base)
    assert_equal(len(back), 3)
    assert_equal(back[1].change_type, FILE_CHANGE_CREATED)
    assert_equal(back[2].change_type, FILE_CHANGE_DELETED)
    assert_equal(len(changed_paths_between(dir, tip, tip)), 0)
    assert_equal(len(changed_paths_between(dir, String(""), tip)), 0)
    _rm_rf(dir)


def _init_repo_with_commit(dir: String) raises:
    """``git init`` + identity + one commit of ``f.txt``."""
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    if _run_git(dir, init_args^) != 0:
        raise Error("git init failed in " + dir)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    assert_true(
        write_file(join_path(dir, String("f.txt")), String("a\nb\nc\n")),
    )
    var add = string_list(String("add"), String("f.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit^)


def _panel_has(panel_lines: List[String], kinds: List[Int],
               text: String, kind: Int) -> Bool:
    for panel_line_index in range(len(panel_lines)):
        if panel_lines[panel_line_index] == text and kinds[panel_line_index] == kind:
            return True
    return False


def test_local_changes_fills_both_panels_for_a_file_changed_twice() raises:
    """A file with staged *and* unstaged changes populates both right-side
    panels from a single ``git show :path``.

    The index blob is the unstaged side's *before* and the staged side's
    *after* — literally the same fetch, and it used to be spawned twice
    per selection. Sharing it is only safe if both panels still render
    their own hunks, which is what this pins."""
    var dir = _temp_path(String("_both_panels"))
    _init_repo_with_commit(dir)
    # Stage b -> B, then change c -> C in the worktree only.
    assert_true(
        write_file(join_path(dir, String("f.txt")), String("a\nB\nc\n")),
    )
    var add = string_list(String("add"), String("f.txt"))
    _ = _run_git(dir, add^)
    assert_true(
        write_file(join_path(dir, String("f.txt")), String("a\nB\nC\n")),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 1)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    # Unstaged: index (B, c) -> worktree (B, C).
    assert_true(
        _panel_has(local_changes.unstaged.lines, local_changes.unstaged.kind, String("C"), _LINE_ADD),
    )
    assert_true(
        _panel_has(local_changes.unstaged.lines, local_changes.unstaged.kind, String("c"), _LINE_REM),
    )
    # Staged: HEAD (b) -> index (B).
    assert_true(
        _panel_has(local_changes.staged.lines, local_changes.staged.kind, String("B"), _LINE_ADD),
    )
    assert_true(
        _panel_has(local_changes.staged.lines, local_changes.staged.kind, String("b"), _LINE_REM),
    )
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_local_changes_defers_the_right_side_while_the_selection_moves() raises:
    """Arrowing through the file list doesn't rebuild the right side per
    row — it waits for the selection to settle.

    A rebuild costs a ``git show`` spawn plus a full-file tokenize per
    side (~10-25 ms), so paying it for every row a held arrow key passes
    through is what made a long list feel heavy. The build is deferred
    while the selection is moving and runs on the first frame after it
    stops; the old panels stay up meanwhile."""
    var dir = _temp_path(String("_settle"))
    _init_repo_with_commit(dir)
    assert_true(
        write_file(join_path(dir, String("f.txt")), String("a\nb\nZ\n")),
    )
    assert_true(
        write_file(join_path(dir, String("g.txt")), String("new\n")),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 2)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:0"))
    # Move, then paint immediately: the file list follows the keystroke,
    # the right side does not.
    _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
    assert_equal(local_changes.selected_file, 1)
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:0"))
    # Settled (backdate the stamp rather than sleeping) — next frame builds.
    local_changes._selection_moved_ms = monotonic_ms() - 5000
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:1"))
    # A selection set without a keystroke (the mouse path, and every test
    # that assigns ``selected_file``) is never deferred.
    local_changes.selected_file = 0
    local_changes._right_key = String("")
    local_changes._selection_moved_ms = 0
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:0"))
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_local_changes_settle_window_outlasts_the_key_repeat_rate() raises:
    """The build debounce widens to the cadence the selection is moving
    at, so no key-repeat rate can slip a rebuild in between rows.

    A flat ``_SETTLE_MS`` window is a coin flip against the OS repeat
    interval: macOS's default is ~92 ms, longer than the 70 ms floor, so
    every single repeat used to settle long enough to pay a full
    rebuild (~25-45 ms on a big tree) and a held arrow key crawled.
    Cadence is simulated by backdating the move stamps rather than
    sleeping."""
    var dir = _temp_path(String("_settle_rate"))
    _init_repo_with_commit(dir)
    assert_true(
        write_file(join_path(dir, String("f.txt")), String("a\nb\nZ\n")),
    )
    assert_true(
        write_file(join_path(dir, String("g.txt")), String("new\n")),
    )
    assert_true(
        write_file(join_path(dir, String("h.txt")), String("third\n")),
    )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 3)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:0"))
    # An isolated move keeps the short floor: a deliberate single Down
    # still shows its diff on the next settled frame.
    _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
    assert_equal(local_changes._selection_move_gap_ms, 0)
    assert_equal(local_changes._settle_window_ms(), _SETTLE_MS)
    # Now a second move one repeat interval later — that's a burst, and
    # the window has to grow past the interval itself.
    var repeat = 92
    local_changes._selection_moved_ms = monotonic_ms() - repeat
    _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
    assert_equal(local_changes.selected_file, 2)
    # The gap is read off the real clock, so it's ``repeat`` plus however
    # long the two statements above took — asserting it exactly is a race
    # this test lost under load. What matters is that the cadence
    # registered as a burst and that the window outgrew it.
    assert_true(local_changes._selection_move_gap_ms >= repeat)
    assert_true(local_changes._selection_move_gap_ms <= _BURST_GAP_MS)
    assert_true(local_changes._settle_window_ms() > local_changes._selection_move_gap_ms)
    # Stillness longer than the old flat floor but shorter than the
    # cadence: the frame the next repeat would land on must not build.
    local_changes._selection_moved_ms = monotonic_ms() - (_SETTLE_MS + 5)
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:0"))
    # Key released — the window elapses and the panels fill in.
    local_changes._selection_moved_ms = monotonic_ms() - (local_changes._settle_window_ms() + 5)
    local_changes.paint(canvas, screen, registry)
    assert_equal(local_changes._right_key, String("f:2"))
    # A cadence slower than a burst isn't scrolling; it goes back to the
    # floor so stepping row by row stays immediate.
    local_changes._selection_moved_ms = monotonic_ms() - (_BURST_GAP_MS + 50)
    _ = local_changes.handle_key(_key(KEY_UP), screen, registry)
    assert_equal(local_changes._selection_move_gap_ms, 0)
    assert_equal(local_changes._settle_window_ms(), _SETTLE_MS)
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_local_changes_wheel_scrolls_the_sidebar_view() raises:
    """The wheel over a sidebar pane scrolls its viewport — three rows a
    notch, selection and focus untouched — like every other list in the
    app (``file_tree``, ``dir_browser``, the right-hand diff panels).

    It used to move the *selection* one row a notch instead, so an
    aggressive spin crawled (one row against three everywhere else, on a
    list whose whole point is being long) and asked for a right-panel
    rebuild per notch on top of that."""
    var dir = _temp_path(String("_wheel"))
    _init_repo_with_commit(dir)
    for number in range(30):
        assert_true(
            write_file(
                join_path(dir, String("f") + String(number) + String(".txt")),
                String("x\n"),
            ),
        )
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_true(len(local_changes.files) >= 30)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var selection_before = local_changes.selected_file
    var focus_before = local_changes.focus
    # A point inside the Files pane body (the pane is the topmost of the
    # three, a couple of rows below the modal's title + subtitle).
    var over_files = Point(4, 6)
    assert_equal(local_changes._pane_at(over_files, screen), _PANE_FILES)
    _ = local_changes.handle_mouse(
        Event.mouse_event(over_files, MOUSE_WHEEL_DOWN), screen, registry,
    )
    assert_equal(local_changes.scroll_files, 3)
    assert_equal(local_changes.selected_file, selection_before)
    assert_equal(local_changes.focus, focus_before)
    # The selection didn't move, so nothing asked the right side to
    # rebuild — that's what makes a fast spin free.
    assert_equal(local_changes._selection_moved_ms, 0)
    # Clamped at both ends: a hard flick can't run off the list.
    for _ in range(200):
        _ = local_changes.handle_mouse(
            Event.mouse_event(over_files, MOUSE_WHEEL_DOWN), screen, registry,
        )
    var max_scroll = len(local_changes.file_rows) - local_changes._pane_view_height(
        _PANE_FILES, screen,
    )
    if max_scroll < 0:
        max_scroll = 0
    assert_equal(local_changes.scroll_files, max_scroll)
    for _ in range(200):
        _ = local_changes.handle_mouse(
            Event.mouse_event(over_files, MOUSE_WHEEL_UP), screen, registry,
        )
    assert_equal(local_changes.scroll_files, 0)
    # An arrow key still owns the selection, and pulls the view back to
    # it from wherever the wheel left off.
    for _ in range(20):
        _ = local_changes.handle_mouse(
            Event.mouse_event(over_files, MOUSE_WHEEL_DOWN), screen, registry,
        )
    assert_true(local_changes.scroll_files > 0)
    _ = local_changes.handle_key(_key(KEY_DOWN), screen, registry)
    assert_equal(local_changes.selected_file, selection_before + 1)
    # ``_nudge_files_scroll_up`` scrolls up *just* enough, so the newly
    # selected row lands on the pane's top line.
    assert_equal(local_changes.scroll_files, local_changes._file_row_of(local_changes.selected_file))
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_local_changes_poll_waits_for_the_scroll_to_stop() raises:
    """The external-change poll doesn't spawn its ``git status`` while
    the user is mid-gesture.

    Reading its output, and the refresh a change brings, would still drop
    a frame in the middle of the scroll. Deferring costs nothing — it runs
    on the first quiet frame instead."""
    var dir = _temp_path(String("_pollquiet"))
    _init_repo_with_commit(dir)
    assert_true(write_file(join_path(dir, String("a.txt")), String("a\n")))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    # Make the interval itself due, so only the input gate can hold it.
    local_changes._last_poll_ms = monotonic_ms() - 5000
    var due = local_changes._last_poll_ms
    _ = local_changes.handle_mouse(
        Event.mouse_event(Point(4, 6), MOUSE_WHEEL_DOWN), screen, registry,
    )
    local_changes._poll_external_change()
    assert_equal(local_changes._last_poll_ms, due)
    # Gesture over (backdate the stamp rather than sleeping): it runs.
    local_changes._input_ms = monotonic_ms() - 5000
    local_changes._poll_external_change()
    assert_true(local_changes._last_poll_ms > due)
    local_changes.release()
    registry.release()
    _rm_rf(dir)


def test_local_changes_poll_reads_git_status_without_waiting_for_it() raises:
    # Run synchronously, the poll's ``git status`` held up the UI for as
    # long as git took, every second: 60-90 ms on a 7000-file repo
    var dir = _temp_path(String("_pollasync"))
    _init_repo_with_commit(dir)
    var local_changes = LocalChanges()
    local_changes.open(dir)
    var before = len(local_changes.files)
    assert_true(write_file(join_path(dir, String("new.txt")), String("n\n")))
    local_changes._last_poll_ms = monotonic_ms() - 5000
    local_changes._poll_external_change()
    # started, not waited for
    assert_true(local_changes._poll_git.is_active())
    assert_equal(len(local_changes.files), before)
    var waited = 0
    while local_changes._poll_git.is_active() and waited < 5000:
        sleep_ms(10)
        waited += 10
        local_changes._poll_external_change()
    assert_equal(len(local_changes.files), before + 1)
    # nothing changed since: the next poll leaves the panels alone
    local_changes._last_poll_ms = monotonic_ms() - 5000
    local_changes._poll_external_change()
    while local_changes._poll_git.is_active() and waited < 10000:
        sleep_ms(10)
        waited += 10
        local_changes._poll_external_change()
    assert_equal(len(local_changes.files), before + 1)
    local_changes.release()
    _rm_rf(dir)


def test_local_changes_staging_a_line_lands_on_the_next_change() raises:
    """Space on a diff line stages it and leaves the cursor on the *next*
    changed line, not back at the top of the rebuilt panel.

    Staging a hunk line by line is a run of Space presses; before this
    the panel rebuild reset the cursor to row 0 and every press had to
    be preceded by scrolling back down."""
    var dir = _temp_path(String("_stage_next"))
    _init_repo_with_commit(dir)
    # Three separate one-line changes, far enough apart to sit in
    # distinct hunks.
    var body = String("")
    for number in range(1, 41):
        if number == 5 or number == 20 or number == 35:
            body += String("changed ") + String(number) + String("\n")
        else:
            body += String("line ") + String(number) + String("\n")
    var base = String("")
    for number in range(1, 41):
        base += String("line ") + String(number) + String("\n")
    assert_true(write_file(join_path(dir, String("f.txt")), base))
    var add = string_list(String("add"), String("f.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("base"),
    )
    _ = _run_git(dir, commit^)
    assert_true(write_file(join_path(dir, String("f.txt")), body))
    var local_changes = LocalChanges()
    local_changes.open(dir)
    assert_equal(len(local_changes.files), 1)
    var registry = GrammarRegistry()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    # Right into the Unstaged panel — it lands on the first stageable row.
    _ = local_changes.handle_key(_key(KEY_RIGHT), screen, registry)
    assert_equal(local_changes.focus, _PANE_RIGHT_UNSTAGED)
    var first = local_changes.unstaged.cursor
    var first_line = local_changes.unstaged.file_line[first]
    assert_true(first_line > 0)
    # Stage it. The panel rebuilds without that row; the cursor has to
    # end up on a stageable row further down the file, not at the top.
    _ = local_changes.handle_key(_key(KEY_SPACE), screen, registry)
    local_changes.paint(canvas, screen, registry)
    var after = local_changes.unstaged.cursor
    assert_true(local_changes.unstaged.kind[after] == _LINE_ADD
                or local_changes.unstaged.kind[after] == _LINE_REM)
    assert_true(local_changes.unstaged.file_line[after] >= first_line)
    # And the panel scrolled to keep it visible.
    assert_true(after >= local_changes.unstaged.scroll)
    # Unstaging from the Staged panel follows the same rule.
    local_changes.focus = _PANE_RIGHT_STAGED
    var s_first = -1
    for line_index in range(len(local_changes.staged.lines)):
        if local_changes.staged.diff_line[line_index] >= 0 \
                and (local_changes.staged.kind[line_index] == _LINE_ADD
                     or local_changes.staged.kind[line_index] == _LINE_REM):
            s_first = line_index
            break
    assert_true(s_first >= 0)
    local_changes.staged.cursor = s_first
    var s_line = local_changes.staged.file_line[s_first]
    _ = local_changes.handle_key(_key(KEY_SPACE), screen, registry)
    local_changes.paint(canvas, screen, registry)
    if len(local_changes.files) > 0 and local_changes.staged.cursor < len(local_changes.staged.kind):
        var staged_cursor = local_changes.staged.cursor
        if local_changes.staged.diff_line[staged_cursor] >= 0:
            assert_true(local_changes.staged.file_line[staged_cursor] >= s_line)
    local_changes.release()
    registry.release()
    _rm_rf(dir)

def test_github_repo_web_url_parses_every_remote_shape() raises:
    """``github_repo_web_url`` normalizes the remote forms git hands back
    into one ``https://github.com/owner/repo``, and answers empty for
    anything that isn't a github.com repo root.

    The empty answers matter as much as the parses: the caller turns this
    into a github.com-shaped ``/compare/`` URL, so a GitLab or
    self-hosted remote has to fall through to "no GitHub remote" rather
    than open a browser at a path that forge doesn't serve."""
    var want = String("https://github.com/boxed/TurboKod")
    # scp-style, the default for an SSH clone.
    assert_equal(
        github_repo_web_url(String("git@github.com:boxed/TurboKod.git")), want,
    )
    # No ``.git`` suffix.
    assert_equal(
        github_repo_web_url(String("git@github.com:boxed/TurboKod")), want,
    )
    # HTTPS, with and without the suffix / a trailing slash.
    assert_equal(
        github_repo_web_url(String("https://github.com/boxed/TurboKod.git")),
        want,
    )
    assert_equal(
        github_repo_web_url(String("https://github.com/boxed/TurboKod/")),
        want,
    )
    # A token in the userinfo is stripped, not leaked into the web URL.
    assert_equal(
        github_repo_web_url(
            String("https://x-token:secret@github.com/boxed/TurboKod.git"),
        ),
        want,
    )
    # ``ssh://`` with an explicit port — the firewall-friendly 443 form.
    assert_equal(
        github_repo_web_url(
            String("ssh://git@ssh.github.com:443/boxed/TurboKod.git"),
        ),
        want,
    )
    # Not GitHub, or not a repo root.
    assert_equal(
        len(github_repo_web_url(
            String("git@gitlab.com:boxed/TurboKod.git"),
        ).as_bytes()),
        0,
    )
    assert_equal(
        len(github_repo_web_url(
            String("git@github.example.com:boxed/TurboKod.git"),
        ).as_bytes()),
        0,
    )
    assert_equal(
        len(github_repo_web_url(
            String("https://github.com/boxed/TurboKod/tree/main"),
        ).as_bytes()),
        0,
    )
    assert_equal(
        len(github_repo_web_url(String("/srv/git/turbokod.git")).as_bytes()),
        0,
    )
    assert_equal(len(github_repo_web_url(String("")).as_bytes()), 0)


def test_branch_pane_o_opens_the_github_compare_page() raises:
    """``o`` on a non-main branch queues its GitHub compare URL — the
    create-a-pull-request form — for the host to open.

    The slash in ``feature/thing`` has to survive as a real path
    separator; percent-encoding it would send GitHub looking for a branch
    literally named ``feature%2Fthing``."""
    var dir = _temp_path(String("_git_compare"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    assert_true(write_file(join_path(dir, String("a.txt")), String("alpha\n")))
    var add = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add^)
    var commit = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit^)
    var remote = string_list(
        String("remote"), String("add"), String("origin"),
        String("git@github.com:boxed/TurboKod.git"),
    )
    _ = _run_git(dir, remote^)
    var branch = string_list(String("branch"), String("feature/thing"))
    _ = _run_git(dir, branch^)

    assert_equal(
        github_compare_url(dir, String("feature/thing")),
        String(
            "https://github.com/boxed/TurboKod/compare/feature/thing?expand=1",
        ),
    )

    var local_changes = LocalChanges()
    local_changes.open(dir)
    local_changes.focus = _PANE_BRANCHES
    var target = -1
    for branch_index in range(len(local_changes.branches)):
        if local_changes.branches[branch_index].name == String("feature/thing"):
            target = branch_index
    assert_true(target >= 0)
    local_changes.selected_branch = target
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    assert_true(
        local_changes.handle_key(_key(UInt32(ord("o"))), screen, registry),
    )
    assert_equal(
        local_changes.consume_open_url(),
        String(
            "https://github.com/boxed/TurboKod/compare/feature/thing?expand=1",
        ),
    )
    # Consumed once, so a re-render can't launch a second browser tab.
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    # Success is non-modal: the compare page is the feedback.
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    local_changes.release()
    _rm_rf(dir)


def test_branch_pane_o_refuses_main_and_a_non_github_remote() raises:
    """``o`` opens nothing on ``main`` (the compare against the base
    branch is empty) or in a repo with no GitHub remote — and says why
    modally, since nothing on screen changed to explain the no-op."""
    var local_changes = _local_changes_with_branches()
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    local_changes.selected_branch = 0                       # main
    assert_true(local_changes.handle_key(_key(UInt32(ord("o"))), screen, registry))
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(String("base branch") in local_changes.overlay_message)
    local_changes._close_overlay()

    # ``_not_a_repo()`` isn't a repo, so ``feature-x`` has no remote to resolve.
    local_changes.selected_branch = 1                       # feature-x
    assert_true(local_changes.handle_key(_key(UInt32(ord("o"))), screen, registry))
    assert_equal(len(local_changes.consume_open_url().as_bytes()), 0)
    assert_equal(local_changes.overlay, _OVERLAY_STATUS)
    assert_true(String("GitHub") in local_changes.overlay_message)
    local_changes.release()


def test_local_changes_ctrl_p_pushes_to_a_picked_remote() raises:
    """Ctrl+P opens a remote picker: it starts on the remote a plain push
    would use, typing jumps to the first remote with that prefix, arrows
    move, and Enter pushes the current branch to the chosen remote."""
    var root = _temp_path(String("_remote_pick"))
    _rm_rf(root)
    _ensure_dir(root)
    _ = _run_git(root, string_list(String("init"), String("-q"), String("-b"), String("main")))
    for name in [String("origin"), String("upstream"), String("fork"), String("upload")]:
        _ = _run_git(root, string_list(
            String("remote"), String("add"), name, String("/nonexistent/") + name,
        ))
    var local_changes = LocalChanges()
    local_changes.open(root)
    local_changes.focus = _PANE_FILES
    var screen = Rect(0, 0, 100, 30)
    var registry = GrammarRegistry()
    _ = local_changes.handle_key(_key(UInt32(ord("p")), MOD_CTRL), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_REMOTE_PICK)
    assert_equal(len(local_changes._remotes), 4)
    # No upstream configured → a plain push would go to origin.
    assert_equal(local_changes._remotes[local_changes._remote_selection], String("origin"))
    # The picker lists every remote.
    var canvas = Canvas(screen.width(), screen.height())
    local_changes.paint(canvas, screen, registry)
    var painted = String("")
    for y in range(screen.height()):
        for x in range(screen.width()):
            painted += canvas.get(x, y).glyph
    for name in [String("origin"), String("upstream"), String("fork"), String("upload")]:
        assert_true(name in painted)
    # ``git remote`` lists alphabetically: fork, origin, upload, upstream.
    # Type-to-jump accumulates: "u" → upload, "ups" → upstream.
    _ = local_changes.handle_key(_key(UInt32(ord("u"))), screen, registry)
    assert_equal(local_changes._remotes[local_changes._remote_selection], String("upload"))
    _ = local_changes.handle_key(_key(UInt32(ord("p"))), screen, registry)
    _ = local_changes.handle_key(_key(UInt32(ord("s"))), screen, registry)
    assert_equal(local_changes._remotes[local_changes._remote_selection], String("upstream"))
    # Arrows still move.
    _ = local_changes.handle_key(_key(KEY_UP), screen, registry)
    assert_equal(local_changes._remotes[local_changes._remote_selection], String("upload"))
    _ = local_changes.handle_key(_key(KEY_ENTER), screen, registry)
    assert_equal(local_changes.overlay, _OVERLAY_NONE)
    assert_equal(local_changes._git_op, _GITOP_PUSH)
    assert_true(String("push upload HEAD") in local_changes.git_runner.command)
    _drain_git_op(local_changes)
    _rm_rf(root)


def test_commit_info_file_summary_rows_point_at_their_diff() raises:
    """A commit's info panel opens with a per-file summary; each row's
    ``file_line`` is the panel row where that file's diff begins."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    var show = String(
        "commit abc1234\nAuthor: A <a@b.c>\n\n    msg\n\n"
        "diff --git a/x.txt b/x.txt\nindex 1..2 100644\n"
        "--- a/x.txt\n+++ b/x.txt\n@@ -3,2 +7,3 @@\n a\n+b\n+c\n-d\n"
        "diff --git a/gone.txt b/gone.txt\ndeleted file mode 100644\n"
        "index 1..0\n--- a/gone.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-z\n"
    )
    local_changes._populate_commit_info(show, String(""), registry)
    var starts = List[Int]()
    var summary = 0
    for line_index in range(len(local_changes.info.lines)):
        if local_changes.info.kind[line_index] == _LINE_INFO and len(local_changes.info.file_path[line_index].as_bytes()) > 0:
            summary += 1
            starts.append(local_changes.info.file_line[line_index])
            assert_true(local_changes.info.file_line[line_index] > line_index)
            assert_true(local_changes.info.file_line[line_index] < len(local_changes.info.lines))
    assert_equal(summary, 2)
    assert_true(starts[0] < starts[1])


def test_commit_info_leaves_out_huge_diffs_until_asked() raises:
    """A diff past the per-file cap gets a placeholder row instead of its
    lines — laying out a vendoring commit's hundreds of thousands of rows
    hung the view for seconds — and activating the row lays it out."""
    var local_changes = LocalChanges()
    local_changes.open(_not_a_repo())
    var registry = GrammarRegistry()
    var show = String(
        "commit abc1234\nAuthor: A <a@b.c>\n\n    msg\n\n"
        "diff --git a/big.txt b/big.txt\nnew file mode 100644\n"
        "--- /dev/null\n+++ b/big.txt\n@@ -0,0 +1,5000 @@\n"
    )
    for number in range(5000):
        show += String("+line ") + String(number) + String("\n")
    show += String(
        "diff --git a/x.txt b/x.txt\nindex 1..2 100644\n"
        "--- a/x.txt\n+++ b/x.txt\n@@ -1 +1 @@\n-a\n+b\n"
    )
    local_changes._populate_commit_info(show, String(""), registry)
    assert_equal(len(local_changes._collapsed_rows), 1)
    assert_equal(local_changes._collapsed_paths[0], String("big.txt"))
    assert_true(len(local_changes.info.lines) < 100)
    var small_laid_out = False
    for line_index in range(len(local_changes.info.lines)):
        if local_changes.info.kind[line_index] == _LINE_ADD and local_changes.info.lines[line_index] == String("b"):
            small_laid_out = True
    assert_true(small_laid_out)
    assert_false(local_changes._expand_commit_diff(local_changes._collapsed_rows[0] + 1))
    assert_true(local_changes._expand_commit_diff(local_changes._collapsed_rows[0]))
    local_changes.info.reset()
    local_changes._collapsed_rows = List[Int]()
    local_changes._collapsed_paths = List[String]()
    local_changes._populate_commit_info(show, String(""), registry)
    assert_equal(len(local_changes._collapsed_rows), 0)
    assert_true(len(local_changes.info.lines) > 5000)


def test_blame_table_keeps_one_record_per_commit() raises:
    """A file's blame is stored as its distinct commits plus an index per
    line (a ``BlameLine`` per line was 152 bytes of headers each), and
    still reads a line at a time."""
    var a = BlameLine()
    a.short_sha = String("aaaaaaaa")
    a.sha = String("aaaaaaaa00000000000000000000000000000000")
    a.author = String("Ada")
    a.summary = String("first")
    var b = BlameLine()
    b.short_sha = String("bbbbbbbb")
    b.sha = String("bbbbbbbb00000000000000000000000000000000")
    b.author = String("Bob")
    var lines = List[BlameLine]()
    lines.append(a)
    lines.append(a)
    lines.append(b)
    lines.append(BlameLine())
    lines.append(a)
    var table = BlameTable.from_lines(lines)
    assert_equal(len(table), 5)
    assert_equal(len(table.commits), 3)
    assert_equal(table[0].author, String("Ada"))
    assert_equal(table[1].summary, String("first"))
    assert_equal(table[2].short_sha, String("bbbbbbbb"))
    assert_equal(table[3].short_sha, String(""))
    assert_equal(table[4].sha, a.sha)
    assert_equal(len(BlameTable()), 0)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
