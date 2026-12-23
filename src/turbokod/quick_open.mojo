"""QuickOpen: type-to-filter file picker for the active project.

A modal centered dialog. The user types a substring of the path; the list
below the input filters as they type. Arrow keys / PgUp / PgDn navigate;
Enter submits the selected entry; Esc cancels. ``submitted`` /
``selected_path`` mirror ``FileDialog`` so the desktop owner can either
inspect them or rely on ``Desktop`` to dispatch into ``open_file``.

The candidate set keeps ignored *directories* (``node_modules``,
``venv``, ``__pycache__``, vendored trees like ``tvision/``) pruned so
the list stays usable, but individual gitignored files like
``settings_local.py`` or ``.env`` are kept so the user can open them.
On the async git path that's two parallel ``FileIndexer``s — the main
``ls-files -co`` enumeration plus an ignored-only one whose
``--directory`` flag collapses ignored dirs to a skipped single entry;
the non-git fallback gets the same split from ``walk_project_files(root,
include_ignored_files=True)``.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .case_fold import find_folded, fold_ascii
from .file_io import join_path, stat_file
from .posix import getenv_value
from .project import FileIndexer, QUICK_OPEN_FILE_CAP, walk_project_files
from .query_memory import QueryMemory
from .text_field import TextField


struct QuickOpen(Movable):
    var active: Bool
    var submitted: Bool
    var root: String
    var query: TextField
    # The "primary" submitted path — the one the cursor was on at submit
    # time. ``selected_paths`` (below) is the full set including the
    # multi-select range; this single field is what Desktop uses to
    # decide which window to focus after opening.
    var selected_path: String
    # Full set of paths to open on submit. Single-row selection ⇒ one
    # entry; multi-row (shift+arrow) ⇒ the whole range in row order
    # (low → high). Desktop iterates this and opens each.
    var selected_paths: List[String]
    # Display labels (project-relative when possible). The submit target
    # is ``abs_at(i)``: the label under ``root``. Only ``open_recent``,
    # whose labels aren't derived from the paths, passes the absolute
    # paths alongside in ``entries_abs`` — the project listing (up to
    # ``QUICK_OPEN_FILE_CAP`` paths) used to store every one twice.
    var entries: List[String]
    var entries_abs: List[String]
    # Indices into ``entries`` that match the current query.
    var matched: List[Int]
    var selected: Int
    # Multi-select anchor (index into ``matched``). When ``anchor ==
    # selected`` the picker has a single-row selection; shift+arrow keys
    # move ``selected`` while leaving ``anchor`` pinned, painting the
    # whole range highlighted and submitting all of it on Enter.
    var anchor: Int
    # Dialog title — "Quick Open" by default, "Open Recent" for the
    # recents-mode entry point.
    var title: String
    # True when the picker is showing project roots rather than files.
    # Desktop reads this on submit to decide between ``open_project``
    # and ``open_file``. Reset on every ``open*`` / ``close``.
    var picks_project: Bool
    # True when the pick is the target of Git ▸ Show History for File
    # rather than a file to open. Desktop reads this on submit and shows
    # the file's commit history instead of calling ``open_file``.
    var picks_history: Bool
    # Async file indexers. Owned for the duration of ``open()`` → first
    # ``tick()`` that observes ``indexer.alive==False``. ``_indexer`` is
    # the main ``ls-files -co`` enumeration; ``_ignored_indexer`` runs
    # the ignored-only pass in parallel so individually-gitignored files
    # (``.env``, ``settings_local.py``) make the list too. ``indexing``
    # tracks whether either is still running so ``paint`` can show
    # an "<indexing… N>" status; ``truncated`` records whether the cap
    # at ``QUICK_OPEN_FILE_CAP`` was hit.
    var _indexer: Optional[FileIndexer]
    var _ignored_indexer: Optional[FileIndexer]
    var indexing: Bool
    var truncated: Bool
    # Query text remembered across close/reopen, per project root and
    # scoped to the project-files ``open()`` path. ``close()`` captures
    # the current query before tearing the field down, and ``open()``
    # restores it (select-all'd so the user's first keystroke replaces
    # it). The "Open Recent" variants do not restore — they always start
    # empty since they filter a different list.
    var _queries: QueryMemory
    # Saved selection, also scoped to ``open()``. Stored as
    # raw indices (not paths) so the restore survives a partially-loaded
    # async indexer: ``_refilter`` clamps these into the current
    # ``matched`` length on every pass while ``_pending_restore`` is
    # True, so as the indexer fills entries the cursor settles back to
    # the saved row. Reset to 0 the first time ``open()`` sees a
    # new project root.
    var _saved_selected: Int
    # Project root associated with the saved query/selection. A
    # different root on the next ``open()`` clears the saved state —
    # carrying row 47 from project A into project B's file list would
    # land the cursor on an unrelated file.
    var _saved_root: String
    # While True, ``_refilter`` clamps ``selected`` to the
    # saved values instead of resetting them to 0. Set in ``open()``,
    # cleared the moment the user selects a row or types — all
    # signals they're past the initial restore.
    var _pending_restore: Bool
    # True while we're inside the project-files ``open()`` lifecycle.
    # ``close()`` writes back to ``_saved_*`` only when this is set, so
    # an "Open Recent" close doesn't pollute the main picker's saved
    # state (open_recent always starts fresh).
    var _in_main_open: Bool
    # High-water mark: how many of ``entries`` have already been matched
    # into ``matched``. ``_refilter`` sets it to ``len(entries)`` after a
    # full pass; ``tick``'s incremental ``_filter_appended`` matches only
    # ``entries[_filtered_count:]`` (entries are append-only for a fixed
    # query) and advances it, avoiding an O(n) rescan per indexing frame.
    var _filtered_count: Int
    # The query read as a path, when it names an existing file
    # (``typed_file_path``): Enter opens it whatever the list shows, so a
    # pasted absolute path — which matches no project-relative label —
    # still opens. Recomputed on every query change in ``_refilter``.
    var typed_path: String

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.submitted = False
        self.root = String("")
        self.query = TextField()
        self.selected_path = String("")
        self.selected_paths = List[String]()
        self.entries = List[String]()
        self.entries_abs = List[String]()
        self.matched = List[Int]()
        self.typed_path = String("")
        self.selected = 0
        self.anchor = 0
        self.title = String(" Quick Open ")
        self.picks_project = False
        self.picks_history = False
        self._indexer = Optional[FileIndexer]()
        self._ignored_indexer = Optional[FileIndexer]()
        self.indexing = False
        self.truncated = False
        self._queries = QueryMemory()
        self._saved_selected = 0
        self._saved_root = String("")
        self._pending_restore = False
        self._in_main_open = False
        self._filtered_count = 0
        self.typed_path = String("")

    def open(mut self, var root: String, var prefill: String = String("")):
        # A different project root invalidates the saved row —
        # the file list won't share indices. (The query is kept per root
        # in ``_queries``.) Reset before the move so ``self.root``
        # reflects the new value when we compare next time.
        var saved_query = self._queries.get(root)
        if self._saved_root != root:
            self._saved_selected = 0
            self._saved_root = root
        self.root = root^
        self._in_main_open = True
        self.query = TextField()
        # A non-empty ``prefill`` (the editor's current selection) takes
        # priority over the remembered query: opening Quick Open with text
        # selected starts pre-searched for it. Otherwise restore the last
        # query the user typed in this picker. Either way ``set_text``
        # places the cursor at the end and ``select_all`` highlights the
        # whole field so the next printable keystroke replaces it (same
        # pattern VS Code / Sublime use when reopening their quick-open).
        var has_prefill = len(prefill.as_bytes()) > 0
        if has_prefill:
            self.query.set_text(prefill^)
            self.query.select_all()
        elif len(saved_query.as_bytes()) > 0:
            self.query.set_text(saved_query^)
            self.query.select_all()
        self.active = True
        self.submitted = False
        self.selected_path = String("")
        self.selected_paths = List[String]()
        self.selected = 0
        self.anchor = 0
        # ``_refilter`` will clamp ``_saved_selected`` into ``selected``
        # while this flag is True. The first user selection / keystroke
        # flips it off. With a prefill the saved row is meaningless against the new
        # filter, so skip the restore and let ``_refilter`` start at the
        # top of the prefiltered results.
        self._pending_restore = not has_prefill
        self.title = String(" Quick Open ")
        self.picks_project = False
        self.picks_history = False
        self.entries = List[String]()
        self.entries_abs = List[String]()
        self.truncated = False
        # Reopening while a previous enumeration is still in flight would
        # otherwise overwrite the slot and strand that child's pipes — the
        # assignments below don't run a teardown.
        if self._indexer:
            self._indexer.value()._terminate()
            self._indexer = Optional[FileIndexer]()
        if self._ignored_indexer:
            self._ignored_indexer.value()._terminate()
            self._ignored_indexer = Optional[FileIndexer]()
        # Async path: ``git ls-files`` runs in a child process and its
        # output is drained from ``tick()`` each frame. The dialog opens
        # *immediately* showing an empty list + an "<indexing…>" status;
        # entries fill in as git produces them. Hits ``QUICK_OPEN_FILE_CAP``
        # → child gets SIGTERM, ``truncated`` flips on, list freezes at
        # the cap so the user can still pick from what loaded.
        var index = FileIndexer.start(self.root)
        if index:
            self._indexer = index^
            # Parallel ignored-only pass: individually-gitignored files
            # (``.env``, ``settings_local.py``) are openable too. Ignored
            # *directories* arrive as single ``dir/`` entries the indexer
            # drops, so ``node_modules`` content never floods the list.
            self._ignored_indexer = FileIndexer.start(
                self.root, ignored_only=True,
            )
            self.indexing = True
        else:
            # Non-git project (or git unavailable): fall back to the
            # synchronous walk. Bounded by ``QUICK_OPEN_FILE_CAP`` so a
            # malformed huge non-git tree still doesn't hang us forever.
            self._indexer = Optional[FileIndexer]()
            self._ignored_indexer = Optional[FileIndexer]()
            self.indexing = False
            var paths = walk_project_files(self.root, include_ignored_files=True)
            for ref path in paths:
                if len(self.entries) >= QUICK_OPEN_FILE_CAP:
                    self.truncated = True
                    break
                self._append_path(path)
        self._refilter()

    def _append_path(mut self, full: String):
        """Append one absolute path to the entry list, also computing
        the project-relative display form. Centralized so both the sync
        and async paths produce identical entries."""
        var root_bytes = self.root.as_bytes()
        var full_bytes = full.as_bytes()
        if len(full_bytes) > len(root_bytes) + 1:
            var matches_root = True
            for offset in range(len(root_bytes)):
                if full_bytes[offset] != root_bytes[offset]:
                    matches_root = False
                    break
            if matches_root and full_bytes[len(root_bytes)] == 0x2F:
                self.entries.append(String(StringSpan(
                    unsafe_from_utf8=full_bytes[len(root_bytes) + 1:],
                )))
                return
        self.entries.append(full)

    def abs_at(self, index: Int) -> String:
        """The absolute path of entry ``index`` — what a submit opens."""
        if index < len(self.entries_abs):
            return self.entries_abs[index]
        # A label is either the path below ``root`` or, for a path outside
        # it, the absolute path itself (``_append_path``).
        if len(self.root.as_bytes()) == 0 or self.entries[index].startswith("/"):
            return self.entries[index]
        return join_path(self.root, self.entries[index])

    def tick(mut self):
        """Drain anything the async indexer has produced since the last
        frame. Cheap when the indexer is done or the picker isn't open;
        called every frame by ``Desktop.paint``.

        After appending new entries it matches just those against the
        query (``_filter_appended``), so the visible list grows in step
        with the load and a frame costs what it appended, not a walk of
        every entry.
        """
        if not self.active:
            return
        var changed = False
        if self._indexer:
            var new_paths = self._indexer.value().poll(self.root)
            for ref new_path in new_paths:
                if len(self.entries) >= QUICK_OPEN_FILE_CAP:
                    self.truncated = True
                    break
                self._append_path(new_path)
            if len(new_paths) > 0:
                changed = True
            if not self._indexer.value().alive:
                # Indexer finished. Pick up its ``truncated`` flag and
                # drop the handle so future ticks skip it.
                if self._indexer.value().truncated:
                    self.truncated = True
                self._indexer = Optional[FileIndexer]()
                changed = True
        if self._ignored_indexer:
            var ignored_paths = self._ignored_indexer.value().poll(self.root)
            for ref ignored_path in ignored_paths:
                if len(self.entries) >= QUICK_OPEN_FILE_CAP:
                    self.truncated = True
                    break
                self._append_path(ignored_path)
            if len(ignored_paths) > 0:
                changed = True
            if not self._ignored_indexer.value().alive:
                if self._ignored_indexer.value().truncated:
                    self.truncated = True
                self._ignored_indexer = Optional[FileIndexer]()
                changed = True
        # "Indexing…" shows while either enumeration is still running.
        self.indexing = False
        if self._indexer:
            self.indexing = True
        if self._ignored_indexer:
            self.indexing = True
        if changed:
            # Entries only ever grow here and the query is unchanged
            # (``tick`` never edits it), so match just the newly-appended
            # entries instead of re-walking the whole list each frame —
            # turns the O(n²)-over-indexing rescan into O(n) total.
            self._filter_appended()

    def open_recent(
        mut self, var root: String, var entries: List[String],
        var entries_abs: List[String], picks_project: Bool = False,
        var title: String = String(""),
    ):
        """Open with a caller-supplied list of paths (display + absolute).

        Order is preserved verbatim — used for the "Open Recent" entry
        point so the most-recently-focused file is at the top. Entries
        are not re-sorted by the matcher; the empty-query view shows
        them in the order passed.

        ``picks_project`` flips the dialog into project-root mode: title
        changes to "Open Recent Project" and Desktop routes the submitted
        path through ``open_project`` instead of ``open_file``.
        """
        self.root = root^
        self._in_main_open = False
        self._pending_restore = False
        self.query = TextField()
        self.active = True
        self.submitted = False
        self.selected_path = String("")
        self.selected_paths = List[String]()
        self.selected = 0
        self.anchor = 0
        if len(title.as_bytes()) > 0:
            self.title = title^
        else:
            self.title = String(
                " Open Recent Project " if picks_project else " Open Recent "
            )
        self.entries = entries^
        self.entries_abs = entries_abs^
        self.picks_project = picks_project
        self.picks_history = False
        self._refilter()

    def open_for_history(mut self, var root: String, var prefill: String):
        """The project-file picker as the target chooser for Git ▸ Show
        History for File. ``prefill`` is the focused file's relative path
        so Enter goes straight to its history. Kept out of the main
        picker's saved query / selection — this is a different question
        than "which file do I want to open"."""
        self.open(root^, prefill^)
        self._in_main_open = False
        self._pending_restore = False
        self.title = String(" Show History for File ")
        self.picks_history = True

    def close(mut self):
        self.active = False
        self.submitted = False
        # Remember the query / selection for the next
        # ``open()`` so the user comes back to the same state (cancel-
        # by-ESC and submit-via-Enter both route through here). Only
        # the main project-files variant participates; ``open_recent``
        # cleared ``_in_main_open`` so its close doesn't pollute the
        # main picker's saved state. The multi-select range is NOT
        # saved — only the cursor position — since "I shift-selected
        # 5 files, opened them, and reopened the picker" should land
        # back on a single cursor, not on a 5-row highlight.
        if self._in_main_open:
            self._queries.put(self.root, self.query.text)
            self._saved_selected = self.selected
            # ``_saved_root`` was already set in ``open()``; leave it.
        self._in_main_open = False
        self._pending_restore = False
        self.root = String("")
        self.query = TextField()
        self.selected_path = String("")
        self.selected_paths = List[String]()
        self.entries = List[String]()
        self.entries_abs = List[String]()
        self.matched = List[Int]()
        self.selected = 0
        self.anchor = 0
        self.title = String(" Quick Open ")
        self.picks_project = False
        self.picks_history = False
        # Tear down the indexers if still running — SIGTERM the
        # children so they don't keep enumerating after the user
        # dismissed the picker. ``_terminate`` is best-effort; the
        # shim's atexit reaper catches anything still alive when the
        # process exits.
        if self._indexer:
            self._indexer.value()._terminate()
            self._indexer = Optional[FileIndexer]()
        if self._ignored_indexer:
            self._ignored_indexer.value()._terminate()
            self._ignored_indexer = Optional[FileIndexer]()
        self.indexing = False
        self.truncated = False

    # --- filtering --------------------------------------------------------

    def _refilter(mut self):
        # Full pass: discard the prior matched set and re-match the
        # entire entry list against the current query. Used on a query
        # change (or any open/reset) where the old matched indices are
        # invalid. ``tick``'s incremental path (``_filter_appended``)
        # avoids this O(n) rescan while entries are still streaming in
        # for an unchanged query.
        self.matched = List[Int]()
        self._match_entries_from(0)
        self._filtered_count = len(self.entries)
        self._apply_filter_selection()
        self.typed_path = typed_file_path(self.query.text)

    def _match_entries_from(mut self, start: Int):
        """Substring-match ``entries[start:]`` against the current query
        and append the matching indices to ``matched`` (in entry order).
        An empty query matches every entry. Caller owns ``matched``'s
        prior contents and the ``_filtered_count`` high-water mark."""
        self.matched.extend(
            filter_indices_by_query(self.entries, self.query.text, start)
        )

    def _filter_appended(mut self):
        """Incremental filter for ``tick``: entries are append-only and
        the query is unchanged since the last ``_refilter`` (``tick``
        never edits the query), so the matched indices for the existing
        prefix are unchanged. Match only the entries appended since the
        last filter and append their matches, preserving order — then
        re-run the same selection clamp ``_refilter`` applies."""
        self._match_entries_from(self._filtered_count)
        self._filtered_count = len(self.entries)
        self._apply_filter_selection()

    def _apply_filter_selection(mut self):
        if self._pending_restore and len(self.matched) > 0:
            # Initial restore from a prior ``close()``. We always read
            # from ``_saved_selected`` (untouched across multiple
            # ``tick`` ⇒ ``_refilter`` cycles during async indexing) and
            # clamp into the *current* matched length, so as more
            # entries stream in the cursor settles onto the saved row.
            var s = self._saved_selected
            if s >= len(self.matched): s = len(self.matched) - 1
            if s < 0: s = 0
            self.selected = s
            self.anchor = s
        else:
            self.selected = 0
            self.anchor = 0

    # --- native host (macOS-style UI) ------------------------------------

    def submit(mut self):
        """Open the selected rows (Enter): the host reads
        ``selected_path`` / ``selected_paths``. A query naming an existing
        file by absolute (or ``~/``) path opens that file instead."""
        if not self.picks_project:
            var typed = typed_file_path(self.query.text)
            if len(typed.as_bytes()) > 0:
                self.selected_paths = [typed]
                self.selected_path = typed^
                self.submitted = True
                return
        if self.selected < 0 or self.selected >= len(self.matched):
            return
        self._collect_selected_paths()
        self.submitted = True

    def set_query(mut self, var text: String):
        if text == self.query.text:
            return
        self.query.set_text(text^)
        self._pending_restore = False
        self._refilter()

    def select(mut self, index: Int, anchor: Int):
        """Select row ``index``; rows ``anchor``..``index`` are the multi-
        selection that opens together (``anchor == index`` for one row)."""
        if index < 0 or index >= len(self.matched):
            return
        self._pending_restore = False
        self.selected = index
        self.anchor = anchor if anchor >= 0 and anchor < len(self.matched) \
            else index

    def _collect_selected_paths(mut self):
        """Populate ``selected_paths`` from the multi-select range
        ``[min(anchor, selected) … max(anchor, selected)]`` in row order,
        and set ``selected_path`` to the cursor row so Desktop knows
        which file to focus after opening. Always emits at least one
        path; ``selected_path`` is always a member of ``selected_paths``."""
        self.selected_paths = List[String]()
        var lo = self.anchor if self.anchor < self.selected else self.selected
        var hi = self.selected if self.anchor < self.selected else self.anchor
        if lo < 0: lo = 0
        if hi >= len(self.matched): hi = len(self.matched) - 1
        for matched_item_index in range(lo, hi + 1):
            self.selected_paths.append(self.abs_at(self.matched[matched_item_index]))
        self.selected_path = self.abs_at(self.matched[self.selected])

def typed_file_path(query: String) -> String:
    """``query`` as the path of an existing file, or empty: an absolute
    path or one under ``~/``, surrounding whitespace ignored (a pasted
    path often carries a newline). Relative text stays a filter."""
    var text = String(query.strip())
    if text.startswith("~/"):
        var home = getenv_value(String("HOME"))
        if len(home.as_bytes()) == 0:
            return String("")
        text = home + String(StringSpan(unsafe_from_utf8=text.as_bytes()[1:]))
    if not text.startswith("/"):
        return String("")
    if not stat_file(text).is_file():
        return String("")
    return text^


# --- match algorithm ---------------------------------------------------------
# The query is split on spaces into tokens; each token is then split around
# every ``/``, with each ``/`` kept as its own one-byte part. Every part
# must appear as a case-insensitive **substring** of the path, in order.
# So ``foo bar`` requires the substrings ``foo`` then ``bar``; ``foo/bar``
# additionally requires a literal ``/`` between them — i.e. the parts
# ``foo``, ``/``, ``bar`` matched as substrings in that order.


def quick_open_match(path: String, query: String) -> Bool:
    """Return True iff ``query`` matches ``path`` under the QuickOpen rules.

    Examples (with ``path = "src/turbokod/cell.mojo"``):

    * ``"k/c"`` → matches (``k`` in ``turbokod``, then ``/``, then ``c``
      in ``cell``).
    * ``"k c"`` → matches (``k`` then ``c`` as substrings, in order).
    * ``"km/"`` → does **not** match (``km`` is not a substring).

    With ``path = "myapp/homepage/cms/migrations/0003_snippet_preview_values.py"``
    and query ``"pro/views"``: does **not** match. The literal text
    ``pro`` is absent (``preview`` has ``pre``, not ``pro``), so the
    first part already fails.
    """
    return quick_open_match_parts(path, split_query_parts(query))


def split_query_parts(query: String) -> List[String]:
    """Pre-chew ``query`` into the parts ``quick_open_match_parts``
    matches, with each part ASCII-folded once.

    Hoisting this out of the per-candidate loop is worth more than any
    of the folding work: matching 20k candidates went from 4.3 ms to
    1.3 ms per keystroke purely by not re-splitting (and re-allocating)
    the query for every row."""
    var parts = _split_query_to_parts(query)
    var out = List[String](capacity=len(parts) + 1)
    for ref part in parts:
        out.append(fold_ascii(part))
    return out^


def quick_open_match_parts(path: String, folded_parts: List[String]) -> Bool:
    """``quick_open_match`` against parts already produced by
    ``split_query_parts`` — the form the filter loops use so the query is
    split and folded once per keystroke rather than once per candidate."""
    if len(folded_parts) == 0:
        return True
    var path_bytes = path.as_bytes()
    var pos = 0
    for pi in range(len(folded_parts)):
        var folded_part_bytes = folded_parts[pi].as_bytes()
        var found = find_folded(path_bytes, folded_part_bytes, pos)
        if found < 0:
            return False
        pos = found + len(folded_part_bytes)
    return True


def qualified_name(prefix: String, name: String) -> String:
    """``prefix.name``, or bare ``name`` without a prefix: the match
    haystack a picker builds once per entry, so typing the enclosing
    class or section narrows nested ones."""
    if len(prefix.as_bytes()) == 0:
        return name
    return prefix + String(".") + name


def filter_indices_by_query(
    haystacks: List[String], query: String, start: Int = 0,
) -> List[Int]:
    """Indices into ``haystacks`` that match ``query`` under
    ``quick_open_match`` rules — all indices when the query is empty. The
    symbol / docs pickers precompute their ``container.name`` /
    ``type.name`` haystacks (parallel to their entry lists) in ``open`` /
    ``set_entries`` and filter through this on every keystroke. ``start``
    skips a prefix already filtered (Quick Open's entries arrive
    append-only while the project walk streams in)."""
    var out = List[Int]()
    if len(query.as_bytes()) == 0:
        for haystack_index in range(start, len(haystacks)):
            out.append(haystack_index)
    else:
        # Split + fold the query once for the whole sweep, not once per
        # entry — Quick Open's list runs to tens of thousands.
        var parts = split_query_parts(query)
        for haystack_index in range(start, len(haystacks)):
            if quick_open_match_parts(haystacks[haystack_index], parts):
                out.append(haystack_index)
    return out^


def _split_query_to_parts(q: String) -> List[String]:
    """Split ``q`` on spaces, then split each token around every ``/``,
    keeping ``/`` as its own one-byte part. Empty parts are dropped.
    """
    var out = List[String]()
    var bytes = q.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        if bytes[offset] == 0x20:
            offset += 1
            continue
        # Walk one space-delimited token, emitting parts split on '/'.
        var run_start = offset
        while offset < length and bytes[offset] != 0x20:
            if bytes[offset] == 0x2F:
                if offset > run_start:
                    out.append(String(StringSpan(
                        unsafe_from_utf8=bytes[run_start:offset],
                    )))
                out.append(String("/"))
                offset += 1
                run_start = offset
            else:
                offset += 1
        if offset > run_start:
            out.append(String(StringSpan(
                unsafe_from_utf8=bytes[run_start:offset],
            )))
    return out^


