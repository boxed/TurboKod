"""Project-wide identifier index for the Find Symbol picker.

## Why this exists

``find_symbol`` used to spawn one ``rg`` per keystroke with the pattern
``\\b[A-Za-z0-9_]*<query>[A-Za-z0-9_]*\\b``. Three measured problems with
that (numbers from a 10,844-file / 82 MB checkout):

1. **The regex was vacuous.** With the query sanitized to identifier
   bytes, the greedy ``[A-Za-z0-9_]*`` on either side absorbs whatever
   the ``\\b`` would have anchored, so the pattern selects exactly the
   lines a plain literal substring search would. Verified as a set on
   six queries spanning 282–83,887 matching lines: identical, with one
   divergence in 1,503 matches (``r"'\\x1ó34'"``, where Rust's
   Unicode-aware ``\\b`` refuses to fire next to ``ó`` — and
   ``_extract_identifier`` walks ASCII-only bytes, so it yields ``x1``
   either way).
2. **It cost 25x the CPU of that literal.** ``rg --stats`` reported
   2.67 s of search CPU for the regex against 0.11 s for ``-F`` on the
   same corpus. A thread pool hid it in wall clock; it was still ~2.7
   CPU-seconds per keypress.
3. **``--smart-case`` was inert.** The ``A-Z`` inside the character
   class trips rg's uppercase detection, so every search ran
   case-sensitive no matter what the user typed. Case-sensitive is the
   behavior we want, but it should be chosen, not an accident — see
   ``SYMBOL_SEARCH_CASE_SENSITIVE``.

So the win was never a faster matcher: it was not re-reading the whole
project on every keystroke. This module scans once, keeps the unique
identifiers, and answers a keystroke with a single SIMD pass over a few
MB instead of a subprocess over tens of MB.

## Layout, and why it is per-file

``blob`` is a NUL-separated run of identifier names grouped into
**per-file segments**, deduped only *within* a file. Cross-file dedupe
happens at query time, over the few hundred hits — and that is also
where the reported location is chosen. Each entry remembers one
occurrence per file (the definition-shaped one if the file has it,
else the first mention, see ``symbol_seed.mojo``); ``search`` keeps,
per name, the occurrence with the best ``seed_priority`` across files
rather than the first segment it swept.

The obvious alternative — one globally-deduped table — is smaller
(2.1 MB vs 4.2 MB on the corpus above) but cannot be maintained. To
drop a re-indexed file's contribution you must know whether each of its
names still occurs in some *other* file, which needs a full inverted
index. Without one you either rebuild everything or leave ghost entries
for symbols that no longer exist. Per-file segments make re-indexing a
segment swap: one file changed, one segment replaced, nothing else
touched. The extra 2 MB costs ~0.5 ms a keystroke, against the
160–490 ms this replaces.

Segments are append-only. Re-indexing a file appends a fresh segment
and marks the old one dead; dead bytes are still swept by the SIMD pass
(harmless — hits landing in a dead segment are dropped) until
``compact`` reclaims them once they cross ``_COMPACT_DEAD_PERCENT``.

## Staleness

The index is a *cache*, never the authority. Five mechanisms, cheapest
first:

1. **Unsaved edits are indexed from the buffer**, via
   ``reindex_from_text``. This is strictly more correct than the ``rg``
   it replaces: rg reads disk, so a symbol you just typed and have not
   saved was invisible to the old picker.
2. **``reindex_file`` patches one segment** in microseconds, for a host
   that knows a specific file changed. The picker is modal, so nothing
   currently needs it — a save while the picker is closed is caught by
   (3) on the next open. It is kept because it is the cheap path any
   future non-modal surface will want, and because (3) is built out of
   it.
3. **A revalidation sweep on picker open** — ``begin_revalidation`` plus
   ``revalidate_step``, which re-``stat``s indexed files and re-indexes
   only those whose ``(size, mtime_sec, mtime_nsec)`` moved. 10.8k
   stats is ~16 ms, amortized over frames. Nanosecond precision matters
   here: ``mtime_sec`` alone misses a same-second same-size rewrite,
   which ``git checkout`` produces routinely.
4. **A cold or mid-sweep index falls back to ``rg``.** ``is_ready``
   gates the fast path, so a staleness bug can make the picker slow,
   never wrong.
5. **Submit-time verification** — ``verify_occurrence_in`` re-checks that
   the identifier really sits at the recorded ``(line, col)`` before the
   host lands on that seed (the fallback when no language server's
   ``workspace/symbol`` answers), and relocates it within the file if it
   moved. A stale seed costs a file read, not a jump to
   the wrong place.

The residual gap, stated plainly: a file rewritten by an outside
process while the picker is already open is not noticed until the next
sweep. The old per-keystroke rg would have seen it. Mechanism 5 is what
keeps the consequence to a wasted read.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .case_fold import find_exact
from .file_io import looks_binary, read_file, stat_file
from .symbol_seed import is_definition_site, seed_priority
from .string_utils import is_ascii_ident_byte


comptime SYMBOL_MIN_LEN: Int = 2
"""Shortest identifier worth storing.

``find_symbol`` refuses to search for a query under 2 characters, and a
2-character query cannot be a substring of a 1-character name, so
length-1 identifiers are unreachable by construction. Dropping them is
free."""

comptime SYMBOL_MAX_LEN: Int = 128
"""Longest identifier worth storing. Past this we are looking at
minified output or base64 embedded in a source file, not a symbol
anyone will pick from a list."""

comptime SYMBOL_SEARCH_CASE_SENSITIVE: Bool = True
"""Find Symbol matches case-sensitively.

This preserves what the picker has always actually done — the old
``rg --smart-case`` was overridden by the ``A-Z`` in its own character
class — but states it as a decision. Nothing reads this constant: the
searches call ``find_exact``. Changing the decision means calling
``case_fold``'s ``find_folded`` there instead, which runs at the same
throughput and costs a pre-folded blob."""

comptime _MAX_FILE_BYTES: Int = 4 * 1024 * 1024
"""Files larger than this are skipped. A 4 MB source file is generated
or vendored; indexing it buys nothing and its identifiers are noise."""

comptime _BINARY_SNIFF_BYTES: Int = 1024
"""How much of a file's head we scan for a NUL before deciding it is
binary. Same heuristic ``rg`` uses, and for the same reason: a NUL in
the first block is a near-perfect binary tell and costs nothing."""

comptime _COMPACT_DEAD_PERCENT: Int = 50
"""Percent of ``blob`` that must be dead segments before ``compact``
bothers rewriting it."""

# The most files the build reserves room for ahead of time (see where
# ``pending`` is filled); past it the lists grow as they go.
comptime _RESERVE_MAX_FILES = 50000


def _starts_with_digit(bytes: Span[UInt8, _]) -> Bool:
    if len(bytes) == 0:
        return False
    return 0x30 <= Int(bytes[0]) and Int(bytes[0]) <= 0x39


def _hash_bytes(bytes: Span[UInt8, _]) -> UInt64:
    """FNV-1a. Used for both of this module's lookup tables.

    Both tables replaced linear scans that were quietly quadratic: the
    path roster was O(files^2) on a re-listing (117M string compares on
    a 10.8k-file checkout — enough to make the picker's own index build
    the slowest thing in the program), and the within-file dedupe was
    O(unique^2 * len) in a re-scan of the growing segment, which a
    single large generated file could stretch into seconds."""
    var h = UInt64(0xCBF29CE484222325)
    for ref byte in bytes:
        h = (h ^ UInt64(byte)) * UInt64(0x100000001B3)
    return h


def _slot_capacity_for(n: Int) -> Int:
    """Power-of-two table size holding ``n`` keys under a 0.7 load
    factor, with a floor that keeps tiny projects off the growth path."""
    var cap = 64
    while cap * 7 < n * 10:
        cap *= 2
    return cap


@fieldwise_init
struct SymbolHit(ImplicitlyCopyable, Movable):
    """One query result: the identifier plus the occurrence that ranks
    best as a seed (see ``symbol_seed.mojo``) — the definition site when
    one was recognized, the first mention otherwise."""
    var name: String
    var path: String
    var line: Int      # 1-based
    var column: Int    # 1-based byte column


@fieldwise_init
struct _Segment(ImplicitlyCopyable, Movable):
    """One file's contribution to ``blob``.

    ``live`` going False is how a re-index retires the old contents
    without disturbing any other segment's offsets."""
    var file_id: Int32
    var blob_start: Int32
    var blob_end: Int32
    var entry_start: Int32    # first entry ordinal owned by this segment
    var entry_end: Int32      # one past the last
    var live: Bool


struct SymbolIndex(Movable):
    """Per-project identifier index. Built incrementally, queried with
    one SIMD pass. See the module docstring for layout and staleness."""

    var root: String

    # --- the searchable corpus ---
    # NUL-separated identifier names. A leading NUL keeps every name
    # both preceded and followed by a separator, so a needle can never
    # straddle two names.
    var blob: List[UInt8]
    # Entry ordinal -> offset of its first byte in ``blob``. Sorted
    # ascending (segments only ever append), which is what lets
    # ``_entry_at`` binary-search a raw hit offset back to an entry.
    # An entry's length and segment are not stored: names sit back to
    # back, so the next entry's offset gives the length (``_entry_length``),
    # and segments own consecutive entries (``_entry_segment``). The two lists
    # were 8 of an entry's 21 bytes of bookkeeping.
    var entry_offset: List[Int32]
    var entry_line: List[Int32]
    var entry_col: List[Int32]
    # True when ``(entry_line, entry_col)`` is a definition-shaped occurrence
    # (``class Name``, ``def Name``, ``Name = …`` at column 0, …) rather
    # than the first mention. See ``symbol_seed.mojo``.
    var entry_is_definition: List[Bool]

    # --- per-file bookkeeping ---
    var files: List[String]
    var file_size: List[Int64]
    var file_mtime_sec: List[Int64]
    var file_mtime_nsec: List[Int64]
    # ``seed_priority`` of the file for a mention / a definition,
    # computed once at registration so ``search`` does no path work.
    var file_mention_priority: List[Int32]
    var file_definition_priority: List[Int32]
    # Index into ``segments``, or -1 when the file is known but has no
    # live segment (never indexed, unreadable, binary, or too large).
    var file_segment: List[Int32]
    # Open-addressed path -> ``file id + 1`` (0 means empty), sized to a
    # power of two so the probe is a mask rather than a modulo. Exists
    # only so ``_file_id`` is not a linear scan; see ``_hash_bytes``.
    var _path_slots: List[Int32]
    var segments: List[_Segment]
    var dead_bytes: Int

    # --- build / revalidation progress ---
    # Files still to index for the initial build. Popped from the back.
    var pending: List[Int32]
    var built: Bool
    # Files still to re-stat for the current revalidation sweep.
    var recheck: List[Int32]

    def __init__(out self):
        self.root = String("")
        self.blob = List[UInt8]()
        self.blob.append(0)
        self.entry_offset = List[Int32]()
        self.entry_line = List[Int32]()
        self.entry_col = List[Int32]()
        self.entry_is_definition = List[Bool]()
        self.files = List[String]()
        self.file_size = List[Int64]()
        self.file_mtime_sec = List[Int64]()
        self.file_mtime_nsec = List[Int64]()
        self.file_mention_priority = List[Int32]()
        self.file_definition_priority = List[Int32]()
        self.file_segment = List[Int32]()
        self._path_slots = List[Int32]()
        self.segments = List[_Segment]()
        self.dead_bytes = 0
        self.pending = List[Int32]()
        self.built = False
        self.recheck = List[Int32]()

    # --- lifecycle --------------------------------------------------------

    def reset(mut self, var root: String):
        """Drop everything and re-root. Called on project open/switch."""
        self = Self()
        self.root = root^

    def is_ready(self) -> Bool:
        """True once the initial build has finished and no revalidation
        sweep is outstanding.

        ``find_symbol`` gates its fast path on this: while it is False
        the picker falls back to spawning ``rg``, so a cold or
        mid-sweep index is slow rather than incomplete."""
        return self.built and len(self.pending) == 0 \
            and len(self.recheck) == 0

    def entry_count(self) -> Int:
        """Live entries. Retired segments' entries are excluded, so this
        is what a query can actually return."""
        var n = 0
        for ref segment in self.segments:
            if segment.live:
                n += Int(segment.entry_end) \
                    - Int(segment.entry_start)
        return n

    def blob_bytes(self) -> Int:
        """Bytes the per-keystroke SIMD pass has to sweep, dead segments
        included. The figure to watch if queries ever feel slow."""
        return len(self.blob)

    # --- file roster ------------------------------------------------------

    def _file_id(self, path: String) -> Int:
        """File id for ``path``, or -1. O(1) via ``_path_slots``."""
        if len(self._path_slots) == 0:
            return -1
        var mask = len(self._path_slots) - 1
        var path_slot_index = Int(_hash_bytes(path.as_bytes())) & mask
        while True:
            var v = Int(self._path_slots[path_slot_index])
            if v == 0:
                return -1
            if self.files[v - 1] == path:
                return v - 1
            path_slot_index = (path_slot_index + 1) & mask

    def _register_path(mut self, fid: Int):
        """Insert ``fid``'s path into the lookup table, growing first if
        the table is getting full."""
        if (len(self.files) + 1) * 10 > len(self._path_slots) * 7:
            self._rehash_paths(_slot_capacity_for(len(self.files) + 1))
        var mask = len(self._path_slots) - 1
        var path_slot_index = Int(_hash_bytes(self.files[fid].as_bytes())) & mask
        while Int(self._path_slots[path_slot_index]) != 0:
            path_slot_index = (path_slot_index + 1) & mask
        self._path_slots[path_slot_index] = Int32(fid + 1)

    def _rehash_paths(mut self, cap: Int):
        var slots = List[Int32](capacity=cap)
        for _ in range(cap):
            slots.append(Int32(0))
        var mask = cap - 1
        for fid in range(len(self.files)):
            var slot_index = Int(_hash_bytes(self.files[fid].as_bytes())) & mask
            while Int(slots[slot_index]) != 0:
                slot_index = (slot_index + 1) & mask
            slots[slot_index] = Int32(fid + 1)
        self._path_slots = slots^

    def set_file_list(mut self, paths: List[String]):
        """Install the project's file roster and queue everything for
        indexing.

        Files already present keep their segments (so a re-listing after
        a ``git ls-files`` refresh doesn't throw away work); files that
        disappeared have their segments retired; new files are queued.
        """
        var keep = List[Bool](capacity=len(self.files))
        for _ in range(len(self.files)):
            keep.append(False)
        var queued = List[Int32]()
        for ref path in paths:
            var existing = self._file_id(path)
            if existing >= 0:
                keep[existing] = True
                if self.file_segment[existing] < 0:
                    queued.append(Int32(existing))
                continue
            var fid = self._add_file(path)
            keep.append(True)
            queued.append(Int32(fid))
        # Retire whatever vanished from the roster.
        for kept_item_index in range(len(keep)):
            if not keep[kept_item_index]:
                self._retire_segment(kept_item_index)
                self.file_mtime_sec[kept_item_index] = Int64(-1)
                self.file_mtime_nsec[kept_item_index] = Int64(-1)
        # Room for the build up front. A 12k-file project measured about
        # 100 names and 830 blob bytes a file; lists that double their way
        # there leave as much again behind in outgrown blocks, and
        # capacity never written to costs nothing.
        var expect = min(len(queued), _RESERVE_MAX_FILES)
        if expect > 0:
            var expected_entries = len(self.entry_offset) + expect * 128
            self.entry_offset.reserve(expected_entries)
            self.entry_line.reserve(expected_entries)
            self.entry_col.reserve(expected_entries)
            self.entry_is_definition.reserve(expected_entries)
            self.blob.reserve(len(self.blob) + expect * 1024)
        self.pending = queued^
        self.built = len(self.pending) == 0

    def build_step(mut self, budget_bytes: Int) -> Bool:
        """Index queued files until ``budget_bytes`` of file content has
        been read, then return. True while work remains.

        Called from the host's per-frame hook so a first open of a large
        project fills in over a few frames instead of stalling one.
        """
        var spent = 0
        while len(self.pending) > 0 and spent < budget_bytes:
            var fid = Int(self.pending.pop())
            spent += self._index_file(fid)
        if len(self.pending) == 0:
            self.built = True
            return False
        return True

    # --- staleness --------------------------------------------------------

    def begin_revalidation(mut self):
        """Queue every known file for a ``stat`` comparison. Cheap to
        call — the work happens in ``revalidate_step``."""
        var all = List[Int32](capacity=len(self.files))
        for file_index in range(len(self.files)):
            all.append(Int32(file_index))
        self.recheck = all^

    def revalidate_step(mut self, budget_files: Int) -> Bool:
        """``stat`` up to ``budget_files`` queued files and re-index the
        ones whose stamp moved. True while work remains.

        The comparison is ``(size, mtime_sec, mtime_nsec)``. Seconds
        alone would miss a same-second same-size rewrite, which is
        exactly the shape ``git checkout`` and code generators produce.
        """
        var n = 0
        while len(self.recheck) > 0 and n < budget_files:
            var fid = Int(self.recheck.pop())
            n += 1
            var info = stat_file(self.files[fid])
            if not info.ok:
                # Gone or unreadable: retire it but leave it on the
                # roster, so a file that comes back is picked up by the
                # next ``set_file_list``.
                self._retire_segment(fid)
                self.file_mtime_sec[fid] = Int64(-1)
                self.file_mtime_nsec[fid] = Int64(-1)
                continue
            if self.file_segment[fid] >= 0 \
                    and info.size == self.file_size[fid] \
                    and info.mtime_sec == self.file_mtime_sec[fid] \
                    and info.mtime_nsec == self.file_mtime_nsec[fid]:
                continue
            _ = self._index_file(fid)
        if len(self.recheck) == 0:
            self.compact()
            return False
        return True

    def reindex_file(mut self, path: String) -> Bool:
        """Re-index one file from disk. Call on save and on any known
        out-of-band write. False when ``path`` isn't in the roster."""
        var fid = self._file_id(path)
        if fid < 0:
            return False
        _ = self._index_file(fid)
        return True

    def reindex_from_text(mut self, path: String, text: String) -> Bool:
        """Re-index one file from an in-memory buffer rather than disk.

        This is how unsaved editor content reaches the picker. The
        stamp is set to ``-1`` so the next revalidation sweep re-reads
        from disk unconditionally — a buffer-derived segment must never
        be mistaken for a verified on-disk one.
        """
        var fid = self._file_id(path)
        if fid < 0:
            fid = self._add_file(path)
        self._retire_segment(fid)
        self._add_segment(fid, text.as_bytes())
        self.file_size[fid] = Int64(0)
        self.file_mtime_sec[fid] = Int64(-1)
        self.file_mtime_nsec[fid] = Int64(-1)
        return True

    # --- indexing ---------------------------------------------------------

    def _add_file(mut self, path: String) -> Int:
        """Register a path on the roster with no segment yet; returns
        its file id. The seed priorities are computed here, once, so
        the query path never touches the path string."""
        self.files.append(path)
        self.file_size.append(Int64(0))
        self.file_mtime_sec.append(Int64(-1))
        self.file_mtime_nsec.append(Int64(-1))
        self.file_mention_priority.append(Int32(seed_priority(path, False)))
        self.file_definition_priority.append(Int32(seed_priority(path, True)))
        self.file_segment.append(Int32(-1))
        var fid = len(self.files) - 1
        self._register_path(fid)
        return fid

    def _index_file(mut self, fid: Int) -> Int:
        """Read and tokenize one file, replacing its segment. Returns
        the bytes read, for the caller's budget accounting."""
        var info = stat_file(self.files[fid])
        self._retire_segment(fid)
        if not info.is_file() \
                or Int(info.size) > _MAX_FILE_BYTES:
            self.file_mtime_sec[fid] = Int64(-1)
            self.file_mtime_nsec[fid] = Int64(-1)
            return 0
        var text: String
        try:
            text = read_file(self.files[fid])
        except:
            self.file_mtime_sec[fid] = Int64(-1)
            self.file_mtime_nsec[fid] = Int64(-1)
            return 0
        var bytes = text.as_bytes()
        # Record the stamp we actually indexed, not a fresh stat: if the
        # file is rewritten between the stat and the read we want the
        # next sweep to see a mismatch and try again.
        self.file_size[fid] = info.size
        self.file_mtime_sec[fid] = info.mtime_sec
        self.file_mtime_nsec[fid] = info.mtime_nsec
        if looks_binary(bytes, _BINARY_SNIFF_BYTES):
            return len(bytes)
        self._add_segment(fid, bytes)
        return len(bytes)

    def _retire_segment(mut self, fid: Int):
        """Mark this file's segment dead. Its bytes stay in ``blob``
        (offsets of every other segment must not move) and are reclaimed
        by ``compact``."""
        var sid = Int(self.file_segment[fid])
        if sid < 0:
            return
        if self.segments[sid].live:
            self.segments[sid].live = False
            self.dead_bytes += Int(self.segments[sid].blob_end) \
                - Int(self.segments[sid].blob_start)
        self.file_segment[fid] = Int32(-1)

    def _add_segment(mut self, fid: Int, bytes: Span[UInt8, _]):
        """Tokenize ``bytes`` and append its unique identifiers as a fresh
        segment owned by ``fid``."""
        var seg_id = len(self.segments)
        var blob_start = len(self.blob)
        var entry_start = len(self.entry_offset)
        # Within-file dedupe table, discarded when the segment closes.
        # Holds ``entry ordinal + 1``. Sized from the byte count because
        # no distinct-identifier estimate is available up front, and one
        # identifier per four bytes is a safe over-estimate for source.
        var slot_cap = _slot_capacity_for(len(bytes) // 4 + 1)
        var slots = List[Int32](capacity=slot_cap)
        for _ in range(slot_cap):
            slots.append(Int32(0))
        var mask = slot_cap - 1
        var line = 1
        var line_start = 0
        # End of the current line, found lazily the first time a token
        # on it needs the definition check and reused for the rest of
        # the line — a per-token scan would be quadratic on a one-line
        # minified file.
        var line_end = -1
        var offset = 0
        var length = len(bytes)
        while offset < length:
            var c = bytes[offset]
            if c == 0x0A:
                line += 1
                offset += 1
                line_start = offset
                line_end = -1
                continue
            if not is_ascii_ident_byte(c):
                offset += 1
                continue
            var start = offset
            while offset < length and is_ascii_ident_byte(bytes[offset]):
                offset += 1
            var span = bytes[start:offset]
            if len(span) < SYMBOL_MIN_LEN or len(span) > SYMBOL_MAX_LEN:
                continue
            # A token that opens with a digit is a number or a hex
            # literal, not a symbol. Dropping them cut this corpus's
            # entry count by 15% and removes the noise a numeric query
            # used to surface.
            if _starts_with_digit(span):
                continue
            # Only computed when it can matter: the previous byte on
            # the line is whitespace (``class Name``) or the token opens
            # the line (``Name = …``). Every other token — the common
            # case, ``a.b``, ``f(x)``, ``x, y`` — skips the scan-back.
            var is_def = False
            if start == line_start \
                    or bytes[start - 1] == 0x20 or bytes[start - 1] == 0x09:
                if line_end < 0:
                    line_end = offset
                    while line_end < length and bytes[line_end] != 0x0A:
                        line_end += 1
                is_def = is_definition_site(
                    bytes[line_start:line_end], start - line_start,
                    offset - line_start,
                )
            var h = Int(_hash_bytes(span)) & mask
            var dup = False
            while Int(slots[h]) != 0:
                var e = Int(slots[h]) - 1
                if self._entry_length(e) == len(span) \
                        and self._entry_equals(e, span):
                    dup = True
                    # The first mention was recorded; a definition
                    # further down the file is the better seed. Only
                    # the first definition upgrades — ``Name = …`` on
                    # line 3 is not improved by another on line 300.
                    if is_def and not self.entry_is_definition[e]:
                        self.entry_line[e] = Int32(line)
                        self.entry_col[e] = Int32(start - line_start + 1)
                        self.entry_is_definition[e] = True
                    break
                h = (h + 1) & mask
            if dup:
                continue
            slots[h] = Int32(len(self.entry_offset) + 1)
            self.entry_offset.append(Int32(len(self.blob)))
            self.entry_line.append(Int32(line))
            self.entry_col.append(Int32(start - line_start + 1))
            self.entry_is_definition.append(is_def)
            for ref byte in span:
                self.blob.append(byte)
            self.blob.append(0)
        self.segments.append(_Segment(
            Int32(fid), Int32(blob_start), Int32(len(self.blob)),
            Int32(entry_start), Int32(len(self.entry_offset)), True,
        ))
        self.file_segment[fid] = Int32(seg_id)

    def _entry_length(self, e: Int) -> Int:
        """Bytes in entry ``e``'s name: up to the NUL before the next
        entry's (or the end of the blob)."""
        var end = len(self.blob)
        if e + 1 < len(self.entry_offset):
            end = Int(self.entry_offset[e + 1])
        return end - Int(self.entry_offset[e]) - 1

    def _entry_segment(self, e: Int) -> Int:
        """The segment owning entry ``e``. Segments are in entry order,
        each a consecutive run, so this is a binary search."""
        var lo = 0
        var hi = len(self.segments) - 1
        while lo < hi:
            var mid = (lo + hi + 1) // 2
            if Int(self.segments[mid].entry_start) <= e:
                lo = mid
            else:
                hi = mid - 1
        return lo

    def _entry_equals(self, e: Int, name: Span[UInt8, _]) -> Bool:
        """Byte-compare entry ``e``'s name against ``name``. The caller
        checks lengths first — that is the cheap discriminator."""
        var off = Int(self.entry_offset[e])
        for offset in range(len(name)):
            if self.blob[off + offset] != name[offset]:
                return False
        return True

    def compact(mut self):
        """Rewrite ``blob`` without dead segments, once they are more
        than ``_COMPACT_DEAD_PERCENT`` percent of it.

        Every offset in ``entry_offset`` and ``segments`` is rebuilt, so this
        must not run while a query is mid-scan — it is called from the
        end of a revalidation sweep, never from ``search``.
        """
        if len(self.blob) <= 1:
            return
        if self.dead_bytes * 100 < len(self.blob) * _COMPACT_DEAD_PERCENT:
            return
        var new_blob = List[UInt8](capacity=len(self.blob) - self.dead_bytes)
        new_blob.append(0)
        # Sized to the live entries: grown by doubling while the old lists
        # are still alive, the rebuild peaked at several times the index.
        var live = self.entry_count()
        var new_off = List[Int32](capacity=live)
        var new_line = List[Int32](capacity=live)
        var new_col = List[Int32](capacity=live)
        var new_def = List[Bool](capacity=live)
        var new_segments = List[_Segment]()
        for segment_index in range(len(self.segments)):
            if not self.segments[segment_index].live:
                continue
            var seg = self.segments[segment_index]
            var new_sid = len(new_segments)
            var blob_start = len(new_blob)
            var entry_start = len(new_off)
            for e in range(Int(seg.entry_start), Int(seg.entry_end)):
                var off = Int(self.entry_offset[e])
                var length = self._entry_length(e)
                new_off.append(Int32(len(new_blob)))
                new_line.append(self.entry_line[e])
                new_col.append(self.entry_col[e])
                new_def.append(self.entry_is_definition[e])
                for offset in range(off, off + length):
                    new_blob.append(self.blob[offset])
                new_blob.append(0)
            new_segments.append(_Segment(
                seg.file_id, Int32(blob_start), Int32(len(new_blob)),
                Int32(entry_start), Int32(len(new_off)), True,
            ))
            self.file_segment[Int(seg.file_id)] = Int32(new_sid)
        self.blob = new_blob^
        self.entry_offset = new_off^
        self.entry_line = new_line^
        self.entry_col = new_col^
        self.entry_is_definition = new_def^
        self.segments = new_segments^
        self.dead_bytes = 0

    # --- query ------------------------------------------------------------

    def _entry_at(self, off: Int) -> Int:
        """Entry ordinal whose name contains blob offset ``off``.

        ``entry_offset`` is ascending because segments only append, so this
        is a binary search. Off the hot path — it runs once per hit, not
        once per byte."""
        var lo = 0
        var hi = len(self.entry_offset)
        while lo + 1 < hi:
            var mid = (lo + hi) // 2
            if Int(self.entry_offset[mid]) <= off:
                lo = mid
            else:
                hi = mid
        return lo

    def search(self, needle: String, cap: Int) -> List[SymbolHit]:
        """Every indexed identifier containing ``needle``, deduped by
        name, up to ``cap`` distinct names.

        One SIMD pass over ``blob``. After each hit we resume past the
        entry we landed in: a name can only be reported once, so this
        both avoids re-reporting and skips the rest of a long name.

        Which file's occurrence a name is reported *at* is decided by
        ``seed_priority``: a definition in source beats a definition in
        a test beats a bare mention beats anything in prose, with the
        shallower path winning ties. Blob order — which is roster
        order, then whatever the revalidation sweep re-indexed — is
        deliberately not a factor; it once sent ``Column`` to the
        changelog. The sweep stops once ``cap`` names are collected,
        so on an over-broad query a name's seed may still be improvable
        by a segment the sweep never reached; narrowing the query fixes
        that, and the LSP overrides the seed whenever it is available.
        """
        var out = List[SymbolHit]()
        var bytes = needle.as_bytes()
        if len(bytes) == 0 or len(self.entry_offset) == 0:
            return out^
        # Dedupe across segments: the blob is deduped only within a file,
        # so a name legitimately appears once per file that mentions it,
        # and the picker wants one row per name. A table rather than a
        # rescan of the emitted names — at ``cap`` = 500 the rescan cost
        # about as much as the blob sweep it was riding on. ``slot_out``
        # is the parallel ``out`` index so a later, better-placed
        # occurrence can replace the row already emitted for its name.
        var slot_cap = _slot_capacity_for(cap)
        var slots = List[Int32](capacity=slot_cap)
        var slot_out = List[Int32](capacity=slot_cap)
        for _ in range(slot_cap):
            slots.append(Int32(0))
            slot_out.append(Int32(0))
        var out_priority = List[Int32]()
        var mask = slot_cap - 1
        var pos = 0
        while len(out) < cap:
            var at = find_exact(Span(self.blob), bytes, pos)
            if at < 0:
                break
            var e = self._entry_at(at)
            var off = Int(self.entry_offset[e])
            var length = self._entry_length(e)
            # Resume past this entry's terminating NUL whether or not we
            # keep it, so progress is guaranteed.
            pos = off + length + 1
            # A needle of identifier bytes cannot straddle the NUL
            # separator, so this is defensive rather than load-bearing —
            # but a hit *can* land in a retired segment, and those are
            # not results.
            if at < off or at + len(bytes) > off + length:
                continue
            var seg = self._entry_segment(e)
            if not self.segments[seg].live:
                continue
            var name_span = Span(self.blob)[off:off + length]
            var fid = Int(self.segments[seg].file_id)
            var priority = self.file_definition_priority[fid] if self.entry_is_definition[e] \
                else self.file_mention_priority[fid]
            var h = Int(_hash_bytes(name_span)) & mask
            var dup = False
            while Int(slots[h]) != 0:
                var previous = Int(slots[h]) - 1
                if self._entry_length(previous) == length \
                        and self._entry_equals(previous, name_span):
                    dup = True
                    var k = Int(slot_out[h])
                    if priority < out_priority[k]:
                        slots[h] = Int32(e + 1)
                        out_priority[k] = priority
                        out[k] = SymbolHit(
                            out[k].name, self.files[fid],
                            Int(self.entry_line[e]), Int(self.entry_col[e]),
                        )
                    break
                h = (h + 1) & mask
            if dup:
                continue
            slots[h] = Int32(e + 1)
            slot_out[h] = Int32(len(out))
            out_priority.append(priority)
            out.append(SymbolHit(
                String(StringSpan(unsafe_from_utf8=name_span)),
                self.files[fid],
                Int(self.entry_line[e]),
                Int(self.entry_col[e]),
            ))
        return out^

    def definition_sites(self, name: String) -> List[SymbolHit]:
        """Every live file's definition-shaped occurrence of exactly
        ``name``, best ``seed_priority`` first.

        ``search`` reports one row per name at its best-ranked site,
        which is the wrong one when the user typed a qualifier
        (``Filter.related`` seeding at ``Column.related``). This is the
        list the host narrows by enclosing class instead. At most one
        site per file — segments are deduped by name."""
        var out = List[SymbolHit]()
        var priorities = List[Int32]()
        var bytes = name.as_bytes()
        if len(bytes) == 0:
            return out^
        var pos = 0
        while True:
            var at = find_exact(Span(self.blob), bytes, pos)
            if at < 0:
                break
            var e = self._entry_at(at)
            var off = Int(self.entry_offset[e])
            var length = self._entry_length(e)
            pos = off + length + 1
            if at != off or length != len(bytes) or not self.entry_is_definition[e]:
                continue
            var seg = self._entry_segment(e)
            if not self.segments[seg].live:
                continue
            var fid = Int(self.segments[seg].file_id)
            var priority = self.file_definition_priority[fid]
            var hit = SymbolHit(
                name, self.files[fid],
                Int(self.entry_line[e]), Int(self.entry_col[e]),
            )
            # Insertion sort: a name is defined in a handful of files.
            var rank = len(out)
            out.append(hit)
            priorities.append(priority)
            while rank > 0 and priorities[rank - 1] > priority:
                out[rank] = out[rank - 1]
                priorities[rank] = priorities[rank - 1]
                rank -= 1
            out[rank] = hit
            priorities[rank] = priority
        return out^

    # --- submit-time verification ----------------------------------------

    def verify_occurrence(
        self, name: String, path: String, line: Int, column: Int,
    ) -> Optional[Tuple[Int, Int]]:
        """``verify_occurrence_in`` against ``path``'s on-disk contents.

        Only correct for a file whose segment came from disk. A file
        open and modified in an editor was indexed from the *buffer*
        (see ``reindex_from_text``), so checking it against disk would
        report a spurious miss — hosts with a live buffer must pass it
        to ``verify_occurrence_in`` instead."""
        var text: String
        try:
            text = read_file(path)
        except:
            return Optional[Tuple[Int, Int]]()
        return self.verify_occurrence_in(name, text, line, column)

    def verify_occurrence_in(
        self, name: String, text: String, line: Int, column: Int,
    ) -> Optional[Tuple[Int, Int]]:
        """Confirm ``name`` really sits at ``(line, column)`` in ``text``,
        relocating it within the same text if it moved.

        Returns the verified ``(line, column)``, or ``None`` when the
        name is not there at all — the host's cue to distrust the seed
        rather than navigate to it.

        This is the backstop that makes an out-of-date index harmless:
        the worst a stale entry can cost is one text scan on submit.
        """
        var text_bytes = text.as_bytes()
        var name_bytes = name.as_bytes()
        if len(name_bytes) == 0:
            return Optional[Tuple[Int, Int]]()
        # ``scan`` only ever moves forward, so counting newlines this
        # way is O(len(text_bytes)) across every hit rather than per hit.
        var from_ = 0
        var scan = 0
        var current_line = 1
        var line_start = 0
        var best_line = -1
        var best_col = -1
        while True:
            var at = find_exact(text_bytes, name_bytes, from_)
            if at < 0:
                break
            from_ = at + 1
            while scan < at:
                if text_bytes[scan] == 0x0A:
                    current_line += 1
                    line_start = scan + 1
                scan += 1
            # Whole-identifier only: the picker's entries are whole
            # identifiers, so a hit inside a longer name is a different
            # symbol and must not satisfy the check.
            if at > 0 and is_ascii_ident_byte(text_bytes[at - 1]):
                continue
            var after = at + len(name_bytes)
            if after < len(text_bytes) and is_ascii_ident_byte(text_bytes[after]):
                continue
            var col = at - line_start + 1
            if current_line == line and col == column:
                return Optional[Tuple[Int, Int]]((line, column))
            if best_line < 0:
                best_line = current_line
                best_col = col
        if best_line >= 0:
            return Optional[Tuple[Int, Int]]((best_line, best_col))
        return Optional[Tuple[Int, Int]]()
