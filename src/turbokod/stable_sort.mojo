"""One stable sort for the places that need one.

The stdlib ``sort`` is not stable, and most orderings here are: ties keep
the order a server, git or the user gave them. Comparators are closures,
so they can capture what they compare by (``lambda (a, b) {ranks}:
ranks[a] < ranks[b]``).
"""

from std.collections.list import List


def sorted_indices[
    F: def(Int, Int) -> Bool, //
](n: Int, before: F) -> List[Int]:
    """The indices ``0 ..< n`` in ``before`` order — a bottom-up merge sort,
    so indices neither is ``before`` the other keep their order."""
    var src = List[Int](capacity=n)
    for item_index in range(n):
        src.append(item_index)
    var dst = src.copy()
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var left = lo
            var right = mid
            for merged in range(lo, hi):
                # Take from the right run only when strictly before, so
                # equal items keep their original order.
                if left < mid and (right >= hi or not before(src[right], src[left])):
                    dst[merged] = src[left]
                    left += 1
                else:
                    dst[merged] = src[right]
                    right += 1
            lo += 2 * width
        var t = src^
        src = dst^
        dst = t^
        width *= 2
    return src^


def stable_order[
    T: Copyable, F: def(T, T) -> Bool, //
](items: List[T], before: F) -> List[Int]:
    """The indices of ``items`` in ``before`` order, stably."""

    def by_index(a: Int, b: Int) {items, before} -> Bool:
        return before(items[a], items[b])

    return sorted_indices(len(items), by_index)


def permute[T: Copyable](mut items: List[T], order: List[Int]):
    """Reorder ``items`` so that ``items[k]`` becomes the old
    ``items[order[k]]``. By swapping along each cycle of the permutation,
    so no item is copied (a completion item drags its edits along)."""
    var done = List[Bool](length=len(items), fill=False)
    for start in range(len(items)):
        if done[start]:
            continue
        var j = start
        while True:
            done[j] = True
            var next_position = order[j]
            if next_position == start:
                break
            items.swap_elements(j, next_position)
            j = next_position


def stable_sort[
    T: Copyable, F: def(T, T) -> Bool, //
](mut items: List[T], before: F):
    """Sort ``items`` in place by ``before``; ties keep their order."""
    permute(items, stable_order(items, before))
