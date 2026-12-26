"""Syntax highlighting: TextMate grammars and language specs.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.catalog import catalog_by_language, catalog_by_extension
from turbokod.canvas import Canvas
from turbokod.colors import Attr, STYLE_BOLD, SYN_KEYWORD
from turbokod.editor import Editor
from turbokod.file_io import join_path, write_file
from turbokod.project_targets import python_venv_dir
from turbokod.debug_pane import _extract_path_line_links
from turbokod.doc_store import html_to_text
from turbokod.language_config import (
    LanguageSpec, built_in_servers,
)
from turbokod.language_editor import LanguageEditor
from turbokod.debugger_config import (
    built_in_debuggers, python_debugger_spec_for_venv,
)
from turbokod.highlight import (
    HighlightList, _bundled_grammars, _grammar_path_for_ext,
    GrammarRegistry, Highlight, HighlightCache,
    free_grammar_store, grammar_store_at, new_grammar_store,
    _apply_django_template_overlay, embedded_language_extensions,
    highlight_for_extension, highlight_incremental, highlight_comment_attr,
    highlight_ident_attr, highlight_keyword_attr, highlight_number_attr,
    highlight_operator_attr, highlight_string_attr, sync_highlights,
    template_include_at
)
from turbokod.posix import which
from turbokod.grammar_install import (
    built_in_downloadable_grammars, grammar_install_command, user_grammar_path,
    user_grammar_path_for_ext,
)
from turbokod.project_grammars import GrammarOverride
from turbokod.onig import OnigRegex, onig_global_init, onig_tracked_count
from turbokod.tm_grammar import load_grammar_from_file, load_grammar_from_string
from turbokod.tm_tokenizer import (
    _pack_groups, _scope_attr_in_chain, _substitute_backrefs, _unpack_groups,
    tokenize_with_grammar,
)
from turbokod.geometry import Rect

from turbokod.string_utils import string_list

from support import (
    _sorted_highlights, _key, _temp_path, _test_home, setup_test_env,
)


def test_grammar_install_command_targets_user_config() raises:
    """The shell command must mkdir the per-language dir and curl the
    grammar JSON to the path the highlighter probes
    (``user_grammar_path_for_ext``). Verified by string-match because
    the runner is a shell pipeline; the alternative is end-to-end with
    a fake server, which adds infrastructure with no payoff."""
    var specs = built_in_downloadable_grammars()
    var index = catalog_by_language(specs, String("elm"))
    assert_true(index >= 0)
    var url = specs[index].url
    var cmd = grammar_install_command(String("elm"), url)
    var dir = _test_home() + String("/.config/turbokod/languages/elm")
    var dest = dir + String("/elm.tmLanguage.json")
    assert_equal(user_grammar_path(String("elm")), dest)
    # Fetched to ``.part`` and moved into place only once complete.
    assert_equal(
        cmd,
        String("set -e; mkdir -p '") + dir + String("'; curl -fsSL -o '")
        + dest + String(".part' '") + url + String("'; mv -f '") + dest
        + String(".part' '") + dest + String("'"),
    )


def test_django_grammar_is_in_downloadable_catalog() raises:
    """The Django HTML grammar is shipped as a downloadable, not as an
    auto-binding for ``.html`` — its ``file_types`` list is empty so a
    Django-less project's ``.html`` files don't get hijacked. Users opt
    in per-project via ``.turbokod/grammars.json``."""
    var specs = built_in_downloadable_grammars()
    var index = catalog_by_language(
        specs, String("django-html"),
    )
    assert_true(index >= 0)
    assert_equal(specs[index].language_id, String("django-html"))
    assert_equal(len(specs[index].file_types), 0)
    # No ext should resolve to this grammar via the auto-binding lookup.
    assert_equal(
        catalog_by_extension(specs, String("html")),
        -1,
    )


def test_grammar_registry_override_routes_to_alternate_grammar() raises:
    """End-to-end: with an override mapping ``.html`` → ``python``, a
    buffer of Python source opened as ``.html`` tokenizes through the
    Python grammar — i.e. the override actually changes which grammar
    runs, not just which path string we hand back.

    Comparing against the same buffer tokenized as ``.py`` makes the
    intent explicit: the two highlight lists must match span-for-span.
    """
    var lines = List[String]()
    lines.append(String("def greet(name):"))
    lines.append(String("    return name"))

    # Baseline: tokenize as Python directly.
    var python_registry = GrammarRegistry()
    var python_cache = HighlightCache()
    var python_highlights = highlight_incremental(
        String("py"), lines, 0, python_registry, python_cache,
    )
    assert_true(len(python_highlights) > 0)

    # Same buffer, opened as ``.html`` but with the override pointing
    # ``html`` at the python grammar.
    var overrides = List[GrammarOverride]()
    overrides.append(GrammarOverride(String("html"), String("python")))
    var html_registry = GrammarRegistry()
    html_registry.set_overrides(overrides^)
    var html_cache = HighlightCache()
    var html_highlights = highlight_incremental(
        String("html"), lines, 0, html_registry, html_cache,
    )
    assert_equal(len(html_highlights), len(python_highlights))
    for highlight_index in range(len(html_highlights)):
        assert_equal(html_highlights[highlight_index].row, python_highlights[highlight_index].row)
        assert_equal(html_highlights[highlight_index].col_start, python_highlights[highlight_index].col_start)
        assert_equal(html_highlights[highlight_index].col_end, python_highlights[highlight_index].col_end)

    # Sanity check: without the override, ``.html`` should *not* match
    # the python highlights (the html grammar produces a very different
    # token shape, or none at all, for this input).
    var plain_html_registry = GrammarRegistry()
    var plain_html_cache = HighlightCache()
    var plain_html_highlights = highlight_incremental(
        String("html"), lines, 0, plain_html_registry, plain_html_cache,
    )
    var matches_python = False
    if len(plain_html_highlights) == len(python_highlights):
        matches_python = True
        for highlight_index in range(len(plain_html_highlights)):
            if (plain_html_highlights[highlight_index].row != python_highlights[highlight_index].row
                    or plain_html_highlights[highlight_index].col_start != python_highlights[highlight_index].col_start
                    or plain_html_highlights[highlight_index].col_end != python_highlights[highlight_index].col_end):
                matches_python = False
                break
    assert_false(matches_python)


def test_highlight_for_extension_does_not_strand_its_grammar() raises:
    """The uncached convenience entry point must not leak a grammar.

    It used to be a separate implementation that loaded a grammar,
    tokenized, and dropped it — which reclaims nothing, because libonig's
    allocations are owned by the shim's registry rather than by Mojo. A
    TypeScript buffer cost ~500 handles per call, and a buffer carrying a
    ``# language=html`` injection marker ~900 (the injection pass built a
    second throwaway registry). It's now a wrapper around
    ``highlight_incremental`` with a private registry it releases.
    """
    onig_global_init()
    var ts = List[String]()
    ts.append(String("interface Foo { bar: string }"))
    ts.append(String("const x: Foo = { bar: 'hi' };"))
    # Warm: the first call also initializes process-wide libonig state.
    assert_true(len(highlight_for_extension(String("ts"), ts)) > 0)
    var live = onig_tracked_count()
    for _ in range(3):
        assert_true(len(highlight_for_extension(String("ts"), ts)) > 0)
    assert_equal(onig_tracked_count(), live)

    # The injection path compiles a *second* grammar; it must go back too.
    var injected = List[String]()
    injected.append(String("# language=html"))
    injected.append(String('page = "<div class=\'x\'>hi</div>"'))
    _ = highlight_for_extension(String("py"), injected)
    var live2 = onig_tracked_count()
    for _ in range(3):
        _ = highlight_for_extension(String("py"), injected)
    assert_equal(onig_tracked_count(), live2)


def test_grammar_registry_release_frees_and_leaves_the_engine_usable() raises:
    """``release`` is the one way compiled grammars give memory back, and
    the reason it can exist at all is that the shim frees a handle only
    if it's still registered — so an aliasing copy releasing again is a
    no-op rather than a double free.

    Two earlier attempts at reclaiming these handles (``ArcPointer``
    refcounting, then a manual heap refcount, both from a destructor)
    hung or corrupted the heap, and the symptom was always in the *next*
    compile. So the assertion that matters here isn't that the registry
    emptied — it's that tokenizing through a freshly loaded grammar after
    the frees still produces the same highlights it did before them."""
    var lines = List[String]()
    lines.append(String("def greet(name):"))
    lines.append(String("    return name"))

    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var live_at_start = onig_tracked_count()
    var before = highlight_incremental(
        String("py"), lines, 0, registry, cache,
    )
    assert_true(len(before) > 0)
    assert_true(registry.count() > 0)
    # Loading the grammar compiled handles the shim is now tracking.
    assert_true(onig_tracked_count() > live_at_start)

    registry.release()
    assert_equal(registry.count(), 0)
    # And every one of them came back. This is the assertion that matters:
    # RSS can't see it (a freed block stays resident) and the whole point
    # of ``release`` is that the count returns to its floor.
    assert_equal(onig_tracked_count(), live_at_start)
    # Releasing twice must be harmless (the second pass finds nothing
    # registered), and so must a release of a registry that never loaded.
    registry.release()
    var never_loaded = GrammarRegistry()
    never_loaded.release()

    # Compile + tokenize again after the frees: same grammar, same input,
    # same answer.
    var after_registry = GrammarRegistry()
    var after_cache = HighlightCache()
    var after = highlight_incremental(
        String("py"), lines, 0, after_registry, after_cache,
    )
    assert_equal(len(after), len(before))
    for after_line_index in range(len(after)):
        assert_equal(after[after_line_index].row, before[after_line_index].row)
        assert_equal(after[after_line_index].col_start, before[after_line_index].col_start)
        assert_equal(after[after_line_index].col_end, before[after_line_index].col_end)
        assert_equal(after[after_line_index].attr.fg, before[after_line_index].attr.fg)


def test_released_regex_reports_no_match() raises:
    """A released ``OnigRegex`` answers "no match" instead of
    dereferencing a freed ``regex_t``. Belt-and-braces: the contract is
    that nothing uses a handle after release, and this is what happens
    when something does anyway."""
    onig_global_init()
    var regex = OnigRegex(String("wor"))
    var hay = String("hello world")
    var m = regex.search(hay)
    assert_true(Bool(m))
    assert_equal(m.value().start, 6)
    regex.release()
    assert_false(Bool(regex.search(hay)))
    # Idempotent, including through a copy that aliases the same handles.
    var aliased = regex
    aliased.release()
    regex.release()
    assert_false(Bool(aliased.search(hay)))
    # And the engine still works afterwards.
    var fresh = OnigRegex(String("hell"))
    assert_true(Bool(fresh.search(hay)))
    assert_equal(fresh.search(hay).value().start, 0)


def test_grammar_registry_keeps_grammars_across_set_overrides() raises:
    """``set_overrides`` must *not* drop the compiled grammars.

    Nothing frees a compiled grammar's libonig handles (``OnigRegex`` has
    no destructor), so evicting one doesn't reclaim memory — it just
    guarantees the next paint pays for a second copy that lives until the
    process exits. ``set_overrides`` runs on every project open and
    close, which made that ~8 MB per switch with a TypeScript buffer
    open. The mapping change is picked up by the *cache key* instead
    (see the override-routing test above), so eviction was never what
    made overrides work."""
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var lines = List[String]()
    lines.append(String("def f(): pass"))
    var _ = highlight_incremental(
        String("py"), lines, 0, registry, cache,
    )
    var loaded = registry.count()
    assert_true(loaded > 0)
    registry.set_overrides(List[GrammarOverride]())
    assert_equal(registry.count(), loaded)


def test_grammar_registry_override_change_reresolves_without_eviction() raises:
    """Adding an override mid-session changes which grammar a buffer
    tokenizes through, with the previously-loaded grammars still cached.

    This is the invariant the old cache-clearing was standing in for:
    ``cache_key`` is the override's ``language_id`` when an override
    fires and the bare extension otherwise, so a changed mapping resolves
    to a *different* key, misses, and loads — while every other
    language's compiled patterns stay put."""
    var lines = List[String]()
    lines.append(String("def greet(name):"))
    lines.append(String("    return name"))
    var registry = GrammarRegistry()

    # Tokenize as ``.html`` with no override — caches the html grammar.
    var html_cache = HighlightCache()
    var _ = highlight_incremental(
        String("html"), lines, 0, registry, html_cache,
    )
    var before = registry.count()
    assert_true(before > 0)

    # Point ``html`` at the python grammar and re-tokenize the same
    # buffer: the spans must now match a direct python tokenization.
    var overrides = List[GrammarOverride]()
    overrides.append(GrammarOverride(String("html"), String("python")))
    registry.set_overrides(overrides^)
    var after_cache = HighlightCache()
    var after_highlights = highlight_incremental(
        String("html"), lines, 0, registry, after_cache,
    )
    var python_registry = GrammarRegistry()
    var python_cache = HighlightCache()
    var python_highlights = highlight_incremental(
        String("py"), lines, 0, python_registry, python_cache,
    )
    assert_true(len(python_highlights) > 0)
    assert_equal(len(after_highlights), len(python_highlights))
    for highlight_index in range(len(after_highlights)):
        assert_equal(after_highlights[highlight_index].row, python_highlights[highlight_index].row)
        assert_equal(after_highlights[highlight_index].col_start, python_highlights[highlight_index].col_start)
        assert_equal(after_highlights[highlight_index].col_end, python_highlights[highlight_index].col_end)
    # The html grammar it had already compiled is still cached.
    assert_true(registry.count() > before)


def test_language_catalog_carries_comment_tokens() raises:
    """Helix's ``languages.toml`` defines ``comment-token`` per language;
    the refresh script lifts it into ``languages.json`` and the loader
    populates ``LanguageSpec.comment_token``. This is what drives the
    Cmd+/ binding so the right marker is used per file type."""
    var specs = built_in_servers()
    var py_index = catalog_by_language(specs, String("python"))
    assert_true(py_index >= 0)
    assert_equal(specs[py_index].comment_token, String("#"))
    var rs_index = catalog_by_language(specs, String("rust"))
    assert_true(rs_index >= 0)
    assert_equal(specs[rs_index].comment_token, String("//"))
    # SQL has no language server in Helix, so it isn't in the catalog;
    # Lua is the ``--`` example.
    var lua_index = catalog_by_language(specs, String("lua"))
    assert_true(lua_index >= 0)
    assert_equal(specs[lua_index].comment_token, String("--"))


def test_language_editor_save_emits_override() raises:
    """``value()`` after Save surfaces the fields verbatim — language id,
    file types — and each server line split back into an argv; a blank
    server line is dropped."""
    var ed = LanguageEditor()
    var argvs = List[String]()
    argvs.append(String("foo --bar baz"))
    ed.open(String("xyzlang"), List[String](), argvs^, False)
    assert_equal(ed.command, String("foo --bar baz"))
    ed.ui_set(String("file_types"), String("xyz xy"))
    ed.ui_act(String("add"))
    assert_equal(ed.selected, 1)
    ed.ui_set(String("command"), String("other --quiet"))
    ed.ui_act(String("add"))   # left blank
    ed.ui_act(String("save"))
    assert_true(ed.submitted)
    var out = ed.value()
    assert_equal(out.language_id, String("xyzlang"))
    assert_equal(len(out.file_types), 2)
    assert_equal(len(out.argvs), 2)
    assert_equal(len(out.argvs[0]), 3)
    assert_equal(out.argvs[0][0], String("foo"))
    assert_equal(out.argvs[1][0], String("other"))


def test_language_editor_built_in_keeps_its_id() raises:
    """A built-in language's id and file types are read-only."""
    var ed = LanguageEditor()
    ed.open(String("python"), [String("py")], List[String](), True)
    ed.ui_set(String("language_id"), String("snake"))
    ed.ui_set(String("file_types"), String("snk"))
    assert_equal(ed.language_id, String("python"))
    assert_equal(ed.file_types, String("py"))


def test_language_editor_move_candidate_reorders() raises:
    """Move Up / Down swap the selected server with its neighbor, keeping
    the selection on it; past either end it's a no-op."""
    var ed = LanguageEditor()
    var argvs = List[String]()
    argvs.append(String("a"))
    argvs.append(String("b"))
    argvs.append(String("c"))
    ed.open(String("xyzlang"), List[String](), argvs^, False)
    ed.ui_set(String("servers"), String("0"))
    ed.ui_act(String("down"))
    assert_equal(ed.candidates[0], String("b"))
    assert_equal(ed.candidates[1], String("a"))
    assert_equal(ed.selected, 1)
    ed.ui_set(String("servers"), String("2"))
    assert_equal(ed.command, String("c"))
    ed.ui_act(String("down"))
    assert_equal(ed.selected, 2)
    assert_equal(ed.candidates[2], String("c"))


def test_template_include_at_extracts_quoted_path() raises:
    """Cmd+click on the filename inside a Django/Jinja template tag returns
    the quoted path; a click outside any tag-string returns empty."""
    var include_line = String('{% include "core/offer/side_block.html" %}')
    # Column 12 is on the 'c' of the quoted path; anywhere inside works.
    assert_equal(
        template_include_at(include_line, 12), String("core/offer/side_block.html")
    )
    assert_equal(
        template_include_at(include_line, 25), String("core/offer/side_block.html")
    )
    # On the opening brace / bare tag body (not the string) → empty.
    assert_equal(template_include_at(include_line, 0), String(""))
    assert_equal(template_include_at(include_line, 2), String(""))
    # Single quotes and other tags work too.
    assert_equal(
        template_include_at(String("{% extends 'base.html' %}"), 13),
        String("base.html"),
    )
    # Quoted string inside a ``{{ }}`` expression.
    assert_equal(
        template_include_at(String('{{ foo|default:"x.html" }}'), 17),
        String("x.html"),
    )
    # A quoted string that is *not* inside a template tag is ignored.
    assert_equal(
        template_include_at(String('include "core/x.html"'), 12), String("")
    )
    # {% static ... %} works the same as include.
    assert_equal(
        template_include_at(
            String("{% static 'styles/external/index.css' %}"), 20
        ),
        String("styles/external/index.css"),
    )
    # A missing/unmatched closing quote must NOT drag the tag close (``%}``)
    # or trailing whitespace into the path (regression: opened ``index.css
    # %}`` as a filename).
    assert_equal(
        template_include_at(
            String("{% static 'styles/external/index.css %}"), 20
        ),
        String("styles/external/index.css"),
    )


def test_highlight_for_extension_recognizes_mojo() raises:
    """``fn``/``var`` are keywords, ``"hello"`` is a string, ``# note`` is a
    comment, ``42`` is a number — each gets its own attr."""
    var lines = string_list(
        String("fn main() raises:"),
        String("    var s = \"hello\"  # note"),
        String("    var n = 42"),
    )
    var highlights = highlight_for_extension(String("mojo"), lines)
    var saw_keyword_fn = False
    var saw_keyword_var = False
    var saw_keyword_raises = False
    var saw_string = False
    var saw_comment = False
    var saw_number = False
    for ref highlight in highlights:
        var kind_attr = highlight.attr
        if highlight.row == 0 and highlight.col_start == 0 and highlight.col_end == 2 \
                and kind_attr == highlight_keyword_attr():
            saw_keyword_fn = True
        if highlight.row == 0 and kind_attr == highlight_keyword_attr() \
                and highlight.col_start == 10 and highlight.col_end == 16:
            saw_keyword_raises = True
        if highlight.row == 1 and highlight.col_start == 4 and highlight.col_end == 7 \
                and kind_attr == highlight_keyword_attr():
            saw_keyword_var = True
        if highlight.row == 1 and kind_attr == highlight_string_attr():
            saw_string = True
        if highlight.row == 1 and kind_attr == highlight_comment_attr():
            saw_comment = True
        if highlight.row == 2 and kind_attr == highlight_number_attr():
            saw_number = True
    assert_true(saw_keyword_fn)
    assert_true(saw_keyword_var)
    assert_true(saw_keyword_raises)
    assert_true(saw_string)
    assert_true(saw_comment)
    assert_true(saw_number)


def test_highlight_triple_quoted_string_spans_lines() raises:
    """Multi-line triple-quoted strings keep highlight state across rows.
    A docstring (triple-quoted string at statement position) is painted
    with the comment attr; an inline triple-quoted string keeps the
    string attr."""
    var lines = string_list(
        String("\"\"\"docstring start"),
        String("middle line"),
        String("end of docstring\"\"\""),
        String("def f(): pass"),
    )
    var highlights = highlight_for_extension(String("py"), lines)
    var have_row_0 = False
    var have_row_1 = False
    var have_row_2 = False
    for ref highlight in highlights:
        if highlight.attr == highlight_comment_attr():
            if highlight.row == 0: have_row_0 = True
            if highlight.row == 1: have_row_1 = True
            if highlight.row == 2: have_row_2 = True
    assert_true(have_row_0)
    assert_true(have_row_1)
    assert_true(have_row_2)
    # Row 3 (``def f(): pass``) must come back to plain code: ``def`` is
    # a keyword. The previous version of this test used ``var x = 1``,
    # left over from when Python and Mojo shared a bespoke tokenizer
    # that recognized both keyword sets — Python's grammar (rightly)
    # has no notion of ``var``, so that line produced no keyword
    # highlights and silently broke the docstring-close check.
    var saw_kw = False
    for ref highlight in highlights:
        if highlight.row == 3 and highlight.attr == highlight_keyword_attr():
            saw_kw = True
    assert_true(saw_kw)

    # Inline triple-quoted string: not at statement position, stays a string.
    var inline = string_list(String("s = \"\"\"hi\"\"\""))
    var inline_highlights = highlight_for_extension(String("py"), inline)
    var saw_inline_string = False
    for ref highlight in inline_highlights:
        if highlight.attr == highlight_string_attr():
            saw_inline_string = True
    assert_true(saw_inline_string)


def test_highlight_triple_quoted_string_with_escaped_quotes() raises:
    """Three escaped quotes followed by three real ones close a
    triple-quoted string on the *real* quotes. Without an escape rule
    inside the triple string, the end regex matched the last escaped
    quote plus two real ones, closed one quote early, and the stray
    quote opened a single-line string that ran to end of file."""
    var lines = string_list(
        String("P = \"\"\"Your request:"),
        String("\\\"\\\"\\\""),
        String("{x}"),
        String("\\\"\\\"\\\"\"\"\""),
        String(""),
        String("def f(): pass"),
        String("s = \"unterminated"),
        String("def g(): pass"),
    )
    var highlights = highlight_for_extension(String("py"), lines)
    var saw_def_5 = False
    var saw_def_7 = False
    for ref highlight in highlights:
        if highlight.row == 5 or highlight.row == 7:
            assert_true(highlight.attr != highlight_string_attr())
        if highlight.attr == highlight_keyword_attr():
            if highlight.row == 5: saw_def_5 = True
            if highlight.row == 7: saw_def_7 = True
    assert_true(saw_def_5)
    assert_true(saw_def_7)


def test_highlight_unknown_extension_returns_empty() raises:
    var lines = string_list(String("fn main():"), String("  pass"))
    var highlights = highlight_for_extension(String("txt"), lines)
    assert_equal(len(highlights), 0)


def test_highlight_generic_zig_keywords_strings_comments() raises:
    """The generic registry-driven tokenizer paints C-family files with
    the same attr palette as the Mojo/Python path: a ``var`` keyword,
    ``"hi"`` string, ``// note`` line comment, ``42`` number. Routed
    through ``.zig`` (Zig is still on the generic path — no bundled
    TextMate grammar) so this test stays focused on the generic
    tokenizer, not the TextMate runtime."""
    var lines = string_list(
        String("fn main() {"),
        String("    var s = \"hi\"  // note"),
        String("    var n = 42"),
        String("}"),
    )
    var highlights = highlight_for_extension(String("zig"), lines)
    var saw_var_kw = False
    var saw_string = False
    var saw_comment = False
    var saw_number = False
    for ref highlight in highlights:
        if highlight.row == 1 and highlight.col_start == 4 and highlight.col_end == 7 \
                and highlight.attr == highlight_keyword_attr():
            saw_var_kw = True
        if highlight.row == 1 and highlight.attr == highlight_string_attr():
            saw_string = True
        if highlight.row == 1 and highlight.attr == highlight_comment_attr():
            saw_comment = True
        if highlight.row == 2 and highlight.attr == highlight_number_attr():
            saw_number = True
    assert_true(saw_var_kw)
    assert_true(saw_string)
    assert_true(saw_comment)
    assert_true(saw_number)


def test_highlight_generic_kotlin_block_comment_spans_lines() raises:
    """A ``/* ... */`` block comment that opens on one row and closes on
    a later row keeps every row in between painted as comment. State is
    threaded through ``_highlight_generic``. Routed through ``.kt``
    (Kotlin: a C-family language with ``/* ... */`` and no bundled
    TextMate grammar) to keep this test on the generic path."""
    var lines = string_list(
        String("/* opening line"),
        String("middle line"),
        String("end */ var x = 1"),
    )
    var highlights = highlight_for_extension(String("kt"), lines)
    var have_0 = False
    var have_1 = False
    var have_2 = False
    for ref highlight in highlights:
        if highlight.attr == highlight_comment_attr():
            if highlight.row == 0: have_0 = True
            if highlight.row == 1: have_1 = True
            if highlight.row == 2: have_2 = True
    assert_true(have_0)
    assert_true(have_1)
    assert_true(have_2)
    # Past the closing ``*/`` the tokenizer must be back to normal: ``var``
    # comes back as a keyword and ``1`` as a number.
    var saw_var = False
    var saw_number = False
    for ref highlight in highlights:
        if highlight.row == 2 and highlight.attr == highlight_keyword_attr():
            saw_var = True
        if highlight.row == 2 and highlight.attr == highlight_number_attr():
            saw_number = True
    assert_true(saw_var)
    assert_true(saw_number)


def test_onig_basic_search() raises:
    """Sanity-check the libonig FFI: compile a regex and find a match.
    This is the foundation the TextMate-grammar highlighter will sit
    on top of — if it breaks we want a clear test failure, not a
    cryptic crash inside the grammar runtime."""
    onig_global_init()
    var regex = OnigRegex(String("hel+o"))
    var m = regex.search(String("say hellllo world"))
    var got = False
    if m:
        got = True
        assert_equal(m.value().start, 4)
        assert_equal(m.value().end, 11)
    assert_true(got)


def test_onig_no_match_returns_none() raises:
    """The Optional API surfaces no-match as ``None`` (not as a
    sentinel match with ``start < 0``), matching the rest of the
    codebase's error idioms."""
    onig_global_init()
    var regex = OnigRegex(String("xyz+"))
    var m = regex.search(String("abc def"))
    var got = False
    if m:
        got = True
    assert_true(not got)


def test_onig_search_at_offset() raises:
    """``search_at(start)`` skips the first match if it falls before
    ``start`` — this is what the grammar runtime needs for ``\\G``
    continuation in ``begin``/``while`` rules."""
    onig_global_init()
    var regex = OnigRegex(String("ab"))
    var hay = String("abXYZab")
    var first = regex.search(hay)
    var first_ok = False
    if first:
        first_ok = True
        assert_equal(first.value().start, 0)
    assert_true(first_ok)
    var second = regex.search_at(hay, 1)
    var second_ok = False
    if second:
        second_ok = True
        assert_equal(second.value().start, 5)
    assert_true(second_ok)


def test_textmate_rust_grammar_paints_keywords_and_strings() raises:
    """Loading the bundled Rust TextMate grammar and tokenizing a
    small snippet produces keyword / string / comment / number
    highlights at the expected scopes. This is the integration test
    that proves the JSON loader, the regex FFI, the tokenizer, and
    the scope→Attr mapping all line up.

    We assert presence (at least one of each kind) rather than exact
    span offsets — those will shift as the bundled grammar grows.
    """
    var lines = string_list(
        String("fn main() {"),
        String("    let s = \"hi\";  // note"),
        String("    let n = 42;"),
        String("}"),
    )
    var highlights = _grammar_highlights(String("rs"), lines)
    var saw_keyword = False
    var saw_string = False
    var saw_comment = False
    var saw_number = False
    for ref highlight in highlights:
        var a = highlight.attr
        if a == highlight_keyword_attr():
            saw_keyword = True
        if a == highlight_string_attr():
            saw_string = True
        if a == highlight_comment_attr():
            saw_comment = True
        if a == highlight_number_attr():
            saw_number = True
    assert_true(saw_keyword)
    assert_true(saw_string)
    assert_true(saw_comment)
    assert_true(saw_number)


def test_textmate_brackets_paint_as_operators() raises:
    """``()`` / ``[]`` / ``{}`` must be painted with the operator attr
    in TextMate-tokenized files. The bundled (hand-rolled) Python grammar doesn't
    tag brackets at all, so without the post-pass they fall through
    uncolored — the bug this test guards against.

    We assert positively (each bracket has an operator highlight) and
    negatively (a bracket inside a string keeps the string color, not
    the operator color)."""
    var lines = string_list(
        String("def f(a, b): return a + [1, 2, 3][0]"),
        String("s = \"(not an operator)\""),
    )
    var highlights = highlight_for_extension(String("py"), lines)
    var op_attr = highlight_operator_attr()
    var str_attr = highlight_string_attr()
    var line0 = lines[0]
    var line0_bytes = line0.as_bytes()
    # Every bracket on row 0 outside any string scope: ``(``, ``)``,
    # ``[`` (after ``+``), ``]``, ``[`` (the index), ``]`` (the index).
    # Last-writer wins (mirrors how the editor paints overlapping
    # highlights) so we walk all matches and keep the latest.
    for offset in range(len(line0_bytes)):
        var c = Int(line0_bytes[offset])
        if c != 0x28 and c != 0x29 and c != 0x5B and c != 0x5D \
                and c != 0x7B and c != 0x7D:
            continue
        var got = Attr(0, 0)
        var found = False
        for hi in range(len(highlights)):
            var h = highlights[hi]
            if h.row == 0 and h.col_start <= offset and offset < h.col_end:
                got = h.attr
                found = True
        assert_true(found)
        assert_true(got == op_attr)

    # Row 1 has ``"(not an operator)"`` — the parens are inside the
    # string scope and should keep the string color (we don't
    # overpaint inside strings).
    var line1 = lines[1]
    var line1_bytes = line1.as_bytes()
    for offset in range(len(line1_bytes)):
        var c = Int(line1_bytes[offset])
        if c != 0x28 and c != 0x29:
            continue
        var got = Attr(0, 0)
        var found = False
        for hi in range(len(highlights)):
            var h = highlights[hi]
            if h.row == 1 and h.col_start <= offset and offset < h.col_end:
                got = h.attr
                found = True
        assert_true(found)
        assert_true(got == str_attr)


def test_registries_sharing_a_store_compile_a_grammar_once() raises:
    """Two windows' registries on the process-wide store: the second
    finds the grammar the first compiled, and one window closing
    (``release``) leaves it usable for the other."""
    var lines = List[String]()
    lines.append(String("def f(): pass"))
    var store = new_grammar_store()
    var a = GrammarRegistry()
    a.share(store)
    var b = GrammarRegistry()
    b.share(store)
    var cache_a = HighlightCache()
    var first = highlight_incremental(String("py"), lines, 0, a, cache_a)
    assert_true(len(first) > 0)
    var live = onig_tracked_count()
    var cache_b = HighlightCache()
    var second = highlight_incremental(String("py"), lines, 0, b, cache_b)
    assert_equal(len(second), len(first))
    assert_equal(onig_tracked_count(), live)
    assert_equal(b.count(), a.count())
    a.release()
    assert_equal(onig_tracked_count(), live)
    var cache_c = HighlightCache()
    var third = highlight_incremental(String("py"), lines, 0, b, cache_c)
    assert_equal(len(third), len(first))
    grammar_store_at(store)[].release()
    free_grammar_store(store)


def test_highlight_list_stores_a_span_past_64k_as_pieces() raises:
    """A stored highlight keeps its width in 16 bits. One token wider than
    that (a string in a minified line) goes in as consecutive pieces that
    cover the same bytes in the same color; an empty span stays one."""
    var keyword_attr = highlight_keyword_attr()
    var highlights = HighlightList()
    highlights.append(Highlight(2, 1, 70000, keyword_attr))
    highlights.append(Highlight(3, 5, 5, keyword_attr))
    assert_equal(len(highlights), 3)
    assert_equal(highlights[0].col_start, 1)
    assert_equal(highlights[0].col_end, 65536)
    assert_equal(highlights[1].col_start, 65536)
    assert_equal(highlights[1].col_end, 70000)
    assert_true(highlights[0].row == 2 and highlights[1].row == 2)
    assert_true(highlights[0].attr == keyword_attr and highlights[1].attr == keyword_attr)
    assert_equal(highlights[2].col_start, 5)
    assert_equal(highlights[2].col_end, 5)
    assert_true(highlights.copy().same_as(highlights))


def test_highlight_list_round_trips_and_splices() raises:
    """The compact store gives back exactly the highlights put in, keeps
    each distinct attribute once, and ``extend`` takes a row range from a
    list with a different attribute table."""
    var keyword_attr = highlight_keyword_attr()
    var st = highlight_string_attr()
    var comment_attr = highlight_comment_attr()
    var a = HighlightList()
    a.append(Highlight(0, 0, 3, keyword_attr))
    a.append(Highlight(0, 4, 9, st))
    a.append(Highlight(2, 1, 700, keyword_attr))
    a.append(Highlight(5, 0, 2, st))
    assert_equal(len(a), 4)
    assert_equal(len(a.attrs), 2)
    assert_equal(a[2].row, 2)
    assert_equal(a[2].col_start, 1)
    assert_equal(a[2].col_end, 700)
    assert_true(a[2].attr == keyword_attr)
    assert_true(a[1].attr == st)
    assert_equal(a.row(3), 5)
    var plain = a.to_list()
    assert_equal(len(plain), 4)
    assert_true(HighlightList.from_list(plain).same_as(a))
    assert_true(a.copy().same_as(a))
    # ``b`` numbers its attributes differently: comment first, then keyword.
    var b = HighlightList()
    b.append(Highlight(1, 0, 1, comment_attr))
    b.append(Highlight(3, 0, 1, keyword_attr))
    var out = HighlightList()
    out.extend(a, 0, 2)
    out.extend(b)
    out.extend(a, 5)
    assert_equal(len(out), 5)
    assert_true(out[0].attr == keyword_attr and out[0].row == 0)
    assert_true(out[1].attr == st and out[1].row == 0)
    assert_true(out[2].attr == comment_attr and out[2].row == 1)
    assert_true(out[3].attr == keyword_attr and out[3].row == 3)
    assert_true(out[4].attr == st and out[4].row == 5)
    assert_false(out.same_as(a))
    # Same positions, another attribute: not the same.
    var c = a.copy()
    c.clear()
    c.append(Highlight(0, 0, 3, comment_attr))
    var d = HighlightList()
    d.append(Highlight(0, 0, 3, keyword_attr))
    assert_false(c.same_as(d))
    assert_equal(len(c.attrs), 1)


def _assert_same_highlights(got: List[Highlight], want: List[Highlight]) raises:
    """``got`` and ``want`` hold the same spans in the same colors, up to
    emission order (both sorted by ``_sorted_highlights``)."""
    var a = _sorted_highlights(got)
    var b = _sorted_highlights(want)
    assert_equal(len(a), len(b))
    for highlight_index in range(len(a)):
        assert_equal(a[highlight_index].row, b[highlight_index].row)
        assert_equal(a[highlight_index].col_start, b[highlight_index].col_start)
        assert_equal(a[highlight_index].col_end, b[highlight_index].col_end)
        assert_true(a[highlight_index].attr == b[highlight_index].attr)


def test_sync_highlights_keeps_one_copy_of_the_buffers_highlights() raises:
    """An editor's highlight list doubles as the tokenizer's cached one
    (no second copy in the cache), and an edit still splices into it: the
    result matches a full pass. A list the caller replaced in between is
    rebuilt rather than spliced into."""
    var lines = List[String]()
    lines.append(String("fn main() {"))
    lines.append(String("    let s = \"hello\";"))
    lines.append(String("    let n = 42;"))
    lines.append(String("}"))
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var highlights = HighlightList()
    sync_highlights(String("rs"), lines, 0, registry, cache, highlights)
    assert_true(len(highlights) > 0)
    assert_equal(len(cache.highlights), 0)
    assert_equal(cache.lent_len, len(highlights))
    lines[2] = String("    let n = 42; // note")
    sync_highlights(String("rs"), lines, 2, registry, cache, highlights)
    assert_equal(len(cache.highlights), 0)
    _assert_same_highlights(
        highlights.to_list(), highlight_for_extension(String("rs"), lines),
    )
    highlights = HighlightList()
    lines[3] = String("} // end")
    sync_highlights(String("rs"), lines, 3, registry, cache, highlights)
    _assert_same_highlights(
        highlights.to_list(), highlight_for_extension(String("rs"), lines),
    )
    registry.release()


def test_sync_highlights_with_an_injection_keeps_the_grammar_output() raises:
    """With a ``language=`` marker the overlay changes the caller's list,
    so the cache keeps the grammar's own output to splice into; an edit
    elsewhere still matches a full pass."""
    var lines = List[String]()
    lines.append(String("a = 1"))
    lines.append(String("# language=html"))
    lines.append(String("x = \"<b>hi</b>\""))
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var highlights = HighlightList()
    sync_highlights(String("py"), lines, 0, registry, cache, highlights)
    assert_equal(cache.lent_len, -1)
    assert_true(len(cache.highlights) > 0)
    lines[0] = String("a = 12  # note")
    sync_highlights(String("py"), lines, 0, registry, cache, highlights)
    _assert_same_highlights(
        highlights.to_list(), highlight_for_extension(String("py"), lines),
    )
    registry.release()


def test_sync_highlights_lends_when_a_marker_injects_nothing() raises:
    """A file that only mentions ``language=`` (prose in a comment, no
    string after it) comes out of the overlay pass unchanged, so its
    highlights are held once like any other file's — and an edit still
    splices into the lent list."""
    var lines = List[String]()
    lines.append(String("a = 1"))
    lines.append(String("# set language=html to inject"))
    lines.append(String("b = 2"))
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var highlights = HighlightList()
    sync_highlights(String("py"), lines, 0, registry, cache, highlights)
    assert_true(len(highlights) > 0)
    assert_equal(len(cache.highlights), 0)
    assert_equal(cache.lent_len, len(highlights))
    lines[2] = String("b = 22  # note")
    sync_highlights(String("py"), lines, 2, registry, cache, highlights)
    assert_equal(len(cache.highlights), 0)
    _assert_same_highlights(
        highlights.to_list(), highlight_for_extension(String("py"), lines),
    )
    registry.release()


def test_textmate_incremental_matches_full_retokenize() raises:
    """The incremental tokenizer must match a full re-run for the same buffer + dirty-row hint.

    We exercise both shapes of edit:

    * a token-level change (adding a comment to one line) — tokenizer
      state at end of the line is unchanged, early-exit fires
      immediately.
    * a scope-changing change (opening a block comment that doesn't
      close on the same line) — tokenizer state changes, and the
      incremental path keeps re-tokenizing until either the state
      rejoins the cached trajectory or the buffer ends.

    In both cases the resulting Highlight list should be identical —
    same spans, same colors — to a full retokenize of the same buffer.
    """
    var lines = List[String]()
    lines.append(String("fn main() {"))
    lines.append(String("    let s = \"hello\";"))
    lines.append(String("    let n = 42;"))
    lines.append(String("    return;"))
    lines.append(String("}"))
    lines.append(String(""))
    lines.append(String("fn other() { 1 }"))

    # Warm the registry + per-Editor state with a full pass.
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var _ = highlight_incremental(
        String("rs"), lines, 0, registry, cache,
    )

    # Token-level edit on row 1: append a line comment.
    lines[1] = lines[1] + String(" // note")
    var incremental_a = highlight_incremental(
        String("rs"), lines, 1, registry, cache,
    )
    var full_a = highlight_for_extension(String("rs"), lines)
    _assert_same_highlights(incremental_a, full_a)

    # Scope-changing edit on row 2: open a block comment that the
    # rest of the buffer is now inside.
    lines[2] = String("    /* let n = 42;")
    var incremental_b = highlight_incremental(
        String("rs"), lines, 2, registry, cache,
    )
    var full_b = highlight_for_extension(String("rs"), lines)
    _assert_same_highlights(incremental_b, full_b)


def test_textmate_incremental_in_place_multirow_edit() raises:
    """An in-place multi-row edit (toggle-comment over a selection) must
    re-tokenize *every* edited row, not just the first.

    Regression: a single-line comment returns the tokenizer to the base
    stack right after the first commented row, so the post-stack
    early-exit used to fire there and splice the cached (uncommented)
    highlights over the rows below. ``dirty_max_row`` (fed from
    ``Editor._mark_highlight_dirty(sr, er)``) is the high-water mark that keeps
    the early-exit suppressed until all edited rows are re-colored.

    Both the dirty-row hint *and* the high-water mark match what
    ``toggle_comment`` passes; the incremental result must equal a full
    retokenize, which it doesn't if the suppression is ever dropped.
    """
    # The commented block starts at row 2 so the incremental path
    # actually engages: ``eff_dirty = dirty_row - 1`` must be > 0, so a
    # comment starting at row 1 would collapse to a full retokenize and
    # never reach the early-exit being tested.
    var lines = List[String]()
    lines.append(String("fn main() {"))
    lines.append(String("    let z = 0;"))
    lines.append(String("    let a = 1;"))
    lines.append(String("    let b = 2;"))
    lines.append(String("    let c = 3;"))
    lines.append(String("}"))

    # Warm the per-Editor cache with a full pass.
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    var _ = highlight_incremental(String("rs"), lines, 0, registry, cache)

    # Comment rows 2..4 in place — no line-count change, so the
    # incremental path stays engaged (a line-count change would force a
    # full retokenize and mask the bug).
    lines[2] = String("    // let a = 1;")
    lines[3] = String("    // let b = 2;")
    lines[4] = String("    // let c = 3;")

    # With the high-water mark (er == 4): every commented row re-colored.
    var incremental = highlight_incremental(
        String("rs"), lines, 2, registry, cache, 4,
    )
    _assert_same_highlights(incremental, highlight_for_extension(String("rs"), lines))


def test_textmate_html_embeds_css_inside_style_block() raises:
    """The HTML grammar's ``<style>`` block embeds CSS via
    ``include: "source.css"`` inside a ``(?!\\G)``-gated begin/end.
    Our loader follows the include into the bundled CSS grammar
    (``_path_for_scope`` mapping); our tokenizer's ``\\G``-anchor
    handling makes the ``(?!\\G)`` fire on a fresh line so the CSS
    body actually gets tokenized.

    Verifies end-to-end: a CSS-body line inside ``<style>`` should
    produce more highlights than the surrounding ``<style>`` /
    ``</style>`` tag-only rows, indicating CSS grammar patterns
    fired against the body.
    """
    # Standalone CSS sanity check.
    var css_lines = List[String]()
    css_lines.append(String(".cls { color: red; }"))
    var css_highlights = highlight_for_extension(String("css"), css_lines)
    assert_true(len(css_highlights) > 0)

    # HTML with an embedded CSS body. The body row should pick up
    # CSS-grammar highlights via the embed.
    var html_lines = List[String]()
    html_lines.append(String("<style>"))
    html_lines.append(String("  .cls { color: red; }"))
    html_lines.append(String("</style>"))
    var html_highlights = highlight_for_extension(String("html"), html_lines)
    var row1_count = 0
    for ref highlight in html_highlights:
        if highlight.row == 1:
            row1_count += 1
    # The body line gets multiple highlights from the CSS grammar
    # (selector, property, value, punctuation, etc.). A handful is
    # plenty to prove the embed fires; lots more is expected. We
    # don't pin to a specific count because the bundled grammar's
    # exact tokenization can shift across grammar updates.
    assert_true(row1_count >= 4)


def test_django_template_overlay_fills_embedded_tags() raises:
    """``_apply_django_template_overlay`` paints Django template tags
    (``{{ }}`` / ``{% %}`` / ``{# #}``) the base grammar left uncolored.
    This is what gives ``<style>`` / ``<script>`` blocks in Django
    templates their template-tag tinting: the CSS/JS grammar embedded
    under ``source.css.django`` / ``source.js`` can't reach a tag once
    its own ``{ }`` context is open (we don't do TextMate injection), so
    the overlay fills the gap. Tags the grammar already colored (the
    HTML surface) are skipped so its finer per-token tinting survives.
    """
    var lines = List[String]()
    # row 0: a tag nested inside a CSS declaration value — the case the
    # grammar can't reach. The leading ``{`` (CSS block open) must NOT be
    # mistaken for a tag opener.
    lines.append(String(".cls { color: {{ theme }}; }"))
    lines.append(String("{% if dark %}"))            # row 1: block tag
    lines.append(String("/* {# note #} */"))         # row 2: django comment

    # No pre-existing highlights cover the tags (CSS left them plain).
    var highlights = HighlightList()
    _apply_django_template_overlay(String("django-html"), lines, highlights)

    var saw_var = False
    var saw_tag = False
    var saw_comment = False
    var saw_block_open = False
    for highlight_index in range(len(highlights)):
        var h = highlights[highlight_index]
        # ``{{ theme }}`` begins at byte 14 in ``.cls { color: {{...``.
        if h.row == 0 and h.attr == highlight_keyword_attr() \
                and h.col_start == 14 and h.col_end == 25:
            saw_var = True
        # The CSS block-open ``{`` at byte 5 must not be colored.
        if h.row == 0 and h.col_start == 5:
            saw_block_open = True
        if h.row == 1 and h.attr == highlight_keyword_attr() \
                and h.col_start == 0:
            saw_tag = True
        if h.row == 2 and h.attr == highlight_comment_attr():
            saw_comment = True
    assert_true(saw_var)
    assert_true(saw_tag)
    assert_true(saw_comment)
    assert_true(not saw_block_open)

    # A tag the grammar already colored (keyword on its opener) is left
    # alone — the overlay appends nothing, preserving the grammar's tint.
    var html_lines = List[String]()
    html_lines.append(String("<a>{{ x }}</a>"))      # ``{{`` at byte 3
    var html_highlights = HighlightList()
    html_highlights.append(Highlight(0, 3, 10, highlight_keyword_attr()))
    _apply_django_template_overlay(String("django-html"), html_lines, html_highlights)
    assert_equal(len(html_highlights), 1)

    # Non-django languages are a no-op (plain CSS keeps its ``{{`` plain).
    var other = HighlightList()
    _apply_django_template_overlay(String("css"), lines, other)
    assert_equal(len(other), 0)


def test_textmate_capture_patterns_run_inside_group() raises:
    """A ``captures`` entry that carries its own ``patterns`` array
    re-tokenizes the captured byte range. We exercise this with a
    string literal grammar that captures the body of a quoted
    string and runs an escape-sequence pattern over it."""
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"match\": \"\\\"([^\\\"]*)\\\"\", "
        "\"name\": \"string.quoted.test\", "
        "\"captures\": {"
        "\"1\": {"
        "\"name\": \"string.body.test\", "
        "\"patterns\": ["
        "{\"match\": \"\\\\\\\\.\", \"name\": \"constant.character.escape.test\"}"
        "]"
        "}"
        "}}], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    lines.append(String("\"a\\nb\""))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    # Expect: outer string scope spans the whole match (col 0..6),
    # plus an escape-character highlight at col 2..4 for the ``\n``.
    var saw_outer_string = False
    var saw_escape = False
    for ref highlight in highlights:
        if highlight.col_start == 0 and highlight.col_end == 6 \
                and highlight.attr == highlight_string_attr():
            saw_outer_string = True
        # ``constant.character.*`` maps to string_attr in our scope
        # mapping. The escape's col range (col 2..4 = ``\n``) lies
        # *inside* the outer string's range; the test only cares
        # that the escape's specific Highlight got emitted.
        if highlight.col_start == 2 and highlight.col_end == 4 \
                and highlight.attr == highlight_string_attr():
            saw_escape = True
    assert_true(saw_outer_string)
    assert_true(saw_escape)


def test_textmate_comment_marker_and_covered_brackets() raises:
    """Guard two regressions seen with embedded-grammar bodies.

    Both show up with JS inside an HTML ``<script>``; reproduced here
    with a self-contained grammar:

    1. A comment *marker* scoped ``punctuation.definition.comment`` must
       read as comment, not as the generic ``punctuation``→operator. The
       ``//`` of a line comment used to get an operator highlight painted
       on top of the comment body.
    2. A bracket sitting under an *unnamed* begin span (which paints the
       identifier fallback over the whole construct, as ``if (`` does)
       must still pick up the operator color. The fallback ident paint
       used to count as "covered" and suppress the bracket post-pass.
    """
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        # Line comment: body scoped comment.line, the ``//`` marker
        # scoped punctuation.definition.comment via capture group 1.
        "{\"match\": \"(//).*$\", "
        "\"name\": \"comment.line.double-slash.test\", "
        "\"captures\": {\"1\": {\"name\": \"punctuation.definition.comment.test\"}}}, "
        # ``if (`` opens an UNNAMED begin/end; only ``if`` is captured as
        # a keyword, so the begin span paints the ident fallback over the
        # ``(``, and the unnamed ``)`` end span does the same.
        "{\"begin\": \"\\\\b(if)\\\\s*\\\\(\", "
        "\"beginCaptures\": {\"1\": {\"name\": \"keyword.control.test\"}}, "
        "\"end\": \"\\\\)\"}"
        "], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    lines.append(String("if (x)"))
    lines.append(String("// hi"))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()

    var op_attr = highlight_operator_attr()
    var comment_attr = highlight_comment_attr()

    # Row 0: both ``(`` (col 3) and ``)`` (col 5) must end up operator.
    # Last-writer wins, mirroring how the editor paints overlaps.
    def last_attr(highlights: List[Highlight], row: Int, col: Int) -> Attr:
        var got = Attr(0, 0)
        for hi in range(len(highlights)):
            var h = highlights[hi]
            if h.row == row and h.col_start <= col and col < h.col_end:
                got = h.attr
        return got

    assert_true(last_attr(highlights, 0, 3) == op_attr)
    assert_true(last_attr(highlights, 0, 5) == op_attr)

    # Row 1: the ``//`` marker (cols 0,1) must be comment-colored, not
    # operator. The comment body must be comment-colored too.
    assert_true(last_attr(highlights, 1, 0) == comment_attr)
    assert_true(last_attr(highlights, 1, 1) == comment_attr)
    assert_true(last_attr(highlights, 1, 3) == comment_attr)


def test_textmate_while_rule_keeps_scope_open_per_line() raises:
    """``while``-rules: a ``begin`` opens a scope that stays open for
    every subsequent line whose start matches the ``while`` regex.
    Markdown blockquotes use this — every line beginning with ``>``
    is part of the quote, the first line that doesn't ends it.

    Hand-rolled grammar so we don't depend on an external grammar's
    quirks."""
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"begin\": \"^>\", \"while\": \"^>\", "
        "\"name\": \"markup.quote.test\", "
        "\"patterns\": ["
        "{\"match\": \"\\\\w+\", \"name\": \"keyword.control.test\"}"
        "]}], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    lines.append(String("> first quoted line"))
    lines.append(String("> second quoted line"))
    lines.append(String("not in quote"))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    # The quote's own ``markup.quote`` scope isn't checked here; the
    # keyword patterns nested inside it should highlight on every quoted
    # line.
    var saw_kw_in_quote_0 = False
    var saw_kw_in_quote_1 = False
    var saw_kw_outside = False
    for ref highlight in highlights:
        if highlight.attr == highlight_keyword_attr():
            if highlight.row == 0:
                saw_kw_in_quote_0 = True
            elif highlight.row == 1:
                saw_kw_in_quote_1 = True
            elif highlight.row == 2:
                saw_kw_outside = True
    assert_true(saw_kw_in_quote_0)
    assert_true(saw_kw_in_quote_1)
    # Row 2 is outside the quote; the ``keyword`` pattern is nested
    # inside the begin/while scope, so it should *not* have fired
    # there.
    assert_true(not saw_kw_outside)


def test_textmate_end_backreferences_begin_capture() raises:
    """An ``end`` regex may back-reference a *begin* capture group via
    ``\\1``..``\\9`` — TextMate splices the begin match's captured text
    into the end pattern before matching. The django HTML grammar leans
    on this (``begin: "(<)([a-zA-Z0-9:]++)..."``, ``end: "(>)(<)(/)(\\2)(>)"``)
    to close a same-line ``<tag>...</tag>``. libonig can't resolve the
    cross-regex backref on its own, so without our substitution the end
    never matches: the region stays open and poisons every line below it.

    Hand-rolled grammar: ``<tag>`` opens ``meta.tag.test`` and ``</tag>``
    (the ``\\2`` resolves to the tag name) closes it. A ``keyword.test``
    pattern lives at the root, so it only fires once the region has
    actually closed."""
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"begin\": \"(<)([a-z]+)>\", \"end\": \"(</)(\\\\2)(>)\", "
        "\"name\": \"meta.tag.test\"},"
        "{\"match\": \"\\\\bWORD\\\\b\", \"name\": \"keyword.test\"}"
        "], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    lines.append(String("<div>WORD</div>"))
    lines.append(String("WORD"))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    # Row 1's ``WORD`` is outside any tag, so it must highlight as a
    # keyword — which only happens if ``</div>`` closed the region on
    # row 0. (With the backref unresolved the region would still be
    # open here and ``WORD`` would be swallowed by ``meta.tag.test``,
    # which has no inner patterns.)
    var saw_kw_row1 = False
    for ref highlight in highlights:
        if highlight.row == 1 and highlight.attr == highlight_keyword_attr():
            saw_kw_row1 = True
    assert_true(saw_kw_row1)

    # A *different* tag name must not be accepted as the close: the
    # substituted end is specific to the captured name. Here ``</span>``
    # can't close ``<div>``, so the region runs to EOF and row 1's
    # ``WORD`` stays unhighlighted.
    var lines2 = List[String]()
    lines2.append(String("<div>WORD</span>"))
    lines2.append(String("WORD"))
    var second_highlights = tokenize_with_grammar(grammar, lines2).to_list()
    var saw_kw2_row1 = False
    for ref h in second_highlights:
        if h.row == 1 and h.attr == highlight_keyword_attr():
            saw_kw2_row1 = True
    assert_true(not saw_kw2_row1)


def test_textmate_captures_overlay_on_match() raises:
    """A pattern with ``captures`` should emit the outer match scope
    plus a refined per-capture scope inside it. We exercise this
    against a hand-rolled grammar so the assertion is independent
    of whatever the bundled vscode rust grammar happens to do.

    The grammar matches ``fn <name>`` with the ``fn`` keyword as
    capture 1 (``keyword.control``) and the function name as
    capture 2 (``entity.name.function``). Both should produce
    distinct highlights at distinct byte ranges."""
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"match\": \"(fn)\\\\s+(\\\\w+)\", "
        "\"name\": \"meta.function.test\", "
        "\"captures\": {"
        "\"1\": {\"name\": \"keyword.control.test\"}, "
        "\"2\": {\"name\": \"entity.name.function.test\"}"
        "}}], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    lines.append(String("fn hello"))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    var keyword_at_0_2 = False
    var ident_at_3_8 = False
    for ref highlight in highlights:
        if highlight.row == 0 and highlight.col_start == 0 and highlight.col_end == 2 \
                and highlight.attr == highlight_keyword_attr():
            keyword_at_0_2 = True
        # ``entity.name.function`` maps to ident_attr in our scope
        # mapping; the function-name span is bytes 3..8.
        if highlight.row == 0 and highlight.col_start == 3 and highlight.col_end == 8 \
                and highlight.attr == highlight_ident_attr():
            ident_at_3_8 = True
    assert_true(keyword_at_0_2)
    assert_true(ident_at_3_8)


def test_textmate_eol_closes_frame_with_newline_end_pattern() raises:
    """Grammars use ``end: "\\n(?!\\s)"`` to close a scope at end-of-
    line unless the next line is an indented continuation (Elm/Haskell
    ``import``/``module``). Per-line tokenization never sees ``\\n``,
    so the tokenizer has an EOL post-pass that re-fires the top
    frame's end regex against ``line + "\\n" + next_line`` at byte
    ``n``. This test pins down both branches of that pass.

    Pre-fix the import frame stayed open forever and its inner
    patterns swallowed every later line — strings/keywords on row 2
    were left uncolored or painted with the wrong scope."""
    var grammar_json = String(
        "{\"scopeName\":\"source.test\",\"patterns\":["
        "{\"begin\":\"^\\\\b(import)\\\\s+\","
        "\"end\":\"\\\\n(?!\\\\s)\","
        "\"name\":\"meta.import.test\","
        "\"beginCaptures\":{\"1\":{\"name\":\"keyword.control.test\"}},"
        "\"patterns\":[{\"match\":\"[A-Z][A-Za-z0-9]*\","
        "\"name\":\"support.module.test\"}]},"
        "{\"match\":\"\\\\b(let)\\\\b\","
        "\"name\":\"keyword.control.test\"}"
        "],\"repository\":{}}"
    )
    var grammar = load_grammar_from_string(grammar_json)

    # Branch 1 — non-indented next line: import frame must close at
    # end of row 0. ``let`` on row 1 is a root-level keyword pattern
    # that's NOT inside the import frame's nested list, so it can
    # only fire from a clean root.
    var lines = List[String]()
    lines.append(String("import Foo"))
    lines.append(String("let x"))
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    var saw_let_keyword = False
    for ref highlight in highlights:
        if highlight.row == 1 and highlight.col_start == 0 and highlight.col_end == 3 \
                and highlight.attr == highlight_keyword_attr():
            saw_let_keyword = True
    assert_true(saw_let_keyword)

    # Branch 2 — indented next line: ``\\n(?!\\s)`` lookahead fails
    # because the next line begins with whitespace, so the frame
    # stays open through row 1. ``let`` on row 2 (after the frame
    # finally closes at row 1's EOL) must still fire as a keyword.
    var lines2 = List[String]()
    lines2.append(String("import Foo"))
    lines2.append(String("    Bar"))
    lines2.append(String("let x"))
    var second_highlights = tokenize_with_grammar(grammar, lines2).to_list()
    var saw_let_kw_row2 = False
    for ref h in second_highlights:
        if h.row == 2 and h.col_start == 0 and h.col_end == 3 \
                and h.attr == highlight_keyword_attr():
            saw_let_kw_row2 = True
    assert_true(saw_let_kw_row2)


def _grammar_highlights(ext: String, lines: List[String]) raises -> List[Highlight]:
    """Tokenize ``lines`` with the bundled grammar ``ext`` maps to, with
    no generic fallback: ``highlight_for_extension`` quietly swaps in
    the per-language tokenizer when a grammar is missing, fails to load
    or yields nothing, which would let a broken grammar pass."""
    onig_global_init()
    var path = _grammar_path_for_ext(ext)
    if len(path.as_bytes()) == 0:
        raise Error("no grammar mapped for extension: " + ext)
    var grammar = load_grammar_from_file(path)
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    grammar.release()
    return highlights^


def test_textmate_all_bundled_grammars_load() raises:
    """Every grammar ``_grammar_path_for_ext`` maps an extension to
    should parse, compile its regexes through libonig, and produce
    *some* highlights for a tiny representative snippet. This catches
    breakages from grammar updates that introduce regex syntax
    libonig rejects, or pattern shapes our runtime doesn't handle.

    Tokenized through the grammar itself, so a grammar that fails to
    load or matches nothing can't hide behind the generic fallback.
    The assertion is intentionally loose — non-empty output, not
    specific scopes — but every mapped grammar needs a probe here."""
    # language id, sample line that should produce at least one highlight.
    var probes = List[Tuple[String, String]]()
    probes.append((String("python"),     String("def f(): return 1")))
    probes.append((String("mojo"),       String("def f(): return 1")))
    probes.append((String("rust"),       String("fn main() {}")))
    probes.append((String("json"),       String("{\"a\": 1}")))
    probes.append((String("go"),         String("package main")))
    probes.append((String("typescript"), String("const x: number = 1;")))
    probes.append((String("javascript"), String("const x = 1;")))
    probes.append((String("ruby"),       String("def hi; \"hi\"; end")))
    probes.append((String("cpp"),        String("int main() { return 0; }")))
    probes.append((String("shell"),      String("if [ -f x ]; then echo y; fi")))
    probes.append((String("sql"),        String("SELECT a FROM t WHERE b = 1;")))
    probes.append((String("yaml"),       String("key: value")))
    probes.append((String("html"),       String("<html><body>hi</body></html>")))
    probes.append((String("css"),        String(".cls { color: red; }")))
    probes.append((String("diff"),       String("-removed line")))
    probes.append((String("rst"),        String(".. note:: hi")))
    var checked = 0
    for grammar in _bundled_grammars():
        if len(grammar.exts) == 0:
            continue    # bundled but mapped to no extension (markdown)
        var sample = String("")
        for ref probe in probes:
            if probe[0] == grammar.language:
                sample = probe[1]
        if len(sample.as_bytes()) == 0:
            raise Error("no probe for bundled grammar: " + grammar.language)
        var lines = List[String]()
        lines.append(sample)
        var highlights = _grammar_highlights(grammar.exts[0], lines)
        if len(highlights) == 0:
            print("no highlights produced by grammar: " + grammar.language)
        assert_true(len(highlights) > 0)
        checked += 1
    assert_equal(checked, len(probes))


def test_textmate_json_grammar_paints_strings_and_numbers() raises:
    """Adding a new language is just a grammar JSON drop-in plus an
    entry in ``_grammar_path_for_ext``. Verify the JSON grammar
    kicks in for ``.json`` files: keys + values render as strings,
    numeric literals as numbers, ``true`` / ``false`` as keywords."""
    var lines = string_list(
        String("{"),
        String("  \"name\": \"value\","),
        String("  \"count\": 42,"),
        String("  \"flag\": true"),
        String("}"),
    )
    var highlights = _grammar_highlights(String("json"), lines)
    var saw_string = False
    var saw_number = False
    var saw_keyword = False
    for ref highlight in highlights:
        var a = highlight.attr
        if a == highlight_string_attr():
            saw_string = True
        if a == highlight_number_attr():
            saw_number = True
        if a == highlight_keyword_attr():
            saw_keyword = True
    assert_true(saw_string)
    assert_true(saw_number)
    assert_true(saw_keyword)


def test_textmate_css_declaration_values_are_tokenized() raises:
    """CSS property *values* — numbers, strings, comments — must color.

    Regression for two tokenizer bugs that left declaration values
    untouched:

    1. ``meta.property-name`` closes with a zero-width ``end``
       (``(?![-a-zA-Z])``) right on the ``:``. The empty-match guard
       used to bump ``pos`` one byte past a zero-width *end* pop the
       same way it does a zero-width plain match, swallowing the colon
       so the sibling property-value ``(:)\\s*`` begin never fired —
       the whole value (``24px``, ``"hello"``, …) went untokenized.
    2. A pushed ``string`` / ``comment`` frame nests under wrapper
       scopes (``meta.property-value.css`` …), so ``_emit_unmatched``
       prefix-matching the *whole* chain missed the inner scope and
       left string/comment bodies uncolored. It now walks the chain
       innermost-first.
    """
    var lines = string_list(
        String("/* note */"),
        String(".foo {"),
        String("  width: 24px;"),
        String("  content: \"hello\";"),
        String("}"),
    )
    var highlights = highlight_for_extension(String("css"), lines)

    # ``24px`` sits at cols 9-12 on row 2; its leading digits must
    # paint as a number.
    var saw_number = False
    # The string body ``hello`` sits at cols 12-16 on row 3.
    var saw_string_body = False
    # The block comment body on row 0.
    var saw_comment = False
    for ref highlight in highlights:
        if highlight.row == 2 and highlight.col_start <= 9 and highlight.col_end > 9:
            if highlight.attr == highlight_number_attr():
                saw_number = True
        if highlight.row == 3 and highlight.col_start <= 13 and highlight.col_end > 13:
            if highlight.attr == highlight_string_attr():
                saw_string_body = True
        if highlight.row == 0 and highlight.col_start <= 4 and highlight.col_end > 4:
            if highlight.attr == highlight_comment_attr():
                saw_comment = True
    assert_true(saw_number)
    assert_true(saw_string_body)
    assert_true(saw_comment)


def test_embedded_language_extensions_collects_unique_languages() raises:
    """``embedded_language_extensions`` should de-dup and return the
    extension for each ``language=NAME`` marker. Languages mapped to
    bundled extensions (e.g. ``html`` → ``html``) and languages
    mapped via the downloadable grammar registry (e.g. ``elm`` →
    ``elm``) both flow through the same lookup."""
    var lines = string_list(
        String("# language=html"),
        String("a = \"<x/>\""),
        String("// language=css"),
        String("b = \".x{color:red}\""),
        # Duplicate marker — must not produce two ``html`` entries.
        String("# language=html"),
        String("c = \"<y/>\""),
        # Language-id from the downloadable registry: maps to the
        # spec's first file_type (``elm``).
        String("# language=elm"),
        String("d = \"main = 1\""),
    )
    var extensions = embedded_language_extensions(lines)
    var saw_html = False
    var saw_css = False
    var saw_elm = False
    var html_count = 0
    for ref ext in extensions:
        if ext == String("html"):
            saw_html = True
            html_count += 1
        if ext == String("css"):
            saw_css = True
        if ext == String("elm"):
            saw_elm = True
    assert_true(saw_html)
    assert_true(saw_css)
    assert_true(saw_elm)
    assert_equal(html_count, 1)


def test_embedded_language_extensions_skips_unknown_languages() raises:
    """An ``unknown`` language with no entry in ``language_extension``
    and no downloadable spec should be silently dropped — the
    install prompt only knows how to act on extensions in the
    grammar catalog."""
    var lines = string_list(
        String("# language=brainfuck"),
        String("prog = \"+++[->+<]\""),
    )
    var extensions = embedded_language_extensions(lines)
    assert_equal(len(extensions), 0)


def test_textmate_rust_block_comment_spans_lines() raises:
    """The TextMate runtime threads its scope stack across lines, so
    a ``/* ... */`` that opens on one line and closes on a later one
    paints every row in between as comment. This is the same
    behavior as the generic tokenizer's ``_HL_IN_BLOCK_COMMENT``
    state, but driven by the grammar's begin/end pattern."""
    var lines = string_list(
        String("/* outer"),
        String("middle"),
        String("end */ let x = 1;"),
    )
    var highlights = _grammar_highlights(String("rs"), lines)
    var have_0 = False
    var have_1 = False
    var have_2_comment = False
    var have_2_keyword = False
    for ref highlight in highlights:
        if highlight.attr == highlight_comment_attr():
            if highlight.row == 0: have_0 = True
            if highlight.row == 1: have_1 = True
            if highlight.row == 2: have_2_comment = True
        if highlight.row == 2 and highlight.attr == highlight_keyword_attr():
            have_2_keyword = True
    assert_true(have_0)
    assert_true(have_1)
    assert_true(have_2_comment)
    assert_true(have_2_keyword)


def test_onig_invalid_pattern_raises() raises:
    """A malformed pattern surfaces as a ``raise`` from the
    constructor, with libonig's nonzero rc embedded in the message —
    enough to grep the source."""
    onig_global_init()
    var raised = False
    try:
        var _rx = OnigRegex(String("(unclosed"))
    except:
        raised = True
    assert_true(raised)


def test_language_registry_loads_from_bundled_json() raises:
    """The catalog imported from Helix's languages.toml should load cleanly
    and contain at least the long-tail languages we now expect."""
    var specs = built_in_servers()
    # Catalog isn't tiny — sanity-check the lower bound rather than a
    # specific count so refreshes don't break this test.
    assert_true(len(specs) > 50)

    # Elm regression: pre-import the registry didn't contain Elm at all.
    var elm_index = catalog_by_language(specs, String("elm"))
    assert_true(elm_index >= 0)
    assert_true(len(specs[elm_index].candidates) > 0)
    assert_equal(
        specs[elm_index].candidates[0].argv[0],
        String("elm-language-server"),
    )

    # Extension routing for one of the curated entries with an install hint.
    var py_index = catalog_by_extension(specs, String("py"))
    assert_true(py_index >= 0)
    assert_equal(specs[py_index].language_id, String("python"))
    assert_true(len(specs[py_index].install_hint.as_bytes()) > 0)


def test_python_venv_dir_finds_dotvenv() raises:
    """``python_venv_dir`` returns the venv root when ``<root>/.venv``
    exists with a ``bin/python`` inside; an empty bare directory
    called ``venv`` (no ``bin/python``) doesn't count, so we don't
    mis-detect random folders just because of their name."""
    var root = _temp_path(String("_pyvenv_dir"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    # No venv yet → empty (modulo an ambient $VIRTUAL_ENV in the test
    # runner; we only assert "not pointing at our root's venv").
    var no_venv = python_venv_dir(root)
    assert_true(no_venv != join_path(root, String(".venv")))
    assert_true(no_venv != join_path(root, String("venv")))
    # An empty ``venv`` dir without a ``bin/python`` shouldn't count.
    var bare_venv = join_path(root, String("venv"))
    _ = external_call["mkdir", Int32](
        (bare_venv + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var still_no_venv = python_venv_dir(root)
    assert_true(still_no_venv != bare_venv)
    # Drop a real ``.venv/bin/python`` and confirm the lookup finds it.
    var dot_venv = join_path(root, String(".venv"))
    _ = external_call["mkdir", Int32](
        (dot_venv + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var dot_bin = join_path(dot_venv, String("bin"))
    _ = external_call["mkdir", Int32](
        (dot_bin + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var dot_py = join_path(dot_bin, String("python"))
    assert_true(write_file(dot_py, String("#!/bin/sh\nexec /usr/bin/false\n")))
    assert_equal(python_venv_dir(root), dot_venv)
    # Cleanup.
    _ = external_call["unlink", Int32]((dot_py + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dot_bin + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dot_venv + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((bare_venv + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_python_debugger_spec_for_venv_prepends_venv_python() raises:
    """``python_debugger_spec_for_venv`` adds a ``<venv>/bin/python -m
    debugpy.adapter`` candidate at the front of the python spec's
    candidate list when ``<venv>/bin/python`` exists, leaving the
    PATH-resolved candidates as a fallback. Non-Python specs and
    empty venv dirs pass through untouched."""
    var specs = built_in_debuggers()
    var py_index = catalog_by_language(specs, String("python"))
    assert_true(py_index >= 0)
    var py_spec = specs[py_index].copy()
    var original_count = len(py_spec.candidates)
    # Empty venv → identity.
    var same = python_debugger_spec_for_venv(py_spec, String(""))
    assert_equal(len(same.candidates), original_count)
    # Non-Python → identity even with a real-looking venv path.
    var go_index = catalog_by_language(specs, String("go"))
    assert_true(go_index >= 0)
    var go_same = python_debugger_spec_for_venv(
        specs[go_index], String("/tmp/whatever"),
    )
    assert_equal(len(go_same.candidates), len(specs[go_index].candidates))
    # Build a real venv layout and confirm a venv-resolved candidate
    # gets prepended.
    var root = _temp_path(String("_pyvenv_spec"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var bin_dir = join_path(root, String("bin"))
    _ = external_call["mkdir", Int32](
        (bin_dir + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var py = join_path(bin_dir, String("python"))
    assert_true(write_file(py, String("#!/bin/sh\nexec /usr/bin/false\n")))
    var adapted = python_debugger_spec_for_venv(py_spec, root)
    assert_true(len(adapted.candidates) > original_count)
    # First candidate's argv[0] is the venv's python.
    assert_equal(adapted.candidates[0].argv[0], py)
    # Original candidates still tail the list as a fallback.
    assert_equal(
        adapted.candidates[len(adapted.candidates) - 1].argv[0],
        py_spec.candidates[len(py_spec.candidates) - 1].argv[0],
    )
    _ = external_call["unlink", Int32]((py + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((bin_dir + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_extract_path_line_links_pytest_style() raises:
    """Bare ``<path>:<N>`` (pytest / compiler convention) is detected,
    with the span covering exactly ``path:line`` and the right path +
    1-based line parsed out."""
    var hits = _extract_path_line_links(
        String("iommi/declarative/dispatch.py:123")
    )
    assert_equal(len(hits), 1)
    assert_equal(hits[0].path, String("iommi/declarative/dispatch.py"))
    assert_equal(hits[0].line, 123)
    assert_equal(hits[0].cell_start, 0)
    assert_equal(
        hits[0].cell_end,
        String("iommi/declarative/dispatch.py:123").byte_length(),
    )

    # Embedded in a sentence with a trailing ``:col`` — the link stops
    # after the line number; the column is not part of the span.
    var hits2 = _extract_path_line_links(
        String("  tests/test_foo.py:45:12: AssertionError")
    )
    assert_equal(len(hits2), 1)
    assert_equal(hits2[0].path, String("tests/test_foo.py"))
    assert_equal(hits2[0].line, 45)
    assert_equal(hits2[0].cell_start, 2)
    assert_equal(
        hits2[0].cell_end, 2 + String("tests/test_foo.py:45").byte_length()
    )

    # A bare filename (no slash) still works.
    var hits3 = _extract_path_line_links(String("conftest.py:7"))
    assert_equal(len(hits3), 1)
    assert_equal(hits3[0].path, String("conftest.py"))
    assert_equal(hits3[0].line, 7)


def test_extract_path_line_links_rejects_non_paths() raises:
    """Heuristics keep host:port, HH:MM and URLs from being underlined:
    the path token needs a dotted extension and no ``//``."""
    # No extension -> not a path.
    assert_equal(len(_extract_path_line_links(String("localhost:8080"))), 0)
    # Clock time -> the ``12`` token has no dot.
    assert_equal(len(_extract_path_line_links(String("12:30:45"))), 0)
    # URL -> double slash disqualifies it.
    assert_equal(
        len(_extract_path_line_links(String("http://example.com/x.py:9"))), 0
    )
    # Colon with no following digits is not a link.
    assert_equal(len(_extract_path_line_links(String("a/b.py: note"))), 0)


def test_html_to_text_basics() raises:
    """Tags strip cleanly, entities decode, ``<b>`` becomes ``**``, and
    paragraphs are separated by a blank line."""
    var rendered = html_to_text(String(
        "<p>Hello, <b>world</b>!</p>"
        + String("<p>Second &amp; line.</p>"),
    ))
    # ``<b>`` rendered as markdown bold around its content.
    var rendered_bytes = rendered.as_bytes()
    var marker = String("Hello, **world**!")
    var marker_bytes = marker.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(marker_bytes) + 1):
        var ok = True
        for byte_offset in range(len(marker_bytes)):
            if rendered_bytes[offset + byte_offset] != marker_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)
    # Entity decoded.
    var amp_marker = String("Second & line.")
    var amp_marker_bytes = amp_marker.as_bytes()
    var amp_found = False
    for offset in range(len(rendered_bytes) - len(amp_marker_bytes) + 1):
        var ok = True
        for byte_offset in range(len(amp_marker_bytes)):
            if rendered_bytes[offset + byte_offset] != amp_marker_bytes[byte_offset]:
                ok = False
                break
        if ok:
            amp_found = True
            break
    assert_true(amp_found)
    # Paragraphs separated by a blank line (``\n\n``) — that's the bit
    # the old non-markdown renderer was missing.
    var blank_marker = String("**!\n\nSecond")
    var blank_bytes = blank_marker.as_bytes()
    var blank_found = False
    for offset in range(len(rendered_bytes) - len(blank_bytes) + 1):
        var ok = True
        for byte_offset in range(len(blank_bytes)):
            if rendered_bytes[offset + byte_offset] != blank_bytes[byte_offset]:
                ok = False
                break
        if ok:
            blank_found = True
            break
    assert_true(blank_found)
    # No leftover '<' or '>' from tags.
    for ref byte in rendered_bytes:
        assert_true(byte != 0x3C and byte != 0x3E)


def test_html_to_text_headings_become_hashes() raises:
    """``<h1>`` -> ``#``, ``<h2>`` -> ``##``, … with a blank line below."""
    var rendered = html_to_text(String(
        "<h1>Title</h1><h2>Sub</h2><p>Body.</p>"
    ))
    var rendered_bytes = rendered.as_bytes()
    var want = String("# Title\n\n## Sub\n\nBody.")
    var want_bytes = want.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(want_bytes) + 1):
        var ok = True
        for byte_offset in range(len(want_bytes)):
            if rendered_bytes[offset + byte_offset] != want_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)


def test_html_to_text_lists_and_inline() raises:
    """``<ul>`` items get ``- ``, ``<ol>`` items get ``1. ``,
    ``<code>`` becomes backticks, ``<a href>`` becomes
    ``[text](href)``."""
    var rendered = html_to_text(String(
        "<p>Try <a href=\"x.html\">this</a> or <code>foo</code>.</p>"
        + String("<ul><li>one</li><li>two</li></ul>")
        + String("<ol><li>first</li><li>second</li></ol>"),
    ))
    var bytes = rendered.as_bytes()
    # Inline link.
    var link_m = String("[this](x.html)")
    var link_bytes = link_m.as_bytes()
    var link_found = False
    for offset in range(len(bytes) - len(link_bytes) + 1):
        var ok = True
        for byte_offset in range(len(link_bytes)):
            if bytes[offset + byte_offset] != link_bytes[byte_offset]:
                ok = False
                break
        if ok:
            link_found = True
            break
    assert_true(link_found)
    # Inline code.
    var code_m = String("`foo`")
    var code_bytes = code_m.as_bytes()
    var code_found = False
    for offset in range(len(bytes) - len(code_bytes) + 1):
        var ok = True
        for byte_offset in range(len(code_bytes)):
            if bytes[offset + byte_offset] != code_bytes[byte_offset]:
                ok = False
                break
        if ok:
            code_found = True
            break
    assert_true(code_found)
    # ``<ul>`` items.
    var unordered = String("- one\n- two")
    var unordered_bytes = unordered.as_bytes()
    var unordered_found = False
    for offset in range(len(bytes) - len(unordered_bytes) + 1):
        var ok = True
        for byte_offset in range(len(unordered_bytes)):
            if bytes[offset + byte_offset] != unordered_bytes[byte_offset]:
                ok = False
                break
        if ok:
            unordered_found = True
            break
    assert_true(unordered_found)
    # ``<ol>`` items numbered.
    var ordered = String("1. first\n2. second")
    var ordered_bytes = ordered.as_bytes()
    var ordered_found = False
    for offset in range(len(bytes) - len(ordered_bytes) + 1):
        var ok = True
        for byte_offset in range(len(ordered_bytes)):
            if bytes[offset + byte_offset] != ordered_bytes[byte_offset]:
                ok = False
                break
        if ok:
            ordered_found = True
            break
    assert_true(ordered_found)


def test_html_to_text_pre_uses_fence() raises:
    """``<pre>`` blocks are wrapped in ```` ``` ```` fences while
    keeping their internal whitespace verbatim."""
    var rendered = html_to_text(String(
        "<p>before</p><pre>fn foo():\n    return 42</pre><p>after</p>"
    ))
    var rendered_bytes = rendered.as_bytes()
    var want = String("```\nfn foo():\n    return 42\n```")
    var want_bytes = want.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(want_bytes) + 1):
        var ok = True
        for byte_offset in range(len(want_bytes)):
            if rendered_bytes[offset + byte_offset] != want_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)


def test_html_to_text_preserves_pre() raises:
    """``<pre>`` blocks must keep their internal whitespace verbatim —
    that's the whole point of code samples in the docs.

    We use a deliberately weird indent that a generic whitespace-collapse
    pass would mangle (two leading spaces, internal tab) so a regression
    that breaks the ``pre_depth`` branch shows up as a failed match.
    """
    var html = String(
        "<p>before</p><pre>  fn foo():\n\treturn 42</pre><p>after</p>"
    )
    var rendered = html_to_text(html)
    # The tab and leading two spaces survived.
    var marker = String("  fn foo():\n\treturn 42")
    var rendered_bytes = rendered.as_bytes()
    var marker_bytes = marker.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(marker_bytes) + 1):
        var ok = True
        for byte_offset in range(len(marker_bytes)):
            if rendered_bytes[offset + byte_offset] != marker_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)


def test_html_to_text_strips_script_and_style() raises:
    """``<script>`` / ``<style>`` content must not leak into the
    rendered text. DevDocs HTML doesn't ship script tags, but vendored
    HTML from arbitrary doc sources sometimes does, and surfacing
    JavaScript verbatim in a doc viewer is jarring."""
    var rendered = html_to_text(String(
        "<p>Hi</p><script>alert('boom');</script><p>bye</p>",
    ))
    var rendered_bytes = rendered.as_bytes()
    var bad = String("alert")
    var bad_bytes = bad.as_bytes()
    var leaked = False
    for offset in range(len(rendered_bytes) - len(bad_bytes) + 1):
        var ok = True
        for byte_offset in range(len(bad_bytes)):
            if rendered_bytes[offset + byte_offset] != bad_bytes[byte_offset]:
                ok = False
                break
        if ok:
            leaked = True
            break
    assert_false(leaked)


def test_html_to_text_table_renders_as_gfm_table() raises:
    """``<table>`` becomes a GFM table: pipe-bordered rows, a separator
    after the first row, columns padded to the widest cell, and inline
    markup inside cells survives the recursive cell render. The earlier
    renderer just emitted tab-separated cells, which collapsed to a
    single illegible line in the doc pane.
    """
    # Inline markup, header row, multiple body rows, ragged cell widths.
    var rendered = html_to_text(String(
        "<p>Before.</p>"
        + String("<table>")
        + String("<tr><th>Function</th><th>Description</th></tr>")
        + String("<tr><td><code>abs(x)</code></td>")
        + String("<td>The <em>absolute</em> value of <strong>x</strong>.</td></tr>")
        + String("<tr><td><code>min(a)</code></td><td>min docs.</td></tr>")
        + String("</table>")
        + String("<p>After.</p>"),
    ))
    var want = String(
        "Before.\n\n"
        + String("| Function | Description                    |\n")
        + String("| -------- | ------------------------------ |\n")
        + String("| `abs(x)` | The *absolute* value of **x**. |\n")
        + String("| `min(a)` | min docs.                      |\n")
        + String("\nAfter."),
    )
    var rendered_bytes = rendered.as_bytes()
    var want_bytes = want.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(want_bytes) + 1):
        var ok = True
        for byte_offset in range(len(want_bytes)):
            if rendered_bytes[offset + byte_offset] != want_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)


def test_html_to_text_table_pads_emoji_by_display_width() raises:
    """An emoji occupies two cells, so its column padding must count two —
    padding by codepoints left every row after it one column off."""
    var rendered = html_to_text(String(
        "<table><tr><th>Col</th></tr><tr><td>🙂</td></tr></table>",
    ))
    assert_true(String("| 🙂  |") in rendered)
    assert_true(String("| Col |") in rendered)


def test_html_to_text_table_escapes_pipes_in_cells() raises:
    """A literal ``|`` inside a cell would otherwise terminate the cell
    early and shift every column to its right; we escape as ``\\|``."""
    var rendered = html_to_text(String(
        "<table><tr><th>Op</th></tr><tr><td>a|b</td></tr></table>",
    ))
    var rendered_bytes = rendered.as_bytes()
    var want = String("| a\\|b |")
    var want_bytes = want.as_bytes()
    var found = False
    for offset in range(len(rendered_bytes) - len(want_bytes) + 1):
        var ok = True
        for byte_offset in range(len(want_bytes)):
            if rendered_bytes[offset + byte_offset] != want_bytes[byte_offset]:
                ok = False
                break
        if ok:
            found = True
            break
    assert_true(found)


def test_markdown_highlights_headings_code_and_emphasis() raises:
    """The bespoke Markdown highlighter colors ATX headings (keyword),
    fenced + inline code (string), and ``**bold**`` (bold style), where
    the generic fallback used to produce nothing at all."""
    var lines = string_list(
        String("# Title"),
        String("Some **bold** and `code` text."),
        String("```"),
        String("x = 1"),
        String("```"),
        String("- item"),
        String("[link](http://example.com)"),
    )
    var highlights = highlight_for_extension(String("md"), lines)
    # Heading: whole row 0 painted as keyword.
    var saw_heading = False
    var saw_bold = False
    var saw_inline_code = False
    var saw_fence_body = False
    var saw_list_marker = False
    var saw_link_url = False
    for ref highlight in highlights:
        if highlight.row == 0 and highlight.attr.fg == SYN_KEYWORD \
                and (highlight.attr.style & STYLE_BOLD) != 0:
            saw_heading = True
        if highlight.row == 1 and highlight.col_start == 5 and (highlight.attr.style & STYLE_BOLD) != 0:
            saw_bold = True
        if highlight.row == 1 and highlight.attr == highlight_string_attr() and highlight.col_start > 12:
            saw_inline_code = True
        # Row 3 ("x = 1") is inside the fence → whole-line code color.
        if highlight.row == 3 and highlight.col_start == 0 and highlight.col_end == 5 \
                and highlight.attr == highlight_string_attr():
            saw_fence_body = True
        if highlight.row == 5 and highlight.col_start == 0 and highlight.col_end == 1 \
                and highlight.attr == highlight_operator_attr():
            saw_list_marker = True
        if highlight.row == 6 and highlight.attr == highlight_string_attr():
            saw_link_url = True
    assert_true(saw_heading)
    assert_true(saw_bold)
    assert_true(saw_inline_code)
    assert_true(saw_fence_body)
    assert_true(saw_list_marker)
    assert_true(saw_link_url)


def test_markdown_fenced_code_uses_embedded_grammar() raises:
    """A ```` ```python ```` fence tokenizes its body with the Python
    TextMate grammar (same injection path as ``# language=`` markers),
    so ``def``/``return`` in the body come out as keywords and the
    literal ``1`` as a number — not the uniform fence-code color."""
    var lines = string_list(
        String("Intro paragraph."),
        String("```python"),
        String("def f():"),
        String("    return 1"),
        String("```"),
    )
    var highlights = highlight_for_extension(String("md"), lines)
    var saw_def_keyword = False
    var saw_number = False
    for ref highlight in highlights:
        # ``def`` on row 2: keyword color from the Python grammar.
        if highlight.row == 2 and highlight.col_start == 0 and highlight.col_end == 3 \
                and highlight.attr == highlight_keyword_attr():
            saw_def_keyword = True
        # The ``1`` on row 3: number color, proving the body was
        # tokenized as Python rather than painted as flat code.
        if highlight.row == 3 and highlight.attr == highlight_number_attr():
            saw_number = True
    assert_true(saw_def_keyword)
    assert_true(saw_number)


def test_grammar_compiles_its_regexes_on_first_use() raises:
    """Loading a grammar compiles nothing; tokenizing compiles what the
    text reaches, once — a ``begin`` together with its ``end`` — and a
    pattern nested in a scope the text never opens stays uncompiled. A
    regex libonig rejects takes its partner down with it, so a ``begin``
    can't open a scope its ``end`` could never close."""
    onig_global_init()
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"match\": \"\\\\bkw\\\\b\", \"name\": \"keyword.test\"},"
        "{\"begin\": \"<<\", \"end\": \">>\", \"name\": \"string.test\","
        " \"patterns\": [{\"match\": \"[0-9]+\", \"name\": \"constant.numeric.test\"}]},"
        "{\"begin\": \"@@\", \"end\": \"(\", \"name\": \"comment.test\"}"
        "], \"repository\": {}}"
    )
    var before = onig_tracked_count()
    var grammar = load_grammar_from_string(grammar_json)
    assert_equal(onig_tracked_count(), before)
    var lines = List[String]()
    lines.append(String("kw plain 12"))
    var highlights = tokenize_with_grammar(grammar, lines)
    assert_equal(len(highlights), 1)
    # The match and the good begin/end pair; not the pattern nested in
    # the scope nothing opened, nor the pair with the uncompilable end.
    assert_equal(onig_tracked_count(), before + 3)
    _ = tokenize_with_grammar(grammar, lines)
    assert_equal(onig_tracked_count(), before + 3)
    # Opening the scope compiles its nested pattern.
    lines.append(String("<< 34 >>"))
    var second_highlights = tokenize_with_grammar(grammar, lines)
    assert_true(len(second_highlights) > 1)
    assert_equal(onig_tracked_count(), before + 4)
    # ``@@`` would match, but its ``end`` is rejected: the pair is dead,
    # so the rest of the line still tokenizes as usual.
    lines.append(String("@@ kw"))
    var third_highlights = tokenize_with_grammar(grammar, lines).to_list()
    assert_equal(onig_tracked_count(), before + 4)
    var saw_kw = False
    for ref highlight in third_highlights:
        if highlight.row == 2:
            assert_true(highlight.attr == highlight_keyword_attr())
            assert_equal(highlight.col_start, 3)
            saw_kw = True
    assert_true(saw_kw)
    grammar.release()
    assert_equal(onig_tracked_count(), before)
    # Released: matches nothing, and compiles nothing afresh.
    assert_equal(len(tokenize_with_grammar(grammar, lines)), 0)
    assert_equal(onig_tracked_count(), before)


def test_backreference_end_regexes_are_released_per_line() raises:
    """Tokenizing a back-referencing grammar leaves no libonig handles.

    A ``\\2``-style ``end`` is the only regex in the system compiled from
    *data* rather than from a grammar file, so nothing else can reclaim
    it: the ``Frame`` that outlives the line stores a pattern index, not
    a handle. Every such compile therefore has to be handed back before
    the line's tokenize returns, on every exit path — which is why the
    release lives in ``_tokenize_line``'s ``finally`` rather than at the
    bottom of the scan, where a raise would skip it.
    """
    onig_global_init()
    var grammar_json = String(
        "{\"scopeName\": \"source.test\", \"patterns\": ["
        "{\"begin\": \"(<)([a-z]+)>\", \"end\": \"(</)(\\\\2)(>)\", "
        "\"name\": \"meta.tag.test\"}"
        "], \"repository\": {}}"
    )
    var grammar = load_grammar_from_string(grammar_json)
    var lines = List[String]()
    for number in range(40):
        lines.append(String("<div>row") + String(number) + String("</div>"))
    # Baseline *after* the grammar's own pattern regexes are compiled
    # (which the first use does): those are owned by the Grammar and
    # released with it, not per line.
    _ = tokenize_with_grammar(grammar, lines)
    var live = onig_tracked_count()
    var highlights = tokenize_with_grammar(grammar, lines).to_list()
    assert_true(len(highlights) > 0)
    # One distinct substituted end regex per line, all handed back.
    assert_equal(onig_tracked_count(), live)
    grammar.release()


def test_html_to_text_decodes_non_ascii_numeric_entities() raises:
    """Numeric entities decode to the real UTF-8 bytes. Each byte used to be
    built with ``chr()``, which encodes a *codepoint*, so ``&#233;`` came
    out as the four-byte mojibake ``Ã©``."""
    var rendered = html_to_text(String("<p>caf&#233; &#x1F525;</p>"))
    assert_true(String("café 🔥") in rendered)


def test_backref_substitution_keeps_non_ascii_captures() raises:
    """A begin capture holding non-ASCII text survives the pack/unpack
    round trip and splices into the end regex byte-for-byte (a heredoc
    delimiter like ``ÉOF`` must match itself, not a re-encoded copy)."""
    var groups = List[String]()
    groups.append(String("<<ÉOF"))
    groups.append(String("ÉOF"))
    var unpacked = _unpack_groups(_pack_groups(groups))
    assert_equal(len(unpacked), 2)
    assert_equal(unpacked[1], String("ÉOF"))
    assert_equal(
        _substitute_backrefs(String("^\\1$"), unpacked), String("^ÉOF$"),
    )


def test_scope_chain_maps_its_innermost_known_scope() raises:
    """A scope chain is read innermost (last) first, the first scope with
    a color wins, unknown scopes are skipped, and stray spaces don't
    produce empty scopes; a chain with no known scope maps to nothing."""
    var a = _scope_attr_in_chain(String("source.x comment.line meta.unknown"))
    assert_true(a.value() == highlight_comment_attr())
    var b = _scope_attr_in_chain(String("comment.line  keyword.operator.x "))
    assert_true(b.value() == highlight_operator_attr())
    var c = _scope_attr_in_chain(String("keyword.control"))
    assert_true(c.value() == highlight_keyword_attr())
    assert_false(_scope_attr_in_chain(String("source.x meta.y")))
    assert_false(_scope_attr_in_chain(String("")))
    assert_false(_scope_attr_in_chain(String("   ")))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()
