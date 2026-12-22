"""Is this git command's output the boring one, or is it worth reading?

A completed git operation in the Local-changes view has three possible
fates, and this module decides which:

* **Routine success** — every line of the output is one git always prints
  when nothing interesting happened (``To github.com:…`` /
  ``abc1234..def5678  main -> main`` / ``Fast-forward`` / a diffstat).
  The panels have already refreshed to show the result, so the right UI
  is *nothing*: the spinner closes and the user carries on.
* **Something else** — a ``pre-push`` hook talking, a Dokku or Heroku
  remote streaming a whole deploy log back over ``remote:``, a merge
  narrating a rename detection. The user wants to read that, so it goes
  full screen.
* **Failure** — decided by the exit code, not here.

The test is deliberately "**every** line matched an expected pattern",
not "some line looked alarming". Enumerating what boring looks like is a
closed problem — git's own success messages are a finite, stable set —
whereas enumerating what interesting looks like is open-ended and would
mean guessing at every build tool anyone might have on the far end of a
push. Getting it wrong in this direction shows output the user didn't
need; getting it wrong in the other hides a deploy failure behind a
spinner that quietly vanished.

The one genuinely hard case is ``remote:``. It carries both Dokku's build
log *and* GitHub's "Create a pull request" hint, so the prefix alone
decides nothing — the benign forge hints are enumerated line by line in
``_forge_hint_patterns`` and anything else a remote says is treated as
worth showing.
"""

from std.collections.list import List

from .onig import OnigRegex


# Output shapes. These name git *subcommands*, not the caller's
# operations — ``local_changes`` maps its ``_GITOP_*`` values onto these,
# so the two enums stay independent.
enum GitOut(ImplicitlyCopyable, Equatable, Writable):
    case other
    case commit
    case push
    case pull
    case checkout
    case merge
    case branch_delete
    case restore
    case rebase


comptime GIT_OUT_OTHER = GitOut.other
comptime GIT_OUT_COMMIT = GitOut.commit
comptime GIT_OUT_PUSH = GitOut.push
comptime GIT_OUT_PULL = GitOut.pull
comptime GIT_OUT_CHECKOUT = GitOut.checkout
comptime GIT_OUT_MERGE = GitOut.merge
comptime GIT_OUT_BRANCH_DELETE = GitOut.branch_delete
comptime GIT_OUT_RESTORE = GitOut.restore
comptime GIT_OUT_REBASE = GitOut.rebase


def _transport_patterns() -> List[String]:
    """Progress and ref-update chatter shared by push / pull / fetch."""
    var p = List[String]()
    p.append(String("^To [^ ]+$"))
    p.append(String("^From [^ ]+$"))
    p.append(String("^Enumerating objects: .*$"))
    p.append(String("^Counting objects: .*$"))
    p.append(String("^Delta compression uses up to .*$"))
    p.append(String("^Compressing objects: .*$"))
    p.append(String("^Writing objects: .*$"))
    p.append(String("^Receiving objects: .*$"))
    p.append(String("^Resolving deltas: .*$"))
    p.append(String("^Unpacking objects: .*$"))
    p.append(String("^Total [0-9]+ .*$"))
    p.append(String("^Everything up-to-date$"))
    p.append(String("^Already up[ -]to[ -]date\\.$"))
    # Ref updates, as printed in the summary block. The spacing around
    # ``->`` has to stay loose: push prints ``main -> main``, but fetch
    # pads the local-ref column out to a fixed width, so the same update
    # arrives as ``main       -> origin/main``.
    p.append(String("^ *[0-9a-f]+\\.\\.[0-9a-f]+ +\\S+ +-> +\\S+$"))
    p.append(String(
        "^ *\\+ [0-9a-f]+\\.\\.\\.[0-9a-f]+ +\\S+ +-> +\\S+ +"
        "\\(forced update\\)$"
    ))
    p.append(String("^ *\\* \\[new branch\\] +\\S+ +-> +\\S+$"))
    p.append(String("^ *\\* \\[new tag\\] +\\S+ +-> +\\S+$"))
    p.append(String("^ *- \\[deleted\\] +.*-> +\\S+$"))
    # ``git push <remote> --delete <branch>`` has no ``->`` column.
    p.append(String("^ *- \\[deleted\\] +\\S+$"))
    p.append(String("^ *\\* branch +\\S+ +-> FETCH_HEAD$"))
    p.append(String("^branch '.*' set up to track .*$"))
    return p^


def _forge_hint_patterns() -> List[String]:
    """The ``remote:`` lines an ordinary forge push prints — progress
    echoed back, and the "open a pull request" nudge GitHub / GitLab add
    when you push a new branch.

    Enumerated rather than allowing ``remote:`` wholesale, because that
    prefix is also how a Dokku / Heroku remote streams a deploy log, and
    the deploy log is the thing we exist to show."""
    var p = List[String]()
    p.append(String("^remote: *$"))
    p.append(String("^remote: Enumerating objects: .*$"))
    p.append(String("^remote: Counting objects: .*$"))
    p.append(String("^remote: Compressing objects: .*$"))
    p.append(String("^remote: Resolving deltas: .*$"))
    p.append(String("^remote: Total [0-9]+ .*$"))
    p.append(String("^remote: Create a pull request for .* by visiting:$"))
    p.append(String("^remote: To create a merge request for .*, visit:$"))
    p.append(String("^remote: View merge request for .*:$"))
    p.append(String("^remote: *https?://\\S+$"))
    # GitHub's note when an admin pushes past a branch ruleset. Only the
    # pull-request rule is routine: the heading alone says nothing, and
    # any other bypassed rule (required checks, signed commits, …) still
    # shows the log.
    p.append(String("^remote: Bypassed rule violations for \\S+:$"))
    p.append(String(
        "^remote: - Changes must be made through a pull request\\.?$"
    ))
    return p^


def _diffstat_patterns() -> List[String]:
    """``--stat`` output: the per-file bar chart plus the summary and
    mode-change lines. Printed by commit, merge, and pull."""
    var p = List[String]()
    p.append(String("^ *[0-9]+ files? changed.*$"))
    p.append(String("^ .* \\| +Bin .*$"))
    p.append(String("^ .* \\| +[0-9]+ [+-]* *$"))
    p.append(String("^ create mode [0-7]+ .*$"))
    p.append(String("^ delete mode [0-7]+ .*$"))
    p.append(String("^ mode change [0-7]+ => [0-7]+ .*$"))
    p.append(String("^ rename .* \\([0-9]+%\\)$"))
    p.append(String("^ copy .* \\([0-9]+%\\)$"))
    return p^


def _autostash_patterns() -> List[String]:
    """The two lines ``--autostash`` adds around an operation that had to
    park dirty worktree changes for the duration. Both narrate a stash
    that has already been put back, so a pull that autostashed is just a
    pull that succeeded.

    ``Applied autostash.`` carries the rebase progress-redraw prefix
    because rebase prints it *into* the redraw line with no newline
    first — what actually arrives is one line reading
    ``Rebasing (1/3)\\rRebasing (2/3)\\rApplied autostash.``

    The failure wording (``Applying autostash resulted in conflicts.``)
    deliberately isn't here: that's the one autostash outcome where the
    user's changes are still sitting in the stash and they have to act."""
    var p = List[String]()
    p.append(String("^Created autostash: [0-9a-f]+$"))
    p.append(String(
        "^(?:Rebasing \\([0-9]+/[0-9]+\\)\\r)*Applied autostash\\.$"
    ))
    return p^


def _rebase_patterns() -> List[String]:
    """A rebase that ran to completion. Shared with pull, because
    ``pull.rebase`` makes these a plain pull's output."""
    var p = List[String]()
    # A successful rebase redraws its progress counter with ``\r`` and
    # then prints the verdict *on the same line*, so what arrives is
    # one line of "Rebasing (1/3)\rRebasing (2/3)\r…Successfully
    # rebased…". ``is_routine`` splits on ``\n`` only, so the pattern
    # has to swallow the whole redraw train rather than expecting the
    # verdict at the start of a line.
    p.append(String(
        "^(?:Rebasing \\([0-9]+/[0-9]+\\)\\r)*"
        "Successfully rebased and updated \\S+\\.$"
    ))
    # Progress that lands in its own chunk (a rebase slow enough that
    # we classify mid-flight, before the verdict arrives).
    p.append(String("^(?:Rebasing \\([0-9]+/[0-9]+\\)\\r?)+$"))
    p.append(String("^Current branch .* is up to date\\.$"))
    # The ``am``-backend wording, still what older git prints.
    p.append(String(
        "^First, rewinding head to replay your work on top of it\\.\\.\\.$"
    ))
    p.append(String("^Applying: .*$"))
    return p^


def _merge_patterns() -> List[String]:
    """What a merge-style integration prints on success — by ``merge``
    itself and by a ``pull`` configured to merge."""
    var p = List[String]()
    p.append(String("^Updating [0-9a-f]+\\.\\.[0-9a-f]+$"))
    p.append(String("^Fast-forward$"))
    p.append(String("^Merge made by the '.*' strategy\\.$"))
    return p^


def _branch_state_patterns() -> List[String]:
    """The "where does this branch stand" block git prints after a
    checkout, and the parenthesised hint that follows it."""
    var p = List[String]()
    p.append(String("^Your branch is up to date with '.*'\\.$"))
    p.append(String("^Your branch is ahead of '.*' by [0-9]+ commits?\\.$"))
    p.append(String("^Your branch is behind '.*' by [0-9]+ commits?.*$"))
    p.append(String("^Your branch and '.*' have diverged,$"))
    p.append(String(
        "^and have [0-9]+ and [0-9]+ different commits each, respectively\\.$"
    ))
    p.append(String("^ *\\(use \"git .*\"\\)$"))
    return p^


def routine_patterns(kind: GitOut) -> List[String]:
    """Every line pattern that counts as "nothing to see here" for
    ``kind``. An empty list means nothing is routine, so all output shows
    — which is what ``GIT_OUT_OTHER`` deliberately gets."""
    var p = List[String]()
    match kind:
        case .commit:
            # "[main 3fdfe00] subject" — also covers "[detached HEAD abc1234]".
            p.append(String("^\\[[^]]+ [0-9a-f]+\\] .*$"))
            p.extend(_diffstat_patterns())
        case .push:
            p.extend(_transport_patterns())
            p.extend(_forge_hint_patterns())
        case .pull:
            p.extend(_transport_patterns())
            p.extend(_forge_hint_patterns())
            p.extend(_diffstat_patterns())
            # A pull is a fetch plus whichever integration the repo is
            # configured for, so the rebase verdicts are pull output too.
            p.extend(_rebase_patterns())
            p.extend(_autostash_patterns())
            p.extend(_merge_patterns())
        case .checkout:
            p.append(String("^Switched to branch '.*'$"))
            p.append(String("^Switched to a new branch '.*'$"))
            p.append(String("^Already on '.*'$"))
            # Local modifications carried across the switch.
            p.append(String("^[MADRCU]\t.*$"))
            p.extend(_branch_state_patterns())
        case .merge:
            p.extend(_merge_patterns())
            p.append(String("^Already up[ -]to[ -]date\\.$"))
            p.extend(_diffstat_patterns())
            p.extend(_autostash_patterns())
        case .rebase:
            p.extend(_rebase_patterns())
            p.extend(_autostash_patterns())
        case .branch_delete:
            p.append(String("^Deleted branch .* \\(was [0-9a-f]+\\)\\.$"))
        case .restore:
            p.append(String("^Removing .*$"))
            p.append(String("^Updated [0-9]+ paths? from .*$"))
        case .other:
            pass
    return p^


def complete_lines(output: String) -> String:
    """``output`` truncated at its last newline.

    Used when classifying a *live* capture: the final line is probably
    half-read, and half a line can fail to match a pattern it would have
    matched a moment later. Trailing-newline-only input comes back
    unchanged."""
    var bytes = output.as_bytes()
    var offset = len(bytes)
    while offset > 0:
        if bytes[offset - 1] == 0x0A:
            return String(StringSpan(unsafe_from_utf8=bytes[0:offset]))
        offset -= 1
    return String("")


struct GitOutputMatcher(Movable):
    """Compiled ``routine_patterns`` for one output kind.

    Built once per kind and kept for the session by ``GitOutputMatchers``,
    not per classification: the live path re-checks on every frame that
    the capture grows, and recompiling thirty regexes per frame to answer
    "still boring?" would be silly.

    A pattern libonig refuses to compile is dropped rather than fatal —
    the cost is that one shape of boring output stops being recognized
    and the user sees a log they didn't need, which is the safe way to be
    wrong here."""

    var regexes: List[OnigRegex]

    def __init__(out self, kind: GitOut):
        self.regexes = List[OnigRegex]()
        var pats = routine_patterns(kind)
        for ref pattern in pats:
            try:
                self.regexes.append(OnigRegex(pattern))
            except:
                continue

    def __init__(out self):
        """Matcher that recognizes nothing — any non-blank output is
        worth showing."""
        self.regexes = List[OnigRegex]()

    def release(mut self):
        """Free this kind's compiled patterns. Teardown only — nothing
        may call ``is_routine`` afterwards."""
        for ref regex in self.regexes:
            regex.release()
        self.regexes = List[OnigRegex]()

    def is_routine(self, output: String) -> Bool:
        """True when every non-blank line of ``output`` matches one of the
        compiled patterns. Empty output is routine (git said nothing, so
        there is nothing to read)."""
        if len(self.regexes) == 0:
            return len(String(output.strip()).as_bytes()) == 0
        var bytes = output.as_bytes()
        var start = 0
        var offset = 0
        while offset <= len(bytes):
            var at_end = offset == len(bytes)
            if at_end or bytes[offset] == 0x0A:
                if offset > start:
                    var line = String(StringSpan(
                        unsafe_from_utf8=bytes[start:offset],
                    ))
                    if not self._line_is_routine(line):
                        return False
                start = offset + 1
            if at_end:
                break
            offset += 1
        return True

    def _line_is_routine(self, line: String) -> Bool:
        var trimmed = String(line.strip())
        if len(trimmed.as_bytes()) == 0:
            return True
        for regex_index in range(len(self.regexes)):
            var m = self.regexes[regex_index].search(line)
            if m and m.value().start >= 0:
                return True
        return False


struct GitOutputMatchers(Movable):
    """One ``GitOutputMatcher`` per output kind, compiled on first use and
    kept for the rest of the session.

    The owner (``LocalChanges``) holds one of these and names a *kind*
    per operation instead of building a matcher per operation. That's not
    just about avoiding ~15 regex compiles per ``git push``: an
    ``OnigRegex`` never frees its libonig handles (see the ``OnigRegex``
    doc comment), so a matcher per operation leaked ~25 KB on every
    commit, push, pull, checkout, merge and rebase, for the life of the
    process. Compiling once per kind bounds it at ~200 KB total.

    Storage is parallel ``kinds`` / ``matchers`` arrays — there are nine
    kinds, so a linear scan is the whole lookup.
    """

    var kinds: List[GitOut]
    var matchers: List[GitOutputMatcher]

    def __init__(out self):
        self.kinds = List[GitOut]()
        self.matchers = List[GitOutputMatcher]()

    def is_routine(mut self, kind: GitOut, output: String) -> Bool:
        """``GitOutputMatcher.is_routine`` for ``kind``, compiling that
        kind's patterns if this is their first use."""
        var index = self._ensure(kind)
        return self.matchers[index].is_routine(output)

    def _ensure(mut self, kind: GitOut) -> Int:
        for kind_index in range(len(self.kinds)):
            if self.kinds[kind_index] == kind:
                return kind_index
        self.kinds.append(kind)
        self.matchers.append(GitOutputMatcher(kind))
        return len(self.kinds) - 1

    def release(mut self):
        """Free every compiled kind and empty the table.

        One of these lives per window (on ``LocalChanges``), and its ~200 KB
        of handles isn't reachable from the ``GrammarRegistry``, so window
        teardown has to release it separately. Idempotent; a later
        ``is_routine`` recompiles the kind it needs."""
        for matcher_index in range(len(self.matchers)):
            self.matchers[matcher_index].release()
        self.kinds = List[GitOut]()
        self.matchers = List[GitOutputMatcher]()


