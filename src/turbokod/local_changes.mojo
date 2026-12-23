"""LocalChanges: lazygit-style "what's going on with this repo?" view.

The left sidebar stacks three panels:

* **Modified files** — every entry from ``git status``: tracked files
  with staged or unstaged changes plus untracked files. Each row leads
  with the porcelain X (staged) and Y (worktree) columns colored green
  / red respectively, then the path. Enter opens the file; Space
  toggles whole-file staged status (``git add`` if there's anything in
  the worktree column, ``git restore --staged`` otherwise).
* **Branches** — local branches sorted by most recent commit, with the
  currently checked-out branch tagged ``*``, followed by the
  remote-tracking branches (``origin/feature``) painted dimmed. On a
  remote row Space checks out a local branch tracking it (or the
  existing local one), ``o`` compares it, and ``d`` deletes it *on the
  remote* (``git push <remote> --delete``): a confirm when its work
  is already on the main line, otherwise the first three characters of
  its name have to be typed. ``M`` / ``r`` don't apply to remote rows. Space checks out the
  selected branch (``git checkout``); ``M`` integrates it into the
  checked-out branch, asking first *how* — ``m`` for a merge commit
  (``git merge --no-ff``) or ``r`` for straight history
  (``git rebase``). ``r`` on the row is that second answer given up
  front, running the rebase with no question. The rebase always rewrites
  the topic branch and never ``main`` / ``master``: selecting the main
  line from a topic branch replays *your* branch onto it (``git rebase
  main``), while selecting a topic branch from the main line replays the
  topic and fast-forwards. ``d`` deletes it, straight away
  when its work is already on ``main`` / ``master`` and behind a
  confirm when it isn't (which is also what an unrecognized main line,
  or the main branch itself, gets). "Already on main" is decided by
  ``git_changes.branch_is_merged``, which compares *content* — a
  rebased or squash-merged branch counts as merged even though its
  commits carry different SHAs and ``git branch -d`` would refuse it.
  ``o`` opens the branch's GitHub compare page — the create-a-pull-
  request form — in the browser, for any branch other than
  ``main`` / ``master`` in a repo whose push remote is on github.com.
* **Commits** — the last 500 commits on whichever ref is reachable from
  ``HEAD``.

The right side is split: when a file is selected it shows two stacked
panels — **Unstaged** on top, **Staged** below — each scrolling
independently with its own cursor. For a branch / commit selection it
collapses to a single info panel showing the log / show output. Right-
arrow enters the right side (lands on Unstaged for files); Tab cycles
between Unstaged and Staged when both are visible. Within a right
panel, Up/Down moves the line cursor and Space stages / unstages the
single ``+`` / ``-`` line under the cursor (forward from Unstaged,
``--reverse`` from Staged). ``http(s)://`` URLs in the info panel's text
— a commit message, a branch-log subject — paint as underlined blue
links and open in the system browser when clicked.

``p`` (pull), ``P`` (push) and Ctrl+P (push to a remote chosen from a
list — type to jump, Enter to push) act on the repo rather than on a
selection, so they work from any of the three sidebar panels.

Tab / Shift+Tab cycle focus between the three sidebar panels, or
between the two right-side panels when focus is on the right.
Up/Down/PgUp/PgDn, Home/End operate on the focused panel; Left-arrow
returns focus from the right side to whichever sidebar panel was last
active.

The dividers are ``SplitArea``s — drag the ``│`` column between sidebar
and right side, or a ``─`` row between panels, to resize; a double click
puts one back. Sizes are fractions, so they scale with the window, and
are remembered until the modal closes.

**Reporting outcomes.** Every git operation ends in one of three ways,
chosen by whether its output was the one git prints when nothing
interesting happened (``git_output.GitOutputMatchers``, which holds the
per-subcommand regexes for what "boring" looks like):

* *Routine success* — the spinner closes and a one-line summary lands on
  the sub-title row (``flash_message``), aging out after ``_FLASH_MS``.
  Nothing to dismiss: the panels have already refreshed to show the
  result, so a modal would charge a keystroke for a confirmation.
* *Success with something to say* — a ``pre-push`` hook, or a Dokku-style
  remote streaming a deploy log back over ``remote:``. The output opens
  full screen (``_OVERLAY_OUTPUT``), scrolled to the bottom and
  scrollable, and waits for ESC. Its ``http(s)://`` spans paint as
  underlined blue links and open in the browser when clicked — a push
  that answers with "create a pull request by visiting <url>" is the
  reason the log is on screen at all. While such a child is still
  *running*, ``_promote_if_interesting`` also grows the corner spinner
  into the same full-screen frame, so a two-minute deploy is watchable
  live rather than summarized afterwards.
* *Failure* — same full-screen output view, for the same reason: nothing
  on screen changed to explain it.

``_show_status`` is the modal/non-modal fork; ``tick``'s reap is where the
three-way choice is made.
"""


from std.collections.list import List

from .canvas import Canvas, paint_drop_shadow, utf8_byte_cell_map
from .cell import Cell
from .clipboard import clipboard_copy
from .diff import is_whitespace_change, realign_whitespace_changes
from .colors import (
    Attr, BLACK, BORDER_FOCUS, CYAN, DARK_GRAY, EDITOR_BG, EDITOR_FG,
    GREEN, LIGHT_BLUE, LIGHT_CYAN, LIGHT_GRAY, LIGHT_GREEN, LIGHT_MAGENTA,
    LIGHT_RED, LIGHT_YELLOW, MAGENTA, PANE_BG, STYLE_UNDERLINE, SYN_IDENT,
    WHITE, YELLOW,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC,
    KEY_HOME, KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_SPACE,
    KEY_TAB, KEY_UP, MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT,
    MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .highlight import (
    GrammarRegistry, Highlight, HighlightCache,
    extension_of, highlight_for_extension_cached,
)
from .output_links import OutputLink, extract_url_links, link_at
from .painter import Painter
from .file_io import basename, ci_less, join_path, read_file, stat_file
from .window import DockedPanelStack, paint_window_title, paint_window_title_at
from .git_changes import (
    apply_patch_to_index, apply_patch_to_worktree, branch_is_merged,
    branch_push_remote, ChangedFile, compute_staged_diff,
    compute_unstaged_diff, compute_untracked_diff, create_reworded_commit,
    fetch_blob_text, fetch_branch_log, fetch_commit_message, fetch_commit_show,
    fetch_git_branches, fetch_git_commits, fetch_git_remote_branches,
    fetch_git_remotes, fetch_git_status, fetch_merged_commits, format_age,
    git_base_argv,
    git_state_mtimes, git_status_argv, GitBranch, GitCommit, GitFileStatus,
    github_compare_url, GitStateMtimes, has_merge_between, head_short_sha,
    main_line_branch, parse_git_status, parse_unified_diff_files,
    split_show_output, summarize_file_diff,
    stage_file, strip_remote_prefix, unstage_file,
)
from .line_stream import OutputStream
from .git_output import (
    GIT_OUT_BRANCH_DELETE, GIT_OUT_CHECKOUT, GIT_OUT_COMMIT, GIT_OUT_MERGE,
    GIT_OUT_OTHER, GIT_OUT_PULL, GIT_OUT_PUSH, GIT_OUT_REBASE,
    GIT_OUT_RESTORE, GitOut,
    GitOutputMatchers, complete_lines,
)
from .posix import monotonic_ms, wall_clock_ms
from .install_runner import InstallRunner
from .test_results import TestResultsView
from .string_utils import (
    append_in_place,
    byte_slice,
    display_columns,
    fnv32,
    is_ascii_digit,
    parse_uint_range,
    text_cells,
    split_lines,
    split_lines_no_trailing,
    starts_with,
    string_list,
    tail_to_columns,
)
from .text_field import TextField
from .type_ahead import TypeAhead, is_type_ahead_key, type_ahead_pick
from .buttons import BUTTON_FIRED, ShadowButton, paint_shadow_button
from .editor import Editor
from .config import WRAP_SOFT
from .list_box import clamp_list_scroll, paint_list_rows
from .scrollbar import ScrollBarArea
from .split_area import SplitArea
from .picker_input import picker_nav_key, scroll_to_reveal
from .stable_sort import permute, stable_order


comptime _COMMIT_LIMIT: Int = 500

comptime _PANE_FILES:           Int = 0
comptime _PANE_BRANCHES:        Int = 1
comptime _PANE_COMMITS:         Int = 2
# Right side. Splits into UNSTAGED (top) + STAGED (bottom) for file
# selections; collapses to a single INFO panel for branch / commit
# selections (where there's no concept of staging).
comptime _PANE_RIGHT_UNSTAGED:  Int = 3
comptime _PANE_RIGHT_STAGED:    Int = 4
comptime _PANE_RIGHT_INFO:      Int = 5

# Minimum body rows for any panel (header is one row on top of this).
comptime _PANEL_MIN_BODY:   Int = 1
comptime _PANEL_MIN_H:      Int = 1 + _PANEL_MIN_BODY

# Overlay modes — when not NONE, an inline modal (commit prompt /
# confirmation / status flash) is on top of the normal LocalChanges UI
# and intercepts key events.
enum GitOverlay(ImplicitlyCopyable, Equatable, Writable):
    """The inline modal on top of the git view (the ``_OVERLAY_*``
    aliases below say what each is)."""

    case none
    case commit
    case amend_confirm
    case revert_confirm
    case status
    case discard_line_confirm
    case delete_branch_confirm
    case output
    case merge_choice
    case edit_msg
    case remote_pick
    case delete_remote_typed


comptime _OVERLAY_NONE = GitOverlay.none
comptime _OVERLAY_COMMIT = GitOverlay.commit   # type a commit message
comptime _OVERLAY_AMEND_CONFIRM = GitOverlay.amend_confirm   # Enter: amend HEAD with --no-edit
comptime _OVERLAY_REVERT_CONFIRM = GitOverlay.revert_confirm   # Enter: discard changes for file
comptime _OVERLAY_STATUS = GitOverlay.status   # a failure or refusal message; any key dismisses it
comptime _OVERLAY_DISCARD_LINE_CONFIRM = GitOverlay.discard_line_confirm  # Enter: discard one worktree line
comptime _OVERLAY_DELETE_BRANCH_CONFIRM = GitOverlay.delete_branch_confirm  # Enter: force-delete an unmerged branch
comptime _OVERLAY_OUTPUT = GitOverlay.output   # full-screen scrollback of a git op's output
comptime _OVERLAY_MERGE_CHOICE = GitOverlay.merge_choice  # m/r: merge commit or rebase
comptime _OVERLAY_EDIT_MSG = GitOverlay.edit_msg  # multi-line edit of a commit message
comptime _OVERLAY_REMOTE_PICK = GitOverlay.remote_pick  # choose a remote to push to
comptime _OVERLAY_DELETE_REMOTE_TYPED = GitOverlay.delete_remote_typed  # type a prefix: delete an unmerged remote branch
comptime _REMOTE_PICK_MAX_ROWS: Int = 10

# Save-button face for the message editor. The chord is spelled out on
# the button because Enter is taken by newlines in a multi-line input, so
# the key the user reaches for first is deliberately *not* the one that
# submits. Both modifiers are listed (and both are accepted) since the
# same label is painted by the native macOS host and the terminal
# frontend, where ⌘ doesn't exist.
comptime _SAVE_BUTTON_LABEL = " Save  ⌘/Ctrl+↵ "

# How long a success flash stays on the sub-title row before the row
# reverts to the project root. Long enough to read a one-liner, and it
# never stands between the user and their next keystroke.
comptime _FLASH_MS: Int = 4000

# Rows a PgUp / PgDn moves in the full-screen output log. A fixed step
# rather than a viewport-derived one: the key handler has no bounds, and
# paint clamps whatever it produces.
comptime _OUTPUT_PAGE: Int = 15

# How much of an unmerged remote branch's name has to be typed before it
# is deleted from the remote. Enough that it can't be a stray keystroke,
# and that it has to be *this* branch.
comptime _REMOTE_DELETE_TYPED_PREFIX: Int = 3

# Answer keys for the merge-style choice: M(erge commit) / R(ebase).
comptime _KEY_M_UPPER = UInt32(0x4D)
comptime _KEY_M_LOWER = UInt32(0x6D)
comptime _KEY_R_UPPER = UInt32(0x52)
comptime _KEY_R_LOWER = UInt32(0x72)

# In-flight async git ops. Tracked so that on completion we know which
# op finished (for the success message + which refresh to run) and so
# the user-facing popup title reads naturally ("Pushing", "Pulling", …).
# Stored on ``LocalChanges._git_op`` while ``git_runner`` is active.
enum GitOp(ImplicitlyCopyable, Equatable, Writable):
    case none
    case commit
    case amend
    case pull
    case push
    case revert
    case checkout
    case merge
    case branch_delete
    case rebase
    case reword
    case remote_branch_delete


comptime _GITOP_NONE = GitOp.none
comptime _GITOP_COMMIT = GitOp.commit
comptime _GITOP_AMEND = GitOp.amend
comptime _GITOP_PULL = GitOp.pull
comptime _GITOP_PUSH = GitOp.push
comptime _GITOP_REVERT = GitOp.revert
comptime _GITOP_CHECKOUT = GitOp.checkout
comptime _GITOP_MERGE = GitOp.merge
comptime _GITOP_BRANCH_DELETE = GitOp.branch_delete
comptime _GITOP_REBASE = GitOp.rebase
comptime _GITOP_REWORD = GitOp.reword  # rewrite an unpushed commit's message
comptime _GITOP_REMOTE_BRANCH_DELETE = GitOp.remote_branch_delete  # git push <remote> --delete

# How often (ms) the open modal re-checks git for state that changed on
# disk behind our back — a save in an editor, a commit/checkout in another
# terminal — so the panels never show a stale worktree. One ``git status``
# + a few ``stat`` calls per tick; cheap enough at ~1 Hz.
comptime _LC_POLL_INTERVAL_MS: Int = 1000
# How quiet the view has to be before the external-change poll spawns
# its ``git status``. Long enough to sit out a wheel spin's momentum
# tail, short enough that a refresh still feels immediate after one.
comptime _LC_INPUT_QUIET_MS:   Int = 250

# How still the sidebar selection has to be before the right-side
# panels are rebuilt. Short enough that a single deliberate Down reads
# as immediate — it is only the floor, because a fixed window can't
# swallow a key-repeat burst it happens to be shorter than: macOS's
# *default* repeat interval is ~92 ms, so with a flat 70 ms every
# single repeat settled long enough to pay a full rebuild (~25-45 ms
# measured on a 2000-file tree, see ``bench/git_view_bench.mojo``) and
# a held arrow key crawled. The real window is derived from the
# observed cadence instead — see ``_settle_window_ms``.
comptime _SETTLE_MS:      Int = 70
# How much of a commit's diff the info panel lays out up front. Every row
# costs a tokenize plus its share of the native host's JSON (~25 us), so a
# vendoring commit — thousands of files, hundreds of thousands of lines —
# froze the view for a quarter of a minute on one click. A file whose diff
# is longer than the per-file cap, or that comes after the budget ran out,
# gets its banner and a one-row placeholder instead; activating that row
# lays the file out in full (``_expand_commit_diff``).
comptime _COMMIT_FILE_DIFF_CAP: Int = 1500
comptime _COMMIT_DIFF_BUDGET:   Int = 12000
# A move landing within this of the previous one counts as part of a
# burst (held arrow key, wheel spin) rather than a deliberate step.
# Covers every OS repeat rate fast enough to feel like scrolling;
# slower cadences leave time for a build between rows anyway.
comptime _BURST_GAP_MS:   Int = 300
# Stillness required on top of the burst cadence before building, so
# the next repeat can't arrive mid-build and waste it.
comptime _SETTLE_MARGIN_MS: Int = 40

# Hard caps on the inputs we'll feed to the TextMate tokenizer for the
# diff side panels in one go. A file above either bound is tokenized in
# windows around its hunks instead, and a window above them is left
# with gutter color only — a 200 KB minified JS file
# can take several seconds to tokenize with the JavaScript grammar
# (every regex walks every char of every long line), and that stalls
# the UI thread because tokenization is synchronous. The user can
# still navigate the diff and double-click to open the file in the
# editor where the highlighter runs incrementally.
comptime _HL_SIZE_CAP:    Int = 64 * 1024
comptime _HL_LONG_LINE:   Int = 2000
# Lines of leading context tokenized above each hunk of a file too big
# to tokenize whole (see ``_emit_panel_highlights``) — enough to open
# the enclosing block comment / template literal / docstring in the
# common case, cheap enough to do per hunk.
comptime _HL_WINDOW_CONTEXT: Int = 60

# Right-pane line kinds — drives the gutter glyph + coloring strategy
# in ``_paint_panel_body``. ``CTX`` / ``ADD`` / ``REM`` lines have had
# the unified-diff prefix byte stripped; the prefix character lives in
# the gutter column instead.
comptime _LINE_BLANK:     Int = 0
comptime _LINE_FILEHDR:   Int = 1
comptime _LINE_INFO:      Int = 2
comptime _LINE_CONTEXT:       Int = 3
comptime _LINE_ADD:       Int = 4
comptime _LINE_REM:       Int = 5
comptime _LINE_NONEWLINE: Int = 6
comptime _LINE_SEPARATOR: Int = 7
# A line whose only change is its whitespace (re-indented): one row for the
# ``-`` / ``+`` pair, showing the new text. ``diff_line`` is the ``+`` line,
# ``pair_line`` the ``-`` line; staging or discarding it takes both.
comptime _LINE_REINDENT:  Int = 8


# An untracked file's diff is the whole file as additions, and nothing in
# git bounds it: selecting a 200 MB log or database dump read all of it
# into a string, a diff, split lines and per-line lists — over a gigabyte,
# on the UI thread. Past this size the panel names the size instead.
comptime _UNTRACKED_DIFF_MAX_BYTES = 4 * 1024 * 1024


def _untracked_size_over_limit(root: String, rel_path: String) -> Int:
    """The size of ``rel_path`` when it is over
    ``_UNTRACKED_DIFF_MAX_BYTES``, else 0."""
    var info = stat_file(join_path(root, rel_path))
    if info.ok and Int(info.size) > _UNTRACKED_DIFF_MAX_BYTES:
        return Int(info.size)
    return 0


@fieldwise_init
struct FileEntry(ImplicitlyCopyable, Movable):
    """One row of the Files panel. ``staged`` and ``worktree`` carry the
    porcelain X/Y status bytes (``' '`` for "no change in this column").
    ``staged_diff`` / ``unstaged_diff`` are this file's ``git diff
    --cached`` and ``git diff`` — empty when it has no change in that
    column, and empty until the row is first selected
    (``diffs_loaded``; see ``LocalChanges._ensure_file_diffs``).
    ``orig_path`` is a staged rename's source."""
    var path: String
    var staged: UInt8
    var worktree: UInt8
    var orig_path: String
    var staged_diff: String
    var unstaged_diff: String
    var diffs_loaded: Bool

    def is_untracked(self) -> Bool:
        """Porcelain ``??`` — a file git doesn't track yet."""
        return self.staged == 0x3F and self.worktree == 0x3F


@fieldwise_init
struct FileRow(ImplicitlyCopyable, Movable):
    """One *display* row of the Files panel — the tree-shaped view over
    the flat ``files`` list. A directory row (``file_index == -1``) is
    pure structure: it paints its component name at ``indent`` depth and
    can't be selected. A file row carries the index of its ``FileEntry``
    and shows just the basename, indented one level deeper than its
    parent directory. ``files`` stays the model everywhere (selection,
    staging, diffs are all file-index based); this list exists only for
    painting, scrolling, and mouse hit-testing."""
    var file_index: Int
    var indent: Int
    var label: String


def _path_components(path: String) -> List[String]:
    """Split a repo-relative path on ``/``. Empty components (doubled
    or trailing slashes — git doesn't emit them, but be safe) drop out."""
    var out = List[String]()
    var bytes = path.as_bytes()
    var s = 0
    for offset in range(len(bytes)):
        if bytes[offset] == 0x2F:
            if offset > s:
                out.append(String(StringSpan(unsafe_from_utf8=bytes[s:offset])))
            s = offset + 1
    if s < len(bytes):
        out.append(String(StringSpan(unsafe_from_utf8=bytes[s:len(bytes)])))
    return out^


def _tree_order_less(a: List[String], b: List[String]) -> Bool:
    """``True`` iff path ``a`` (as components) sorts before ``b`` in
    tree-display order: compare component-by-component, and at the first
    level they differ put directories before files, then order
    case-insensitively — the same convention ``sort_directory_listing``
    gives the project file tree, so the two views agree. A component is
    "a directory" at level ``i`` when the path continues past it.
    Case-insensitively-equal names fall through to "not less", which
    keeps the sort stable (git's own path order breaks the
    tie)."""
    var depth = 0
    while depth < len(a) and depth < len(b):
        var a_dir = (depth < len(a) - 1)
        var b_dir = (depth < len(b) - 1)
        if a[depth] == b[depth]:
            if a_dir != b_dir:
                # Same name as both a directory and a file (can't
                # coexist in a worktree, but renames can surface it):
                # directory first, like everywhere else.
                return a_dir
            depth += 1
            continue
        if a_dir != b_dir:
            return a_dir
        if ci_less(a[depth], b[depth]):
            return True
        if ci_less(b[depth], a[depth]):
            return False
        return False
    return len(a) < len(b)


def _sort_statuses_tree_order(mut statuses: List[GitFileStatus]):
    """Reorder status rows in place into tree-display order (see
    ``_tree_order_less``). The Files panel's flat ``files`` list is built
    in this order so Up/Down over file indices walks the painted tree
    top-to-bottom without any row↔file remapping. Stable, so git's own
    path order breaks ties."""
    var components = List[List[String]]()
    for ref status in statuses:
        components.append(_path_components(status.path))
    permute(statuses, stable_order(components, _tree_order_less))


@fieldwise_init
struct PanelLink(ImplicitlyCopyable, Movable):
    """One clickable ``http(s)://`` span found in a right-panel info row —
    in practice a URL in a commit message or a branch-log subject.

    ``row`` indexes ``RightPanel.lines``; ``cell_start`` / ``cell_end``
    (exclusive) are codepoint-cell offsets from the start of that line,
    matching how ``Canvas.put_text`` advances columns — so both the paint
    (underline) and the click hit-test convert to screen X the same way,
    by adding the panel's body origin and subtracting the horizontal
    scroll."""
    var row: Int
    var cell_start: Int
    var cell_end: Int
    var url: String


struct RightPanel(Movable):
    """One scrollable subpane on the right side. ``diff_line`` parallels
    ``lines``: the index into the source per-file diff text for body
    rows that can be staged / unstaged, and ``-1`` for synthetic lines
    (placeholder messages, file-name banners, blank separators) that
    aren't part of any patch.

    ``kind`` parallels ``lines`` and tags each row's render style — see
    the ``_LINE_*`` constants above. ``highlights`` is a syntax-color
    overlay produced from the per-file diff body content; ``row``
    indexes into ``lines`` directly.

    ``file_path`` / ``file_line`` parallel ``lines``. For a body row
    they are the project-relative path and the 1-based line it maps to in
    the *after* file; a file banner points at the file's first change
    (line 1 for a collapsed diff). A commit's file-summary row (an info
    row with a path) instead holds, in ``file_line``, the panel row where
    that file's diff starts. Empty path / zero for every other row.
    Read by the double-click handler (``jump_target``) and the summary-row
    click.

    ``links`` is a flat list (not parallel to ``lines`` — a row can hold
    several links, most hold none) of URL spans found in the panel's info
    rows; ``PanelLink.row`` indexes back into ``lines``."""
    var lines: List[String]
    var diff_line: List[Int]
    # The ``-`` half of a ``_LINE_REINDENT`` row's pair (its ``diff_line``
    # is the ``+`` half); -1 on every other row.
    var pair_line: List[Int]
    var kind: List[Int]
    var file_path: List[String]
    var file_line: List[Int]
    var highlights: List[Highlight]
    # ``index_highlights``: ``highlights`` ordered by row, and where each
    # row's run starts in it (one entry per line plus an end sentinel),
    # so a paint reads just its visible rows' highlights.
    var highlight_row_start: List[Int]
    var highlight_indexed_count: Int
    var links: List[PanelLink]
    var scroll: Int
    var cursor: Int

    def index_highlights(mut self):
        """Order ``highlights`` by row (keeping each row's own order,
        since a later span paints over an earlier one) and record where
        each row's run starts. A no-op while nothing was added since the
        last call."""
        var length = len(self.lines)
        if self.highlight_indexed_count == len(self.highlights) \
                and len(self.highlight_row_start) == length + 1:
            return
        var starts = List[Int](length=length + 1, fill=0)
        for highlight_index in range(len(self.highlights)):
            var r = self.highlights[highlight_index].row
            if 0 <= r and r < length:
                starts[r + 1] += 1
        for r in range(length):
            starts[r + 1] += starts[r]
        var kept = starts[length]
        var ordered = List[Highlight](
            length=kept, fill=Highlight(0, 0, 0, Attr(SYN_IDENT, EDITOR_BG)),
        )
        var next = starts.copy()
        for highlight_index in range(len(self.highlights)):
            var r = self.highlights[highlight_index].row
            if 0 <= r and r < length:
                ordered[next[r]] = self.highlights[highlight_index]
                next[r] += 1
        self.highlights = ordered^
        self.highlight_row_start = starts^
        self.highlight_indexed_count = kept

    def jump_target(self, li: Int) -> Tuple[String, Int]:
        """The ``(path, line)`` row ``li`` maps to, or ``("", 0)`` —
        which ``_try_submit_jump`` ignores — when it maps to none."""
        if 0 <= li and li < len(self.file_line) and li < len(self.file_path):
            return (self.file_path[li], self.file_line[li])
        return (String(""), 0)

    def __init__(out self):
        self.lines = List[String]()
        self.diff_line = List[Int]()
        self.pair_line = List[Int]()
        self.kind = List[Int]()
        self.file_path = List[String]()
        self.file_line = List[Int]()
        self.highlights = List[Highlight]()
        self.highlight_row_start = List[Int]()
        self.highlight_indexed_count = -1
        self.links = List[PanelLink]()
        self.scroll = 0
        self.cursor = 0

    def reset(mut self):
        self = Self()

    def link_at(self, row: Int, cell: Int) -> String:
        """URL of the link covering cell column ``cell`` of ``row``, or an
        empty string when the position isn't on a link."""
        for ref link in self.links:
            if link.row == row and cell >= link.cell_start and cell < link.cell_end:
                return link.url
        return String("")


def _line_starts_with_at_at(line: String) -> Bool:
    var bytes = line.as_bytes()
    return len(bytes) >= 2 and Int(bytes[0]) == 0x40 and Int(bytes[1]) == 0x40


def _convert_to_context(line: String) -> String:
    """Swap the leading ``+`` / ``-`` prefix for a single space, leaving
    the rest of the line untouched. Used by ``build_minimal_patch`` to
    demote unselected ± lines to context so they stay in the target
    file when the patch is applied."""
    var length = len(line.as_bytes())
    if length == 0:
        return line
    return String(" ") + byte_slice(line, 1, length)


def _append_line(mut buffer: List[UInt8], line: String):
    buffer.extend(line.as_bytes())
    buffer.append(0x0A)


def build_minimal_patch(
    file_diff: String, target_line_index: Int, reverse: Bool,
    partner_line_index: Int = -1,
) -> String:
    """Construct a single-line stage/unstage patch.

    ``partner_line_index`` (when not -1) is kept as a change too: the other
    half of a re-indented line's adjacent ``-`` / ``+`` pair
    (``_LINE_REINDENT``), which only makes sense staged together.

    Walks the per-file diff to find the hunk containing
    ``target_line_index`` (which must be a ``+`` or ``-`` body line), then
    emits a patch that:

    * keeps the file header (``diff --git`` / ``index`` / ``---`` /
      ``+++``);
    * keeps the hunk's ``@@`` header (``git apply --recount`` ignores
      the line counts but uses the start positions to locate the
      change);
    * keeps the target line as ``+`` / ``-``;
    * for ``reverse=False`` (forward staging from the unstaged
      section): drops other ``+`` lines and converts other ``-`` lines
      to context, so the LEFT side still matches the index;
    * for ``reverse=True`` (reverse-applied unstaging from the staged
      section): drops other ``-`` lines and converts other ``+`` lines
      to context, so the RIGHT side still matches the index;
    * keeps ``\\ No newline at end of file`` markers and context lines
      verbatim.

    Returns an empty string when the target line isn't a ``+``/``-``
    body line, or when no hunk contains it (the caller treats empty as
    "do nothing").
    """
    var lines = split_lines_no_trailing(file_diff)
    if target_line_index < 0 or target_line_index >= len(lines):
        return String("")
    var target_line = lines[target_line_index]
    var target_line_bytes = target_line.as_bytes()
    if len(target_line_bytes) == 0:
        return String("")
    var c0 = Int(target_line_bytes[0])
    if c0 != 0x2B and c0 != 0x2D:
        return String("")
    var header_end = -1
    var line_index = 0
    while line_index < len(lines):
        if _line_starts_with_at_at(lines[line_index]):
            header_end = line_index
            break
        line_index += 1
    if header_end < 0:
        return String("")
    var hunk_start = -1
    var hunk_end = -1
    var hunk_line = header_end
    while hunk_line < len(lines):
        if _line_starts_with_at_at(lines[hunk_line]):
            var next_hunk = hunk_line + 1
            while next_hunk < len(lines):
                if _line_starts_with_at_at(lines[next_hunk]):
                    break
                var line_bytes = lines[next_hunk].as_bytes()
                if len(line_bytes) == 0:
                    next_hunk += 1
                    continue
                var first_byte = Int(line_bytes[0])
                if first_byte != 0x20 and first_byte != 0x2B and first_byte != 0x2D and first_byte != 0x5C:
                    break
                next_hunk += 1
            if hunk_line <= target_line_index and target_line_index < next_hunk:
                hunk_start = hunk_line
                hunk_end = next_hunk
                break
            hunk_line = next_hunk
        else:
            hunk_line += 1
    if hunk_start < 0:
        return String("")
    # The kept body lines, and whether each ends without a newline (a
    # `\ No newline` marker followed it).
    var body = List[String]()
    var no_newline = List[Bool]()
    var dropped = False
    for current_line_index in range(hunk_start + 1, hunk_end):
        var kept_line = lines[current_line_index]
        var key_bytes = kept_line.as_bytes()
        if len(key_bytes) > 0 and Int(key_bytes[0]) == 0x5C:
            # the marker belongs to the line before it, kept or not
            if not dropped and len(body) > 0:
                no_newline[len(body) - 1] = True
            continue
        dropped = False
        var first_byte = Int(key_bytes[0]) if len(key_bytes) > 0 else 0x20
        if current_line_index != target_line_index and current_line_index != partner_line_index \
                and (first_byte == 0x2B or first_byte == 0x2D):
            if (first_byte == 0x2B) == reverse:
                kept_line = _convert_to_context(kept_line)
            else:
                dropped = True
                continue
        body.append(kept_line)
        no_newline.append(False)
    # Only the last line of a side can end without a newline. A line that
    # did can stop being last once other lines are dropped or turned into
    # context: `-b\` `+B\` staging `+B` turns `b\` into context ahead of
    # `+B`, which git applied as the one line `bB`.
    var last_old = -1
    var last_new = -1
    for body_index in range(len(body)):
        var body_bytes = body[body_index].as_bytes()
        var first_byte = Int(body_bytes[0]) if len(body_bytes) > 0 else 0x20
        if first_byte != 0x2B:
            last_old = body_index
        if first_byte != 0x2D:
            last_new = body_index
    var out = List[UInt8]()
    for current_line_index in range(header_end):
        _append_line(out, lines[current_line_index])
    _append_line(out, lines[hunk_start])
    var marker = String("\\ No newline at end of file")
    var tail = List[String]()
    for body_index in range(len(body)):
        var body_line = body[body_index]
        var key_bytes = body_line.as_bytes()
        var first_byte = Int(key_bytes[0]) if len(key_bytes) > 0 else 0x20
        var ends_old = no_newline[body_index] and body_index == last_old and first_byte != 0x2B
        var ends_new = no_newline[body_index] and body_index == last_new and first_byte != 0x2D
        if first_byte == 0x2B or first_byte == 0x2D or ends_old == ends_new:
            _append_line(out, body_line)
            if ends_old or ends_new:
                _append_line(out, marker)
            continue
        # context that ends one side only: removed and added back, with
        # the marker on the side it ends
        var text = byte_slice(body_line, 1, len(key_bytes)) if len(key_bytes) > 0 else String("")
        _append_line(out, String("-") + text)
        if ends_old:
            _append_line(out, marker)
            _append_line(out, String("+") + text)
        else:
            # what follows on the old side are removed lines: the added
            # copy goes after them, last on the new side
            tail.append(String("+") + text)
            tail.append(marker)
    for ref tail_item in tail:
        _append_line(out, tail_item)
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def _last_nonempty_line(text: String) -> String:
    """Return the *last* non-empty line of ``text``, trimmed of trailing
    whitespace. Git's structured ops (``commit`` / ``push`` / ``pull`` /
    ``checkout``) write their headline result on the last meaningful
    line — ``[main abc1234] subject``, ``abc1234..def5678 main -> main``,
    ``Already up to date.`` — so the bottom line is the most useful
    one-row summary. Falls back to the empty string when ``text`` is
    all blank."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    # Trim trailing whitespace (newlines, CR, spaces, tabs).
    while end > 0 and (bytes[end - 1] == 0x0A or bytes[end - 1] == 0x0D
            or bytes[end - 1] == 0x20 or bytes[end - 1] == 0x09):
        end -= 1
    if end == 0:
        return String("")
    # Walk back to the start of this line.
    var start = end
    while start > 0 and bytes[start - 1] != 0x0A and bytes[start - 1] != 0x0D:
        start -= 1
    # Strip leading whitespace inside the line so the message reads
    # cleanly when git indents progress dots (``  remote: ...``).
    while start < end and (bytes[start] == 0x20 or bytes[start] == 0x09):
        start += 1
    if start >= end:
        return String("")
    return String(StringSpan(unsafe_from_utf8=bytes[start:end]))


def _byte_to_string(b: UInt8) -> String:
    """Wrap a single byte as a one-char ``String``. Used for rendering
    porcelain status codes (always ASCII) one column at a time so the
    X column and Y column can take different colors."""
    return chr(Int(b))


def _first_char_len(bytes: Span[UInt8, _]) -> Int:
    """Byte length of the first UTF-8 codepoint in ``bytes`` (0 when empty),
    capped to the bytes actually present."""
    if len(bytes) == 0:
        return 0
    var c = Int(bytes[0])
    var n = 1
    if c >= 0xF0:    n = 4
    elif c >= 0xE0:  n = 3
    elif c >= 0xC0:  n = 2
    return min(n, len(bytes))


def _take_first_char(text: String) -> String:
    """Return the first UTF-8 codepoint of ``text`` as its own ``String``,
    or empty when ``text`` is empty. Used by ``_author_abbrev`` so a
    multi-byte initial (``Ö``, ``É``, …) survives the abbreviation."""
    var bytes = text.as_bytes()
    return String(StringSpan(unsafe_from_utf8=bytes[:_first_char_len(bytes)]))


def _take_after_first_char(text: String) -> String:
    """Counterpart of ``_take_first_char``: everything *after* the first
    codepoint. Lets us pull the second char out of a single-word author
    name (``Madonna`` → ``Ma``) without re-walking the string."""
    var bytes = text.as_bytes()
    return String(StringSpan(unsafe_from_utf8=bytes[_first_char_len(bytes):len(bytes)]))


def _ascii_capitalize(text: String) -> String:
    """Uppercase the leading ASCII letter of ``text`` and return the result.
    Non-ASCII chars are passed through unchanged — fine for the
    abbreviation pass, since author initials that are already uppercase
    in the source name (which is the common case) need no change."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return text
    var out = List[UInt8]()
    var first = bytes[0]
    if first >= 0x61 and first <= 0x7A:
        first = first - 32
    out.append(first)
    for offset in range(1, len(bytes)):
        out.append(bytes[offset])
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def _author_abbrev(author: String) -> String:
    """Two-character abbreviation: ``Anders Hovmöller`` → ``AH``,
    ``Madonna`` → ``MA``. Empty author yields two spaces so the column
    stays aligned. Only the first letter of the first/last whitespace-
    separated word is consulted; middle names / patronymics are
    ignored, mirroring the way GitHub renders short author tags."""
    var bytes = author.as_bytes()
    var length = len(bytes)
    var words = List[String]()
    var offset = 0
    while offset < length:
        while offset < length and (bytes[offset] == 0x20 or bytes[offset] == 0x09):
            offset += 1
        var s = offset
        while offset < length and not (bytes[offset] == 0x20 or bytes[offset] == 0x09):
            offset += 1
        if s < offset:
            words.append(String(StringSpan(unsafe_from_utf8=bytes[s:offset])))
    if len(words) == 0:
        return String("  ")
    var first: String
    var second: String
    if len(words) == 1:
        first = _take_first_char(words[0])
        var rest = _take_after_first_char(words[0])
        second = _take_first_char(rest)
        if len(second.as_bytes()) == 0:
            second = String(" ")
    else:
        first = _take_first_char(words[0])
        second = _take_first_char(words[len(words) - 1])
    return _ascii_capitalize(first) + _ascii_capitalize(second)


def _author_color(author: String) -> UInt8:
    """Stable palette index for ``author`` — same name always maps to the
    same color, so a committer's rows are visually grouped down the log.

    The ten candidates are all named ANSI-16 constants (so a theme remaps
    them with the rest of the chrome) and all read with high contrast against
    the default blue editor background — blues are deliberately excluded. The
    set is wider than the two-letter abbreviation can be distinct, so two
    authors who share initials (``AH``) still get told apart by color.

    FNV-1a over the raw bytes (the full name, not the abbreviation, so
    distinct people don't collide on shared initials), folded into the
    palette. UInt32 arithmetic wraps on overflow, which is what FNV relies on.
    """
    var palette = [
        LIGHT_CYAN, LIGHT_GREEN, LIGHT_YELLOW, LIGHT_MAGENTA, LIGHT_RED,
        CYAN, GREEN, YELLOW, MAGENTA, WHITE,
    ]
    return palette[Int(fnv32(author) % UInt32(len(palette)))]


def _clamp(v: Int, hi: Int) -> Int:
    """Clamp a scroll offset into ``[0, hi]``."""
    if v < 0: return 0
    return hi if v > hi else v


def _scroll_panel(mut panel: RightPanel, delta: Int, h_in: Int):
    """Free-function scroller: avoids Mojo's mut-self / mut-self.field
    aliasing rejection. Caller passes the focused panel's body height."""
    var length = len(panel.lines)
    var h = h_in
    if h < 1: h = 1
    var max_scroll = length - h
    if max_scroll < 0: max_scroll = 0
    var s = panel.scroll + delta
    if s < 0: s = 0
    if s > max_scroll: s = max_scroll
    panel.scroll = s
    if panel.cursor < panel.scroll:
        panel.cursor = panel.scroll
    var bottom = panel.scroll + h - 1
    if bottom >= length: bottom = length - 1
    if panel.cursor > bottom and bottom >= 0:
        panel.cursor = bottom


def _move_panel_cursor(mut panel: RightPanel, delta: Int, h_in: Int):
    var length = len(panel.lines)
    if length == 0:
        return
    var c = panel.cursor + delta
    if c < 0: c = 0
    if c >= length: c = length - 1
    panel.cursor = c
    panel.scroll = scroll_to_reveal(panel.scroll, panel.cursor, max(h_in, 1))


def _seek_panel_to_stageable(mut panel: RightPanel, file_line: Int, height: Int):
    """Park the cursor on the first stageable row at or after
    ``file_line`` (1-based, in the panel's *after* file), falling back
    to the last stageable row when the anchor is past all of them.

    This is what keeps line-by-line staging going: the panel is rebuilt
    from a fresh diff after every apply, and landing the cursor back at
    row 0 meant scrolling down to the next change by hand each time.
    Anchoring on the file line rather than the display row survives the
    hunk shrinking (or vanishing) under the line that was just staged.
    """
    var first_ge = -1
    var last_any = -1
    for line_index in range(len(panel.lines)):
        if panel.diff_line[line_index] < 0:
            continue
        if line_index >= len(panel.kind) or line_index >= len(panel.file_line):
            continue
        var k = panel.kind[line_index]
        if k != _LINE_ADD and k != _LINE_REM and k != _LINE_REINDENT:
            continue
        last_any = line_index
        if first_ge < 0 and panel.file_line[line_index] >= file_line:
            first_ge = line_index
    var target = first_ge if first_ge >= 0 else last_any
    if target < 0:
        return
    panel.cursor = 0
    panel.scroll = 0
    _move_panel_cursor(panel, target, height)


def _strip_first_byte_to_string(text: String) -> String:
    """Drop the leading byte of ``text`` (the ``+`` / ``-`` / `` `` diff
    prefix). Returns an empty ``String`` when ``text`` is shorter than one
    byte. The diff prefix is always ASCII so byte-strip is codepoint-
    safe."""
    return byte_slice(text, 1, len(text.as_bytes()))


def _build_filename_banner(path: String, width: Int) -> String:
    """Make a ``-- path -----------`` banner sized to ``width``.

    Always emits at least eight trailing dashes so the banner reads as
    a divider even when the panel is narrow enough that the path alone
    would fill the row. Width includes the leading two dashes + space
    + path + space; ``width`` is just a hint to extend the trailing
    dashes."""
    var prefix = String("-- ") + path + String(" ")
    var have = len(prefix.as_bytes())
    var pad = width - have
    if pad < 8:
        pad = 8
    var dashes = List[UInt8]()
    for _ in range(pad):
        dashes.append(0x2D)
    return prefix + String(StringSpan(unsafe_from_utf8=Span(dashes)))


def _is_skip_diff_header(line: String) -> Bool:
    """``True`` when ``line`` is one of the unified-diff machine headers
    we hide from the human-facing rendering: ``diff --git``, ``index ``,
    ``--- ``, ``+++ ``, ``@@ ...``, plus the lesser-seen rename / mode
    metadata lines that git emits between ``diff --git`` and ``index``.
    Body content (``+``, ``-``, ``\\``, `` `` prefixes) is preserved."""
    var bytes = line.as_bytes()
    if len(bytes) == 0:
        return False
    var c0 = Int(bytes[0])
    # ``@@``-prefixed hunk header.
    if c0 == 0x40 and len(bytes) >= 2 and Int(bytes[1]) == 0x40:
        return True
    if starts_with(line, String("diff --git ")):
        return True
    if starts_with(line, String("index ")):
        return True
    if starts_with(line, String("--- ")):
        return True
    if starts_with(line, String("+++ ")):
        return True
    if starts_with(line, String("new file mode ")):
        return True
    if starts_with(line, String("deleted file mode ")):
        return True
    if starts_with(line, String("old mode ")):
        return True
    if starts_with(line, String("new mode ")):
        return True
    if starts_with(line, String("similarity index ")):
        return True
    if starts_with(line, String("dissimilarity index ")):
        return True
    if starts_with(line, String("rename from ")):
        return True
    if starts_with(line, String("rename to ")):
        return True
    if starts_with(line, String("copy from ")):
        return True
    if starts_with(line, String("copy to ")):
        return True
    return False


def _emit_filename_banner(
    mut panel: RightPanel, path: String, width: Int,
):
    _emit_row(
        panel, _build_filename_banner(path, width), _LINE_FILEHDR, -1,
        String(""), 0,
    )


def _emit_blank(mut panel: RightPanel):
    _emit_row(panel, String(""), _LINE_BLANK, -1, String(""), 0)


def _emit_separator(mut panel: RightPanel):
    """A horizontal rule between two hunks of the same file. The text is
    empty — ``_paint_panel_body`` draws the rule across the panel width at
    paint time so it tracks the current panel size."""
    _emit_row(panel, String(""), _LINE_SEPARATOR, -1, String(""), 0)


def _emit_info(mut panel: RightPanel, var text: String):
    """Append a free-form info row. Info rows are the human-facing text of
    a commit (author / date / message) or a branch log line, so they're
    scanned for ``http(s)://`` URLs here — the paint underlines them and a
    click opens them in the browser. Diff body rows deliberately aren't
    scanned: a URL inside changed *code* is a diff line to stage, not a
    link to follow."""
    var hits = extract_url_links(text)
    var row = len(panel.lines)
    for ref hit in hits:
        panel.links.append(PanelLink(
            row, hit.cell_start, hit.cell_end, hit.path,
        ))
    _emit_row(panel, text^, _LINE_INFO, -1, String(""), 0)


def _emit_row(
    mut panel: RightPanel,
    var text: String, kind: Int, diff_index: Int,
    path: String, line: Int,
):
    panel.lines.append(text^)
    panel.kind.append(kind)
    panel.diff_line.append(diff_index)
    panel.pair_line.append(-1)
    panel.file_path.append(path)
    panel.file_line.append(line)


def _underline_row_links(
    mut canvas: Canvas, painter: Painter, panel: RightPanel,
    row: Int, y: Int, body_x: Int, x_max: Int, attr: Attr,
):
    """Stamp ``attr`` over every URL span of ``row``, which is painted at
    screen row ``y`` starting at column ``body_x`` (exclusive right edge
    ``x_max``). Attr-only writes, so the glyphs the row already painted
    stay put and only their color + underline change."""
    for ref link in panel.links:
        if link.row != row:
            continue
        var x0 = body_x + link.cell_start
        var x1 = body_x + link.cell_end
        if x0 < body_x:
            x0 = body_x
        if x1 > x_max:
            x1 = x_max
        for x in range(x0, x1):
            painter.set_attr(canvas, x, y, attr)


def _scan_unsigned(bytes: Span[UInt8, _], mut offset: Int) -> Int:
    """Read the decimal digits at ``bytes[offset:]``, advancing ``offset`` past
    them; ``-1`` when there are none."""
    var start = offset
    while offset < len(bytes) and is_ascii_digit(bytes[offset]):
        offset += 1
    return parse_uint_range(bytes, start, offset)


def _parse_hunk_starts(line: String, mut old_start: Int, mut new_start: Int):
    """Parse ``-a[,b] +c[,d]`` from a ``@@ -a,b +c,d @@`` hunk header.
    Sets ``old_start`` / ``new_start`` to 1-based line numbers, or -1
    when the corresponding side is malformed. Both numbers come from
    the same header so we parse them together rather than running two
    passes over the same bytes."""
    old_start = -1
    new_start = -1
    var bytes = line.as_bytes()
    var length = len(bytes)
    if length < 4 or Int(bytes[0]) != 0x40 or Int(bytes[1]) != 0x40:
        return
    var offset = 2
    while offset < length and Int(bytes[offset]) == 0x20:
        offset += 1
    # ``-a[,b]``
    if offset < length and Int(bytes[offset]) == 0x2D:
        offset += 1
        old_start = _scan_unsigned(bytes, offset)
        # Skip the ``,b`` portion if present.
        while offset < length and Int(bytes[offset]) != 0x20 and Int(bytes[offset]) != 0x09:
            offset += 1
    while offset < length and (Int(bytes[offset]) == 0x20 or Int(bytes[offset]) == 0x09):
        offset += 1
    # ``+c[,d]``
    if offset < length and Int(bytes[offset]) == 0x2B:
        offset += 1
        new_start = _scan_unsigned(bytes, offset)


def _first_change_line(diff_text: String) -> Int:
    """1-based line in the *after* file of the first added or removed
    line in ``diff_text`` — where a double-click on a file *name* (the
    panel banner or a Files-pane row) should land the cursor, mirroring
    the per-row jump that ``_populate_diff_panel`` computes for body
    rows. Returns 0 when there's no usable change position (binary diff,
    empty diff, or a change with no corresponding new-file line), which
    the caller treats as "open at the top"."""
    var src_lines = split_lines_no_trailing(diff_text)
    var new_line: Int = -1
    var old_line: Int = -1
    for ref source_line in src_lines:
        var bytes = source_line.as_bytes()
        if len(bytes) >= 2 and Int(bytes[0]) == 0x40 and Int(bytes[1]) == 0x40:
            _parse_hunk_starts(source_line, old_line, new_line)
            continue
        # Headers precede the first hunk; inside one, ``--- x`` is a
        # removed ``-- x`` (see ``_populate_diff_panel``).
        if new_line < 0 and _is_skip_diff_header(source_line):
            continue
        if len(bytes) == 0:
            if new_line > 0:
                new_line += 1
            if old_line > 0:
                old_line += 1
            continue
        var c0 = Int(bytes[0])
        if c0 == 0x2B or c0 == 0x2D:    # first ``+``/``-`` line
            return new_line if new_line > 0 else 0
        if c0 == 0x20:
            if new_line > 0:
                new_line += 1
            if old_line > 0:
                old_line += 1
    return 0


def _emit_panel_highlights(
    mut panel: RightPanel,
    side_text: String,
    file_path: String,
    display_to_side_row: List[Int],
    row_offset: Int,
    mut registry: GrammarRegistry,
):
    """Tokenize ``side_text`` (the full file content for one side of
    the diff — before or after) and copy each emitted highlight to
    every display row in ``display_to_side_row`` that maps to it.
    ``display_to_side_row`` is indexed from the diff's first row (its
    banner), which sits ``row_offset`` rows into the panel.

    A file within ``_HL_SIZE_CAP`` with no line over ``_HL_LONG_LINE``
    is tokenized whole, so multi-line scopes that begin or end outside
    the visible hunks resolve exactly. Same call path as
    ``Editor.flush_highlights``: the process-wide ``GrammarRegistry``
    caches the loaded grammar across panels.

    Anything bigger is tokenized in **windows**: each run of displayed
    rows, plus ``_HL_WINDOW_CONTEXT`` lines above it for the grammar to
    pick up its scope, as an independent slice. Tokenizing the whole
    file would stall the UI thread (the JavaScript / TypeScript grammars
    walk every regex across every char), and skipping highlighting
    outright left most real-world JS without any — a 70 KB module is
    ordinary. The price is that a scope opened more than
    ``_HL_WINDOW_CONTEXT`` lines above a hunk isn't seen. Each window
    stays within ``_HL_SIZE_CAP``; over-long lines (minified code) are
    left uncolored."""
    if len(side_text.as_bytes()) == 0:
        return
    var side_lines = split_lines_no_trailing(side_text)
    if len(side_lines) == 0:
        return
    # Inverse map: for each side row, the list of display rows that
    # render that line. Keeps the emit loop O(hits) rather than
    # O(display × hits).
    var inverse = List[List[Int]]()
    for _ in range(len(side_lines)):
        inverse.append(List[Int]())
    for d in range(len(display_to_side_row)):
        var r = display_to_side_row[d]
        if 0 <= r and r < len(side_lines):
            inverse[r].append(d)
    var whole = len(side_text.as_bytes()) <= _HL_SIZE_CAP
    if whole:
        for li in range(len(side_lines)):
            if len(side_lines[li].as_bytes()) > _HL_LONG_LINE:
                whole = False
                break
    var ext = extension_of(file_path)
    if whole:
        _emit_window_highlights(
            panel, side_lines, 0, 0, len(side_lines), inverse, row_offset, ext,
            registry,
        )
        return
    # Displayed side rows, ascending, grouped into runs. Two runs closer
    # than the context margin share one, so a dense diff doesn't
    # re-tokenize the same lines once per hunk.
    var r = 0
    var length = len(side_lines)
    while r < length:
        if len(inverse[r]) == 0:
            r += 1
            continue
        var hi = r
        var look_row = r + 1
        while look_row < length and look_row <= hi + _HL_WINDOW_CONTEXT:
            if len(inverse[look_row]) > 0:
                hi = look_row
            look_row += 1
        # Cut the run into pieces of at most half the byte budget (a new
        # file's diff is one run over the whole file), then spend what's
        # left of the budget on context above each piece. Long-lined
        # files (i18n tables) get less context rather than none.
        var start = r
        while start <= hi:
            var end = start
            var cost = 0
            while end <= hi:
                var c = _hl_line_cost(side_lines[end])
                if end > start and cost + c > _HL_SIZE_CAP // 2:
                    break
                cost += c
                end += 1
            var begin = start
            while begin > 0 and start - begin < _HL_WINDOW_CONTEXT:
                var c = _hl_line_cost(side_lines[begin - 1])
                if cost + c > _HL_SIZE_CAP:
                    break
                cost += c
                begin -= 1
            _emit_window_highlights(
                panel, side_lines, begin, start, end, inverse, row_offset, ext,
                registry,
            )
            start = end
        r = hi + 1


def _hl_line_cost(line: String) -> Int:
    """Bytes a line contributes to a tokenizer window — nothing for an
    over-long line, which ``_emit_window_highlights`` blanks."""
    var line_length = len(line.as_bytes())
    return 1 if line_length > _HL_LONG_LINE else line_length + 1


def _emit_window_highlights(
    mut panel: RightPanel,
    side_lines: List[String],
    begin: Int, first: Int, end: Int,
    inverse: List[List[Int]],
    row_offset: Int,
    ext: String,
    mut registry: GrammarRegistry,
):
    """Tokenize ``side_lines[begin:end]`` on its own and emit the
    highlights for the rows in ``[first, end)`` that ``inverse`` says are
    displayed. ``[begin, first)`` is context only: tokenized so scopes
    opened there carry over, but those rows belong to the previous
    window (if any) and aren't emitted twice.

    A line longer than ``_HL_LONG_LINE`` is tokenized as empty and left
    uncolored rather than disqualifying the window: one long string
    table entry (an i18n file) shouldn't cost every line around it its
    color."""
    var lines = List[String]()
    for side_line_index in range(begin, end):
        if len(side_lines[side_line_index].as_bytes()) > _HL_LONG_LINE:
            lines.append(String(""))
        else:
            lines.append(side_lines[side_line_index])
    var cache = HighlightCache()
    var highlights = highlight_for_extension_cached(ext, lines, registry, cache)
    for highlight_index in range(len(highlights)):
        var highlight = highlights[highlight_index]
        var row = begin + highlight.row
        if highlight.row < 0 or row < first or row >= end \
                or len(side_lines[row].as_bytes()) > _HL_LONG_LINE:
            continue
        for ref panel_row in inverse[row]:
            panel.highlights.append(
                Highlight(
                    row_offset + panel_row,
                    highlight.col_start, highlight.col_end, highlight.attr,
                ),
            )


def _is_reindent_pair(rem: String, add: String) -> Bool:
    """``rem`` is a ``-`` diff line and ``add`` a ``+`` one whose texts
    differ only in whitespace."""
    var bytes = add.as_bytes()
    if len(bytes) == 0 or Int(bytes[0]) != 0x2B:
        return False
    return is_whitespace_change(
        _strip_first_byte_to_string(rem), _strip_first_byte_to_string(add),
    )


def _populate_diff_panel(
    mut panel: RightPanel,
    diff_text: String,
    file_path: String,
    before_text: String,
    after_text: String,
    banner_width: Int,
    mut registry: GrammarRegistry,
    sides_from_diff: Bool = False,
):
    """Transform a per-file unified diff into the human-facing layout
    the panel paints: a ``-- path ---`` banner, a blank, the body lines
    with their diff prefix moved to the gutter, then two trailing
    blanks so the next file (or the bottom of the panel) reads as
    separated.

    ``panel.diff_line[i]`` keeps each rendered body row pointed at its
    original line in ``diff_text`` so the staging path
    (``build_minimal_patch`` → ``git apply --cached``) keeps working
    against the unmodified diff text. Headers / banners / blanks get
    ``-1`` because they aren't part of any patch.

    Syntax-highlight strategy: each side of the diff is tokenized in
    full so multi-line scopes (block comments, triple-quoted strings)
    resolve correctly even when only part of the construct lives in
    the visible hunks. Highlights from the *after* file go onto ``+``
    and context rows; highlights from the *before* file go onto ``-``
    rows. Context rows take only the *after* side's highlights (the
    before side's only when there's no after text): the two sides can
    disagree about a context line's scope — an added ``\"\"\"`` turns
    the unchanged lines below it into string — and the after side is
    what the file is now. Either side can be empty (untracked file → no
    before; binary file or fetch failure → no after) — those rows just
    paint without a syntax overlay.

    ``sides_from_diff`` ignores ``before_text`` / ``after_text`` and
    instead tokenizes each side as just the lines the diff carries
    (context + added for after, context + removed for before). No blob
    fetch, and the cost scales with the diff rather than the files —
    what a commit touching dozens of big files needs. Scopes opened
    outside the hunks aren't seen."""
    var src_lines = split_lines_no_trailing(diff_text)
    # ``sides_from_diff``: each side's lines in diff order; the display
    # maps then index these instead of the full files.
    var after_syntax = List[String]()
    var before_syntax = List[String]()
    var banner_index = len(panel.lines)
    _emit_filename_banner(panel, file_path, banner_width)
    # Make the file-name banner double-clickable: point it at the first
    # change so the editor lands there rather than the top of the file.
    var first_change = _first_change_line(diff_text)
    if first_change > 0:
        panel.file_path[banner_index] = file_path
        panel.file_line[banner_index] = first_change
    _emit_blank(panel)
    # Per-display-row mapping into each side's full file. -1 means "no
    # corresponding line on this side" — banners, blanks, and the
    # opposite side's removed/added rows.
    var display_to_after_row = List[Int]()
    var display_to_before_row = List[Int]()
    display_to_after_row.append(-1)    # banner
    display_to_before_row.append(-1)
    display_to_after_row.append(-1)    # blank
    display_to_before_row.append(-1)
    # 1-based current line on each side; -1 = no hunk header seen yet.
    var new_line: Int = -1
    var old_line: Int = -1
    var seen_hunk = False
    # Context rows map to the before side only when there's no after
    # text to color them from — see the docstring.
    var context_uses_before = (
        len(after_text.as_bytes()) == 0 and not sides_from_diff
    )
    var skip_next = False
    for src_line_index in range(len(src_lines)):
        if skip_next:    # the ``+`` half of a re-indented row
            skip_next = False
            continue
        var source_line = src_lines[src_line_index]
        var bytes = source_line.as_bytes()
        # ``@@ -a,b +c,d @@`` resets both line counters.
        if len(bytes) >= 2 and Int(bytes[0]) == 0x40 and Int(bytes[1]) == 0x40:
            # Draw a rule between consecutive hunks; the first hunk in a
            # file already has the banner above it as a separator.
            if seen_hunk:
                _emit_separator(panel)
                display_to_after_row.append(-1)
                display_to_before_row.append(-1)
            seen_hunk = True
            _parse_hunk_starts(source_line, old_line, new_line)
            continue
        # Machine headers only appear before the first hunk. Past it, a
        # removed ``-- comment`` (SQL, Lua) reads as ``--- …`` and an added
        # ``++x`` as ``+++…``; skipping those would drop body rows and
        # throw every later row out of step with both files.
        if starts_with(source_line, String("diff --git ")):
            seen_hunk = False
        if not seen_hunk and _is_skip_diff_header(source_line):
            continue
        # ``jump_line`` for body rows: the 1-based line in the *after*
        # file the user lands on when they double-click this row. For
        # ``+`` and context this is the row's own new-file position;
        # for ``-`` it's the upcoming new-file position (the row that
        # took the deletion's place, or the next live line) so a
        # double-click on a removal still lands somewhere meaningful.
        # A bare blank inside a hunk is context (a lost leading space).
        var c0 = Int(bytes[0]) if len(bytes) > 0 else 0x20
        if c0 == 0x5C:    # ``\ No newline at end of file``
            _emit_row(
                panel, source_line, _LINE_NONEWLINE, src_line_index, String(""), 0,
            )
            display_to_after_row.append(-1)
            display_to_before_row.append(-1)
            continue
        if c0 == 0x2B:
            var jump = new_line if new_line > 0 else 0
            _emit_row(
                panel, _strip_first_byte_to_string(source_line),
                _LINE_ADD, src_line_index, file_path, jump,
            )
            if sides_from_diff:
                after_syntax.append(_strip_first_byte_to_string(source_line))
                display_to_after_row.append(len(after_syntax) - 1)
            else:
                display_to_after_row.append(
                    new_line - 1 if new_line > 0 else -1,
                )
            display_to_before_row.append(-1)
            if new_line > 0:
                new_line += 1
            continue
        # A ``-`` / ``+`` pair differing only in whitespace (what
        # ``realign_whitespace_changes`` lines up): one row, the new text.
        if c0 == 0x2D and src_line_index + 1 < len(src_lines) \
                and _is_reindent_pair(source_line, src_lines[src_line_index + 1]):
            var jump = new_line if new_line > 0 else 0
            var old_text = _strip_first_byte_to_string(source_line)
            var new_text = _strip_first_byte_to_string(src_lines[src_line_index + 1])
            _emit_row(
                panel, new_text.copy(), _LINE_REINDENT, src_line_index + 1, file_path, jump,
            )
            panel.pair_line[len(panel.pair_line) - 1] = src_line_index
            if sides_from_diff:
                before_syntax.append(old_text)
                after_syntax.append(new_text)
                display_to_after_row.append(len(after_syntax) - 1)
            else:
                display_to_after_row.append(
                    new_line - 1 if new_line > 0 else -1,
                )
            display_to_before_row.append(-1)
            if new_line > 0:
                new_line += 1
            if old_line > 0:
                old_line += 1
            skip_next = True
            continue
        if c0 == 0x2D:
            var jump = new_line if new_line > 0 else 0
            _emit_row(
                panel, _strip_first_byte_to_string(source_line),
                _LINE_REM, src_line_index, file_path, jump,
            )
            display_to_after_row.append(-1)
            if sides_from_diff:
                before_syntax.append(_strip_first_byte_to_string(source_line))
                display_to_before_row.append(len(before_syntax) - 1)
            else:
                display_to_before_row.append(
                    old_line - 1 if old_line > 0 else -1,
                )
            if old_line > 0:
                old_line += 1
            continue
        if c0 == 0x20:
            var jump = new_line if new_line > 0 else 0
            var text = _strip_first_byte_to_string(source_line)
            _emit_row(panel, text, _LINE_CONTEXT, src_line_index, file_path, jump)
            if sides_from_diff:
                after_syntax.append(text)
                before_syntax.append(text)
                display_to_after_row.append(len(after_syntax) - 1)
                display_to_before_row.append(-1)
            else:
                display_to_after_row.append(
                    new_line - 1 if new_line > 0 else -1,
                )
                display_to_before_row.append(
                    old_line - 1 if old_line > 0 and context_uses_before else -1,
                )
            if new_line > 0:
                new_line += 1
            if old_line > 0:
                old_line += 1
            continue
        # Anything else: keep raw, treat as info so it doesn't get a
        # gutter mark.
        _emit_row(
            panel, source_line, _LINE_INFO, -1, String(""), 0,
        )
        display_to_after_row.append(-1)
        display_to_before_row.append(-1)
    _emit_blank(panel)
    _emit_blank(panel)
    display_to_after_row.append(-1)
    display_to_before_row.append(-1)
    display_to_after_row.append(-1)
    display_to_before_row.append(-1)
    if sides_from_diff:
        _emit_panel_highlights(
            panel, String("\n").join(after_syntax), file_path,
            display_to_after_row, banner_index, registry,
        )
        _emit_panel_highlights(
            panel, String("\n").join(before_syntax), file_path,
            display_to_before_row, banner_index, registry,
        )
        return
    _emit_panel_highlights(
        panel, after_text, file_path, display_to_after_row, banner_index,
        registry,
    )
    _emit_panel_highlights(
        panel, before_text, file_path, display_to_before_row, banner_index,
        registry,
    )


@fieldwise_init
struct GitHint(Copyable, Movable):
    """One entry of the git view's hint bar: the key as shown, what it
    does, and the key event it is (for a host that shows the entry as a
    button). ``button`` False for navigation keys a pointer doesn't need."""
    var keys: String
    var label: String
    var key: UInt32
    var mods: UInt8
    var button: Bool


def _hint(
    var keys: String, var label: String, key: UInt32, mods: UInt8 = 0,
    button: Bool = True,
) -> GitHint:
    return GitHint(keys^, label^, key, mods, button)



def _file_chunk(diff: String, path: String) -> String:
    """One file's chunk of a ``git diff`` limited to that file, in the
    shape ``build_minimal_patch`` and the panel renderer take. A lone
    chunk is ours even when its header path doesn't compare equal — git
    C-quotes a path containing spaces, and the quoted form is what
    ``git apply`` wants back anyway."""
    if len(diff.as_bytes()) == 0:
        return String("")
    var chunks = parse_unified_diff_files(diff)
    if len(chunks) == 1:
        return chunks[0].diff
    for ref chunk in chunks:
        if chunk.path == path:
            return chunk.diff
    return String("")


struct LocalChanges(Movable):
    var active: Bool
    var submitted: Bool
    var root: String
    # Sidebar data, one list per panel.
    var files: List[FileEntry]
    # Tree-shaped display rows over ``files`` — directory headers plus
    # one basename row per file. Rebuilt by ``_rebuild_file_rows``
    # whenever ``files`` changes. ``scroll_files`` indexes THIS list;
    # ``selected_file`` still indexes ``files``.
    var file_rows: List[FileRow]
    var branches: List[GitBranch]
    var commits: List[GitCommit]
    # Currently-focused pane (one of the six _PANE_* values).
    # ``last_sidebar_focus`` remembers which sidebar pane to return to
    # when the user presses Left from the right side.
    var focus: Int
    var last_sidebar_focus: Int
    # Selection + scroll state, per sidebar panel.
    var selected_file: Int
    var selected_branch: Int
    var selected_commit: Int
    var scroll_files: Int
    var scroll_branches: Int
    var scroll_commits: Int
    # Three right-side panel buckets. ``unstaged`` and ``staged`` are
    # populated for file selections; ``info`` is populated for branch /
    # commit selections (and shown as a single panel that takes the
    # full right side).
    var unstaged: RightPanel
    var staged: RightPanel
    var info: RightPanel
    # Cache key for the right-side content. ``"f:N"`` / ``"b:N"`` /
    # ``"c:N"`` — when the driving sidebar selection changes, all three
    # right panels are rebuilt.
    var _right_key: String
    # When the sidebar selection last moved (``monotonic_ms``). Building
    # the right side costs a ``git show`` spawn plus a full-file
    # tokenize per side — ~10-25 ms — so the paint path defers it while
    # the selection is still moving under a held arrow key and builds
    # once the list settles. 0 means "never moved by a keystroke"
    # (a directly-assigned ``sel_*``, as tests do), which always builds.
    var _selection_moved_ms: Int
    # When the user last scrolled or moved the selection
    # (``monotonic_ms``), regardless of whether it changed anything.
    # Only the external-change poll reads it — see
    # ``_poll_external_change``.
    var _input_ms: Int
    # Gap between the two most recent selection moves, or 0 when the
    # last move was isolated (no prior move within ``_BURST_GAP_MS``).
    # This is what makes the build debounce self-tuning: the selection
    # has to be still for longer than it was *moving*, so no repeat
    # rate can slip a rebuild between rows.
    var _selection_move_gap_ms: Int
    # Where to put the right-panel cursor after a line-level stage /
    # unstage rebuilds the panels. ``_pending_cursor_path`` empty means
    # "nothing pending"; it's checked against the reselected file so a
    # stage that drops the file off the list doesn't move some other
    # file's cursor. See ``_seek_panel_to_stageable``.
    var _pending_cursor_path: String
    var _pending_cursor_line: Int
    var _pending_cursor_pane: Int
    # The commit info panel's placeholder rows for diffs left out (see
    # ``_COMMIT_DIFF_BUDGET``): row index -> path, parallel lists.
    var _collapsed_rows: List[Int]
    var _collapsed_paths: List[String]
    # Paths the user asked to see in full, for the commit ``_expanded_sha``
    # (a different commit starts over), and its ``git show`` output so
    # the rebuild an expansion triggers doesn't re-run git.
    var _expanded_paths: List[String]
    var _expanded_sha: String
    var _show_text: String
    # Set by ``_expand_commit_diff``: the rebuild keeps the info panel's
    # scroll and cursor, since everything above the expanded file lays
    # out exactly as before.
    var _keep_info_view: Bool
    # The draggable dividers: sidebar | right side; in the sidebar,
    # files | branches + commits, then branches | commits (only while
    # every section is NORMAL — otherwise ``sidebar_dock`` sizes them);
    # on the right, unstaged | staged (only for a file selection).
    # Fractions of the space, so a dragged size scales with the window.
    var _side_split: SplitArea
    var _files_split: SplitArea
    var _branches_split: SplitArea
    var _unstaged_split: SplitArea
    # One scroll bar per pane, by ``_PANE_*`` (files .. right info).
    var _bars: List[ScrollBarArea]
    # Submission contract — same shape as the previous file-only
    # version: ``selected_path`` carries the project-relative file path
    # when a file row was Enter'd, ``selected_line`` is 0 ("no jump").
    var selected_path: String
    var selected_line: Int
    # URL queued by a click on a link in a commit message / branch log.
    # Non-empty for exactly one frame: the desktop drains it right after
    # dispatching the event and hands it to ``open_url``. Kept as an
    # intent (rather than shelling out from here) so the modal stays free
    # of process-spawning side effects and tests can assert on the click.
    var pending_open_url: String
    # The tests the current (or last) git op's hooks ran, followed from
    # ``git_runner``'s report (``_follow_op_tests``): shown full-screen in
    # place of the spinner while they run, and as the output overlay's
    # first page afterwards (Tab: git's own output).
    var op_tests: TestResultsView
    var _op_tests_source: String   # the report file it was copied from
    var _op_tests_version: Int     # that report's version when copied
    var _output_shows_tests: Bool        # the output overlay shows ``op_tests``
    # Banner shown at the top when git failed entirely. Empty means
    # "render normally" (per-panel placeholders take over inside each
    # section if its data list is empty).
    var status_message: String
    # Inline modal overlay state. When ``overlay != _OVERLAY_NONE`` the
    # overlay intercepts key events. ``overlay_input`` is the typed
    # commit message; ``overlay_message`` is the static body text shown
    # for confirmations and for the failure flash.
    #
    # Only *failures* reach the modal ``_OVERLAY_STATUS`` flash — a
    # successful op reports through ``flash_message`` below, so it never
    # costs a dismissal keystroke. See ``_show_status``.
    var overlay: GitOverlay
    var overlay_input: TextField
    var overlay_message: String
    var overlay_action: String
    """What Enter does in a confirmation overlay ("discard", "delete",
    …) — named on its hint row, never a bare "confirm"."""
    # ``_OVERLAY_EDIT_MSG`` state: the multi-line editor holding the
    # message being rewritten, plus which commit it belongs to.
    # ``_reword_sha`` is the short SHA as shown in the list;
    # ``_reword_is_head`` picks the apply strategy (a plain ``--amend``
    # for the tip, a replay for anything older — see ``_submit_reword``).
    # The Save button is a field rather than a per-paint temporary because
    # ``ShadowButton`` latches a press across frames.
    var overlay_editor: Editor
    var _reword_sha: String
    var _reword_is_head: Bool
    var _reword_save_button: ShadowButton
    # Where the text area was last painted, recorded by ``_paint_edit_msg``
    # so click-to-position hit-tests the same rect that was drawn instead
    # of recomputing the box geometry and drifting from it.
    var _reword_area_rect: Rect
    # Transient, non-modal one-liner on the sub-title row: what the last
    # successful git op did. Painted until ``_flash_until_ms``, after
    # which the row goes back to showing the project root. Intercepts no
    # input, so it can't interrupt anything.
    var flash_message: String
    var _flash_until_ms: Int
    # Full-screen scrollback for a git op whose output wasn't the routine
    # one (``_OVERLAY_OUTPUT``): a deploy log streamed back over
    # ``remote:``, a chatty hook, or any failure. ``overlay_output_scroll``
    # is the first visible line; it starts pinned to the bottom, since the
    # part you want is what the command said last.
    var overlay_output: String
    # ``overlay_output`` split into lines, for the paint: built once per
    # text (``_overlay_lines_valid``), not on every frame it is shown.
    var _overlay_lines: List[String]
    var _overlay_lines_valid: Bool
    var overlay_output_scroll: Int
    # ``http(s)://`` spans in the *visible* rows of that scrollback, in
    # absolute screen coordinates. A remote that answers a push with a
    # "create a pull request by visiting <url>" line is the common case,
    # and the whole point of promoting the log full-screen is that the
    # user acts on what it says. Rebuilt from scratch by every paint of
    # the overlay (which is also where the scroll is clamped, so it's the
    # only place that knows which rows are on screen) and read by the
    # click hit-test — same paint-populates-links contract the debug and
    # test panes use.
    var _output_links: List[OutputLink]
    # Which shape of "boring" output the op in flight is expected to
    # print, plus whether we've already decided this one isn't boring.
    # Sticky: once promoted, we stop re-classifying, so a long deploy log
    # costs one match pass rather than one per frame. The compiled
    # patterns live in ``_output_matchers``, which builds each kind at
    # most once per session — a fresh ``GitOutputMatcher`` per operation
    # leaked its regexes, since libonig handles are never freed.
    var _output_kind: GitOut
    var _output_matchers: GitOutputMatchers
    var _output_promoted: Bool
    # The three sidebar panels (Modified files / Branches / Commits)
    # share the framework ``DockedPanelStack`` for min/max state, layout
    # and chrome dispatch. Section indices match the ``_PANE_FILES`` /
    # ``_PANE_BRANCHES`` / ``_PANE_COMMITS`` ordering — same identifiers
    # used elsewhere for focus tracking.
    var sidebar_dock: DockedPanelStack
    # Type-to-jump prefix buffer for whichever sidebar pane currently
    # owns focus. The Files pane keeps its bare-letter git shortcuts
    # (c / A / d, plus the repo-wide p / P), so type-to-jump only fires
    # on Branches / Commits — wiring the Files pane would silently steal
    # those action shortcuts from active git workflows. Those two panes
    # make the same trade for the letters that *are* actions on them and
    # so never reach the prefix buffer: ``p`` (pull) and ``P`` (push)
    # everywhere, plus ``M`` (merge), ``r`` (rebase), ``d`` (delete) and
    # ``o`` (open GitHub compare) on Branches and ``e`` (reword) on
    # Commits.
    var _type_ahead: TypeAhead
    # Ctrl+P "push to remote" picker: the remotes offered, the highlighted
    # one, its scroll, and where the list was last painted (mouse hits).
    var _remotes: List[String]
    var _remote_selection: Int
    var _remote_scroll: Int
    var _remote_list_rect: Rect
    # Async runner for the slow git ops (commit / push / pull / amend /
    # revert). Running them synchronously froze the modal — and the whole
    # desktop — for the duration of a push to a slow remote. The runner spawns each
    # op as a child process, drains stdout/stderr per frame, and surfaces
    # a non-modal popup with a spinner + tail of the live output. On
    # exit, ``tick`` reaps the result, refreshes the affected panels,
    # and flashes the usual one-line status overlay.
    var git_runner: InstallRunner
    var _git_op: GitOp  # _GITOP_NONE when idle
    var _git_op_label: String   # short label flashed in the success status
    var _git_revert_path: String  # path being reverted (for _GITOP_REVERT)
    var _git_revert_untracked: Bool
    # Branch being switched to (for _GITOP_CHECKOUT) — used for the status
    # flash and to re-select the same branch after the refresh reorders
    # the list (branches sort by most recent commit).
    var _git_checkout_branch: String
    # Branch being brought into the current one (for _GITOP_MERGE and
    # _GITOP_REBASE, whichever the merge-style overlay picked) and the one
    # being deleted (for _GITOP_BRANCH_DELETE). Both feed the status flash,
    # which reads better naming the branch than echoing git's own output;
    # the merge one is also what the choice overlay's wording is built
    # from, so it's set before the answer rather than at spawn time.
    var _git_merge_branch: String
    var _git_delete_branch: String
    # Remote the branch in ``_git_delete_branch`` lives on, for a delete
    # of a remote-tracking branch (_GITOP_REMOTE_BRANCH_DELETE); empty for
    # a local delete. Set and cleared together with it.
    var _git_delete_remote: String
    # Straight-history integration is three git commands, not one (see
    # ``_confirm_merge_rebase``). ``_rebase_step`` is which one is in
    # flight — 0 none, 1 rebase, 2 checkout back, 3 fast-forward merge —
    # and ``_rebase_start_branch`` is the branch that was checked out when
    # the user answered: the one the work is integrated *into*, or, when
    # the selected branch is the main line, the one that gets rewritten.
    var _rebase_step: Int
    var _rebase_start_branch: String
    # True when ``_git_merge_branch`` is the repo's main line, i.e. the
    # rebase answer will rewrite the branch we're standing on rather
    # than the selected one. Set by ``_pick_integration_source`` so the
    # choice box can describe the direction it will actually take
    # without spawning git every frame; ``_confirm_merge_rebase``
    # decides for real.
    var _merge_branch_is_main: Bool
    # Which side the last rebase rewrote — only used to name the branch
    # that moved in the success flash.
    var _rebase_rewrote_current: Bool
    # Output of the chain's finished steps, and whether any of them said
    # something non-routine. Spawning the next step resets the runner's
    # capture, so a talkative rebase would otherwise scroll away unread
    # before the chain reached the point where it reports.
    var _rebase_log: String
    var _rebase_noisy: Bool
    # Diff-line index queued for line-level discard, captured when the
    # confirmation overlay opens and consumed when the user confirms.
    var _discard_diff_index: Int
    var _discard_pair_index: Int
    # Last submitted commit message that hasn't yet succeeded. Saved in
    # ``_submit_commit`` before the overlay closes; cleared in ``tick``
    # when the commit op reaps ok. Used to pre-fill the commit prompt
    # so a hook failure (or other rejection) doesn't force the user to
    # retype the message. Persists across modal close/reopen.
    var _pending_commit_message: String
    # Baseline for the external-change poll (see ``_poll_external_change``).
    # ``_polled_status_fingerprint`` fingerprints the ``git status`` rows (worktree +
    # index), ``_poll_state`` the ``.git`` metadata mtimes (commit / checkout
    # / reset). Both are re-seeded in ``_reload_files`` every time we reload —
    # whether from our own mutation or from a detected external change — so the
    # poll only fires on state we *didn't* cause. ``_last_poll_ms`` rate-limits.
    var _polled_status_fingerprint: String
    var _poll_state: GitStateMtimes
    var _last_poll_ms: Int
    var _poll_git: OutputStream
    """The poll's ``git status``, read across frames: run synchronously
    it held up the UI for as long as git took (60-90 ms every second on
    a 7000-file repo)."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.submitted = False
        self.root = String("")
        self.files = List[FileEntry]()
        self.file_rows = List[FileRow]()
        self.branches = List[GitBranch]()
        self.commits = List[GitCommit]()
        self.focus = _PANE_FILES
        self.last_sidebar_focus = _PANE_FILES
        self.selected_file = 0
        self.selected_branch = 0
        self.selected_commit = 0
        self.scroll_files = 0
        self.scroll_branches = 0
        self.scroll_commits = 0
        self.unstaged = RightPanel()
        self.staged = RightPanel()
        self.info = RightPanel()
        self._right_key = String("")
        self._selection_moved_ms = 0
        self._selection_move_gap_ms = 0
        self._input_ms = 0
        self._pending_cursor_path = String("")
        self._pending_cursor_line = 0
        self._pending_cursor_pane = _PANE_RIGHT_UNSTAGED
        self._collapsed_rows = List[Int]()
        self._collapsed_paths = List[String]()
        self._expanded_paths = List[String]()
        self._expanded_sha = String("")
        self._show_text = String("")
        self._keep_info_view = False
        self._side_split = SplitArea(300)
        self._files_split = SplitArea(
            333, _PANEL_MIN_H, 2 * _PANEL_MIN_H + 1,
        )
        self._branches_split = SplitArea(500, _PANEL_MIN_H, _PANEL_MIN_H)
        self._unstaged_split = SplitArea(500, _PANEL_MIN_H, _PANEL_MIN_H)
        self._bars = List[ScrollBarArea]()
        for _ in range(_PANE_RIGHT_INFO + 1):
            self._bars.append(ScrollBarArea())
        self.selected_path = String("")
        self.selected_line = 0
        self.pending_open_url = String("")
        self.op_tests = TestResultsView()
        self._op_tests_source = String("")
        self._op_tests_version = -1
        self._output_shows_tests = False
        self.status_message = String("")
        self.overlay = _OVERLAY_NONE
        self.overlay_input = TextField()
        self.overlay_message = String("")
        self.overlay_action = String("")
        self.overlay_editor = Editor(String(""))
        self._reword_sha = String("")
        self._reword_is_head = False
        self._reword_save_button = ShadowButton(String(_SAVE_BUTTON_LABEL), 0, 0)
        self._reword_area_rect = Rect(0, 0, 0, 0)
        self.flash_message = String("")
        self._flash_until_ms = 0
        self.overlay_output = String("")
        self._overlay_lines = List[String]()
        self._overlay_lines_valid = False
        self.overlay_output_scroll = 0
        self._output_links = List[OutputLink]()
        self._output_kind = GIT_OUT_OTHER
        self._output_matchers = GitOutputMatchers()
        self._output_promoted = False
        self.sidebar_dock = DockedPanelStack()
        # Order must match ``_PANE_FILES`` / ``_PANE_BRANCHES`` /
        # ``_PANE_COMMITS`` (0/1/2).
        _ = self.sidebar_dock.add(String("Modified files"))
        _ = self.sidebar_dock.add(String("Branches"))
        _ = self.sidebar_dock.add(String("Commits"))
        self._type_ahead = TypeAhead()
        self._remotes = List[String]()
        self._remote_selection = 0
        self._remote_scroll = 0
        self._remote_list_rect = Rect(0, 0, 0, 0)
        self.git_runner = InstallRunner()
        self._git_op = _GITOP_NONE
        self._git_op_label = String("")
        self._git_revert_path = String("")
        self._git_revert_untracked = False
        self._git_checkout_branch = String("")
        self._git_merge_branch = String("")
        self._git_delete_branch = String("")
        self._git_delete_remote = String("")
        self._rebase_step = 0
        self._rebase_start_branch = String("")
        self._rebase_log = String("")
        self._rebase_noisy = False
        self._merge_branch_is_main = False
        self._rebase_rewrote_current = False
        self._discard_diff_index = -1
        self._discard_pair_index = -1
        self._pending_commit_message = String("")
        self._polled_status_fingerprint = String("")
        self._poll_state = GitStateMtimes.zero()
        self._last_poll_ms = 0
        self._poll_git = OutputStream()

    def title(self) -> String:
        """``Local changes — <project>``: with several projects open, the
        title says whose they are."""
        var name = basename(self.root)
        if len(name.as_bytes()) == 0:
            return String("Local changes")
        return String("Local changes — ") + name

    def open(mut self, var root: String):
        """Fill the sidebar (``git status``, branches, the log) synchronously.
        Diffs are fetched only for the selected file (``_ensure_file_diffs``),
        and ``tick``'s ``_poll_external_change`` reloads when the repo changes
        behind the view."""
        # Start from the same clean slate ``close`` leaves behind.
        self.close()
        self.root = root^
        self.active = True
        self._reload_files()
        self._load_branches()
        self.commits = fetch_git_commits(self.root, _COMMIT_LIMIT)
        # If the worktree is clean *and* there are no commits / branches
        # at all the modal isn't really useful — leave the banner up.
        if len(self.files) == 0 \
                and len(self.branches) == 0 and len(self.commits) == 0:
            self.status_message = \
                String("No git data (empty repo or git unavailable).")

    def _reload_files(mut self):
        """Re-fetch ``git status`` and rebuild ``self.files``. Called
        from ``open`` and after every staging mutation. The diffs aren't
        fetched here: only the selected file's are ever shown, so
        ``_ensure_file_diffs`` gets them when a row is selected, and a
        tree with hundreds of dirty files neither holds every diff nor
        re-runs two whole-tree diffs per Space press. Keeps
        ``status_message`` populated when git failed outright; otherwise
        leaves it empty."""
        self.files = List[FileEntry]()
        var statuses = fetch_git_status(self.root)
        # Fingerprint git's raw output order BEFORE the tree sort:
        # ``_poll_external_change`` fingerprints a fresh (unsorted)
        # fetch, and the two must agree byte-for-byte or every poll
        # tick would look like an external change and refresh forever.
        self._polled_status_fingerprint = LocalChanges._status_fingerprint(statuses)
        _sort_statuses_tree_order(statuses)
        for si in range(len(statuses)):
            ref st = statuses[si]
            self.files.append(FileEntry(
                st.path, st.staged, st.worktree, st.orig_path,
                String(""), String(""), False,
            ))
        self._rebuild_file_rows()
        # The poll baseline fingerprint was re-seeded above (pre-sort),
        # so a reload we initiated never re-triggers the poll.
        self._poll_state = git_state_mtimes(self.root)
        self._last_poll_ms = monotonic_ms()

    def _rebuild_file_rows(mut self):
        """Derive the tree-shaped display rows from ``files`` (which is
        already in tree order — see ``_sort_statuses_tree_order``): walk
        the list keeping a stack of open directory components, emit a
        directory row whenever a path opens one the previous path didn't
        have, then a basename row for the file itself. Also clamps
        ``scroll_files`` (a row index) against the new row count so a
        shrinking list can't scroll the pane past its end."""
        self.file_rows = List[FileRow]()
        var stack = List[String]()
        for file_index in range(len(self.files)):
            var components = _path_components(self.files[file_index].path)
            if len(components) == 0:
                continue
            var dir_count = len(components) - 1
            var common = 0
            while common < len(stack) and common < dir_count \
                    and stack[common] == components[common]:
                common += 1
            while len(stack) > common:
                _ = stack.pop()
            while len(stack) < dir_count:
                var d = len(stack)
                self.file_rows.append(
                    FileRow(-1, d, components[d] + String("/")),
                )
                stack.append(components[d])
            self.file_rows.append(FileRow(file_index, dir_count, components[dir_count]))
        if self.scroll_files >= len(self.file_rows):
            self.scroll_files = len(self.file_rows) - 1
        if self.scroll_files < 0:
            self.scroll_files = 0

    def _file_row_of(self, file_index: Int) -> Int:
        """Display-row index of the file row carrying ``file_index``, or
        ``-1`` when it isn't in ``file_rows`` (stale index)."""
        for file_row_index in range(len(self.file_rows)):
            if self.file_rows[file_row_index].file_index == file_index:
                return file_row_index
        return -1

    def _nudge_files_scroll_up(mut self):
        """Scroll up (never down) just enough that the selected file is
        visible — including any directory rows sitting immediately above
        it, which by construction are exactly its still-open ancestors,
        so landing on the first file of a folder shows the folder too."""
        var row = self._file_row_of(self.selected_file)
        if row < 0:
            self.scroll_files = 0
            return
        var reveal = row
        while reveal > 0 and self.file_rows[reveal - 1].file_index < 0:
            reveal -= 1
        if self.scroll_files > reveal:
            self.scroll_files = reveal

    @staticmethod
    def _status_fingerprint(statuses: List[GitFileStatus]) -> String:
        """A compact, order-stable digest of ``git status`` rows — staged +
        worktree code and path per entry. Equal fingerprints mean the
        worktree/index state the modal renders is unchanged."""
        var fingerprint = String("")
        for ref status in statuses:
            fingerprint += String(Int(status.staged)) + "," + String(Int(status.worktree))
            fingerprint += ":" + status.path + "\n"
        return fingerprint^

    def _poll_external_change(mut self):
        """While the modal is open, watch for git state that changed on disk
        behind our back — an editor saved a file, a commit/checkout/reset
        happened in another terminal — and reload so the panels never show a
        stale worktree. Rate-limited to ~1 Hz.

        Skipped while one of our own git ops is in flight (it refreshes on
        completion via ``tick``) and while an overlay is up (a refresh would
        shuffle the list a confirmation prompt is pinned to). The status
        fingerprint catches worktree + index changes; the ``.git`` mtime
        fingerprint catches commits / checkouts that leave the worktree
        unchanged but reshuffle the Branches / Commits panels."""
        if not self.active or self._git_op != _GITOP_NONE \
                or self.overlay != _OVERLAY_NONE:
            # What a status started before one of our own ops says can't
            # be told apart from what the op did
            self._poll_git.cancel()
            return
        if self._poll_git.is_active():
            var out = self._poll_git.tick()
            if out:
                self._poll_compare(parse_git_status(out.value()))
            return
        var now = monotonic_ms()
        if now - self._last_poll_ms < _LC_POLL_INTERVAL_MS:
            return
        # Not while the user is mid-gesture: reading git's output, and the
        # refresh a change brings, would still drop a frame in the middle
        # of a scroll. Nothing external is missed — the poll just runs on
        # the first quiet frame instead.
        if self._input_ms > 0 and now - self._input_ms < _LC_INPUT_QUIET_MS:
            return
        self._last_poll_ms = now
        _ = self._poll_git.start(git_status_argv(self.root))

    def _poll_compare(mut self, statuses: List[GitFileStatus]):
        """Reload when the polled ``git status`` or the ``.git`` metadata
        differ from what the panels show."""
        var fingerprint = LocalChanges._status_fingerprint(statuses)
        var state = git_state_mtimes(self.root)
        if fingerprint == self._polled_status_fingerprint and state.equals(self._poll_state):
            return
        # ``_refresh_full`` reloads every panel, clamps the selections, and
        # re-seeds the poll baseline through ``_reload_files``.
        self._refresh_full()

    def release(mut self):
        """Teardown: stop the git child, free the compiled git-output
        patterns.

        Separate from ``close`` — closing the view is a UI state change
        the user can undo by reopening, and dropping the matchers there
        would recompile them on every open. This is the window-is-going-
        away path (``Desktop.shutdown``).

        ``git_runner`` is a second ``InstallRunner`` alongside the one
        ``Desktop`` owns for LSP/docs installs, so ``shutdown``'s
        ``install_runner.terminate()`` doesn't reach it: a window closed
        during a push or pull to a slow remote left the git child running
        with its three pipe descriptors held.

        The commit-message editor goes too: ``Desktop.shutdown`` releases
        the search cache of every *window's* editor, and this one isn't a
        window — it's the only ``Editor`` in the tree that a window walk
        can't reach. Nothing runs a Find in it today, so this is
        preventative rather than a live leak, but it costs one call and
        the alternative is a stranded handle the moment Find is wired
        into the reword box."""
        self.git_runner.terminate()
        self._poll_git.cancel()
        self._output_matchers.release()
        self.overlay_editor.release_search_cache()

    def close(mut self):
        """Hide the view and reset its per-session state (selections,
        panels, overlays, in-flight op bookkeeping) to what ``__init__``
        builds; ``open`` starts from this same reset. Kept across it: an
        unsent commit message, the compiled git-output patterns (dropping
        them would strand their libonig handles), and a git op still
        running — it keeps ``_git_op`` so ``tick`` reaches its "closed
        mid-op" branch and reaps the child (resetting it stranded the
        process: closing on a file open while a push ran)."""
        self._poll_git.cancel()
        # An ``Editor`` going out of scope reclaims nothing (see
        # ``Window.release``): hand back its Find regex first.
        self.overlay_editor.release_search_cache()
        var fresh = LocalChanges()
        swap(fresh._pending_commit_message, self._pending_commit_message)
        swap(fresh._output_matchers, self._output_matchers)
        if self.git_runner.is_active():
            swap(fresh.git_runner, self.git_runner)
            fresh._git_op = self._git_op
        self = fresh^

    # --- geometry ---------------------------------------------------------

    def _sidebar_width(self, container_bounds: Rect) -> Int:
        """Columns from the box's left edge to the sidebar | right
        divider: the sidebar's width plus the border."""
        return self._side_halves(container_bounds)[0].b.x \
            - container_bounds.a.x

    def _side_halves(self, container_bounds: Rect) -> Tuple[Rect, Rect]:
        """The sidebar and the right side, inside the box's border, from
        the title rows to the hint row."""
        return self._side_split.halves(Rect(
            container_bounds.a.x + 1, self._list_top(container_bounds),
            container_bounds.b.x - 1, self._list_bottom(container_bounds),
        ), True)

    def _layout_splits(mut self, container_bounds: Rect):
        """Lay the dividers out for this frame — where ``paint`` draws them
        and ``handle_mouse`` hits them — hiding those not on screen."""
        var side = self._side_split.layout(Rect(
            container_bounds.a.x + 1, self._list_top(container_bounds),
            container_bounds.b.x - 1, self._list_bottom(container_bounds),
        ), True)
        if self.sidebar_dock.all_normal():
            var files_halves = self._files_split.layout(side[0], False)
            _ = self._branches_split.layout(files_halves[1], False)
        else:
            self._files_split.hide()
            self._branches_split.hide()
        if self._driving_pane() == _PANE_FILES:
            _ = self._unstaged_split.layout(side[1], False)
        else:
            self._unstaged_split.hide()

    def pointer_shape(self, pos: Point) -> String:
        """A resize shape over a divider (or for a drag); empty elsewhere."""
        var shape = self._side_split.pointer_shape(pos)
        if len(shape.as_bytes()) == 0:
            shape = self._files_split.pointer_shape(pos)
        if len(shape.as_bytes()) == 0:
            shape = self._branches_split.pointer_shape(pos)
        if len(shape.as_bytes()) == 0:
            shape = self._unstaged_split.pointer_shape(pos)
        return shape^

    def _list_top(self, container_bounds: Rect) -> Int:
        return container_bounds.a.y + 2

    def _list_bottom(self, container_bounds: Rect) -> Int:
        return container_bounds.b.y - 1

    def _list_height(self, container_bounds: Rect) -> Int:
        var h = self._list_bottom(container_bounds) - self._list_top(container_bounds)
        return 0 if h < 0 else h

    def _diff_left(self, container_bounds: Rect) -> Int:
        return container_bounds.a.x + self._sidebar_width(container_bounds) + 1

    def _diff_right(self, container_bounds: Rect) -> Int:
        return container_bounds.b.x - 1

    def _pane_rows(self, container_bounds: Rect) -> List[Int]:
        """Return the y-row layout for the three sidebar panels:
        ``[files_top, files_h, branches_top, branches_h, commits_top,
        commits_h]``. Each panel's first row is a section heading; the
        body fills the rest. Two splitter rows (``─``) sit between the
        three panels and are not counted in any panel's height — caller
        renders them at ``files_top + files_h`` and
        ``branches_top + branches_h``.

        Delegates to ``DockedPanelStack.layout`` when any section is in
        a non-NORMAL state (the state machine drives the heights); when
        all sections are NORMAL the two dividers the user drags do."""
        if not self.sidebar_dock.all_normal():
            return self.sidebar_dock.layout(
                self._list_top(container_bounds),
                self._list_bottom(container_bounds),
            )
        var files_halves = self._files_split.halves(
            self._side_halves(container_bounds)[0], False,
        )
        var branches_halves = self._branches_split.halves(files_halves[1], False)
        var out = List[Int]()
        out.append(files_halves[0].a.y)
        out.append(files_halves[0].height())
        out.append(branches_halves[0].a.y)
        out.append(branches_halves[0].height())
        out.append(branches_halves[1].a.y)
        out.append(branches_halves[1].height())
        return out^

    def _right_panes(self, container_bounds: Rect) -> List[Int]:
        """Returns ``[unstaged_top, unstaged_h, staged_top, staged_h]``
        when the right side is split for a file selection, around the
        divider the user drags; neither shrinks below one body row."""
        var us = self._unstaged_split.halves(
            self._side_halves(container_bounds)[1], False,
        )
        var out = List[Int]()
        out.append(us[0].a.y)
        out.append(us[0].height())
        out.append(us[1].a.y)
        out.append(us[1].height())
        return out^

    # --- right-pane refresh ----------------------------------------------

    def _focus_key(self) -> String:
        var driving = self._driving_pane()
        if driving == _PANE_FILES:
            return String("f:") + String(self.selected_file)
        if driving == _PANE_BRANCHES:
            return String("b:") + String(self.selected_branch)
        return String("c:") + String(self.selected_commit)

    def _driving_pane(self) -> Int:
        """Which sidebar selection drives what shows on the right side.
        When focus is on a right-pane subpane, ``last_sidebar_focus``
        carries it; otherwise it's the focused pane itself."""
        if self.focus == _PANE_RIGHT_UNSTAGED \
                or self.focus == _PANE_RIGHT_STAGED \
                or self.focus == _PANE_RIGHT_INFO:
            return self.last_sidebar_focus
        return self.focus

    def _is_right_focus(self) -> Bool:
        return self.focus == _PANE_RIGHT_UNSTAGED \
            or self.focus == _PANE_RIGHT_STAGED \
            or self.focus == _PANE_RIGHT_INFO

    def _settle_window_ms(self) -> Int:
        """How long the sidebar selection must hold still before the
        paint path is allowed to rebuild the right side.

        ``_SETTLE_MS`` alone is a coin flip against the OS key-repeat
        interval: shorter than the repeat and every single row pays a
        full rebuild — which is exactly what happens at macOS's default
        ~92 ms rate. So a burst (moves arriving within ``_BURST_GAP_MS``
        of each other) widens the window past its own cadence, which
        makes the debounce hold for any repeat rate — and for wheel and
        trackpad spins, which arrive faster still. An isolated move
        keeps the short floor, so a deliberate single Down still shows
        its diff right away."""
        if self._selection_move_gap_ms <= 0:
            return _SETTLE_MS
        var burst = self._selection_move_gap_ms + _SETTLE_MARGIN_MS
        return burst if burst > _SETTLE_MS else _SETTLE_MS

    def _ensure_right_panels(
        mut self, mut registry: GrammarRegistry, panel_bounds: Rect,
        defer_while_moving: Bool = False,
    ):
        """Recompute the three right-side panel caches when the driving
        sidebar selection changed. Keying by index (not content) means
        re-opening on a fresh tree pulls fresh data; staging mutations
        explicitly reset ``_right_key`` to force a rebuild.

        ``registry`` is the process-wide grammar cache used by
        ``_populate_diff_panel`` to syntax-color the diff body lines.

        ``defer_while_moving`` is set by the paint path only. A build is
        expensive — a ``git show`` spawn per side plus a full-file
        tokenize, ~25-45 ms on a big tree — and under a held arrow key
        every row the selection passes through would pay it, which is
        what made scrolling a long file list feel heavy. Deferred until
        the selection has been still for ``_settle_window_ms()``; the
        previous file's panels stay on screen meanwhile (they carry
        their own filename banner, so nothing reads as mislabeled) and
        the next frame after the list settles fills in the real ones.
        Both frontends tick on a timer, so that frame always comes.
        Callers that need content *now* — entering the right pane,
        clicking a diff row — leave it off and build synchronously."""
        var key = self._focus_key()
        if key == self._right_key \
                and (len(self.unstaged.lines) > 0
                     or len(self.staged.lines) > 0
                     or len(self.info.lines) > 0):
            return
        if defer_while_moving and self._selection_moved_ms > 0 \
                and monotonic_ms() - self._selection_moved_ms \
                    < self._settle_window_ms():
            return
        self._right_key = key
        var keep_view = self._keep_info_view
        self._keep_info_view = False
        var info_scroll = self.info.scroll
        var info_cursor = self.info.cursor
        self.unstaged.reset()
        self.staged.reset()
        self.info.reset()
        self._collapsed_rows = List[Int]()
        self._collapsed_paths = List[String]()
        var driving = self._driving_pane()
        if driving == _PANE_FILES:
            if 0 <= self.selected_file and self.selected_file < len(self.files):
                self._build_files_right_panels(registry)
                self._apply_pending_cursor(panel_bounds)
            return
        if driving == _PANE_BRANCHES:
            if 0 <= self.selected_branch and self.selected_branch < len(self.branches):
                var b_name = self.branches[self.selected_branch].name
                var lines = split_lines_no_trailing(
                    fetch_branch_log(self.root, b_name, 30),
                )
                for li in range(len(lines)):
                    _emit_info(self.info, lines[li])
            return
        # commits
        if 0 <= self.selected_commit and self.selected_commit < len(self.commits):
            var commit = self.commits[self.selected_commit]
            if not keep_view or commit.short_sha != self._expanded_sha:
                self._expanded_paths = List[String]()
                self._expanded_sha = commit.short_sha
                self._show_text = fetch_commit_show(self.root, commit.short_sha)
            # Only a merge has commits hiding behind it; for everything
            # else this stays empty and the section isn't painted.
            var merged = String("")
            if commit.is_merge():
                merged = fetch_merged_commits(self.root, commit.short_sha)
            var show_text = self._show_text
            self._populate_commit_info(show_text, merged, registry)
            if keep_view:
                var last = len(self.info.lines) - 1
                self.info.scroll = max(0, min(info_scroll, last))
                self.info.cursor = max(0, min(info_cursor, last))

    def _collapsed_path_at(self, li: Int) -> String:
        """The path whose diff placeholder is info row ``li``, or ``""``."""
        for collapsed_row_index in range(len(self._collapsed_rows)):
            if self._collapsed_rows[collapsed_row_index] == li:
                return self._collapsed_paths[collapsed_row_index]
        return String("")

    def _expand_commit_diff(mut self, li: Int) -> Bool:
        """Lay out in full the diff whose placeholder is info row ``li``.
        False when ``li`` isn't a placeholder. The panel rebuilds on the
        next ``_ensure_right_panels``, keeping its scroll and cursor."""
        var path = self._collapsed_path_at(li)
        if len(path.as_bytes()) == 0:
            return False
        self._expanded_paths.append(path^)
        self._keep_info_view = True
        self._right_key = String("")
        return True

    def _populate_commit_info(
        mut self, show_text: String, merged_log: String,
        mut registry: GrammarRegistry,
    ):
        """Render ``git show`` output into the info panel: commit
        metadata + message rendered as info rows, then each file's
        diff rendered through ``_populate_diff_panel`` so the same
        gutter + syntax-highlight treatment applies. The split point
        is the first ``diff --git`` line — everything before it is
        free-form metadata that is meant for humans, everything from
        it onward is a multi-file unified diff.

        ``merged_log`` is :func:`fetch_merged_commits` output for a merge
        commit (empty otherwise). It's inserted between the metadata and
        the diff, because "which commits came in with this merge" is the
        first question a merge row raises and the ``Merge:`` header line
        git prints answers it only in raw SHAs."""
        var parts = split_show_output(show_text)
        for line in split_lines_no_trailing(parts[0]):
            _emit_info(self.info, line)
        self._emit_merged_commits(merged_log)
        var diff_part = parts[1]
        if len(diff_part.as_bytes()) == 0:
            return
        # Walk per-file diff chunks and feed each one to the same
        # transform the unstaged/staged panels use.
        var changed = parse_unified_diff_files(diff_part)
        var diff_line_counts = List[Int]()
        var summary_rows = self._emit_commit_file_summary(changed, diff_line_counts)
        var budget = _COMMIT_DIFF_BUDGET
        var banner_w = 200
        # Highlight from the diff's own lines, not the full blobs: a
        # single click in the log can land on a commit that touched
        # dozens of large files, and fetching + tokenizing both blobs
        # for each one stalls the UI. The diff is already in hand, and
        # tokenizing it costs what the diff costs.
        for file_index in range(len(changed)):
            # Summary row -> where this file's diff starts, so a click
            # can scroll there.
            if summary_rows[file_index] >= 0:
                self.info.file_line[summary_rows[file_index]] = len(self.info.lines)
            var expanded = False
            for expanded_path_index in range(len(self._expanded_paths)):
                if self._expanded_paths[expanded_path_index] == changed[file_index].path:
                    expanded = True
                    break
            if not expanded:
                if diff_line_counts[file_index] > _COMMIT_FILE_DIFF_CAP \
                        or diff_line_counts[file_index] > budget:
                    self._emit_collapsed_diff(changed[file_index].path, banner_w)
                    continue
                budget -= diff_line_counts[file_index]
            _populate_diff_panel(
                self.info, realign_whitespace_changes(changed[file_index].diff),
                changed[file_index].path,
                String(""), String(""), banner_w, registry,
                sides_from_diff=True,
            )

    def _emit_collapsed_diff(mut self, path: String, banner_width: Int):
        """A diff left out of the layout: its banner, so the summary row
        still has somewhere to scroll to, and one row saying how to get
        it. The banner opens the file like a laid-out diff's does."""
        var banner_index = len(self.info.lines)
        _emit_filename_banner(self.info, path, banner_width)
        self.info.file_path[banner_index] = path
        self.info.file_line[banner_index] = 1
        _emit_blank(self.info)
        self._collapsed_rows.append(len(self.info.lines))
        self._collapsed_paths.append(path)
        _emit_row(
            self.info,
            String("  Large diff not shown. Double-click or Enter to show it."),
            _LINE_INFO, -1, String(""), 0,
        )
        _emit_blank(self.info)
        _emit_blank(self.info)

    def _emit_commit_file_summary(
        mut self, changed: List[ChangedFile], mut diff_line_counts: List[Int],
    ) -> List[Int]:
        """Emit a per-file overview (status letter, path, +added/-removed)
        ahead of a commit's diffs. Returns each file's summary row index;
        the caller fills in ``file_line`` with the row where that file's
        diff starts, and a click scrolls the panel there. These are the
        only ``_LINE_INFO`` rows with a path, which is how the click
        handler spots them. ``diff_line_counts`` gets each file's diff length in
        lines, which is what laying it out costs."""
        var out = List[Int]()
        if len(changed) == 0:
            return out^
        var rows = List[String]()
        var paths = List[String]()
        var total_add = 0
        var total_del = 0
        var width = 0
        for ref changed_file in changed:
            var path_width = display_columns(changed_file.path)
            if path_width > width:
                width = path_width
        for ref changed_file in changed:
            var summary = summarize_file_diff(changed_file.diff)
            diff_line_counts.append(summary.lines)
            var added = summary.added
            var removed = summary.removed
            var status = summary.status()
            total_add += added
            total_del += removed
            var pad = String("")
            for _ in range(width - display_columns(changed_file.path)):
                pad += " "
            rows.append(
                String("  ") + status + String("  ") + changed_file.path
                + pad + String("  +") + String(added)
                + String(" -") + String(removed)
            )
            paths.append(changed_file.path)
        _emit_info(self.info, String(""))
        var noun = String(" files") if len(changed) != 1 else String(" file")
        _emit_info(
            self.info,
            String(len(changed)) + noun + String(" changed, +")
            + String(total_add) + String(" -") + String(total_del),
        )
        for row_index in range(len(rows)):
            out.append(len(self.info.lines))
            _emit_row(
                self.info, rows[row_index].copy(), _LINE_INFO, -1, paths[row_index], 1,
            )
        _emit_info(self.info, String(""))
        return out^

    def _emit_merged_commits(mut self, merged_log: String):
        """Emit the "Merged commits" section for a merge commit.

        ``merged_log`` is :func:`fetch_merged_commits` output — two lines
        per commit (``<sha>  <date>  <author>`` then an indented subject)
        plus a blank separator. Continuation lines start with a space, so
        the commit count is the number of non-blank lines that don't."""
        if len(merged_log.as_bytes()) == 0:
            return
        var lines = split_lines_no_trailing(merged_log)
        var count = 0
        for ref line in lines:
            var bytes = line.as_bytes()
            if len(bytes) > 0 and bytes[0] != 0x20:
                count += 1
        if count == 0:
            return
        _emit_info(self.info, String(""))
        var plural = String(" commits:") if count != 1 else String(" commit:")
        _emit_info(
            self.info, String("Merged ") + String(count) + plural,
        )
        for ref line in lines:
            if len(line.as_bytes()) == 0:
                _emit_info(self.info, String(""))
            else:
                _emit_info(self.info, String("  ") + line)

    def _ensure_file_diffs(mut self):
        """Fetch the focused file's staged and unstaged diffs, once.

        Runs lazily, for the selected row only: one ``git diff`` per
        changed column, limited to the file. An untracked file is
        invisible to any ``git diff`` that walks the index, so its diff
        comes from ``git diff --no-index`` against ``/dev/null`` — the
        whole file as additions.

        The result is cached on the ``FileEntry`` so the line-level
        staging and discard paths (which read ``file.unstaged_diff``) and
        a repaint don't respawn git. ``_reload_files`` rebuilds
        ``self.files`` from scratch, which drops the cache exactly when
        the file's contents may have changed.

        When git returns nothing for an untracked file (an unreadable
        one, say) the probe re-runs on the next panel rebuild, which is
        bounded by the hint row ``_build_files_right_panels`` always
        emits: the panel is never empty, so ``_ensure_right_panels``
        won't rebuild until the selection actually moves."""
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            return
        if self.files[self.selected_file].diffs_loaded:
            return
        var file = self.files[self.selected_file]
        if file.is_untracked():
            if _untracked_size_over_limit(self.root, file.path) > 0:
                # Not diffed: see ``_UNTRACKED_DIFF_MAX_BYTES``. The panel
                # says so instead (``_build_files_right_panels``).
                self.files[self.selected_file].diffs_loaded = True
                return
            var text = compute_untracked_diff(self.root, file.path)
            if len(text.as_bytes()) == 0:
                return
            self.files[self.selected_file].unstaged_diff = \
                _file_chunk(text, file.path)
            self.files[self.selected_file].diffs_loaded = True
            return
        if Int(file.staged) != 0x20:
            self.files[self.selected_file].staged_diff = realign_whitespace_changes(
                _file_chunk(
                    compute_staged_diff(self.root, file.path, file.orig_path),
                    file.path,
                ),
            )
        if Int(file.worktree) != 0x20:
            self.files[self.selected_file].unstaged_diff = realign_whitespace_changes(
                _file_chunk(
                    compute_unstaged_diff(self.root, file.path, file.orig_path),
                    file.path,
                ),
            )
        self.files[self.selected_file].diffs_loaded = True

    def _build_files_right_panels(
        mut self, mut registry: GrammarRegistry,
    ):
        """Populate the unstaged + staged panels from the focused file's
        diffs (``_ensure_file_diffs``). An untracked file's is the whole
        file as additions; a hint row above it says the file isn't
        tracked yet.

        For syntax highlighting we hand ``_populate_diff_panel`` the
        full *after* text of each side: the worktree file for the
        unstaged side (read directly from disk — that *is* the after
        version) and the index blob for the staged side. Pulling the
        full file rather than just the diff body lets the tokenizer
        see scope context that ends or starts outside the visible
        hunks (block comments, triple-quoted strings, …)."""
        self._ensure_file_diffs()
        var file = self.files[self.selected_file]
        # Banner width is a hint only — the painter clips long banners
        # at the panel edge, so a generous fixed width keeps the dashes
        # filling the row at any panel size we render at.
        var banner_w = 200
        # Unstaged panel. The "after" side is the worktree file (read
        # from disk), the "before" side is the index blob (stage 0).
        # Either fetch may fail (untracked file → no index entry,
        # binary / missing file → no worktree text) — both gracefully
        # degrade to "no full-file highlights for that side".
        var untracked = file.is_untracked()
        if untracked:
            _emit_info(
                self.unstaged,
                String(" (untracked — press Space on the file to stage it)"),
            )
            var big = _untracked_size_over_limit(self.root, file.path)
            if big > 0:
                _emit_info(
                    self.unstaged,
                    String(" (") + String(big // (1024 * 1024))
                    + String(" MB — too large to show)"),
                )
        # The index blob is the unstaged side's *before* and the staged
        # side's *after* — the same ``git show :path``. Fetched at most
        # once per build: the spawn is the single most expensive thing
        # here (~9 ms, an order of magnitude over reading the worktree
        # file), and a file with changes in both columns used to pay it
        # twice.
        var index_text = String("")
        if len(file.unstaged_diff.as_bytes()) > 0 \
                or len(file.staged_diff.as_bytes()) > 0:
            index_text = fetch_blob_text(self.root, String(""), file.path)
        if len(file.unstaged_diff.as_bytes()) > 0:
            var after: String
            try:
                after = read_file(join_path(self.root, file.path))
            except:
                after = String("")
            _populate_diff_panel(
                self.unstaged, file.unstaged_diff, file.path,
                index_text, after, banner_w, registry,
            )
        elif not untracked:
            _emit_info(self.unstaged, String(" (no unstaged changes)"))
        # Staged panel. "After" is the index blob, "before" is HEAD.
        if len(file.staged_diff.as_bytes()) > 0:
            var before = fetch_blob_text(
                self.root, String("HEAD"), file.path,
            )
            _populate_diff_panel(
                self.staged, file.staged_diff, file.path,
                before, index_text, banner_w, registry,
            )
        else:
            _emit_info(self.staged, String(" (no staged changes)"))

    # --- paint ------------------------------------------------------------

    def paint(
        mut self, mut canvas: Canvas, container_bounds: Rect,
        mut registry: GrammarRegistry,
    ):
        if not self.active:
            return
        var bg          = Attr(YELLOW, EDITOR_BG)
        var border      = Attr(BORDER_FOCUS, EDITOR_BG)
        var title_attr  = Attr(BORDER_FOCUS, EDITOR_BG)
        var sep_attr    = Attr(BORDER_FOCUS, EDITOR_BG)
        var hint_attr   = Attr(BLACK,  LIGHT_GRAY)
        var list_attr   = Attr(YELLOW, EDITOR_BG)
        var list_dim    = Attr(EDITOR_FG, EDITOR_BG)
        var selected_attr    = Attr(BLACK,  YELLOW)
        var selection_inactive = Attr(BLACK, LIGHT_GRAY)
        var section_attr = Attr(WHITE, DARK_GRAY)
        var splitter_attr = Attr(EDITOR_FG, EDITOR_BG)
        var context_attr    = Attr(EDITOR_FG, EDITOR_BG)
        var header_attr = Attr(BORDER_FOCUS, EDITOR_BG)
        # The modal always covers the full screen — it intercepts every
        # input event, so a windowed mode wouldn't gain any interactive
        # surface area behind it.
        var bounds = container_bounds
        canvas.fill(bounds, String(" "), bg)
        canvas.draw_box(bounds, border, True)
        # Title row — framework helper enforces title bg = body bg.
        paint_window_title(
            canvas, bounds, String(" ") + self.title() + String(" "), title_attr, bg,
        )
        # Sub-title: the last successful op's one-liner while its flash is
        # live, else the git-unavailable banner, else the project root.
        var sub_y = bounds.a.y + 1
        var sub: String
        var sub_attr = list_dim
        if len(self.flash_message.as_bytes()) > 0:
            sub = String(" ") + self.flash_message
            sub_attr = Attr(LIGHT_GREEN, EDITOR_BG)
        elif len(self.status_message.as_bytes()) > 0:
            sub = String(" ") + self.status_message
        else:
            sub = String(" ") + self.root
        _ = canvas.put_text(
            Point(bounds.a.x + 1, sub_y), sub, sub_attr, bounds.b.x - 1,
        )
        # The dividers: sidebar | right, and between the panels.
        self._layout_splits(bounds)
        self._side_split.paint(canvas, sep_attr)
        var sidebar_width = self._sidebar_width(bounds)
        # Sidebar: three stacked panels with horizontal splitters between.
        # Section bodies paint first (they may not draw the header row
        # at all when collapsed); the framework dock paints titles +
        # chrome buttons on top so headers always win.
        var rows = self._pane_rows(bounds)
        var left = bounds.a.x + 1
        var right = bounds.a.x + sidebar_width - 1
        self._paint_section_body(
            canvas, left, right, rows[0], rows[1], _PANE_FILES,
            list_attr, selected_attr, selection_inactive, list_dim,
        )
        self._paint_section_body(
            canvas, left, right, rows[2], rows[3], _PANE_BRANCHES,
            list_attr, selected_attr, selection_inactive, list_dim,
        )
        if self.sidebar_dock.all_normal():
            self._files_split.paint(canvas, splitter_attr)
            self._branches_split.paint(canvas, splitter_attr)
        else:
            self._paint_horizontal_splitter(
                canvas, left, right, rows[0] + rows[1], splitter_attr,
            )
            self._paint_horizontal_splitter(
                canvas, left, right, rows[2] + rows[3], splitter_attr,
            )
        self._paint_section_body(
            canvas, left, right, rows[4], rows[5], _PANE_COMMITS,
            list_attr, selected_attr, selection_inactive, list_dim,
        )
        # Headers + chrome buttons. Pass the focused section's index so
        # the marker (``> ``) lights the right title.
        var focused_section: Int
        if self.focus == _PANE_FILES:
            focused_section = 0
        elif self.focus == _PANE_BRANCHES:
            focused_section = 1
        elif self.focus == _PANE_COMMITS:
            focused_section = 2
        else:
            focused_section = -1
        self.sidebar_dock.paint_headers(
            canvas, left, right + 1, rows, section_attr, focused_section,
        )
        # Right side: split (file mode) or single info panel.
        self._ensure_right_panels(
            registry, bounds, defer_while_moving=True,
        )
        self.unstaged.index_highlights()
        self.staged.index_highlights()
        self.info.index_highlights()
        self._paint_right_side(
            canvas, bounds,
            section_attr, splitter_attr,
            context_attr, header_attr,
        )
        for pane in range(len(self._bars)):
            var body = self._pane_body(pane, bounds)
            if body.is_empty():
                self._bars[pane].hide()
                continue
            var st = self._pane_scroll_state(pane)
            self._bars[pane].paint(canvas, body, st[0], st[1], border)
        # Bottom hint.
        var hint = String(" ")
        var hints = self.hints()
        for hint_index in range(len(hints)):
            if hint_index > 0:
                hint += String("  ")
            hint += hints[hint_index].keys + String(":") + hints[hint_index].label
        hint += String(" ")
        var hint_x = bounds.b.x - display_columns(hint) - 1
        if hint_x < bounds.a.x + 1:
            hint_x = bounds.a.x + 1
        _ = canvas.put_text(Point(hint_x, bounds.b.y - 1), hint, hint_attr)
        # Overlay last so it sits on top of everything else.
        if self.overlay != _OVERLAY_NONE:
            self._paint_overlay(canvas, bounds)
        # Async git-op popup (spinner + streaming output tail). Painted
        # after the overlay so the spinner survives a transient status
        # flash sitting on top of the modal — and so the popup is the
        # last thing the user sees while a slow commit/push grinds.
        if self.git_runner.is_active() and self.op_tests.report.reporting():
            # The hooks are running tests: show them, not a corner
            # spinner over output pre-commit won't print until it's done.
            self._paint_op_tests(canvas, bounds, True)
        else:
            if not (self.overlay == _OVERLAY_OUTPUT and self._output_shows_tests):
                self.op_tests.hide()
            self.git_runner.paint(canvas, bounds)

    def _follow_op_tests(mut self):
        """Copy the git op's test report into ``op_tests`` when it changed:
        the live one while the child runs, its final state once reaped
        (``InstallRunner.last_report``)."""
        var active = self.git_runner.is_active()
        ref report = self.git_runner.report if active \
            else self.git_runner.last_report
        if len(report.path.as_bytes()) == 0 or not report.reporting():
            return
        if report.path == self._op_tests_source \
                and report.version == self._op_tests_version:
            return
        var copy = report.copy()
        var new_run = copy.path != self._op_tests_source
        self._op_tests_source = copy.path.copy()
        self._op_tests_version = copy.version
        # Not ours to read or delete: the runner owns the file.
        copy.path = String("")
        if new_run:
            self.op_tests.show(copy^)
        else:
            self.op_tests.report = copy^

    def _op_tests_title(self, running: Bool) -> String:
        ref r = self.op_tests.report
        var t = String(" ") + self._git_op_label
        if running:
            t = t + String(" — running tests")
        elif not r.finished or r.exit_code != 0 or r.failed() > 0:
            t = t + String(" — tests failed")
        else:
            t = t + String(" — tests passed")
        return t + self.op_tests.title_suffix() + String(" ")

    def _paint_op_tests(
        mut self, mut canvas: Canvas, container_bounds: Rect, running: Bool,
    ):
        """The op's tests, full-screen in the output overlay's frame: the
        same results view as the Tests panel (progress, the tests, the
        selected one's detail). ``running`` while the hooks still run;
        after, the hint offers git's own output (Tab)."""
        var rect = self._output_overlay_rect(container_bounds)
        if rect.width() < 12 or rect.height() < 5:
            self.op_tests.hide()
            return
        var frame = Attr(BLACK, LIGHT_GRAY)
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), frame)
        painter.draw_box(canvas, rect, frame, False)
        paint_window_title_at(
            canvas, Point(rect.a.x + 1, rect.a.y),
            self._op_tests_title(running), frame, frame,
        )
        var body = Rect(rect.a.x + 1, rect.a.y + 1, rect.b.x - 1, rect.b.y - 1)
        var finished = self.op_tests.report.finished
        var exit_code = self.op_tests.report.exit_code
        self.op_tests.paint(
            canvas, body, Attr(WHITE, PANE_BG), canvas.font, running, True,
            not running and finished, exit_code,
        )
        var hint: String
        if running:
            hint = String(" git is running the hooks ")
        else:
            hint = String(
                " Up/Down: test   Enter: open   Tab: git output   ESC: close "
            )
        var hint_x = rect.b.x - display_columns(hint) - 1
        if hint_x < rect.a.x + 1:
            hint_x = rect.a.x + 1
        _ = painter.put_text(canvas, Point(hint_x, rect.b.y - 1), hint, frame)

    def _open_op_test_link(mut self):
        """Act on the test or link the results view was asked to open: a
        URL goes to the browser, a file opens at its line."""
        var link = self.op_tests.take_link()
        guard case .some(l) = link else:
            return
        if l.is_url:
            self.pending_open_url = l.path
        else:
            _ = self._try_submit_jump(l.path, max(l.line, 1))

    def _paint_overlay(mut self, mut canvas: Canvas, container_bounds: Rect):
        """Render the active overlay (commit prompt / confirmation /
        status flash) as a small drop-shadowed box centered on the
        modal area. Every write is bound to the overlay's clip via a
        Painter so an over-long status message (or a wide commit
        title) can't bleed out onto the underlying modal.

        ``_OVERLAY_OUTPUT`` is the exception — a git log needs room, so it
        gets the whole modal area and its own scrollback rather than a
        centered box."""
        if self.overlay == _OVERLAY_OUTPUT and self._output_shows_tests:
            self._paint_op_tests(canvas, container_bounds, False)
            return
        if self.overlay == _OVERLAY_OUTPUT:
            self._paint_output_overlay(canvas, container_bounds)
            return
        var border = Attr(BLACK, LIGHT_GRAY)
        var body   = Attr(BLACK, LIGHT_GRAY)
        # No success color here: the only status box this paints is a
        # failure (successes flash on the sub-title row instead).
        var err_attr  = Attr(WHITE, LIGHT_RED)
        # Box geometry — 64 cols wide, 5 rows tall by default; clamps
        # to the modal area on tiny terminals.
        var max_w = container_bounds.width() - 4
        var box_w = 64 if max_w >= 64 else max_w
        if box_w < 24:
            box_w = 24
        # The merge-style choice needs room for two labeled options with a
        # consequence line each — a bare ``[m] / [r]`` hint row would put
        # the whole point of asking (what each answer does to the history)
        # off screen. Clamped so a short terminal still gets a box that
        # fits, at which point paint just runs out of rows to fill.
        var box_h = 5
        if self.overlay == _OVERLAY_MERGE_CHOICE:
            box_h = 9
            var max_h = container_bounds.height() - 2
            if box_h > max_h:
                box_h = max_h if max_h >= 5 else 5
        # The message editor needs real room: a commit body is the point,
        # so give it 12 rows (≈8 of text) and shrink only when the
        # terminal can't spare them.
        if self.overlay == _OVERLAY_EDIT_MSG:
            box_h = 14
            var max_h2 = container_bounds.height() - 2
            if box_h > max_h2:
                box_h = max_h2 if max_h2 >= 7 else 7
        if self.overlay == _OVERLAY_REMOTE_PICK:
            # One row per remote (capped; the list scrolls), a blank row
            # and the hint row, inside the border.
            box_h = min(len(self._remotes), _REMOTE_PICK_MAX_ROWS) + 4
        var box_x = container_bounds.a.x + (container_bounds.width() - box_w) // 2
        var box_y = container_bounds.a.y + (container_bounds.height() - box_h) // 2
        var rect = Rect(box_x, box_y, box_x + box_w, box_y + box_h)
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), body)
        painter.draw_box(canvas, rect, border, False)
        var title: String
        var prompt_text: String
        if self.overlay == _OVERLAY_COMMIT:
            title = String(" Commit ")
            prompt_text = String("message: ")
        elif self.overlay == _OVERLAY_EDIT_MSG:
            title = String(" Edit message ") + self._reword_sha + String(" ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_AMEND_CONFIRM:
            title = String(" Amend ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_REVERT_CONFIRM:
            title = String(" Revert ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_DISCARD_LINE_CONFIRM:
            title = String(" Discard ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_DELETE_BRANCH_CONFIRM:
            title = String(" Delete branch ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_DELETE_REMOTE_TYPED:
            title = String(" Delete remote branch ")
            prompt_text = String("type ") \
                + self._remote_delete_prefix() + String(": ")
        elif self.overlay == _OVERLAY_MERGE_CHOICE:
            title = String(" Merge branch ")
            prompt_text = String("")
        elif self.overlay == _OVERLAY_REMOTE_PICK:
            title = String(" Push ") + self._current_branch_name() \
                + String(" to remote ")
            prompt_text = String("")
        else:
            title = String(" Status ")
            prompt_text = String("")
        _ = painter.put_text(canvas, Point(box_x + 2, box_y), title, border)
        # Body text region — one cell of padding inside the border on
        # all sides. Nested painter so the children can't accidentally
        # write into the box border.
        var body_rect = Rect(box_x + 1, box_y + 1, box_x + box_w - 1, box_y + box_h - 1)
        var body_p = painter.sub(body_rect)
        if self.overlay == _OVERLAY_COMMIT:
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + 2), prompt_text, body,
            )
            var input_x = box_x + 2 + display_columns(prompt_text)
            var input_rect = Rect(
                input_x, box_y + 2, box_x + box_w - 1, box_y + 3,
            )
            self.overlay_input.paint(canvas, input_rect, True)
            var hint = String("Enter: commit   ESC: cancel")
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + box_h - 2), hint, body,
            )
            return
        if self.overlay == _OVERLAY_EDIT_MSG:
            self._paint_edit_msg(canvas, body_p, box_x, box_y, box_w, box_h, body)
            return
        if self.overlay == _OVERLAY_DELETE_REMOTE_TYPED:
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + 1), self.overlay_message, body,
            )
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + 2), prompt_text, body,
            )
            var typed_x = box_x + 2 + display_columns(prompt_text)
            self.overlay_input.paint(
                canvas, Rect(typed_x, box_y + 2, box_x + box_w - 1, box_y + 3), True,
            )
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + box_h - 2),
                String("Enter: delete   ESC: cancel"), body,
            )
            return
        if self.overlay == _OVERLAY_STATUS:
            # Failure-only: successes report through ``flash_message`` on
            # the sub-title row and never open this box.
            body_p.fill(
                canvas, Rect(box_x + 1, box_y + 2, box_x + box_w - 1, box_y + 3),
                String(" "), err_attr,
            )
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + 2), self.overlay_message, err_attr,
            )
            var hint = String("Press any key to dismiss")
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + box_h - 2), hint, body,
            )
            return
        if self.overlay == _OVERLAY_MERGE_CHOICE:
            self._paint_merge_choice(
                canvas, body_p, box_x, box_y, box_h, body,
            )
            return
        if self.overlay == _OVERLAY_REMOTE_PICK:
            var list_rect = Rect(
                box_x + 2, box_y + 1, box_x + box_w - 2, box_y + box_h - 3,
            )
            self._remote_list_rect = list_rect
            self._remote_scroll = clamp_list_scroll(
                self._remote_scroll, self._remote_selection, -1,
                list_rect.height(), len(self._remotes),
            )
            var rows = List[String]()
            for remote_index in range(
                self._remote_scroll,
                min(self._remote_scroll + list_rect.height(), len(self._remotes)),
            ):
                rows.append(self._remotes[remote_index])
            var list_bg = Attr(BLACK, CYAN)
            body_p.fill(canvas, list_rect, String(" "), list_bg)
            paint_list_rows(
                canvas, body_p, list_rect, self._remote_scroll, rows,
                self._remote_selection, True, list_bg,
            )
            _ = body_p.put_text(
                canvas, Point(box_x + 2, box_y + box_h - 2),
                String("Type to jump  Enter: push  ESC: cancel"), body,
            )
            return
        # Confirmation overlays.
        _ = body_p.put_text(
            canvas, Point(box_x + 2, box_y + 1), self.overlay_message, body,
        )
        var hint = String("Enter: ") + self.overlay_action \
            + String("   ESC: cancel")
        _ = body_p.put_text(
            canvas, Point(box_x + 2, box_y + box_h - 2), hint, body,
        )

    def _handle_edit_msg_mouse(
        mut self, event: Event, container_bounds: Rect,
    ):
        """Route a click inside the message editor: the Save button first,
        then click-to-position in the text area. The caller swallows the
        event either way, so a click on the box chrome does nothing rather
        than falling through to the list underneath."""
        if self._reword_save_button.handle_mouse(event) == BUTTON_FIRED:
            self._submit_reword()
            return
        _ = self.overlay_editor.handle_mouse(
            event, self._reword_area_rect,
        )

    def _paint_edit_msg(
        mut self, mut canvas: Canvas, mut body_p: Painter,
        box_x: Int, box_y: Int, box_w: Int, box_h: Int, body: Attr,
    ):
        """Body of the commit-message editor: a multi-row input strip with
        a Save button under it.

        The button carries its own shortcut (``Save  ⌘/Ctrl+↵``) because a
        multi-line editor takes Enter for newlines — so the one key the
        user would reach for first isn't the one that submits, and a hint
        row alone is easy to miss. Cancel isn't a button: ESC already
        closes every overlay in this view, and the hint row says so.

        Takes ``mut self`` because the text area tracks its own scroll
        offsets and the button latches presses across paints.
        """
        var last_row = box_y + box_h - 2      # hint row
        # Text area fills everything between the top padding and the
        # button row, so a taller box just means more visible message.
        var area_top = box_y + 2
        var area_bottom = last_row - 2
        if area_bottom <= area_top:
            area_bottom = area_top + 1
        var area_rect = Rect(box_x + 2, area_top, box_x + box_w - 2, area_bottom)
        self._reword_area_rect = area_rect
        self.overlay_editor.paint(canvas, area_rect, True)
        # Save button, right-aligned on the row above the hint.
        var button_y = area_bottom
        var button_x = box_x + box_w - 2 - self._reword_save_button.total_width()
        self._reword_save_button.move_to(button_x, button_y)
        paint_shadow_button(
            canvas, self._reword_save_button, Attr(BLACK, LIGHT_GREEN), body.bg,
            box_x + box_w - 1,
        )
        # What the edit will actually do — an amend of the tip and a
        # replay of everything above an older commit are different enough
        # that the user should see which one they're about to get.
        var what: String
        if self._reword_is_head:
            what = String("amends ") + self._reword_sha
        else:
            what = String("rewrites ") + self._reword_sha \
                + String(" and replays above it")
        # Shares its row with the button, so it's only drawn when it
        # actually fits beside it — the box clamps to 24 columns on a
        # narrow terminal, where this would otherwise run underneath.
        if box_x + 2 + display_columns(what) < button_x - 1:
            _ = body_p.put_text(canvas, Point(box_x + 2, button_y), what, body)
        # Save's chord lives on the button face, so the hint row only has
        # to cover the way out.
        var hint = String("ESC: cancel")
        _ = body_p.put_text(canvas, Point(box_x + 2, box_y + box_h - 2), hint, body)

    def _paint_merge_choice(
        self, mut canvas: Canvas, mut body_p: Painter,
        box_x: Int, box_y: Int, box_h: Int, body: Attr,
    ):
        """Body of the merge-style choice box: the question, the two
        answers with what each does to the history, and the escape hatch.

        Rows are emitted top-down and anything that would land on or below
        the hint row is dropped, so a terminal too short for the full box
        loses the explanatory second lines rather than painting over its
        own border. The two hotkey markers are tinted so the answer keys
        are findable without reading the sentence.

        The rebase line names the branch that will be *rewritten*, which
        depends on which side is the main line — see
        ``_confirm_merge_rebase``. Getting that sentence backwards is the
        whole reason someone would pick this answer by mistake, so it
        follows the real direction rather than describing one of them."""
        var key_attr = Attr(LIGHT_RED, body.bg)
        var selected = self._git_merge_branch.copy()
        var current = self._current_branch_name()
        # Selected is the main line → we rewrite *current* onto it.
        var moves_current = self._merge_branch_is_main
        var last_row = box_y + box_h - 2      # the hint row; body stops above it
        var y = box_y + 1
        _ = body_p.put_text(canvas, Point(box_x + 2, y), self.overlay_message, body)
        y += 2
        # ``[m] label`` in two writes so only the bracketed key is tinted.
        if y < last_row:
            _ = body_p.put_text(canvas, Point(box_x + 2, y), String("[m]"), key_attr)
            _ = body_p.put_text(
                canvas, Point(box_x + 6, y),
                String("merge commit — keep both histories"), body,
            )
            y += 1
        if y < last_row:
            _ = body_p.put_text(
                canvas, Point(box_x + 6, y),
                String("and record the merge (git merge --no-ff)"), body,
            )
            y += 1
        if y < last_row:
            _ = body_p.put_text(canvas, Point(box_x + 2, y), String("[r]"), key_attr)
            _ = body_p.put_text(
                canvas, Point(box_x + 6, y),
                String("straight history — no merge commit;"), body,
            )
            y += 1
        if y < last_row:
            # Whichever branch this names is the one whose commits get
            # new SHAs. It used to say "replays <current> onto <selected>"
            # unconditionally, which is backwards for the three-command
            # shape and was the sentence most likely to be trusted.
            var replayed = current if moves_current else selected
            var base = selected if moves_current else current
            _ = body_p.put_text(
                canvas, Point(box_x + 6, y),
                String("replays ") + replayed + String(" onto ") + base
                + String(" (git rebase)"), body,
            )
        _ = body_p.put_text(
            canvas, Point(box_x + 2, last_row),
            String("[m] merge commit   [r] straight   ESC: cancel"), body,
        )

    def _output_overlay_rect(self, container_bounds: Rect) -> Rect:
        """Where the full-screen output log lives: the modal area inset by
        two columns / one row, matching the promoted spinner's frame so the
        log doesn't jump when the child reaps and we take over drawing it."""
        return Rect(
            container_bounds.a.x + 2, container_bounds.a.y + 1,
            container_bounds.b.x - 2, container_bounds.b.y - 1,
        )

    def _ensure_overlay_lines(mut self):
        if not self._overlay_lines_valid:
            self._overlay_lines = split_lines(self.overlay_output)
            self._overlay_lines_valid = True

    def _paint_output_overlay(
        mut self, mut canvas: Canvas, container_bounds: Rect,
    ):
        """Full-screen scrollback of one git op's output.

        Clamps ``overlay_output_scroll`` here rather than in the key
        handler: paint is the only place that knows the viewport height,
        and the overlay opens with the scroll deliberately over-large to
        mean "start at the bottom".

        Also rebuilds ``_output_links`` — the URL spans the click
        hit-test reads — for the same reason: which rows are on screen
        is only settled once the clamp above has run."""
        self._output_links = List[OutputLink]()
        var rect = self._output_overlay_rect(container_bounds)
        if rect.width() < 8 or rect.height() < 4:
            return
        var frame = Attr(BLACK, LIGHT_GRAY)
        var text_attr = Attr(BLACK, LIGHT_GRAY)
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), frame)
        painter.draw_box(canvas, rect, frame, False)
        var title = String(" ") + self._git_op_label + String(" output ")
        if len(self._git_op_label.as_bytes()) == 0:
            title = String(" git output ")
        paint_window_title_at(
            canvas, Point(rect.a.x + 1, rect.a.y), title, frame, frame,
        )
        # Lent out of ``self`` for the paint (the loop below writes
        # ``_output_links``) and handed back at the end.
        self._ensure_overlay_lines()
        var lines = List[String]()
        swap(lines, self._overlay_lines)
        var view_h = rect.height() - 2
        var max_scroll = len(lines) - view_h
        if max_scroll < 0:
            max_scroll = 0
        if self.overlay_output_scroll > max_scroll:
            self.overlay_output_scroll = max_scroll
        if self.overlay_output_scroll < 0:
            self.overlay_output_scroll = 0
        # Body rows, each scanned for ``http(s)://`` spans that are
        # stamped underlined-blue over the text already painted (an
        # attr-only write, so the glyphs stay put) and recorded for the
        # click hit-test. The overlay doesn't scroll horizontally, so a
        # cell offset into the line is a screen column plus ``body_x``.
        var body_x = rect.a.x + 2
        var x_max = rect.b.x
        var link_attr = Attr(LIGHT_BLUE, LIGHT_GRAY, STYLE_UNDERLINE)
        for visible_row in range(view_h):
            var index = self.overlay_output_scroll + visible_row
            if index >= len(lines):
                break
            var y = rect.a.y + 1 + visible_row
            _ = painter.put_text(canvas, Point(body_x, y), lines[index], text_attr)
            var hits = extract_url_links(lines[index])
            for hit_index in range(len(hits)):
                var x0 = body_x + hits[hit_index].cell_start
                var x1 = body_x + hits[hit_index].cell_end
                if x0 >= x_max:
                    continue
                if x1 > x_max:
                    x1 = x_max
                for x in range(x0, x1):
                    painter.set_attr(canvas, x, y, link_attr)
                self._output_links.append(
                    OutputLink(y, x0, x1, hits[hit_index].path, -1, True)
                )
        var hint = String(" Up/Down/PgUp/PgDn: scroll   ESC / Enter: close ")
        if self.op_tests.report.reporting():
            hint = String(
                " Up/Down/PgUp/PgDn: scroll   Tab: tests   ESC / Enter: close "
            )
        var hint_x = rect.b.x - display_columns(hint) - 1
        if hint_x < rect.a.x + 1:
            hint_x = rect.a.x + 1
        _ = painter.put_text(
            canvas, Point(hint_x, rect.b.y - 1), hint, frame,
        )
        swap(lines, self._overlay_lines)

    def _handle_output_overlay_mouse(mut self, event: Event):
        """Open the URL under a click in the full-screen output log.

        Spans come from the last paint (``_output_links``), so they're
        already in absolute screen coordinates and already clipped to the
        overlay. Guarded to the first press of a click so a double-click
        can't launch two browser tabs — same rule as the info panel."""
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed \
                or event.motion or Int(event.click_count) >= 2:
            return
        var li = link_at(self._output_links, event.pos)
        if li >= 0:
            self.pending_open_url = self._output_links[li].path

    def _scroll_output_overlay(mut self, delta: Int):
        """Move the log viewport. The clamp lives in paint (which knows the
        height); here we only refuse to go negative."""
        self.overlay_output_scroll += delta
        if self.overlay_output_scroll < 0:
            self.overlay_output_scroll = 0

    def _paint_horizontal_splitter(
        self, mut canvas: Canvas, left: Int, right: Int, y: Int,
        attr: Attr,
    ):
        if right < left:
            return
        for x in range(left, right + 1):
            canvas.set(x, y, Cell(String("─"), attr, 1))

    def _paint_section_body(
        self, mut canvas: Canvas,
        left: Int, right: Int, top: Int, height: Int, pane: Int,
        list_attr: Attr, selection_active: Attr,
        selection_inactive: Attr, dim_attr: Attr,
    ):
        """Paint a sidebar section's *body* only — the header row is
        owned by the framework dock (``DockedPanelStack.paint_headers``).
        Skipped entirely when the section is collapsed to header-only
        (height <= 1)."""
        if right <= left or height <= 1:
            return
        var body_top = top + 1
        var body_h = height - 1
        if body_h <= 0:
            return
        var is_focused = (self.focus == pane)
        if pane == _PANE_FILES:
            self._paint_files(
                canvas, left, right, body_top, body_h, is_focused,
                list_attr, selection_active, selection_inactive, dim_attr,
            )
        elif pane == _PANE_BRANCHES:
            self._paint_branches(
                canvas, left, right, body_top, body_h, is_focused,
                list_attr, selection_active, selection_inactive, dim_attr,
            )
        else:
            self._paint_commits(
                canvas, left, right, body_top, body_h, is_focused,
                list_attr, selection_active, selection_inactive, dim_attr,
            )

    def _row_attr(
        self, is_selected: Bool, is_focused: Bool,
        list_attr: Attr, selection_active: Attr, selection_inactive: Attr,
    ) -> Attr:
        if not is_selected:
            return list_attr
        return selection_active if is_focused else selection_inactive

    def _paint_truncated(
        self, mut canvas: Canvas, x: Int, y: Int, right_end: Int,
        text: String, attr: Attr,
    ):
        """Left-truncate ``text`` so it fits in ``[x, right_end)``,
        marking truncation with a leading ``…`` so the basename / sha
        / subject end stays visible."""
        var avail = right_end - x
        if avail <= 0:
            return
        if display_columns(text) <= avail:
            _ = canvas.put_text(Point(x, y), text, attr, right_end)
            return
        canvas.set(x, y, Cell(String("…"), attr, 1))
        # The ellipsis took one column; fit the codepoint-aligned tail of
        # ``text`` into the remaining ``avail - 1`` columns.
        _ = canvas.put_text(
            Point(x + 1, y),
            tail_to_columns(text, avail - 1),
            attr, right_end,
        )

    def _paint_files(
        self, mut canvas: Canvas,
        left: Int, right: Int, top: Int, height: Int, is_focused: Bool,
        list_attr: Attr, selection_active: Attr, selection_inactive: Attr,
        dim_attr: Attr,
    ):
        if len(self.files) == 0:
            _ = canvas.put_text(
                Point(left + 1, top), String("(no modified files)"),
                dim_attr, right + 1,
            )
            return
        # Per-column status colors. Selected rows always use the row attr
        # so the selection bar reads as one block (same trick as the
        # commits pane). Untracked entries (XY == "??") show ``?`` in both
        # columns, colored like any other status (green, then red); the name
        # stays normal so the eye picks up "this is new" without losing it.
        #
        # Rows come from ``file_rows`` (tree view): the X/Y status chars
        # stay pinned at the left edge so the columns scan vertically,
        # the name field starts after them and indents two cells per
        # tree level. Directory rows have no status — just the dimmed
        # component name — and no selection (they aren't files).
        var staged_attr   = Attr(LIGHT_GREEN, EDITOR_BG)
        var unstaged_attr = Attr(LIGHT_RED, EDITOR_BG)
        for visible_row in range(height):
            var row_index = self.scroll_files + visible_row
            if row_index >= len(self.file_rows):
                break
            var y = top + visible_row
            var row = self.file_rows[row_index]
            var stop = right + 1
            var name_x = left + 4 + 2 * row.indent
            if row.file_index < 0:
                canvas.fill(
                    Rect(left, y, right + 1, y + 1), String(" "),
                    list_attr,
                )
                self._paint_truncated(
                    canvas, name_x, y, stop, row.label, dim_attr,
                )
                continue
            var is_selected = (row.file_index == self.selected_file)
            var row_attr = self._row_attr(
                is_selected, is_focused, list_attr, selection_active, selection_inactive,
            )
            canvas.fill(
                Rect(left, y, right + 1, y + 1), String(" "), row_attr,
            )
            var file = self.files[row.file_index]
            var x = left + 1
            # Two status chars: X (staged column, green) then Y
            # (worktree column, red). Spaces stay invisible against the
            # row background.
            var x_char = _byte_to_string(file.staged)
            var y_char = _byte_to_string(file.worktree)
            var x_attr = row_attr if is_selected else staged_attr
            var y_attr = row_attr if is_selected else unstaged_attr
            x += canvas.put_text(Point(x, y), x_char, x_attr, stop)
            if x >= stop: continue
            x += canvas.put_text(Point(x, y), y_char, y_attr, stop)
            if x >= stop: continue
            self._paint_truncated(
                canvas, name_x, y, stop, row.label, row_attr,
            )

    def _paint_branches(
        self, mut canvas: Canvas,
        left: Int, right: Int, top: Int, height: Int, is_focused: Bool,
        list_attr: Attr, selection_active: Attr, selection_inactive: Attr,
        dim_attr: Attr,
    ):
        if len(self.branches) == 0:
            _ = canvas.put_text(
                Point(left + 1, top), String("(no branches)"),
                dim_attr, right + 1,
            )
            return
        # One wall-clock reading for the whole pane, so every row's age is
        # measured against the same "now" and the column can't disagree
        # with itself mid-paint.
        var now = wall_clock_ms() // 1000
        # One right-aligned gutter carries *either* the age or the ``*``,
        # never both: the age answers "which branch do I want to switch
        # to", and you're already on the current one. Sizing the gutter
        # from the other branches' ages only is what keeps it narrow —
        # the current row contributes a single ``*``.
        #
        # Width comes from the whole list rather than the visible window,
        # so the name column doesn't shift sideways as the pane scrolls.
        var gutter_w = 1
        if now > 0:
            for ref branch in self.branches:
                if branch.is_current or branch.committer_unix <= 0:
                    continue
                var width = display_columns(format_age(now - branch.committer_unix))
                if width > gutter_w:
                    gutter_w = width
        # Gutter spans ``[left + 1, left + 1 + gutter_w)``, then one space,
        # then the name.
        var name_x = left + 2 + gutter_w
        # On a pane too narrow to leave the name real room, drop the gutter
        # entirely and give every column to the name — that's what the row
        # is for. The ``*`` goes back to a bare prefix so the current branch
        # is still identifiable.
        var narrow = name_x + 4 > right
        for visible_row in range(height):
            var index = self.scroll_branches + visible_row
            if index >= len(self.branches):
                break
            var y = top + visible_row
            var is_selected = (index == self.selected_branch)
            var attr = self._row_attr(
                is_selected, is_focused, list_attr, selection_active, selection_inactive,
            )
            canvas.fill(
                Rect(left, y, right + 1, y + 1), String(" "), attr,
            )
            var branch_info = self.branches[index]
            # Remote-tracking rows are faded: dark gray text, kept on the
            # selection bar too (over the bar's background) so the row
            # still reads as remote while it's the one being acted on.
            var name_attr = attr
            if branch_info.is_remote():
                name_attr = Attr(DARK_GRAY, attr.bg)
            if narrow:
                self._paint_truncated(
                    canvas, left + 1, y, right + 1,
                    (String("* ") if branch_info.is_current else String("  "))
                    + branch_info.name,
                    name_attr,
                )
                continue
            # ``*`` in the row's own color (it's identity); the age dim,
            # since it's context — except on the selected row, where it
            # takes the selection bar so the bar reads as one block.
            var gutter = String("*")
            var gutter_attr = attr
            if not branch_info.is_current:
                if branch_info.committer_unix <= 0:
                    gutter = String("")
                else:
                    gutter = format_age(now - branch_info.committer_unix)
                    gutter_attr = attr if is_selected else dim_attr.with_bg(attr.bg)
            if len(gutter.as_bytes()) > 0:
                _ = canvas.put_text(
                    Point(name_x - 1 - display_columns(gutter), y), gutter,
                    gutter_attr, right + 1,
                )
            self._paint_truncated(
                canvas, name_x, y, right + 1, branch_info.name, name_attr,
            )

    def _paint_commits(
        self, mut canvas: Canvas,
        left: Int, right: Int, top: Int, height: Int, is_focused: Bool,
        list_attr: Attr, selection_active: Attr, selection_inactive: Attr,
        dim_attr: Attr,
    ):
        if len(self.commits) == 0:
            _ = canvas.put_text(
                Point(left + 1, top), String("(no commits)"),
                dim_attr, right + 1,
            )
            return
        # Per-segment colors (only used when the row isn't selected; on
        # the selection the row attr wins so the selection bar reads as
        # one continuous block — the same way git log's ``--color`` is
        # suppressed inside lazygit's selection highlight). The SHA
        # itself is green for commits that have been pushed to a remote
        # and red for commits that only exist locally — at-a-glance
        # signal of "what would I lose if this branch went away."
        #
        # The SHA tint alone is too easy to miss, and it disappears
        # entirely on the selected row (where ``row_attr`` overrides every
        # segment). So unpushed commits also carry a leading ``↑`` glyph,
        # painted on every row including the selected one: a shape reads
        # against the selection bar where a color can't. ``↑`` matches the
        # status-bar "unpushed" indicator.
        var sha_pushed   = Attr(LIGHT_GREEN, EDITOR_BG)
        var sha_local    = Attr(LIGHT_RED, EDITOR_BG)
        var subject_attr = Attr(EDITOR_FG, EDITOR_BG)
        # Tags get their own color, sitting between the SHA and the
        # author — yellow, matching git's default tag decoration.
        var tag_attr     = Attr(LIGHT_YELLOW, EDITOR_BG)
        for visible_row in range(height):
            var index = self.scroll_commits + visible_row
            if index >= len(self.commits):
                break
            var y = top + visible_row
            var is_selected = (index == self.selected_commit)
            var row_attr = self._row_attr(
                is_selected, is_focused, list_attr, selection_active, selection_inactive,
            )
            canvas.fill(
                Rect(left, y, right + 1, y + 1), String(" "), row_attr,
            )
            var commit = self.commits[index]
            var seg_sha    = sha_pushed if commit.is_pushed else sha_local
            # Per-committer color so the same author's rows stand out down
            # the log.
            var seg_author = Attr(_author_color(commit.author), EDITOR_BG)
            var seg_tags   = tag_attr
            var subject_segment   = subject_attr
            if is_selected:
                # On the selected row, keep the *foreground* color coding —
                # the sha's pushed/unpushed tint and the per-author color —
                # and only adopt the selection bar's background. Flattening
                # every segment to black would hide exactly the signal the
                # user is acting on. The subject carries no coding, so it
                # takes the selection fg (black) where it reads best.
                var selected_bg = row_attr.bg
                seg_sha = seg_sha.with_bg(selected_bg)
                seg_author = seg_author.with_bg(selected_bg)
                seg_tags = seg_tags.with_bg(selected_bg)
                subject_segment = row_attr
            # Layout: ``<sha> <AB> <subject>`` painted in three
            # passes; each ``put_text`` clips at ``right + 1`` so a
            # segment that runs out of room is hard-cut at the edge
            # and the next segment simply doesn't paint. ``put_text``
            # returns columns advanced, which is what we use to walk
            # the cursor forward — codepoint width, not byte width.
            var x = left + 1
            var stop = right + 1
            # Unpushed marker, always painted (even on the selected row). A
            # space for pushed commits keeps the SHA column aligned. On the
            # selected row it keeps its red tint over the selection bg.
            var mark = String(" ") if commit.is_pushed else String("↑")
            var mark_attr = sha_local.with_bg(row_attr.bg) if is_selected else sha_local
            x += canvas.put_text(Point(x, y), mark, mark_attr, stop)
            if x >= stop: continue
            x += canvas.put_text(
                Point(x, y), commit.short_sha, seg_sha, stop,
            )
            if x >= stop: continue
            x += canvas.put_text(Point(x, y), String(" "), row_attr, stop)
            if x >= stop: continue
            x += canvas.put_text(
                Point(x, y), _author_abbrev(commit.author), seg_author, stop,
            )
            if x >= stop: continue
            # Tags, in their own color, between the author and the subject.
            if len(commit.tags.as_bytes()) > 0:
                x += canvas.put_text(Point(x, y), String(" "), row_attr, stop)
                if x >= stop: continue
                x += canvas.put_text(Point(x, y), commit.tags, seg_tags, stop)
                if x >= stop: continue
            x += canvas.put_text(Point(x, y), String(" "), row_attr, stop)
            if x >= stop: continue
            _ = canvas.put_text(
                Point(x, y), commit.subject, subject_segment, stop,
            )

    def _paint_right_side(
        mut self, mut canvas: Canvas, container_bounds: Rect,
        section_attr: Attr, splitter_attr: Attr,
        context_attr: Attr, header_attr: Attr,
    ):
        var top = self._list_top(container_bounds)
        var bottom = self._list_bottom(container_bounds)
        var left = self._diff_left(container_bounds)
        # ``_diff_right`` historically returned the border column itself
        # (``container_bounds.b.x - 1``). The panels and splitters then used ``+1``
        # tricks that ended up writing one cell *past* the content area
        # — straight onto the modal's right border. Treat ``right_end``
        # as the panel's exclusive right edge instead, anchored one cell
        # short of the border so the Painter clip naturally protects the
        # frame.
        var right_end = self._diff_right(container_bounds)
        if right_end <= left:
            return
        var driving = self._driving_pane()
        if driving == _PANE_FILES:
            var panes = self._right_panes(container_bounds)
            self._paint_panel_with_header(
                canvas,
                Rect(left, panes[0], right_end, panes[0] + panes[1]),
                String("Unstaged"), _PANE_RIGHT_UNSTAGED,
                self.unstaged,
                section_attr,
                context_attr, header_attr,
            )
            self._unstaged_split.paint(canvas, splitter_attr)
            self._paint_panel_with_header(
                canvas,
                Rect(left, panes[2], right_end, panes[2] + panes[3]),
                String("Staged"), _PANE_RIGHT_STAGED,
                self.staged,
                section_attr,
                context_attr, header_attr,
            )
            return
        # Branch / commit info — single panel filling the right side.
        var info_title: String
        if driving == _PANE_BRANCHES:
            info_title = String("Branch log")
        else:
            info_title = String("Commit details")
        self._paint_panel_with_header(
            canvas,
            Rect(left, top, right_end, bottom),
            info_title, _PANE_RIGHT_INFO,
            self.info,
            section_attr,
            context_attr, header_attr,
        )

    def _paint_panel_with_header(
        self, mut canvas: Canvas,
        area: Rect,
        title: String, pane: Int,
        panel: RightPanel,
        section_attr: Attr,
        context_attr: Attr, header_attr: Attr,
    ):
        # Bind every write to ``area`` via a Painter — a long diff line
        # or an over-wide title can't bleed into the neighbor panel,
        # the splitter row, or off-screen. Children paint without
        # needing to thread a clip arg through every primitive call.
        if area.width() < 1 or area.height() < 1:
            return
        var painter = Painter(area)
        var header_rect = Rect(
            area.a.x, area.a.y, area.b.x, area.a.y + 1,
        )
        painter.fill(canvas, header_rect, String(" "), section_attr)
        var marker = String("> ") if self.focus == pane else String("  ")
        _ = painter.put_text(
            canvas, Point(area.a.x, area.a.y),
            marker + title, section_attr,
        )
        if area.height() <= 1:
            return
        var body_rect = Rect(
            area.a.x, area.a.y + 1, area.b.x, area.b.y,
        )
        self._paint_panel_body(
            canvas, body_rect, pane, panel,
            context_attr, header_attr,
        )

    def _paint_panel_body(
        self, mut canvas: Canvas,
        area: Rect,
        pane: Int, panel: RightPanel,
        context_attr: Attr, header_attr: Attr,
    ):
        if area.is_empty() or len(panel.lines) == 0:
            return
        var painter = Painter(area)
        var cursor_active = Attr(BLACK, YELLOW)
        # Base text color for diff body rows: ``SYN_IDENT``, the editor's
        # untokenized baseline (``editor.mojo`` paint), so the overlay
        # colors exactly the scopes the editor would and plain text
        # matches the editor under every theme. (A fixed ANSI slot only
        # happened to match under the default theme.)
        var body_bg = Attr(SYN_IDENT, EDITOR_BG)
        # Add/remove gutter cells. Saturated bg + black fg gives a
        # solid colored block on the left edge that reads as a status
        # band even at a glance — easier to spot than a fg-only glyph
        # against the panel's blue background.
        var add_gutter_attr = Attr(BLACK, LIGHT_GREEN)
        var removed_gutter_attr = Attr(BLACK, LIGHT_RED)
        var reindent_gutter_attr = Attr(BLACK, LIGHT_CYAN)
        # Explicit body fill — the outer ``LocalChanges.paint`` sets
        # every screen cell to ``YELLOW`` on ``EDITOR_BG``, but per-cell
        # writes below only touch the gutter glyph (col 0), the body
        # text (col +2 onward), and any highlight overlays. Without an
        # explicit fill the spacer column (col +1) and the trailing
        # cells past the line end carry whatever attr the *previous*
        # panel paint stamped — which leaves visible artifacts when a
        # widget that previously occupied this rect (or a slow
        # repaint) leaks through.
        painter.fill(canvas, area, String(" "), body_bg)
        var pane_focused = (self.focus == pane)
        var height = area.height()
        # ``index_highlights`` (run by ``paint`` once the panels are
        # built) ordered the highlights by row, so each body row reads
        # its own run instead of the paint scanning the whole list.
        var highlights_ready = len(panel.highlight_row_start) == len(panel.lines) + 1
        # Gutter occupies a single column at the panel's left edge for
        # diff body rows; banners / blanks / info rows render with no
        # gutter and start at the panel edge.
        for visible_row in range(height):
            var index = panel.scroll + visible_row
            if index >= len(panel.lines):
                break
            var y = area.a.y + visible_row
            var line = panel.lines[index]
            var k = panel.kind[index] if index < len(panel.kind) else _LINE_INFO
            var is_cursor = (index == panel.cursor and pane_focused)
            # Per-kind render recipe. Resolved before the cursor row is
            # special-cased so both paths agree on where the text starts —
            # a row must not slide sideways just because it got selected,
            # and the link hit-test in ``_info_link_at`` relies on that.
            var line_attr: Attr
            var gutter_glyph: String
            var gutter_attr: Attr
            var has_gutter: Bool
            if k == _LINE_BLANK:
                line_attr = context_attr
                gutter_glyph = String(" ")
                gutter_attr = context_attr
                has_gutter = False
            elif k == _LINE_FILEHDR:
                line_attr = header_attr
                gutter_glyph = String(" ")
                gutter_attr = header_attr
                has_gutter = False
            elif k == _LINE_INFO:
                line_attr = context_attr
                gutter_glyph = String(" ")
                gutter_attr = context_attr
                has_gutter = False
            elif k == _LINE_ADD:
                line_attr = body_bg
                gutter_glyph = String("+")
                gutter_attr = add_gutter_attr
                has_gutter = True
            elif k == _LINE_REM:
                line_attr = body_bg
                gutter_glyph = String("-")
                gutter_attr = removed_gutter_attr
                has_gutter = True
            elif k == _LINE_REINDENT:
                line_attr = body_bg
                gutter_glyph = String("~")
                gutter_attr = reindent_gutter_attr
                has_gutter = True
            elif k == _LINE_NONEWLINE:
                line_attr = context_attr
                gutter_glyph = String(" ")
                gutter_attr = context_attr
                has_gutter = False
            else:    # _LINE_CONTEXT
                line_attr = body_bg
                gutter_glyph = String(" ")
                gutter_attr = body_bg
                has_gutter = True
            var body_x = area.a.x + 2 if has_gutter else area.a.x
            # Cursor row: paint the whole row in cursor_active and write
            # the line content on top — overrides the per-kind coloring
            # below. Skip the syntax overlay for this row so the YELLOW
            # background isn't recolored back to the editor background.
            if is_cursor:
                painter.fill(
                    canvas,
                    Rect(area.a.x, y, area.b.x, y + 1),
                    String(" "), cursor_active,
                )
                # Show the gutter character even on the cursor row so
                # the user can still tell add from remove from context.
                # The column right of the marker is left as a blank
                # spacer so the marker doesn't crowd the code.
                if has_gutter:
                    _ = painter.put_text(
                        canvas, Point(area.a.x, y),
                        gutter_glyph, cursor_active,
                    )
                _ = painter.put_text(
                    canvas, Point(body_x, y), line, cursor_active,
                )
                # Keep URLs marked on the cursor row too, but as an
                # underline over the selection colors rather than the
                # blue link attr — recoloring would swallow the cursor.
                if len(panel.links) > 0:
                    _underline_row_links(
                        canvas, painter, panel, index, y, body_x,
                        area.b.x, cursor_active.add_style(STYLE_UNDERLINE),
                    )
                continue
            # Separator rule between hunks: a dim horizontal line across
            # the whole panel width. No gutter, no syntax overlay.
            if k == _LINE_SEPARATOR:
                var sep_attr = Attr(DARK_GRAY, EDITOR_BG)
                painter.fill(
                    canvas,
                    Rect(area.a.x, y, area.b.x, y + 1),
                    String("─"), sep_attr,
                )
                continue
            # Gutter is two cells: the +/-/space marker, then a blank
            # spacer so the code body doesn't crowd against the marker.
            if has_gutter:
                _ = painter.put_text(
                    canvas, Point(area.a.x, y), gutter_glyph, gutter_attr,
                )
            _ = painter.put_text(canvas, Point(body_x, y), line, line_attr)
            # Syntax-highlight overlay. Highlights' columns are *byte*
            # offsets in the line text (the same convention the editor
            # uses); we run them through ``utf8_byte_cell_map`` to land
            # on the right visual columns when a line contains
            # multi-byte UTF-8. ``-`` rows pull from the before-file
            # tokenization, ``+`` and context rows pull from the
            # after-file — the populate step already routed them to
            # the right side via ``display_to_*_row``.
            var highlight_lo = panel.highlight_row_start[index] if highlights_ready else 0
            var highlight_hi = panel.highlight_row_start[index + 1] if highlights_ready else 0
            if has_gutter and highlight_hi > highlight_lo:
                var byte_to_cell = utf8_byte_cell_map(line)
                var byte_count = len(line.as_bytes())
                var cell_count = text_cells(line)
                for hi in range(highlight_lo, highlight_hi):
                    var highlight = panel.highlights[hi]
                    var highlight_byte_lo = max(highlight.col_start, 0)
                    var highlight_byte_hi = min(highlight.col_end, byte_count)
                    if highlight_byte_lo >= highlight_byte_hi:
                        continue
                    var highlight_cell_lo = byte_to_cell[highlight_byte_lo]
                    var highlight_cell_hi: Int
                    if highlight_byte_hi < byte_count:
                        highlight_cell_hi = byte_to_cell[highlight_byte_hi]
                    else:
                        highlight_cell_hi = cell_count
                    for c in range(highlight_cell_lo, highlight_cell_hi):
                        var glyph_x = body_x + c
                        if glyph_x >= area.b.x:
                            break
                        painter.set_attr(canvas, glyph_x, y, highlight.attr)
            # URL spans in info rows (commit message / branch log) paint
            # as underlined links last, so they win over the base kind
            # color. Only info rows ever carry links — see ``_emit_info``.
            if len(panel.links) > 0:
                _underline_row_links(
                    canvas, painter, panel, index, y, body_x, area.b.x,
                    Attr(LIGHT_BLUE, EDITOR_BG, STYLE_UNDERLINE),
                )

    # --- events -----------------------------------------------------------

    def _focused_count(self) -> Int:
        if self.focus == _PANE_FILES: return len(self.files)
        if self.focus == _PANE_BRANCHES: return len(self.branches)
        if self.focus == _PANE_COMMITS: return len(self.commits)
        return 0

    def _focused_selection(self) -> Int:
        if self.focus == _PANE_FILES: return self.selected_file
        if self.focus == _PANE_BRANCHES: return self.selected_branch
        if self.focus == _PANE_COMMITS: return self.selected_commit
        return 0

    def _focused_panel_height(self, container_bounds: Rect) -> Int:
        return self._pane_view_height(self.focus, container_bounds)

    def _set_focused_selection(mut self, new_index: Int, container_bounds: Rect):
        var n = self._focused_count()
        if n == 0:
            return
        var new = new_index
        if new < 0: new = 0
        if new >= n: new = n - 1
        # Stamp the move for the paint path's build debounce. Clamped
        # no-ops (Down on the last row) don't count — they'd keep the
        # right side deferred forever under a held key.
        self._input_ms = monotonic_ms()
        if new != self._focused_selection():
            var now = self._input_ms
            # Remember the cadence, not just the instant: a move that
            # follows hard on the previous one is a burst, and the
            # debounce widens to outlast it.
            var gap = now - self._selection_moved_ms if self._selection_moved_ms > 0 else 0
            self._selection_move_gap_ms = gap if gap <= _BURST_GAP_MS else 0
            self._selection_moved_ms = now
        var height = self._focused_panel_height(container_bounds)
        if height < 1: height = 1
        if self.focus == _PANE_FILES:
            self.selected_file = new
            # ``scroll_files`` lives in display-row space (directory
            # headers included); convert before clamping. Keeping the
            # selected row visible wins over revealing its headers when
            # the pane is too short for both.
            var row = self._file_row_of(self.selected_file)
            if row >= 0:
                if row >= self.scroll_files + height:
                    self.scroll_files = row - height + 1
                else:
                    self._nudge_files_scroll_up()
            if self.scroll_files < 0: self.scroll_files = 0
        elif self.focus == _PANE_BRANCHES:
            self.selected_branch = new
            if self.selected_branch < self.scroll_branches:
                self.scroll_branches = self.selected_branch
            elif self.selected_branch >= self.scroll_branches + height:
                self.scroll_branches = self.selected_branch - height + 1
            if self.scroll_branches < 0: self.scroll_branches = 0
        elif self.focus == _PANE_COMMITS:
            self.selected_commit = new
            if self.selected_commit < self.scroll_commits:
                self.scroll_commits = self.selected_commit
            elif self.selected_commit >= self.scroll_commits + height:
                self.scroll_commits = self.selected_commit - height + 1
            if self.scroll_commits < 0: self.scroll_commits = 0

    def _select_branch_by_name(mut self, name: String):
        """Move ``selected_branch`` onto the row named ``name``, if it's still
        in the list. No container bounds here (we're called from ``tick``,
        which doesn't have them), so scroll only gets nudged up when the
        new row sits above the viewport — the paint's own scroll window is
        unchanged otherwise."""
        for branch_index in range(len(self.branches)):
            if self.branches[branch_index].name == name:
                self.selected_branch = branch_index
                if self.scroll_branches > branch_index:
                    self.scroll_branches = branch_index
                return

    def _cycle_focus(mut self, direction: Int):
        """Tab / Shift+Tab. Cycles through every visible pane in a
        single sequence: each sidebar pane is followed by the right-
        side pane(s) it drives, then on to the next sidebar pane.

        Forward order:
            Files → Unstaged → Staged
                  → Branches → Info (branch log)
                  → Commits  → Info (commit details)
                  → wrap to Files

        The Info pane appears twice — once driven by Branches, once
        by Commits — because the right side reconfigures its content
        based on which sidebar pane drove it. ``last_sidebar_focus``
        carries the driving identity through the right-pane stops so
        the next Tab knows whether to jump to Commits or wrap to
        Files."""
        # The cycle as (pane, driving sidebar pane) stops.
        var panes: List[Int] = [
            _PANE_FILES, _PANE_RIGHT_UNSTAGED, _PANE_RIGHT_STAGED,
            _PANE_BRANCHES, _PANE_RIGHT_INFO, _PANE_COMMITS, _PANE_RIGHT_INFO,
        ]
        var drivers: List[Int] = [
            _PANE_FILES, _PANE_FILES, _PANE_FILES,
            _PANE_BRANCHES, _PANE_BRANCHES, _PANE_COMMITS, _PANE_COMMITS,
        ]
        var length = len(panes)
        # Info is two stops; the driving pane says which one we're on.
        var at = 6 if direction > 0 else 4
        for pane_index in range(length):
            if panes[pane_index] == self.focus and (
                self.focus != _PANE_RIGHT_INFO
                or drivers[pane_index] == self.last_sidebar_focus
            ):
                at = pane_index
                break
        var to = (at + (1 if direction > 0 else length - 1)) % length
        self.focus = panes[to]
        self.last_sidebar_focus = drivers[to]
        # Each pane has its own row labels — drop any stale type-ahead
        # buffer on a focus change so the next keystroke starts a
        # fresh search against the new pane's items.
        self._type_ahead.reset()

    def _right_panel_height(self, pane: Int, container_bounds: Rect) -> Int:
        """Body height (heading row excluded) of one right-side panel."""
        if pane == _PANE_RIGHT_INFO:
            return self._list_height(container_bounds) - 1
        var panes = self._right_panes(container_bounds)
        if pane == _PANE_RIGHT_UNSTAGED:
            return panes[1] - 1
        return panes[3] - 1

    def _focused_right_panel_height(self, container_bounds: Rect) -> Int:
        return self._right_panel_height(self.focus, container_bounds)

    def _panel(
        ref self, pane: Int,
    ) -> ref[self.unstaged, self.staged, self.info] RightPanel:
        """The right panel ``pane`` names (``_PANE_RIGHT_*``; anything
        else is the info panel)."""
        if pane == _PANE_RIGHT_UNSTAGED:
            return self.unstaged
        if pane == _PANE_RIGHT_STAGED:
            return self.staged
        return self.info

    def _scroll_focused_right(mut self, delta: Int, container_bounds: Rect):
        """Scroll the focused right panel and clamp its cursor."""
        if self._is_right_focus():
            var height = self._focused_right_panel_height(container_bounds)
            _scroll_panel(self._panel(self.focus), delta, height)

    def _move_focused_right_cursor(mut self, delta: Int, container_bounds: Rect):
        if self._is_right_focus():
            var height = self._focused_right_panel_height(container_bounds)
            _move_panel_cursor(self._panel(self.focus), delta, height)

    def _enter_right_pane(
        mut self, container_bounds: Rect, mut registry: GrammarRegistry,
    ):
        """Move focus from sidebar → right side. For file selections we
        land on Unstaged and snap the cursor to the first stageable
        add/remove line so a single Space after Right does something
        useful. For branch/commit selections we land on Info."""
        if self._is_right_focus():
            return
        self.last_sidebar_focus = self.focus
        self._ensure_right_panels(registry, container_bounds)
        var driving = self.last_sidebar_focus
        if driving == _PANE_FILES:
            self.focus = _PANE_RIGHT_UNSTAGED
            # On the first stageable add/remove line (any file line is at
            # or after line 0), else the top.
            self.unstaged.cursor = 0
            self.unstaged.scroll = 0
            _seek_panel_to_stageable(
                self.unstaged, 0,
                self._focused_right_panel_height(container_bounds),
            )
            return
        # Branch / commit selection → single info panel.
        self.focus = _PANE_RIGHT_INFO

    def _leave_right_pane(mut self):
        if not self._is_right_focus():
            return
        self.focus = self.last_sidebar_focus

    def _copy_focused(mut self):
        """Copy whatever the focused pane points at to the system
        clipboard:

        * Files — the selected file's project-relative path.
        * Right diff panes (Unstaged / Staged / Info) — the single line
          under the cursor. Diff body rows store their text with the
          ``+`` / ``-`` / space gutter already stripped, so the copy is
          clean code, not a patch fragment.
        * Commits — ``<short_sha> <subject>``.
        * Branches — the branch name.

        Silent — copying is its own confirmation; an out-of-range
        cursor / empty pane just copies nothing."""
        if self.focus == _PANE_BRANCHES:
            if 0 <= self.selected_branch and self.selected_branch < len(self.branches):
                clipboard_copy(self.branches[self.selected_branch].name.copy())
            return
        if self.focus == _PANE_COMMITS:
            if 0 <= self.selected_commit and self.selected_commit < len(self.commits):
                var c = self.commits[self.selected_commit]
                clipboard_copy(c.short_sha + String(" ") + c.subject)
            return
        # File row, or any of the three right diff/info panes: copy the
        # cursor's line. ``_PANE_FILES`` copies the project-relative path;
        # the right panes copy the diff/log line under the cursor.
        if self.focus == _PANE_FILES:
            if 0 <= self.selected_file and self.selected_file < len(self.files):
                clipboard_copy(self.files[self.selected_file].path.copy())
            return
        if self._is_right_focus():
            ref panel = self._panel(self.focus)
            if 0 <= panel.cursor and panel.cursor < len(panel.lines):
                clipboard_copy(panel.lines[panel.cursor].copy())

    def handle_key(
        mut self, event: Event, container_bounds: Rect,
        mut registry: GrammarRegistry,
    ) -> Bool:
        if not self.active or event.kind != EVENT_KEY:
            return False
        if self.overlay != _OVERLAY_NONE:
            return self._handle_overlay_key(event)
        var bounds = container_bounds
        var key = event.key
        if key == KEY_ESC:
            # Refuse to close while a git op is in flight — the spinner
            # popup is the only feedback the user has and dropping the
            # modal would orphan the live child without surfacing its
            # result.
            if self._refuse_if_git_busy():
                return True
            self.close()
            return True
        # Copy (Cmd/⌘+C). Handled before the file-pane bare-letter
        # shortcuts below so the ⌘ chord doesn't fall through to 'c' →
        # commit. The native frontend replays its ⌘C menu equivalent
        # into this handler as a MOD_META key event (see the
        # ``_modal_owns_input`` gate in desktop.dispatch_action), so the
        # same branch serves both frontends. What gets copied depends on
        # the focused pane.
        if key == UInt32(0x63) and (event.mods & MOD_META) != 0:
            self._copy_focused()
            return True
        # Below here the handler is bare-letter shortcuts, navigation and
        # type-to-jump, all matched on the key code alone — so swallow any
        # *other* command chord before one of them reads the letter out of
        # it. This handler owns input while the sidebar is up (see the
        # ``_modal_owns_input`` gate), so an unbound ⌘ / Ctrl / Alt combo
        # arrives here in full, and the bare matches meant ⌘P ran a pull,
        # ⌘M merged, and ⌘D opened the discard-changes confirm.
        #
        # Shift is deliberately not in the mask: it's how a capital letter
        # is spelled, and 'A' / 'M' / 'P' are real shortcuts. Tab is
        # excepted so Ctrl+Tab keeps cycling panes (Shift+Tab clears the
        # mask on its own).
        # Ctrl+P → push to a remote picked from a list. Sits next to
        # 'p' / 'P' (repo-wide, so any pane) but has to be matched
        # before the chord swallow below.
        if key == UInt32(0x70) and event.mods == MOD_CTRL:
            self._open_remote_picker()
            return True
        if (event.mods & (MOD_CTRL | MOD_ALT | MOD_META)) != 0 \
                and key != KEY_TAB:
            return True
        # Pull / push act on the repo as a whole — no selection is
        # involved — so they fire from every pane, the right-side
        # unstaged / staged / info subpanes included. On Branches /
        # Commits that costs 'p' / 'P' as type-to-jump letters, the same
        # trade those panes already make for their own bare-letter actions.
        if key == UInt32(0x70):           # 'p' → pull
            self._run_pull()
            return True
        if key == UInt32(0x50):           # 'P' → push
            self._run_push()
            return True
        # File-pane git operations: c / A / d. These act on the
        # selected file (or on the staged set), so they only make sense
        # when the user is browsing the modified-files list — gate on
        # focus to avoid surprising the user when typing through
        # branches / commits / right-pane scrolling.
        if self.focus == _PANE_FILES:
            if key == UInt32(0x63):       # 'c' → commit
                self._open_commit_prompt()
                return True
            if key == UInt32(0x41):       # 'A' → amend
                self._open_amend_confirm()
                return True
            if key == UInt32(0x64):       # 'd' → revert (discard) selected
                self._open_revert_confirm()
                return True
        if key == KEY_TAB:
            if (event.mods & MOD_SHIFT) != 0:
                self._cycle_focus(-1)
            else:
                self._cycle_focus(1)
            return True
        if key == KEY_RIGHT:
            self._enter_right_pane(bounds, registry)
            return True
        if key == KEY_LEFT:
            self._leave_right_pane()
            return True
        if key == KEY_SPACE:
            self._handle_space(bounds)
            return True
        # Branch-pane git operations: M / r / d / o. Placed before the
        # type-to-jump block below, which means those letters no
        # longer jump the cursor on this pane — the same trade the Files
        # pane already makes for c / A / d.
        if self.focus == _PANE_BRANCHES:
            if key == UInt32(0x4D):       # 'M' (shift+m) → merge into HEAD
                self._run_merge()
                return True
            if key == UInt32(0x64):       # 'd' → delete branch
                self._delete_selected_branch()
                return True
            if key == UInt32(0x6F):       # 'o' → open GitHub compare page
                self._open_branch_compare()
                return True
            if key == _KEY_R_LOWER:       # 'r' → rebase onto the current branch
                self._run_rebase()
                return True
        # Commits pane: 'e' → edit the selected commit's message. Same
        # trade as the other panes' bare letters — 'e' no longer
        # type-jumps here, which is why this sits above the type-to-jump
        # block below.
        if self.focus == _PANE_COMMITS:
            if key == UInt32(0x65):       # 'e' → edit commit message
                self._open_reword_prompt()
                return True
        if self._is_right_focus():
            if self.focus == _PANE_RIGHT_UNSTAGED and key == UInt32(0x64):
                # 'd' → discard the worktree change on the cursor's line.
                self._open_discard_line_confirm()
                return True
            if self.focus == _PANE_RIGHT_INFO and key == KEY_ENTER:
                if self._expand_commit_diff(self.info.cursor):
                    self._ensure_right_panels(registry, container_bounds)
                return True
            if key == KEY_UP:
                self._move_focused_right_cursor(-1, bounds)
                return True
            if key == KEY_DOWN:
                self._move_focused_right_cursor(1, bounds)
                return True
            if key == KEY_HOME:
                self._move_focused_right_cursor(-100000, bounds)
                return True
            if key == KEY_END:
                self._move_focused_right_cursor(100000, bounds)
                return True
            if key == KEY_PAGEUP:
                var height = self._focused_right_panel_height(bounds)
                self._scroll_focused_right(-height, bounds)
                self._move_focused_right_cursor(-height, bounds)
                return True
            if key == KEY_PAGEDOWN:
                var height = self._focused_right_panel_height(bounds)
                self._scroll_focused_right(height, bounds)
                self._move_focused_right_cursor(height, bounds)
                return True
            return False
        if key == KEY_UP:
            self._set_focused_selection(self._focused_selection() - 1, bounds)
            return True
        if key == KEY_DOWN:
            self._set_focused_selection(self._focused_selection() + 1, bounds)
            return True
        if key == KEY_HOME:
            self._set_focused_selection(0, bounds)
            return True
        if key == KEY_END:
            self._set_focused_selection(self._focused_count() - 1, bounds)
            return True
        if key == KEY_PAGEUP:
            self._set_focused_selection(
                self._focused_selection() - self._focused_panel_height(bounds),
                bounds,
            )
            return True
        if key == KEY_PAGEDOWN:
            self._set_focused_selection(
                self._focused_selection() + self._focused_panel_height(bounds),
                bounds,
            )
            return True
        # Framework type-to-jump on the Branches / Commits panes.
        # Files pane is intentionally excluded so its bare-letter git
        # shortcuts (c / A / d) keep working; p / P are handled above
        # for all three panes — see the ``_type_ahead`` field comment
        # for the rationale.
        if is_type_ahead_key(event) and (
            self.focus == _PANE_BRANCHES or self.focus == _PANE_COMMITS
        ):
            var labels = List[String]()
            if self.focus == _PANE_BRANCHES:
                for ref branch in self.branches:
                    labels.append(branch.name)
            else:
                for ref commit in self.commits:
                    labels.append(commit.subject)
            var hit = type_ahead_pick(
                self._type_ahead, labels, chr(Int(key)),
            )
            if hit >= 0:
                self._set_focused_selection(hit, bounds)
            return True
        if key == KEY_ENTER:
            # Enter only does something for file rows — open the file.
            # On branches/commits there's no obvious "open" action, and
            # branch checkout lives on Space (see ``_handle_space``), so
            # Enter stays inert there rather than guessing.
            if self.focus == _PANE_FILES \
                    and 0 <= self.selected_file \
                    and self.selected_file < len(self.files):
                self._submit_selected_file()
            return True
        return False

    def _handle_space(mut self, container_bounds: Rect):
        """Stage / unstage the focused thing.

        * On the Files panel: toggle whole-file staged status — stage if
          the worktree column shows any change, unstage if only the
          staged column does. (For an entry with both, prefer staging
          the rest of the worktree changes; the user can press Space
          again to unstage.)
        * On the Branches panel: check out the selected branch. Not
          gated behind a confirmation — git refuses the switch outright
          when it would clobber local changes, and switching back is one
          more keystroke.
        * On Unstaged / Staged right panels: build a minimal patch from
          the cursor's single line and apply it (forward to stage from
          Unstaged, ``--reverse`` to unstage from Staged).

        Anywhere else (commits / info / non-actionable line) it's a
        no-op rather than an error so the keystroke doesn't grab focus
        from a future binding.
        """
        if self.focus == _PANE_FILES:
            if 0 <= self.selected_file and self.selected_file < len(self.files):
                self._toggle_file_at(self.selected_file)
            return
        if self.focus == _PANE_BRANCHES:
            self._run_checkout()
            return
        if self.focus == _PANE_RIGHT_UNSTAGED \
                or self.focus == _PANE_RIGHT_STAGED:
            ref panel = self._panel(self.focus)
            if 0 <= panel.cursor and panel.cursor < len(panel.lines):
                var diff_index = panel.diff_line[panel.cursor]
                var pair_index = panel.pair_line[panel.cursor]
                self._toggle_diff_line(
                    diff_index, self.focus == _PANE_RIGHT_STAGED, pair_index,
                )
            return

    def _toggle_file_at(mut self, index: Int):
        """Stage everything if the worktree column has any unstaged
        change (including untracked ``??``); otherwise unstage what's in
        the index. ``add`` covers the first case across modified and
        untracked uniformly, so we don't branch on the file kind."""
        var file = self.files[index]
        var path = file.path
        var ok: Bool
        if Int(file.worktree) != 0x20:    # has unstaged change → stage
            ok = stage_file(self.root, path)
        elif Int(file.staged) != 0x20:    # only staged → unstage
            ok = unstage_file(self.root, path)
        else:
            return
        if not ok:
            return
        self._refresh_after_mutation(path)

    def _toggle_diff_line(
        mut self, diff_line_index: Int, reverse: Bool, pair_line_index: Int = -1,
    ):
        """Build a minimal patch for ``diff_line_index`` in the focused
        file's diff (staged when ``reverse``, unstaged otherwise) and
        pipe it to ``git apply --cached``. No-op when the index points
        at a placeholder / context line where there's nothing to
        toggle. Caller resolves the cursor → diff_line mapping; this
        keeps borrow-checker scope minimal."""
        if diff_line_index < 0:
            return
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            return
        self._ensure_file_diffs()
        var file = self.files[self.selected_file]
        var source_diff: String
        if reverse:
            source_diff = file.staged_diff
        else:
            source_diff = file.unstaged_diff
        var patch = build_minimal_patch(
            source_diff, diff_line_index, reverse, pair_line_index,
        )
        if len(patch.as_bytes()) == 0:
            return
        # Where the cursor sits *before* the apply, as a line in the
        # panel's after file. The rebuilt panel won't contain this row
        # any more (that's the point), so the restore lands on the next
        # change at or after it — staging a hunk line by line is then a
        # run of Space presses instead of Space-scroll-Space-scroll.
        var anchor = 0
        if reverse:
            var c = self.staged.cursor
            if 0 <= c and c < len(self.staged.file_line):
                anchor = self.staged.file_line[c]
        else:
            var c = self.unstaged.cursor
            if 0 <= c and c < len(self.unstaged.file_line):
                anchor = self.unstaged.file_line[c]
        if not apply_patch_to_index(self.root, patch, reverse):
            return
        var acted_path = file.path
        self._refresh_after_mutation(acted_path)
        self._pending_cursor_path = acted_path
        self._pending_cursor_line = anchor
        self._pending_cursor_pane = \
            _PANE_RIGHT_STAGED if reverse else _PANE_RIGHT_UNSTAGED

    def _apply_pending_cursor(mut self, panel_bounds: Rect):
        """Land the right-panel cursor on the next stageable line after a
        line-level stage / unstage. One-shot: consumed whether or not it
        finds a target, so a later rebuild doesn't move the cursor out
        from under the user."""
        if len(self._pending_cursor_path.as_bytes()) == 0:
            return
        var path = self._pending_cursor_path
        var line = self._pending_cursor_line
        var pane = self._pending_cursor_pane
        self._pending_cursor_path = String("")
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            return
        # The file we acted on can drop off the list entirely (its last
        # unstaged change staged, nothing else pending) — then the
        # selection is some other file and the anchor means nothing.
        if self.files[self.selected_file].path != path:
            return
        if pane == _PANE_RIGHT_UNSTAGED or pane == _PANE_RIGHT_STAGED:
            var height = self._right_panel_height(pane, panel_bounds)
            _seek_panel_to_stageable(self._panel(pane), line, height)

    def _refresh_after_mutation(mut self, kept_path: String):
        """Re-fetch files after a stage/unstage. Try to keep the user's
        place: prefer the index of the path we just acted on; if it's
        no longer in the list (e.g. a fully-staged file with a clean
        worktree drops out the moment we run ``git add`` on its last
        unstaged change), fall back to the same numeric index clamped."""
        var previous_index = self.selected_file
        self._reload_files()
        var new_index = -1
        for file_index in range(len(self.files)):
            if self.files[file_index].path == kept_path:
                new_index = file_index
                break
        if new_index < 0:
            new_index = previous_index
        if new_index >= len(self.files):
            new_index = len(self.files) - 1
        if new_index < 0:
            new_index = 0
        self.selected_file = new_index
        self._nudge_files_scroll_up()
        self._invalidate_right_panels()

    def _invalidate_right_panels(mut self):
        """Empty the three right-hand panels and forget what they were
        built for, so the next paint recomputes them from the current
        selection (and drops any pending cursor restore / settle timer)."""
        self._right_key = String("")
        self._selection_moved_ms = 0
        self._selection_move_gap_ms = 0
        self._input_ms = 0
        self._pending_cursor_path = String("")
        self._pending_cursor_line = 0
        self._pending_cursor_pane = _PANE_RIGHT_UNSTAGED
        self.unstaged.reset()
        self.staged.reset()
        self.info.reset()

    def _load_branches(mut self):
        """Local branches, then the remote-tracking ones — remote rows
        always sort below every local one, so the branches you work on
        stay at the top however recently a remote one moved."""
        self.branches = fetch_git_branches(self.root)
        self.branches.extend(fetch_git_remote_branches(self.root))

    def _refresh_full(mut self):
        """Reload everything (files + branches + commits) and clear the
        right-pane cache. Used after commit / amend / pull / push since
        any of those can shuffle every list.

        The branch and commit selections follow their *name* / *SHA*
        rather than their row: a commit landing from another terminal
        pushes every row down one, and keeping the index would silently
        swap the commit under the user's eyes. The followed row also
        keeps its on-screen position, so the list doesn't scroll under
        it either — except when new commits arrived, where the commit list
        scrolls to the top (selection unchanged) so they're visible. A
        commit gone from the list (an amend) selects the top item."""
        var kept_sha = String("")
        if 0 <= self.selected_commit and self.selected_commit < len(self.commits):
            kept_sha = self.commits[self.selected_commit].short_sha
        var commit_off = self.selected_commit - self.scroll_commits
        var old_top_sha = String("")
        if len(self.commits) > 0:
            old_top_sha = self.commits[0].short_sha
        var kept_branch = String("")
        if 0 <= self.selected_branch and self.selected_branch < len(self.branches):
            kept_branch = self.branches[self.selected_branch].name
        var branch_off = self.selected_branch - self.scroll_branches
        self._reload_files()
        self._load_branches()
        self.commits = fetch_git_commits(self.root, _COMMIT_LIMIT)
        var new_top_sha = String("")
        if len(self.commits) > 0:
            new_top_sha = self.commits[0].short_sha
        var found_commit = False
        if len(kept_sha.as_bytes()) > 0:
            for commit_index in range(len(self.commits)):
                if self.commits[commit_index].short_sha == kept_sha:
                    self.selected_commit = commit_index
                    self.scroll_commits = max(0, commit_index - commit_off)
                    found_commit = True
                    break
        if not found_commit:
            # Selected commit left the branch: fall to the top item.
            self.selected_commit = 0
            self.scroll_commits = 0
        elif new_top_sha != old_top_sha:
            # New commits arrived: show them; the selection stays put.
            self.scroll_commits = 0
        if len(kept_branch.as_bytes()) > 0:
            for branch_index in range(len(self.branches)):
                if self.branches[branch_index].name == kept_branch:
                    self.selected_branch = branch_index
                    self.scroll_branches = max(0, branch_index - branch_off)
                    break
        if self.selected_file >= len(self.files):
            self.selected_file = len(self.files) - 1
        if self.selected_file < 0:
            self.selected_file = 0
        self._nudge_files_scroll_up()
        if self.selected_branch >= len(self.branches):
            self.selected_branch = len(self.branches) - 1
        if self.selected_branch < 0:
            self.selected_branch = 0
        if self.selected_commit >= len(self.commits):
            self.selected_commit = len(self.commits) - 1
        if self.selected_commit < 0:
            self.selected_commit = 0
        self._invalidate_right_panels()

    # --- overlay (commit / confirm / status) ------------------------------

    def _open_commit_prompt(mut self):
        """Pop the commit-message input. Pre-checks that *something* is
        actually staged so we don't pop a prompt that git will refuse."""
        if self._refuse_if_git_busy():
            return
        var have_staged = False
        for ref file in self.files:
            if Int(file.staged) != 0x20 \
                    and Int(file.staged) != 0x3F:
                have_staged = True
                break
        if not have_staged:
            self._show_status(
                String("Nothing staged — press Space on a file first."),
                False,
            )
            return
        self.overlay = _OVERLAY_COMMIT
        self.overlay_input = TextField()
        if len(self._pending_commit_message.as_bytes()) > 0:
            self.overlay_input.set_text(self._pending_commit_message.copy())
        self.overlay_message = String("")

    def _message_editor_for(mut self, text: String) -> Editor:
        """A full ``Editor`` configured as a commit-message input.

        The message box is a real editor rather than a bespoke widget, so
        it inherits everything the editor already does — mouse and
        keyboard selection, word/line jumps, multi-cursor, undo/redo,
        clipboard, smart-select, autocomplete-free plain text — instead of
        reimplementing a worse subset. Only the chrome is dialed back:

        * ``minimap_visible`` off — a minimap of a five-line message is
          noise, and it would eat columns the text needs.
        * ``WRAP_SOFT`` — the box is ~60 columns, so a long subject line
          should wrap rather than scroll horizontally out of sight.

        Line numbers and the DAP gutter are already off by default for a
        fresh ``Editor``, and with no ``file_path`` there's no autosave,
        no external-change polling, and no grammar, so it stays plain text.
        """
        var editor = Editor(text)
        editor.minimap_visible = False
        editor.wrap_mode = WRAP_SOFT
        return editor^

    def _open_reword_prompt(mut self):
        """Pop the multi-line editor for the selected commit's message.

        Refuses up front rather than letting the user type a message we'd
        then have to throw away:

        * **Pushed commits.** Rewriting one would need a force-push and
          would break anyone who already fetched it. ``is_pushed`` is
          conservative (with no remotes configured everything counts as
          unpushed), which errs toward allowing the edit on a purely
          local repo — the case where it's unambiguously safe.
        * **Merge commits**, and any merge between the commit and HEAD.
          The replay path is ``git rebase``, which flattens merges by
          default, so a "message-only" edit would silently restructure
          history.
        """
        if self._refuse_if_git_busy():
            return
        if self.selected_commit < 0 or self.selected_commit >= len(self.commits):
            return
        var c = self.commits[self.selected_commit]
        if c.is_pushed:
            self._show_status(
                String("Commit ") + c.short_sha
                + String(" is already pushed — its message can't be edited."),
                False,
            )
            return
        if c.is_merge():
            self._show_status(
                String("Can't edit a merge commit's message."), False,
            )
            return
        if has_merge_between(self.root, c.short_sha):
            self._show_status(
                String("A merge sits between ") + c.short_sha
                + String(" and HEAD — editing would flatten it."),
                False,
            )
            return
        var existing = fetch_commit_message(self.root, c.short_sha)
        self._reword_sha = c.short_sha.copy()
        self._reword_is_head = (head_short_sha(self.root) == c.short_sha)
        self.overlay = _OVERLAY_EDIT_MSG
        # Hand back the outgoing editor's Find regex before the value is
        # overwritten — same reason as ``close`` / ``reset``, which is
        # the pattern this site was the odd one out of.
        self.overlay_editor.release_search_cache()
        self.overlay_editor = self._message_editor_for(existing)
        self.overlay_message = String("")

    def _open_amend_confirm(mut self):
        if self._refuse_if_git_busy():
            return
        self.overlay = _OVERLAY_AMEND_CONFIRM
        self.overlay_input = TextField()
        self.overlay_message = \
            String("Amend HEAD with --no-edit? Folds staged changes into the last commit.")
        self.overlay_action = String("amend")

    def _open_revert_confirm(mut self):
        if self._refuse_if_git_busy():
            return
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            self._show_status(String("No file selected."), False)
            return
        var file = self.files[self.selected_file]
        self.overlay = _OVERLAY_REVERT_CONFIRM
        self.overlay_input = TextField()
        var untracked = file.is_untracked()
        if untracked:
            self.overlay_action = String("delete")
            self.overlay_message = \
                String("Delete untracked file ") + file.path + String("?")
        else:
            self.overlay_action = String("discard")
            self.overlay_message = \
                String("Discard ALL local changes for ") + file.path \
                + String(" (staged + worktree)?")

    def _open_discard_line_confirm(mut self):
        """Pop the confirm for discarding the single worktree line under
        the Unstaged panel's cursor. No-op (with a hint flash) when the
        cursor isn't on a ``+``/``-`` body line — only added/removed lines
        have a change to throw away."""
        if self._refuse_if_git_busy():
            return
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            return
        var cursor = self.unstaged.cursor
        if cursor < 0 or cursor >= len(self.unstaged.lines):
            return
        var kind = self.unstaged.kind[cursor]
        if kind != _LINE_ADD and kind != _LINE_REM and kind != _LINE_REINDENT:
            self._show_status(
                String("Move the cursor onto a changed (+/-) line to discard it."),
                False,
            )
            return
        var diff_index = self.unstaged.diff_line[cursor]
        if diff_index < 0:
            return
        self._discard_diff_index = diff_index
        self._discard_pair_index = self.unstaged.pair_line[cursor]
        self.overlay = _OVERLAY_DISCARD_LINE_CONFIRM
        self.overlay_input = TextField()
        self.overlay_action = String("discard")
        self.overlay_message = \
            String("Discard this line from the working tree?")

    def _confirm_discard_line(mut self):
        """Reverse-apply the cursor line's minimal patch to the working
        tree, undoing just that one unstaged change. Builds the patch with
        ``reverse=True`` so its post-image matches the worktree (other ±
        lines demoted to context / dropped), which is what
        ``git apply --reverse`` needs."""
        var diff_index = self._discard_diff_index
        self._discard_diff_index = -1
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            self._close_overlay()
            return
        self._ensure_file_diffs()
        var path = self.files[self.selected_file].path
        var patch = build_minimal_patch(
            self.files[self.selected_file].unstaged_diff, diff_index, True,
            self._discard_pair_index,
        )
        self._close_overlay()
        if len(patch.as_bytes()) == 0:
            return
        if not apply_patch_to_worktree(self.root, patch, True):
            self._show_status(
                String("Discard failed — the line no longer applies."), False,
            )
            return
        self._refresh_after_mutation(path)

    def _show_status(mut self, var msg: String, ok: Bool):
        """Report the outcome of an operation, modally or not depending on
        whether the user needs to act on it.

        **Success** goes to ``flash_message``: a transient one-liner on
        the sub-title row that expires on its own after ``_FLASH_MS`` and
        intercepts nothing. A modal here would put a mandatory keystroke
        between the user and their next action for no reason — the panels
        have already refreshed to show what happened, so the text is a
        confirmation, not information.

        **Failure** keeps the modal ``_OVERLAY_STATUS`` flash. Nothing on
        screen changed, so a banner that quietly ages out is exactly how
        an error gets missed; making it cost a keystroke is the point."""
        if ok:
            self.flash_message = msg^
            self._flash_until_ms = monotonic_ms() + _FLASH_MS
            return
        self.overlay = _OVERLAY_STATUS
        self.overlay_message = msg^
        self.overlay_input = TextField()

    def _open_output_overlay(mut self, var text: String):
        """Show a git op's full output full-screen, scrolled to the bottom.

        Opened for anything that isn't the routine success: a deploy log a
        remote streamed back, a talkative hook, or a failure. The bottom
        is where the answer is, so that's where we start. When the op's
        hooks ran tests, their results come first (``_output_shows_tests``)."""
        self._output_shows_tests = self.op_tests.report.reporting()
        self.overlay = _OVERLAY_OUTPUT
        self.overlay_input = TextField()
        self.overlay_message = String("")
        self.overlay_action = String("")
        self.overlay_output = text^
        self._overlay_lines_valid = False
        # Clamped against the real viewport on the first paint; a large
        # number just means "as far down as it goes".
        self.overlay_output_scroll = 1 << 30

    def _output_kind_for(self, op: GitOp) -> GitOut:
        """Map an in-flight ``_GITOP_*`` onto the git subcommand whose
        output shape ``git_output`` knows how to recognize."""
        match op:
            case .commit | .amend:
                return GIT_OUT_COMMIT
            case .push | .remote_branch_delete:
                return GIT_OUT_PUSH
            case .pull:
                return GIT_OUT_PULL
            case .checkout:
                return GIT_OUT_CHECKOUT
            case .merge:
                return GIT_OUT_MERGE
            case .rebase:
                return GIT_OUT_REBASE
            case .reword:
                # Amending the tip talks like a commit; replaying onto a
                # rewritten parent talks like a rebase.
                return GIT_OUT_COMMIT if self._reword_is_head else GIT_OUT_REBASE
            case .branch_delete:
                return GIT_OUT_BRANCH_DELETE
            case .revert:
                return GIT_OUT_RESTORE
            case .none:
                return GIT_OUT_OTHER

    def _promote_if_interesting(mut self):
        """While a child runs, watch its output and switch the spinner to
        the full-screen log the moment it says something unexpected.

        This is what makes a ``git push`` to a Dokku-style remote watchable
        without making an ordinary push intrusive: both start as the same
        corner spinner, and only the one streaming a build log grows into
        the whole view. Sticky — once promoted we stop classifying, so the
        remaining megabyte of log costs nothing.

        Only complete lines are classified; a half-read line can fail to
        match a pattern it would match a moment later."""
        if self._output_promoted or self._git_op == _GITOP_NONE:
            return
        var done = complete_lines(self.git_runner.output)
        if len(done.as_bytes()) == 0:
            return
        var kind = self._output_kind
        if self._output_matchers.is_routine(kind, done):
            return
        self._output_promoted = True
        self.git_runner.full_screen = True

    def _expire_flash(mut self):
        """Drop the success banner once its window has passed. Called from
        ``tick``, which the host runs every frame."""
        if len(self.flash_message.as_bytes()) == 0:
            return
        if monotonic_ms() >= self._flash_until_ms:
            self.flash_message = String("")
            self._flash_until_ms = 0

    def _close_overlay(mut self):
        self.overlay = _OVERLAY_NONE
        self.overlay_input = TextField()
        self.overlay_message = String("")
        self.overlay_action = String("")
        self.overlay_output = String("")
        self._overlay_lines = List[String]()
        self._overlay_lines_valid = False
        self.overlay_output_scroll = 0
        self._output_links = List[OutputLink]()
        # Queued-but-unconfirmed targets die with the overlay.
        # ``_confirm_delete_branch`` takes its copy before closing.
        if self._git_op != _GITOP_BRANCH_DELETE \
                and self._git_op != _GITOP_REMOTE_BRANCH_DELETE:
            self._git_delete_branch = String("")
            self._git_delete_remote = String("")
        # Same for the merge-style choice, whose two answers
        # (``_confirm_merge_commit`` / ``_confirm_merge_rebase``) also copy
        # the branch out and restore it after closing.
        if self._git_op != _GITOP_MERGE and self._git_op != _GITOP_REBASE:
            self._git_merge_branch = String("")

    def _is_git_busy(self) -> Bool:
        """True iff an async git op is currently in flight via
        ``git_runner``. Callers should refuse to start a second op while
        this is set — the runner is single-slot and the user-facing
        popup only renders one at a time."""
        return self._git_op != _GITOP_NONE or self.git_runner.is_active()

    def _refuse_if_git_busy(mut self) -> Bool:
        """True (after telling the user) while an async git op is running,
        so the caller bails instead of starting a second one."""
        if not self._is_git_busy():
            return False
        self._show_status(
            String("Git operation in progress — please wait."), False,
        )
        return True

    def _start_git_op(
        mut self, op: GitOp, var label: String, args: List[String],
        var title_prefix: String = String("Running "),
    ):
        """Spawn ``git -C <root> <args>`` (``git_base_argv``: paths are file
        names, not patterns) via ``git_runner``. Records the op
        type so ``tick`` knows which refresh to run when the child
        reaps. Flashes a one-line status on spawn failure rather than
        raising — these are user-visible operations and a hung modal is
        worse than an inline error.

        Every op reports tests (``report_tests``): any of them can run a
        hook (pre-commit, commit-msg, pre-push, pre-merge-commit,
        post-checkout, …), and one that runs pytest shows its progress
        next to the label while it runs."""
        if self._refuse_if_git_busy():
            return
        var argv = git_base_argv(self.root)
        argv.extend(args.copy())
        var spawned: Bool
        try:
            self.git_runner.start_argv(
                label.copy(), argv^, title_prefix^, report_tests=True,
            )
            spawned = True
        except:
            spawned = False
        if spawned:
            self._git_op = op
            self._git_op_label = label^
            # A new op's hooks start from no tests.
            self.op_tests = TestResultsView()
            self._op_tests_source = String("")
            self._op_tests_version = -1
            # Arm the classifier for this op's expected output before any
            # of it arrives.
            self._output_kind = self._output_kind_for(op)
            self._output_promoted = False
        else:
            self._show_status(
                String("Failed to start ") + label, False,
            )

    def _run_pull(mut self):
        var argv = string_list(String("pull"))
        self._start_git_op(
            _GITOP_PULL, String("git pull"), argv,
        )

    def _run_push(mut self):
        var argv = string_list(String("push"))
        self._start_git_op(
            _GITOP_PUSH, String("git push"), argv,
        )

    def _open_remote_picker(mut self):
        """Ctrl+P: pick which remote to push the current branch to."""
        if self._refuse_if_git_busy():
            return
        var remotes = fetch_git_remotes(self.root)
        if len(remotes) == 0:
            self._show_status(String("No remotes configured."), False)
            return
        self._remotes = remotes^
        # Start on the remote a plain push would use, so Enter right away
        # does the expected thing.
        var default = branch_push_remote(self.root, self._current_branch_name())
        self._remote_selection = 0
        for remote_index in range(len(self._remotes)):
            if self._remotes[remote_index] == default:
                self._remote_selection = remote_index
                break
        self._remote_scroll = 0
        self._type_ahead.reset()
        self.overlay = _OVERLAY_REMOTE_PICK

    def _remote_picker_key(mut self, event: Event):
        """Keys while the remote picker is open (ESC is handled by the
        overlay router): arrows / paging / Home / End move, a printable
        key jumps to the first remote starting with what's been typed so
        far, Enter pushes to the highlighted one."""
        var key = event.key
        var length = len(self._remotes)
        if key == KEY_ENTER:
            self._push_to_selected_remote()
            return
        if picker_nav_key(key, length, self._remote_selection):
            return
        if key == KEY_HOME:
            self._remote_selection = 0
            return
        if key == KEY_END:
            self._remote_selection = length - 1
            return
        if is_type_ahead_key(event):
            var hit = type_ahead_pick(self._type_ahead, self._remotes, chr(Int(key)))
            if hit >= 0:
                self._remote_selection = hit

    def _remote_picker_mouse(mut self, event: Event):
        """A click selects a remote; clicking the highlighted one pushes."""
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed \
                or event.motion:
            return
        var r = self._remote_list_rect
        if not r.contains(event.pos):
            return
        var index = self._remote_scroll + (event.pos.y - r.a.y)
        if index >= len(self._remotes):
            return
        if index == self._remote_selection:
            self._push_to_selected_remote()
        else:
            self._remote_selection = index

    def _push_to_selected_remote(mut self):
        """``git push <remote> HEAD``: the current branch to the same-named
        branch on the chosen remote, whatever its configured upstream."""
        if self._remote_selection < 0 or self._remote_selection >= len(self._remotes):
            return
        var remote = self._remotes[self._remote_selection]
        self._close_overlay()
        var argv = string_list(String("push"), remote, String("HEAD"))
        self._start_git_op(_GITOP_PUSH, String("git push ") + remote, argv)

    def _run_checkout(mut self):
        """``git checkout`` the selected branch. Already-current branch is
        a no-op flash rather than a git invocation, so Space on the ``*``
        row doesn't spin the runner for nothing. Open editors pick up the
        new file contents through the desktop's usual external-change
        poll."""
        if self.selected_branch < 0 or self.selected_branch >= len(self.branches):
            self._show_status(String("No branch selected."), False)
            return
        var branch_info = self.branches[self.selected_branch]
        if branch_info.is_current:
            self._show_status(
                String("Already on ") + branch_info.name, True,
            )
            return
        var argv = string_list(String("checkout"))
        if branch_info.is_remote():
            # Checking out ``origin/x`` itself would detach HEAD. Switch to
            # the local branch of that name, creating it to track this
            # one when there isn't one yet.
            var local = branch_info.remote_branch_name()
            if not self._has_local_branch(local):
                argv.append(String("--track"))
                argv.append(branch_info.name)
            else:
                argv.append(local)
            self._git_checkout_branch = local^
        else:
            argv.append(branch_info.name)
            self._git_checkout_branch = branch_info.name.copy()
        self._start_git_op(
            _GITOP_CHECKOUT, String("git checkout"), argv,
        )

    def _has_local_branch(self, name: String) -> Bool:
        for ref branch in self.branches:
            if not branch.is_remote() and branch.name == name:
                return True
        return False

    def _run_merge(mut self):
        """``M`` on the Branches panel: integrate the selected branch into
        the checked-out one — but ask *how* first.

        The two answers are the two shapes a repo's history can take, and
        which one a project wants isn't something we can infer:

        * ``m`` — ``git merge --no-ff``: a merge commit, both histories
          preserved, the integration itself recorded as an event.
        * ``r`` — ``git rebase``: straight history. Nothing new is
          recorded, and the replayed commits get new SHAs, so the
          rewrite always lands on the topic branch and never on the
          main line — which of the two that is decides the direction.
          See ``_confirm_merge_rebase``.

        ``--no-ff`` rather than a bare ``git merge`` because the choice
        has to mean what it says: bare merge silently fast-forwards when
        it can, which is the *other* option's outcome. The same reasoning
        makes ``--no-edit`` explicit — git decides whether to open an
        editor partly from whether stdout is a terminal, and a git op
        blocking forever on an editor we never show would be the worst
        possible answer.

        Neither answer gets a second confirmation. git refuses both
        outright when the worktree is dirty, a merge that starts is undone
        with ``git merge --abort`` and a rebase with ``git rebase
        --abort``, and either one stopping on a conflict exits non-zero,
        so it surfaces as git's own diagnostic rather than as success."""
        if not self._pick_integration_source():
            return
        self.overlay = _OVERLAY_MERGE_CHOICE
        self.overlay_input = TextField()
        self.overlay_message = String("Bring ") + self._git_merge_branch \
            + String(" into ") + self._current_branch_name() + String(":")

    def _pick_integration_source(mut self) -> Bool:
        """Validate the Branches selection as something to integrate and
        stash it in ``_git_merge_branch``. False (with the reason on the
        status line) when there's nothing to do.

        Shared by both entry points — ``M``, which then asks how, and
        ``r``, which is the answer — so the two can't drift on which
        selections they accept."""
        if self.selected_branch < 0 or self.selected_branch >= len(self.branches):
            self._show_status(String("No branch selected."), False)
            return False
        var branch_info = self.branches[self.selected_branch]
        if branch_info.is_current:
            self._show_status(
                String("Can't merge ") + branch_info.name + String(" into itself."),
                False,
            )
            return False
        if branch_info.is_remote():
            # The rebase chain checks the selected branch out and rewrites
            # it, which a remote-tracking ref can't be.
            self._show_status(
                branch_info.name + String(" is a remote branch — Space checks out")
                + String(" a local one to merge or rebase."),
                False,
            )
            return False
        if self._refuse_if_git_busy():
            return False
        self._git_merge_branch = branch_info.name.copy()
        # Whether the selected branch is the main line, so the choice box
        # can name the branch the straight-history answer rewrites without
        # spawning git every frame. ``_confirm_merge_rebase`` does its own
        # check — this one only decides what the user is shown.
        self._merge_branch_is_main = branch_info.name == main_line_branch(self.root)
        return True

    def _run_rebase(mut self):
        """``r`` on the Branches panel: integrate the selected branch
        into the checked-out one with straight history, no question asked.

        ``M`` exists because *whether* to make a merge commit isn't
        something we can infer — but ``r`` is that question already
        answered, so there's nothing left to ask. It runs exactly what
        the overlay's ``r`` runs; see ``_confirm_merge_rebase`` for the
        rebase-then-fast-forward chain and why the argument order
        matters.

        Costs ``r`` as a type-to-jump letter on this pane, the same trade
        ``M`` / ``d`` / ``o`` already make.

        Which branch ends up rewritten depends on which side is the
        main line — see ``_confirm_merge_rebase``, which owns that for
        both entry points."""
        if not self._pick_integration_source():
            return
        self._confirm_merge_rebase()

    def _current_branch_name(self) -> String:
        """Name of the checked-out branch as the branch list reports it,
        or ``HEAD`` when nothing is tagged current (detached HEAD, or a
        list we haven't fetched yet). Only used for overlay wording."""
        for ref branch in self.branches:
            if branch.is_current:
                return branch.name.copy()
        return String("HEAD")

    def _confirm_merge_commit(mut self):
        """``m`` in the merge-style overlay — the merge-commit answer."""
        var name = self._git_merge_branch.copy()
        self._close_overlay()
        if len(name.as_bytes()) == 0:
            return
        var argv = string_list(
            String("merge"), String("--no-ff"), String("--no-edit"), name,
        )
        self._git_merge_branch = name^
        self._start_git_op(
            _GITOP_MERGE, String("git merge"), argv,
        )

    def _confirm_merge_rebase(mut self):
        """``r`` — the straight-history answer. Which branch gets
        rewritten depends on which side of the pair is the main line,
        because **the main line must never be the one rewritten**.

        Standing on a *topic* branch with the main line selected — "get
        my branch up to date on top of master" — is one command::

            git rebase <selected>           # replay HEAD onto selected

        That rewrites the branch you're standing on, which is the topic
        branch, whose commits are the unpublished ones. The selected
        branch doesn't move at all.

        Standing on the *integration* branch with a topic selected —
        a forge's "Rebase and merge" — is three::

            git rebase <current> <selected> # replay selected onto current
            git checkout <current>
            git merge --ff-only <selected>

        Here the one-command form would be wrong: run from ``<current>``
        it replays *current's* commits, and when current is ``main``
        those are already pushed, so the local branch silently diverges
        from its upstream and the next pull reports "have diverged, N and
        M different commits each" and manufactures a merge that
        reintroduces the originals. So the rewrite lands on the topic
        branch again and the integration branch only moves forward.
        ``--ff-only`` is load-bearing: after the rebase the fast-forward
        is guaranteed, so if it somehow isn't, that's a bug worth failing
        on rather than a merge commit papered over in the answer that
        exists to avoid merge commits. Those steps are chained in
        ``tick`` as they reap; a failure at any step stops the chain and
        reports (see ``_advance_rebase_chain``).

        Both branches of that ``if`` rewrite the topic branch and leave
        the main line's SHAs alone — which is what makes "rebase the main
        line onto something else" unreachable rather than merely
        discouraged. The main line is recognized by name
        (``main_line_branch``): a repo whose integration branch is called
        something else falls through to the three-command form, exactly
        as it did before this distinction existed."""
        var name = self._git_merge_branch.copy()
        var start_branch = self._current_branch_name()
        self._close_overlay()
        if len(name.as_bytes()) == 0:
            return
        if start_branch == String("HEAD"):
            # Detached HEAD: no branch ref to rewrite or to fast-forward,
            # so neither shape has anywhere to land.
            self._show_status(
                String("Not on a branch — check one out first."), False,
            )
            return
        self._git_merge_branch = name.copy()
        self._rebase_start_branch = start_branch.copy()
        var argv = string_list(String("rebase"))
        if name == main_line_branch(self.root):
            # Topic branch onto the main line: one command, nothing
            # chained after it, and the main line is untouched.
            self._rebase_step = 0
            self._rebase_rewrote_current = True
            argv.append(name^)
        else:
            self._rebase_step = 1
            self._rebase_rewrote_current = False
            argv.append(start_branch^)
            argv.append(name^)
        self._start_git_op(
            _GITOP_REBASE, String("git rebase"), argv,
        )
        if self._git_op == _GITOP_NONE:
            # Spawn refused or failed; don't leave the chain armed.
            self._rebase_step = 0
            self._rebase_start_branch = String("")

    def _advance_rebase_chain(mut self, ok: Bool) -> Bool:
        """Called as each step of the straight-history chain reaps.
        Returns True when another step was started, meaning the caller
        should report nothing yet.

        A failed step ends the chain where it stands. That deliberately
        leaves the repo mid-operation (a conflicted rebase keeps its
        state so it can be resolved and continued); we just stop driving
        it and let the normal failure reporting say so."""
        if self._rebase_step == 0:
            return False
        if not ok:
            self._rebase_step = 0
            return False
        var start_branch = self._rebase_start_branch.copy()
        var name = self._git_merge_branch.copy()
        if len(start_branch.as_bytes()) == 0 or len(name.as_bytes()) == 0:
            self._rebase_step = 0
            return False
        var argv = List[String]()
        var kind: GitOut
        if self._rebase_step == 1:
            # The rebase left HEAD on the topic branch; go back to the
            # branch we're integrating into.
            self._rebase_step = 2
            argv.append(String("checkout"))
            argv.append(start_branch^)
            kind = GIT_OUT_CHECKOUT
        elif self._rebase_step == 2:
            self._rebase_step = 3
            argv.append(String("merge"))
            argv.append(String("--ff-only"))
            argv.append(name^)
            kind = GIT_OUT_MERGE
        else:
            # Last step reaped ok — the chain is done.
            # ``_rebase_start_branch`` stays set until ``tick`` has used it
            # to name the branches in the success flash; tick clears it
            # with the other op state.
            self._rebase_step = 0
            return False
        self._start_git_op(
            _GITOP_REBASE, String("git rebase"), argv,
        )
        if self._git_op == _GITOP_NONE:
            self._rebase_step = 0
            return False
        # ``_start_git_op`` armed the classifier for a rebase; this step is
        # a checkout / merge and prints that shape of output instead.
        self._output_kind = kind
        return True

    def _delete_selected_branch(mut self):
        """``d`` on the Branches panel.

        Deletes the selected branch outright when its work is already on
        the repo's main line, and pops a confirm when it isn't —
        that's the only case where the keystroke would destroy commits.
        ``branch_is_merged`` decides that by content rather than
        ancestry, so a branch that was rebased or squash-merged into main
        deletes without ceremony. It also answers False for the main
        branch itself and for a repo with no ``main`` / ``master``, so
        both of those route through the confirm too.

        The current branch is refused up front: git won't delete the
        branch you're standing on, and saying so is friendlier than
        relaying its error."""
        if self._refuse_if_git_busy():
            return
        if self.selected_branch < 0 or self.selected_branch >= len(self.branches):
            self._show_status(String("No branch selected."), False)
            return
        var branch_info = self.branches[self.selected_branch]
        if branch_info.is_remote():
            self._delete_selected_remote_branch(branch_info)
            return
        if branch_info.is_current:
            self._show_status(
                String("Can't delete the checked-out branch ") + branch_info.name
                + String("."),
                False,
            )
            return
        if branch_is_merged(self.root, branch_info.name):
            self._start_branch_delete(branch_info.name)
            return
        self._git_delete_branch = branch_info.name.copy()
        self.overlay = _OVERLAY_DELETE_BRANCH_CONFIRM
        self.overlay_input = TextField()
        self.overlay_action = String("delete")
        var main = main_line_branch(self.root)
        if len(main.as_bytes()) == 0:
            self.overlay_message = String("Delete ") + branch_info.name \
                + String("? No main/master to check it against.")
        elif main == branch_info.name:
            self.overlay_message = String("Delete ") + branch_info.name \
                + String(" — this repo's main branch?")
        else:
            self.overlay_message = String("Delete ") + branch_info.name \
                + String("? NOT merged into ") + main \
                + String("; commits will be lost.")

    def _delete_selected_remote_branch(mut self, branch_info: GitBranch):
        """``d`` on a remote-tracking row: delete the branch on its remote.

        Never without asking — this reaches past the local repo, and
        unlike a local ``branch -D`` there's no reflog on our side of the
        wire to recover it from. When the work is already on the main
        line a confirm is enough; otherwise the first
        ``_REMOTE_DELETE_TYPED_PREFIX`` characters of the name have to be
        typed, so it can't happen on a reflexive Enter.

        ``branch_is_merged`` compares against the local main line by
        name, so ``origin/main`` would look merged into ``main``; the
        remote's own main line is forced down the typed path."""
        var short = branch_info.remote_branch_name()
        self._git_delete_branch = branch_info.name.copy()
        self._git_delete_remote = branch_info.remote.copy()
        self.overlay_input = TextField()
        var main = main_line_branch(self.root)
        var is_main = short == String("main") or short == String("master") \
            or short == main
        if not is_main and branch_is_merged(self.root, branch_info.name):
            self.overlay = _OVERLAY_DELETE_BRANCH_CONFIRM
            self.overlay_action = String("delete")
            self.overlay_message = String("Delete ") + short \
                + String(" on ") + branch_info.remote + String("? Merged into ") \
                + main + String(".")
            return
        self.overlay = _OVERLAY_DELETE_REMOTE_TYPED
        if is_main:
            self.overlay_message = String("Delete ") + short \
                + String(" on ") + branch_info.remote \
                + String(" — the main branch?")
        elif len(main.as_bytes()) == 0:
            self.overlay_message = String("Delete ") + short \
                + String(" on ") + branch_info.remote \
                + String("? No main/master to check it against.")
        else:
            self.overlay_message = String("Delete ") + short \
                + String(" on ") + branch_info.remote + String("? NOT merged into ") \
                + main + String(".")

    def _remote_delete_prefix(self) -> String:
        """What the typed confirm wants: the first
        ``_REMOTE_DELETE_TYPED_PREFIX`` codepoints of the branch's name
        on its remote (the whole name when it's shorter)."""
        var name = strip_remote_prefix(
            self._git_delete_branch, self._git_delete_remote,
        )
        var out = String("")
        var n = 0
        for cp in name.codepoint_slices():
            if n == _REMOTE_DELETE_TYPED_PREFIX:
                break
            out += cp
            n += 1
        return out^

    def _open_branch_compare(mut self):
        """``o`` on the Branches panel: open the selected branch's GitHub
        compare page, which is the create-a-pull-request form with base
        set to the repo's default branch.

        Refused for ``main`` / ``master`` — the compare against the base
        branch itself is empty, so the keystroke would open a page with
        nothing on it. Also refused when the branch's push remote isn't
        GitHub, where saying so beats launching a browser at a URL scheme
        that forge doesn't use.

        The URL goes into ``pending_open_url`` rather than straight to
        ``open_url``: the browser launch belongs on the Desktop side, out
        of the key-dispatch path, and that's the same route the clickable
        URLs in the branch log already take.
        """
        if self.selected_branch < 0 or self.selected_branch >= len(self.branches):
            self._show_status(String("No branch selected."), False)
            return
        var branch_info = self.branches[self.selected_branch]
        var short = branch_info.remote_branch_name()
        if short == String("main") or short == String("master"):
            self._show_status(
                String("Nothing to compare — ") + branch_info.name
                + String(" is the base branch."),
                False,
            )
            return
        var url = github_compare_url(self.root, short, branch_info.remote)
        if len(url.as_bytes()) == 0:
            self._show_status(
                String("No GitHub remote for this repo."), False,
            )
            return
        self.pending_open_url = url^
        self._show_status(
            String("Opening compare for ") + branch_info.name + String("…"), True,
        )

    def _confirm_delete_branch(mut self):
        var name = self._git_delete_branch.copy()
        var remote = self._git_delete_remote.copy()
        self._close_overlay()
        if len(name.as_bytes()) == 0:
            return
        if len(remote.as_bytes()) > 0:
            self._start_remote_branch_delete(name, remote)
            return
        self._start_branch_delete(name)

    def _start_remote_branch_delete(mut self, name: String, remote: String):
        """Spawn ``git push <remote> --delete <branch>``. ``name`` is the
        remote-tracking ref (``origin/feature``); git prunes it locally
        once the remote accepts the delete, so the refresh drops the
        row."""
        var short = strip_remote_prefix(name, remote)
        if short == name:
            return
        var argv = string_list(String("push"), remote, String("--delete"), short)
        self._git_delete_branch = name.copy()
        self._git_delete_remote = remote.copy()
        self._start_git_op(
            _GITOP_REMOTE_BRANCH_DELETE, String("git push --delete"), argv,
        )

    def _start_branch_delete(mut self, name: String):
        """Spawn ``git branch -D``.

        Always ``-D``, never ``-d``, because by the time we get here the
        safety question is already settled — either ``branch_is_merged``
        proved the work is on the main line, or the user answered the
        confirmation. Letting git re-litigate it with ``-d`` would only
        produce confusing failures, and for two distinct reasons: ``-d``
        judges by ancestry, so it refuses exactly the rebased and
        squash-merged branches this feature exists to delete; and it
        judges against **HEAD**, not the main line, so it would also
        refuse a plainly-merged branch whenever you happen to be standing
        on some other feature branch."""
        var argv = string_list(String("branch"), String("-D"), name)
        self._git_delete_branch = name.copy()
        self._start_git_op(
            _GITOP_BRANCH_DELETE, String("git branch -D"), argv,
        )

    def _submit_commit(mut self):
        var msg = self.overlay_input.text
        if len(msg.as_bytes()) == 0:
            self._show_status(String("Empty commit message."), False)
            return
        var argv = string_list(String("commit"), String("-m"), msg)
        # Remember the message so a hook rejection / other failure can
        # repopulate the prompt next time — ``tick`` clears this on a
        # successful reap.
        self._pending_commit_message = msg.copy()
        # Close the commit-message overlay first so the spinner popup
        # isn't drawn behind the modal box. ``_start_git_op`` will flash
        # an inline status overlay on failure.
        self._close_overlay()
        self._start_git_op(
            _GITOP_COMMIT, String("git commit"), argv,
        )

    def _submit_reword(mut self):
        """Apply the edited message to ``_reword_sha``.

        Two strategies, because only one of them is cheap:

        * **The tip** — ``git commit --amend --only -m <msg>``. Touches
          nothing but HEAD's message, and leaves the index and worktree
          alone: without ``--only`` the amend took in whatever was staged.
        * **An older commit** — write a copy of it carrying the new
          message (``create_reworded_commit``, a pure object-store write),
          then ``git rebase --onto <new> <old>`` to replay its children
          onto the copy, on the current branch (naming ``HEAD`` as the
          branch to rebase left HEAD detached, and the branch where it
          was). Those children keep their trees, so the
          replay is content-identical and can't raise a conflict; only the
          message differs. ``--autostash`` covers a dirty worktree, which
          rebase would otherwise refuse outright.

        Both are guarded by ``_open_reword_prompt``: unpushed only, and no
        merges in the replayed range.
        """
        if len(self.overlay_editor.text_snapshot().strip().as_bytes()) == 0:
            self._show_status(String("Empty commit message."), False)
            return
        var msg = self.overlay_editor.text_snapshot()
        var sha = self._reword_sha.copy()
        if len(sha.as_bytes()) == 0:
            self._close_overlay()
            return
        var argv = List[String]()
        if self._reword_is_head:
            argv.append(String("commit"))
            argv.append(String("--amend"))
            argv.append(String("--only"))
            argv.append(String("-m"))
            argv.append(msg)
        else:
            # Build the replacement object first: if this fails there's
            # nothing to undo, and the editor is still open with the
            # user's text intact.
            var new_sha = create_reworded_commit(self.root, sha, msg)
            if len(new_sha.as_bytes()) == 0:
                self._show_status(
                    String("Could not rewrite ") + sha + String("."), False,
                )
                return
            argv.append(String("rebase"))
            argv.append(String("--autostash"))
            argv.append(String("--onto"))
            argv.append(new_sha)
            argv.append(sha)
        self._close_overlay()
        self._start_git_op(
            _GITOP_REWORD, String("git reword"), argv,
        )

    def _confirm_amend(mut self):
        var argv = string_list(String("commit"), String("--amend"), String("--no-edit"))
        self._close_overlay()
        self._start_git_op(
            _GITOP_AMEND, String("git amend"), argv,
        )

    def _confirm_revert(mut self):
        if self.selected_file < 0 or self.selected_file >= len(self.files):
            self._close_overlay()
            return
        var file = self.files[self.selected_file]
        var untracked = file.is_untracked()
        var argv = List[String]()
        if untracked:
            argv.append(String("clean"))
            argv.append(String("-f"))
            argv.append(String("--"))
            argv.append(file.path)
        else:
            argv.append(String("checkout"))
            argv.append(String("HEAD"))
            argv.append(String("--"))
            argv.append(file.path)
        self._git_revert_path = file.path
        self._git_revert_untracked = untracked
        self._close_overlay()
        self._start_git_op(
            _GITOP_REVERT, String("git revert"), argv,
        )

    def tick(mut self):
        """Drain the in-flight git child (if any). When it reaps, refresh
        the affected panels and report the summary — as a self-expiring
        sub-title flash on success, as a modal on failure (see
        ``_show_status``).

        Safe to call every frame regardless of whether anything's in
        flight; returns immediately when idle. We deliberately *don't*
        gate on ``self.active`` — if the modal got closed while a child
        was still running (e.g. the user Enter'd a file to open it), we
        still need to drain the pipes and reap the pid here so the
        child doesn't get orphaned with a full kernel pipe buffer."""
        # Age out the previous success flash. Ahead of the early returns
        # below: the flash outlives the op that set it, so its expiry
        # can't be gated on one being in flight.
        self._expire_flash()
        # Notice on-disk git changes we didn't cause and reload (no-op while
        # one of our ops is in flight — it gates on ``_git_op``).
        self._poll_external_change()
        if self._git_op == _GITOP_NONE:
            return
        var maybe = self.git_runner.tick()
        self._follow_op_tests()
        # Classify what's arrived so far — a child that turns out to be
        # streaming a build log gets the whole view while it still has
        # something to show, not a summary after the fact.
        self._promote_if_interesting()
        if not maybe:
            return
        var r = maybe.value()
        var finished = self._git_op
        self._git_op = _GITOP_NONE
        # Modal closed mid-op: reap and drop. Nothing to flash and
        # ``_refresh_full`` would re-fetch state we no longer display;
        # ``close`` already reset the op's arguments, rebase steps
        # included — whatever step was in flight is the last one we drive.
        if not self.active:
            return
        var ok = r.ok()
        # Three fates, decided here: a routine success reports through the
        # non-modal flash, anything else opens the full-screen log. See
        # ``git_output`` for what "routine" means and why the test is
        # "every line was expected" rather than "nothing looked wrong".
        var routine = ok and not self._output_promoted
        if routine:
            var kind = self._output_kind
            routine = self._output_matchers.is_routine(kind, r.output)
        # git writes progress and its summary to stdout or stderr depending
        # on the command; the runner captures both into one stream, and its
        # last non-empty line is the one-line summary.
        var summary = _last_nonempty_line(r.output)
        # Straight-history integration is a chain of git commands; keep
        # this step's output, start the next one, and report nothing until
        # the chain either finishes or stops on a failure.
        if self._rebase_step > 0:
            append_in_place(self._rebase_log, r.output)
            if not routine:
                self._rebase_noisy = True
            if self._advance_rebase_chain(ok):
                return
            r.output = self._rebase_log.copy()
            self._rebase_log = String("")
            routine = ok and not self._rebase_noisy
            self._rebase_noisy = False
            # A clean chain reports through its own one-liner below —
            # git's per-step chatter names the topic branch it rewrote,
            # which reads like the wrong thing happened.
            summary = String("") if routine else _last_nonempty_line(r.output)
        var fallback: String
        if finished == _GITOP_COMMIT:
            fallback = String("commit ok") if ok else String("commit failed")
        elif finished == _GITOP_AMEND:
            fallback = String("amend ok") if ok else String("amend failed")
        elif finished == _GITOP_PULL:
            fallback = String("pull ok") if ok else String("pull failed")
        elif finished == _GITOP_PUSH:
            fallback = String("push ok") if ok else String("push failed")
        elif finished == _GITOP_REVERT:
            if ok and self._git_revert_untracked:
                fallback = String("removed untracked file")
            elif ok:
                fallback = String("reverted ") + self._git_revert_path
            else:
                fallback = String("revert failed")
        elif finished == _GITOP_CHECKOUT:
            if ok:
                fallback = String("switched to ") + self._git_checkout_branch
            else:
                fallback = String("checkout failed")
        elif finished == _GITOP_MERGE:
            if ok:
                fallback = String("merged ") + self._git_merge_branch
            else:
                fallback = String("merge failed")
        elif finished == _GITOP_REBASE:
            if ok:
                # Name the branch that actually moved — the two shapes
                # rewrite opposite sides of the pair.
                if self._rebase_rewrote_current:
                    fallback = String("rebased ") + self._rebase_start_branch \
                        + String(" onto ") + self._git_merge_branch
                else:
                    fallback = String("rebased ") + self._git_merge_branch \
                        + String(" into ") + self._rebase_start_branch
            else:
                fallback = String("rebase failed")
        elif finished == _GITOP_REWORD:
            if ok:
                fallback = String("reworded ") + self._reword_sha
            else:
                fallback = String("reword failed")
        elif finished == _GITOP_BRANCH_DELETE:
            if ok:
                fallback = String("deleted ") + self._git_delete_branch
            else:
                fallback = String("delete failed")
        elif finished == _GITOP_REMOTE_BRANCH_DELETE:
            if ok:
                fallback = String("deleted ") + self._git_delete_branch \
                    + String(" on the remote")
                # Push's last line is `` - [deleted]  feature``, which
                # says less than our own one-liner.
                if routine:
                    summary = String("")
            else:
                fallback = String("remote delete failed")
        else:
            fallback = String("done") if ok else String("failed")
        var had_output = len(summary.as_bytes()) > 0
        var msg: String
        if had_output:
            msg = summary^
        else:
            msg = fallback^
        if ok:
            self._refresh_full()
        if finished == _GITOP_COMMIT and ok:
            self._pending_commit_message = String("")
        if finished == _GITOP_CHECKOUT and ok:
            # Branches sort by most recent commit, so the refreshed list
            # can have moved the row we just checked out — follow it by
            # name rather than leaving the cursor on whatever slid in.
            var switched = self._git_checkout_branch.copy()
            self._select_branch_by_name(switched)
        if routine:
            self._show_status(msg^, True)
        elif had_output:
            # Everything git said, not just the last line — the reason the
            # output was worth stopping for is usually several lines up.
            self._open_output_overlay(r.output.copy())
        else:
            # Silent failure (a spawn that died, a command with no
            # diagnostic): our own one-liner is all there is to show.
            self._show_status(msg^, False)
        self._git_op_label = String("")
        if finished == _GITOP_REVERT:
            self._git_revert_path = String("")
            self._git_revert_untracked = False
        if finished == _GITOP_CHECKOUT:
            self._git_checkout_branch = String("")
        if finished == _GITOP_MERGE or finished == _GITOP_REBASE:
            self._git_merge_branch = String("")
            self._rebase_start_branch = String("")
        if finished == _GITOP_BRANCH_DELETE or finished == _GITOP_REMOTE_BRANCH_DELETE:
            self._git_delete_branch = String("")
            self._git_delete_remote = String("")
        if finished == _GITOP_REWORD:
            self._reword_sha = String("")
            self._reword_is_head = False

    def _handle_overlay_key(mut self, event: Event) -> Bool:
        """Route key events while an overlay is active. Returns True to
        keep events from leaking to the underlying view."""
        var key = event.key
        if self.overlay == _OVERLAY_STATUS:
            # Any key dismisses the status flash. Pressing ESC again
            # afterwards closes the modal (normal handler runs next
            # frame).
            self._close_overlay()
            return True
        if self.overlay == _OVERLAY_OUTPUT:
            # Tab flips between the hooks' test results and git's output.
            if key == KEY_TAB and self.op_tests.report.reporting():
                self._output_shows_tests = not self._output_shows_tests
                return True
            if self._output_shows_tests:
                if key == KEY_ESC:
                    self._close_overlay()
                    return True
                # Up / Down / Home / End pick a test, Page Up / Down
                # scroll its detail, Enter opens it.
                if self.op_tests.handle_key(event):
                    self._open_op_test_link()
                    return True
                if key == KEY_ENTER:
                    self._close_overlay()
                return True
            # A log is for reading, so arrows scroll it and only an
            # explicit ESC / Enter closes — "any key dismisses" would make
            # it impossible to page through.
            if key == KEY_ESC or key == KEY_ENTER:
                self._close_overlay()
                return True
            if key == KEY_UP:
                self._scroll_output_overlay(-1)
                return True
            if key == KEY_DOWN:
                self._scroll_output_overlay(1)
                return True
            if key == KEY_PAGEUP:
                self._scroll_output_overlay(-_OUTPUT_PAGE)
                return True
            if key == KEY_PAGEDOWN:
                self._scroll_output_overlay(_OUTPUT_PAGE)
                return True
            if key == KEY_HOME:
                self.overlay_output_scroll = 0
                return True
            if key == KEY_END:
                self.overlay_output_scroll = 1 << 30
                return True
            return True
        if key == KEY_ESC:
            self._close_overlay()
            return True
        if self.overlay == _OVERLAY_EDIT_MSG:
            # Cmd/Ctrl+Enter saves; plain Enter is a newline (the text
            # area handles it and deliberately leaves the chord alone).
            #
            # Both modifiers are accepted so one binding covers the native
            # host (⌘) and the terminal (Ctrl). The terminal only sees the
            # modifier on Enter when its emulator honors the
            # modifyOtherKeys=2 / kitty request ``Terminal.start`` sends —
            # true for xterm, kitty, iTerm2, WezTerm, Alacritty, but *not*
            # macOS Terminal.app, which delivers Ctrl+Enter as a bare CR.
            # That's why Save is also a real button: clicking it is the
            # keyboard-independent path, and it carries the chord on its
            # face so the shortcut is discoverable where it does work.
            if key == KEY_ENTER and (event.mods & (MOD_CTRL | MOD_META)) != 0:
                self._submit_reword()
                return True
            # Undo / redo aren't bound inside ``Editor.handle_key`` — the
            # Desktop dispatches them as actions from its hotkey table,
            # and that path never runs while this modal owns input. Route
            # the same chords (⌘Z / ⌘⇧Z / ⌘Y, Ctrl equivalents too) to the
            # embedded editor's own history so the message box has real
            # undo rather than a dead shortcut.
            var chord_mods = (event.mods & (MOD_CTRL | MOD_META)) != 0
            if chord_mods and key == UInt32(ord("z")):
                if (event.mods & MOD_SHIFT) != 0:
                    _ = self.overlay_editor.redo()
                else:
                    _ = self.overlay_editor.undo()
                return True
            if chord_mods and key == UInt32(ord("y")):
                _ = self.overlay_editor.redo()
                return True
            if self.overlay_editor.handle_key(event, self._reword_area_rect):
                return True
            # Swallow anything else so a stray key can't reach the list
            # underneath while a modal editor is open.
            return True
        if self.overlay == _OVERLAY_DELETE_REMOTE_TYPED:
            if key == KEY_ENTER:
                if self.overlay_input.text == self._remote_delete_prefix():
                    self._confirm_delete_branch()
                return True
            _ = self.overlay_input.handle_key(event)
            return True
        if self.overlay == _OVERLAY_COMMIT:
            if key == KEY_ENTER:
                self._submit_commit()
                return True
            var r = self.overlay_input.handle_key(event)
            if r.consumed:
                return True
            return True
        if self.overlay == _OVERLAY_MERGE_CHOICE:
            # Its own answer keys, and deliberately no default on Enter:
            # the two outcomes are different enough that guessing which one
            # a stray Return meant would be worse than doing nothing.
            if key == _KEY_M_LOWER or key == _KEY_M_UPPER:
                self._confirm_merge_commit()
            elif key == _KEY_R_LOWER or key == _KEY_R_UPPER:
                self._confirm_merge_rebase()
            return True
        if self.overlay == _OVERLAY_REMOTE_PICK:
            self._remote_picker_key(event)
            return True
        # Confirmation overlays: Enter does the named action. Not the
        # action's letter — 'd' is what opens three of them, so a double
        # tap would discard / delete.
        if key == KEY_ENTER:
            self._confirm_overlay()
        return True

    def _confirm_overlay(mut self):
        """Do what the open confirmation overlay names — its Enter in the
        grid, its OK button natively. A no-op on any other overlay."""
        if self.overlay == _OVERLAY_AMEND_CONFIRM:
            self._confirm_amend()
        elif self.overlay == _OVERLAY_REVERT_CONFIRM:
            self._confirm_revert()
        elif self.overlay == _OVERLAY_DISCARD_LINE_CONFIRM:
            self._confirm_discard_line()
        elif self.overlay == _OVERLAY_DELETE_BRANCH_CONFIRM:
            self._confirm_delete_branch()

    # --- mouse / drag helpers ---------------------------------------------

    def _pane_at(self, pos: Point, container_bounds: Rect) -> Int:
        """Return which sidebar pane (or -1 for "right pane / outside /
        on a splitter row") the cursor position falls in."""
        var sidebar_width = self._sidebar_width(container_bounds)
        var sidebar_right = container_bounds.a.x + sidebar_width
        if pos.x >= sidebar_right or pos.x < container_bounds.a.x:
            return -1
        var rows = self._pane_rows(container_bounds)
        if pos.y >= rows[0] and pos.y < rows[0] + rows[1]:
            return _PANE_FILES
        if pos.y >= rows[2] and pos.y < rows[2] + rows[3]:
            return _PANE_BRANCHES
        if pos.y >= rows[4] and pos.y < rows[4] + rows[5]:
            return _PANE_COMMITS
        return -1

    def _pane_row_count(self, pane: Int) -> Int:
        """How many display rows a sidebar pane's list has. Files count
        ``file_rows`` (tree view: directory headers included), which is
        the list ``scroll_files`` indexes."""
        if pane == _PANE_FILES: return len(self.file_rows)
        if pane == _PANE_BRANCHES: return len(self.branches)
        if pane == _PANE_COMMITS: return len(self.commits)
        return 0

    def _pane_view_height(self, pane: Int, container_bounds: Rect) -> Int:
        """Visible body rows of a sidebar pane — its section height less
        the header row the dock paints."""
        var rows = self._pane_rows(container_bounds)
        var height: Int
        if pane == _PANE_FILES:
            height = rows[1] - 1
        elif pane == _PANE_BRANCHES:
            height = rows[3] - 1
        elif pane == _PANE_COMMITS:
            height = rows[5] - 1
        else:
            height = 0
        return 0 if height < 0 else height

    def _pane_body(self, pane: Int, bounds: Rect) -> Rect:
        """A pane's scrolling body (its heading row excluded) in the
        modal's ``bounds``; empty when the pane isn't on screen (a
        collapsed section, the right panes the selection doesn't show).
        Its right column is where the pane's scroll bar goes."""
        var top: Int
        var height: Int
        var left: Int
        var right_end: Int
        if pane <= _PANE_COMMITS:
            var rows = self._pane_rows(bounds)
            top = rows[2 * pane]
            height = self._pane_view_height(pane, bounds)
            left = bounds.a.x + 1
            right_end = bounds.a.x + self._sidebar_width(bounds)
        else:
            var shows_file = self._driving_pane() == _PANE_FILES
            if (pane == _PANE_RIGHT_INFO) == shows_file:
                return Rect(0, 0, 0, 0)
            if pane == _PANE_RIGHT_INFO:
                top = self._list_top(bounds)
            else:
                var panes = self._right_panes(bounds)
                top = panes[0] if pane == _PANE_RIGHT_UNSTAGED else panes[2]
            height = self._right_panel_height(pane, bounds)
            left = self._diff_left(bounds)
            right_end = self._diff_right(bounds)
        if height <= 0 or right_end <= left:
            return Rect(0, 0, 0, 0)
        return Rect(left, top + 1, right_end, top + 1 + height)

    def _pane_scroll_state(self, pane: Int) -> Tuple[Int, Int]:
        """``(row count, first visible row)`` of a pane."""
        if pane == _PANE_FILES:
            return (len(self.file_rows), self.scroll_files)
        if pane == _PANE_BRANCHES:
            return (len(self.branches), self.scroll_branches)
        if pane == _PANE_COMMITS:
            return (len(self.commits), self.scroll_commits)
        ref panel = self._panel(pane)
        return (len(panel.lines), panel.scroll)

    def _set_pane_scroll(mut self, pane: Int, scroll: Int, bounds: Rect):
        """Scroll a pane to ``scroll`` (its scroll bar's answer): the
        view moves, the selection / cursor stay where they are unless
        they'd leave the view (a right panel's line cursor follows)."""
        if pane <= _PANE_COMMITS:
            var current = self._pane_scroll_state(pane)[1]
            self._scroll_pane_view(pane, scroll - current, bounds)
            return
        var height = self._right_panel_height(pane, bounds)
        var current = self._panel(pane).scroll
        _scroll_panel(self._panel(pane), scroll - current, height)

    def _scroll_pane_view(
        mut self, pane: Int, delta: Int, container_bounds: Rect,
    ):
        """Move a sidebar pane's viewport without touching its selection
        — what the wheel does everywhere else in the app (`file_tree`,
        `dir_browser`, the right-hand diff panels), and what the sidebar
        pointedly did not.

        It used to move the *selection* one row per notch instead, which
        made an aggressive wheel spin feel stuck: the list crawled a
        single row per notch (2000 notches to cross a 2000-file tree,
        against three rows a notch for every other list), and because
        each notch changed the selection it also asked for a right-panel
        rebuild — a ``git show`` spawn per side plus a tokenize — that
        the settle debounce then had to swallow. Scrolling the view
        instead makes the whole question moot: the selection doesn't
        move, so nothing rebuilds, and travel tracks the gesture.

        Focus stays put too. Wheeling over the Commits pane used to
        focus it, which swapped the right side from the selected file's
        diff to a commit log mid-spin. Clicking is how a pane is
        chosen."""
        self._input_ms = monotonic_ms()
        var count = self._pane_row_count(pane)
        var height = self._pane_view_height(pane, container_bounds)
        if height <= 0:
            # Collapsed to header-only: nothing is on screen to scroll,
            # and letting the offset run would leave the pane scrolled
            # past its end when it's expanded again.
            return
        var max_scroll = count - height
        if max_scroll < 0:
            max_scroll = 0
        if pane == _PANE_FILES:
            self.scroll_files = _clamp(self.scroll_files + delta, max_scroll)
        elif pane == _PANE_BRANCHES:
            self.scroll_branches = _clamp(
                self.scroll_branches + delta, max_scroll,
            )
        elif pane == _PANE_COMMITS:
            self.scroll_commits = _clamp(
                self.scroll_commits + delta, max_scroll,
            )

    def _right_pane_at(self, pos: Point, container_bounds: Rect) -> Int:
        """Return _PANE_RIGHT_UNSTAGED / _PANE_RIGHT_STAGED /
        _PANE_RIGHT_INFO based on which sub-panel ``pos`` falls in. -1
        when ``pos`` is outside the right side or on the splitter row."""
        var sidebar_width = self._sidebar_width(container_bounds)
        var sep_x = container_bounds.a.x + sidebar_width
        if pos.x <= sep_x or pos.x > container_bounds.b.x - 1:
            return -1
        var top = self._list_top(container_bounds)
        var bottom = self._list_bottom(container_bounds)
        if pos.y < top or pos.y >= bottom:
            return -1
        if self._driving_pane() != _PANE_FILES:
            return _PANE_RIGHT_INFO
        var panes = self._right_panes(container_bounds)
        if pos.y >= panes[0] and pos.y < panes[0] + panes[1]:
            return _PANE_RIGHT_UNSTAGED
        if pos.y >= panes[2] and pos.y < panes[2] + panes[3]:
            return _PANE_RIGHT_STAGED
        return -1

    def _info_link_at(self, pos: Point, row: Int, container_bounds: Rect) -> String:
        """URL of the link under ``pos`` in the info panel's row ``row``,
        or empty when the click missed every link.

        Links only ever land on info rows (``_emit_info``), which carry no
        gutter — selected or not, their text starts at the panel's left
        edge, which is where ``_paint_right_side`` puts the info panel."""
        if row < 0 or row >= len(self.info.lines):
            return String("")
        var body_x = self._diff_left(container_bounds)
        return self.info.link_at(row, pos.x - body_x)

    # --- native host (macOS-style and Mac OS 9 looks) ---------------------
    #
    # The host shows this view in a native window of its own. It never re-implements
    # an operation: it moves focus / selection here and then sends the
    # same key the grid would (``native_key``), or answers an overlay
    # (``native_answer``) through the method its Enter calls.

    def native_select(mut self, pane: Int, index: Int, bounds: Rect):
        """Select row ``index`` of a sidebar list (``_PANE_FILES`` /
        ``_BRANCHES`` / ``_COMMITS``); the right side follows."""
        if pane < _PANE_FILES or pane > _PANE_COMMITS:
            return
        self.focus = pane
        self.last_sidebar_focus = pane
        self._set_focused_selection(index, bounds)

    def native_cursor(mut self, pane: Int, row: Int):
        """Put a right-panel cursor on ``row`` and focus that panel."""
        if pane < _PANE_RIGHT_UNSTAGED or pane > _PANE_RIGHT_INFO:
            return
        ref panel = self._panel(pane)
        panel.cursor = max(0, min(row, len(panel.lines) - 1))
        self.focus = pane

    def native_key(
        mut self, pane: Int, key: UInt32, mods: UInt8, bounds: Rect,
        mut registry: GrammarRegistry,
    ):
        """Run the operation bound to ``key`` with ``pane`` focused (-1
        keeps the focus) — Space stages, ``d`` discards / deletes, ``M``
        merges, ``p`` pulls, …"""
        if pane >= _PANE_FILES and pane <= _PANE_RIGHT_INFO:
            self.focus = pane
            if pane <= _PANE_COMMITS:
                self.last_sidebar_focus = pane
        _ = self.handle_key(Event.key_event(key, mods), bounds, registry)

    def native_open(mut self, pane: Int, row: Int):
        """Open what a double-click opens: a file row's first change, or a
        diff / info row's jump target."""
        if pane == _PANE_FILES:
            self._submit_selected_file()
        elif pane == _PANE_RIGHT_UNSTAGED or pane == _PANE_RIGHT_STAGED:
            self._submit_jump_target(self._panel(pane).jump_target(row))
        elif pane == _PANE_RIGHT_INFO:
            if not self._expand_commit_diff(row):
                self._submit_jump_target(self.info.jump_target(row))

    def native_answer(mut self, choice: String, var text: String):
        """Answer the open overlay. ``choice`` is ``cancel`` or ``ok``
        (``merge`` / ``rebase`` for the merge question); ``text`` carries
        the commit message, the reworded message, the chosen remote's
        index, or the typed branch prefix."""
        var override = self.overlay
        if override == _OVERLAY_NONE:
            return
        if choice == String("cancel") or override == _OVERLAY_STATUS \
                or override == _OVERLAY_OUTPUT:
            self._close_overlay()
            return
        if override == _OVERLAY_COMMIT:
            self.overlay_input.set_text(text^)
            self._submit_commit()
        elif override == _OVERLAY_MERGE_CHOICE:
            if choice == String("rebase"):
                self._confirm_merge_rebase()
            else:
                self._confirm_merge_commit()
        elif override == _OVERLAY_EDIT_MSG:
            self.overlay_editor.release_search_cache()
            self.overlay_editor = self._message_editor_for(text)
            self._submit_reword()
        elif override == _OVERLAY_REMOTE_PICK:
            try:
                var remote_index = Int(text)
                if remote_index >= 0 and remote_index < len(self._remotes):
                    self._remote_selection = remote_index
                    self._push_to_selected_remote()
            except:
                pass
        elif override == _OVERLAY_DELETE_REMOTE_TYPED:
            if text == self._remote_delete_prefix():
                self._confirm_delete_branch()
        else:
            self._confirm_overlay()

    def hints(self) -> List[GitHint]:
        """The hint bar for the focused pane — painted as text in the grid,
        shown as buttons by the native host."""
        var pull = _hint(String("p"), String("pull"), UInt32(ord("p")))
        var push = _hint(String("P"), String("push"), UInt32(ord("P")), MOD_SHIFT)
        var push_to = _hint(String("^P"), String("push to…"), UInt32(ord("p")), MOD_CTRL)
        var copy = _hint(String("⌘C"), String("copy"), UInt32(ord("c")), MOD_META, False)
        var close = _hint(String("ESC"), String("close"), KEY_ESC)
        var out = List[GitHint]()
        if self.focus == _PANE_RIGHT_UNSTAGED:
            out.append(_hint(String("Up/Down"), String("line"), KEY_DOWN, 0, False))
            out.append(_hint(String("Space"), String("stage"), KEY_SPACE))
            out.append(_hint(String("d"), String("discard line"), UInt32(ord("d"))))
            out.append(pull^)
            out.append(push^)
            out.append(copy^)
            out.append(_hint(String("Left"), String("back"), KEY_LEFT, 0, False))
        elif self._is_right_focus():
            out.append(_hint(String("Up/Down"), String("line"), KEY_DOWN, 0, False))
            out.append(_hint(String("Tab"), String("panel"), KEY_TAB, 0, False))
            out.append(_hint(String("Space"), String("unstage"), KEY_SPACE))
            out.append(pull^)
            out.append(push^)
            out.append(copy^)
            out.append(_hint(String("Left"), String("back"), KEY_LEFT, 0, False))
        elif self.focus == _PANE_FILES:
            out.append(_hint(String("c"), String("commit"), UInt32(ord("c"))))
            out.append(_hint(String("A"), String("amend"), UInt32(ord("A")), MOD_SHIFT))
            out.append(_hint(String("d"), String("revert"), UInt32(ord("d"))))
            out.append(pull^)
            out.append(push^)
            out.append(push_to^)
            out.append(_hint(String("Space"), String("stage"), KEY_SPACE))
            out.append(copy^)
            out.append(_hint(String("Enter"), String("open"), KEY_ENTER))
        elif self.focus == _PANE_BRANCHES:
            out.append(_hint(String("Space"), String("switch"), KEY_SPACE))
            out.append(_hint(String("M"), String("merge"), UInt32(ord("M")), MOD_SHIFT))
            out.append(_hint(String("r"), String("rebase"), UInt32(ord("r"))))
            out.append(_hint(String("d"), String("delete"), UInt32(ord("d"))))
            out.append(_hint(String("o"), String("compare"), UInt32(ord("o"))))
            out.append(pull^)
            out.append(push^)
            out.append(push_to^)
            out.append(_hint(String("Right"), String("log"), KEY_RIGHT, 0, False))
            out.append(copy^)
        else:
            out.append(_hint(String("e"), String("reword"), UInt32(ord("e"))))
            out.append(pull^)
            out.append(push^)
            out.append(push_to^)
            out.append(_hint(String("Tab"), String("pane"), KEY_TAB, 0, False))
            out.append(_hint(String("Up/Down"), String("select"), KEY_DOWN, 0, False))
            out.append(_hint(String("Right"), String("diff"), KEY_RIGHT, 0, False))
            out.append(copy^)
            out.append(_hint(String("Enter"), String("open"), KEY_ENTER))
        out.append(close^)
        return out^

    def native_overlay_kind(self) -> String:
        match self.overlay:
            case .none:
                return String("")
            case .commit:
                return String("commit")
            case .amend_confirm:
                return String("amend")
            case .revert_confirm:
                return String("revert")
            case .status:
                return String("status")
            case .discard_line_confirm:
                return String("discard_line")
            case .delete_branch_confirm:
                return String("delete_branch")
            case .output:
                return String("output")
            case .merge_choice:
                return String("merge_choice")
            case .edit_msg:
                return String("edit_message")
            case .remote_pick:
                return String("remote_pick")
            case .delete_remote_typed:
                return String("delete_remote_typed")

    def native_overlay_text(self) -> String:
        """The overlay's prefilled text: the commit message draft, or the
        message being reworded."""
        if self.overlay == _OVERLAY_COMMIT:
            return self.overlay_input.text
        if self.overlay == _OVERLAY_EDIT_MSG:
            return self.overlay_editor.text_snapshot()
        return String("")

    def native_shows_file(self) -> Bool:
        """The right side is a file's Unstaged / Staged pair (rather than
        a branch's or commit's info panel)."""
        return self._driving_pane() == _PANE_FILES

    def native_busy(self) -> Bool:
        return self._is_git_busy()

    def native_tests(self) -> Int:
        """What a native git window shows of the op's tests (``op_tests``),
        over its content as the grid shows them over the view: 0 nothing,
        1 the hooks are running them, 2 the output overlay's results page
        (Tab, or its Git Output button, flips to git's output)."""
        if not self.op_tests.report.reporting():
            return 0
        if self.git_runner.is_active():
            return 1
        if self.overlay == _OVERLAY_OUTPUT and self._output_shows_tests:
            return 2
        return 0

    def native_tests_title(self) -> String:
        return String(self._op_tests_title(self.native_tests() == 1).strip())

    def native_tests_available(self) -> Bool:
        """The output overlay has a results page to flip to."""
        return self.overlay == _OVERLAY_OUTPUT \
            and self.op_tests.report.reporting()

    def native_busy_label(self) -> String:
        """What's running, with the progress of the tests its hooks run
        (``git commit · 45/120 · 1 failed``); empty while idle."""
        if not self._is_git_busy():
            return String("")
        return self.git_runner.label + self.git_runner.title_suffix

    def native_typed_prefix(self) -> String:
        if self.overlay != _OVERLAY_DELETE_REMOTE_TYPED:
            return String("")
        return self._remote_delete_prefix()

    def native_merge_branch_is_main(self) -> Bool:
        return self._merge_branch_is_main

    def native_panels(
        mut self, mut registry: GrammarRegistry, bounds: Rect,
    ):
        """Build the right-side panels for the current selection (paint
        does this in-grid; the native host has no paint)."""
        self._ensure_right_panels(registry, bounds)

    def consume_open_url(mut self) -> String:
        """Take the URL queued by a click on a commit-message link (empty
        when there is none). The desktop calls this after dispatching an
        event and passes any result to ``open_url``."""
        var u = self.pending_open_url
        self.pending_open_url = String("")
        return u^

    def _submit_jump_target(mut self, target: Tuple[String, Int]):
        _ = self._try_submit_jump(target[0], target[1])

    def _try_submit_jump(
        mut self, var path: String, line: Int,
    ) -> Bool:
        """Set the submission contract for ``selected_path`` /
        ``selected_line`` and flag ``submitted``. Caller has already
        decided this should fire (e.g. a double-click landed on a
        body row with a valid file mapping)."""
        if len(path.as_bytes()) == 0 or line <= 0:
            return False
        self.selected_path = path^
        self.selected_line = line
        self.submitted = True
        return True

    def _submit_selected_file(mut self):
        """Open the currently-selected Files-pane row, landing on its
        first change rather than the top of the file. Shared by the
        Enter key and the double-click handler. Prefers the worktree
        diff, falling back to the staged diff when a file is only
        staged."""
        if not (0 <= self.selected_file and self.selected_file < len(self.files)):
            return
        self._ensure_file_diffs()
        self.selected_path = self.files[self.selected_file].path
        var diff = self.files[self.selected_file].unstaged_diff
        if len(diff.as_bytes()) == 0:
            diff = self.files[self.selected_file].staged_diff
        self.selected_line = _first_change_line(diff)
        self.submitted = True

    def handle_mouse(
        mut self, event: Event, container_bounds: Rect,
        mut registry: GrammarRegistry,
    ) -> Bool:
        if not self.active or event.kind != EVENT_MOUSE:
            return False
        # Modal overlay — swallow all mouse so clicks don't sneak under.
        # The message editor is the one overlay with clickable parts (the
        # Save button, and click-to-position in the text area), so it gets
        # a look first; everything it doesn't claim is still swallowed.
        if self.overlay == _OVERLAY_EDIT_MSG:
            self._handle_edit_msg_mouse(event, container_bounds)
            return True
        # The full-screen output log has the other clickable part: the
        # ``http(s)://`` spans paint underlined there, and a remote that
        # ends a push with "create a pull request by visiting <url>" is
        # exactly the case the log is promoted full-screen for. Anything
        # that isn't a link stays swallowed like the rest of the modals.
        if self.overlay == _OVERLAY_OUTPUT and self._output_shows_tests:
            var rect = self._output_overlay_rect(container_bounds)
            if self.op_tests.handle_mouse(event, rect.contains(event.pos)):
                self._open_op_test_link()
            return True
        if self.overlay == _OVERLAY_OUTPUT:
            self._handle_output_overlay_mouse(event)
            return True
        if self.overlay == _OVERLAY_REMOTE_PICK:
            self._remote_picker_mouse(event)
            return True
        if self.overlay != _OVERLAY_NONE:
            return True
        var pos = event.pos
        var bounds = container_bounds
        # Each pane's scroll bar: arrows, track and a thumb drag.
        for pane in range(len(self._bars)):
            var s = self._bars[pane].handle_mouse(event)
            if s >= 0:
                self._set_pane_scroll(pane, s, bounds)
                return True
        # Sidebar panel min/max chrome buttons. Take priority over
        # splitter drag-start so a header click never accidentally
        # initiates a sidebar resize.
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion:
            var dock_hit = self.sidebar_dock.hit_chrome(pos)
            if dock_hit.hit():
                if dock_hit.is_max:
                    self.sidebar_dock.toggle_max(dock_hit.section_index)
                else:
                    self.sidebar_dock.toggle_min(dock_hit.section_index)
                return True
        # The dividers: a press on one starts a drag that takes every
        # event up to the release, so a drag never also selects a row.
        self._layout_splits(bounds)
        if self._side_split.handle_mouse(event) \
                or self._files_split.handle_mouse(event) \
                or self._branches_split.handle_mouse(event) \
                or self._unstaged_split.handle_mouse(event):
            return True
        var sidebar_width = self._sidebar_width(bounds)
        var sidebar_right = bounds.a.x + sidebar_width
        # Wheel: forward to whichever pane the cursor sits over.
        if event.button == MOUSE_WHEEL_UP \
                or event.button == MOUSE_WHEEL_DOWN:
            var step = -1 if event.button == MOUSE_WHEEL_UP else 1
            if pos.x > sidebar_right:
                # Right side — scroll the sub-panel under the cursor.
                var right_pane = self._right_pane_at(pos, bounds)
                if right_pane < 0:
                    return True
                if self.focus != right_pane:
                    if not self._is_right_focus():
                        self.last_sidebar_focus = self.focus
                    self.focus = right_pane
                self._scroll_focused_right(3 * step, bounds)
                return True
            var pane = self._pane_at(pos, bounds)
            if pane < 0:
                return True
            self._scroll_pane_view(pane, 3 * step, bounds)
            return True
        # --- left-button press: drag-start, focus or selection ----------
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion:
            # Right-side click: focus the sub-panel and jump line cursor.
            if pos.x > sidebar_right:
                var right_pane = self._right_pane_at(pos, bounds)
                if right_pane < 0:
                    return True
                if not self._is_right_focus():
                    self.last_sidebar_focus = self.focus
                self.focus = right_pane
                self._ensure_right_panels(registry, bounds)
                # Determine which panel + its top to jump cursor.
                if right_pane == _PANE_RIGHT_INFO:
                    var top = self._list_top(bounds)
                    # Header is one row; clicking on header is a no-op.
                    if pos.y == top:
                        return True
                    var li = self.info.scroll + (pos.y - top - 1)
                    if 0 <= li and li < len(self.info.lines):
                        # A URL in the commit message / branch log opens in
                        # the browser instead of moving the line cursor.
                        # Guarded to the first press of a click so a
                        # double-click can't launch two browser tabs.
                        if Int(event.click_count) < 2:
                            var url = self._info_link_at(pos, li, bounds)
                            if len(url.as_bytes()) > 0:
                                self.pending_open_url = url^
                                return True
                        self.info.cursor = li
                        # File-summary row: scroll to that file's diff.
                        if self.info.kind[li] == _LINE_INFO \
                                and len(self.info.file_path[li].as_bytes()) > 0:
                            var target = self.info.file_line[li]
                            _scroll_panel(
                                self.info, target - self.info.scroll,
                                self._right_panel_height(right_pane, bounds),
                            )
                            self.info.cursor = target
                            return True
                        if Int(event.click_count) >= 2:
                            if self._expand_commit_diff(li):
                                self._ensure_right_panels(registry, bounds)
                                return True
                            self._submit_jump_target(self.info.jump_target(li))
                    return True
                # Unstaged or Staged: its heading row, then its body.
                var panes = self._right_panes(bounds)
                var head = panes[0] if right_pane == _PANE_RIGHT_UNSTAGED else panes[2]
                if pos.y == head:
                    return True
                ref panel = self._panel(right_pane)
                var li = panel.scroll + (pos.y - head - 1)
                if 0 <= li and li < len(panel.lines):
                    panel.cursor = li
                    if Int(event.click_count) >= 2:
                        var target = panel.jump_target(li)
                        self._submit_jump_target(target)
                return True
            # Sidebar click.
            var pane = self._pane_at(pos, bounds)
            if pane < 0:
                return True
            var rows = self._pane_rows(bounds)
            var top: Int
            var height: Int
            if pane == _PANE_FILES:
                top = rows[0]
                height = rows[1]
            elif pane == _PANE_BRANCHES:
                top = rows[2]
                height = rows[3]
            else:
                top = rows[4]
                height = rows[5]
            self.focus = pane
            self.last_sidebar_focus = pane
            if pos.y == top:
                return True
            var body_offset = pos.y - top - 1
            if body_offset < 0 or body_offset >= height - 1:
                return True
            if pane == _PANE_FILES:
                # ``scroll_files`` + the clicked offset is a display-row
                # index; map it through ``file_rows``. Directory rows
                # are structure, not files — a click on one just moves
                # focus to the pane.
                var row_index = self.scroll_files + body_offset
                if row_index < 0 or row_index >= len(self.file_rows):
                    return True
                var file_index = self.file_rows[row_index].file_index
                if file_index < 0:
                    return True
                self._set_focused_selection(file_index, bounds)
                if Int(event.click_count) >= 2 \
                        and 0 <= self.selected_file \
                        and self.selected_file < len(self.files):
                    self._submit_selected_file()
                return True
            var scroll: Int
            if pane == _PANE_BRANCHES:
                scroll = self.scroll_branches
            else:
                scroll = self.scroll_commits
            self._set_focused_selection(scroll + body_offset, bounds)
            return True
        return False
