"""Shared search-mode flags: case sensitive, whole word, regex.

Used by the in-file Find/Replace flow (``editor.find_next``,
``editor.find_previous``, ``editor.replace_all``) and the project-wide
search (``project_find.ProjectFind`` and ``project.find_in_project`` /
``project.replace_in_project``). The values map directly onto the
three toggle buttons on the Find prompt and the Find-in-Project
dialog (``Cc`` / ``W`` / ``.*``).

Default-constructed ``SearchOptions`` is all toggles off: case-insensitive
(``Cc`` off), literal substring match, no word boundary.

``LineSearcher`` is the matcher every find/replace site goes through.
It picks between a branchless SIMD byte scan and libonig per *line*,
which is what lets the common case (a literal ASCII needle) skip the
regex engine without giving up libonig's Unicode case folding on the
lines that actually need it.
"""

from std.collections.optional import Optional

from .case_fold import find_exact, fold_ascii, is_ascii, scan_folded
from .onig import OnigRegex
from .string_utils import past_empty_match


struct SearchOptions(ImplicitlyCopyable, Movable):
    var case_sensitive: Bool
    var whole_word: Bool
    var regex: Bool

    def __init__(out self):
        self.case_sensitive = False
        self.whole_word = False
        self.regex = False

    def __init__(
        out self, case_sensitive: Bool, whole_word: Bool, regex: Bool,
    ):
        self.case_sensitive = case_sensitive
        self.whole_word = whole_word
        self.regex = regex



def default_search_options() -> SearchOptions:
    """Factory for the all-flags-off default. Used as the default
    argument value for ``find_next`` / ``find_previous`` / ``replace_all``
    and the project-wide variants so callers that don't care about
    toggles get a literal, case-insensitive substring search."""
    return SearchOptions()


def regex_escape_literal(needle: String) -> String:
    """Escape ``needle`` so libonig treats every byte as literal. Used
    when the user has opted into whole-word or case-insensitive but
    *not* regex — we still need a regex to express the boundary or
    ``(?i)`` flag, so the literal needle is escaped first."""
    var out = List[UInt8]()
    for byte in needle.as_bytes():
        var c = Int(byte)
        # Every metachar libonig recognizes in the default syntax, the
        # backslash for the escape itself, and ``/`` (harmless escaped,
        # and a delimiter in some grammar contexts).
        if c == 0x5C or c == 0x2E or c == 0x5E or c == 0x24 \
                or c == 0x2A or c == 0x2B or c == 0x3F or c == 0x28 \
                or c == 0x29 or c == 0x5B or c == 0x5D or c == 0x7B \
                or c == 0x7D or c == 0x7C or c == 0x2F:
            out.append(0x5C)
        out.append(byte)
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def build_search_regex(
    needle: String, opts: SearchOptions,
) -> Optional[OnigRegex]:
    """Compile ``needle`` into a regex honoring ``opts`` flags, or
    return None when the byte-match fast path is sufficient. The
    fast path is reserved for ``case_sensitive=True`` + literal
    needle (W off, .* off): a plain case-sensitive substring scan.
    Every other configuration — including the all-off default
    (Cc off → case-insensitive) — funnels through libonig.

    Whole-word is implemented as ``\\b(?:...)\\b``. Case-insensitive
    via the ``(?i)`` modifier. Regex mode uses the user's pattern
    verbatim; literal mode escapes regex metacharacters first.
    Returns None for an unparseable pattern as well — callers should
    treat that the same as "no match" rather than crashing."""
    if opts.case_sensitive and not opts.whole_word and not opts.regex:
        return Optional[OnigRegex]()
    var pattern: String
    if opts.regex:
        pattern = needle
    else:
        pattern = regex_escape_literal(needle)
    if opts.whole_word:
        pattern = String("\\b(?:") + pattern + String(")\\b")
    if not opts.case_sensitive:
        var joined = String("(?i)") + pattern
        pattern = joined^
    try:
        return Optional[OnigRegex](OnigRegex(pattern))
    except:
        return Optional[OnigRegex]()


comptime _NO_FAST_PATH: Int = -2
"""``LineSearcher._fast_find`` sentinel: this line needs libonig. Distinct
from ``-1``, which means the SIMD scan ran and found nothing."""


@fieldwise_init
struct MatchSpan(ImplicitlyCopyable, Movable):
    """Half-open ``[start, end)`` byte offsets of one match within a
    line. The same shape as ``OnigMatch``'s group 0, minus the group
    bookkeeping no find/replace caller uses."""
    var start: Int
    var end: Int


struct LineSearcher(ImplicitlyCopyable, Movable):
    """Matches one needle against one line at a time, under ``opts``.

    Every find/replace path in the editor and in project-wide search
    goes through this, and it exists to answer one question per line:
    *can this line be matched with a branchless SIMD byte scan, or does
    it need libonig?*

    The literal fast path (``case_fold.scan_folded`` / ``find_exact`` —
    a two-ended SIMD prefilter that folds the haystack in register)
    applies when the search is a plain substring search
    (no ``W``, no ``.*``) **and** either the search is case-sensitive,
    or both the needle and the line are pure ASCII. That last clause is
    the interesting one: an ASCII-only fold cannot reproduce libonig's
    Unicode case folding (``Ä``/``ä``, or ``ſ``->``s``), so a line
    carrying any non-ASCII byte falls back to the ``(?i)`` regex and
    keeps today's behavior exactly. Since the gate is per line rather
    than per file, one em dash in a comment costs one slow line instead
    of a slow file — see ``case_fold``'s "don't stop early" note, which
    is the same lesson one level up.

    Measured over a 1.7 MB corpus of real source, line by line
    (``bench/fold_bench.mojo``): the old per-line ``(?i)`` walk ran at
    ~270 MiB/s, this at ~1.1 GiB/s case-insensitive and ~3 GiB/s with
    Cc on (where no ASCII check is needed at all). At a typical ~46-byte
    line the remaining cost is per-call overhead, not bytes — the same
    scan over one flat blob hits 16 GiB/s. Line granularity is what buys
    the per-line libonig fallback and the result line numbers, and it is
    the reason this stops at ~4x rather than ~50x.

    ``fast`` and ``regex`` are not exclusive — a case-insensitive literal
    search sets both and decides per line. A case-sensitive literal
    search needs no regex at all (``regex`` is None), and regex / whole-word
    modes have no fast path (``fast`` is False)."""

    var needle: String
    """The needle, ASCII-folded when the search is case-insensitive.
    Folded once here, never per line or per candidate."""
    var fast: Bool
    var case_insensitive: Bool
    var regex: Optional[OnigRegex]

    def __init__(out self, needle: String, opts: SearchOptions):
        self.regex = build_search_regex(needle, opts)
        self.case_insensitive = not opts.case_sensitive
        var bytes = needle.as_bytes()
        self.fast = (
            len(bytes) > 0
            and not opts.regex
            and not opts.whole_word
            and (opts.case_sensitive or is_ascii(bytes))
        )
        self.needle = fold_ascii(needle) if self.case_insensitive else needle

    def usable(self) -> Bool:
        """False when this searcher can never match — an empty needle,
        or a regex the user typed that libonig refused to compile.
        Callers treat it as "no matches" rather than erroring."""
        return self.fast or Bool(self.regex)

    def release(mut self):
        """Hand this searcher's compiled regex back to libonig.

        Needed because ``build_search_regex`` fires for every
        configuration except case-sensitive-literal — including the
        all-off default, which is case-*insensitive* — and an
        ``OnigRegex`` is not reclaimed by going out of scope (see its doc
        comment). Without this, each distinct needle stranded ~1 KB for
        the life of the process: one per project-wide search, and one per
        needle change in the Find box.

        Same precondition as ``OnigRegex.release``: no ``search`` /
        ``rsearch`` / ``search_span`` call may follow, and copies of this
        searcher alias the same handle. Release at a teardown point —
        when the searcher is being replaced or is going out of scope.
        Double release is harmless (the shim's free-one is a no-op once
        the pair has left its registry)."""
        if self.regex:
            self.regex.value().release()
            self.regex = Optional[OnigRegex]()
        self.fast = False

    def _fast_find(self, line_bytes: Span[UInt8, _], start: Int) -> Int:
        """Fast-path result: a byte offset, ``-1`` for "no match here",
        or ``_NO_FAST_PATH`` when this line has to go to libonig.

        The case-insensitive branch gets its match and its "was this line
        pure ASCII?" verdict from a single pass (``scan_folded``) — asking
        ``is_ascii`` first and then searching reads every line twice."""
        if not self.fast:
            return _NO_FAST_PATH
        if not self.case_insensitive:
            return find_exact(line_bytes, self.needle.as_bytes(), start)
        var scan = scan_folded(line_bytes, self.needle.as_bytes(), start)
        if not scan.ascii_only:
            return _NO_FAST_PATH
        return scan.at

    def _span_of(self, at: Int) -> Optional[MatchSpan]:
        if at < 0:
            return Optional[MatchSpan]()
        return Optional[MatchSpan](
            MatchSpan(at, at + len(self.needle.as_bytes()))
        )

    def _regex_span(self, line: String, start: Int) -> Optional[MatchSpan]:
        if not self.regex:
            return Optional[MatchSpan]()
        var m = self.regex.value().search_at(line, start)
        guard case .some(mv) = m else:
            return Optional[MatchSpan]()
        if mv.start < 0 or mv.end < mv.start:
            return Optional[MatchSpan]()
        return Optional[MatchSpan](MatchSpan(mv.start, mv.end))

    def search(self, line: String, start: Int) -> Optional[MatchSpan]:
        """First match at or after byte offset ``start``, or None."""
        if start > len(line.as_bytes()):
            return Optional[MatchSpan]()
        var at = self._fast_find(line.as_bytes(), start)
        if at != _NO_FAST_PATH:
            return self._span_of(at)
        return self._regex_span(line, start)

    def search_span(self, line_bytes: Span[UInt8, _], start: Int) -> Optional[MatchSpan]:
        """``search`` for callers that already hold bytes — a line range
        inside a file buffer, say. Only the libonig fallback materializes
        a ``String``, so a whole-file walk allocates nothing per line on
        the fast path. ``line_bytes`` must start and end on UTF-8 boundaries."""
        if start > len(line_bytes):
            return Optional[MatchSpan]()
        var at = self._fast_find(line_bytes, start)
        if at != _NO_FAST_PATH:
            return self._span_of(at)
        if not self.regex:
            return Optional[MatchSpan]()
        return self._regex_span(String(StringSpan(unsafe_from_utf8=line_bytes)), start)

    def matches_whole(self, text: String) -> Bool:
        """True when ``text`` is *itself* a hit — a match anchored at byte
        0 that consumes every byte.

        Drives the Replace button: if the current selection is a match,
        replacing it is the right thing to do; if it isn't, Replace just
        walks forward to the next hit. Goes through the same searcher as
        the walk so the two can't disagree about what counts as a match
        under a given set of toggles.
        """
        var length = len(text.as_bytes())
        if length == 0:
            return False
        var m = self.search(text, 0)
        guard case .some(mv) = m else:
            return False
        return mv.start == 0 and mv.end == length

    def rsearch(self, line: String, limit: Int) -> Optional[MatchSpan]:
        """Last match whose start is <= ``limit``, or None. Neither
        libonig nor the SIMD scan has a reverse search, so both walk
        forward keeping the right-most hit."""
        if limit < 0:
            return Optional[MatchSpan]()
        var best = Optional[MatchSpan]()
        var pos = 0
        var length = len(line.as_bytes())
        while pos <= length:
            var m = self.search(line, pos)
            guard case .some(mv) = m else:
                break
            if mv.start > limit:
                break
            best = Optional[MatchSpan](mv)
            # Zero-width matches (possible in regex mode only) still have
            # to advance or this loop never terminates.
            pos = mv.end if mv.end > mv.start else past_empty_match(line.as_bytes(), mv.start)
        return best^


struct SearcherCache(ImplicitlyCopyable, Movable):
    """Holds the last ``LineSearcher`` so a repeated search reuses its
    compiled regex instead of building a new one.

    This is a memory fix, not a speed one. ``build_search_regex`` fires
    for every configuration except case-sensitive-literal — including the
    all-off default, which is case-*insensitive* — and an ``OnigRegex``
    is not reclaimed by going out of scope (see the ``OnigRegex`` doc
    comment). So each Find, F3, Replace and Replace-All used to strand
    ~1 KB for the life of the process; stepping through a big file's
    matches was a slow leak with a keyboard shortcut attached.

    One slot, not a map: the repeat we care about is "same needle, same
    toggles, again" (F3, or Replace stepping match to match). Changing
    the needle compiles once, as it must — and ``get`` releases the
    searcher it evicts, so a *changing* needle costs one live regex
    rather than one per distinct needle ever searched. (Caching alone
    only ever fixed the repeat half of this; the eviction was still a
    drip.)

    Not aliasing-hazardous despite being ``ImplicitlyCopyable``: a copy
    is a fresh, empty cache (``__copyinit__``), so no two caches can name
    the same handle — which is what lets ``Editor`` be copied. Callers hold a
    ``get`` result only for the duration of one search and never re-enter
    ``get`` while holding it, which is the precondition the eviction
    release needs.
    """

    var needle: String
    var opts: SearchOptions
    var searcher: LineSearcher
    var valid: Bool

    def __init__(out self):
        self.needle = String("")
        # Case-sensitive literal on purpose: that's the one configuration
        # ``build_search_regex`` answers without compiling, so a
        # default-constructed cache (one per ``Editor``) doesn't strand a
        # regex for a search nobody ran. ``valid`` is False, so this
        # placeholder is never handed out.
        self.opts = SearchOptions(True, False, False)
        self.searcher = LineSearcher(String(""), self.opts)
        self.valid = False

    def __copyinit__(mut self, copy: Self):
        """A fresh, empty cache: copies never share the cached searcher's
        regex handles (see the struct doc)."""
        self = Self()

    def get(mut self, needle: String, opts: SearchOptions) -> LineSearcher:
        """The searcher for ``(needle, opts)``, compiling only on a miss.

        The returned value shares the cached ``OnigRegex`` handles —
        ``LineSearcher`` copies alias rather than duplicate — so callers
        can hold it for the duration of a search without extending any
        lifetime.
        """
        if self.valid and self.needle == needle \
                and self.opts.case_sensitive == opts.case_sensitive \
                and self.opts.whole_word == opts.whole_word \
                and self.opts.regex == opts.regex:
            return self.searcher
        # Give the evicted searcher's regex back before overwriting the
        # slot — plain assignment reclaims nothing.
        if self.valid:
            self.searcher.release()
        self.searcher = LineSearcher(needle, opts)
        self.needle = needle
        self.opts = opts
        self.valid = True
        return self.searcher

    def release(mut self):
        """Drop the cached searcher's regex and empty the slot.

        For teardown points that discard the whole cache — reopening an
        ``Editor`` onto a different file, or the editor itself going
        away. Idempotent; ``get`` recompiles on the next call."""
        if self.valid:
            self.searcher.release()
            self.valid = False
        self.needle = String("")
