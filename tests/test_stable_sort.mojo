"""The stable sort: index order, in-place permutation, closure comparators."""

from std.testing import TestSuite, assert_equal
from turbokod.stable_sort import permute, sorted_indices, stable_order, stable_sort
from support import setup_test_env


def test_ties_keep_their_order() raises:
    # Keys 0..4 cycling, so every key has many ties; the stdlib ``sort``
    # reorders these.
    var keys = List[Int]()
    for number in range(200):
        keys.append((number * 7) % 5)
    var order = sorted_indices(
        len(keys), lambda (a, b) {keys}: keys[a] < keys[b]
    )
    for ordered_index in range(1, len(order)):
        var a = order[ordered_index - 1]
        var b = order[ordered_index]
        assert_equal(keys[a] <= keys[b], True)
        if keys[a] == keys[b]:
            assert_equal(a < b, True)


def test_stable_order_sorts_by_the_items() raises:
    var words: List[String] = ["pear", "fig", "apple", "fig"]
    var order = stable_order(words, lambda (a, b): a < b)
    assert_equal(order, [2, 1, 3, 0])


def test_permute_follows_every_cycle() raises:
    # Two cycles (0 2 4) and (1 3) plus a fixed point at 5.
    var items: List[String] = ["a", "b", "c", "d", "e", "f"]
    permute(items, [2, 3, 4, 1, 0, 5])
    assert_equal(items, ["c", "d", "e", "b", "a", "f"])


def test_stable_sort_in_place_with_a_capturing_comparator() raises:
    var rank: List[Int] = [3, 1, 2]
    var items: List[Int] = [0, 1, 2, 1, 0]
    stable_sort(items, lambda (a, b) {rank}: rank[a] < rank[b])
    assert_equal(items, [1, 1, 2, 0, 0])


def test_sorting_nothing_and_one_item() raises:
    var empty = List[Int]()
    stable_sort(empty, lambda (a, b): a < b)
    assert_equal(len(empty), 0)
    var one: List[Int] = [7]
    stable_sort(one, lambda (a, b): a < b)
    assert_equal(one, [7])


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
