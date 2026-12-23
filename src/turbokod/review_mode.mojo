"""ReviewMode: a distraction-free, full-screen changeset reviewer.

Unlike ``LocalChanges`` (a lazygit-style multi-pane modal built for
*staging* individual lines), ReviewMode is built for *reading* a change
file-by-file. The user picks a changeset — unstaged, staged, a specific
commit (the picker's Commits tab), or a whole branch diffed against the
main line (the Branches tab) — and steps through it.

ReviewMode itself is only the **picker + navigation chrome + changeset
model**: it enumerates the changed files (path + before/after text per
file) and tracks which file is current. The *body* is a real, focused
``Editor`` window hosted by the ``Desktop`` (see ``_review_sync_window``
in ``desktop.mojo``) — so the review surface gets editing (for unstaged),
cmd+click jump-to-definition, hover, diagnostics, completion, the git
gutter, change-chunk navigation, line numbers, and the inline-diff revert
popup that shows removed lines, all for free from the normal editor path.

Per review type:
* **unstaged** — the real worktree file, editable + savable;
* **branch, checked out** — the worktree file, editable like unstaged;
* **staged / commit / branch not checked out** — a read-only buffer of the
  historical blob. Picking a branch that isn't checked out raises a
  ``checkout_request`` the host answers (offer to check it out, or explain
  why it can't) before calling ``start_branch_review``.

The diff baseline is pinned to each file's "before" text so the gutter +
change navigation reflect the picked changeset rather than HEAD.

Cross-file jumps (a cmd+click resolving into another file) open a normal
editor and *suspend* review; re-entering review restores the remembered
changeset + file via the in-session position memory below.

Git ▸ Review new names… (``NamesReview``) uses a ReviewMode of its own
purely as the changeset model: ``changeset_count`` / ``changeset_label``
list the picker's entries, ``load_changeset`` loads one read-only with
every file's text, and ``new_names`` finds the distinct names it introduces (``new_names.mojo``).

This is a frontend-agnostic, in-grid surface (``Canvas`` out, ``Event``
in) like every other modal, so it works in both the terminal and native
macOS frontends with no host-specific code.
"""

from .canvas import Canvas, paint_drop_shadow
from .cell import Cell
from .colors import (
    Attr, BLACK, CYAN, DARK_GRAY, GREEN, LIGHT_GRAY, LIGHT_RED, RED, WHITE,
)
from .list_box import ListBox, list_row_attr
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_TAB, KEY_ENTER, KEY_ESC, KEY_LEFT,
    KEY_RIGHT, KEY_PAGEDOWN, KEY_PAGEUP, MOD_CTRL, MOD_META, MOD_SHIFT,
    MOUSE_BUTTON_LEFT,
)
from .diff import (
    DIFF_ROW_ADDED, DIFF_ROW_CONTEXT, DIFF_ROW_REMOVED, build_diff_rows,
)
from .file_io import join_path, read_file
from .geometry import Point, Rect
from .git_changes import (
    ChangedFile, compute_range_diff, compute_staged_diff,
    compute_unstaged_diff, compute_untracked_diff, fetch_blob_text,
    current_branch_name, fetch_commit_show, fetch_git_branches,
    fetch_git_commits,
    fetch_git_status, main_line_branch, merge_base,
    parse_unified_diff_files, split_show_output, summarize_file_diff,
)
from .new_names import NewName, new_names_in
from .painter import Painter
from .scrollbar import ScrollBarArea
from .string_utils import display_columns, split_lines_no_trailing


# --- sub-states -------------------------------------------------------------
comptime _MODE_PICKER: Int = 0
comptime _MODE_REVIEW: Int = 1

# --- changeset sources ------------------------------------------------------
comptime _SRC_UNSTAGED: Int = 0
comptime _SRC_STAGED:   Int = 1
comptime _SRC_COMMIT:   Int = 2
comptime _SRC_BRANCH:   Int = 3

# --- picker tabs ------------------------------------------------------------
comptime REVIEW_TAB_COMMITS:  Int = 0
comptime REVIEW_TAB_BRANCHES: Int = 1
comptime REVIEW_TAB_COUNT:    Int = 2

# Number of recent commits offered in the picker.
comptime _COMMIT_LIMIT: Int = 30


def _untracked_paths(root: String) -> List[String]:
    """Repo-relative paths of the untracked (``??``) files. ``git diff``
    never reports them, but to a reviewer a brand-new file is as much a
    part of the unstaged changes as an edited one."""
    var out = List[String]()
    var statuses = fetch_git_status(root)
    for ref status in statuses:
        if status.is_untracked():
            out.append(status.path)
    return out^


def _add_untracked(mut changed: List[ChangedFile], root: String):
    """Merge the untracked files into ``changed`` as all-additions diffs,
    keeping the list in path order (both git sources are already sorted)."""
    var paths = _untracked_paths(root)
    for ref path in paths:
        var changed_file = ChangedFile(path, compute_untracked_diff(root, path))
        var at = len(changed)
        for file_index in range(len(changed)):
            if changed[file_index].path > path:
                at = file_index
                break
        changed.insert(at, changed_file)


def _count_changed_lines(before: String, after: String) -> Int:
    """Number of changed (added + removed) rows in the unified diff between
    ``before`` and ``after`` — the same rows the diff view renders as
    changes. Drives each file's share of the line-weighted progress bar."""
    var rows = build_diff_rows(
        split_lines_no_trailing(before), split_lines_no_trailing(after),
    )
    var c = 0
    for ref row in rows:
        if row.kind != DIFF_ROW_CONTEXT:
            c += 1
    return c


@fieldwise_init
struct ReviewFile(Copyable, Movable):
    """One changed file of the changeset under review."""
    var path: String    # repo-relative
    # Before/after text, loaded on demand (``load_file``) when the file is
    # first shown: fetching every file's blobs up front is two ``git show``
    # spawns per file, which on a big branch froze the UI for seconds.
    var before: String
    var after: String
    var loaded: Bool
    var binary: Bool
    # A file the changeset deletes — its body is read-only.
    var deleted: Bool
    # A file the changeset creates (incl. untracked files).
    var added: Bool
    # Changed (added + removed) line count. Drives the line-weighted
    # progress bar: a file's / change's share of the bar is proportional to
    # how many lines it touches, not just its count.
    var changed_lines: Int


struct ReviewMode(Movable):
    var active: Bool
    var mode: Int
    var root: String

    # Picker state. Two tabs (Commits, Branches), each four parallel
    # lists: option label, source kind, ref — a commit SHA, a branch
    # name, or empty for the unstaged / staged rows — and whether a commit
    # is on a remote (``GitCommit.is_pushed``; True for every other row).
    # ``picker_*`` is the *shown* tab's lists; ``_tab_*`` hold both,
    # indexed by tab.
    var picker_labels: List[String]
    var picker_kind: List[Int]
    var picker_ref: List[String]
    var picker_pushed: List[Bool]
    var picker_list: ListBox
    var picker_tab: Int
    var _tab_labels: List[List[String]]
    var _tab_kind: List[List[Int]]
    var _tab_ref: List[List[String]]
    var _tab_pushed: List[List[Bool]]
    var _tab_cursor: List[Int]
    # The main line (``main`` / ``master``) branches are diffed against;
    # empty when the repo has neither.
    var main_branch: String
    # The checked-out branch, read when the picker is built.
    var current_branch: String
    # True for a branch review of the checked-out branch: the after side is
    # the worktree and the body is editable.
    var branch_checked_out: Bool
    # Branch the user picked that isn't checked out; drained by the host
    # (``consume_checkout_request``), which asks and then starts the review.
    var checkout_request: String

    # Current changeset. ``src`` / ``source_ref`` identify it; ``files`` holds
    # one entry per changed file. ``current_file`` is the file currently
    # hosted in the editor body.
    var src: Int
    var source_ref: String
    var title: String
    var files: List[ReviewFile]
    # Whether every file's text stays loaded: a names review reads them
    # all, and explicit pairs can't be fetched again. A review otherwise
    # holds only the file it shows (``_goto_file``).
    var _keep_all_text: Bool
    # The ref a branch review's "before" side is read from (its fork point
    # with the main line); empty for the other sources.
    var base_ref: String
    # Bumped whenever the file list is rebuilt, so the host can tell when
    # anything derived from it (the review file tree) is stale.
    var model_gen: Int
    var current_file: Int

    # In-file change counter, fed by the host each frame from the hosted
    # editor's git-change chunks so the toolbar can show "change z of w".
    # ``current_file_cum_lines`` is the changed-line count from the file's top
    # through the *current* change chunk — the within-file part of the
    # line-weighted progress.
    var change_index: Int
    var change_total: Int
    var current_file_cum_lines: Int
    # Cache for ``changed_lines_through``: a prefix-sum of changed diff rows
    # (added + removed, the same basis as ``changed_lines``) by after-file
    # row, rebuilt only when the hosted file changes. ``_cum_file`` is the file
    # index the cache is valid for (-1 = stale); ``_cum_prefix[b]`` is the number
    # of changed rows anchored at after-rows ``< b``, so ``_cum_prefix[last]``
    # equals the file's total (→ the bar hits 100% on the final change).
    var _cum_file: Int
    var _cum_prefix: List[Int]
    # Navigation intent set by the toolbar / keys and drained by the host:
    # +1 = next change, -1 = previous change. The host walks change-to-
    # change in the hosted editor and rolls into the next/prev file when a
    # file's changes run out (the editor itself can't cross files).
    var pending_nav: Int

    # In-session position memory, keyed *per changeset* (root + src + source_ref):
    # picking a changeset again — e.g. after a cross-file jump suspended
    # review — lands back on the file you were on. The picker is always
    # shown on open; memory only restores the file *within* a chosen
    # changeset. ``mem_keys`` / ``mem_files`` are parallel.
    var mem_keys: List[String]
    var mem_files: List[Int]
    # Key of the most-recently-entered changeset, so the picker can
    # pre-select it on re-open — making it one Enter to resume the review
    # you were in the middle of. Empty until the first review.
    var last_key: String

    # Geometry stamped by ``paint`` so event handling can hit-test the
    # toolbar buttons. ``-1`` until painted.
    var toolbar_y: Int
    var toolbar_previous_lo: Int
    var toolbar_previous_hi: Int
    var toolbar_next_lo: Int
    var toolbar_next_hi: Int
    var picker_list_rect: Rect   # where the list painted last
    var picker_tab_y: Int   # tab-header row
    var picker_tab_lo: List[Int]  # per-tab header x-span [lo, hi)
    var picker_tab_hi: List[Int]

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.mode = _MODE_PICKER
        self.root = String("")
        self.picker_labels = List[String]()
        self.picker_kind = List[Int]()
        self.picker_ref = List[String]()
        self.picker_pushed = List[Bool]()
        self.picker_list = ListBox()
        self.picker_tab = REVIEW_TAB_COMMITS
        self._tab_labels = List[List[String]]()
        self._tab_kind = List[List[Int]]()
        self._tab_ref = List[List[String]]()
        self._tab_pushed = List[List[Bool]]()
        self._tab_cursor = List[Int]()
        self.main_branch = String("")
        self.current_branch = String("")
        self.branch_checked_out = False
        self.checkout_request = String("")
        self.src = _SRC_UNSTAGED
        self.source_ref = String("")
        self.title = String("")
        self.files = List[ReviewFile]()
        self._keep_all_text = False
        self.base_ref = String("")
        self.model_gen = 0
        self.current_file = 0
        self.change_index = 0
        self.change_total = 0
        self.current_file_cum_lines = 0
        self._cum_file = -1
        self._cum_prefix = List[Int]()
        self.pending_nav = 0
        self.mem_keys = List[String]()
        self.mem_files = List[Int]()
        self.last_key = String("")
        self.toolbar_y = -1
        self.toolbar_previous_lo = -1
        self.toolbar_previous_hi = -1
        self.toolbar_next_lo = -1
        self.toolbar_next_hi = -1
        self.picker_list_rect = Rect.empty()
        self.picker_tab_y = -1
        self.picker_tab_lo = List[Int]()
        self.picker_tab_hi = List[Int]()

    # --- lifecycle --------------------------------------------------------

    def open(mut self, var root: String):
        """Arm review for ``root``. Always shows the picker — the user
        chooses which changeset every time. Position memory only restores
        the file *within* a changeset once it's picked (see
        ``_start_review``)."""
        self.root = root^
        self.active = True
        self.mode = _MODE_PICKER
        self._reset_review()
        self._build_picker()
        # Pre-select the changeset we last reviewed (if it's still listed,
        # on whichever tab), so Enter resumes it; otherwise start at the top
        # of the Commits tab.
        var tab = REVIEW_TAB_COMMITS
        for t in range(len(self._tab_labels)):
            for tab_label_index in range(len(self._tab_labels[t])):
                if self._key_for(self._tab_kind[t][tab_label_index], self._tab_ref[t][tab_label_index]) \
                        == self.last_key:
                    tab = t
                    self._tab_cursor[t] = tab_label_index
        self.picker_tab = -1   # nothing shown yet — keep the pre-selection
        self._show_tab(tab)

    def close(mut self):
        """Deactivate, remembering the current file for this changeset so a
        later re-pick of the same changeset restores it. Host-side window
        cleanup is separate (see ``_review_teardown`` in ``desktop.mojo``)."""
        self._remember()
        self.active = False
        self.picker_labels = List[String]()
        self.picker_kind = List[Int]()
        self.picker_ref = List[String]()
        self.picker_pushed = List[Bool]()
        self._tab_labels = List[List[String]]()
        self._tab_kind = List[List[Int]]()
        self._tab_ref = List[List[String]]()
        self._tab_pushed = List[List[Bool]]()
        self._tab_cursor = List[Int]()
        self.checkout_request = String("")
        self._reset_review()

    def _key_for(self, kind: Int, source_ref: String) -> String:
        return (
            self.root + String("\x00") + String(kind) + String("\x00") + source_ref
        )

    def _mem_key(self) -> String:
        return self._key_for(self.src, self.source_ref)

    def _remember(mut self):
        """Record the current file index for the current changeset."""
        if self.mode != _MODE_REVIEW or self.file_count() == 0:
            return
        var k = self._mem_key()
        for mem_key_index in range(len(self.mem_keys)):
            if self.mem_keys[mem_key_index] == k:
                self.mem_files[mem_key_index] = self.current_file
                return
        self.mem_keys.append(k)
        self.mem_files.append(self.current_file)

    def _recall_file(self) -> Int:
        """Remembered file index for the current changeset, or 0."""
        var k = self._mem_key()
        for mem_key_index in range(len(self.mem_keys)):
            if self.mem_keys[mem_key_index] == k:
                return self.mem_files[mem_key_index]
        return 0

    def take_after_texts(mut self) -> List[String]:
        """Hand the loaded changeset's after texts to the caller and drop
        the rest of its per-file state (the before texts above all), for a
        caller that keeps its own record of the changeset."""
        var out = List[String]()
        for ref file in self.files:
            var t = String("")
            swap(t, file.after)
            out.append(t^)
        self._reset_review()
        return out^

    def _reset_review(mut self):
        self.title = String("")
        self.files = List[ReviewFile]()
        self._keep_all_text = False
        self.base_ref = String("")
        self.model_gen += 1
        self.current_file = 0
        self.change_index = 0
        self.change_total = 0
        self.current_file_cum_lines = 0
        self._cum_file = -1
        self._cum_prefix = List[Int]()

    def _build_picker(mut self):
        self.picker_labels = List[String]()
        self.picker_kind = List[Int]()
        self.picker_ref = List[String]()
        self.picker_pushed = List[Bool]()
        # Commits tab: unstaged / staged + recent commits.
        # Only offer the unstaged / staged entries when there's actually a
        # diff on that side — an empty ``git diff`` would just open a blank
        # reviewer, so don't list it. New untracked files count as unstaged.
        if len(compute_unstaged_diff(self.root).as_bytes()) > 0 \
                or len(_untracked_paths(self.root)) > 0:
            self.picker_labels.append(String("Unstaged changes"))
            self.picker_kind.append(_SRC_UNSTAGED)
            self.picker_ref.append(String(""))
            self.picker_pushed.append(True)
        if len(compute_staged_diff(self.root).as_bytes()) > 0:
            self.picker_labels.append(String("Staged changes"))
            self.picker_kind.append(_SRC_STAGED)
            self.picker_ref.append(String(""))
            self.picker_pushed.append(True)
        var commits = fetch_git_commits(self.root, _COMMIT_LIMIT)
        for ref commit in commits:
            self.picker_labels.append(commit.short_sha + String("  ") + commit.subject)
            self.picker_kind.append(_SRC_COMMIT)
            self.picker_ref.append(commit.short_sha)
            self.picker_pushed.append(commit.is_pushed)
        self._tab_labels = List[List[String]]()
        self._tab_kind = List[List[Int]]()
        self._tab_ref = List[List[String]]()
        self._tab_pushed = List[List[Bool]]()
        self._tab_cursor = List[Int]()
        self._tab_labels.append(self.picker_labels.copy())
        self._tab_kind.append(self.picker_kind.copy())
        self._tab_ref.append(self.picker_ref.copy())
        self._tab_pushed.append(self.picker_pushed.copy())
        self._tab_cursor.append(0)
        # Branches tab: every local branch but the main line, each diffed
        # as a whole against where it forked from main.
        var b_labels = List[String]()
        var b_kind = List[Int]()
        var b_ref = List[String]()
        var b_pushed = List[Bool]()
        self.main_branch = main_line_branch(self.root)
        self.current_branch = current_branch_name(self.root)
        if len(self.main_branch.as_bytes()) > 0:
            var branches = fetch_git_branches(self.root)
            for ref branch in branches:
                if branch.name == self.main_branch:
                    continue
                b_labels.append(
                    branch.name + String("  ") + branch.subject
                )
                b_kind.append(_SRC_BRANCH)
                b_ref.append(branch.name)
                b_pushed.append(True)
        self._tab_labels.append(b_labels^)
        self._tab_kind.append(b_kind^)
        self._tab_ref.append(b_ref^)
        self._tab_pushed.append(b_pushed^)
        self._tab_cursor.append(0)

    def _show_tab(mut self, tab: Int):
        """Make ``tab`` the shown picker tab, remembering the cursor of the
        one it replaces so flipping back and forth keeps each tab's place."""
        if tab < 0 or tab >= len(self._tab_labels):
            return
        if 0 <= self.picker_tab and self.picker_tab < len(self._tab_cursor):
            self._tab_cursor[self.picker_tab] = self.picker_list.selected
        self.picker_tab = tab
        self.picker_labels = self._tab_labels[tab].copy()
        self.picker_kind = self._tab_kind[tab].copy()
        self.picker_ref = self._tab_ref[tab].copy()
        self.picker_pushed = self._tab_pushed[tab].copy()
        self.picker_list.reset()
        var cursor = self._tab_cursor[tab]
        self.picker_list.selected = cursor \
            if cursor < len(self.picker_labels) else 0

    def _start_review(mut self, ask_checkout: Bool = True):
        if self.picker_list.selected < 0 or self.picker_list.selected >= len(self.picker_labels):
            return
        # A branch that isn't checked out can only be reviewed read-only;
        # hand the host the chance to offer a checkout first.
        if ask_checkout \
                and self.picker_kind[self.picker_list.selected] == _SRC_BRANCH \
                and self.picker_ref[self.picker_list.selected] != self.current_branch:
            self.checkout_request = self.picker_ref[self.picker_list.selected]
            return
        self.src = self.picker_kind[self.picker_list.selected]
        self.source_ref = self.picker_ref[self.picker_list.selected]
        self.branch_checked_out = self.src == _SRC_BRANCH \
            and self.source_ref == self.current_branch
        self.last_key = self._mem_key()
        self._build_model()
        # After the build: it resets the model, title included.
        self.title = self.picker_labels[self.picker_list.selected]
        if self.src == _SRC_BRANCH:
            self.title = self.source_ref + String(" vs ") + self.main_branch
        # Restore the file we were last on for this changeset (if any).
        self.current_file = self._recall_file()
        if self.current_file < 0 or self.current_file >= self.file_count():
            self.current_file = 0
        self.load_file(self.current_file)
        self.change_index = 0
        self.change_total = 0
        self.mode = _MODE_REVIEW

    # --- model build ------------------------------------------------------

    def _build_model(mut self):
        """Enumerate the changed files for ``src`` / ``source_ref`` from one git
        diff. Per-file text is *not* fetched here — ``load_file`` does that
        when a file is shown, so the cost of opening a review doesn't grow
        with the number of files in it."""
        self._reset_review()
        var diff_text: String
        # A branch is diffed from its fork point with the main line, so
        # main's own later commits don't show up as reverse changes.
        if self.src == _SRC_BRANCH:
            self.base_ref = merge_base(self.root, self.main_branch, self.source_ref)
            if len(self.base_ref.as_bytes()) == 0:
                self.base_ref = self.main_branch
        if self.src == _SRC_UNSTAGED:
            diff_text = compute_unstaged_diff(self.root)
        elif self.src == _SRC_STAGED:
            diff_text = compute_staged_diff(self.root)
        elif self.src == _SRC_BRANCH:
            # Checked out: diff against the worktree, so edits made while
            # reviewing (not yet committed) are part of what's reviewed.
            diff_text = compute_range_diff(
                self.root, self.base_ref,
                String("") if self.branch_checked_out else self.source_ref,
            )
        else:
            diff_text = split_show_output(fetch_commit_show(self.root, self.source_ref))[1]
        var changed = parse_unified_diff_files(diff_text)
        if self.src == _SRC_UNSTAGED:
            _add_untracked(changed, self.root)
        for fi in range(len(changed)):
            var summary = summarize_file_diff(changed[fi].diff)
            # A binary file has no text to load.
            self.files.append(ReviewFile(
                changed[fi].path, String(""), String(""), summary.binary,
                summary.binary, summary.deleted, summary.new_file,
                0 if summary.binary else summary.added + summary.removed,
            ))

    # --- changeset model for the names review -----------------------------

    def changeset_count(self, tab: Int) -> Int:
        return len(self._tab_labels[tab]) if 0 <= tab \
            and tab < len(self._tab_labels) else 0

    def changeset_label(self, tab: Int, index: Int) -> String:
        return self._tab_labels[tab][index]

    def changeset_key(self, tab: Int, index: Int) -> String:
        return self._key_for(self._tab_kind[tab][index], self._tab_ref[tab][index])

    def load_changeset(mut self, tab: Int, index: Int):
        """Load entry ``index`` of picker tab ``tab`` read-only (a branch is
        never checked out for it) with every file's text — the names review
        needs them all up front, as a name is only new if no file's before
        side mentions it. ``title`` names it; ``last_key`` remembers it, so
        the next ``open`` pre-selects it."""
        self._show_tab(tab)
        if index < 0 or index >= len(self.picker_labels):
            self._reset_review()
            return
        self.picker_list.selected = index
        self.src = self.picker_kind[index]
        self.source_ref = self.picker_ref[index]
        self.branch_checked_out = self.src == _SRC_BRANCH \
            and self.source_ref == self.current_branch
        self.last_key = self._mem_key()
        self._build_model()
        self.title = self.picker_labels[index]
        if self.src == _SRC_BRANCH:
            self.title = self.source_ref + String(" vs ") + self.main_branch
        self._keep_all_text = True
        for f in range(self.file_count()):
            self.load_file(f)

    def new_names(self) -> List[NewName]:
        """The loaded changeset's distinct new names."""
        var paths = List[String]()
        var befores = List[String]()
        var afters = List[String]()
        for file_index in range(self.file_count()):
            paths.append(self.files[file_index].path)
            # A binary file has no names; a deleted one defines none.
            var text_ok = not self.files[file_index].binary
            befores.append(self.files[file_index].before if text_ok else String(""))
            afters.append(
                self.files[file_index].after if text_ok and not self.files[file_index].deleted
                else String("")
            )
        return new_names_in(paths, befores, afters)

    def load_file(mut self, index: Int):
        """Fetch file ``index``'s before/after text if not yet loaded, and
        replace git's changed-row estimate with the exact ``build_diff_rows``
        count — the basis ``changed_lines_through`` uses, so the progress
        bar's numerator and denominator agree on every file shown."""
        if index < 0 or index >= len(self.files) or self.files[index].loaded:
            return
        var path = self.files[index].path
        var before: String
        var after: String
        if self.src == _SRC_UNSTAGED or self.branch_checked_out:
            # after = worktree file; before = index blob (unstaged) or the
            # fork-point blob (checked-out branch).
            if self.src == _SRC_UNSTAGED:
                before = fetch_blob_text(self.root, String(""), path)
            else:
                before = fetch_blob_text(self.root, self.base_ref, path)
            try:
                after = read_file(join_path(self.root, path))
            except:
                after = String("")
        elif self.src == _SRC_STAGED:
            # after = index blob, before = HEAD blob.
            before = fetch_blob_text(self.root, String("HEAD"), path)
            after = fetch_blob_text(self.root, String(""), path)
        elif self.src == _SRC_BRANCH:
            # after = branch tip blob, before = fork-point blob.
            before = fetch_blob_text(self.root, self.base_ref, path)
            after = fetch_blob_text(self.root, self.source_ref, path)
        else:
            # after = commit blob, before = parent blob (empty for a file's
            # first appearance → shows as all-added).
            before = fetch_blob_text(self.root, self.source_ref + String("~1"), path)
            after = fetch_blob_text(self.root, self.source_ref, path)
        self.files[index].changed_lines = _count_changed_lines(before, after)
        self.files[index].before = before^
        self.files[index].after = after^
        self.files[index].loaded = True
        if self._cum_file == index:
            self._cum_file = -1

    def build_from_pairs(
        mut self,
        paths: List[String], befores: List[String], afters: List[String],
    ):
        """Populate the changeset model from explicit before/after texts —
        the deterministic, git-free entry point for tests. ``paths`` /
        ``befores`` / ``afters`` are parallel."""
        self._reset_review()
        self._keep_all_text = True
        for path_index in range(len(paths)):
            var has_before = len(befores[path_index].as_bytes()) > 0
            var has_after = len(afters[path_index].as_bytes()) > 0
            self.files.append(ReviewFile(
                paths[path_index], befores[path_index], afters[path_index], True, False,
                has_before and not has_after, has_after and not has_before,
                _count_changed_lines(befores[path_index], afters[path_index]),
            ))

    # --- host-facing API --------------------------------------------------

    def is_reviewing(self) -> Bool:
        """True when active and past the picker (the body editor is live)."""
        return self.active and self.mode == _MODE_REVIEW

    def paths(self) -> List[String]:
        """Every changed file's repo-relative path, in order."""
        var out = List[String]()
        for ref file in self.files:
            out.append(file.path)
        return out^

    def file_count(self) -> Int:
        return len(self.files)

    def current_path(self) -> String:
        """Repo-relative path of the current file (empty when none)."""
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].path
        return String("")

    def current_before(self) -> String:
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].before
        return String("")

    def current_after(self) -> String:
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].after
        return String("")

    def current_is_binary(self) -> Bool:
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].binary
        return False

    def current_is_deleted(self) -> Bool:
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].deleted
        return False

    def current_changed_lines(self) -> Int:
        if 0 <= self.current_file and self.current_file < len(self.files):
            return self.files[self.current_file].changed_lines
        return 0

    def is_editable(self) -> Bool:
        """Unstaged reviews and reviews of the checked-out branch edit the
        live worktree file."""
        return self.src == _SRC_UNSTAGED or self.branch_checked_out

    def consume_checkout_request(mut self) -> String:
        """The branch a pick asked to have checked out (empty if none)."""
        var b = self.checkout_request
        self.checkout_request = String("")
        return b^

    def start_branch_review(mut self, checked_out: Bool):
        """Start the review of the picked branch after the host answered its
        ``checkout_request``: ``checked_out`` means it's now the current
        branch (editable review), otherwise it's reviewed read-only."""
        if checked_out and 0 <= self.picker_list.selected \
                and self.picker_list.selected < len(self.picker_ref):
            self.current_branch = self.picker_ref[self.picker_list.selected]
        self._start_review(ask_checkout=False)

    def set_change_counter(mut self, index: Int, total: Int, cum_lines: Int):
        self.change_index = index
        self.change_total = total
        self.current_file_cum_lines = cum_lines

    def _ensure_cum_cache(mut self):
        """Build ``_cum_prefix`` for ``current_file`` if stale. ``_cum_prefix[b]``
        is the count of changed diff rows (added + removed) anchored at
        after-file rows ``< b``. A removed (deleted) row is anchored to the
        after-row it renders before — pure-deletion runs to the next surviving
        row, trailing deletions to end-of-file — so every deletion is counted
        exactly once and ``_cum_prefix`` is non-decreasing. Built from the same
        ``build_diff_rows`` pass as ``changed_lines`` (``_count_changed_lines``),
        so ``_cum_prefix[-1]`` equals this file's ``changed_lines``
        exactly — no drift between the bar's numerator and denominator."""
        if self._cum_file == self.current_file and len(self._cum_prefix) > 0:
            return
        self._cum_file = self.current_file
        var prefix = List[Int]()
        prefix.append(0)
        if self.current_file < 0 or self.current_file >= len(self.files):
            self._cum_prefix = prefix^
            return
        var before_lines = split_lines_no_trailing(self.files[self.current_file].before)
        var after_lines = split_lines_no_trailing(self.files[self.current_file].after)
        var n_after = len(after_lines)
        var drows = build_diff_rows(before_lines, after_lines)
        # delta[a] = changed rows anchored at after-row a (index n_after = EOF).
        var delta = List[Int]()
        for _ in range(n_after + 1):
            delta.append(0)
        var pending = 0
        for ref display_row in drows:
            var k = display_row.kind
            if k == DIFF_ROW_REMOVED:
                pending += 1
                continue
            var ar = display_row.after_row
            if ar < 0 or ar > n_after:
                ar = n_after
            # Pending removed rows anchor just before this surviving row.
            delta[ar] += pending
            pending = 0
            if k == DIFF_ROW_ADDED:
                delta[ar] += 1
        delta[n_after] += pending  # trailing deletions
        var run = 0
        for a in range(n_after + 1):
            run += delta[a]
            prefix.append(run)  # prefix[a + 1] = changed rows anchored <= a
        self._cum_prefix = prefix^

    def changed_lines_through(mut self, boundary: Int) -> Int:
        """Changed lines (added + removed) in the current file from its top
        through ``boundary`` — the within-file part of the changeset-wide
        progress bar. ``boundary`` is the after-file row just past the cursor's
        change chunk (supplied by the host from the git gutter); ``< 0`` means
        "through end of file", used on the last change so the file's share fills
        completely."""
        self._ensure_cum_cache()
        var last = len(self._cum_prefix) - 1
        if last < 0:
            return 0
        var b = boundary
        if b < 0 or b > last:
            b = last
        return self._cum_prefix[b]

    def file_is_added(self, index: Int) -> Bool:
        if 0 <= index and index < len(self.files):
            return self.files[index].added
        return False

    def file_is_deleted(self, index: Int) -> Bool:
        if 0 <= index and index < len(self.files):
            return self.files[index].deleted
        return False

    def goto_file(mut self, index: Int) -> Bool:
        """Jump straight to file ``index`` (the review file tree's click).
        Returns True if the current file actually changed."""
        var before = self.current_file
        self._goto_file(index)
        return self.current_file != before

    def consume_nav(mut self) -> Int:
        var n = self.pending_nav
        self.pending_nav = 0
        return n

    def goto_file_rel(mut self, direction: Int) -> Bool:
        """Move to the adjacent file (host calls this when a file's changes
        run out). Returns True if the file actually changed."""
        var before = self.current_file
        self._goto_file(self.current_file + direction)
        return self.current_file != before

    def _goto_file(mut self, index: Int):
        if self.file_count() == 0:
            return
        var file_index = index
        if file_index < 0:
            file_index = 0
        if file_index >= self.file_count():
            file_index = self.file_count() - 1
        # Let go of the file being left: stepping through a changeset
        # otherwise ends up holding both sides of every file visited. It
        # is fetched again if the review comes back to it.
        var previous = self.current_file
        if previous != file_index and not self._keep_all_text \
                and 0 <= previous and previous < len(self.files) \
                and self.files[previous].loaded:
            self.files[previous].before = String("")
            self.files[previous].after = String("")
            self.files[previous].loaded = False
            if self._cum_file == previous:
                self._cum_file = -1
        self.current_file = file_index
        self.load_file(file_index)
        self.change_index = 0
        self.change_total = 0

    # --- paint ------------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, screen: Rect, top_y: Int):
        if not self.active:
            return
        if self.mode == _MODE_PICKER:
            self._paint_picker(canvas, screen, top_y)
        else:
            # The body editor is painted by the host; review only owns the
            # bottom navigation toolbar.
            self._paint_toolbar(canvas, screen)

    def body_rect(self, screen: Rect, top_y: Int) -> Rect:
        """Region the hosted editor window occupies: full width, from
        ``top_y`` down to the row above the toolbar."""
        return Rect(screen.a.x, top_y, screen.b.x, screen.b.y - 1)

    def _paint_picker(mut self, mut canvas: Canvas, screen: Rect, top_y: Int):
        var dialog_bg = Attr(BLACK, LIGHT_GRAY)
        var tab_on = Attr(WHITE, BLACK)
        var title = String(" Review changes ")
        var tab_names = List[String]()
        tab_names.append(String(" Commits "))
        tab_names.append(String(" Branches "))
        var hint = String("←/→")
        var length = len(self.picker_labels)
        # Size the box over *both* tabs so flipping tabs doesn't make it jump.
        var widest = display_columns(title)
        var tabs_w = display_columns(hint) + 2
        for tab_name_index in range(len(tab_names)):
            tabs_w += display_columns(tab_names[tab_name_index]) + 1
        if tabs_w > widest:
            widest = tabs_w
        var max_rows = 1
        for tab_label_index in range(len(self._tab_labels)):
            if len(self._tab_labels[tab_label_index]) > max_rows:
                max_rows = len(self._tab_labels[tab_label_index])
            for ref tab_label in self._tab_labels[tab_label_index]:
                var width = display_columns(tab_label)
                if width > widest:
                    widest = width
        var box_w = widest + 4
        if box_w > screen.width() - 2:
            box_w = screen.width() - 2
        if box_w < 12:
            box_w = 12
        # Border, tab row, rule, list rows, border.
        var box_h = max_rows + 4
        var avail = screen.b.y - top_y
        if box_h > avail:
            box_h = avail
        var x0 = screen.a.x + (screen.width() - box_w) // 2
        var y0 = top_y + (avail - box_h) // 2
        if y0 < top_y:
            y0 = top_y
        if x0 < screen.a.x:
            x0 = screen.a.x
        var box = Rect(x0, y0, x0 + box_w, y0 + box_h)
        paint_drop_shadow(canvas, box)
        canvas.fill(box, String(" "), dialog_bg)
        var painter = Painter(box)
        painter.draw_box(canvas, box, dialog_bg)
        var title_x = x0 + (box_w - display_columns(title)) // 2
        _ = painter.put_text(canvas, Point(title_x, y0), title, dialog_bg)
        # Tab header + a rule under it.
        self.picker_tab_y = y0 + 1
        self.picker_tab_lo = List[Int]()
        self.picker_tab_hi = List[Int]()
        var hint_x = x0 + 2
        for tab_name_index in range(len(tab_names)):
            var width = display_columns(tab_names[tab_name_index])
            self.picker_tab_lo.append(hint_x)
            self.picker_tab_hi.append(hint_x + width)
            _ = painter.put_text(
                canvas, Point(hint_x, self.picker_tab_y), tab_names[tab_name_index],
                tab_on if tab_name_index == self.picker_tab else dialog_bg,
            )
            hint_x += width + 1
        _ = painter.put_text(
            canvas,
            Point(x0 + box_w - 2 - display_columns(hint), self.picker_tab_y),
            hint, Attr(DARK_GRAY, LIGHT_GRAY),
        )
        for x in range(x0, x0 + box_w):
            var g = String("─")
            if x == x0:
                g = String("├")
            elif x == x0 + box_w - 1:
                g = String("┤")
            painter.set(canvas, x, y0 + 2, Cell(g, dialog_bg, 1))
        var rows_shown = max(0, box_h - 4)
        self.picker_list_rect = Rect(
            x0 + 1, y0 + 3, x0 + box_w - 1, y0 + 3 + rows_shown,
        )
        if length == 0 and rows_shown > 0:
            var empty = String("No commits to review")
            if self.picker_tab == REVIEW_TAB_BRANCHES:
                empty = String("No branches to compare") \
                    if len(self.main_branch.as_bytes()) > 0 \
                    else String("No main/master branch to compare with")
            self.picker_list.paint_empty_hint(
                canvas, self.picker_list_rect, empty, Attr(DARK_GRAY, LIGHT_GRAY),
            )
        else:
            self.picker_list.paint(
                canvas, self.picker_list_rect, self.picker_labels, True,
                dialog_bg,
            )
            self._paint_unpushed_marks(canvas, dialog_bg)

    def _paint_unpushed_marks(mut self, mut canvas: Canvas, body_attr: Attr):
        """Mark the commits that aren't on a remote yet the way the git
        view's commit list does: a ``↑`` before the SHA, both in red. The
        arrow takes the list's indent column, so no label moves; it is
        what still reads on the selected row, where the tint is weakest."""
        var rect = self.picker_list_rect
        var rows_rect = rect
        if ScrollBarArea.overflows(rect, len(self.picker_labels)):
            rows_rect = Rect(
                rect.a.x, rect.a.y, rect.b.x - canvas.scroll_bar_cells,
                rect.b.y,
            )
        var painter = Painter(rows_rect)
        var first = self.picker_list.scroll()
        for row in range(rect.height()):
            var index = first + row
            if index >= len(self.picker_pushed):
                break
            if self.picker_pushed[index]:
                continue
            var selection = self.picker_list.is_selected(index)
            var bg = list_row_attr(selection, True, body_attr).bg
            _ = painter.put_text(
                canvas, Point(rect.a.x, rect.a.y + row),
                String("↑") + self.picker_ref[index],
                Attr(LIGHT_RED if selection else RED, bg),
            )

    def _paint_toolbar(mut self, mut canvas: Canvas, screen: Rect):
        var y = screen.b.y - 1
        self.toolbar_y = y
        var row = Rect(screen.a.x, y, screen.b.x, y + 1)
        var bar_bg = Attr(BLACK, LIGHT_GRAY)
        canvas.fill(row, String(" "), bar_bg)
        var painter = Painter(row)
        var total = self.file_count()
        # Prev/Next walk change-to-change and roll across files, so a button
        # is live when there's an earlier/later change *or* file to reach.
        var have_previous = self.current_file > 0 or self.change_index > 1
        var have_next = (
            (total > 0 and self.current_file < total - 1)
            or self.change_index < self.change_total
        )

        var enabled = Attr(BLACK, CYAN)
        var disabled = Attr(DARK_GRAY, LIGHT_GRAY)
        # Buttons advertise their keyboard shortcut (⇧⌘← / ⇧⌘→).
        var previous_label = String(" ‹ Prev change ⇧⌘← ")
        var next_label = String(" ⇧⌘→ Next change › ")
        var previous_w = display_columns(previous_label)
        self.toolbar_previous_lo = screen.a.x
        self.toolbar_previous_hi = screen.a.x + previous_w
        _ = painter.put_text(
            canvas, Point(self.toolbar_previous_lo, y), previous_label,
            enabled if have_previous else disabled,
        )
        var next_w = display_columns(next_label)
        self.toolbar_next_lo = screen.b.x - next_w
        self.toolbar_next_hi = screen.b.x
        _ = painter.put_text(
            canvas, Point(self.toolbar_next_lo, y), next_label,
            enabled if have_next else disabled,
        )
        # Progress bar fills the gap between the two buttons (no padding),
        # with the counter centered on top.
        var mid_lo = self.toolbar_previous_hi
        var mid_hi = self.toolbar_next_lo
        if mid_hi <= mid_lo:
            return
        var mid_w = mid_hi - mid_lo
        var file_number = self.current_file + 1 if total > 0 else 0
        # Line-weighted fill: each file's / change's share of the bar is
        # proportional to how many lines it touches. ``number`` = changed lines
        # through the current change (all prior files + the current file up
        # to the current chunk); ``den`` = changed lines across the review.
        var number = self.current_file_cum_lines
        for file_index in range(self.current_file):
            if file_index < len(self.files):
                number += self.files[file_index].changed_lines
        var den = 0
        for ref file in self.files:
            den += file.changed_lines
        var filled = 0
        if den > 0:
            if number > den:
                number = den
            filled = mid_w * number // den
        var filled_bg = Attr(BLACK, GREEN)
        var empty_bg = Attr(WHITE, DARK_GRAY)
        if filled > 0:
            canvas.fill(
                Rect(mid_lo, y, mid_lo + filled, y + 1), String(" "), filled_bg,
            )
        if filled < mid_w:
            canvas.fill(
                Rect(mid_lo + filled, y, mid_hi, y + 1), String(" "), empty_bg,
            )
        var counter = (
            String("file ") + String(file_number) + String(" of ")
            + String(total)
        )
        if self.change_total > 0:
            counter = (
                counter + String("  ·  change ") + String(self.change_index)
                + String(" of ") + String(self.change_total)
            )
        var counter_width = display_columns(counter)
        var counter_x = mid_lo + (mid_w - counter_width) // 2
        if counter_x < mid_lo:
            counter_x = mid_lo
        # Paint the counter twice through complementary clips so each half
        # takes the color of the bar segment beneath it.
        var split = mid_lo + filled
        _ = painter.sub(Rect(mid_lo, y, split, y + 1)).put_text(
            canvas, Point(counter_x, y), counter, Attr(WHITE, GREEN),
        )
        _ = painter.sub(Rect(split, y, mid_hi, y + 1)).put_text(
            canvas, Point(counter_x, y), counter, Attr(BLACK, DARK_GRAY),
        )

    # --- input ------------------------------------------------------------

    def handle_event(
        mut self, event: Event, screen: Rect, top_y: Int,
    ) -> Bool:
        """Route one event. In picker mode ReviewMode is fully modal and
        always consumes. In review mode it only claims its own chrome
        (Esc, toolbar buttons, file-to-file navigation) and returns False
        for everything else so the host can forward it to the editor."""
        if not self.active:
            return False
        if self.mode == _MODE_PICKER:
            if event.kind == EVENT_KEY:
                self._handle_picker_key(event)
            elif event.kind == EVENT_MOUSE:
                self._handle_picker_mouse(event)
            return True
        # Review mode — chrome only.
        if event.kind == EVENT_KEY:
            return self._handle_review_key(event)
        if event.kind == EVENT_MOUSE:
            return self._handle_review_mouse(event)
        return False

    def _handle_picker_key(mut self, event: Event):
        if event.key == KEY_ESC:
            self.close()
            return
        var length = len(self.picker_labels)
        if event.key == KEY_LEFT:
            self._show_tab(self.picker_tab - 1)
        elif event.key == KEY_RIGHT:
            self._show_tab(self.picker_tab + 1)
        elif event.key == KEY_TAB:
            self._show_tab((self.picker_tab + 1) % REVIEW_TAB_COUNT)
        elif event.key == KEY_ENTER:
            self._start_review()
        else:
            _ = self.picker_list.handle_nav_key(
                event, length, max(self.picker_list_rect.height() - 1, 1),
            )

    def _handle_picker_mouse(mut self, event: Event):
        """A press picks a row, the release over it starts reviewing it."""
        var length = len(self.picker_labels)
        var rect = self.picker_list_rect
        var bar_drag = self.picker_list.scrolling()
        if self.picker_list.handle_mouse_drag(event, rect, length):
            if not bar_drag and not event.pressed and rect.contains(event.pos):
                self._start_review()
            return
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion and event.pos.y == self.picker_tab_y:
            for t in range(len(self.picker_tab_lo)):
                if self.picker_tab_lo[t] <= event.pos.x \
                        and event.pos.x < self.picker_tab_hi[t]:
                    self._show_tab(t)
            return
        _ = self.picker_list.handle_mouse_press(event, rect, length)

    def _handle_review_key(mut self, event: Event) -> Bool:
        if event.key == KEY_ESC:
            self.close()
            return True
        # Cmd+Shift+Right / Left step change-to-change, rolling into the
        # next/prev file when this file's changes run out — the host drains
        # ``pending_nav``. Consuming them here also stops them falling
        # through to the tab-rotate hotkey (which would yank focus out of
        # review). Ctrl+Shift+PageDown / PageUp are a terminal-friendly
        # alias (no Cmd there). Plain keys would type into an editable
        # unstaged buffer, so navigation always carries a modifier.
        var has_shift = (event.mods & MOD_SHIFT) != 0
        var has_meta = (event.mods & MOD_META) != 0
        var has_ctrl = (event.mods & MOD_CTRL) != 0
        if has_shift and has_meta and event.key == KEY_RIGHT:
            self.pending_nav = 1
            return True
        if has_shift and has_meta and event.key == KEY_LEFT:
            self.pending_nav = -1
            return True
        if has_shift and has_ctrl and event.key == KEY_PAGEDOWN:
            self.pending_nav = 1
            return True
        if has_shift and has_ctrl and event.key == KEY_PAGEUP:
            self.pending_nav = -1
            return True
        return False

    def _handle_review_mouse(mut self, event: Event) -> Bool:
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion and event.pos.y == self.toolbar_y:
            var pointer_x = event.pos.x
            if self.toolbar_previous_lo <= pointer_x and pointer_x < self.toolbar_previous_hi:
                self.pending_nav = -1
                return True
            if self.toolbar_next_lo <= pointer_x and pointer_x < self.toolbar_next_hi:
                self.pending_nav = 1
                return True
        return False
