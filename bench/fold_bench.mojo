"""Micro-benchmark for turbokod's case-insensitive search paths.

Three questions:

1. How fast is the ASCII case-fold itself, branchy vs branchless vs
   explicit SIMD -- and does the "stop early at the first non-ASCII
   byte" break actually cost us (the blog post's central claim)?
2. For a whole-file search, how does the old "split into lines, run
   libonig ``(?i)`` per line" compare with "fold the blob once, then a
   plain SIMD byte search over the blob"?
3. For the pickers (quick_open / find_symbol / type_ahead), how does
   folding both sides inside the innermost compare loop compare with
   pre-folding the candidate list once?
"""

from std.collections.list import List

from turbokod.file_io import read_file
from turbokod.onig import OnigRegex, onig_global_init
from turbokod.posix import monotonic_ms
from turbokod.quick_open import (
    _split_query_to_parts as split_query_to_parts_pub, quick_open_match,
)
from turbokod.search_options import LineSearcher, SearchOptions
from turbokod.string_utils import split_lines


comptime _W = 32


# ---------------------------------------------------------------- folds


def fold_branchy_into(bytes: Span[UInt8, _], mut out: List[UInt8]):
    """The idiom case_fold.mojo replaced in quick_open / type_ahead /
    find_symbol / editorconfig: per-byte compare-and-branch."""
    for ref byte in bytes:
        var c = Int(byte)
        if 0x41 <= c and c <= 0x5A:
            c += 0x20
        out.append(UInt8(c))


def fold_branchy_stop_early(bytes: Span[UInt8, _], mut out: List[UInt8]) -> Int:
    """Branchy *and* bails at the first non-ASCII byte -- the shape the
    blog post measured at 3.1 GiB/s. Returns where it stopped."""
    for offset in range(len(bytes)):
        if bytes[offset] >= 0x80:
            return offset
        var c = Int(bytes[offset])
        if 0x41 <= c and c <= 0x5A:
            c += 0x20
        out.append(UInt8(c))
    return len(bytes)


def fold_branchless_into(bytes: Span[UInt8, _], mut out: List[UInt8]) -> UInt8:
    """Scalar branchless: OR every byte into an accumulator, set bit 5
    unconditionally from a wrapping range test. Returns the high-bit
    accumulator (``& 0x80 != 0`` -> the input had non-ASCII)."""
    var length = len(bytes)
    out.resize(length, 0)
    var src = bytes.unsafe_ptr()
    var dst = out.unsafe_ptr()
    var acc = UInt8(0)
    for offset in range(length):
        var c = src.unsafe_offset(offset)[]
        acc |= c
        var is_upper = UInt8((c - UInt8(0x41)) < UInt8(26))
        dst.unsafe_offset(offset)[] = c | (is_upper << 5)
    return acc


def fold_simd_into(bytes: Span[UInt8, _], mut out: List[UInt8]) -> UInt8:
    """Explicit SIMD, 32 bytes per iteration, same branchless formula."""
    var length = len(bytes)
    out.resize(length, 0)
    var src = bytes.unsafe_ptr()
    var dst = out.unsafe_ptr()
    var acc_v = SIMD[DType.uint8, _W](0)
    var offset = 0
    while offset + _W <= length:
        var v = src.unsafe_offset(offset).unsafe_load[width=_W]()
        acc_v |= v
        var is_upper = (v - SIMD[DType.uint8, _W](0x41)).lt(
            SIMD[DType.uint8, _W](26)
        )
        dst.unsafe_offset(offset).unsafe_store(v | (is_upper.cast[DType.uint8]() << 5))
        offset += _W
    var acc = acc_v.reduce_or()
    while offset < length:
        var c = src.unsafe_offset(offset)[]
        acc |= c
        var is_upper = UInt8((c - UInt8(0x41)) < UInt8(26))
        dst.unsafe_offset(offset)[] = c | (is_upper << 5)
        offset += 1
    return acc


# ------------------------------------------------------------- searches


def find_bytes(haystack: Span[UInt8, _], needle: Span[UInt8, _], start: Int) -> Int:
    """The nested-loop shape the plain find paths had before
    case_fold.mojo: inner ``break`` on the first mismatching byte."""
    var length = len(needle)
    var h = len(haystack)
    if length == 0:
        return start
    if length > h:
        return -1
    for offset in range(start, h - length + 1):
        var hit = True
        for byte_offset in range(length):
            if haystack[offset + byte_offset] != needle[byte_offset]:
                hit = False
                break
        if hit:
            return offset
    return -1


def find_ci_branchy(haystack: Span[UInt8, _], needle: Span[UInt8, _], start: Int) -> Int:
    """The shape case_fold.mojo replaced: fold both sides *inside*
    the innermost loop."""
    var length = len(needle)
    var h = len(haystack)
    if length == 0:
        return start
    if length > h:
        return -1
    for offset in range(start, h - length + 1):
        var hit = True
        for byte_offset in range(length):
            var a = Int(haystack[offset + byte_offset])
            var c = Int(needle[byte_offset])
            if 0x41 <= a and a <= 0x5A: a += 0x20
            if 0x41 <= c and c <= 0x5A: c += 0x20
            if a != c:
                hit = False
                break
        if hit:
            return offset
    return -1


def find_simd(haystack: Span[UInt8, _], needle: Span[UInt8, _], start: Int) -> Int:
    """First+last byte SIMD prefilter, then verify. Haystack and needle
    are both already folded, so this is a plain byte search."""
    var length = len(needle)
    var h = len(haystack)
    if length == 0:
        return start
    if length > h:
        return -1
    var p = haystack.unsafe_ptr()
    var first = SIMD[DType.uint8, _W](needle[0])
    var last = SIMD[DType.uint8, _W](needle[length - 1])
    var last_i = h - length
    var offset = start
    while offset + _W <= last_i + 1:
        var v0 = p.unsafe_offset(offset).unsafe_load[width=_W]()
        var v1 = p.unsafe_offset(offset + length - 1).unsafe_load[width=_W]()
        var m = v0.eq(first) & v1.eq(last)
        if m.reduce_or():
            for lane in range(_W):
                if m[lane]:
                    var at = offset + lane
                    var ok = True
                    for byte_offset in range(1, length - 1):
                        if p.unsafe_offset(at + byte_offset)[] != needle[byte_offset]:
                            ok = False
                            break
                    if ok:
                        return at
        offset += _W
    while offset <= last_i:
        if p.unsafe_offset(offset)[] == needle[0]:
            var ok = True
            for byte_offset in range(1, length):
                if p.unsafe_offset(offset + byte_offset)[] != needle[byte_offset]:
                    ok = False
                    break
            if ok:
                return offset
        offset += 1
    return -1


def count_newlines(bytes: Span[UInt8, _], end: Int) -> Int:
    """Line number of a byte offset: SIMD popcount of ``\\n``."""
    var p = bytes.unsafe_ptr()
    var acc = SIMD[DType.uint8, _W](0)
    var offset = 0
    var total = 0
    var chunks = 0
    while offset + _W <= end:
        var v = p.unsafe_offset(offset).unsafe_load[width=_W]()
        acc += v.eq(SIMD[DType.uint8, _W](0x0A)).cast[DType.uint8]() & 1
        offset += _W
        chunks += 1
        # Drain before the u8 lanes could overflow at 255 hits.
        if chunks % 255 == 0:
            total += Int(acc.reduce_add())
            acc = SIMD[DType.uint8, _W](0)
    total += Int(acc.reduce_add())
    while offset < end:
        if p.unsafe_offset(offset)[] == 0x0A:
            total += 1
        offset += 1
    return total


# ----------------------------------------------------------------- main


def _rate(bytes_done: Int, ms: Int) -> String:
    if ms <= 0:
        return String("  (unmeasurable)")
    var megabytes_per_second = (Float64(bytes_done) / 1048576.0) / (Float64(ms) / 1000.0)
    var s = String(Int(megabytes_per_second)) + String(" MiB/s")
    while len(s.as_bytes()) < 14:
        var joined = String(" ") + s
        s = joined^
    return s


def _ms(ms: Int) -> String:
    var s = String(ms) + String(" ms")
    while len(s.as_bytes()) < 8:
        var joined = String(" ") + s
        s = joined^
    return s


def main() raises:
    onig_global_init()

    # Corpus: a slice of the Mojo package concatenated, as one blob and
    # as its lines. A few files carry non-ASCII (em dashes in comments).
    var names = List[String]()
    names.append(String("desktop.mojo"))
    names.append(String("editor.mojo"))
    names.append(String("project.mojo"))
    names.append(String("find_symbol.mojo"))
    names.append(String("quick_open.mojo"))
    names.append(String("highlight.mojo"))
    names.append(String("tm_tokenizer.mojo"))
    names.append(String("terminal.mojo"))
    names.append(String("native_api.mojo"))
    names.append(String("vt.mojo"))
    var blob = String("")
    for ref name in names:
        blob += read_file(String("src/turbokod/") + name)
    var byte_count = len(blob.as_bytes())
    var lines = split_lines(blob)
    print("corpus:", byte_count, "bytes,", len(lines), "lines")

    var blob_bytes = blob.as_bytes()
    var first_non_ascii = -1
    for offset in range(byte_count):
        if blob_bytes[offset] >= 0x80:
            first_non_ascii = offset
            break
    print("first non-ASCII byte at:", first_non_ascii)
    print("")

    var needle = String("SelectionHistory")
    var needle_lower = String("selectionhistory")
    var needle_lower_bytes = needle_lower.as_bytes()

    # --- 1. raw fold throughput ---------------------------------------
    print("--- 1. case-fold throughput (", byte_count, "bytes x 200 reps) ---")
    var reps = 200
    var scratch = List[UInt8](capacity=byte_count)
    var sink = 0

    var t0 = monotonic_ms()
    for _ in range(reps):
        scratch.clear()
        fold_branchy_into(blob.as_bytes(), scratch)
    var t1 = monotonic_ms()
    sink += len(scratch)
    print("branchy, whole buffer:      ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0))

    t0 = monotonic_ms()
    for _ in range(reps):
        scratch.clear()
        sink += fold_branchy_stop_early(blob.as_bytes(), scratch)
    t1 = monotonic_ms()
    print("branchy + stop-early break: ", _ms(t1 - t0),
          _rate(first_non_ascii * reps, t1 - t0),
          " (bailed at byte", first_non_ascii, "of", byte_count, ")")

    t0 = monotonic_ms()
    for _ in range(reps):
        sink += Int(fold_branchless_into(blob.as_bytes(), scratch))
    t1 = monotonic_ms()
    print("scalar branchless:          ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0))

    t0 = monotonic_ms()
    for _ in range(reps):
        sink += Int(fold_simd_into(blob.as_bytes(), scratch))
    t1 = monotonic_ms()
    print("explicit SIMD (32B lanes):  ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0))
    print("")

    # --- 2. whole-file case-insensitive search ------------------------
    print("--- 2. find every case-insensitive hit in the corpus (x10) ---")
    reps = 10

    # 2a. the old path: split_lines + libonig (?i) per line
    var regex = OnigRegex(String("(?i)") + needle)
    t0 = monotonic_ms()
    var hits = 0
    for _ in range(reps):
        var ls = split_lines(blob)
        for ref line in ls:
            var m = regex.search(line)
            if m and m.value().start >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("today: split + libonig (?i):", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    # 2b. same, but lines pre-split (isolate the regex cost)
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            var m = regex.search(line)
            if m and m.value().start >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("  libonig (?i) alone:       ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    # 2c. per-line branchy ci scan, no allocation
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            if find_ci_branchy(line.as_bytes(), needle.as_bytes(), 0) >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("  per-line branchy ci scan: ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    # 2d. fold the blob once (SIMD), then SIMD byte search over the blob,
    #     deriving line numbers from hit offsets.
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        sink += Int(fold_simd_into(blob.as_bytes(), scratch))
        var pos = 0
        while True:
            var at = find_simd(scratch, needle_lower_bytes, pos)
            if at < 0:
                break
            hits += 1
            sink += count_newlines(scratch, at)
            pos = at + len(needle_lower_bytes)
    t1 = monotonic_ms()
    print("  fold once + SIMD search:  ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    # 2e. same but scalar byte search (no SIMD in the search)
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        sink += Int(fold_simd_into(blob.as_bytes(), scratch))
        var pos = 0
        while True:
            var at = find_bytes(scratch, needle_lower_bytes, pos)
            if at < 0:
                break
            hits += 1
            pos = at + len(needle_lower_bytes)
    t1 = monotonic_ms()
    print("  fold once + scalar search:", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)
    print("")

    # --- 3. picker filtering ------------------------------------------
    print("--- 3. picker: ci substring over a candidate list (x10) ---")
    var cands = List[String]()
    for ref line in lines:
        if len(cands) >= 20000:
            break
        var s = line
        if len(s.as_bytes()) >= 8 and len(s.as_bytes()) <= 90:
            cands.append(s)
    var cand_bytes = 0
    for ref candidate in cands:
        cand_bytes += len(candidate.as_bytes())
    print("candidates:", len(cands), " total bytes:", cand_bytes)
    var q = String("Selection")
    var query_lower = String("selection")
    var keystrokes = 10

    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in cands:
            if find_ci_branchy(candidate.as_bytes(), q.as_bytes(), 0) >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("branchy ci per keystroke:   ", _ms(t1 - t0),
          _rate(cand_bytes * keystrokes, t1 - t0), " hits:",
          hits // keystrokes)

    var folded_cands = List[String]()
    t0 = monotonic_ms()
    for ref candidate in cands:
        var buffer = List[UInt8](capacity=len(candidate.as_bytes()))
        sink += Int(fold_simd_into(candidate.as_bytes(), buffer))
        folded_cands.append(String(StringSpan(unsafe_from_utf8=buffer)))
    t1 = monotonic_ms()
    print("  one-time prefold cost:    ", _ms(t1 - t0))

    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in folded_cands:
            if find_bytes(candidate.as_bytes(), query_lower.as_bytes(), 0) >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("  prefolded + byte search:  ", _ms(t1 - t0),
          _rate(cand_bytes * keystrokes, t1 - t0), " hits:",
          hits // keystrokes)

    # Prefolded, but with the SIMD first+last-byte prefilter per
    # candidate (candidates are short, so lanes are underfilled).
    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in folded_cands:
            if find_simd(candidate.as_bytes(), query_lower.as_bytes(), 0) >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("  prefolded + SIMD per cand:", _ms(t1 - t0),
          _rate(cand_bytes * keystrokes, t1 - t0), " hits:",
          hits // keystrokes)

    # One flat folded blob for the whole candidate list, NUL-separated,
    # swept in a single SIMD pass; hit offset -> candidate index via a
    # prefix-offset table (binary search, off the hot path).
    var flat = List[UInt8](capacity=cand_bytes + len(cands))
    var starts = List[Int](capacity=len(cands) + 1)
    t0 = monotonic_ms()
    for ref candidate in cands:
        starts.append(len(flat))
        var buffer = List[UInt8](capacity=len(candidate.as_bytes()))
        sink += Int(fold_simd_into(candidate.as_bytes(), buffer))
        for ref byte in buffer:
            flat.append(byte)
        flat.append(0)
    starts.append(len(flat))
    t1 = monotonic_ms()
    print("  one-time flat-blob build: ", _ms(t1 - t0))

    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        var pos = 0
        while True:
            var at = find_simd(flat, query_lower.as_bytes(), pos)
            if at < 0:
                break
            hits += 1
            # Which candidate did we land in? binary search `starts`.
            var lo = 0
            var hi = len(starts) - 1
            while lo + 1 < hi:
                var mid = (lo + hi) // 2
                if starts[mid] <= at:
                    lo = mid
                else:
                    hi = mid
            sink += lo
            pos = starts[lo + 1]   # skip the rest of this candidate
    t1 = monotonic_ms()
    print("  flat blob + one SIMD pass:", _ms(t1 - t0),
          _rate(cand_bytes * keystrokes, t1 - t0), " hits:",
          hits // keystrokes)

    # --- 4. the real quick_open_match on a project-sized path list ----
    print("")
    print("--- 4. quick_open filtering, 20k candidates (x10) ---")
    var path_query = String("des/sel")
    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in cands:
            if quick_open_match(candidate, path_query):
                hits += 1
    t1 = monotonic_ms()
    print("per-candidate query split:  ", _ms(t1 - t0),
          " per keystroke:", (t1 - t0) // keystrokes, "ms  hits:",
          hits // keystrokes)

    # Same work with the query split hoisted out of the per-candidate
    # loop (it currently re-splits + re-allocates for every candidate).
    var parts = split_query_to_parts_pub(path_query)
    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in cands:
            var pos = 0
            var ok = True
            for pi in range(len(parts)):
                var found = find_ci_branchy(
                    candidate.as_bytes(), parts[pi].as_bytes(), pos,
                )
                if found < 0:
                    ok = False
                    break
                pos = found + len(parts[pi].as_bytes())
            if ok:
                hits += 1
    t1 = monotonic_ms()
    print("  hoisted (what ships now): ", _ms(t1 - t0),
          " per keystroke:", (t1 - t0) // keystrokes, "ms  hits:",
          hits // keystrokes)

    # ... and hoisted + prefolded candidates + SIMD prefilter.
    var folded_parts = List[String]()
    for pi in range(len(parts)):
        var folded = List[UInt8](capacity=len(parts[pi].as_bytes()))
        sink += Int(fold_simd_into(parts[pi].as_bytes(), folded))
        folded_parts.append(String(StringSpan(unsafe_from_utf8=folded)))
    t0 = monotonic_ms()
    hits = 0
    for _ in range(keystrokes):
        for ref candidate in folded_cands:
            var pos = 0
            var ok = True
            for pi in range(len(folded_parts)):
                var found = find_simd(
                    candidate.as_bytes(),
                    folded_parts[pi].as_bytes(),
                    pos,
                )
                if found < 0:
                    ok = False
                    break
                pos = found + len(folded_parts[pi].as_bytes())
            if ok:
                hits += 1
    t1 = monotonic_ms()
    print("  + prefold + SIMD:         ", _ms(t1 - t0),
          " per keystroke:", (t1 - t0) // keystrokes, "ms  hits:",
          hits // keystrokes)

    # --- 5. regex compile cost, paid per find_next/find_previous keypress -
    print("")
    print("--- 5. OnigRegex compile (build_search_regex per keypress) ---")
    t0 = monotonic_ms()
    for number in range(1000):
        var r = OnigRegex(String("(?i)Selection") + String(number))
        sink += Int(Bool(r.search(String("x"))))
    t1 = monotonic_ms()
    print("1000 compiles:              ", _ms(t1 - t0),
          " per compile (us):", ((t1 - t0) * 1000) // 1000)

    # --- 6. shipped path: LineSearcher vs the libonig walk it replaced -
    print("")
    print("--- 6. shipped: LineSearcher vs old per-line (?i) (x10) ---")
    reps = 10
    var opts = SearchOptions(False, False, False)
    var ls = LineSearcher(needle, opts)
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            if ls.search(line, 0):
                hits += 1
    t1 = monotonic_ms()
    print("LineSearcher (new):         ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    var second_regex = OnigRegex(String("(?i)") + needle)
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            var m = second_regex.search(line)
            if m and m.value().start >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("raw libonig (?i) (old):     ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    # Case-sensitive literal: old path was a scalar nested-loop byte scan.
    var ls_cs = LineSearcher(needle, SearchOptions(True, False, False))
    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            if ls_cs.search(line, 0):
                hits += 1
    t1 = monotonic_ms()
    print("LineSearcher Cc-on (new):   ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    t0 = monotonic_ms()
    hits = 0
    for _ in range(reps):
        for ref line in lines:
            if find_bytes(line.as_bytes(), needle.as_bytes(), 0) >= 0:
                hits += 1
    t1 = monotonic_ms()
    print("scalar byte scan (old):     ", _ms(t1 - t0),
          _rate(byte_count * reps, t1 - t0), " hits:", hits // reps)

    print("")
    print("(sink", sink, ")")
