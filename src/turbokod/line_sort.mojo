"""Case-insensitive line sorting for Edit ▸ Sort Lines.

Two tiers, because case folding and collation are different problems:

1. **Locale collation** (macOS). Folding orders by codepoint, which is wrong
   for most languages with letters past ASCII — Swedish wants ``å ä ö`` after
   ``z`` (codepoint order gives ``ä å ö``), German wants ``ä`` beside ``a``.
   The shim's ``tk_collate_sort`` hands the lines to CoreFoundation with the
   user's current locale.
2. **Unicode case folding** everywhere else, or when the collator refuses
   (a line that isn't valid UTF-8): each line is folded once with libonig's
   tables and the folded keys are compared bytewise, which for UTF-8 is
   codepoint order.

Both are stable: lines that compare equal keep their relative order.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call

from .case_fold import fold_ascii, is_ascii
from .onig import unicode_case_fold
from .stable_sort import stable_order




def sorted_order_ci(rows: List[String]) -> List[Int]:
    """The indices of ``rows`` sorted case-insensitively — collated for
    the user's locale where the platform can, Unicode-folded otherwise —
    so what belongs to each line (its bookmark) can move along with it."""
    var collated = _collated_order(rows, String(""))
    if collated:
        return collated.value().copy()
    return stable_order(_folded_keys(rows), _less)


def sorted_lines_collated(
    rows: List[String], locale: String,
) -> Optional[List[String]]:
    """``rows`` sorted by the platform collator for ``locale`` (an identifier
    like ``sv_SE``; empty means the user's current locale). Empty when there
    is no collator — anywhere but macOS — or it refused the input."""
    var perm = _collated_order(rows, locale)
    if not perm:
        return Optional[List[String]]()
    return Optional[List[String]](_permuted(rows, perm.value()))


def _collated_order(
    rows: List[String], locale: String,
) -> Optional[List[Int]]:
    var length = len(rows)
    var pointers = List[Int](capacity=length)
    var lens = List[Int](capacity=length)
    for row_index in range(length):
        var bytes = rows[row_index].as_bytes()
        pointers.append(Int(bytes.unsafe_ptr()))
        lens.append(len(bytes))
    var perm = List[Int](length=length, fill=0)
    var bytes = locale.as_bytes()
    var ok = external_call["tk_collate_sort", Int32](
        pointers.unsafe_ptr(), lens.unsafe_ptr(), length,
        bytes.unsafe_ptr(), len(bytes), perm.unsafe_ptr(),
    )
    if ok == 0:
        return Optional[List[Int]]()
    return Optional[List[Int]](perm^)


def sorted_lines_folded(rows: List[String]) -> List[String]:
    """``rows`` sorted by their full Unicode case fold, in codepoint order."""
    return _permuted(rows, stable_order(_folded_keys(rows), _less))


def _folded_keys(rows: List[String]) -> List[String]:
    var keys = List[String](capacity=len(rows))
    for ref row in rows:
        keys.append(_fold(row))
    return keys^


def _fold(text: String) -> String:
    if is_ascii(text.as_bytes()):
        return fold_ascii(text)
    try:
        return unicode_case_fold(text)
    except:
        return fold_ascii(text)


def _less(a: String, b: String) -> Bool:
    """Bytewise ``a < b``; a proper prefix sorts first."""
    var a_bytes = a.as_bytes()
    var b_bytes = b.as_bytes()
    for offset in range(min(len(a_bytes), len(b_bytes))):
        if a_bytes[offset] != b_bytes[offset]:
            return a_bytes[offset] < b_bytes[offset]
    return len(a_bytes) < len(b_bytes)


def _permuted(rows: List[String], perm: List[Int]) -> List[String]:
    var out = List[String](capacity=len(perm))
    for ref position in perm:
        out.append(rows[position])
    return out^
