"""Persistent global preferences for turbokod.

Lives at ``~/.config/turbokod/config.json``. Defaults are encoded right
here so the editor still works on a fresh checkout with no config file
present, and any failure (missing file, malformed JSON, missing keys)
silently falls back to the defaults rather than refusing to start.

Persists editor preferences — line numbers, wrap mode, on-save actions,
theme, font, and more. Other settings can join later by extending
``TurbokodConfig`` plus the load/save round-trip.
"""

from std.collections.optional import Optional
from std.ffi import external_call

from .cell import FONT_CODE, FONT_DEBUGGER, FONT_TERMINAL
from .file_io import (
    FileInfo, make_dir, move_aside, read_existing_file, read_file, stat_file,
    write_file,
)
from .json import (
    JsonValue, encode_json, json_array, json_bool, json_int, json_object,
    json_str, json_get_bool, json_get_int, json_get_string,
    json_get_string_array, json_string_array, parse_json,
)
from .posix import close_fd, getenv_value, user_config_path


# Wrap mode (Settings ▸ Editor). Persisted as ``TurbokodConfig.wrap_mode``
# and pushed into every editor as ``Editor.wrap_mode``. ``WRAP_NONE`` is
# horizontal-scroll; ``WRAP_SOFT`` is word-aware soft wrap; ``WRAP_SMART``
# breaks long bracketed calls one-item-per-line (falling back to soft wrap
# for unsupported languages / lines with no structure).
comptime WRAP_NONE = 0
comptime WRAP_SOFT = 1
comptime WRAP_SMART = 2

# Most-recently-opened project paths kept in the config. Anything past
# this is dropped when ``_set_project`` records a new entry, so the
# "Open recent project..." picker stays a manageable list.
comptime _RECENT_PROJECTS_MAX = 20
# Same idea for recently focused files, surfaced via the File ▸
# "Open recent..." picker. Kept larger than the project cap because
# users open far more individual files than projects in a typical
# session.
comptime _RECENT_FILES_MAX = 50


def _config_dir() -> String:
    """Directory that holds the config file. Empty when ``$HOME`` is
    unset (e.g. inside an unusual sandbox); callers treat that as
    "no persistent config available" and skip both load and save."""
    return user_config_path()


def _config_path() -> String:
    var dir = _config_dir()
    if len(dir.as_bytes()) == 0:
        return String("")
    return dir + String("/config.json")


# Clamp range for an explicit ``font_size``. Generous on purpose — the
# point is to reject nonsense (0-adjacent and absurd sizes), not to
# police taste. Both the Settings size stepper and ``Desktop.set_font_size``
# enforce the same range.
comptime MIN_FONT_SIZE = 6
comptime MAX_FONT_SIZE = 128

# Default per-project cap on the number of open file-backed editor
# windows ("documents"). When a project would exceed this, the
# least-recently-focused clean document is closed (see
# ``Desktop._enforce_window_cap``). A value of ``0`` means "no limit".
comptime DEFAULT_MAX_OPEN_WINDOWS = 20


def default_font_label() -> String:
    """Display label for the built-in VGA font (the ``font`` config
    field's empty-string default): the bundled 16x32 redraw, which embeds
    the original 8x16 pixels for 16px rendering. Settings shows this as
    the first row of the Font list; ``Desktop.set_font`` maps it back to
    the empty string so the config file stays frontend-agnostic."""
    return String("IBM VGA (built-in)")


# The ``font`` value of the original Px437 IBM VGA 8x16 font, which is no
# longer bundled: a config naming it reads as the built-in VGA font, which
# draws the same 8x16 pixels at its ideal size.
comptime _RETIRED_CLASSIC_FONT = "Px437 IBM VGA 8x16"


# ``font`` config value for the classic Mac system font. The Swift host
# draws it with Silom, whose Latin glyphs are Chicago's on a 12-pixel
# grid: at 12pt its digits and most letters are 8 points wide and its
# line 16 tall, the same cell as the VGA font.
comptime CHICAGO_FONT = "Chicago"


def chicago_font_label() -> String:
    """Display label for ``CHICAGO_FONT`` — the second row of the Font
    list. ``Desktop.set_font`` maps it to ``CHICAGO_FONT``."""
    return String("Chicago (built-in)")


# An area font's config value for the bundled VGA font, which ``font``
# spells as the empty string — there, an area font means "same as Font".
comptime AREA_BUNDLED_FONT = "IBM VGA"


def area_font_size_key(slot: Int) -> String:
    """Config key of area ``slot``'s font size (``area_font_key`` +
    ``_size``; the code's is ``font_code_size``)."""
    if slot == Int(FONT_CODE):
        return String("font_code_size")
    return area_font_key(slot) + String("_size")


def same_as_font_label() -> String:
    """The first row of an area's font list: no font of its own."""
    return String("Same as Font")


def area_font_key(slot: Int) -> String:
    """Config key of the font for area ``slot`` (``FONT_*`` in ``cell``).
    The code's (``FONT_CODE``) is ``font`` itself, so it has none."""
    if slot == Int(FONT_CODE):
        return String("")
    if slot == Int(FONT_TERMINAL):
        return String("font_terminal")
    if slot == Int(FONT_DEBUGGER):
        return String("font_debugger")
    return String("font_ui")


struct LanguageServerOverride(Copyable, Movable):
    """User override for one language's LSP routing.

    ``argvs`` replaces the candidate list verbatim — order is priority
    (first hit wins, just like the built-in catalog). An empty
    ``argvs`` means "this language has no server"; the built-in
    candidates are dropped.

    ``file_types`` is only consulted for languages absent from the
    built-in catalog (i.e. user-added). For overrides of built-in
    languages the catalog's file_types are preserved so the user
    doesn't lose extension routing they didn't configure.
    """
    var language_id: String
    var file_types: List[String]
    var argvs: List[List[String]]

    def __init__(out self):
        self.language_id = String("")
        self.file_types = List[String]()
        self.argvs = List[List[String]]()

    def __init__(
        out self, var language_id: String,
        var file_types: List[String],
        var argvs: List[List[String]],
    ):
        self.language_id = language_id^
        self.file_types = file_types^
        self.argvs = argvs^



struct OnSaveAction(Copyable, Movable):
    """One configured "after a successful save, run this" action.

    ``language_id`` empty matches every save; otherwise the action only
    fires when the saved file's extension resolves (via the LSP language
    registry) to that language.

    ``program`` is the absolute path to the binary; ``args`` is the list
    of CLI arguments passed verbatim. ``cwd`` empty means "use the
    project root" (or the saved file's parent when no project is open).

    Pure data — Desktop owns the runner.
    """
    var language_id: String
    var program: String
    var args: List[String]
    var cwd: String

    def __init__(out self):
        self.language_id = String("")
        self.program = String("")
        self.args = List[String]()
        self.cwd = String("")

    def __init__(
        out self, var language_id: String, var program: String,
        var args: List[String], var cwd: String,
    ):
        self.language_id = language_id^
        self.program = program^
        self.args = args^
        self.cwd = cwd^

    @staticmethod
    def from_json(item: JsonValue) -> Self:
        """Read what ``to_json`` writes, in the global config and in a
        project's ``on_save.json`` alike."""
        return Self(
            json_get_string(item, String("language_id")),
            json_get_string(item, String("program")),
            json_get_string_array(item, String("args")),
            json_get_string(item, String("cwd")),
        )

    def to_json(self) -> JsonValue:
        var obj = json_object()
        obj.put(String("language_id"), json_str(self.language_id))
        obj.put(String("program"), json_str(self.program))
        obj.put(String("args"), json_string_array(self.args))
        obj.put(String("cwd"), json_str(self.cwd))
        return obj^


@fieldwise_init
struct TurbokodConfig(Copyable, Movable):
    """Global preferences."""
    var line_numbers: Bool
    # Wrap mode: ``WRAP_NONE`` / ``WRAP_SOFT`` / ``WRAP_SMART`` (see the
    # module-level constants). Replaces the old binary ``soft_wrap`` bool;
    # legacy configs that still carry ``soft_wrap: true`` migrate to
    # ``WRAP_SOFT`` on load.
    var wrap_mode: Int
    # Settings ▸ Editor ▸ "Smart wrap: break at commas". Extra smart-wrap
    # break trigger: a bracketed call with *more than* this many top-level
    # commas is broken one-item-per-line even when it fits the window. ``-1``
    # (the default, shown as an empty input) disables it — only window width
    # triggers a break. Only consulted by ``WRAP_SMART``.
    var smart_wrap_comma_threshold: Int
    var git_changes: Bool
    var tab_bar: Bool
    # macOS-style UI (native app only): dialogs become real AppKit
    # sheets/panels instead of in-grid Turbo Vision boxes.
    var native_ui: Bool
    # The Mac OS 9 ("Platinum") look in the native app: the host draws the
    # dialogs itself, in pixels. ``native_ui`` wins when
    # both are set.
    var platinum_ui: Bool
    # The native app's first-launch welcome window (look, theme, font) has
    # been answered. Never shown by the terminal frontends.
    var welcome_done: Bool
    # Right-side minimap gutter: a fixed-height projection of the whole
    # file that surfaces uncommitted-change markers regardless of
    # ``scroll_y``. The gutter only paints when there's data to show
    # (currently: git change lines), so flipping it on outside a repo
    # is a silent no-op.
    var minimap: Bool
    # Sticky scroll: pin the enclosing-scope header lines (indentation
    # chain above the viewport top) to the top of the editor.
    var sticky_scroll: Bool
    # Settings ▸ Editor ▸ Save behavior. ``True`` (default) saves every
    # dirty file-backed buffer on focus loss — whether the wrapper
    # window loses focus or the user switches between editor windows
    # inside the app. ``False`` opts out, leaving Ctrl+S as the only
    # write path.
    var auto_save: Bool
    # Settings ▸ Editor toggles, both default ``True``. They act as the
    # global fallback for the matching editorconfig properties: an
    # explicit ``.editorconfig`` value always wins, but when the file's
    # editorconfig leaves the property unset the editor uses these.
    #   ``trim_trailing_whitespace`` — strip trailing spaces/tabs from
    #     every line on save.
    #   ``ensure_final_newline`` — guarantee the saved file ends in a
    #     newline. Off means "leave whatever's there" (it never strips a
    #     trailing newline — that stays an editorconfig-only behavior).
    var trim_trailing_whitespace: Bool
    var ensure_final_newline: Bool
    # Settings ▸ Editor ▸ "Compress keyword arguments". When on, lines that
    # don't hold the caret render redundant ``name=name`` call arguments with
    # the label concealed (``foo(a=a)`` → ``foo(=a)``); the buffer is
    # untouched. Off by default. See ``kwarg_conceal.mojo``.
    var compress_kwargs: Bool
    # Settings ▸ Editor ▸ "Blinking cursor". When on, the editor caret
    # blinks (~530 ms half-cycle) instead of showing as a steady block; it
    # snaps back to solid on any keystroke / click so it's never mid-blink
    # right when you start typing. On by default — matches the classic
    # text-mode cursor and keeps the caret easy to spot.
    var cursor_blink: Bool
    # Settings ▸ General ▸ Terminal panes. Run each terminal / Claude pane
    # inside a tmux session (on the user's default tmux server, see
    # ``tmux_session.mojo``) so
    # the shell outlives the app: a restart re-attaches every pane of the
    # project. Falls back to a plain shell when tmux isn't installed.
    var terminal_tmux: Bool
    # Where the results view's divider sits, in thousandths of the area:
    # the list's share, side by side (``test_split_wide``) and stacked
    # (``test_split_tall``). Dragged in the pane; double click resets.
    var test_split_wide: Int
    var test_split_tall: Int
    # Where each kind of tool panel docks (``dock_spec`` in window.mojo:
    # ``bottom`` / ``top`` / ``left`` / ``right``, or ``float:<edge>`` —
    # the floating panels' window, docking to ``<edge>`` where there's
    # none), and whether it auto-hides. A new panel of the kind starts
    # there; moving one moves the kind. See docs/dock-edges.md.
    var dock_terminal: String
    var dock_debug: String
    var dock_test: String
    var dock_find_results: String
    var dock_tasks: String
    var tasks_panel: Bool
    """The Tasks panel is open — in every window, so switching tasks
    keeps it in view (docs/tasks.md)."""
    var project_tabs: Bool
    """View ▸ Projects as Tabs (native app): every project window shares
    one frame, one on screen, with a row of project tabs to switch them
    (docs/project-tabs.md)."""
    var task_command: String
    """What a new task's first terminal runs, with the task's prompt as
    its argument when it has one."""
    var auto_hide_terminal: Bool
    var auto_hide_debug: Bool
    var auto_hide_test: Bool
    var auto_hide_find_results: Bool
    var auto_hide_tasks: Bool
    # The docked side columns' widths and the top region's height, in
    # cells. Dragged at their divider; double click resets.
    var dock_left_cols: Int
    var dock_right_cols: Int
    var dock_top_rows: Int
    # The order the docked edges cut the window in, first first: the edges'
    # names, comma-separated (``dock_order_edges``). Settings ▸ Panels.
    var dock_order: String
    # Settings ▸ Language Server. Per-feature gates for the optional,
    # non-user-initiated LSP capabilities. Each only takes effect when the
    # active server also advertises the matching provider. Mixed defaults:
    # cheap/quiet features (signature help, document highlight, server
    # progress) start on; heavier or more intrusive ones start off.
    var lsp_format_on_save: Bool      # run textDocument/formatting on save
    var lsp_signature_help: Bool      # param-hints popup on '('/',' (default on)
    var lsp_document_highlight: Bool  # highlight occurrences at cursor (default on)
    var lsp_document_links: Bool      # clickable document links
    var lsp_inlay_hints: Bool         # inline type/param-name hints
    var lsp_code_lens: Bool           # actionable inline annotations
    var lsp_document_colors: Bool     # color swatches
    var lsp_linked_editing: Bool      # co-edit matching ranges (e.g. tags)
    var lsp_server_progress: Bool     # show server work progress (default on)
    # Settings ▸ Theme. Name of the active color theme (see ``theme.mojo``).
    # Drives both syntax highlighting and the UI chrome palette. Defaults to
    # the classic ``"Turbo C++ 3.0"`` look; an unknown name (e.g. a config
    # written by a newer build) falls back to the default at load time.
    var theme: String
    # Settings ▸ Font (native macOS frontend only). Family name of the
    # monospace font the Swift host renders cells with. Empty means the
    # bundled IBM VGA font: the 16x32 redraw, which draws the original
    # 8x16 pixels wherever a cell is 16 device pixels tall (a config still
    # naming the retired Px437 font, ``_RETIRED_CLASSIC_FONT``, reads as
    # that). The terminal frontend ignores it — the terminal emulator owns the font
    # there.
    var font: String
    # Settings ▸ Font size in points (native macOS frontend only). 0 means
    # "the font's default size" — 16 for the bundled bitmap font (its
    # design size), 13 for system monospace families — so a config that
    # never touched the size keeps each font's natural default when the
    # family changes.
    var font_size: Int
    # Settings ▸ Terminal / Debugger / UI font (native macOS only), indexed
    # by font slot (``FONT_*`` in ``cell``): the face for that area at the
    # shared cell size. Empty means "same as ``font``"; ``AREA_BUNDLED_FONT``
    # the bundled VGA font, otherwise spelled as ``font`` is. The code slot's
    # is ``font`` itself, so its entry is unused; the UI one is ignored in
    # the Turbo Vision look, which draws its UI in the VGA font.
    var area_fonts: List[String]
    # Each area's font size in points, indexed like ``area_fonts`` and
    # serialized as ``area_font_size_key``. 0 means the shared cell's
    # size; anything else gives the area a grid of its own in cells of
    # that font at that size (``Canvas.place_sub_grid``). Settings offers
    # it for the terminal and debugger areas, and for the code in the
    # Turbo Vision look, whose cell is fixed.
    var area_font_sizes: List[Int]
    # Per-project cap on simultaneously-open file-backed editor windows.
    # Once a project hits this, opening another document closes the
    # least-recently-focused clean (saved) document; session restore
    # likewise reopens only the most-recently-used documents up to this
    # count. ``0`` disables the cap. Default ``DEFAULT_MAX_OPEN_WINDOWS``.
    var max_open_windows: Int
    # Canonical absolute paths of recently opened projects, most-recent
    # first. Updated by ``Desktop._set_project`` and surfaced via the
    # File ▸ "Open recent project..." picker.
    var recent_projects: List[String]
    # Settings ▸ Projects: parent directories whose immediate
    # subdirectories are the candidates in File ▸ "Quick open project..."
    # (Cmd+P). Stored as typed, so ``~`` survives; expanded at use.
    var project_dirs: List[String]
    # Canonical absolute paths of recently focused file-backed editors,
    # most-recent first. Updated by ``Desktop._on_focus_change``
    # whenever the focused file changes, and surfaced via the File ▸
    # "Open recent..." picker so the entries persist across sessions.
    var recent_files: List[String]
    # The library of on-save actions (Project Settings ▸ On save). Nothing
    # here runs by itself: enabling one for a project copies it into that
    # project's ``.turbokod/on_save.json`` (``project_on_save``), and only
    # those copies run after a save. Empty by default — there's no
    # implicit "format on save" behavior.
    var on_save_actions: List[OnSaveAction]
    # Per-language LSP overrides (Settings ▸ Languages). Replaces the
    # built-in candidate list for any language the user has touched;
    # languages not present here pass through the bundled catalog
    # unchanged.
    var language_servers: List[LanguageServerOverride]

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.line_numbers = True
        self.wrap_mode = WRAP_NONE
        self.smart_wrap_comma_threshold = -1
        self.git_changes = True
        self.tab_bar = True
        self.native_ui = False
        self.platinum_ui = False
        self.welcome_done = False
        self.minimap = True
        self.sticky_scroll = True
        self.auto_save = True
        self.trim_trailing_whitespace = True
        self.ensure_final_newline = True
        self.compress_kwargs = False
        self.cursor_blink = True
        self.terminal_tmux = True
        self.test_split_wide = 400
        self.test_split_tall = 400
        self.dock_terminal = String("bottom")
        self.dock_debug = String("bottom")
        self.dock_test = String("bottom")
        self.dock_find_results = String("bottom")
        self.dock_tasks = String("left")
        self.tasks_panel = False
        self.project_tabs = False
        self.task_command = String("claude")
        self.auto_hide_terminal = False
        self.auto_hide_debug = False
        self.auto_hide_test = False
        self.auto_hide_find_results = False
        self.auto_hide_tasks = False
        self.dock_left_cols = DOCK_SIDE_COLS
        self.dock_right_cols = DOCK_SIDE_COLS
        self.dock_top_rows = DOCK_TOP_ROWS
        self.dock_order = String("left,right,top,bottom")
        self.lsp_format_on_save = False
        self.lsp_signature_help = True
        self.lsp_document_highlight = True
        self.lsp_document_links = False
        self.lsp_inlay_hints = False
        self.lsp_code_lens = False
        self.lsp_document_colors = False
        self.lsp_linked_editing = False
        self.lsp_server_progress = True
        self.theme = String("Turbo C++ 3.0")
        self.font = String("")
        self.font_size = 0
        self.area_fonts = [String(""), String(""), String(""), String("")]
        self.area_font_sizes = [0, 0, 0, 0]
        self.max_open_windows = DEFAULT_MAX_OPEN_WINDOWS
        self.recent_projects = List[String]()
        self.project_dirs = List[String]()
        self.recent_files = List[String]()
        self.on_save_actions = List[OnSaveAction]()
        self.language_servers = List[LanguageServerOverride]()


def _promote_recent(mut entries: List[String], path: String, cap: Int) -> Bool:
    """Move ``path`` to the front of ``entries`` (dropping any other copy)
    and trim to ``cap``. False — nothing changed — when ``path`` is empty
    or already first."""
    if len(path.as_bytes()) == 0:
        return False
    if len(entries) > 0 and entries[0] == path:
        return False
    var out = List[String]()
    out.append(path)
    for ref entry in entries:
        if entry != path and len(out) < cap:
            out.append(entry)
    entries = out^
    return True


def record_recent_project(
    mut config: TurbokodConfig, var path: String,
) -> Bool:
    """Promote ``path`` to the front of ``config.recent_projects``,
    dedup any existing entry, and cap the list at
    ``_RECENT_PROJECTS_MAX``. Returns True iff the list actually changed —
    callers use this to skip a redundant ``save_config`` when the project
    is already at the front (mirrors ``record_recent_file``). Empty paths
    are ignored."""
    return _promote_recent(config.recent_projects, path, _RECENT_PROJECTS_MAX)


def record_recent_file(
    mut config: TurbokodConfig, var path: String,
) -> Bool:
    """Promote ``path`` to the front of ``config.recent_files``, dedup
    any existing entry, and cap at ``_RECENT_FILES_MAX``. Returns True
    iff the list actually changed — callers use this to skip a redundant
    ``save_config`` write when the focused file is already at the
    front. Empty paths are ignored."""
    return _promote_recent(config.recent_files, path, _RECENT_FILES_MAX)


@fieldwise_init
struct ConfigLoad(Copyable, Movable):
    """Result of ``load_config``: the config plus whether it's safe to
    persist back over the file on disk.

    ``persistable`` is the whole point of this struct. ``load_config``
    returns defaults in *three* very different situations — fresh install
    (no file), ``$HOME`` unset (no persistent config at all), and a file
    that *exists but couldn't be read/parsed*. The first two are benign:
    writing defaults later is correct. The third is a trap — if the editor
    treats a failed load as "user has default settings" and then saves on
    the next file focus / theme change, the atomic write destroys whatever
    the user actually had. So a file that doesn't parse is moved aside
    (preserving it for manual recovery) and ``persistable`` is set only if
    that succeeded; if we couldn't get it out of the way, the caller must
    refuse to overwrite it. A file that can't be *read* stays where it is,
    never persistable: it may be fine, and the next launch reads it."""
    var config: TurbokodConfig
    var persistable: Bool


def _on_parse_failed(path: String) -> ConfigLoad:
    """An existing config file was read but doesn't parse. Move it aside and
    return defaults that are persistable only if we got the file out of the
    way — otherwise refuse to overwrite it on the next save. (A file that
    can't be read never comes here: ``load_config`` leaves it in place.)"""
    var moved = move_aside(path)
    return ConfigLoad(TurbokodConfig(), moved)


def _config_from_json(root: JsonValue) raises -> TurbokodConfig:
    """Parse a config object into a ``TurbokodConfig``.

    Raises only when ``root`` isn't a JSON object. A key that is missing
    or holds the wrong type keeps its default (the ``json_get_*``
    accessors fall back), so one bad value doesn't cost the rest of the
    file. Callers decide what a raise means: ``load_config`` moves the
    file aside for recovery, while the merge-on-save and change-watcher
    paths just skip this round.
    """
    var config = TurbokodConfig()
    if not root.is_object():
        raise Error("config: root is not a JSON object")
    config.line_numbers = json_get_bool(
        root, String("line_numbers"), config.line_numbers,
    )
    # ``wrap_mode`` (int) is authoritative; fall back to the legacy
    # ``soft_wrap`` bool so configs written by older builds still wrap.
    var legacy_soft = WRAP_SOFT if json_get_bool(
        root, String("soft_wrap"), False,
    ) else WRAP_NONE
    config.wrap_mode = json_get_int(
        root, String("wrap_mode"), legacy_soft,
    )
    config.smart_wrap_comma_threshold = json_get_int(
        root, String("smart_wrap_comma_threshold"),
        config.smart_wrap_comma_threshold,
    )
    config.git_changes = json_get_bool(
        root, String("git_changes"), config.git_changes,
    )
    config.tab_bar = json_get_bool(root, String("tab_bar"), config.tab_bar)
    config.native_ui = json_get_bool(root, String("native_ui"), config.native_ui)
    config.platinum_ui = json_get_bool(
        root, String("platinum_ui"), config.platinum_ui,
    )
    config.welcome_done = json_get_bool(
        root, String("welcome_done"), config.welcome_done,
    )
    config.minimap = json_get_bool(root, String("minimap"), config.minimap)
    config.sticky_scroll = json_get_bool(
        root, String("sticky_scroll"), config.sticky_scroll,
    )
    config.auto_save = json_get_bool(
        root, String("auto_save"), config.auto_save,
    )
    config.trim_trailing_whitespace = json_get_bool(
        root, String("trim_trailing_whitespace"),
        config.trim_trailing_whitespace,
    )
    config.ensure_final_newline = json_get_bool(
        root, String("ensure_final_newline"),
        config.ensure_final_newline,
    )
    config.compress_kwargs = json_get_bool(
        root, String("compress_kwargs"), config.compress_kwargs,
    )
    config.cursor_blink = json_get_bool(
        root, String("cursor_blink"), config.cursor_blink,
    )
    config.terminal_tmux = json_get_bool(
        root, String("terminal_tmux"), config.terminal_tmux,
    )
    config.test_split_wide = _split_fraction(json_get_int(
        root, String("test_split_wide"), config.test_split_wide,
    ))
    config.test_split_tall = _split_fraction(json_get_int(
        root, String("test_split_tall"), config.test_split_tall,
    ))
    config.dock_terminal = json_get_string(
        root, String("dock_terminal"), config.dock_terminal,
    )
    config.dock_debug = json_get_string(root, String("dock_debug"), config.dock_debug)
    config.dock_test = json_get_string(root, String("dock_test"), config.dock_test)
    config.dock_find_results = json_get_string(
        root, String("dock_find_results"), config.dock_find_results,
    )
    config.dock_tasks = json_get_string(root, String("dock_tasks"), config.dock_tasks)
    config.tasks_panel = json_get_bool(root, String("tasks_panel"), config.tasks_panel)
    config.project_tabs = json_get_bool(
        root, String("project_tabs"), config.project_tabs,
    )
    config.task_command = json_get_string(
        root, String("task_command"), config.task_command,
    )
    config.auto_hide_terminal = json_get_bool(
        root, String("auto_hide_terminal"), config.auto_hide_terminal,
    )
    config.auto_hide_debug = json_get_bool(
        root, String("auto_hide_debug"), config.auto_hide_debug,
    )
    config.auto_hide_test = json_get_bool(
        root, String("auto_hide_test"), config.auto_hide_test,
    )
    config.auto_hide_find_results = json_get_bool(
        root, String("auto_hide_find_results"), config.auto_hide_find_results,
    )
    config.auto_hide_tasks = json_get_bool(
        root, String("auto_hide_tasks"), config.auto_hide_tasks,
    )
    config.dock_left_cols = _dock_size(json_get_int(
        root, String("dock_left_cols"), config.dock_left_cols,
    ))
    config.dock_right_cols = _dock_size(json_get_int(
        root, String("dock_right_cols"), config.dock_right_cols,
    ))
    config.dock_top_rows = _dock_size(json_get_int(
        root, String("dock_top_rows"), config.dock_top_rows,
    ))
    config.dock_order = json_get_string(root, String("dock_order"), config.dock_order)
    config.lsp_format_on_save = json_get_bool(
        root, String("lsp_format_on_save"), config.lsp_format_on_save,
    )
    config.lsp_signature_help = json_get_bool(
        root, String("lsp_signature_help"), config.lsp_signature_help,
    )
    config.lsp_document_highlight = json_get_bool(
        root, String("lsp_document_highlight"),
        config.lsp_document_highlight,
    )
    config.lsp_document_links = json_get_bool(
        root, String("lsp_document_links"), config.lsp_document_links,
    )
    config.lsp_inlay_hints = json_get_bool(
        root, String("lsp_inlay_hints"), config.lsp_inlay_hints,
    )
    config.lsp_code_lens = json_get_bool(
        root, String("lsp_code_lens"), config.lsp_code_lens,
    )
    config.lsp_document_colors = json_get_bool(
        root, String("lsp_document_colors"), config.lsp_document_colors,
    )
    config.lsp_linked_editing = json_get_bool(
        root, String("lsp_linked_editing"), config.lsp_linked_editing,
    )
    config.lsp_server_progress = json_get_bool(
        root, String("lsp_server_progress"), config.lsp_server_progress,
    )
    var theme_v = json_get_string(root, String("theme"))
    if len(theme_v.as_bytes()) > 0:
        config.theme = theme_v
    config.font = json_get_string(root, String("font"))
    if config.font == _RETIRED_CLASSIC_FONT:
        config.font = String("")
    config.font_size = json_get_int(
        root, String("font_size"), config.font_size,
    )
    # 0 means "use the default"; any explicit size is clamped to the
    # same range the stepper / set_font_size enforce, so a corrupt or
    # hand-edited config can't briefly push a negative or absurd size
    # to the host at startup.
    if config.font_size != 0:
        if config.font_size < MIN_FONT_SIZE:
            config.font_size = MIN_FONT_SIZE
        elif config.font_size > MAX_FONT_SIZE:
            config.font_size = MAX_FONT_SIZE
    for slot in range(len(config.area_fonts)):
        var key = area_font_key(slot)
        if len(key.as_bytes()) > 0:
            var v = json_get_string(root, key)
            if v == _RETIRED_CLASSIC_FONT:
                v = String(AREA_BUNDLED_FONT)
            config.area_fonts[slot] = v
        var size = json_get_int(root, area_font_size_key(slot), 0)
        if size != 0:
            size = max(MIN_FONT_SIZE, min(size, MAX_FONT_SIZE))
        config.area_font_sizes[slot] = size
    config.max_open_windows = json_get_int(
        root, String("max_open_windows"), config.max_open_windows,
    )
    # Negative is meaningless — fold it into "no limit" (0) so a
    # corrupt or hand-edited config can't wedge the cap below zero.
    if config.max_open_windows < 0:
        config.max_open_windows = 0
    config.recent_projects = json_get_string_array(
        root, String("recent_projects"),
    )
    config.recent_files = json_get_string_array(
        root, String("recent_files"),
    )
    config.project_dirs = json_get_string_array(
        root, String("project_dirs"),
    )
    var on_save_json = root.object_get(String("on_save_actions"))
    if on_save_json and on_save_json.value().is_array():
        var arr = on_save_json.value().copy()
        for ref item in arr.arr_v:
            if item.is_object():
                config.on_save_actions.append(OnSaveAction.from_json(item))
    var language_servers_json = root.object_get(String("language_servers"))
    if language_servers_json and language_servers_json.value().is_array():
        var arr = language_servers_json.value().copy()
        for ref item in arr.arr_v:
            if not item.is_object():
                continue
            var override = LanguageServerOverride()
            override.language_id = json_get_string(item, String("language_id"))
            if len(override.language_id.as_bytes()) == 0:
                continue
            override.file_types = json_get_string_array(
                item, String("file_types"),
            )
            var argvs_value = item.object_get(String("argvs"))
            if argvs_value and argvs_value.value().is_array():
                var aa = argvs_value.value().copy()
                for ref inner in aa.arr_v:
                    if not inner.is_array():
                        continue
                    var argv = List[String]()
                    for m in range(inner.array_len()):
                        var s = inner.array_at(m)
                        if s.is_string():
                            argv.append(s.as_str())
                    if len(argv) > 0:
                        override.argvs.append(argv^)
            config.language_servers.append(override^)
    return config^


def try_read_config() -> Optional[TurbokodConfig]:
    """Non-destructive read of the config file. ``None`` when there is no
    file, or it can't be read or parsed.

    Unlike ``load_config`` this never moves a bad file aside. It backs the
    two paths that run continuously — the merge in ``save_config_merged``
    and ``Desktop``'s change watcher — and neither may perform one-shot
    recovery as a side effect of a routine poll.
    """
    var path = _config_path()
    if len(path.as_bytes()) == 0:
        return Optional[TurbokodConfig]()
    if not stat_file(path).ok:
        return Optional[TurbokodConfig]()
    try:
        var config = _config_from_json(parse_json(read_file(path)))
        return Optional[TurbokodConfig](config^)
    except:
        return Optional[TurbokodConfig]()


def config_file_stamp() -> FileInfo:
    """``stat`` of the config file, used by the change watcher to spot a
    write by another window or another turbokod process. ``ok=False``
    when there's no ``$HOME`` or no file yet."""
    var path = _config_path()
    if len(path.as_bytes()) == 0:
        return FileInfo(Int64(0), Int64(0), Int64(0), UInt32(0), False)
    return stat_file(path)


def load_config() -> ConfigLoad:
    """Load the saved config. See ``ConfigLoad`` for why this returns a
    persistability flag rather than a bare config — a failed read must not
    be laundered into a destructive save-back of defaults."""
    var path = _config_path()
    if len(path.as_bytes()) == 0:
        return ConfigLoad(TurbokodConfig(), True)
    if not stat_file(path).ok:
        # Fresh install — no file yet. Writing defaults later is correct.
        return ConfigLoad(TurbokodConfig(), True)
    var text: String
    try:
        text = read_existing_file(path)
    except e:
        # It's there but can't be read (permissions, an I/O error): nothing
        # says the content is bad, so leave it where it is, and don't save
        # defaults over it this session.
        print("config: load_config: can't read:", String(e))
        return ConfigLoad(TurbokodConfig(), False)
    try:
        var config = _config_from_json(parse_json(text))
        return ConfigLoad(config^, True)
    except e:
        # It was read but doesn't parse. Log, move it aside, and return
        # defaults that won't clobber the original (see ConfigLoad).
        print("config: load_config:", String(e))
        return _on_parse_failed(path)


def _config_to_json(config: TurbokodConfig) -> JsonValue:
    """Serialize a config to the JSON object written to disk. Split out of
    ``save_config`` so the merge path can round-trip through the same
    encoding the loader parses."""
    var root = json_object()
    root.put(String("line_numbers"), json_bool(config.line_numbers))
    root.put(String("wrap_mode"), json_int(config.wrap_mode))
    root.put(
        String("smart_wrap_comma_threshold"),
        json_int(config.smart_wrap_comma_threshold),
    )
    root.put(String("git_changes"), json_bool(config.git_changes))
    root.put(String("tab_bar"), json_bool(config.tab_bar))
    root.put(String("native_ui"), json_bool(config.native_ui))
    root.put(String("platinum_ui"), json_bool(config.platinum_ui))
    root.put(String("welcome_done"), json_bool(config.welcome_done))
    root.put(String("minimap"), json_bool(config.minimap))
    root.put(String("sticky_scroll"), json_bool(config.sticky_scroll))
    root.put(String("auto_save"), json_bool(config.auto_save))
    root.put(
        String("trim_trailing_whitespace"),
        json_bool(config.trim_trailing_whitespace),
    )
    root.put(
        String("ensure_final_newline"),
        json_bool(config.ensure_final_newline),
    )
    root.put(String("compress_kwargs"), json_bool(config.compress_kwargs))
    root.put(String("cursor_blink"), json_bool(config.cursor_blink))
    root.put(String("terminal_tmux"), json_bool(config.terminal_tmux))
    root.put(String("test_split_wide"), json_int(config.test_split_wide))
    root.put(String("test_split_tall"), json_int(config.test_split_tall))
    root.put(String("dock_terminal"), json_str(config.dock_terminal))
    root.put(String("dock_debug"), json_str(config.dock_debug))
    root.put(String("dock_test"), json_str(config.dock_test))
    root.put(String("dock_find_results"), json_str(config.dock_find_results))
    root.put(String("dock_tasks"), json_str(config.dock_tasks))
    root.put(String("tasks_panel"), json_bool(config.tasks_panel))
    root.put(String("project_tabs"), json_bool(config.project_tabs))
    root.put(String("task_command"), json_str(config.task_command))
    root.put(
        String("auto_hide_terminal"), json_bool(config.auto_hide_terminal),
    )
    root.put(String("auto_hide_debug"), json_bool(config.auto_hide_debug))
    root.put(String("auto_hide_test"), json_bool(config.auto_hide_test))
    root.put(
        String("auto_hide_find_results"),
        json_bool(config.auto_hide_find_results),
    )
    root.put(String("auto_hide_tasks"), json_bool(config.auto_hide_tasks))
    root.put(String("dock_left_cols"), json_int(config.dock_left_cols))
    root.put(String("dock_right_cols"), json_int(config.dock_right_cols))
    root.put(String("dock_top_rows"), json_int(config.dock_top_rows))
    root.put(String("dock_order"), json_str(config.dock_order))
    root.put(
        String("lsp_format_on_save"), json_bool(config.lsp_format_on_save),
    )
    root.put(
        String("lsp_signature_help"), json_bool(config.lsp_signature_help),
    )
    root.put(
        String("lsp_document_highlight"),
        json_bool(config.lsp_document_highlight),
    )
    root.put(
        String("lsp_document_links"), json_bool(config.lsp_document_links),
    )
    root.put(String("lsp_inlay_hints"), json_bool(config.lsp_inlay_hints))
    root.put(String("lsp_code_lens"), json_bool(config.lsp_code_lens))
    root.put(
        String("lsp_document_colors"),
        json_bool(config.lsp_document_colors),
    )
    root.put(
        String("lsp_linked_editing"), json_bool(config.lsp_linked_editing),
    )
    root.put(
        String("lsp_server_progress"),
        json_bool(config.lsp_server_progress),
    )
    root.put(String("theme"), json_str(config.theme))
    root.put(String("font"), json_str(config.font))
    root.put(String("font_size"), json_int(config.font_size))
    for slot in range(len(config.area_fonts)):
        var key = area_font_key(slot)
        if len(key.as_bytes()) > 0:
            root.put(key, json_str(config.area_fonts[slot]))
        root.put(
            area_font_size_key(slot), json_int(config.area_font_sizes[slot]),
        )
    root.put(
        String("max_open_windows"), json_int(config.max_open_windows),
    )
    root.put(String("recent_projects"), json_string_array(config.recent_projects))
    root.put(String("recent_files"), json_string_array(config.recent_files))
    root.put(String("project_dirs"), json_string_array(config.project_dirs))
    var on_save_json = json_array()
    for ref act in config.on_save_actions:
        on_save_json.append(act.to_json())
    root.put(String("on_save_actions"), on_save_json)
    var language_servers_json = json_array()
    for ref override in config.language_servers:
        var obj = json_object()
        obj.put(String("language_id"), json_str(override.language_id))
        obj.put(String("file_types"), json_string_array(override.file_types))
        var aa = json_array()
        for ref argv in override.argvs:
            aa.append(json_string_array(argv))
        obj.put(String("argvs"), aa)
        language_servers_json.append(obj)
    root.put(String("language_servers"), language_servers_json)
    return root^


def _write_config(config: TurbokodConfig) -> Bool:
    """Encode and atomically write ``config``, creating ``~/.config`` and
    ``~/.config/turbokod`` if they don't exist yet. ``write_file`` does the
    temp-file + ``rename(2)`` dance, so a failed write can't truncate the
    existing config."""
    var path = _config_path()
    if len(path.as_bytes()) == 0:
        return False
    var home = getenv_value(String("HOME"))
    if len(home.as_bytes()) > 0:
        make_dir(home + String("/.config"))
    make_dir(_config_dir())
    return write_file(path, encode_json(_config_to_json(config)) + String("\n"))


def save_config(config: TurbokodConfig) -> Bool:
    """Write ``config`` to ``~/.config/turbokod/config.json``, replacing
    whatever is there. Returns True on success.

    This is the unconditional overwrite. Anything holding a config that
    was loaded earlier — i.e. every ``Desktop`` — must go through
    ``save_config_merged`` instead, or it writes a stale whole-file
    snapshot over changes made since. See ``merge_config``.
    """
    return _write_config(config)


# --- concurrent writers -------------------------------------------------
#
# The config file has many writers: one ``Desktop`` per window in the
# native app (plus the always-alive chrome Desktop that drives the menu
# bar with no window open), and one per ``tk-tui`` process. Each holds its
# own ``TurbokodConfig`` loaded when it was created, and each writes the
# *whole* file. Without the three-way merge below, the last writer won —
# so changing the theme in one window and then merely switching files in
# another (which persists the recents list) reverted the theme.


# ``flock(2)`` operations — same values on Darwin and Linux.
comptime _LOCK_EX = Int32(2)
comptime _LOCK_UN = Int32(8)


def _lock_path() -> String:
    var dir = _config_dir()
    if len(dir.as_bytes()) == 0:
        return String("")
    return dir + String("/config.lock")


def _acquire_config_lock() -> Int32:
    """Take an exclusive ``flock`` on ``~/.config/turbokod/config.lock``,
    returning the held descriptor or ``-1``.

    This serializes the read-merge-write against other turbokod processes
    (windows within one process are single-threaded, so they can't
    interleave). Failing to lock is not fatal — we still merge and write,
    we just lose the cross-process serialization, which is no worse than
    the behavior before the lock existed.

    ``creat(2)`` rather than ``open(2)`` because ``open`` is variadic and
    so unreachable through ``external_call`` (the same reason
    ``write_file`` uses it). Truncating the lock file is harmless: it is
    always empty, the lock lives in the kernel and not in the bytes.
    """
    var path = _lock_path()
    if len(path.as_bytes()) == 0:
        return Int32(-1)
    var c_path = path + String("\0")
    var fd = external_call["creat", Int32](c_path.unsafe_ptr(), Int32(0o644))
    if fd < 0:
        return Int32(-1)
    if external_call["flock", Int32](fd, _LOCK_EX) != Int32(0):
        _ = close_fd(fd)
        return Int32(-1)
    return fd


def _release_config_lock(fd: Int32):
    if fd < 0:
        return
    _ = external_call["flock", Int32](fd, _LOCK_UN)
    _ = close_fd(fd)


def lsp_overrides_equal(
    a: List[LanguageServerOverride], b: List[LanguageServerOverride],
) -> Bool:
    """Structural equality for the per-language LSP overrides. Used to
    decide whether adopting a merged config has to rebuild the language
    server routing."""
    if len(a) != len(b):
        return False
    for server_index in range(len(a)):
        if a[server_index].language_id != b[server_index].language_id:
            return False
        if a[server_index].file_types != b[server_index].file_types:
            return False
        if len(a[server_index].argvs) != len(b[server_index].argvs):
            return False
        for argv_index in range(len(a[server_index].argvs)):
            if a[server_index].argvs[argv_index] != b[server_index].argvs[argv_index]:
                return False
    return True


def _merge_recents(
    disk: List[String], mine: List[String], base: List[String], cap: Int,
) -> List[String]:
    """Merge one most-recent-first path list.

    Untouched by us → take the file's copy wholesale. Touched → keep our
    order (our promotion is the newest event we know of) and append the
    entries only the file has, so a path another window opened is
    preserved rather than dropped — except one we dropped ourselves
    (in the baseline, gone from ours: a project that no longer exists),
    which would otherwise come straight back from the file.
    """
    if mine == base:
        return disk.copy()
    var out = mine.copy()
    for ref value in disk:
        if value in out or (value in base and value not in mine):
            continue
        out.append(value)
    while len(out) > cap:
        _ = out.pop(len(out) - 1)
    return out^


def _merge_json_objects(
    disk: JsonValue, mine: JsonValue, base: JsonValue,
) -> JsonValue:
    """Key-wise three-way merge of two flat config objects.

    A key whose value differs from the baseline is one we changed, so ours
    wins; every other key keeps whatever the file holds. Values compare by
    their encoding, which covers the nested arrays (``on_save_actions``,
    ``language_servers``) with no per-field code.

    Merging over the JSON rather than over ``TurbokodConfig``'s fields is
    deliberate. A hand-written field-by-field merge is only correct while
    somebody remembers to extend it: a field left out would resolve to
    "unchanged" on every save, so the setting would be reverted the
    instant it was written — silently, and only for the fields nobody
    thought about. Driving it off the serializer means a field that
    persists at all is merged too.
    """
    var out = disk.copy()
    for member_index in range(mine.object_len()):
        var key = mine.object_key_at(member_index)
        var mine_v = mine.object_value_at(member_index)
        var base_v = base.object_get(key)
        if base_v and encode_json(base_v.value()) == encode_json(mine_v):
            continue
        out.put(key, mine_v)
    return out^


def merge_config(
    disk: TurbokodConfig, mine: TurbokodConfig, base: TurbokodConfig,
) -> TurbokodConfig:
    """Three-way merge of the config.

    ``base`` is what *this* holder last read from (or wrote to) disk,
    ``mine`` is its current in-memory state, and ``disk`` is what the file
    holds now. Fields we changed win; everything else takes the on-disk
    value. That is what lets another window's — or another process's —
    change survive our write instead of being reverted by our stale
    snapshot.

    Simultaneous edits of the *same* field still resolve last-writer-wins.
    The point is that editing *different* fields no longer conflicts, and
    in this config nearly every field is a separate setting.
    """
    var merged = _merge_json_objects(
        _config_to_json(disk), _config_to_json(mine), _config_to_json(base),
    )
    try:
        var out = _config_from_json(merged)
        # The recents are the one pair that merges rather than replaces:
        # the generic key merge would drop the entries only the other
        # writer has, and those are just as real as ours.
        out.recent_projects = _merge_recents(
            disk.recent_projects, mine.recent_projects, base.recent_projects,
            _RECENT_PROJECTS_MAX,
        )
        out.recent_files = _merge_recents(
            disk.recent_files, mine.recent_files, base.recent_files,
            _RECENT_FILES_MAX,
        )
        return out^
    except:
        # Unreachable — we just built ``merged`` with the same encoder the
        # parser round-trips. Keeping ours is the safe fallback regardless:
        # it's what every save did before the merge existed.
        return mine.copy()


@fieldwise_init
struct ConfigSave(Copyable, Movable):
    """Result of ``save_config_merged``: whether the write landed, and the
    config as it now stands on disk. Callers adopt ``config`` as both their
    live config and their new merge baseline — it carries any change another
    writer made that they hadn't seen yet."""
    var ok: Bool
    var config: TurbokodConfig


def save_config_merged(
    config: TurbokodConfig, baseline: TurbokodConfig,
) -> ConfigSave:
    """Persist ``config`` without clobbering concurrent writers.

    Locks, re-reads the file, three-way merges our changes over it (see
    ``merge_config``), and writes the result. An unreadable file on disk
    falls back to writing ours verbatim — recovery of a corrupt config is
    ``load_config``'s job, and refusing to save at all would leave the user
    unable to change any setting.
    """
    var lock = _acquire_config_lock()
    var merged = config.copy()
    var current = try_read_config()
    if current:
        merged = merge_config(current.value(), config, baseline)
    var ok = _write_config(merged)
    _release_config_lock(lock)
    return ConfigSave(ok, merged^)


comptime DOCK_SIDE_COLS = 50
"""A docked side column's width until the user drags it."""
comptime DOCK_TOP_ROWS = 12
"""The top dock region's height until the user drags it."""


def _dock_size(v: Int) -> Int:
    """A stored dock column width / region height, in cells."""
    return max(4, min(1000, v))


def _split_fraction(v: Int) -> Int:
    """A stored divider position (thousandths), kept inside the area."""
    return max(1, min(999, v))
