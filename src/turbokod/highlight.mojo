"""Syntax highlighting: TextMate grammars (``tm_grammar`` /
``tm_tokenizer``), with a generic per-language tokenizer and a bespoke
Markdown one as fallbacks, plus the ``language=`` / Markdown-fence
injection and Django-tag overlays.

The render pipeline:

  1. ``sync_highlights`` (an ``Editor``, incrementally, through a kept
     ``GrammarRegistry`` and ``HighlightCache``) or the one-off
     ``highlight_for_extension`` produces a buffer's ``Highlight`` spans.
  2. ``Editor`` stores them and overlays them during ``paint`` between
     the plain text pass and the selection pass.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.sys import size_of
from .catalog import catalog_by_language

from .colors import (
    Attr, STYLE_NONE, STYLE_BOLD, STYLE_ITALIC, STYLE_UNDERLINE,
    EDITOR_BG, EDITOR_FG, SYN_KEYWORD, SYN_STRING, SYN_COMMENT, SYN_NUMBER,
    SYN_IDENT, SYN_DECORATOR, SYN_OPERATOR,
)
from .diff import DIFF_ROW_REMOVED, DiffRow
from .grammar_install import (
    built_in_downloadable_grammars, user_grammar_path,
    user_grammar_path_for_ext,
)
from .project_grammars import GrammarOverride
from .case_fold import fold_ascii
from .string_utils import (
    byte_slice, codepoint_at, is_ascii_digit, is_ascii_ident_byte,
    is_ascii_ident_start, is_word_codepoint, starts_with, string_list,
    word_end_from, word_start_before,
)
from .tm_grammar import Grammar, load_grammar_from_file
from .posix import monotonic_ms
from .tm_tokenizer import (
    Frame, StackTable, tokenize_lines_from, tokenize_with_grammar,
)


@fieldwise_init
struct Highlight(ImplicitlyCopyable, Movable):
    """A coloring rule for a contiguous byte span on a single buffer row.

    ``col_end`` is exclusive. ``attr`` replaces only the foreground/background
    on those cells — the underlying glyph is preserved by the editor's render
    pass, so highlights compose with plain text without re-typing it.
    """
    var row: Int
    var col_start: Int
    var col_end: Int
    var attr: Attr


@fieldwise_init
struct _PackedHighlight(ImplicitlyCopyable, Movable):
    """A ``Highlight`` in 12 bytes: a 32-bit row and start column, the
    span's width and the attribute — an index into its
    ``HighlightList``'s table — in 16 bits each. A span wider than
    ``_MAX_SPAN`` is stored as several (``HighlightList.append``)."""
    var row: Int32
    var col_start: Int32
    var width: UInt16
    var attr: UInt16


comptime _MAX_SPAN = 65535


struct HighlightList(Copyable, Movable, Sized):
    """A buffer's highlights, stored compactly: what the tokenizer writes,
    the cache keeps and an ``Editor`` holds for as long as a file is open.

    A ``Highlight`` is 40 bytes — three 64-bit positions and a 16-byte
    ``Attr`` — and a source file has one for every dozen bytes of text, so
    as a ``List[Highlight]`` an open file's highlights outweighed its text
    three to one. Here each is 12: a file's highlights use a few dozen
    distinct attributes at most, kept once in ``attrs``.

    Reads like a list (``len``, ``hls[i]`` gives a ``Highlight``,
    ``append``); ``to_list`` is for the callers that want the plain list —
    one pass over a short text, not something kept."""
    var items: List[_PackedHighlight]
    var attrs: List[Attr]

    def __init__(out self, *, capacity: Int = 0):
        self.items = List[_PackedHighlight](capacity=capacity)
        self.attrs = List[Attr]()

    def __len__(self) -> Int:
        return len(self.items)

    def __getitem__(self, index: Int) -> Highlight:
        var p = self.items[index]
        return Highlight(
            Int(p.row), Int(p.col_start), Int(p.col_start) + Int(p.width),
            self.attrs[Int(p.attr)],
        )

    def row(self, index: Int) -> Int:
        """``self[i].row`` without building the ``Highlight``, for the
        passes over a whole file's."""
        return Int(self.items[index].row)

    def _attr_id(mut self, attr: Attr) -> UInt16:
        # Newest first: a run of tokens tends to repeat the last few.
        var attr_index = len(self.attrs) - 1
        while attr_index >= 0:
            if self.attrs[attr_index] == attr:
                return UInt16(attr_index)
            attr_index -= 1
        if len(self.attrs) >= _MAX_SPAN:
            # More distinct attributes than an index can name (nothing
            # produces that many): the last one stands in.
            return UInt16(len(self.attrs) - 1)
        self.attrs.append(attr)
        return UInt16(len(self.attrs) - 1)

    def append(mut self, h: Highlight):
        var id = self._attr_id(h.attr)
        var start = h.col_start
        var left = max(h.col_end - h.col_start, 0)
        # A span past 64 KB (one token of a minified line) goes in as
        # consecutive pieces; an empty one as it is.
        while True:
            var w = min(left, _MAX_SPAN)
            self.items.append(_PackedHighlight(
                Int32(h.row), Int32(start), UInt16(w), id,
            ))
            start += w
            left -= w
            if left <= 0:
                break

    def extend(
        mut self, other: Self, lo_row: Int = 0, hi_row: Int = 1 << 62,
        row_shift: Int = 0,
    ):
        """Append ``other``'s highlights on rows ``[lo_row, hi_row)``,
        each moved down ``row_shift`` rows."""
        var remap = List[UInt16](capacity=len(other.attrs))
        for ref attr in other.attrs:
            remap.append(self._attr_id(attr))
        for ref item in other.items:
            if Int(item.row) >= lo_row and Int(item.row) < hi_row:
                self.items.append(_PackedHighlight(
                    Int32(Int(item.row) + row_shift), item.col_start, item.width,
                    remap[Int(item.attr)],
                ))

    def clear(mut self):
        self.items.clear()
        self.attrs.clear()

    def copy(self) -> Self:
        var out = Self(capacity=len(self.items))
        out.extend(self)
        return out^

    def to_list(self) -> List[Highlight]:
        var out = List[Highlight](capacity=len(self.items))
        for item_index in range(len(self.items)):
            out.append(self[item_index])
        return out^

    @staticmethod
    def from_list(highlights: List[Highlight]) -> Self:
        var out = Self(capacity=len(highlights))
        for ref highlight in highlights:
            out.append(highlight)
        return out^

    def same_as(self, other: Self) -> Bool:
        """The same highlights in the same order."""
        if len(self.items) != len(other.items):
            return False
        for item_index in range(len(self.items)):
            var a = self.items[item_index]
            var b = other.items[item_index]
            if a.row != b.row or a.col_start != b.col_start \
                    or a.width != b.width \
                    or self.attrs[Int(a.attr)] != other.attrs[Int(b.attr)]:
                return False
        return True


# Public colors. They render against the editor background (``EDITOR_BG``) and
# use the reserved per-token slots, so the active theme controls every token
# hue independently of the chrome palette. The default ("Turbo C++ 3.0") theme
# sets these slots to the classic white/red/cyan/etc. RGB, so the look is
# unchanged until the user picks another theme.
def highlight_keyword_attr() -> Attr:    return Attr(SYN_KEYWORD,   EDITOR_BG, STYLE_NONE)
def highlight_string_attr()  -> Attr:    return Attr(SYN_STRING,    EDITOR_BG, STYLE_NONE)
def highlight_comment_attr() -> Attr:    return Attr(SYN_COMMENT,   EDITOR_BG, STYLE_NONE)
def highlight_number_attr()  -> Attr:    return Attr(SYN_NUMBER,    EDITOR_BG, STYLE_NONE)
def highlight_ident_attr()   -> Attr:    return Attr(SYN_IDENT,     EDITOR_BG, STYLE_NONE)
def highlight_decorator_attr() -> Attr:  return Attr(SYN_DECORATOR, EDITOR_BG, STYLE_NONE)
def highlight_operator_attr()  -> Attr:  return Attr(SYN_OPERATOR,  EDITOR_BG, STYLE_NONE)


# Per-line state passed between calls to ``_highlight_generic_line``.
# ``_HL_NORMAL`` is the default; ``_HL_IN_BLOCK_COMMENT`` (defined
# alongside the generic tokenizer below) means the line opened
# inside an unfinished ``/* ... */`` from a previous row.
comptime _HL_NORMAL          = 0


def highlight_for_extension(
    ext: String, lines: List[String],
) -> List[Highlight]:
    """Dispatch on file extension. Unknown extensions return ``[]``.

    Takes a list of lines rather than the editor's ``TextBuffer`` so the
    module has no upward dependency — the editor simply passes
    ``self.buffer.lines``.

    **Compiles a grammar per call and throws it away**, so this is the
    convenience entry point, not the one to render with. Anything that
    highlights the same buffer more than once — every live editor — wants
    ``highlight_incremental`` (or ``highlight_for_extension_cached``) with
    a ``GrammarRegistry`` it keeps, which is what makes the grammar load
    once per language per process instead of once per call.

    This used to be a separate, subtly divergent implementation of the
    same dispatch that leaked its grammar (and a second one for the
    injection pass) on every call — 500+ libonig handles per call for a
    TypeScript buffer, none of them reclaimable. It's now a thin wrapper:
    a private registry, a full retokenize through the shared path, and a
    ``release`` on the way out. Same answer, nothing stranded, and the
    dispatch/fallback/injection logic exists in exactly one place.
    """
    var registry = GrammarRegistry()
    var cache = HighlightCache()
    # dirty_row=0 means "full retokenize", which is all a cold cache can do.
    var highlights = highlight_incremental(ext, lines, 0, registry, cache)
    # Safe here and only here: ``highlights`` is plain row/column/attr data with
    # no reference back into the grammar, and the registry is local, so
    # nothing can tokenize through it after this point.
    registry.release()
    return highlights^


@fieldwise_init
struct _BundledGrammar(Copyable, Movable):
    """A grammar shipped in-tree: its ``language_id`` and the file
    extensions it highlights. The JSON lives at
    ``src/turbokod/grammars/<language_id>.tmLanguage.json``."""
    var language: String
    var exts: List[String]


def _bundled_grammars() -> List[_BundledGrammar]:
    """The single source of truth for in-tree grammars — both the
    by-extension lookup and the by-``language_id`` (project override)
    lookup derive from it. Adding a grammar is one row here plus the JSON
    file under ``src/turbokod/grammars/``.

    Markdown is bundled but deliberately mapped to no extension: its
    vscode grammar leans on external-grammar embedding (code fences) the
    runtime can't fully resolve, so ``.md`` goes through the dedicated
    ``_highlight_markdown`` fallback instead."""
    var out = List[_BundledGrammar]()
    out.append(_BundledGrammar(String("python"), string_list("py", "pyi", "pyw")))
    out.append(_BundledGrammar(String("mojo"), string_list("mojo", "🔥")))
    out.append(_BundledGrammar(String("rust"), string_list("rs")))
    out.append(_BundledGrammar(String("json"), string_list("json", "jsonc")))
    out.append(_BundledGrammar(String("go"), string_list("go")))
    out.append(_BundledGrammar(String("typescript"), string_list("ts", "tsx")))
    out.append(_BundledGrammar(String("javascript"), string_list("js", "jsx", "mjs", "cjs")))
    out.append(_BundledGrammar(String("ruby"), string_list("rb")))
    out.append(_BundledGrammar(String("cpp"), string_list("c", "h", "cc", "cpp", "cxx", "hpp", "hh", "hxx")))
    out.append(_BundledGrammar(String("shell"), string_list("sh", "bash")))
    out.append(_BundledGrammar(String("sql"), string_list("sql")))
    out.append(_BundledGrammar(String("yaml"), string_list("yaml", "yml")))
    out.append(_BundledGrammar(String("html"), string_list("html", "htm")))
    out.append(_BundledGrammar(String("css"), string_list("css")))
    out.append(_BundledGrammar(String("diff"), string_list("diff", "patch")))
    out.append(_BundledGrammar(String("markdown"), List[String]()))
    out.append(_BundledGrammar(String("rst"), string_list("rst", "rest")))
    return out^


def _bundled_grammar_json(language: String) -> String:
    return String("src/turbokod/grammars/") + language + String(".tmLanguage.json")


def bundled_grammar_languages() -> List[String]:
    """The ``language_id`` of every grammar shipped in-tree, used to
    populate the project-grammar override picker. Downloadable-but-
    unbundled languages (elm, django-html) come from
    ``built_in_downloadable_grammars`` and are merged in by the picker."""
    var out = List[String]()
    for grammar in _bundled_grammars():
        out.append(grammar.language)
    return out^


def _bundled_grammar_path_for_language(language: String) -> String:
    """The bundled grammar JSON path for ``language_id``, or ``""`` when
    no grammar with that id is shipped in-tree."""
    for grammar in _bundled_grammars():
        if grammar.language == language:
            return _bundled_grammar_json(language)
    return String("")


def _grammar_path_for_language(language: String) -> String:
    """Resolve a ``language_id`` to an on-disk grammar JSON path:
    bundled first, then a user-installed grammar at
    ``~/.config/turbokod/languages/<language>/<language>.tmLanguage.json``.
    Empty string when the language is not known anywhere."""
    var bundled = _bundled_grammar_path_for_language(language)
    if len(bundled.as_bytes()) > 0:
        return bundled
    return user_grammar_path(language)


def _grammar_path_for_ext(ext: String) -> String:
    """Map extension → grammar JSON path, relative to project root; empty
    means "no grammar for this extension".

    Falls back to a downloadable grammar the user already accepted the
    install prompt for, sitting at
    ``~/.config/turbokod/languages/<language>/<language>.tmLanguage.json`` —
    empty if the registry doesn't know this extension or the file isn't
    on disk yet, in which case the highlighter degrades to its generic
    per-language fallback."""
    for grammar in _bundled_grammars():
        if ext in grammar.exts:
            return _bundled_grammar_json(grammar.language)
    return user_grammar_path_for_ext(ext)


@fieldwise_init
struct _ResolvedGrammar(Copyable, Movable):
    """Output of ``_resolve_grammar_path``: the JSON path to load and
    the registry key the resulting ``Grammar`` should be cached under.
    Empty ``path`` means no grammar is available for the extension.
    ``cache_key`` is the override's language_id when an override
    fires, the bare extension otherwise — distinct keys so an
    override-bound editor doesn't share a compiled grammar with one
    that wasn't.
    """
    var path: String
    var cache_key: String


def _resolve_grammar_path(
    ext: String, registry: GrammarRegistry,
) -> _ResolvedGrammar:
    """Pick the grammar JSON path for ``ext``, honoring per-project
    overrides held on ``registry``."""
    var language = registry.lookup_override(ext)
    if len(language.as_bytes()) > 0:
        var p = _grammar_path_for_language(language)
        if len(p.as_bytes()) > 0:
            return _ResolvedGrammar(p, language)
    return _ResolvedGrammar(_grammar_path_for_ext(ext), ext)


struct GrammarStore(Movable):
    """The compiled grammars themselves: parallel ``keys`` / ``paths`` /
    ``grammars`` arrays. A ``GrammarRegistry`` reads and fills one — its
    own, or the process-wide one every window shares (``new_grammar_store``).
    """
    var keys: List[String]
    var paths: List[String]
    var grammars: List[Grammar]

    def __init__(out self):
        self.keys = List[String]()
        self.paths = List[String]()
        self.grammars = List[Grammar]()

    def lookup_index(self, key: String, path: String) -> Int:
        """Index of the cached grammar for ``key``, or -1.

        ``key`` is whatever the caller wants to key on — typically the
        file extension (``"rs"``, ``"py"``) or, when a project override
        fires, the ``language_id``. ``path`` is the grammar file the
        caller resolved that key to: an entry recorded against a
        different path is a *miss*, which is how a grammar installed or
        updated mid-session gets picked up without a cache-clearing
        sweep that would leak every other language's regexes.
        """
        for key_index in range(len(self.keys)):
            if self.keys[key_index] == key and self.paths[key_index] == path:
                return key_index
        return -1

    def ensure(mut self, key: String, path: String) raises -> Int:
        """Index of the compiled grammar for ``(key, path)``, loading and
        registering it on a miss. Raises whatever the loader raises — a
        malformed or missing grammar JSON — and registers nothing in that
        case, so the caller can fall back to the generic tokenizer and a
        later call can retry.
        """
        var index = self.lookup_index(key, path)
        if index >= 0:
            return index
        var grammar = load_grammar_from_file(path)
        self.keys.append(key)
        self.paths.append(path)
        self.grammars.append(grammar^)
        return len(self.keys) - 1

    def release(mut self):
        """Free every compiled grammar and empty the store."""
        for ref grammar in self.grammars:
            grammar.release()
        self.keys = List[String]()
        self.paths = List[String]()
        self.grammars = List[Grammar]()


def grammar_store_at(addr: Int) -> Pointer[GrammarStore, MutUnsafeUntrackedOrigin]:
    return Pointer[GrammarStore, MutUnsafeUntrackedOrigin](unsafe_from_address=addr)


def new_grammar_store() -> Int:
    """A heap ``GrammarStore``. The native host makes one for the whole
    process and gives it to every window (``GrammarRegistry.share``), so
    a language's grammar is compiled once however many windows show it;
    that one is never freed."""
    var addr = external_call["malloc", Int](size_of[GrammarStore]())
    grammar_store_at(addr).unsafe_write(GrammarStore())
    return addr


def free_grammar_store(addr: Int):
    """Free a ``new_grammar_store`` nothing reads any more. Its grammars'
    libonig handles are a separate matter: ``GrammarStore.release``."""
    if addr == 0:
        return
    grammar_store_at(addr).unsafe_deinit_pointee()
    _ = external_call["free", Int](addr)


struct GrammarRegistry(Movable):
    """A ``Desktop``'s loaded-grammar cache.

    Multiple ``Editor``s share one ``GrammarRegistry``, so opening
    a second ``.rs`` file after closing the first reuses the
    already-compiled grammar instead of re-parsing the JSON and
    re-allocating ~125 KB-12 MB of regex handles. The natural
    owner is ``Desktop`` (the top-level UI controller); editor
    methods that need it take it as a ``mut`` parameter.

    Storage is a ``GrammarStore``: parallel ``keys`` / ``paths`` /
    ``grammars`` arrays. A linear scan suffices — sessions rarely load
    more than a handful of distinct languages, so the constant factor beats a hash map
    plus the bookkeeping it'd require.

    **Entries are never evicted, and that is load-bearing.**
    ``OnigRegex`` has no destructor — its libonig handles live until
    process exit (see the ``OnigRegex`` doc comment) — so dropping a
    ``Grammar`` reclaims nothing and re-loading one costs its whole
    compiled pattern set again, permanently. ~8 MB for the TypeScript
    grammar. Anything that used to "invalidate the cache" therefore has
    to work by keying differently instead; see ``ensure``.

    Not copyable: it owns its ``GrammarStore`` (``_owns``) and frees it
    in ``__deinit__``, so a copy would free the store twice. Owners
    that copy themselves should construct a fresh registry rather
    than try to copy this one.

    The store is this registry's own, or — in the native app, where each
    window has a ``Desktop`` and so a registry — the one every window
    shares (``share``). Only ``overrides`` is per project either way; an
    entry's key already encodes what the overrides resolved to.
    """
    var _store: Int
    """Address of the ``GrammarStore``."""
    var _owns: Bool
    var overrides: List[GrammarOverride]

    def __init__(out self):
        self._store = new_grammar_store()
        self._owns = True
        self.overrides = List[GrammarOverride]()

    def __deinit__(deinit self):
        # The store's memory only; its compiled regexes go in ``release``.
        if self._owns:
            free_grammar_store(self._store)

    def share(mut self, store: Int):
        """Use the process-wide ``store`` instead of a store of this
        registry's own. Call before anything is highlighted."""
        if store == 0 or store == self._store:
            return
        if self._owns:
            grammar_store_at(self._store)[].release()
            free_grammar_store(self._store)
        self._store = store
        self._owns = False

    def count(self) -> Int:
        """How many grammars are loaded."""
        return len(grammar_store_at(self._store)[].keys)

    def lookup_index(self, key: String, path: String) -> Int:
        """Index of the cached grammar for ``(key, path)``, or -1."""
        return grammar_store_at(self._store)[].lookup_index(key, path)

    def ensure(mut self, key: String, path: String) raises -> Int:
        """Index of the compiled grammar for ``(key, path)``, loading it
        on a miss (see ``GrammarStore.ensure``)."""
        return grammar_store_at(self._store)[].ensure(key, path)

    def release(mut self):
        """Free every compiled grammar and empty the cache.

        The one sanctioned way to shrink this registry. It exists for the
        native host, which builds a ``Desktop`` — and therefore a
        registry — per window: without it, closing a window strands every
        grammar that window had compiled, because libonig's handles are
        owned by the shim's registry rather than by Mojo, so
        ``tk_desktop_free``'s destructor pass can't reach them.

        Hard precondition: nothing may tokenize through this registry
        afterwards. It's not a cache eviction — the grammars are gone, not
        reloadable-on-demand-and-meanwhile-safe. Use it at teardown only;
        for "the mapping changed", see ``set_overrides``, which is
        deliberately non-destructive.

        A no-op on the shared store: other windows are still tokenizing
        through it, and it lives for the process.
        """
        if self._owns:
            grammar_store_at(self._store)[].release()

    def lookup_override(self, ext: String) -> String:
        """Return the configured ``language_id`` for ``ext``, or the
        empty string when no per-project override applies. Used by
        ``_resolve_grammar_path`` to swap the default grammar for the
        one named in ``.turbokod/grammars.json``.
        """
        for ref override in self.overrides:
            if override.ext == ext:
                return override.language_id
        return String("")

    def set_overrides(mut self, var overrides: List[GrammarOverride]):
        """Replace the per-project override map.

        The grammar cache is deliberately *not* dropped. It doesn't need
        to be: a cache entry is keyed by the ``(cache_key, path)`` pair
        the override map resolved to, so changing the map can't make an
        existing entry wrong — the new mapping simply resolves to a
        different key (the override's ``language_id`` rather than the
        bare extension), misses, and loads.

        This used to clear ``keys`` / ``grammars``, on the reasoning that
        it "only runs on project open / close, not on every keystroke".
        That's true of the CPU cost and false of the memory cost: nothing
        frees a compiled grammar's libonig handles, so every project
        open and close leaked the full compiled pattern set of every
        language on screen — ~8 MB with a TypeScript buffer open, per
        switch, for the life of the process."""
        self.overrides = overrides^


struct HighlightCache(Copyable, Movable):
    """Per-``Editor`` incremental tokenizer state.

    Holds the most recently produced highlights and the per-line
    tokenizer stack at end-of-line so the next ``sync_highlights``
    can re-tokenize starting from the dirty row instead of from the
    top of the buffer. Lives on ``Editor`` (one per buffer);
    ``GrammarRegistry`` carries the actual loaded grammars and is
    owned at a higher layer (``Desktop``).

    ``grammar_key`` records the registry key (the extension, or a
    project override's language id) the cached state was produced
    against — when it changes (file_path swap), the per-line state
    is invalidated and the next refresh does a full retokenize.
    """
    var grammar_key: String
    var highlights: HighlightList
    var lent_len: Int
    """``sync_highlights``: ``>= 0`` while the caller's list *is* the
    cached one (``highlights`` is then empty), holding its length."""
    var post_stack_ids: List[Int32]
    """Each line's end-of-line scope stack, as an index into ``stacks`` —
    or -1 for a row whose cached result is void: its text changed, or it
    hasn't been tokenized yet."""
    var pending_row: Int
    """Rows before this are tokenized and right; the next pass resumes
    here — the first voided row. ``len(post_stack_ids)`` when the whole
    buffer is done (``pending`` is then False) — which, for a big file,
    is some frames after it opened: a pass given a ``need_row`` stops once
    the rows on screen are done and its time is up."""
    var spec_lo: Int
    """Rows ``[spec_lo, spec_hi]`` carry *speculative* highlights: the
    window was far below ``pending_row``, so they were tokenized as if
    the row above them were top-level code, to have something to show
    until the real pass gets there (``_speculate``). -1 for none."""
    var spec_hi: Int
    var stacks: StackTable
    var full_passes: Int
    """How many times this cache has started the buffer over from the top
    — what a test asserts on to show an edit took the incremental path."""
    var marker_rows: List[Int32]
    """``sync_highlights``: the rows with a ``language=`` marker, in
    order, when ``marker_lines >= 0`` — the line count they were found
    in. Nearly always empty, and what says the injection overlay has
    nothing to do without searching every line on every edit."""
    var marker_lines: Int

    def __init__(out self):
        self.grammar_key = String("")
        self.highlights = HighlightList()
        self.lent_len = -1
        self.post_stack_ids = List[Int32]()
        self.pending_row = 0
        self.spec_lo = -1
        self.spec_hi = -1
        self.stacks = StackTable()
        self.full_passes = 0
        self.marker_rows = List[Int32]()
        self.marker_lines = -1

    def invalidate(mut self):
        """Drop the per-line state — used when the extension or the
        caller's list shifts in a way the incremental path can't
        reconcile."""
        self.highlights = HighlightList()
        self.lent_len = -1
        self.post_stack_ids = List[Int32]()
        self.pending_row = 0
        self.spec_lo = -1
        self.spec_hi = -1
        self.stacks = StackTable()
        self.marker_lines = -1

    def pending(self) -> Bool:
        """Rows are still waiting to be tokenized (see ``pending_row``)."""
        return self.pending_row < len(self.post_stack_ids)


comptime _STACK_TABLE_LIMIT = 4096


def highlight_for_extension_cached(
    ext: String, lines: List[String],
    mut registry: GrammarRegistry, mut cache: HighlightCache,
) -> List[Highlight]:
    """Non-incremental cached entry point. Always re-tokenizes the
    whole buffer, but reuses the registry's grammars across calls.
    Suitable for callers that don't track which row was edited.

    For the incremental path used by ``Editor`` — re-tokenize only
    from the dirty row down, with early-exit when the tokenizer
    state rejoins the cached state — call
    ``highlight_incremental`` instead.
    """
    return highlight_incremental(ext, lines, 0, registry, cache)


def sync_highlights(
    ext: String, lines: List[String], dirty_row: Int,
    mut registry: GrammarRegistry, mut cache: HighlightCache,
    mut highlights: HighlightList, dirty_max_row: Int = -1,
    need_row: Int = -1, budget_ms: Int = 0, view_top: Int = -1,
):
    """``highlight_incremental`` for a caller that keeps the result in
    ``highlights`` between calls (an ``Editor``), without the buffer's highlights
    being held twice.

    The cache needs the grammar's own output to splice the next edit
    into; the caller needs that plus whatever the injection overlays
    change. For most buffers no overlay can apply, and then the grammar's
    output moves to the caller without a copy and the cache lends it: the
    next call takes it back before tokenizing. A caller that replaced its
    list in between (the length no longer matches) costs a full pass.

    With ``need_row >= 0`` the pass may stop early — once that row is
    tokenized and ``budget_ms`` is spent — leaving ``cache.pending()``
    set: the caller calls again (an ``Editor`` does on its next paint)
    and it resumes. Without, the result is always complete. ``view_top``
    is the first row on screen: when that is far below what has been
    tokenized, its rows are colored speculatively first (``_speculate``)
    rather than making the frame wait for everything above them."""
    var first = dirty_row
    if cache.lent_len >= 0:
        if len(highlights) == cache.lent_len:
            swap(cache.highlights, highlights)
            cache.lent_len = -1
        else:
            cache.invalidate()
            first = 0
    var fallback = _grammar_pass(
        ext, lines, first, registry, cache, dirty_max_row, need_row, budget_ms,
        view_top,
    )
    if fallback:
        highlights = fallback.take()
        cache.marker_lines = -1
        return
    _track_marker_rows(cache, lines, first, dirty_max_row)
    if len(cache.marker_rows) > 0 or _is_markdown_ext(ext) \
            or starts_with(cache.grammar_key, String("django")):
        highlights = cache.highlights.copy()
        _apply_overlays(ext, cache.grammar_key, lines, highlights, registry)
        # "May apply" is a guess from the text: a file that only mentions
        # ``language=`` (in a comment, or naming a language with no
        # grammar) comes back unchanged, and is lent like any other rather
        # than held twice for as long as it's open.
        if not highlights.same_as(cache.highlights):
            return
    highlights = HighlightList()
    swap(highlights, cache.highlights)
    cache.lent_len = len(highlights)


def _track_marker_rows(
    mut cache: HighlightCache, lines: List[String], first: Int,
    last_edited: Int,
):
    """Bring ``cache.marker_rows`` up to date with ``lines``, of which
    rows ``[first, last_edited]`` are new since the last call (and the
    rows below those the old ones the same distance from the end). Only
    the new rows are searched; without knowing which they are — a first
    call, or a line count that changed with no ``last_edited`` — all of
    them."""
    var length = len(lines)
    var n_before = cache.marker_lines
    var last = last_edited if last_edited >= first - 1 else first
    if last >= length:
        last = length - 1
    # Where the unchanged tail began in the lines as they were.
    var tail_before = last + 1 - (length - n_before)
    var rows = List[Int32]()
    var scan_from = 0
    var scan_to = length
    if n_before >= 0 and first > 0 and first <= length \
            and tail_before >= first and tail_before <= n_before \
            and (length == n_before or last_edited >= 0):
        scan_from = first
        scan_to = last + 1
        for ref marker_row in cache.marker_rows:
            if Int(marker_row) < first:
                rows.append(marker_row)
    for r in range(scan_from, scan_to):
        if _find_language_marker(lines[r]):
            rows.append(Int32(r))
    if scan_to < length:
        for ref marker_row in cache.marker_rows:
            var r = Int(marker_row)
            if r >= tail_before:
                rows.append(Int32(r + length - n_before))
    cache.marker_rows = rows^
    cache.marker_lines = length


def _hl_buckets(highlights: List[Highlight], n: Int) -> List[List[Highlight]]:
    """Bucket a flat highlight list by source row (one list per row)."""
    var buckets = List[List[Highlight]]()
    for _ in range(n):
        buckets.append(List[Highlight]())
    for highlight_index in range(len(highlights)):
        var r = highlights[highlight_index].row
        if 0 <= r and r < n:
            buckets[r].append(highlights[highlight_index])
    return buckets^


def diff_row_highlights(
    rows: List[DiffRow],
    before_lines: List[String], after_lines: List[String],
    file_path: String, mut registry: GrammarRegistry,
) -> List[List[Highlight]]:
    """Per-diff-row syntax spans for the inline diff view. Tokenizes both
    sides once (multi-line scopes resolve correctly per side), then maps each
    row to its own side's tokens: context/added rows pull from the after-file
    tokenization, removed rows from the before-file. Returns a list parallel
    to ``rows``; each inner list's ``col_start``/``col_end`` are byte offsets
    into that row's text."""
    var out = List[List[Highlight]]()
    var ext = extension_of(file_path)
    var after_cache = HighlightCache()
    var after_highlights = highlight_for_extension_cached(
        ext, after_lines, registry, after_cache,
    )
    var before_cache = HighlightCache()
    var before_highlights = highlight_for_extension_cached(
        ext, before_lines, registry, before_cache,
    )
    var after_buckets = _hl_buckets(after_highlights, len(after_lines))
    var before_buckets = _hl_buckets(before_highlights, len(before_lines))
    for ref row in rows:
        var source_row = row.src_row
        if row.kind == DIFF_ROW_REMOVED:
            if 0 <= source_row and source_row < len(before_buckets):
                out.append(before_buckets[source_row].copy())
            else:
                out.append(List[Highlight]())
        else:
            if 0 <= source_row and source_row < len(after_buckets):
                out.append(after_buckets[source_row].copy())
            else:
                out.append(List[Highlight]())
    return out^


def highlight_incremental(
    ext: String, lines: List[String], dirty_row: Int,
    mut registry: GrammarRegistry, mut cache: HighlightCache,
    dirty_max_row: Int = -1,
) -> List[Highlight]:
    """Cached + incremental TextMate path.

    ``dirty_row`` is a hint: rows ``< dirty_row`` are guaranteed
    unchanged from the last call, so we can skip re-tokenizing
    them and just fix up rows from ``dirty_row`` down. After
    re-tokenizing those, we compare each line's post-stack against
    the cached one — when they match, we know the tokenizer has
    rejoined its previous trajectory and the rest of the buffer's
    cached highlights are still valid, so we splice rather than
    re-emit them.

    ``dirty_max_row`` is the *highest* row the triggering edit
    touched. For a single-row edit it equals ``dirty_row`` (or is
    left ``-1``) and changes nothing. For an in-place multi-row edit
    that doesn't change the line count — toggle-comment, indent, a
    multi-caret type — it's the bottom of the edited range, and we
    forbid the post-stack early-exit from firing before that row.
    Otherwise the tokenizer would rejoin the cached trajectory at the
    *first* edited row (a single-line comment returns to the base
    stack immediately) and splice stale highlights over the edited
    rows below it.

    When the line count changed, ``dirty_max_row`` is also what says
    where the cached rows below the edit are now (``_move_cached_tail``).

    Falls back to a full retokenize when the cache is cold, the
    extension changed, the line count changed without a
    ``dirty_max_row``, or ``dirty_row`` is 0. Falls through to the
    generic tokenizer when there's no bundled grammar for the extension.
    """
    var fallback = _grammar_pass(ext, lines, dirty_row, registry, cache, dirty_max_row)
    if fallback:
        return fallback.take().to_list()
    if not _overlays_may_apply(ext, cache.grammar_key, lines):
        return cache.highlights.to_list()
    var out = cache.highlights.copy()
    _apply_overlays(ext, cache.grammar_key, lines, out, registry)
    return out.to_list()


def _apply_overlays(
    ext: String, cache_key: String, lines: List[String],
    mut highlights: HighlightList, mut registry: GrammarRegistry,
):
    """The passes layered over a tokenizer's output: ``language=`` /
    Markdown-fence injections, then Django template tags."""
    _apply_intellij_injections(ext, lines, highlights, registry)
    _apply_django_template_overlay(cache_key, lines, highlights)


def _overlays_may_apply(
    ext: String, cache_key: String, lines: List[String],
) -> Bool:
    """False when ``_apply_overlays`` is certain to leave the list alone —
    the common case, which lets ``sync_highlights`` hand the grammar's
    output over without copying it. Conservative: True may still change
    nothing."""
    if _is_markdown_ext(ext) or starts_with(cache_key, String("django")):
        return True
    for ref line in lines:
        if _find_language_marker(line):
            return True
    return False


def _fallback_with_overlays(
    ext: String, cache_key: String, lines: List[String],
    mut registry: GrammarRegistry,
) -> HighlightList:
    var fallback = _fallback_for_extension(ext, lines)
    _apply_overlays(ext, cache_key, lines, fallback, registry)
    return fallback^


def _grammar_pass(
    ext: String, lines: List[String], dirty_row: Int,
    mut registry: GrammarRegistry, mut cache: HighlightCache,
    dirty_max_row: Int, need_row: Int = -1, budget_ms: Int = 0,
    view_top: Int = -1,
) -> Optional[HighlightList]:
    """``highlight_incremental``'s tokenizing half. Leaves the grammar's
    own output (no overlays) in ``cache.highlights`` and returns empty;
    when no grammar applies, returns the generic tokenizer's result with
    the overlays already applied (and ``cache.highlights`` is not it)."""
    var resolved = _resolve_grammar_path(ext, registry)
    var path = resolved.path
    var cache_key = resolved.cache_key
    if len(path.as_bytes()) == 0:
        return _fallback_with_overlays(ext, cache_key, lines, registry)

    # Grammar load — registry hit if the cache_key is already known,
    # else cold load + register. The registry is process-shared so
    # the next ``Editor`` for the same language reuses the same
    # ``Grammar`` instance instead of re-parsing the JSON and
    # re-allocating libonig handles. ``cache_key`` is the language_id
    # when an override fires, the bare extension otherwise — keeping
    # them distinct prevents an override-bound editor from sharing a
    # grammar with one that wasn't.
    var grammar_index: Int
    try:
        grammar_index = registry.ensure(cache_key, path)
    except:
        return _fallback_with_overlays(ext, cache_key, lines, registry)

    # Per-Editor state: invalidate when the cache key changes (either
    # the extension itself moved or the project's override map did).
    if cache.grammar_key != cache_key:
        cache.invalidate()
        cache.grammar_key = cache_key

    # Bring the cache in line with the buffer, then tokenize from where it
    # stops being right. Three cases for the first half:
    #   * nothing to go by — a cold cache, an edit in the first two rows
    #     (``dirty_row`` 0 is also every caller's "anything may have
    #     changed"), or a line count that changed without the caller
    #     saying where the edit ends: start over;
    #   * an edit: void the edited rows' cached results (and move the rows
    #     below it, if the line count changed);
    #   * no edit: a pass that stopped early carries on.
    var n_lines = len(lines)
    # An edit on row R can stale row R-1's cached result, not just R's: a
    # grammar with a multi-line end regex (``end: "\\n..."``) tokenizes row
    # R-1 against ``line[R-1] + "\n" + line[R]``, so row R-1's highlights and
    # post-stack depend on row R's text. Back the edit up one row so that
    # coupling can't leave stale highlights above it.
    var eff_dirty = dirty_row - 1
    var n_cached = len(cache.post_stack_ids)
    var start_over = n_cached == 0
    if not start_over and (dirty_row < n_lines or n_cached != n_lines):
        # The table only ever grows between full passes (a retired stack
        # isn't removed); one that has collected thousands is rebuilt from
        # scratch — but not mid-pass, or a file that needs that many
        # would start over forever.
        if eff_dirty <= 0 or eff_dirty > n_lines or (
            not cache.pending()
            and len(cache.stacks.stacks) >= _STACK_TABLE_LIMIT
        ):
            start_over = True
        elif n_cached != n_lines and not _move_cached_tail(
            cache, n_lines, eff_dirty, dirty_max_row,
        ):
            start_over = True
        else:
            # Void the edited rows, so the pass can't take a stale
            # post-stack for the trajectory it is rejoining — all but the
            # last: matching *its* old post-stack is exactly what says
            # the rows below are untouched. The row above the edit always
            # goes (the coupling above).
            var last = dirty_max_row if dirty_max_row >= eff_dirty else dirty_row
            for r in range(eff_dirty, min(max(last, eff_dirty + 1), n_lines)):
                cache.post_stack_ids[r] = Int32(-1)
            if eff_dirty < cache.pending_row:
                cache.pending_row = eff_dirty
            # The rows moved or changed under any speculative colors.
            cache.spec_lo = -1
            cache.spec_hi = -1
    if start_over:
        _start_over(cache, lines)
    var deadline_ms = 0
    if need_row >= 0 and budget_ms > 0:
        deadline_ms = monotonic_ms() + budget_ms
    # The window is far below what is tokenized — a file opened where it
    # was left, a jump to a definition — and has nothing of its own to
    # show: color its rows on a guess now, and give the real pass its time
    # slice without making the frame wait for it to get there.
    var need = need_row
    if need_row >= 0 and view_top >= 0 and view_top < n_lines \
            and view_top - cache.pending_row > _SPECULATE_GAP_ROWS \
            and cache.post_stack_ids[view_top] == -1:
        var view_bottom = min(view_top + (need_row - view_top) // 2, n_lines - 1)
        if not (cache.spec_lo >= 0 and cache.spec_lo <= view_top
                and view_bottom <= cache.spec_hi):
            _speculate(
                grammar_store_at(registry._store)[].grammars[grammar_index],
                cache, lines, view_top, min(need_row, n_lines - 1),
            )
        need = 0
    while cache.pending():
        var start = cache.pending_row
        var start_stack = List[Frame]()
        if start > 0:
            var above = Int(cache.post_stack_ids[start - 1])
            if above < 0:
                # Can't be: rows before ``pending_row`` are tokenized.
                # Rather than index with it, start over.
                _start_over(cache, lines)
                continue
            start_stack = cache.stacks.stacks[above].copy()
        var new_post = List[Int32]()
        var stable_row = 0
        var rejoined = False
        # Room for a whole first pass's highlights up front: a list that
        # doubles its way to a big file's 80k copies itself a dozen times
        # and leaves as much again behind in outgrown blocks, which the
        # allocator keeps. The excess is left alone: the tail of a large
        # block that is never written is never backed by memory.
        var hint = 0
        if start == 0 and len(cache.highlights) == 0:
            hint = _size_hint(lines) + 64
        var new_highlights = tokenize_lines_from(
            grammar_store_at(registry._store)[].grammars[grammar_index], lines,
            start, start_stack, cache.post_stack_ids, cache.stacks, new_post,
            stable_row, rejoined, need, deadline_ms, hint,
        )
        if len(cache.highlights) == 0:
            cache.highlights = new_highlights^
        else:
            # Splice: cached rows above the pass, what it produced, cached
            # rows from where it stopped (right ones after a rejoin; stale
            # ones, shown until their turn, after an early stop).
            var out = HighlightList(
                capacity=len(cache.highlights) + len(new_highlights),
            )
            out.extend(cache.highlights, 0, start)
            out.extend(new_highlights)
            if stable_row < n_lines:
                out.extend(cache.highlights, stable_row)
            cache.highlights = out^
        for row_index in range(len(new_post)):
            cache.post_stack_ids[start + row_index] = new_post[row_index]
        if not rejoined:
            # The end of the buffer, or enough for this call. Where it
            # stopped is voided: the rows from there may hold an older
            # pass's results, and only that mark says they aren't to be
            # trusted once an edit above moves ``pending_row`` up.
            cache.pending_row = stable_row
            if stable_row < n_lines:
                cache.post_stack_ids[stable_row] = Int32(-1)
            break
        # Right again from here to the next voided row, if there is one.
        var next = stable_row
        while next < n_lines and cache.post_stack_ids[next] != -1:
            next += 1
        cache.pending_row = next

    if not cache.pending() and len(cache.highlights) == 0 \
            and _has_nonempty_line(lines):
        return _fallback_with_overlays(ext, cache_key, lines, registry)
    return None


def _move_cached_tail(
    mut cache: HighlightCache, n_lines: Int, eff_dirty: Int, last_edited: Int,
) -> Bool:
    """Line the cache up with a buffer whose line count changed: the rows
    below ``last_edited`` are the cached rows the same distance from the
    end, so their highlights and post-stacks move with them. False (and
    the cache untouched) when that can't be so — the edit's end isn't
    known, or it leaves fewer rows than the claim needs.

    Without this every Enter, joined line and multi-line paste tokenized
    the whole file again: 70 ms a keystroke in a 19k-line Mojo file, most
    of a second in a 12k-line C one.

    Rows ``[eff_dirty, last_edited)`` get a post-stack no real one equals,
    so the tokenizer can't stop inside the edit; ``last_edited`` itself
    gets that of the cached row just above the moved tail — the state
    the tail was tokenized from, which is what stopping there has to
    match."""
    var n_cached = len(cache.post_stack_ids)
    var delta = n_lines - n_cached
    var tail_old = last_edited + 1 - delta
    if last_edited < eff_dirty or last_edited >= n_lines \
            or tail_old <= eff_dirty or tail_old > n_cached:
        return False
    var posts = List[Int32](capacity=n_lines)
    for r in range(eff_dirty):
        posts.append(cache.post_stack_ids[r])
    for _ in range(eff_dirty, last_edited):
        posts.append(Int32(-1))
    for r in range(tail_old - 1, n_cached):
        posts.append(cache.post_stack_ids[r])
    var highlights = HighlightList(capacity=len(cache.highlights))
    highlights.extend(cache.highlights, 0, eff_dirty)
    highlights.extend(cache.highlights, tail_old, 1 << 62, delta)
    cache.post_stack_ids = posts^
    cache.highlights = highlights^
    return True


comptime _SPECULATE_GAP_ROWS = 300
"""How many untokenized rows above the window make ``_grammar_pass`` color
it speculatively instead of tokenizing down to it in the same call: fewer
than this is a couple of milliseconds, and is simply done."""

comptime _SPECULATE_LEAD_ROWS = 200
"""How far above the window ``_speculate`` looks for a line to start at."""


def _speculate(
    grammar: Grammar, mut cache: HighlightCache, lines: List[String],
    view_top: Int, through: Int,
):
    """Give rows down to ``through`` highlights before the real pass has
    reached them, by tokenizing from a line a little above ``view_top``
    as if nothing were open there.

    The start is the nearest line above the window with no indentation —
    a ``def``, a ``struct``, a function's closing brace — which is right
    wherever such a line is top-level code. Inside a long string or
    comment it isn't, and the rows are colored as code until the real
    pass arrives and replaces them (their post-stacks stay void, so it
    stops at nothing here and trusts none of this). What it buys: a file
    opened 9,000 lines down shows its colors in the first frame instead
    of after everything above has been tokenized."""
    var start = max(view_top - _SPECULATE_LEAD_ROWS, cache.pending_row)
    var r = view_top
    while r > start:
        var bytes = lines[r].as_bytes()
        if len(bytes) > 0 and bytes[0] != 0x20 and bytes[0] != 0x09:
            start = r
            break
        r -= 1
    var table = StackTable()
    var posts = List[Int32]()
    var cached = List[Int32]()
    var stable_row = 0
    var rejoined = False
    var spec = tokenize_lines_from(
        grammar, lines, start, List[Frame](), cached, table, posts,
        stable_row, rejoined, through, 0,
    )
    var out = HighlightList(capacity=len(cache.highlights) + len(spec))
    out.extend(cache.highlights, 0, start)
    out.extend(spec)
    out.extend(cache.highlights, through + 1)
    cache.highlights = out^
    cache.spec_lo = start
    cache.spec_hi = through


def _start_over(mut cache: HighlightCache, lines: List[String]):
    """Void everything cached for ``lines``: every row waits to be
    tokenized, from the top."""
    cache.post_stack_ids = List[Int32](length=len(lines), fill=-1)
    cache.pending_row = 0
    cache.spec_lo = -1
    cache.spec_hi = -1
    cache.stacks.stacks.clear()
    cache.highlights = HighlightList()
    cache.full_passes += 1


def _size_hint(lines: List[String]) -> Int:
    """Room to make for the highlights of ``lines`` when there's no
    earlier pass to go by: one per 8 bytes of text, generous for code."""
    var bytes = 0
    for ref line in lines:
        bytes += line.byte_length()
    return bytes // 8


def _fallback_for_extension(
    ext: String, lines: List[String],
) -> HighlightList:
    """The "no TextMate grammar usable" branch shared by the
    incremental + non-incremental cached entry points: defer to
    the generic per-language tokenizer registry, then return
    empty if even that doesn't cover the extension."""
    if _is_markdown_ext(ext):
        return _highlight_markdown(lines)
    var spec_opt = _language_spec_for_ext(ext)
    if spec_opt:
        return _highlight_generic(lines, spec_opt.value())
    return HighlightList()


def _has_nonempty_line(lines: List[String]) -> Bool:
    """Returns True if ``lines`` contains at least one non-empty
    line. Used to disambiguate "grammar produced nothing" from
    "input was empty so of course nothing was produced."""
    for ref line in lines:
        if len(line.as_bytes()) > 0:
            return True
    return False


# --- shared lexical helpers ------------------------------------------------
#
# Used by ``_highlight_generic_line`` (the fallback per-language tokenizer).


def _is_operator(c: UInt8) -> Bool:
    var v = Int(c)
    return v == 0x2B or v == 0x2D or v == 0x2A or v == 0x2F \
        or v == 0x25 or v == 0x3D or v == 0x3C or v == 0x3E \
        or v == 0x21 or v == 0x26 or v == 0x7C or v == 0x5E \
        or v == 0x7E or v == 0x40 or v == 0x28 or v == 0x29 \
        or v == 0x2E or v == 0x3A or v == 0x5B or v == 0x5D \
        or v == 0x7B or v == 0x7D


# --- editor-side helpers ---------------------------------------------------


def extension_of(path: String) -> String:
    """Return the suffix after the last ``.`` in ``path`` (lowercase),
    or empty string when the basename has no extension."""
    var bytes = path.as_bytes()
    var length = len(bytes)
    var offset = length - 1
    while offset >= 0 and bytes[offset] != 0x2E:
        if bytes[offset] == 0x2F:
            return String("")
        offset -= 1
    if offset < 0:
        return String("")
    return fold_ascii(byte_slice(path, offset + 1, length))


def line_comment_for_extension(ext: String) -> String:
    """Return the line-comment prefix (with trailing space) for ``ext``,
    or empty when the language has no single-line comment syntax.

    Covers the languages our highlighter knows about plus the common
    config-file extensions. Empty result is a signal — callers fall
    back to a sensible default rather than producing invalid syntax.
    """
    match ext:
        # `//` family — C, C++, Rust, Go, JS/TS, Zig, JVM family, Swift, etc.
        case "rs" | "c" | "h" | "cc" | "cpp" | "cxx" | "hpp" | "hh" \
                | "hxx" | "go" | "ts" | "tsx" | "js" | "jsx" | "mjs" \
                | "cjs" | "zig" | "java" | "kt" | "kts" | "scala" \
                | "swift" | "dart" | "cs" | "m" | "mm" | "php" | "jsonc" \
                | "groovy":
            return String("// ")
        # `#` family — Python, Mojo, shells, Ruby, Perl, R, YAML, TOML, configs.
        case "py" | "mojo" | "sh" | "bash" | "zsh" | "fish" | "rb" \
                | "pl" | "pm" | "r" | "yaml" | "yml" | "toml" | "conf" \
                | "ini" | "cfg" | "dockerfile" | "mk" | "makefile" \
                | "gitignore" | "ps1":
            return String("# ")
        # `--` family — SQL, Lua, Haskell, Elm, Ada.
        case "sql" | "lua" | "hs" | "elm" | "ada":
            return String("-- ")
        # `;` family — Lisp dialects, Scheme, assembly.
        case "clj" | "cljs" | "edn" | "lisp" | "scm" | "rkt" | "asm" | "s":
            return String("; ")
        # `%` — TeX/LaTeX, Erlang, Prolog.
        case "tex" | "latex" | "erl" | "prolog":
            return String("% ")
        case _:
            return String("")


def word_at(line: String, col: Int) -> String:
    """Return the identifier surrounding ``col`` (start ≤ col ≤ end), or
    empty string when ``col`` isn't on an identifier codepoint. Walks
    by UTF-8 codepoint so non-ASCII letters (``ä``, Cyrillic, CJK)
    cluster with their neighbors rather than splitting the word."""
    if col < 0 or col >= len(line.as_bytes()) \
            or not is_word_codepoint(codepoint_at(line, col)[0]):
        return String("")
    return byte_slice(line, word_start_before(line, col), word_end_from(line, col))


def template_include_at(line: String, col: Int) -> String:
    """Return the quoted string covering ``col`` when that string sits
    inside a Django/Jinja template tag (``{% ... %}`` or ``{{ ... }}``),
    or empty otherwise.

    Powers Cmd+click on the filename in ``{% include "a/b.html" %}`` /
    ``{% extends "base.html" %}`` — the host resolves the returned path
    against the project's template dirs and opens it. We deliberately
    return the string for *any* tag (not just ``include``/``extends``):
    resolution downstream only opens a match if a real file exists, so a
    non-path string like ``{% trans "Hi" %}`` simply finds nothing and
    falls through to the usual go-to-definition path.
    """
    var bytes = line.as_bytes()
    var length = len(bytes)
    if col < 0 or col > length:
        return String("")
    var in_tag = False
    var byte_offset = 0
    while byte_offset < length:
        # Tag open: ``{%`` or ``{{``.
        if not in_tag and byte_offset + 1 < length and bytes[byte_offset] == 0x7B \
                and (bytes[byte_offset + 1] == 0x25 or bytes[byte_offset + 1] == 0x7B):
            in_tag = True
            byte_offset += 2
            continue
        # Tag close: ``%}`` or ``}}``.
        if in_tag and byte_offset + 1 < length and (bytes[byte_offset] == 0x25 or bytes[byte_offset] == 0x7D) \
                and bytes[byte_offset + 1] == 0x7D:
            in_tag = False
            byte_offset += 2
            continue
        # Quoted string inside a tag. Bound the scan to the tag interior:
        # stop at the closing quote *or* the tag close (``%}`` / ``}}``) so
        # an unterminated/odd-quoted string can never drag the tag-closing
        # syntax into the path (``'…/index.css` with no closing quote must
        # not yield ``…/index.css %}``).
        if in_tag and (bytes[byte_offset] == 0x22 or bytes[byte_offset] == 0x27):
            var quote = bytes[byte_offset]
            var start = byte_offset + 1
            var offset = start
            var found_quote = False
            while offset < length:
                if bytes[offset] == quote:
                    found_quote = True
                    break
                if offset + 1 < length and (bytes[offset] == 0x25 or bytes[offset] == 0x7D) \
                        and bytes[offset + 1] == 0x7D:
                    break
                offset += 1
            if col >= start and col < offset:
                # Trim trailing whitespace so a missing closing quote (scan
                # stopped at ``%}``/EOL) still yields a clean path.
                var e = offset
                while e > start and (bytes[e - 1] == 0x20 or bytes[e - 1] == 0x09):
                    e -= 1
                return String(StringSpan(unsafe_from_utf8=bytes[start:e]))
            if not found_quote:
                return String("")
            byte_offset = offset + 1
            continue
        byte_offset += 1
    return String("")


@fieldwise_init
struct DefinitionRequest(ImplicitlyCopyable, Movable):
    """Payload emitted by the editor when the user Cmd+clicks an
    identifier (delivered by iTerm2 as Left+Alt). Hosts can poll
    ``Editor.consume_definition_request()`` and forward the request to
    whichever LSP client they end up wiring in."""
    var row: Int
    var col: Int
    var word: String


@fieldwise_init
struct EditorContextMenuRequest(ImplicitlyCopyable, Movable):
    """Payload emitted when the user right-clicks plain identifier text
    (not a diagnostic squiggle or a breakpoint gutter dot). Hosts poll
    ``Editor.consume_context_menu_request()`` and open a popup of
    symbol actions (Rename / Go to Definition / Find References) anchored
    at ``(anchor_x, anchor_y)``. ``row`` / ``col`` are the buffer
    coordinates under the click and ``word`` is the identifier there, so
    the host can act without re-resolving the hit."""
    var row: Int
    var col: Int
    var word: String
    var anchor_x: Int
    var anchor_y: Int


@fieldwise_init
struct CompletionRequest(ImplicitlyCopyable, Movable):
    """Payload emitted by the editor when the user invokes completion
    (Ctrl+Space). Hosts poll ``Editor.consume_completion_request()`` and
    forward to whichever LSP client owns the file's language.

    ``row`` / ``col`` are the cursor position when the request was
    triggered; ``prefix_start_col`` is where the identifier currently
    under the cursor begins, so the host can replace that span with
    the selected completion text without re-scanning the line.

    ``manual`` is True when the user explicitly invoked completion
    (Ctrl+Space / bound action), False when the request was stamped by
    the as-you-type auto-trigger. Hosts use it to decide whether an
    empty response should surface a ``<no completion found>`` message
    (manual: yes — the user is waiting on feedback) or be silently
    dropped (auto: noise)."""
    var row: Int
    var col: Int
    var prefix_start_col: Int
    var manual: Bool


@fieldwise_init
struct HoverRequest(ImplicitlyCopyable, Movable):
    """Payload emitted by the editor when the user dwell-hovers over an
    identifier. Hosts poll ``Editor.consume_hover_request()`` and forward
    to ``LspManager.request_hover`` for the matching language; the
    response is routed back via ``Editor.set_hover_result``."""
    var row: Int
    var col: Int


# --- generic registry-driven tokenizer ------------------------------------
#
# Pragmatic stand-in for a TextMate / tree-sitter integration: a tiny
# config struct that captures the cross-language commonalities (line
# comment marker, block-comment delimiters, string quotes, keyword set)
# plus a single hand-rolled tokenizer that walks each line under that
# config. Adding a new language is one entry in ``_language_spec_for_ext``.
#
# This is deliberately less expressive than TextMate. It nails the
# "looks like code, not a wall of text" job for the C/C++/Rust/Go/JS
# family plus shells, JSON, YAML — the languages whose lexical surface
# is very similar. Anything that needs context-sensitive parsing
# (template literals, string interpolation, heredocs, raw strings with
# variable hash counts) falls back to "good enough" — the unhandled
# construct usually still gets a sensible color, just not a perfect one.


comptime _HL_IN_BLOCK_COMMENT = 5


struct LangSpec(Copyable, Movable):
    """Per-language config for the generic tokenizer.

    All fields are byte-strings — the tokenizer compares them with
    ``as_bytes()`` rather than going through Mojo's string protocol.
    Empty strings are sentinel values: an empty ``line_comment`` means
    "this language has no line comments" and the tokenizer skips that
    branch entirely. ``quotes`` is a flat byte string; each byte in it
    independently opens/closes a string literal of that quote.
    """
    var keywords: List[String]
    var line_comment: String     # e.g. "//" or "#"
    var block_open: String       # e.g. "/*" or "" (no block comments)
    var block_close: String      # e.g. "*/" or ""
    var quotes: String           # e.g. "\"'`" — each byte is a quote

    def __init__(
        out self, var keywords: List[String], var line_comment: String,
        var block_open: String, var block_close: String, var quotes: String,
    ):
        self.keywords = keywords^
        self.line_comment = line_comment^
        self.block_open = block_open^
        self.block_close = block_close^
        self.quotes = quotes^


def _language_spec_for_ext(ext: String) -> Optional[LangSpec]:
    """Registry: extension → spec, or ``None`` for unknown.

    Linear scan; the table is small. Languages that share lexical
    structure (C/C++, JS/TS, etc.) reuse the same spec under different
    extensions so a fix to keywords/strings benefits all of them at once.
    """
    match ext:
        # --- C-family (// + /*..*/, double + single quotes) ---------------
        case "rs":
            return _spec_rust()
        case "c" | "h" | "cc" | "cpp" | "cxx" | "hpp" | "hh" | "hxx":
            return _spec_c()
        case "go":
            return _spec_go()
        case "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs":
            return _spec_ts()
        case "zig":
            return _spec_zig()
        case "java" | "kt" | "kts" | "scala" | "swift":
            return _spec_jvm_like()
        # --- shell / Ruby (# comments, single + double + backtick) -------
        case "sh" | "bash":
            return _spec_bash()
        case "rb":
            return _spec_ruby()
        # --- data formats ------------------------------------------------
        case "json" | "jsonc":
            return _spec_json()
        case "yaml" | "yml":
            return _spec_yaml()
        case "toml":
            return _spec_toml()
        case _:
            return Optional[LangSpec]()


def _spec_rust() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("as"), String("async"), String("await"), String("break"),
            String("const"), String("continue"), String("crate"),
            String("dyn"), String("else"), String("enum"), String("extern"),
            String("false"), String("fn"), String("for"), String("if"),
            String("impl"), String("in"), String("let"), String("loop"),
            String("match"), String("mod"), String("move"), String("mut"),
            String("pub"), String("ref"), String("return"), String("self"),
            String("Self"), String("static"), String("struct"),
            String("super"), String("trait"), String("true"), String("type"),
            String("unsafe"), String("use"), String("where"), String("while"),
            # Common type names and "primitive" identifiers worth coloring.
            String("bool"), String("char"), String("str"), String("String"),
            String("i8"), String("i16"), String("i32"), String("i64"),
            String("i128"), String("isize"), String("u8"), String("u16"),
            String("u32"), String("u64"), String("u128"), String("usize"),
            String("f32"), String("f64"), String("Vec"), String("Option"),
            String("Result"), String("None"), String("Some"), String("Ok"),
            String("Err"), String("Box"),
        ),
        String("//"), String("/*"), String("*/"), String("\"'"),
    )


def _spec_c() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("auto"), String("break"), String("case"), String("char"),
            String("class"), String("const"), String("constexpr"),
            String("continue"), String("default"), String("delete"),
            String("do"), String("double"), String("else"), String("enum"),
            String("explicit"), String("export"), String("extern"),
            String("false"), String("float"), String("for"), String("friend"),
            String("goto"), String("if"), String("inline"), String("int"),
            String("long"), String("namespace"), String("new"),
            String("noexcept"), String("nullptr"), String("operator"),
            String("private"), String("protected"), String("public"),
            String("register"), String("return"), String("short"),
            String("signed"), String("sizeof"), String("static"),
            String("struct"), String("switch"), String("template"),
            String("this"), String("throw"), String("true"), String("try"),
            String("typedef"), String("typename"), String("union"),
            String("unsigned"), String("using"), String("virtual"),
            String("void"), String("volatile"), String("while"),
            String("size_t"), String("ssize_t"), String("uint8_t"),
            String("uint16_t"), String("uint32_t"), String("uint64_t"),
            String("int8_t"), String("int16_t"), String("int32_t"),
            String("int64_t"), String("bool"),
        ),
        String("//"), String("/*"), String("*/"), String("\"'"),
    )


def _spec_go() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("break"), String("case"), String("chan"), String("const"),
            String("continue"), String("default"), String("defer"),
            String("else"), String("fallthrough"), String("for"),
            String("func"), String("go"), String("goto"), String("if"),
            String("import"), String("interface"), String("map"),
            String("package"), String("range"), String("return"),
            String("select"), String("struct"), String("switch"),
            String("type"), String("var"), String("nil"), String("true"),
            String("false"), String("iota"),
            String("string"), String("int"), String("int8"), String("int16"),
            String("int32"), String("int64"), String("uint"), String("uint8"),
            String("uint16"), String("uint32"), String("uint64"),
            String("uintptr"), String("byte"), String("rune"),
            String("float32"), String("float64"), String("complex64"),
            String("complex128"), String("bool"), String("error"),
        ),
        String("//"), String("/*"), String("*/"), String("\"'`"),
    )


def _spec_ts() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("abstract"), String("any"), String("as"), String("async"),
            String("await"), String("boolean"), String("break"),
            String("case"), String("catch"), String("class"),
            String("const"), String("constructor"), String("continue"),
            String("debugger"), String("declare"), String("default"),
            String("delete"), String("do"), String("else"), String("enum"),
            String("export"), String("extends"), String("false"),
            String("finally"), String("for"), String("from"),
            String("function"), String("get"), String("if"),
            String("implements"), String("import"), String("in"),
            String("instanceof"), String("interface"), String("is"),
            String("keyof"), String("let"), String("module"), String("namespace"),
            String("never"), String("new"), String("null"), String("number"),
            String("object"), String("of"), String("package"),
            String("private"), String("protected"), String("public"),
            String("readonly"), String("return"), String("set"),
            String("static"), String("string"), String("super"),
            String("switch"), String("symbol"), String("this"),
            String("throw"), String("true"), String("try"), String("type"),
            String("typeof"), String("undefined"), String("unknown"),
            String("var"), String("void"), String("while"), String("with"),
            String("yield"),
        ),
        String("//"), String("/*"), String("*/"), String("\"'`"),
    )


def _spec_zig() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("addrspace"), String("align"), String("allowzero"),
            String("and"), String("anyframe"), String("anytype"),
            String("asm"), String("async"), String("await"), String("break"),
            String("callconv"), String("catch"), String("comptime"),
            String("const"), String("continue"), String("defer"),
            String("else"), String("enum"), String("errdefer"), String("error"),
            String("export"), String("extern"), String("fn"), String("for"),
            String("if"), String("inline"), String("noalias"), String("nosuspend"),
            String("null"), String("opaque"), String("or"), String("orelse"),
            String("packed"), String("pub"), String("resume"), String("return"),
            String("linksection"), String("struct"), String("suspend"),
            String("switch"), String("test"), String("threadlocal"),
            String("true"), String("false"), String("try"), String("union"),
            String("unreachable"), String("usingnamespace"), String("var"),
            String("volatile"), String("while"),
            String("void"), String("bool"), String("isize"), String("usize"),
            String("u8"), String("u16"), String("u32"), String("u64"),
            String("i8"), String("i16"), String("i32"), String("i64"),
            String("f32"), String("f64"), String("comptime_int"),
            String("comptime_float"), String("type"),
        ),
        String("//"), String(""), String(""), String("\"'"),
    )


def _spec_jvm_like() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("abstract"), String("as"), String("break"), String("case"),
            String("catch"), String("class"), String("const"), String("continue"),
            String("data"), String("def"), String("default"), String("do"),
            String("else"), String("enum"), String("extends"), String("extension"),
            String("false"), String("final"), String("finally"), String("for"),
            String("fun"), String("if"), String("implements"), String("import"),
            String("in"), String("instanceof"), String("interface"), String("internal"),
            String("is"), String("lazy"), String("let"), String("match"), String("native"),
            String("new"), String("null"), String("object"), String("open"), String("operator"),
            String("override"), String("package"), String("private"), String("protected"),
            String("public"), String("return"), String("sealed"), String("static"),
            String("struct"), String("super"), String("switch"), String("synchronized"),
            String("this"), String("throw"), String("throws"), String("trait"),
            String("transient"), String("true"), String("try"), String("typealias"),
            String("val"), String("var"), String("void"), String("volatile"),
            String("when"), String("where"), String("while"), String("yield"),
        ),
        String("//"), String("/*"), String("*/"), String("\"'"),
    )


def _spec_bash() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("if"), String("then"), String("else"), String("elif"),
            String("fi"), String("for"), String("in"), String("do"),
            String("done"), String("while"), String("until"), String("case"),
            String("esac"), String("function"), String("return"),
            String("break"), String("continue"), String("local"),
            String("export"), String("readonly"), String("declare"),
            String("typeset"), String("set"), String("unset"), String("trap"),
            String("source"), String("alias"), String("eval"), String("exec"),
            String("exit"), String("shift"),
        ),
        String("#"), String(""), String(""), String("\"'`"),
    )


def _spec_ruby() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("alias"), String("and"), String("begin"), String("break"),
            String("case"), String("class"), String("def"), String("defined?"),
            String("do"), String("else"), String("elsif"), String("end"),
            String("ensure"), String("false"), String("for"), String("if"),
            String("in"), String("module"), String("next"), String("nil"),
            String("not"), String("or"), String("redo"), String("rescue"),
            String("retry"), String("return"), String("self"), String("super"),
            String("then"), String("true"), String("undef"), String("unless"),
            String("until"), String("when"), String("while"), String("yield"),
            String("require"), String("require_relative"), String("attr_reader"),
            String("attr_writer"), String("attr_accessor"),
        ),
        String("#"), String(""), String(""), String("\"'`"),
    )


def _spec_json() -> Optional[LangSpec]:
    # JSONC supports // and /*..*/; plain JSON doesn't, but accepting them
    # is harmless on a strict file (they just won't appear).
    return LangSpec(
        string_list(String("true"), String("false"), String("null")),
        String("//"), String("/*"), String("*/"), String("\""),
    )


def _spec_yaml() -> Optional[LangSpec]:
    return LangSpec(
        string_list(
            String("true"), String("false"), String("null"), String("yes"),
            String("no"), String("on"), String("off"),
        ),
        String("#"), String(""), String(""), String("\"'"),
    )


def _spec_toml() -> Optional[LangSpec]:
    return LangSpec(
        string_list(String("true"), String("false")),
        String("#"), String(""), String(""), String("\"'"),
    )


# --- Markdown -------------------------------------------------------------
#
# Markdown isn't keyword/comment/string-shaped, so the generic ``LangSpec``
# tokenizer produces nothing useful for it, and the vscode TextMate grammar
# leans on ``while``-rules our runtime doesn't implement (which is why
# ``.md`` rendered uncolored before this). This is a small bespoke
# tokenizer covering the constructs that actually carry meaning in a
# ``.md`` file: fenced code blocks (the one cross-line state), ATX
# headings, blockquotes, list markers, thematic breaks, and the inline run
# of ``code``, ``**bold**``, ``*italic*``, and ``[links](url)``. Spans are
# byte offsets like every other highlighter here.


def _is_markdown_ext(ext: String) -> Bool:
    return (ext == String("md") or ext == String("markdown")
            or ext == String("mdown") or ext == String("mkd")
            or ext == String("mkdn") or ext == String("mdx"))


def _md_heading_attr()   -> Attr: return Attr(SYN_KEYWORD, EDITOR_BG, STYLE_BOLD)
def _md_code_attr()      -> Attr: return Attr(SYN_STRING,  EDITOR_BG, STYLE_NONE)
def _md_fence_attr()     -> Attr: return Attr(SYN_COMMENT, EDITOR_BG, STYLE_NONE)
def _md_quote_attr()     -> Attr: return Attr(SYN_COMMENT, EDITOR_BG, STYLE_ITALIC)
def _md_marker_attr()    -> Attr: return Attr(SYN_OPERATOR, EDITOR_BG, STYLE_NONE)
def _md_bold_attr()      -> Attr: return Attr(EDITOR_FG,   EDITOR_BG, STYLE_BOLD)
def _md_italic_attr()    -> Attr: return Attr(EDITOR_FG,   EDITOR_BG, STYLE_ITALIC)
def _md_link_text_attr() -> Attr: return Attr(SYN_IDENT,   EDITOR_BG, STYLE_UNDERLINE)
def _md_link_url_attr()  -> Attr: return Attr(SYN_STRING,  EDITOR_BG, STYLE_NONE)


@fieldwise_init
struct _MdRun(Copyable, Movable):
    """A run of identical bytes: which byte, and how many."""
    var char: UInt8
    var length: Int


def _md_fence_run(line: String, start: Int) -> _MdRun:
    """Run of backticks/tildes at ``start`` — the fence opener shape.
    ``length`` is 0 when ``start`` isn't a backtick or tilde."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    if start >= length:
        return _MdRun(0, 0)
    var c = bytes[start]
    if c != 0x60 and c != 0x7E:  # ` or ~
        return _MdRun(c, 0)
    var offset = start
    while offset < length and bytes[offset] == c:
        offset += 1
    return _MdRun(c, offset - start)


def _md_only_ws_after(line: String, start: Int) -> Bool:
    """Is everything from ``start`` to end-of-line whitespace? Used to
    validate a closing fence (no info string allowed after it)."""
    var bytes = line.as_bytes()
    var offset = start
    while offset < len(bytes):
        if bytes[offset] != 0x20 and bytes[offset] != 0x09:
            return False
        offset += 1
    return True


def _md_is_hr(line: String, indent: Int) -> Bool:
    """Thematic break: 3+ of ``-``/``*``/``_`` and nothing else but
    spaces (e.g. ``---``, ``* * *``)."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    if indent >= length:
        return False
    var c = bytes[indent]
    if c != 0x2D and c != 0x2A and c != 0x5F:  # - * _
        return False
    var count = 0
    var offset = indent
    while offset < length:
        var ch = bytes[offset]
        if ch == c:
            count += 1
        elif ch != 0x20 and ch != 0x09:
            return False
        offset += 1
    return count >= 3


def _md_list_marker_len(line: String, indent: Int) -> Int:
    """Length of the list marker at ``indent`` (the ``-``/``*``/``+`` or
    the ``1.``/``2)`` run, not counting the required trailing space), or
    0 when there's no marker."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    if indent >= length:
        return 0
    var c = bytes[indent]
    # Bullet: - * + then a space/tab.
    if c == 0x2D or c == 0x2A or c == 0x2B:
        if indent + 1 < length and (bytes[indent + 1] == 0x20 or bytes[indent + 1] == 0x09):
            return 1
        return 0
    # Ordered: digits then . or ) then a space/tab.
    if is_ascii_digit(c):
        var offset = indent
        while offset < length and is_ascii_digit(bytes[offset]):
            offset += 1
        if offset < length and (bytes[offset] == 0x2E or bytes[offset] == 0x29):  # . or )
            var marker_end = offset + 1
            if marker_end < length and (bytes[marker_end] == 0x20 or bytes[marker_end] == 0x09):
                return marker_end - indent
    return 0


def _md_find_tick_close(line: String, start: Int, ticks: Int) -> Int:
    """Index of the next run of exactly ``ticks`` backticks at/after
    ``start`` (the inline-code closer), or -1."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = start
    while offset < length:
        if bytes[offset] == 0x60:
            var run = 0
            var byte_offset = offset
            while byte_offset < length and bytes[byte_offset] == 0x60:
                run += 1
                byte_offset += 1
            if run == ticks:
                return offset
            offset = byte_offset
        else:
            offset += 1
    return -1


def _md_try_emphasis(
    line: String, row: Int, index: Int, mut out: HighlightList,
) -> Int:
    """Try to color a ``*``/``_`` emphasis span starting at ``index``. Two
    markers → bold, one → italic. Returns bytes consumed, or 0 if it
    isn't a well-formed span (no closer, or wraps whitespace)."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var c = bytes[index]
    var run = 0
    var offset = index
    while offset < length and bytes[offset] == c:
        run += 1
        offset += 1
    var marker = 2 if run >= 2 else 1
    var open_end = index + marker
    # An opener can't be followed by whitespace (``* not emphasis``).
    if open_end >= length or bytes[open_end] == 0x20 or bytes[open_end] == 0x09:
        return 0
    var byte_offset = open_end
    while byte_offset < length:
        if bytes[byte_offset] == 0x5C and byte_offset + 1 < length:  # backslash escape
            byte_offset += 2
            continue
        if bytes[byte_offset] == c:
            var closing_run = 0
            var m = byte_offset
            while m < length and bytes[m] == c:
                closing_run += 1
                m += 1
            # A closer can't be preceded by whitespace.
            if closing_run >= marker and bytes[byte_offset - 1] != 0x20 and bytes[byte_offset - 1] != 0x09:
                var attr = _md_bold_attr() if marker == 2 else _md_italic_attr()
                out.append(Highlight(row, index, byte_offset + marker, attr))
                return (byte_offset + marker) - index
            byte_offset = m
            continue
        byte_offset += 1
    return 0


def _md_try_link(
    line: String, row: Int, index: Int, mut out: HighlightList,
) -> Int:
    """Try to color a ``[text](url)`` or ``![alt](url)`` link starting at
    ``index``: link text gets the link-text attr, the URL the url attr.
    Returns bytes consumed, or 0 if the shape doesn't match."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var p = index
    if bytes[p] == 0x21:  # ! (image)
        p += 1
    if p >= length or bytes[p] != 0x5B:  # [
        return 0
    var text_start = p + 1
    var q = text_start
    var depth = 1
    while q < length:
        if bytes[q] == 0x5C and q + 1 < length:
            q += 2
            continue
        if bytes[q] == 0x5B:
            depth += 1
        elif bytes[q] == 0x5D:  # ]
            depth -= 1
            if depth == 0:
                break
        q += 1
    if q >= length or bytes[q] != 0x5D:
        return 0
    var text_end = q
    var paren = q + 1
    if paren >= length or bytes[paren] != 0x28:  # (
        return 0
    var url_start = paren + 1
    var r = url_start
    while r < length and bytes[r] != 0x29:  # )
        r += 1
    if r >= length:
        return 0
    if text_end > text_start:
        out.append(Highlight(row, text_start, text_end, _md_link_text_attr()))
    if r > url_start:
        out.append(Highlight(row, url_start, r, _md_link_url_attr()))
    return (r + 1) - index


def _md_inline(
    line: String, row: Int, start: Int, mut out: HighlightList,
):
    """Scan the inline span ``[start, eol)`` for code, emphasis, and
    links. Plain text is left uncolored (the editor paints it as the
    default foreground)."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = start
    while offset < length:
        var c = bytes[offset]
        if c == 0x5C and offset + 1 < length:  # backslash escape
            offset += 2
            continue
        if c == 0x60:  # inline code `...`
            var ticks = 0
            var byte_offset = offset
            while byte_offset < length and bytes[byte_offset] == 0x60:
                ticks += 1
                byte_offset += 1
            var close = _md_find_tick_close(line, byte_offset, ticks)
            if close >= 0:
                out.append(Highlight(row, offset, close + ticks, _md_code_attr()))
                offset = close + ticks
                continue
            offset = byte_offset
            continue
        if c == 0x5B or (c == 0x21 and offset + 1 < length and bytes[offset + 1] == 0x5B):
            var used = _md_try_link(line, row, offset, out)
            if used > 0:
                offset += used
                continue
        if c == 0x2A or c == 0x5F:  # * or _
            var used = _md_try_emphasis(line, row, offset, out)
            if used > 0:
                offset += used
                continue
        offset += 1


def _highlight_markdown(lines: List[String]) -> HighlightList:
    """Bespoke Markdown highlighter — see the section comment above."""
    var out = HighlightList(capacity=_size_hint(lines))
    var in_fence = False
    var fence_char = UInt8(0)
    var fence_len = 0
    for row in range(len(lines)):
        var line = lines[row]
        var bytes = line.as_bytes()
        var length = len(bytes)

        var indent = 0
        while indent < length and (bytes[indent] == 0x20 or bytes[indent] == 0x09):
            indent += 1

        var fence = _md_fence_run(line, indent)

        # Inside a fenced code block: every line is code until the
        # matching closing fence (same char, length >= opener, only
        # whitespace after).
        if in_fence:
            if (fence.char == fence_char and fence.length >= fence_len
                    and _md_only_ws_after(line, indent + fence.length)):
                in_fence = False
                fence_char = 0
                fence_len = 0
                if length > 0:
                    out.append(Highlight(row, 0, length, _md_fence_attr()))
            elif length > 0:
                out.append(Highlight(row, 0, length, _md_code_attr()))
            continue

        # Opening fence (``` or ~~~, optionally with an info string).
        if fence.length >= 3:
            in_fence = True
            fence_char = fence.char
            fence_len = fence.length
            if length > 0:
                out.append(Highlight(row, 0, length, _md_fence_attr()))
            continue

        # ATX heading: 1-6 '#' then a space or end-of-line.
        if indent < length and bytes[indent] == 0x23:  # '#'
            var h = indent
            while h < length and bytes[h] == 0x23:
                h += 1
            var hashes = h - indent
            if hashes <= 6 and (h >= length or bytes[h] == 0x20 or bytes[h] == 0x09):
                out.append(Highlight(row, 0, length, _md_heading_attr()))
                continue

        # Thematic break (checked before list markers so ``* * *`` and
        # ``---`` don't read as a bullet).
        if _md_is_hr(line, indent):
            out.append(Highlight(row, 0, length, _md_fence_attr()))
            continue

        # Blockquote: whole line tinted; quoted markup still reads.
        if indent < length and bytes[indent] == 0x3E:  # '>'
            out.append(Highlight(row, 0, length, _md_quote_attr()))
            continue

        # List marker, then inline scan over the rest.
        var content_start = indent
        var marker_length = _md_list_marker_len(line, indent)
        if marker_length > 0:
            out.append(Highlight(row, indent, indent + marker_length, _md_marker_attr()))
            content_start = indent + marker_length

        _md_inline(line, row, content_start, out)
    return out^


def _highlight_generic(
    lines: List[String], spec: LangSpec,
) -> HighlightList:
    var out = HighlightList(capacity=_size_hint(lines))
    var state = _HL_NORMAL
    for row in range(len(lines)):
        state = _highlight_generic_line(lines[row], row, state, spec, out)
    return out^


def _highlight_generic_line(
    line: String, row: Int, state_in: Int, spec: LangSpec,
    mut out: HighlightList,
) -> Int:
    """Single-line tokenizer driven by ``spec``. Returns the post-line
    state so block comments can span multiple lines without us having
    to re-scan from the top of the buffer.

    The match order: block
    comment continuation first, then per-character: line comment,
    block-comment open, string, identifier/keyword, number, operator
    run. Unknown bytes are skipped silently (i.e. left uncolored), so
    the editor still paints them as plain text.
    """
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = 0
    var state = state_in

    # Pre-extract needle byte strings as ``List[UInt8]``. We can't pass
    # ``Span`` around the helpers without drowning in origin parameters,
    # so we copy once up front (these are 0-3 bytes each) and check
    # prefix equality via ``_bytes_match_at``.
    var block_open = _to_bytes_list(spec.block_open)
    var block_close = _to_bytes_list(spec.block_close)
    var line_comment = _to_bytes_list(spec.line_comment)
    var quote_bytes = _to_bytes_list(spec.quotes)

    # Continuation of a block comment from a prior line.
    if state == _HL_IN_BLOCK_COMMENT:
        var attr = highlight_comment_attr()
        if len(block_close) == 0:
            # Spec changed under us? Bail out conservatively.
            return _HL_NORMAL
        var close_offset = 0
        var found = -1
        while close_offset + len(block_close) <= length:
            if _bytes_match_at(line, close_offset, block_close):
                found = close_offset
                break
            close_offset += 1
        if found < 0:
            if length > 0:
                out.append(Highlight(row, 0, length, attr))
            return state
        out.append(Highlight(row, 0, found + len(block_close), attr))
        offset = found + len(block_close)
        state = _HL_NORMAL

    while offset < length:
        var c = bytes[offset]

        # Line comment: rest of line.
        if len(line_comment) > 0 and _bytes_match_at(line, offset, line_comment):
            out.append(Highlight(row, offset, length, highlight_comment_attr()))
            return state

        # Block comment open (may span lines).
        if len(block_open) > 0 and _bytes_match_at(line, offset, block_open):
            var start = offset
            var close_offset = offset + len(block_open)
            var found = -1
            while close_offset + len(block_close) <= length:
                if _bytes_match_at(line, close_offset, block_close):
                    found = close_offset
                    break
                close_offset += 1
            if found < 0:
                out.append(Highlight(row, start, length, highlight_comment_attr()))
                return _HL_IN_BLOCK_COMMENT
            out.append(Highlight(
                row, start, found + len(block_close), highlight_comment_attr(),
            ))
            offset = found + len(block_close)
            continue

        # String literal. ``quote_bytes`` lists every byte that opens/closes a
        # string. Backslash escapes consume the next byte. Unterminated
        # strings color to end-of-line.
        var is_quote = False
        for quote_byte_index in range(len(quote_bytes)):
            if c == quote_bytes[quote_byte_index]:
                is_quote = True
                break
        if is_quote:
            var quote = c
            var start = offset
            offset += 1
            var done = False
            while offset < length:
                if bytes[offset] == 0x5C and offset + 1 < length:
                    offset += 2
                    continue
                if bytes[offset] == quote:
                    offset += 1
                    done = True
                    break
                offset += 1
            if done:
                out.append(Highlight(row, start, offset, highlight_string_attr()))
            else:
                out.append(Highlight(row, start, length, highlight_string_attr()))
            continue

        # Identifier or keyword.
        if is_ascii_ident_start(c):
            var start = offset
            while offset < length and is_ascii_ident_byte(bytes[offset]):
                offset += 1
            var word = String(StringSpan(unsafe_from_utf8=bytes[start:offset]))
            if word in spec.keywords:
                out.append(Highlight(row, start, offset, highlight_keyword_attr()))
            else:
                out.append(Highlight(row, start, offset, highlight_ident_attr()))
            continue

        # Number.
        if is_ascii_digit(c):
            var start = offset
            while offset < length and (is_ascii_digit(bytes[offset]) or bytes[offset] == 0x2E):
                offset += 1
            out.append(Highlight(row, start, offset, highlight_number_attr()))
            continue

        # Operator run.
        if _is_operator(c):
            var start = offset
            while offset < length and _is_operator(bytes[offset]):
                offset += 1
            out.append(Highlight(row, start, offset, highlight_operator_attr()))
            continue

        offset += 1
    return state


def _to_bytes_list(text: String) -> List[UInt8]:
    """Copy a string's bytes into an owned list. Used for the few
    short needle strings the tokenizer compares against — keeps the
    hot path free of ``Span`` origin parameters that ``@fieldwise_init``
    structs make awkward to thread through helpers."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    for ref byte in bytes:
        out.append(byte)
    return out^


def _bytes_match_at(line: String, index: Int, needle: List[UInt8]) -> Bool:
    """Does ``line[i:]`` begin with ``needle``? Cheap byte-wise prefix
    compare. Returns ``False`` on out-of-bounds rather than raising —
    ``index`` may be at or past the end on the caller's last iteration."""
    var bytes = line.as_bytes()
    var length = len(needle)
    if index + length > len(bytes):
        return False
    for offset in range(length):
        if bytes[index + offset] != needle[offset]:
            return False
    return True


# --- Django template-tag overlay ------------------------------------------
#
# The django-html grammar (vscode-django) threads its template tags
# (``{{ }}`` / ``{% %}`` / ``{# #}``) through the HTML structure by hand,
# so they color correctly in markup, attributes, and text nodes. But it
# embeds ``<style>`` / ``<script>`` bodies via ``source.css.django`` /
# ``source.js`` — and once the CSS (or JS) grammar's own ``{ }`` context
# opens, no root-level django pattern can fire inside it (we don't
# implement TextMate injection grammars). So a tag like
# ``color: {{ theme }}`` inside a style block gets no django color from
# the grammar.
#
# This post-tokenize pass fills that gap: for django-language buffers it
# scans every line for the three tag forms and overlays a color on any
# tag the grammar left untinted. Tags the grammar already colored (the
# whole HTML surface) are skipped, so its finer per-token coloring
# (tag-name vs. filter vs. variable) is preserved — the overlay only
# reaches the embedded CSS/JS regions, which would otherwise be plain.


@fieldwise_init
struct _DjangoTag(ImplicitlyCopyable, Movable):
    """An opener/closer byte-pair for one Django template-tag form:
    ``open2`` is the opener's second byte (the first is always ``{``),
    ``close1`` the closer's first (the second is always ``}``).
    ``comment`` selects the comment color (for ``{# #}``) over the
    keyword color (for ``{{ }}`` / ``{% %}``)."""
    var open2: UInt8
    var close1: UInt8
    var comment: Bool


def _apply_django_template_overlay(
    language_key: String, lines: List[String], mut highlights: HighlightList,
):
    """Overlay Django template-tag colors on ``highlights`` for django-language
    buffers (``language_key`` like ``"django-html"``). No-op for any other
    language. Only tags the base grammar left uncolored are painted, so
    the django-html grammar's own (finer) tinting in the HTML surface is
    untouched and only embedded CSS/JS regions get filled in.

    Single-line tags are handled fully; an unterminated opener colors to
    end-of-line (rare for the embedded case this targets, and never worse
    than the plain text it replaces)."""
    if not starts_with(language_key, String("django")):
        return
    # ``{{`` and ``{%`` read as keyword; ``{#`` as comment — matching the
    # scope→attr mapping the grammar uses for the same tags in markup.
    var forms = List[_DjangoTag]()
    forms.append(_DjangoTag(0x7B, 0x7D, False))  # {{ ... }}
    forms.append(_DjangoTag(0x25, 0x25, False))  # {% ... %}  (second byte)
    forms.append(_DjangoTag(0x23, 0x23, True))   # {# ... #}
    var keyword_attr = highlight_keyword_attr()
    var comment_attr = highlight_comment_attr()
    var length = len(lines)
    var buckets = _hl_buckets(highlights.to_list(), length)
    for row in range(length):
        var bytes = lines[row].as_bytes()
        var L = len(bytes)
        ref row_highlights = buckets[row]
        var col = 0
        while col + 1 < L:
            if bytes[col] != 0x7B:  # '{'
                col += 1
                continue
            var next_byte = bytes[col + 1]
            var matched = -1
            for fi in range(len(forms)):
                # First form opens on ``{{``; the other two on ``{%`` /
                # ``{#`` where ``open2`` is the *second* byte.
                if fi == 0:
                    if next_byte == 0x7B:
                        matched = 0
                        break
                elif next_byte == forms[fi].open2:
                    matched = fi
                    break
            if matched < 0:
                col += 1
                continue
            var form = forms[matched]
            # Find the matching two-byte closer after the opener.
            var c1: UInt8
            if matched == 0:
                c1 = 0x7D  # '}'
            else:
                c1 = form.close1
            var end = -1
            var offset = col + 2
            while offset + 1 < L:
                if bytes[offset] == c1 and bytes[offset + 1] == 0x7D:
                    end = offset + 2
                    break
                offset += 1
            var span_end = end if end >= 0 else L
            # Skip if the grammar already colored this tag (its opener
            # cell carries the same django attr) — preserves the markup
            # surface's finer per-token coloring.
            var want = comment_attr if form.comment else keyword_attr
            var already = False
            for hi in range(len(row_highlights)):
                var h = row_highlights[hi]
                if h.col_start <= col and col < h.col_end and h.attr == want:
                    already = True
                    break
            if not already:
                # Appended at the end of ``highlights`` (after every grammar
                # span) so the editor's per-cell overlay — which applies
                # highlights in list order, later winning — paints the
                # django color over whatever CSS/JS left underneath.
                # Consumers bucket by row, so the non-monotonic append is
                # fine; the overlay is re-derived each paint and never
                # enters the incremental cache.
                highlights.append(Highlight(row, col, span_end, want))
            col = span_end


# --- IntelliJ-style language injection ------------------------------------
#
# IntelliJ recognizes a marker comment like ``# language=html`` or
# ``// language=html`` as a hint that the *next* string literal's body
# should be tokenized as the named language. We do the same: after the
# base TextMate / generic tokenizer runs, we scan for the marker, find
# the following string's body, and re-tokenize the body with the
# injected grammar — overlaying its highlights on top of (and
# replacing the body-internal portion of) the host's string highlights.
#
# Recognized markers (anywhere on a line; we just substring-match on
# ``language=NAME``):
#
#   * ``# language=html``        (Python, Ruby, shell)
#   * ``// language=html``       (JS/TS/Rust/Go/C/C++)
#   * ``<!-- language=html -->`` (HTML/XML)
#   * ``/* language=html */``    (CSS, C-family)
#
# Recognized string openings: ``"..."``, ``'...'``, `````...`````, plus
# triple variants ``"""..."""`` / ``'''...'''``. Backslash escapes are
# honored for single-char strings; triple-quoted strings span lines.
# Unterminated strings extend to end-of-buffer (triple) / end-of-line
# (single-char) — same fallback the host tokenizer uses.


@fieldwise_init
struct _LangMarker(ImplicitlyCopyable, Movable):
    """Result of ``_find_language_marker``. ``end_col`` is the byte
    offset on the same line just past the language name, so the
    string-search can start there."""
    var language: String
    var end_col: Int


@fieldwise_init
struct _StringBody(ImplicitlyCopyable, Movable):
    """Byte-position bounds of an injected string's *body* (inside
    the quotes). ``end_col`` is exclusive (= the position of the
    closing quote)."""
    var start_row: Int
    var start_col: Int
    var end_row: Int
    var end_col: Int


def _apply_intellij_injections(
    ext: String, lines: List[String], mut highlights: HighlightList,
    mut registry: GrammarRegistry,
):
    """Scan ``lines`` for IntelliJ-style ``language=NAME`` markers and
    re-tokenize the next string literal's body with the named
    grammar. Multiple markers per buffer are honored; each marker
    consumes the string it points at, so a marker can't double-apply
    to a string already injected by a prior marker.

    For Markdown buffers we additionally run the fenced-code-block
    injection pass — same overlay mechanism, keyed off the ```` ``` ````
    fence info string instead of a marker comment."""
    if _is_markdown_ext(ext):
        _apply_markdown_fence_injections(lines, highlights, registry)
    var length = len(lines)
    var line_index = 0
    while line_index < length:
        var marker_opt = _find_language_marker(lines[line_index])
        if marker_opt:
            var marker = marker_opt.value()
            # Look at the rest of the marker line first so an inline
            # form (``/* language=html */ "..."``) finds the string on
            # the same line. Falls through to subsequent lines via
            # ``_find_string_body_after``.
            var body_opt = _find_string_body_after(
                lines, line_index, marker.end_col,
            )
            if body_opt:
                var body = body_opt.value()
                _inject_grammar(
                    marker.language, lines, body, highlights, registry,
                )
                # Skip past the body so a marker inside the injected
                # body can't re-trigger.
                line_index = body.end_row
        line_index += 1


def _md_fence_info(line: String, start: Int) -> String:
    """The first whitespace-delimited token of a fence's info string
    (the language in ```` ```language ````), or empty when the fence has
    none. Handles trailing attributes like ``js title="x"`` by taking
    only the leading word."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = start
    while offset < length and (bytes[offset] == 0x20 or bytes[offset] == 0x09):
        offset += 1
    var s = offset
    while offset < length and bytes[offset] != 0x20 and bytes[offset] != 0x09:
        offset += 1
    if offset <= s:  # pragma: no mutate (offset == s gives "" either way)
        return String("")
    return String(StringSpan(unsafe_from_utf8=bytes[s:offset]))


def _apply_markdown_fence_injections(
    lines: List[String], mut highlights: HighlightList,
    mut registry: GrammarRegistry,
):
    """For each fenced code block that carries an info string
    (```` ```python ````), re-tokenize its body with that language's
    grammar and overlay the result, replacing the uniform code-color
    paint underneath. Same overlay path as the IntelliJ ``language=``
    injection, keyed off the fence info string. Fences whose language
    has no bundled (or installed) grammar are left as plain code."""
    var length = len(lines)
    var row = 0
    while row < length:
        var indent = 0
        var line_bytes = lines[row].as_bytes()
        var line_length = len(line_bytes)
        while indent < line_length and (line_bytes[indent] == 0x20 or line_bytes[indent] == 0x09):
            indent += 1
        var fence = _md_fence_run(lines[row], indent)
        if fence.length < 3:
            row += 1
            continue

        # Opening fence — its info string names the embedded language.
        var info = _md_fence_info(lines[row], indent + fence.length)

        # Find the matching close (same char, length >= opener, only
        # whitespace after). Unterminated fences run to end-of-buffer.
        var close = -1
        var r = row + 1
        while r < length:
            var line_bytes = lines[r].as_bytes()
            var closing_indent = 0
            while closing_indent < len(line_bytes) and (line_bytes[closing_indent] == 0x20 or line_bytes[closing_indent] == 0x09):
                closing_indent += 1
            var closing_fence = _md_fence_run(lines[r], closing_indent)
            if (closing_fence.char == fence.char and closing_fence.length >= fence.length
                    and _md_only_ws_after(lines[r], closing_indent + closing_fence.length)):
                close = r
                break
            r += 1
        var body_last = (close - 1) if close >= 0 else (length - 1)

        if len(info.as_bytes()) > 0 and body_last >= row + 1:
            var last_len = len(lines[body_last].as_bytes())
            var body = _StringBody(row + 1, 0, body_last, last_len)
            _inject_grammar(fold_ascii(info), lines, body, highlights, registry)

        row = (close + 1) if close >= 0 else length


def _find_language_marker(line: String) -> Optional[_LangMarker]:
    """Find a ``language=NAME`` substring in ``line``. Returns the
    lowercased language name plus the byte offset just past it.

    No comment-marker check: we accept the substring anywhere on the
    line. False positives are rare in practice (the literal string
    ``language=`` followed by an identifier is uncommon outside of a
    deliberate injection comment), and gating on per-language comment
    syntax would tie this helper to the host file's extension."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var marker_length = 9  # len("language=")
    # The stdlib substring search, not a byte-at-a-time compare loop:
    # every edit scans every line of the buffer for a marker
    # (``_overlays_may_apply``), and almost none has one.
    var offset = line.find("language=").or_else(-1)
    while offset >= 0:
        var byte_offset = offset + marker_length
        while byte_offset < length and _is_language_char(bytes[byte_offset]):
            byte_offset += 1
        if byte_offset > offset + marker_length:
            var raw = String(StringSpan(unsafe_from_utf8=bytes[offset + marker_length:byte_offset]))
            return Optional[_LangMarker](_LangMarker(
                fold_ascii(raw), byte_offset,
            ))
        offset = line.find("language=", offset + 1).or_else(-1)
    return Optional[_LangMarker]()


def _is_language_char(c: UInt8) -> Bool:
    var v = Int(c)
    if 0x30 <= v and v <= 0x39:
        return True
    if 0x41 <= v and v <= 0x5A:
        return True
    if 0x61 <= v and v <= 0x7A:
        return True
    if v == 0x2D or v == 0x5F or v == 0x2B:
        return True
    return False


def _find_string_body_after(
    lines: List[String], start_row: Int, start_col: Int,
) -> Optional[_StringBody]:
    """Find the body bounds of the next string literal at or after
    ``(start_row, start_col)``.

    A "string" here is anything opened by ``"``, ``'``, or `````,
    optionally tripled. The scan walks bytes forward until it hits an
    opening quote; everything before that is treated as inert — we do
    *not* try to skip nested comments or attribute-equals signs.
    Worst case: a quote inside an unrelated comment looks like the
    string, and the injection points at the wrong range. The
    correctness cost is the wrong attr on a few cells; the alternative
    (host-aware comment tracking) doesn't scale across file types."""
    var row = start_row
    var col = start_col
    if col < 0:
        col = 0
    while row < len(lines):
        var bytes = lines[row].as_bytes()
        var length = len(bytes)
        if col > length:
            col = length
        while col < length:
            var ch = bytes[col]
            if ch == 0x22 or ch == 0x27 or ch == 0x60:
                if col + 3 <= length and bytes[col + 1] == ch and bytes[col + 2] == ch:
                    return _scan_triple_string(lines, row, col, ch)
                return _scan_single_string(lines, row, col, ch)
            col += 1
        row += 1
        col = 0
    return Optional[_StringBody]()


def _scan_triple_string(
    lines: List[String], open_row: Int, open_col: Int, ch: UInt8,
) -> Optional[_StringBody]:
    var body_start_row = open_row
    var body_start_col = open_col + 3
    var row = body_start_row
    var col = body_start_col
    while row < len(lines):
        var bytes = lines[row].as_bytes()
        var length = len(bytes)
        # On the opening row only, ``col`` may be at or past EOL when
        # ``"""`` sits at column 0/1/2 of the next line. The inner
        # loop's bound handles that.
        var c = col
        while c + 3 <= length:
            if bytes[c] == ch and bytes[c + 1] == ch and bytes[c + 2] == ch:
                return Optional[_StringBody](_StringBody(
                    body_start_row, body_start_col, row, c,
                ))
            c += 1
        row += 1
        col = 0
    # Unterminated triple: body extends to end of buffer.
    var last_row = len(lines) - 1
    var last_col = 0
    if last_row >= 0:
        last_col = len(lines[last_row].as_bytes())
    if last_row < body_start_row:
        last_row = body_start_row
        last_col = body_start_col
    return Optional[_StringBody](_StringBody(
        body_start_row, body_start_col, last_row, last_col,
    ))


def _scan_single_string(
    lines: List[String], open_row: Int, open_col: Int, ch: UInt8,
) -> Optional[_StringBody]:
    """Single-character string: stays on one line. Backslash escapes
    consume the next byte. Unterminated strings end at end-of-line —
    same fallback the generic tokenizer uses."""
    var body_start_row = open_row
    var body_start_col = open_col + 1
    var bytes = lines[body_start_row].as_bytes()
    var length = len(bytes)
    var col = body_start_col
    while col < length:
        if bytes[col] == 0x5C and col + 1 < length:
            col += 2
            continue
        if bytes[col] == ch:
            return Optional[_StringBody](_StringBody(
                body_start_row, body_start_col, body_start_row, col,
            ))
        col += 1
    return Optional[_StringBody](_StringBody(
        body_start_row, body_start_col, body_start_row, length,
    ))


def language_extension(language: String) -> String:
    """Map an IntelliJ language name to the file extension our
    grammar registry keys on. Empty string means "we don't have a
    grammar bundled for this language" — the marker becomes a
    no-op."""
    if language == String("html") or language == String("htm"):
        return String("html")
    if language == String("css"):
        return String("css")
    if language == String("javascript") or language == String("js"):
        return String("js")
    if language == String("typescript") or language == String("ts"):
        return String("ts")
    if language == String("json"):
        return String("json")
    if language == String("python") or language == String("py"):
        return String("py")
    if language == String("rust") or language == String("rs"):
        return String("rs")
    if language == String("go") or language == String("golang"):
        return String("go")
    if language == String("c"):
        return String("c")
    if language == String("cpp") or language == String("c++") \
            or language == String("cxx"):
        return String("cpp")
    if language == String("ruby") or language == String("rb"):
        return String("rb")
    if language == String("shell") or language == String("bash") \
            or language == String("sh"):
        return String("sh")
    if language == String("sql"):
        return String("sql")
    if language == String("yaml") or language == String("yml"):
        return String("yaml")
    if language == String("mojo"):
        return String("mojo")
    if language == String("diff") or language == String("patch"):
        return String("diff")
    # Fall through to the downloadable-grammar registry: if the user
    # has installed (or could install) a grammar whose ``language_id``
    # matches, use that spec's first file_type as the extension. Lets
    # ``# language=elm`` resolve to ``"elm"`` once the registered Elm
    # grammar is installed under ``~/.config/turbokod/languages/``.
    var specs = built_in_downloadable_grammars()
    var index = catalog_by_language(specs, language)
    if index >= 0 and len(specs[index].file_types) > 0:
        return specs[index].file_types[0]
    return String("")


def embedded_language_extensions(lines: List[String]) -> List[String]:
    """Return the unique extensions of every IntelliJ-style
    ``language=NAME`` marker found in ``lines``. Languages that don't
    map to a known grammar (neither bundled nor downloadable) are
    skipped.

    Used by ``Desktop`` after a file open to surface the grammar-
    install prompt for embedded languages — same mechanism that
    fires when opening a file whose primary extension isn't
    bundled. The returned extensions are exactly the keys
    ``_maybe_prompt_grammar_install`` accepts.
    """
    var out = List[String]()
    for line_index in range(len(lines)):
        var marker_opt = _find_language_marker(lines[line_index])
        if not marker_opt:
            continue
        var ext = language_extension(marker_opt.value().language)
        if len(ext.as_bytes()) == 0:
            continue
        var already = False
        for ref listed_ext in out:
            if listed_ext == ext:
                already = True
                break
        if not already:
            out.append(ext)
    return out^


def _inject_grammar(
    language: String, lines: List[String], body: _StringBody,
    mut highlights: HighlightList, mut registry: GrammarRegistry,
):
    """Tokenize ``body`` with the grammar for ``language`` and overlay the
    resulting highlights onto ``highlights``. Drops any existing highlights
    that overlap the body so the injected
    grammar's colors aren't muddied by the host's string-attr paint
    underneath."""
    var ext = language_extension(language)
    if len(ext.as_bytes()) == 0:
        return
    var resolved = _resolve_grammar_path(ext, registry)
    var path = resolved.path
    var cache_key = resolved.cache_key
    if len(path.as_bytes()) == 0:
        return
    var grammar_index: Int
    try:
        grammar_index = registry.ensure(cache_key, path)
    except:
        return

    var sub_lines = _slice_body_lines(lines, body)
    var embedded_highlights = tokenize_with_grammar(
        grammar_store_at(registry._store)[].grammars[grammar_index], sub_lines,
    )

    _drop_highlights_in_body(highlights, body)

    # Map sub-buffer coordinates back to the host buffer. Row 0 of
    # the sub-buffer aligns with ``body.start_row`` and its columns
    # are offset by ``body.start_col``; rows >= 1 share columns with
    # the host (we kept those lines verbatim) but their host row is
    # ``body.start_row + sh.row``.
    var first_row_offset = body.start_col
    for highlight_index in range(len(embedded_highlights)):
        var sh = embedded_highlights[highlight_index]
        var source_row = body.start_row + sh.row
        var col_off = 0
        if sh.row == 0:
            col_off = first_row_offset
        highlights.append(Highlight(
            source_row, sh.col_start + col_off, sh.col_end + col_off,
            sh.attr,
        ))


def _slice_body_lines(
    lines: List[String], body: _StringBody,
) -> List[String]:
    """Build the sub-buffer the injected grammar tokenizes against:
    the body bytes only, with the open/close quotes excluded. Single-
    line bodies become a single string; multi-line bodies put the
    head fragment first, full middle rows verbatim, then the tail
    fragment."""
    var out = List[String]()
    if body.start_row == body.end_row:
        var bytes = lines[body.start_row].as_bytes()
        var s = body.start_col
        var e = body.end_col
        if s < 0:
            s = 0
        if e > len(bytes):
            e = len(bytes)
        if e < s:
            e = s
        out.append(String(StringSpan(unsafe_from_utf8=bytes[s:e])))
        return out^
    var first_bytes = lines[body.start_row].as_bytes()
    var first_start = body.start_col
    if first_start < 0:
        first_start = 0
    if first_start > len(first_bytes):
        first_start = len(first_bytes)
    out.append(String(StringSpan(unsafe_from_utf8=first_bytes[first_start:len(first_bytes)])))
    for row in range(body.start_row + 1, body.end_row):
        out.append(lines[row])
    var last_bytes = lines[body.end_row].as_bytes()
    var last_end = body.end_col
    if last_end < 0:
        last_end = 0
    if last_end > len(last_bytes):
        last_end = len(last_bytes)
    out.append(String(StringSpan(unsafe_from_utf8=last_bytes[0:last_end])))
    return out^


def _drop_highlights_in_body(
    mut highlights: HighlightList, body: _StringBody,
):
    """Filter out highlights that overlap the body. One that lies
    wholly outside it — a grammar's separate open/close quote span — is
    kept, so the visual cue that ``" ... "`` is a string is preserved on
    the surrounding bytes; a single span over quotes and body together
    goes with the body. The body
    itself is wiped so the injected grammar's highlights don't
    composite over a uniform string-red underneath."""
    var kept = HighlightList(capacity=len(highlights))
    for highlight_index in range(len(highlights)):
        var highlight = highlights[highlight_index]
        if highlight.row < body.start_row or highlight.row > body.end_row:
            kept.append(highlight)
            continue
        if body.start_row == body.end_row:
            # Single-row body: drop highlights that overlap
            # ``[start_col, end_col)``.
            if highlight.col_end <= body.start_col \
                    or highlight.col_start >= body.end_col:
                kept.append(highlight)
            continue
        if highlight.row == body.start_row:
            if highlight.col_end <= body.start_col:
                kept.append(highlight)
            continue
        if highlight.row == body.end_row:
            if highlight.col_start >= body.end_col:
                kept.append(highlight)
            continue
        # Row strictly between the body's first and last — entire
        # row is inside the body, drop unconditionally.
    highlights = kept^
