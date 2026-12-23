"""The Find Symbol identifier index.

The load-bearing tests here are the *staleness* ones. The index exists
to avoid re-reading the project on every keystroke, and the whole reason
that trade is acceptable is that a stale entry is impossible to observe:

- ``test_reindex_retires_the_old_segment`` and
  ``test_deleted_file_stops_matching`` cover the per-file segment swap,
  which is what makes re-indexing self-healing rather than leaving ghost
  entries behind.
- ``test_revalidation_catches_a_same_second_rewrite`` is the one that
  justifies adding ``mtime_nsec`` to ``FileInfo``: with seconds-only
  granularity a rewrite that keeps the file size is invisible, and that
  is the shape ``git checkout`` produces.
- ``test_verify_occurrence_*`` cover the submit-time backstop, the thing
  that keeps a stale seed from sending go-to-definition somewhere wrong.
- ``test_search_matches_a_reference_scan`` is the parity test: the SIMD
  blob sweep must agree with a naive per-file tokenize-and-compare over
  the same corpus, including hits at segment and lane boundaries.
- ``test_search_seeds_from_the_definition_not_the_changelog`` pins the
  seed ranking (``symbol_seed.mojo``): the location a name is reported
  at is the definition in source, whatever order the files were
  indexed in. Without it, Find Symbol for ``Column`` opened HISTORY.rst.
"""

from std.collections.list import List
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from turbokod.file_io import stat_file, write_file
from turbokod.string_utils import is_ascii_ident_byte
from turbokod.symbol_index import (
    SYMBOL_MAX_LEN, SYMBOL_MIN_LEN, SymbolHit, SymbolIndex,
)
from turbokod.symbol_seed import (
    SEED_DEF_IN_PROSE, SEED_DEF_IN_SOURCE, SEED_DEF_IN_TEST,
    SEED_MENTION_IN_PROSE, SEED_MENTION_IN_SOURCE, SEED_MENTION_IN_TEST,
    is_definition_site, seed_bucket, seed_priority,
)

from turbokod.find_symbol import container_members_matching
from support import _ensure_dir, _rm_rf, _temp_path, setup_test_env


def _root() -> String:
    return _temp_path(String("_symbol_index"))


def _scratch_project(var files: List[Tuple[String, String]]) raises -> String:
    """Create a scratch project containing ``(relative-path, content)``
    and return its root. Any previous scratch tree is removed first."""
    var root = _root()
    _rm_rf(root)
    _ensure_dir(root)
    for ref file in files:
        var rel = file[0]
        var body = file[1]
        var bytes = rel.as_bytes()
        var last_slash = -1
        for offset in range(len(bytes)):
            if bytes[offset] == 0x2F:
                last_slash = offset
        if last_slash > 0:
            _ensure_dir(root + String("/") + String(
                StringSpan(unsafe_from_utf8=bytes[0:last_slash]),
            ))
        _ = write_file(root + String("/") + rel, body)
    return root


def _paths(root: String, var rels: List[String]) -> List[String]:
    var out = List[String]()
    for ref path in rels:
        out.append(root + String("/") + path)
    return out^


def _built(root: String, var rels: List[String]) -> SymbolIndex:
    var index = SymbolIndex()
    index.reset(root)
    index.set_file_list(_paths(root, rels^))
    while index.build_step(1 << 30):
        pass
    return index^


def _names(hits: List[SymbolHit]) -> List[String]:
    var out = List[String]()
    for ref hit in hits:
        out.append(hit.name)
    return out^


def _has(hits: List[SymbolHit], name: String) -> Bool:
    for ref hit in hits:
        if hit.name == name:
            return True
    return False


def _hit(hits: List[SymbolHit], name: String) -> SymbolHit:
    for ref hit in hits:
        if hit.name == name:
            return hit
    return SymbolHit(String(""), String(""), 0, 0)


# --- reference implementation ---------------------------------------------


def _reference_search(
    files: List[Tuple[String, String]], needle: String,
) -> List[String]:
    """Naive oracle: tokenize every file the dumb way, keep identifiers
    containing ``needle``, dedupe by name preserving first sight.

    Deliberately shares no code with ``SymbolIndex`` — that is the point
    of a parity test."""
    var out = List[String]()
    var needle_bytes = needle.as_bytes()
    for file_index in range(len(files)):
        var file_bytes = files[file_index][1].as_bytes()
        var offset = 0
        while offset < len(file_bytes):
            if not is_ascii_ident_byte(file_bytes[offset]):
                offset += 1
                continue
            var start = offset
            while offset < len(file_bytes) and is_ascii_ident_byte(file_bytes[offset]):
                offset += 1
            var n = offset - start
            if n < SYMBOL_MIN_LEN or n > SYMBOL_MAX_LEN:
                continue
            if 0x30 <= Int(file_bytes[start]) and Int(file_bytes[start]) <= 0x39:
                continue
            # Substring test, scalar and obvious.
            var found = False
            for at in range(n - len(needle_bytes) + 1):
                var same = True
                for byte_offset in range(len(needle_bytes)):
                    if file_bytes[start + at + byte_offset] != needle_bytes[byte_offset]:
                        same = False
                        break
                if same:
                    found = True
                    break
            if not found:
                continue
            var name = String(StringSpan(unsafe_from_utf8=file_bytes[start:offset]))
            var dup = False
            for ref known_name in out:
                if known_name == name:
                    dup = True
                    break
            if not dup:
                out.append(name)
    return out^


# --- indexing basics ------------------------------------------------------


def test_indexes_identifiers_with_first_occurrence() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String(
        "import os\n"
        "def handle_key(self, event):\n"
        "    return handle_key\n"
    )))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    var hits = index.search(String("handle"), 50)
    assert_equal(len(hits), 1)
    assert_equal(hits[0].name, String("handle_key"))
    # First occurrence, not the later one on line 3.
    assert_equal(hits[0].line, 2)
    assert_equal(hits[0].column, 5)
    assert_equal(hits[0].path, root + String("/a.py"))
    _rm_rf(root)


def test_short_and_numeric_tokens_are_not_indexed() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.c"), String(
        "int x = 1024;\n"
        "int ab = 0xdeadbeef;\n"
        "int c1 = 12ab34;\n"
    )))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.c"))
    var index = _built(root, rels^)

    # ``x`` is one byte: unreachable by a 2-char minimum query anyway.
    assert_equal(len(index.search(String("x"), 50)), 0)
    # Digit-initial tokens are numbers, not symbols.
    assert_false(_has(index.search(String("02"), 50), String("1024")))
    assert_false(_has(index.search(String("2ab"), 50), String("12ab34")))
    # ...but identifiers that merely *contain* digits are kept.
    assert_true(_has(index.search(String("c1"), 50), String("c1")))
    assert_true(_has(index.search(String("ab"), 50), String("ab")))
    _rm_rf(root)


def test_a_name_is_reported_once_per_query() raises:
    """Within a file the blob is deduped; across files the query dedupes.
    Either way the picker wants one row per name."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("alpha\nalpha\nalpha\n")))
    files.append((String("b.py"), String("# alpha again\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    rels.append(String("b.py"))
    var index = _built(root, rels^)

    var hits = index.search(String("alph"), 50)
    assert_equal(len(hits), 1)
    assert_equal(hits[0].name, String("alpha"))
    _rm_rf(root)


def test_search_respects_the_cap() raises:
    var body = String("")
    for number in range(200):
        body += String("sym_") + String(number) + String("\n")
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), body))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    assert_equal(len(index.search(String("sym_"), 10)), 10)
    assert_equal(len(index.search(String("sym_"), 1000)), 200)
    _rm_rf(root)


def test_binary_files_are_skipped() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("bin.dat"), String("head\x00zzunique_bin\n")))
    files.append((String("ok.py"), String("zzunique_txt = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("bin.dat"))
    rels.append(String("ok.py"))
    var index = _built(root, rels^)

    assert_false(_has(index.search(String("zzunique"), 50),
                      String("zzunique_bin")))
    assert_true(_has(index.search(String("zzunique"), 50),
                     String("zzunique_txt")))
    _rm_rf(root)


# --- parity with a naive scan --------------------------------------------


def test_search_matches_a_reference_scan() raises:
    """The SIMD blob sweep must agree with an obvious scalar tokenize.

    The corpus is padded so identifiers land at a spread of offsets:
    ``find_exact`` steps 32 bytes at a time, and a match straddling a
    lane edge is the classic way to get this wrong."""
    var files = List[Tuple[String, String]]()
    for f in range(4):
        var body = String("")
        for number in range(40):
            # Varying-length filler shifts every subsequent identifier
            # across lane boundaries.
            for _ in range(number % 7):
                body += String("-")
            body += String("pad") + String(number) + String("_f") + String(f)
            body += String(" value_") + String(number * 3 % 11)
            body += String(" alpha_beta_") + String(number % 5)
            body += String(" x") + String("\n")
        files.append((String("f") + String(f) + String(".py"), body))

    var root = _scratch_project(files.copy())
    var rels = List[String]()
    for f in range(4):
        rels.append(String("f") + String(f) + String(".py"))
    var index = _built(root, rels^)

    var needles = List[String]()
    needles.append(String("pad"))
    needles.append(String("value"))
    needles.append(String("alpha_beta"))
    needles.append(String("_f2"))
    needles.append(String("a_b"))
    needles.append(String("zzz_absent"))
    for needle_index in range(len(needles)):
        var want = _reference_search(files, needles[needle_index])
        var got = _names(index.search(needles[needle_index], 100000))
        assert_equal(len(got), len(want))
        for ref expected in want:
            var present = False
            for ref got_item in got:
                if got_item == expected:
                    present = True
                    break
            assert_true(present)
    _rm_rf(root)


# --- staleness ------------------------------------------------------------


def test_reindex_retires_the_old_segment() raises:
    """A renamed symbol must stop matching. This is the whole reason the
    blob is segmented per file rather than globally deduped."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("def old_name():\n    pass\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)
    assert_true(_has(index.search(String("old_name"), 50), String("old_name")))

    _ = write_file(root + String("/a.py"),
                   String("def new_name():\n    pass\n"))
    assert_true(index.reindex_file(root + String("/a.py")))

    assert_equal(len(index.search(String("old_name"), 50)), 0)
    assert_true(_has(index.search(String("new_name"), 50), String("new_name")))
    _rm_rf(root)


def test_a_name_surviving_in_another_file_still_matches() raises:
    """Retiring one segment must not retire a shared name. The global
    dedupe layout could not get this right without an inverted index —
    per-file segments get it for free."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("shared_sym = 1\n")))
    files.append((String("b.py"), String("shared_sym = 2\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    rels.append(String("b.py"))
    var index = _built(root, rels^)

    _ = write_file(root + String("/a.py"), String("gone = 1\n"))
    assert_true(index.reindex_file(root + String("/a.py")))

    var hits = index.search(String("shared_sym"), 50)
    assert_equal(len(hits), 1)
    assert_equal(hits[0].path, root + String("/b.py"))
    _rm_rf(root)


def test_deleted_file_stops_matching() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("only_here = 1\n")))
    files.append((String("b.py"), String("other = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    rels.append(String("b.py"))
    var index = _built(root, rels^)
    assert_true(_has(index.search(String("only_here"), 50),
                     String("only_here")))

    # The roster refresh (what a ``git ls-files`` re-listing produces)
    # drops the file; its segment must go with it.
    var remaining = List[String]()
    remaining.append(String("b.py"))
    index.set_file_list(_paths(root, remaining^))
    while index.build_step(1 << 30):
        pass

    assert_equal(len(index.search(String("only_here"), 50)), 0)
    assert_true(_has(index.search(String("other"), 50), String("other")))
    _rm_rf(root)


def test_new_file_is_picked_up_without_losing_existing_segments() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("first_sym = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    _ = write_file(root + String("/b.py"), String("second_sym = 1\n"))
    var both = List[String]()
    both.append(String("a.py"))
    both.append(String("b.py"))
    index.set_file_list(_paths(root, both^))
    while index.build_step(1 << 30):
        pass

    assert_true(_has(index.search(String("first_sym"), 50),
                     String("first_sym")))
    assert_true(_has(index.search(String("second_sym"), 50),
                     String("second_sym")))
    _rm_rf(root)


def _index_then_rewrite_in_one_second(mut index: SymbolIndex) raises -> Bool:
    """Index a fresh ``a.py``, then rewrite it to the same length. False
    when the rewrite landed in a later second than the original."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("aaa_sym = 1\n")))
    var root = _scratch_project(files^)
    var rels = List[String]()
    rels.append(String("a.py"))
    index = _built(root, rels^)
    var before = stat_file(root + String("/a.py"))

    # Same length, different content, immediately after.
    _ = write_file(root + String("/a.py"), String("bbb_sym = 1\n"))
    var after = stat_file(root + String("/a.py"))
    assert_equal(before.size, after.size)
    if before.mtime_sec != after.mtime_sec:
        return False
    assert_false(before.same_content_stamp(after))
    return True


def test_revalidation_catches_a_same_second_rewrite() raises:
    """The reason ``FileInfo`` carries ``mtime_nsec``.

    Both writes land in the same wall-clock second and the replacement
    is byte-for-byte the same length, so ``(mtime_sec, size)`` is
    identical across them. Only the nanosecond half of the timespec
    distinguishes the two — and this is exactly the shape a
    ``git checkout`` of a same-size file produces."""
    # The rewrite can straddle a second boundary, which isn't the case
    # under test: start over until both writes share a second.
    var index = SymbolIndex()
    var attempts = 0
    while not _index_then_rewrite_in_one_second(index):
        attempts += 1
        if attempts == 5:
            raise Error("five rewrites in a row straddled a second boundary")
    var root = _root()

    index.begin_revalidation()
    while index.revalidate_step(1000):
        pass

    assert_equal(len(index.search(String("aaa_sym"), 50)), 0)
    assert_true(_has(index.search(String("bbb_sym"), 50), String("bbb_sym")))
    _rm_rf(root)


def test_revalidation_leaves_untouched_files_alone() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("steady_sym = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)
    var entries_before = index.entry_count()

    index.begin_revalidation()
    while index.revalidate_step(1000):
        pass

    assert_equal(index.entry_count(), entries_before)
    assert_true(_has(index.search(String("steady_sym"), 50),
                     String("steady_sym")))
    _rm_rf(root)


def test_unsaved_buffer_text_is_searchable() raises:
    """Strictly better than the ``rg`` this replaces: rg reads disk, so a
    symbol typed and not yet saved was invisible to the old picker."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("on_disk_sym = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    assert_true(index.reindex_from_text(
        root + String("/a.py"),
        String("on_disk_sym = 1\ndef just_typed_sym():\n    pass\n"),
    ))
    assert_true(_has(index.search(String("just_typed"), 50),
                     String("just_typed_sym")))

    # A buffer-derived segment is never mistaken for a verified on-disk
    # one: the next sweep must re-read from disk and drop the unsaved
    # symbol again.
    index.begin_revalidation()
    while index.revalidate_step(1000):
        pass
    assert_equal(len(index.search(String("just_typed"), 50)), 0)
    assert_true(_has(index.search(String("on_disk_sym"), 50),
                     String("on_disk_sym")))
    _rm_rf(root)


def test_definition_sites_lists_every_file_defining_a_name() raises:
    """``search`` keeps one row per name; a ``Class.member`` query needs
    every candidate so the host can pick the one in the right class."""
    var files = List[Tuple[String, String]]()
    files.append((String("table.py"), String(
        "class Column:\n    def related(cls):\n        pass\n"
    )))
    files.append((String("query.py"), String(
        "class Filter:\n    def related(cls):\n        pass\n"
    )))
    files.append((String("use.py"), String("x = y.related\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("table.py"))
    rels.append(String("query.py"))
    rels.append(String("use.py"))
    var index = _built(root, rels^)

    var sites = index.definition_sites(String("related"))
    assert_equal(len(sites), 2)   # the bare mention in use.py is not one
    var paths = String("")
    for ref site in sites:
        assert_equal(site.line, 2)
        assert_equal(site.column, 9)
        paths += site.path + String(";")
    assert_true(root + String("/table.py;") in paths)
    assert_true(root + String("/query.py;") in paths)
    # Exact names only — ``search``'s substring match is not wanted here.
    assert_equal(len(index.definition_sites(String("relate"))), 0)
    _rm_rf(root)


def test_is_ready_gates_the_fast_path() raises:
    """``find_symbol`` falls back to ``rg`` while this is False, which is
    what keeps a cold index slow rather than incomplete."""
    var body = String("")
    for number in range(400):
        body += String("gate_sym_") + String(number) + String("\n")
    var files = List[Tuple[String, String]]()
    for f in range(6):
        files.append((String("f") + String(f) + String(".py"), body))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    for f in range(6):
        rels.append(String("f") + String(f) + String(".py"))

    var index = SymbolIndex()
    index.reset(root)
    assert_false(index.is_ready())
    index.set_file_list(_paths(root, rels^))
    assert_false(index.is_ready())
    # A tiny budget must not finish the build in one step.
    assert_true(index.build_step(16))
    assert_false(index.is_ready())
    while index.build_step(1 << 20):
        pass
    assert_true(index.is_ready())

    index.begin_revalidation()
    assert_false(index.is_ready())
    while index.revalidate_step(1):
        pass
    assert_true(index.is_ready())
    _rm_rf(root)


def test_compaction_preserves_every_live_entry() raises:
    """Repeated re-indexing accumulates dead segments; compaction
    rewrites the blob and every offset in it. If ``entry_offset`` and the
    segment table drift apart, queries return the wrong names — so this
    checks content, not just counts."""
    var files = List[Tuple[String, String]]()
    for f in range(4):
        files.append((String("f") + String(f) + String(".py"),
                      String("keep_") + String(f) + String(" = 1\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    for f in range(4):
        rels.append(String("f") + String(f) + String(".py"))
    var index = _built(root, rels^)

    # Churn one file enough times that dead bytes dominate the blob.
    for gen in range(12):
        _ = write_file(root + String("/f0.py"),
                       String("churn_") + String(gen) + String(" = 1\n"))
        _ = index.reindex_file(root + String("/f0.py"))
    index.begin_revalidation()
    while index.revalidate_step(1000):
        pass

    for f in range(1, 4):
        var want = String("keep_") + String(f)
        var hits = index.search(want, 50)
        assert_equal(len(hits), 1)
        assert_equal(hits[0].name, want)
        assert_equal(hits[0].path,
                     root + String("/f") + String(f) + String(".py"))
    # Only the live generation is left: the eleven retired ones went
    # with the compaction.
    var churn = index.search(String("churn_"), 50)
    assert_equal(len(churn), 1)
    assert_equal(churn[0].name, String("churn_11"))
    assert_equal(index.dead_bytes, 0)
    _rm_rf(root)


# --- submit-time verification --------------------------------------------


def test_verify_occurrence_confirms_a_fresh_seed() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String(
        "import os\n"
        "def target_sym():\n"
        "    pass\n"
    )))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    var hit = _hit(index.search(String("target_sym"), 50), String("target_sym"))
    var v = index.verify_occurrence(
        hit.name, hit.path, hit.line, hit.column,
    )
    assert_true(Bool(v))
    assert_equal(v.value()[0], hit.line)
    assert_equal(v.value()[1], hit.column)
    _rm_rf(root)


def test_verify_occurrence_relocates_a_moved_symbol() raises:
    """The backstop that makes an out-of-date index harmless: the seed
    moved, so we hand the host the real location instead of letting it
    seed go-to-definition with a stale one."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("def moved_sym():\n    pass\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)
    var hit = _hit(index.search(String("moved_sym"), 50), String("moved_sym"))
    assert_equal(hit.line, 1)

    # Two lines inserted above, index not told.
    _ = write_file(root + String("/a.py"), String(
        "# header\n# header\ndef moved_sym():\n    pass\n"
    ))
    var v = index.verify_occurrence(
        hit.name, hit.path, hit.line, hit.column,
    )
    assert_true(Bool(v))
    assert_equal(v.value()[0], 3)
    assert_equal(v.value()[1], 5)
    _rm_rf(root)


def test_verify_occurrence_rejects_a_vanished_symbol() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String("def gone_sym():\n    pass\n")))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)
    var hit = _hit(index.search(String("gone_sym"), 50), String("gone_sym"))

    _ = write_file(root + String("/a.py"), String("def other():\n    pass\n"))
    assert_false(Bool(index.verify_occurrence(
        hit.name, hit.path, hit.line, hit.column,
    )))
    # A missing file is the same answer, not a crash.
    _rm_rf(root)
    assert_false(Bool(index.verify_occurrence(
        hit.name, hit.path, hit.line, hit.column,
    )))


def test_verify_occurrence_ignores_substring_matches() raises:
    """``sym`` inside ``my_sym_helper`` is a different symbol. Accepting
    it would relocate the seed onto an unrelated identifier."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String(
        "my_sym_helper = 1\n"
        "prefix_sym = 2\n"
        "sym = 3\n"
    )))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)

    var v = index.verify_occurrence(String("sym"), root + String("/a.py"), 3, 1)
    assert_true(Bool(v))
    assert_equal(v.value()[0], 3)
    assert_equal(v.value()[1], 1)
    _rm_rf(root)


# --- seed ranking ---------------------------------------------------------


def _is_definition(line: String, name: String) -> Bool:
    """``is_definition_site`` for the first occurrence of ``name`` in
    ``line``; the test-side stand-in for the tokenizer's bookkeeping."""
    var line_bytes = line.as_bytes()
    var name_bytes = name.as_bytes()
    var at = -1
    for offset in range(len(line_bytes) - len(name_bytes) + 1):
        var same = True
        for byte_offset in range(len(name_bytes)):
            if line_bytes[offset + byte_offset] != name_bytes[byte_offset]:
                same = False
                break
        if same:
            at = offset
            break
    if at < 0:
        return False
    return is_definition_site(line_bytes, at, at + len(name_bytes))


def test_seed_ranking_recognizes_definitions_and_file_kinds() raises:
    # Occurrence shape: keyword-introduced, or ``Name =`` at column 0.
    assert_true(_is_definition(String("class Column(Part):"), String("Column")))
    assert_true(_is_definition(String("    def handle_key(self):"), String("handle_key")))
    assert_true(_is_definition(String("pub fn run() {"), String("run")))
    assert_true(_is_definition(String("type alias Model ="), String("Model")))
    assert_true(_is_definition(String("\tstruct\tFoo {"), String("Foo")))
    assert_true(_is_definition(String("EDITOR_FIND_SYMBOL = String(\"x\")"),
                        String("EDITOR_FIND_SYMBOL")))
    assert_true(_is_definition(String("Column = Column"), String("Column")))
    # Mentions: imports, calls, annotations, indented locals, ``==``.
    assert_false(_is_definition(String("from iommi import Column"), String("Column")))
    assert_false(_is_definition(String("x = Column(attr='a')"), String("Column")))
    assert_false(_is_definition(String("    total = 1"), String("total")))
    assert_false(_is_definition(String("Column == other"), String("Column")))
    assert_false(_is_definition(String("type(Column)"), String("Column")))
    assert_false(_is_definition(String("foo.def Column"), String("Column")))
    assert_false(_is_definition(String("* `Field`/`Column`/`Filter` resolve later"),
                         String("Column")))

    # File kinds.
    assert_equal(seed_bucket(seed_priority(String("/p/iommi/table.py"), True)),
                 SEED_DEF_IN_SOURCE)
    assert_equal(seed_bucket(seed_priority(String("/p/iommi/base.py"), False)),
                 SEED_MENTION_IN_SOURCE)
    assert_equal(seed_bucket(seed_priority(String("/p/docs/test_doc_x.py"), True)),
                 SEED_DEF_IN_TEST)
    assert_equal(seed_bucket(seed_priority(String("/p/iommi/table__tests.py"), True)),
                 SEED_DEF_IN_TEST)
    assert_equal(seed_bucket(seed_priority(String("/p/tests/helpers.py"), False)),
                 SEED_MENTION_IN_TEST)
    assert_equal(seed_bucket(seed_priority(String("/p/src/Foo.spec.ts"), False)),
                 SEED_MENTION_IN_TEST)
    assert_equal(seed_bucket(seed_priority(String("/p/HISTORY.rst"), False)),
                 SEED_MENTION_IN_PROSE)
    assert_equal(seed_bucket(seed_priority(String("/p/HISTORY.rst"), True)),
                 SEED_DEF_IN_PROSE)
    assert_equal(seed_bucket(seed_priority(String("/p/.gitignore"), False)),
                 SEED_MENTION_IN_PROSE)
    assert_equal(seed_bucket(seed_priority(String("/p/Makefile"), False)),
                 SEED_MENTION_IN_PROSE)
    assert_equal(seed_bucket(seed_priority(String("/p/README.MD"), False)),
                 SEED_MENTION_IN_PROSE)

    # Ordering: definition in source < definition in a test < mention in
    # source < anything in prose (even a definition-shaped example), and
    # the shallower path wins a tie.
    assert_true(seed_priority(String("/p/iommi/table.py"), True)
                < seed_priority(String("/p/docs/test_doc_x.py"), True))
    assert_true(seed_priority(String("/p/docs/test_doc_x.py"), True)
                < seed_priority(String("/p/iommi/base.py"), False))
    assert_true(seed_priority(String("/p/iommi/base.py"), False)
                < seed_priority(String("/p/HISTORY.rst"), True))
    assert_true(seed_priority(String("/p/iommi/table.py"), True)
                < seed_priority(String("/p/examples/examples/iommi.py"), True))


def _iommi_shaped_corpus() -> List[Tuple[String, String]]:
    """The files that made ``Column`` land in the changelog, in miniature:
    a mention in HISTORY.rst and .gitignore, a subclass in a doc test and
    in an example, an import in base.py, and the real class in table.py."""
    var files = List[Tuple[String, String]]()
    files.append((String(".gitignore"), String("docs/Column.rst\n")))
    files.append((String("HISTORY.rst"), String(
        "Changelog\n"
        "\n"
        "* `.from_model()` resolution for `Field`/`Column`/`Filter` is now"
        " deferred to `refine_done()`.\n"
    )))
    files.append((String("docs/test_doc_production_use.py"), String(
        "import iommi\n"
        "\n"
        "def test_subclass():\n"
        "    class Column(iommi.Column):\n"
        "        pass\n"
    )))
    files.append((String("examples/examples/app.py"), String(
        "import iommi\n"
        "\n"
        "class Column(iommi.Column):\n"
        "    pass\n"
    )))
    files.append((String("iommi/base.py"), String(
        "from iommi.table import Column\n"
    )))
    files.append((String("iommi/table.py"), String(
        "from iommi.part import Part\n"
        "\n"
        "\n"
        "class Column(Part):\n"
        "    pass\n"
    )))
    return files^


def test_search_seeds_from_the_definition_not_the_changelog() raises:
    """Whatever order the files are indexed in, ``Column`` is reported at
    ``class Column(Part)`` in iommi/table.py — not at the changelog bullet
    that happens to be first alphabetically, not at the import in
    base.py, and not at the subclass in the doc test or the deeper
    example."""
    var files = _iommi_shaped_corpus()
    var root = _scratch_project(files.copy())
    var forward = List[String]()
    var backward = List[String]()
    for file_index in range(len(files)):
        forward.append(files[file_index][0])
        backward.append(files[len(files) - 1 - file_index][0])
    var orders = List[List[String]]()
    orders.append(forward^)
    orders.append(backward^)
    for order_index in range(len(orders)):
        var index = _built(root, orders[order_index].copy())
        var hit = _hit(index.search(String("Column"), 50), String("Column"))
        assert_equal(hit.path, root + String("/iommi/table.py"))
        assert_equal(hit.line, 4)
        assert_equal(hit.column, 7)
    _rm_rf(root)


def test_a_definition_later_in_the_file_upgrades_the_seed() raises:
    """Within one file the entry starts at the first mention (the import
    on line 1) and moves to the first definition-shaped occurrence; a
    second definition shape further down does not move it again."""
    var files = List[Tuple[String, String]]()
    files.append((String("a.py"), String(
        "from x import Column  # re-export\n"
        "\n"
        "\n"
        "class Column:\n"
        "    pass\n"
        "\n"
        "Column = Column\n"
    )))
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    rels.append(String("a.py"))
    var index = _built(root, rels^)
    var hit = _hit(index.search(String("Column"), 50), String("Column"))
    assert_equal(hit.line, 4)
    assert_equal(hit.column, 7)
    # A name that is only ever mentioned keeps its first occurrence.
    var x = _hit(index.search(String("x"), 50), String("x"))
    assert_equal(len(x.name.as_bytes()), 0)   # too short to index
    var re = _hit(index.search(String("export"), 50), String("export"))
    assert_equal(re.line, 1)
    _rm_rf(root)


def test_seed_ranking_survives_reindex_and_compaction() raises:
    """Re-indexing the definition's file and compacting the blob must
    keep the definition flag with its entry — a dropped flag would
    silently demote the seed back to whichever mention came first."""
    var files = _iommi_shaped_corpus()
    var root = _scratch_project(files.copy())
    var rels = List[String]()
    for ref file in files:
        rels.append(file[0])
    var index = _built(root, rels^)
    # Retire and rebuild every segment from the buffer, twice, so the
    # dead fraction crosses the compaction threshold; then compact.
    for _ in range(2):
        for ref file in files:
            _ = index.reindex_from_text(
                root + String("/") + file[0], file[1],
            )
    index.compact()
    assert_equal(index.dead_bytes, 0)
    var hit = _hit(index.search(String("Column"), 50), String("Column"))
    assert_equal(hit.path, root + String("/iommi/table.py"))
    assert_equal(hit.line, 4)
    _rm_rf(root)


def test_container_members_matching_reads_the_class_body() raises:
    """``Class.member`` queries list the class's own members — fields
    included, which the index's definition test can't see because an
    indented ``name = …`` is usually a local."""
    var python_source = String(
        "class Other:\n"                                    # 0
        "    status = 1\n"                                  # 1
        "\n"                                                # 2
        "class ActionChain(DryftModel):\n"                  # 3
        "    status = CharField(\n"                         # 4
        "        default='not_started',\n"                  # 5
        "    )\n"                                           # 6
        "    status_timestamp: DateTimeField = None\n"      # 7
        "    #: status of the chain\n"                      # 8
        "    @property\n"                                   # 9
        "    def status_label(self):\n"                     # 10
        "        status_local = 3\n"                        # 11
        "    class Meta:\n"                                 # 12
        "        ordering = ['order']\n"                    # 13
        "def status_top():\n"                               # 14
        "    pass\n"                                        # 15
    )
    var got = container_members_matching(
        python_source, 3, String("ActionChain"), String("status"),
    )
    assert_equal(len(got), 3)
    assert_equal(got[0][0], String("status"))
    assert_equal(got[0][1], 5)
    assert_equal(got[0][2], 5)
    assert_equal(got[1][0], String("status_timestamp"))
    assert_equal(got[2][0], String("status_label"))
    assert_equal(got[2][1], 11)
    # Case-insensitive on the member, and nested classes are members.
    var meta = container_members_matching(
        python_source, 3, String("ActionChain"), String("META"),
    )
    assert_equal(len(meta), 1)
    assert_equal(meta[0][0], String("Meta"))
    # The line must open the named container.
    assert_equal(len(container_members_matching(
        python_source, 0, String("ActionChain"), String("status"),
    )), 0)
    # Brace languages, including a brace on its own line.
    var rs = String(
        "pub struct Chain\n{\n    pub status: u8,\n}\n"
        "impl Chain {\n    pub fn status_text(&self) {}\n}\n"
    )
    var f = container_members_matching(rs, 0, String("Chain"), String("stat"))
    assert_equal(len(f), 1)
    assert_equal(f[0][0], String("status"))
    var m = container_members_matching(rs, 4, String("Chain"), String("stat"))
    assert_equal(len(m), 1)
    assert_equal(m[0][0], String("status_text"))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
