"""Line-level Myers diff + unified-diff renderer + diff3 merge.

Used by:

* the editor's "Compare selection with clipboard" feature (unified diff)
* the editor's external-change handling: when a file changed on disk
  while the buffer is dirty, we run a 3-way merge (``diff3_regions``)
  against the on-disk text we last saw (``disk_baseline``). A clean
  merge is applied; one with conflicts goes to the interactive
  ``MergeView``.

The algorithm is the classic Myers O((N+M)D) shortest-edit-script with
the forward V-array; trace-back is reconstructed from snapshots of V at
each ``d``, each holding only the diagonals ``[-d, d]``. We don't need
the linear-space refinement: the snapshots are O(D²) memory, and
``_DIFF_MAX_D`` caps D.

Output is GNU-style unified diff with three lines of context, including
``@@ -l,c +l,c @@`` hunk headers and ``--- ``/``+++ `` file labels.
"""

from std.collections.list import List

from .string_utils import (
    leading_indent_bytes, same_text, split_lines, split_lines_no_trailing,
)


@fieldwise_init
struct DiffOp(ImplicitlyCopyable, Movable):
    """One step of a line-level edit script.

    ``kind``: ``OP_EQUAL``, ``OP_DELETE`` (line from a) or ``OP_INSERT``
    (line from b).
    ``a_index`` / ``b_index`` are line indices into the inputs (-1 when not
    applicable, e.g. ``b_index`` for a delete).
    """
    var kind: DiffOpKind
    var a_index: Int
    var b_index: Int


enum DiffOpKind(ImplicitlyCopyable, Equatable, Writable):
    """What a ``DiffOp`` does. Its own type, not an ``Int``: a ``DiffRow``
    kind used to share the values (``OP_DELETE == DIFF_ROW_ADDED``), so
    comparing one against the other compiled and meant the opposite."""

    case equal
    case delete
    case insert


comptime OP_EQUAL = DiffOpKind.equal
comptime OP_DELETE = DiffOpKind.delete
comptime OP_INSERT = DiffOpKind.insert


comptime _DIFF_MAX_D = 2000
"""Beyond this many differences ``diff_lines`` stops looking for the
shortest script and reports the rest as one replaced block. The search
keeps a snapshot per difference (``2d+1`` 32-bit ints at depth ``d``), so
this bounds it to about 16 MB; a precise diff of a file a formatter rewrote is
worth less than a responsive editor (it runs per paint, for the change
gutter). A 3-way merge over such a block comes out a conflict, never a
wrong merge."""


def diff_lines(a: Span[String, _], b: Span[String, _]) -> List[DiffOp]:
    """Myers diff over two line lists. Returns the edit script in
    forward (input-order) form: a sequence of equal / delete / insert
    operations whose application turns ``a`` into ``b``.

    The common prefix and suffix are matched up front, so the search only
    covers what differs, and is cut off at ``_DIFF_MAX_D`` differences.
    """
    var n_all = len(a)
    var m_all = len(b)
    var lo = 0
    while lo < n_all and lo < m_all and same_text(a[lo], b[lo]):
        lo += 1
    var tail = 0
    while tail < n_all - lo and tail < m_all - lo \
            and same_text(a[n_all - 1 - tail], b[m_all - 1 - tail]):
        tail += 1
    var ops = List[DiffOp]()
    for equal_row in range(lo):
        ops.append(DiffOp(OP_EQUAL, equal_row, equal_row))
    var middle = _myers(a, b, lo, n_all - tail, lo, m_all - tail)
    for op in middle:
        ops.append(op)
    for t in range(tail):
        ops.append(DiffOp(OP_EQUAL, n_all - tail + t, m_all - tail + t))
    return ops^


def _myers(
    a: Span[String, _], b: Span[String, _], a_lo: Int, a_hi: Int, b_lo: Int,
    b_hi: Int,
) -> List[DiffOp]:
    """The edit script for ``a[a_lo:a_hi]`` to ``b[b_lo:b_hi]``, with
    indices into ``a`` and ``b``."""
    var n = a_hi - a_lo
    var m = b_hi - b_lo
    var max_d = n + m
    if max_d == 0:
        return List[DiffOp]()
    var offset = max_d
    var size = 2 * max_d + 1
    var v = List[Int](length=size, fill=0)
    # trace[d] is V before depth d was computed, for diagonals [-d, d] only
    # (at index diagonal + d): the rest isn't read back, and copying all of V per
    # depth made a big rewrite take gigabytes. 32-bit, and each sized for
    # what it holds — at the cap that halves 32 MB and leaves no outgrown
    # blocks behind.
    var trace = List[List[Int32]]()
    var found_d = -1
    for d in range(min(max_d, _DIFF_MAX_D) + 1):
        var snap = List[Int32](capacity=2 * d + 1)
        for diagonal in range(-d, d + 1):
            snap.append(Int32(v[diagonal + offset]))
        trace.append(snap^)
        var diagonal = -d
        var done = False
        while diagonal <= d:
            var x: Int
            if diagonal == -d:
                x = v[diagonal + 1 + offset]
            elif diagonal == d:
                x = v[diagonal - 1 + offset] + 1
            else:
                var down = v[diagonal + 1 + offset]
                var right = v[diagonal - 1 + offset] + 1
                if down > right:
                    x = down
                else:
                    x = right
            var y = x - diagonal
            while x < n and y < m and same_text(a[a_lo + x], b[b_lo + y]):
                x += 1
                y += 1
            v[diagonal + offset] = x
            if x >= n and y >= m:
                found_d = d
                done = True
                break
            diagonal += 2
        if done:
            break
    if found_d < 0:
        # too different: one block
        var block = List[DiffOp]()
        for deleted in range(n):
            block.append(DiffOp(OP_DELETE, a_lo + deleted, -1))
        for inserted in range(m):
            block.append(DiffOp(OP_INSERT, -1, b_lo + inserted))
        return block^

    # Trace back. Emit ops in reverse, then reverse the list.
    var ops_rev = List[DiffOp]()
    var x_current = n
    var y_current = m
    var d_current = found_d
    while d_current > 0:
        var k_current = x_current - y_current
        var previous_k: Int
        if k_current == -d_current:
            previous_k = k_current + 1
        elif k_current == d_current:
            previous_k = k_current - 1
        else:
            var down = Int(trace[d_current][k_current + 1 + d_current])
            var right = Int(trace[d_current][k_current - 1 + d_current]) + 1
            if down > right:
                previous_k = k_current + 1
            else:
                previous_k = k_current - 1
        var previous_x = Int(trace[d_current][previous_k + d_current])
        var previous_y = previous_x - previous_k
        # Snake first (in reverse): walk diagonally down-left until either
        # x or y reaches the predecessor's coordinate.
        while x_current > previous_x and y_current > previous_y:
            ops_rev.append(DiffOp(OP_EQUAL, a_lo + x_current - 1, b_lo + y_current - 1))
            x_current -= 1
            y_current -= 1
        # Then the single non-diagonal step from (previous_x, previous_y).
        if x_current > previous_x:
            ops_rev.append(DiffOp(OP_DELETE, a_lo + previous_x, -1))
        elif y_current > previous_y:
            ops_rev.append(DiffOp(OP_INSERT, -1, b_lo + previous_y))
        x_current = previous_x
        y_current = previous_y
        d_current -= 1
    # (No common prefix is left at d=0: ``diff_lines`` matched it already.)

    var ops = List[DiffOp]()
    var op_index = len(ops_rev) - 1
    while op_index >= 0:
        ops.append(ops_rev[op_index])
        op_index -= 1
    return ops^


# --- unified diff *rows* (for an inline review view) ------------------------
# Row kinds for ``build_diff_rows``. The crucial distinction for the review
# editor: a REMOVED row exists only in the *before* file, so it has no
# after-file line number — it must render with a blank line-number gutter.
enum DiffRowKind(ImplicitlyCopyable, Equatable, Writable):
    case context  # unchanged: carries its after-file number
    case added    # new line: carries its after-file number
    case removed  # deleted line: NO after-file number


comptime DIFF_ROW_CONTEXT = DiffRowKind.context
comptime DIFF_ROW_ADDED = DiffRowKind.added
comptime DIFF_ROW_REMOVED = DiffRowKind.removed


@fieldwise_init
struct DiffRow(ImplicitlyCopyable, Movable):
    """One visual row of a unified (inline) diff.

    ``after_row`` is the 0-based line index in the *after* file, or ``-1``
    for a REMOVED row — which is the whole point: removed lines have no
    after-file line number, so an editor rendering this row must leave the
    line-number gutter blank (see ``diff_row_line_label``). ``text`` is the
    content to paint; ``kind`` is one of ``DIFF_ROW_*`` for coloring.
    ``src_row`` is the line's index on its *own* side (after-file for
    context/added, before-file for removed) — used to map the row back to
    that side's syntax tokens.
    """
    var after_row: Int
    var text: String
    var kind: DiffRowKind
    var src_row: Int


def diff_row_line_label(row: DiffRow) -> String:
    """The line-number gutter label for a diff row: the 1-based after-file
    number for context/added rows, and the empty string for removed rows
    (they have no line number)."""
    if row.after_row < 0:
        return String("")
    return String(row.after_row + 1)


@fieldwise_init
struct ChangeRun(ImplicitlyCopyable, Movable):
    """One run of an edit script between two unchanged lines: it replaces
    lines ``[a_lo, a_hi)`` of ``a`` with ``[b_lo, b_hi)`` of ``b`` (either
    side may be empty). Within a run each side's lines are contiguous,
    whatever order the script lists them in; ``b_lo - 1`` is the ``b`` line
    just above it (-1 at the top)."""
    var a_lo: Int
    var a_hi: Int
    var b_lo: Int
    var b_hi: Int


def change_runs(
    ops: List[DiffOp], a_start: Int = 0, b_start: Int = 0,
) -> List[ChangeRun]:
    """The change runs of ``ops`` (``diff_lines`` of inputs whose first
    lines are ``a_start`` / ``b_start`` of the whole: a diff of a middle
    slice reports whole-file lines)."""
    var out = List[ChangeRun]()
    var a = a_start
    var b = b_start
    var op_index = 0
    var length = len(ops)
    while op_index < length:
        if ops[op_index].kind == OP_EQUAL:
            a += 1
            b += 1
            op_index += 1
            continue
        var a0 = a
        var b0 = b
        while op_index < length and ops[op_index].kind != OP_EQUAL:
            if ops[op_index].kind == OP_DELETE:
                a += 1
            else:
                b += 1
            op_index += 1
        out.append(ChangeRun(a0, a, b0, b))
    return out^


def line_range(src: List[String], lo: Int, hi: Int) -> List[String]:
    """``src[lo:hi]`` as a new list."""
    var out = List[String](capacity=max(0, hi - lo))
    _append_range(out, src, lo, hi)
    return out^


def build_diff_rows(before: List[String], after: List[String]) -> List[DiffRow]:
    """Interleave ``before`` / ``after`` into unified-diff rows: unchanged
    lines as context, inserts as added, deletes as removed. Within each
    change run the removed lines are emitted *before* the added ones (the
    conventional old-above-new diff order). Removed rows carry
    ``after_row = -1`` — they have no line number — which is exactly the
    case the review editor must render as a no-line-number row.
    """
    var out = List[DiffRow]()
    var b = 0
    var runs = change_runs(diff_lines(before, after))
    for ref run in runs:
        for after_line_index in range(b, run.b_lo):
            out.append(DiffRow(after_line_index, after[after_line_index], DIFF_ROW_CONTEXT, after_line_index))
        for before_line_index in range(run.a_lo, run.a_hi):
            out.append(DiffRow(-1, before[before_line_index], DIFF_ROW_REMOVED, before_line_index))
        for after_line_index in range(run.b_lo, run.b_hi):
            out.append(DiffRow(after_line_index, after[after_line_index], DIFF_ROW_ADDED, after_line_index))
        b = run.b_hi
    for after_line_index in range(b, len(after)):
        out.append(DiffRow(after_line_index, after[after_line_index], DIFF_ROW_CONTEXT, after_line_index))
    return out^


def _codepoints_with_offsets(text: String) -> Tuple[List[String], List[Int]]:
    """Split ``text`` into single-codepoint strings plus a parallel list of byte
    offsets (length ``len(codepoints) + 1``; the last entry is the total byte count)."""
    var codepoints = List[String]()
    var offs = List[Int]()
    var bytes = text.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        offs.append(offset)
        var byte_offset = offset + 1
        while byte_offset < length and (Int(bytes[byte_offset]) & 0xC0) == 0x80:
            byte_offset += 1
        codepoints.append(String(StringSpan(unsafe_from_utf8=bytes[offset:byte_offset])))
        offset = byte_offset
    offs.append(length)
    return (codepoints^, offs^)


def intraline_ranges(
    old: String, new: String,
    mut old_out: List[Tuple[Int, Int]], mut new_out: List[Tuple[Int, Int]],
):
    """Character-level diff of two lines. Appends the changed *byte* ranges
    (``[lo, hi)``) on the old side to ``old_out`` and on the new side to
    ``new_out`` — the spans an inline diff should emphasize within a modified
    line. Contiguous edits merge into one range."""
    var ao = _codepoints_with_offsets(old)
    ref a_cp = ao[0]
    ref a_off = ao[1]
    var bo = _codepoints_with_offsets(new)
    ref b_cp = bo[0]
    ref b_off = bo[1]
    var ops = diff_lines(a_cp, b_cp)
    for op_index in range(len(ops)):
        match ops[op_index].kind:
            case .delete:
                var k = ops[op_index].a_index
                _push_merged(old_out, a_off[k], a_off[k + 1])
            case .insert:
                var k = ops[op_index].b_index
                _push_merged(new_out, b_off[k], b_off[k + 1])
            case .equal:
                pass


def _push_merged(mut out: List[Tuple[Int, Int]], lo: Int, hi: Int):
    """Append ``[lo, hi)``, extending the last range instead when it ends
    exactly at ``lo``. Same-side edits split by an equal codepoint can't
    touch — the equal one sits between them — so adjacency is exactly
    "contiguous edit"."""
    if len(out) > 0 and out[len(out) - 1][1] == lo:
        out[len(out) - 1] = (out[len(out) - 1][0], hi)
    else:
        out.append((lo, hi))


def _lstrip_ws(text: String) -> String:
    """``text`` with leading spaces / tabs removed. Used by ``_line_similarity``
    so two lines aren't judged alike merely for sharing an indentation level —
    a deep indent would otherwise floor every same-depth pair's score near 0.5
    (8 shared spaces over a ~16-char line), which is enough to mis-pair
    unrelated lines in a restructured block."""
    var bytes = text.as_bytes()
    return String(StringSpan(unsafe_from_utf8=bytes[leading_indent_bytes(text):len(bytes)]))


def _line_similarity(a: String, b: String) -> Float64:
    """Fraction of codepoints two lines share, by LCS length over the longer
    line (1.0 = identical, 0.0 = nothing in common). Used to pair the
    most-alike removed/added lines within a change run. Leading whitespace is
    stripped first so the score reflects shared *content*, not shared indent."""
    var ao = _codepoints_with_offsets(_lstrip_ws(a))
    var bo = _codepoints_with_offsets(_lstrip_ws(b))
    ref a_cp = ao[0]
    ref b_cp = bo[0]
    var denom = len(a_cp) if len(a_cp) > len(b_cp) else len(b_cp)
    if denom == 0:
        return 1.0
    var ops = diff_lines(a_cp, b_cp)
    var common = 0
    for op_index in range(len(ops)):
        if ops[op_index].kind == OP_EQUAL:
            common += 1
    return Float64(common) / Float64(denom)


# Above this rem×add product we skip the O(n²) best-match search and align the
# run on its indent-stripped lines instead (``_pair_by_alignment``).
comptime _EMPHASIS_MATCH_BUDGET: Int = 400

# Don't pair a removed row with an added row below this content similarity
# (leading whitespace already stripped, see ``_line_similarity``): under half
# their content shared means they're more likely two *different* lines than one
# line modified. Pairing them anyway would yank the removed phantom row down to
# sit above an unrelated added line, scattering a restructured block into a
# confusing remove/add zigzag. Below the threshold we leave both unmatched, so
# the block degrades to the clean git-style "all removed, then all added".
comptime _PARTNER_MIN_SIMILARITY: Float64 = 0.5


def diff_row_partner(rows: List[DiffRow]) -> List[Int]:
    """For each row, the index of its matched counterpart within the same
    change run, or ``-1`` if unmatched. Within a run each removed row is
    greedily paired with the *most similar* added row (best match first) so a
    modified line is matched to its new version even when comments or other
    lines were inserted between them. Both ends of a pair point at each other;
    context rows and unmatched add/remove rows are ``-1``. Parallel to
    ``rows``. Drives both the intra-line emphasis pairing and the placement of
    a removed (phantom) row directly above its matched added line."""
    var partner = List[Int]()
    for _ in range(len(rows)):
        partner.append(-1)
    var row_index = 0
    var length = len(rows)
    while row_index < length:
        if rows[row_index].kind == DIFF_ROW_CONTEXT:
            row_index += 1
            continue
        var removed_indexes = List[Int]()
        var added_indexes = List[Int]()
        var current_row_index = row_index
        while current_row_index < length and rows[current_row_index].kind != DIFF_ROW_CONTEXT:
            if rows[current_row_index].kind == DIFF_ROW_REMOVED:
                removed_indexes.append(current_row_index)
            else:
                added_indexes.append(current_row_index)
            current_row_index += 1
        # Default to similarity-based matching so an inserted comment above a
        # modified line doesn't pair the code with the comment. A run too big
        # for the O(n²) search is aligned on its indent-stripped lines first.
        if len(removed_indexes) * len(added_indexes) > _EMPHASIS_MATCH_BUDGET:
            _pair_by_alignment(rows, removed_indexes, added_indexes, partner)
        else:
            _pair_by_similarity(rows, removed_indexes, added_indexes, partner)
        row_index = current_row_index
    return partner^


def _pair_by_alignment(
    rows: List[DiffRow], removed_indexes: List[Int], added_indexes: List[Int],
    mut partner: List[Int],
):
    """Pair a change run too big for ``_pair_by_similarity``: a line diff of
    the two sides with leading whitespace stripped pairs the lines that only
    changed indentation (a block moved in or out a level), and each gap
    between those anchors small enough is paired by similarity. The rest stays
    unmatched — never paired by position, which put every removed line above
    an unrelated added one and zigzagged the whole block."""
    var removed_text = List[String](capacity=len(removed_indexes))
    for ref found_index in removed_indexes:
        removed_text.append(_lstrip_ws(rows[found_index].text))
    var add_text = List[String](capacity=len(added_indexes))
    for ref found_index in added_indexes:
        add_text.append(_lstrip_ws(rows[found_index].text))
    var ops = diff_lines(removed_text, add_text)
    var r0 = 0
    var a0 = 0
    var r = 0
    var a = 0
    for op_index in range(len(ops) + 1):
        var at_end = op_index == len(ops)
        if not at_end and ops[op_index].kind == OP_DELETE:
            r += 1
            continue
        if not at_end and ops[op_index].kind == OP_INSERT:
            a += 1
            continue
        # An anchor (or the end) closes the gap [r0, r) x [a0, a).
        if (r - r0) > 0 and (a - a0) > 0 \
                and (r - r0) * (a - a0) <= _EMPHASIS_MATCH_BUDGET:
            _pair_by_similarity(
                rows, removed_indexes[r0:r], added_indexes[a0:a], partner,
            )
        if at_end:
            break
        partner[removed_indexes[r]] = added_indexes[a]
        partner[added_indexes[a]] = removed_indexes[r]
        r += 1
        a += 1
        r0 = r
        a0 = a


def _pair_by_similarity(
    rows: List[DiffRow], removed_indexes: Span[Int, _], added_indexes: Span[Int, _],
    mut partner: List[Int],
):
    """Greedily pair each removed row in ``removed_indexes`` with the most similar
    added row in ``added_indexes``, best pair first, down to
    ``_PARTNER_MIN_SIMILARITY``."""
    var n_pairs = len(removed_indexes) if len(removed_indexes) < len(added_indexes) else len(added_indexes)
    var used_add = List[Bool]()
    for _ in range(len(added_indexes)):
        used_add.append(False)
    var used_removed = List[Bool]()
    for _ in range(len(removed_indexes)):
        used_removed.append(False)
    # Score every pair once; the greedy picks below only read the
    # table (each score is a character-level diff of two lines).
    var n_add = len(added_indexes)
    var sims = List[Float64](capacity=len(removed_indexes) * n_add)
    for removed_index in range(len(removed_indexes)):
        for ai in range(n_add):
            sims.append(_line_similarity(
                rows[removed_indexes[removed_index]].text, rows[added_indexes[ai]].text
            ))
    for _ in range(n_pairs):
        var best = -1.0
        var best_r = -1
        var best_a = -1
        for removed_index in range(len(removed_indexes)):
            if used_removed[removed_index]:
                continue
            for ai in range(n_add):
                if used_add[ai]:
                    continue
                var sim = sims[removed_index * n_add + ai]
                if sim > best:
                    best = sim
                    best_r = removed_index
                    best_a = ai
        if best_r < 0:
            break
        # The best remaining pair is too dissimilar to be one line
        # modified — and every later pair would be worse, so stop.
        # Leaving them unmatched groups them as removed-then-added.
        if best < _PARTNER_MIN_SIMILARITY:
            break
        used_removed[best_r] = True
        used_add[best_a] = True
        partner[removed_indexes[best_r]] = added_indexes[best_a]
        partner[added_indexes[best_a]] = removed_indexes[best_r]


def diff_row_emphasis(rows: List[DiffRow]) -> List[List[Tuple[Int, Int]]]:
    """For each diff row, the changed byte ranges *within* its text (empty for
    context / pure add / pure delete rows). Each removed row is char-diffed
    against its matched added row (see ``diff_row_partner``), so a modified
    line shows exactly which characters changed — even when comments or other
    lines were inserted between the old and new version. Parallel to ``rows``."""
    return diff_row_emphasis_for(rows, diff_row_partner(rows))


def diff_row_emphasis_for(
    rows: List[DiffRow], partner: List[Int],
) -> List[List[Tuple[Int, Int]]]:
    """``diff_row_emphasis`` for a caller that already has the rows'
    ``diff_row_partner`` (pairing is the expensive half)."""
    var out = List[List[Tuple[Int, Int]]]()
    for _ in range(len(rows)):
        out.append(List[Tuple[Int, Int]]())
    for row_index in range(len(rows)):
        if rows[row_index].kind != DIFF_ROW_REMOVED:
            continue
        var a = partner[row_index]
        if a < 0:
            continue
        var old_ranges = List[Tuple[Int, Int]]()
        var new_ranges = List[Tuple[Int, Int]]()
        intraline_ranges(rows[row_index].text, rows[a].text, old_ranges, new_ranges)
        # If the two lines differ in more than a handful of spans they're most
        # likely unrelated — an intra-line diff that highlights the few
        # characters they happen to share by chance is noise, not signal. Give
        # up and leave the rows as a plain remove/add pair.
        if len(old_ranges) + len(new_ranges) > 4:
            continue
        out[row_index] = old_ranges^
        out[a] = new_ranges^
    return out^


def _hunk_header(a_start: Int, a_count: Int, b_start: Int, b_count: Int) -> String:
    """Render ``@@ -l,c +l,c @@``. When the count is 1, GNU diff omits the
    ``,c`` — match that so output reads like ``diff -u``. Empty ranges are
    rendered with display-line one less than the start (GNU convention)."""
    var a_shown = a_start + 1 if a_count > 0 else a_start
    var b_shown = b_start + 1 if b_count > 0 else b_start
    var a_part = String("-") + String(a_shown)
    if a_count != 1:
        a_part += String(",") + String(a_count)
    var b_part = String("+") + String(b_shown)
    if b_count != 1:
        b_part += String(",") + String(b_count)
    return String("@@ ") + a_part + String(" ") + b_part + String(" @@")


def _diff_input_lines(text: String) -> Tuple[List[String], Bool]:
    """``text``'s lines, as ``diff`` sees them (no empty line after a final
    newline), and whether the last one has no newline."""
    var lines = split_lines(text)
    var last = lines.pop()
    if len(last.as_bytes()) == 0:
        return (lines^, False)
    lines.append(last^)
    return (lines^, True)


def _no_newline_note(lines: List[String], index: Int, open: Bool) -> String:
    if open and index == len(lines) - 1:
        return String("\\ No newline at end of file\n")
    return String("")


def unified_diff(
    a: String,
    b: String,
    a_label: String,
    b_label: String,
    context: Int = 3,
) -> String:
    """Compare two texts and return a unified-diff string. ``context`` is
    the number of unchanged lines shown around each hunk (3 is the GNU
    default).

    When the two texts are identical the result is just the file headers —
    callers that want to detect "no changes" can grep for the absence of
    ``@@`` in the output.
    """
    var a_split = _diff_input_lines(a)
    var b_split = _diff_input_lines(b)
    ref a_lines = a_split[0]
    ref b_lines = b_split[0]
    var a_open = a_split[1]
    var b_open = b_split[1]
    var ops: List[DiffOp]
    if a_open == b_open:
        ops = diff_lines(a_lines, b_lines)
    else:
        # A last line with a newline and one without differ: compare with
        # a mark (lines never hold ``\n``) on the one without.
        var a_compared = a_lines.copy()
        var b_compared = b_lines.copy()
        if a_open:
            a_compared[len(a_compared) - 1] += "\n"
        else:
            b_compared[len(b_compared) - 1] += "\n"
        ops = diff_lines(a_compared, b_compared)

    var out = String("--- ") + a_label + String("\n")
    out += String("+++ ") + b_label + String("\n")

    var op_index = 0
    var length = len(ops)
    while op_index < length:
        # Skip leading equals.
        while op_index < length and ops[op_index].kind == OP_EQUAL:
            op_index += 1
        if op_index >= length:
            break
        # Found a change. Back up to include up to ``context`` equal lines.
        var hunk_start = op_index
        var leading = 0
        while leading < context and hunk_start > 0 \
                and ops[hunk_start - 1].kind == OP_EQUAL:
            hunk_start -= 1
            leading += 1
        # Extend forward, swallowing runs of equals shorter than 2*context.
        var hunk_end = op_index + 1
        while hunk_end < length:
            if ops[hunk_end].kind != OP_EQUAL:
                hunk_end += 1
                continue
            var run_start = hunk_end
            while hunk_end < length and ops[hunk_end].kind == OP_EQUAL:
                hunk_end += 1
            var run_len = hunk_end - run_start
            if hunk_end >= length or run_len > 2 * context:
                # Trailing equals: keep at most ``context`` of them.
                var keep = context
                if run_len < keep:
                    keep = run_len
                hunk_end = run_start + keep
                break
        # Compute display ranges from the operations in [hunk_start, hunk_end).
        var a_first = -1
        var b_first = -1
        var a_count = 0
        var b_count = 0
        for body_index in range(hunk_start, hunk_end):
            var op = ops[body_index]
            match op.kind:
                case .equal:
                    if a_first < 0:
                        a_first = op.a_index
                    if b_first < 0:
                        b_first = op.b_index
                    a_count += 1
                    b_count += 1
                case .delete:
                    if a_first < 0:
                        a_first = op.a_index
                    a_count += 1
                case .insert:
                    if b_first < 0:
                        b_first = op.b_index
                    b_count += 1
        if a_first < 0:
            a_first = 0
        if b_first < 0:
            b_first = 0
        out += _hunk_header(a_first, a_count, b_first, b_count) + String("\n")
        # Emit ops, but within each contiguous run of non-equal ops put
        # all deletes before all inserts. Myers' trace-back emits them in
        # an arbitrary interleaving — ``diff -u`` and ``git diff`` always
        # group them, and tooling that parses unified diffs expects that.
        var body_index = hunk_start
        while body_index < hunk_end:
            var op = ops[body_index]
            if op.kind == OP_EQUAL:
                out += String(" ") + a_lines[op.a_index] + String("\n")
                out += _no_newline_note(a_lines, op.a_index, a_open)
                body_index += 1
                continue
            var run_end = body_index
            while run_end < hunk_end and ops[run_end].kind != OP_EQUAL:
                run_end += 1
            for run_index in range(body_index, run_end):
                if ops[run_index].kind == OP_DELETE:
                    out += String("-") + a_lines[ops[run_index].a_index] + String("\n")
                    out += _no_newline_note(a_lines, ops[run_index].a_index, a_open)
            for run_index in range(body_index, run_end):
                if ops[run_index].kind == OP_INSERT:
                    out += String("+") + b_lines[ops[run_index].b_index] + String("\n")
                    out += _no_newline_note(b_lines, ops[run_index].b_index, b_open)
            body_index = run_end
        op_index = hunk_end
    return out^


# --- whitespace-only changes in a unified diff -------------------------------


def whitespace_key(line: String) -> String:
    """``line`` without its leading and trailing spaces, tabs and ``\\r`` —
    what two lines must share to differ in whitespace only."""
    var bytes = line.as_bytes()
    var s = 0
    var e = len(bytes)
    while s < e and (bytes[s] == 0x20 or bytes[s] == 0x09):
        s += 1
    while e > s and (bytes[e - 1] == 0x20 or bytes[e - 1] == 0x09 or bytes[e - 1] == 0x0D):
        e -= 1
    if s == 0 and e == len(bytes):
        return line
    return String(StringSpan(unsafe_from_utf8=bytes[s:e]))


def is_whitespace_change(old: String, new: String) -> Bool:
    """True when ``old`` and ``new`` differ, but only in leading / trailing
    whitespace — a re-indented line."""
    return old != new and whitespace_key(old) == whitespace_key(new)


def _is_body_line(line: String) -> Bool:
    """A line that belongs to a hunk's body: `` ``, ``+``, ``-`` or ``\\``
    first, or empty (a context blank that lost its leading space)."""
    var bytes = line.as_bytes()
    if len(bytes) == 0:
        return True
    var c = Int(bytes[0])
    return c == 0x20 or c == 0x2B or c == 0x2D or c == 0x5C


def _realign_hunk(body: List[String], mut out: List[String]):
    """Append ``body`` (one hunk's lines, header excluded) to ``out``,
    re-diffed so lines that only changed their whitespace pair up.

    Git compares lines exactly, so wrapping a block in a new ``with`` /
    ``if`` makes every line of it a removal plus an addition — and its
    shortest edit script is free to anchor on an unrelated blank line,
    which leaves half the block removed in one place and added back in
    another. Comparing the hunk's two sides with whitespace ignored finds
    the real edit (the lines that are new), and each matched pair whose
    text differs is written as an adjacent ``-`` / ``+``: the renderer
    shows it as one re-indented row, and staging it takes both.

    The rewrite keeps each side's lines in order, so it is the same patch
    — ``git apply`` takes it, and the hunk header still counts. A hunk
    with no whitespace-only pair is copied as git wrote it, keeping git's
    choice of where an ambiguous change sits."""
    var old_lines = List[String]()
    var new_lines = List[String]()
    var old_open = List[Bool]()   # ends without a newline
    var new_open = List[Bool]()
    var last = 0x20
    for ref body_line in body:
        var bytes = body_line.as_bytes()
        var c = Int(bytes[0]) if len(bytes) > 0 else 0x20
        if c == 0x5C:
            if last != 0x2B and len(old_open) > 0:
                old_open[len(old_open) - 1] = True
            if last != 0x2D and len(new_open) > 0:
                new_open[len(new_open) - 1] = True
            continue
        var text = String(StringSpan(unsafe_from_utf8=bytes[1:])) if len(bytes) > 0 \
            else String("")
        if c != 0x2B:
            old_lines.append(text)
            old_open.append(False)
        if c != 0x2D:
            new_lines.append(text)
            new_open.append(False)
        last = c
    var old_keys = List[String]()
    for ref old_line in old_lines:
        old_keys.append(whitespace_key(old_line))
    var new_keys = List[String]()
    for ref new_line in new_lines:
        new_keys.append(whitespace_key(new_line))
    var ops = diff_lines(old_keys, new_keys)
    var any_pair = False
    for op in ops:
        if op.kind == OP_EQUAL and len(old_keys[op.a_index].as_bytes()) > 0 \
                and old_lines[op.a_index] != new_lines[op.b_index]:
            any_pair = True
            break
    if not any_pair:
        for ref body_line in body:
            out.append(body_line)
        return
    var marker = String("\\ No newline at end of file")
    var op_index = 0
    var length = len(ops)
    while op_index < length:
        var op = ops[op_index]
        if op.kind == OP_EQUAL:
            var a = op.a_index
            var b = op.b_index
            if old_lines[a] == new_lines[b] and old_open[a] == new_open[b]:
                out.append(String(" ") + old_lines[a])
                if old_open[a]:
                    out.append(marker)
            else:
                out.append(String("-") + old_lines[a])
                if old_open[a]:
                    out.append(marker)
                out.append(String("+") + new_lines[b])
                if new_open[b]:
                    out.append(marker)
            op_index += 1
            continue
        # A run of changes: removals before additions, like git.
        var run_end = op_index
        while run_end < length and ops[run_end].kind != OP_EQUAL:
            run_end += 1
        for run_index in range(op_index, run_end):
            if ops[run_index].kind == OP_DELETE:
                out.append(String("-") + old_lines[ops[run_index].a_index])
                if old_open[ops[run_index].a_index]:
                    out.append(marker)
        for run_index in range(op_index, run_end):
            if ops[run_index].kind == OP_INSERT:
                out.append(String("+") + new_lines[ops[run_index].b_index])
                if new_open[ops[run_index].b_index]:
                    out.append(marker)
        op_index = run_end


def realign_whitespace_changes(diff: String) -> String:
    """``diff`` (``git diff`` output, any number of files) with each hunk
    re-diffed ignoring whitespace, so a re-indented line comes out as an
    adjacent ``-`` / ``+`` pair instead of being scattered through a block
    of removals and additions. See ``_realign_hunk``. Same patch, same
    headers; a diff with no whitespace-only change comes back unchanged."""
    var lines = split_lines_no_trailing(diff)
    var out = List[String]()
    var changed = False
    var line_index = 0
    while line_index < len(lines):
        var bytes = lines[line_index].as_bytes()
        if not (len(bytes) >= 2 and bytes[0] == 0x40 and bytes[1] == 0x40):
            out.append(lines[line_index])
            line_index += 1
            continue
        out.append(lines[line_index])
        line_index += 1
        var body = List[String]()
        while line_index < len(lines) and _is_body_line(lines[line_index]):
            body.append(lines[line_index])
            line_index += 1
        var before = len(out)
        _realign_hunk(body, out)
        if not changed:
            if len(out) - before != len(body):
                changed = True
            else:
                for body_index in range(len(body)):
                    if out[before + body_index] != body[body_index]:
                        changed = True
                        break
    if not changed:
        return diff
    var text = String("\n").join(out)
    if len(diff.as_bytes()) > 0 and diff.as_bytes()[len(diff.as_bytes()) - 1] == 0x0A:
        text += "\n"
    return text^


# --- diff3 merge ------------------------------------------------------------
#
# 3-way line merge using two Myers diffs against a common base. The
# classical diff3 algorithm — find lines that match across all three
# inputs ("stable anchors"), divide the inputs into chunks between
# anchors, and resolve each chunk by comparing ours/theirs against
# base. Chunks where only one side changed auto-merge; chunks where
# both sides changed but produced identical results auto-merge; chunks
# where the two sides diverged become conflicts.
#
# ``diff3_merge`` renders the chunks as a flat ``List[String]`` with
# git-style ``<<<<<<< / ======= / >>>>>>>`` marker lines; ``diff3_regions``
# returns them as ``MergeRegion``s, which is what the editor uses
# (conflicts are resolved in ``MergeView``).


@fieldwise_init
struct MergeResult(Copyable, Movable):
    """Result of ``diff3_merge``.

    ``lines`` is the merged buffer; ``conflicts`` counts how many
    conflict regions were emitted; ``first_conflict_row`` is the row of
    the first ``<<<<<<<`` marker in ``lines`` (so callers can jump the
    cursor there) or -1 when the merge is clean.
    """
    var lines: List[String]
    var conflicts: Int
    var first_conflict_row: Int


union MergeRegion(Copyable):
    """One run in a structured 3-way merge (see ``diff3_regions``).

    ``stable``: the agreed (auto-merged) lines. ``conflict``: the two
    competing versions of the chunk (ours, theirs) and the
    common-ancestor slice (base). This is UI-state-free — no resolution
    choice lives here; that's the ``MergeView``'s job."""

    case stable(List[String])
    case conflict(List[String], List[String], List[String])

    def is_conflict(self) -> Bool:
        match self:
            case .conflict(_, _, _):
                return True
            case .stable(_):
                return False


def _append_range(
    mut dst: List[String], src: List[String], lo: Int, hi: Int,
):
    for op_index in range(lo, hi):
        dst.append(src[op_index])


def _equal_match_map(ops: List[DiffOp], a_len: Int) -> List[Int]:
    """For each index ``i`` in the ``a`` input of a Myers diff, return
    the matching index in ``b`` (when ``ops`` contains an ``OP_EQUAL`` op for
    ``a_index == i``), else -1."""
    var out = List[Int]()
    for _ in range(a_len):
        out.append(-1)
    for ref op in ops:
        if op.kind == OP_EQUAL and op.a_index >= 0:
            out[op.a_index] = op.b_index
    return out^


def _slice_eq(
    a: List[String], a_lo: Int, a_hi: Int,
    b: List[String], b_lo: Int, b_hi: Int,
) -> Bool:
    """Element-wise equality of two slices ``a[a_lo:a_hi]`` and
    ``b[b_lo:b_hi]``. Used to decide which side(s) of a chunk changed
    relative to the base."""
    if (a_hi - a_lo) != (b_hi - b_lo):
        return False
    var n = a_hi - a_lo
    for compared in range(n):
        if a[a_lo + compared] != b[b_lo + compared]:
            return False
    return True


# Per-chunk classification produced by ``_diff3_walk`` — which input's
# slice the chunk resolves to, or that it's a genuine conflict.
comptime CHUNK_BASE     = 0  # neither side changed → take base slice
comptime CHUNK_THEIRS   = 1  # only theirs changed → take theirs slice
comptime CHUNK_OURS     = 2  # only ours changed (or both changed alike)
comptime CHUNK_CONFLICT = 3  # both sides changed differently


@fieldwise_init
struct _Diff3Region(Copyable, Movable):
    """One anchor-to-anchor chunk of a 3-way merge, classified but not
    yet emitted. The shared ``_diff3_walk`` returns a list of these;
    ``diff3_merge`` and ``diff3_regions`` each render them their own way.

    ``kind`` is one of the ``CHUNK_*`` constants. The ``*_lo``/``*_hi``
    pairs are half-open ranges into base/ours/theirs for the chunk
    between the previous anchor and this one. ``anchor_line`` is the
    base index of the agreed anchor line that follows the chunk, or -1
    for the trailing sentinel (no anchor line to emit)."""
    var kind: Int
    var b_lo: Int
    var b_hi: Int
    var o_lo: Int
    var o_hi: Int
    var t_lo: Int
    var t_hi: Int
    var anchor_line: Int


def _diff3_walk(
    base: List[String],
    ours: List[String],
    theirs: List[String],
) -> List[_Diff3Region]:
    """Shared anchor-walk for the two public 3-way-merge entry points.

    Diffs ``ours`` and ``theirs`` against ``base``, finds the lines that
    match unchanged across all three (anchors), and classifies each
    chunk between anchors (see the ``CHUNK_*`` constants). A leading
    sentinel anchor at index -1 and a trailing sentinel at ``len(base)``
    cover the chunks before the first and after the last real anchor.
    The trailing sentinel carries ``anchor_line == -1`` (no line to
    emit); every other region's ``anchor_line`` is the agreed base line
    that follows its chunk."""
    var ops_ours = diff_lines(base, ours)
    var ops_theirs = diff_lines(base, theirs)
    var match_ours = _equal_match_map(ops_ours, len(base))
    var match_theirs = _equal_match_map(ops_theirs, len(base))

    var regions = List[_Diff3Region]()

    var i_previous = -1
    var oi_previous = -1
    var ti_previous = -1
    var our_line_index = 0
    var length = len(base)
    while our_line_index <= length:
        var is_anchor = False
        var oi = 0
        var ti = 0
        if our_line_index == length:
            is_anchor = True
            oi = len(ours)
            ti = len(theirs)
        elif match_ours[our_line_index] >= 0 and match_theirs[our_line_index] >= 0:
            is_anchor = True
            oi = match_ours[our_line_index]
            ti = match_theirs[our_line_index]
        if not is_anchor:
            our_line_index += 1
            continue
        var b_lo = i_previous + 1
        var b_hi = our_line_index
        var o_lo = oi_previous + 1
        var o_hi = oi
        var t_lo = ti_previous + 1
        var t_hi = ti
        var ours_changed = not _slice_eq(ours, o_lo, o_hi, base, b_lo, b_hi)
        var theirs_changed = not _slice_eq(theirs, t_lo, t_hi, base, b_lo, b_hi)
        var kind: Int
        if not ours_changed and not theirs_changed:
            kind = CHUNK_BASE
        elif not ours_changed:
            kind = CHUNK_THEIRS
        elif not theirs_changed:
            kind = CHUNK_OURS
        elif _slice_eq(ours, o_lo, o_hi, theirs, t_lo, t_hi):
            kind = CHUNK_OURS
        else:
            kind = CHUNK_CONFLICT
        var anchor_line = our_line_index if our_line_index < length else -1
        regions.append(_Diff3Region(
            kind, b_lo, b_hi, o_lo, o_hi, t_lo, t_hi, anchor_line,
        ))
        i_previous = our_line_index
        oi_previous = oi
        ti_previous = ti
        our_line_index += 1
    return regions^


def diff3_merge(
    base: List[String],
    ours: List[String],
    theirs: List[String],
    ours_label: String = String("ours"),
    theirs_label: String = String("theirs"),
) -> MergeResult:
    """Three-way line merge.

    Walks anchor-to-anchor through ``base``: a base line is an *anchor*
    when it appears unchanged in both ``ours`` and ``theirs``. Each
    chunk between anchors is resolved as:

    * ours unchanged from base → take theirs
    * theirs unchanged from base → take ours
    * both changed but identical → take either
    * otherwise → emit ``<<<<<<<`` / ``=======`` / ``>>>>>>>`` block

    A leading sentinel anchor at index -1 and a trailing sentinel at
    ``len(base)`` (mapped to the corresponding ours/theirs ends) cover
    chunks before the first real anchor and after the last.
    """
    var regions = _diff3_walk(base, ours, theirs)

    var out_lines = List[String]()
    var conflicts = 0
    var first_conflict_row = -1

    for region in regions:
        if region.kind == CHUNK_BASE:
            _append_range(out_lines, base, region.b_lo, region.b_hi)
        elif region.kind == CHUNK_THEIRS:
            _append_range(out_lines, theirs, region.t_lo, region.t_hi)
        elif region.kind == CHUNK_OURS:
            _append_range(out_lines, ours, region.o_lo, region.o_hi)
        else:
            if first_conflict_row < 0:
                first_conflict_row = len(out_lines)
            conflicts += 1
            out_lines.append(String("<<<<<<< ") + ours_label)
            _append_range(out_lines, ours, region.o_lo, region.o_hi)
            out_lines.append(String("======="))
            _append_range(out_lines, theirs, region.t_lo, region.t_hi)
            out_lines.append(String(">>>>>>> ") + theirs_label)
        if region.anchor_line >= 0:
            out_lines.append(base[region.anchor_line])
    return MergeResult(out_lines^, conflicts, first_conflict_row)


def diff3_regions(
    base: List[String],
    ours: List[String],
    theirs: List[String],
) -> List[MergeRegion]:
    """Structured 3-way merge.

    Same anchor-walk as ``diff3_merge``, but instead of emitting
    ``<<<<<<<`` marker lines it returns a list of ``MergeRegion``s:
    agreed chunks (and the anchors between them) coalesce into
    ``stable`` runs; a chunk that both sides changed differently
    becomes a ``conflict`` carrying the two competing slices and
    the base slice. A stable run already holds the changes only one side
    made, so reassembling the stable runs with the *ours* (resp.
    *theirs*) slice of each conflict is the merge that takes ours (resp.
    theirs) in every conflict — not ``ours`` (resp. ``theirs``) itself.
    """
    var regions = _diff3_walk(base, ours, theirs)

    var out = List[MergeRegion]()
    # Accumulator for the current run of agreed text; flushed as one
    # STABLE region whenever a conflict interrupts it or at the end.
    var pending = List[String]()

    for region in regions:
        if region.kind == CHUNK_BASE:
            _append_range(pending, base, region.b_lo, region.b_hi)
        elif region.kind == CHUNK_THEIRS:
            _append_range(pending, theirs, region.t_lo, region.t_hi)
        elif region.kind == CHUNK_OURS:
            _append_range(pending, ours, region.o_lo, region.o_hi)
        else:
            # Genuine conflict — flush the pending stable run first so
            # region order matches document order.
            if len(pending) > 0:
                out.append(MergeRegion.stable(pending^))
                pending = List[String]()
            var ours_slice = List[String]()
            _append_range(ours_slice, ours, region.o_lo, region.o_hi)
            var theirs_slice = List[String]()
            _append_range(theirs_slice, theirs, region.t_lo, region.t_hi)
            var base_slice = List[String]()
            _append_range(base_slice, base, region.b_lo, region.b_hi)
            out.append(MergeRegion.conflict(
                ours_slice^, theirs_slice^, base_slice^,
            ))
        # The anchor line itself is agreed text.
        if region.anchor_line >= 0:
            pending.append(base[region.anchor_line])
    if len(pending) > 0:
        out.append(MergeRegion.stable(pending^))
    return out^
