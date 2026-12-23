"""Settings — the global preferences, as a tabbed dialog:

* **General** — save behavior, on-save whitespace fixes, line wrapping,
  the open-document cap, keyword-argument compression, caret blink;
* **Appearance** — theme, and on the native macOS frontend the font, its
  size and the look (classic or macOS-style UI), over a live preview;
* **LSP Features** — the per-feature language-server gates;
* **Languages** — each language's server priority (``LanguageEditor`` on
  top for Add / Edit);
* **Spelling** — the downloadable dictionaries;
* **Projects** — the folders Quick open project lists;
* **Panels** — where each kind of tool panel docks, whether it
  auto-hides, and the order the docked edges cut the window in.

Plain state plus a declarative UI (``ui`` / ``ui_set`` / ``ui_act``, see
``ui_tree.mojo``). In the terminal it's a dialog over the workspace; on
macOS it gets its own window — the grid projection in a cell window, or a
native window in the macOS-style UI — so the workspace stays visible while
a theme change retints it.

Edits commit immediately to the working copies (``self.config.auto_save`` etc).
The host syncs them back into ``TurbokodConfig`` while ``self.dirty`` is
set (``Desktop._sync_settings``) and writes the config to disk.
"""

from std.collections.list import List
from .catalog import catalog_by_language, catalog_by_extension
from .cell import FONT_CODE, FONT_DEBUGGER, FONT_SLOTS, FONT_TERMINAL, FONT_UI

from .config import (
    LanguageServerOverride, MAX_FONT_SIZE, MIN_FONT_SIZE, TurbokodConfig,
    same_as_font_label,
)
from .dictionary_install import (
    DownloadableDictionary, built_in_downloadable_dictionaries,
    language_dictionary_installed,
)
from .language_config import (
    LanguageSpec, apply_language_overrides, built_in_servers,
)
from .font_chooser import FontChooser
from .language_editor import LanguageEditor
from .theme import theme_names
from .string_utils import join_args, parse_int_all
from .ui_tree import (
    UIDialog,
    UI_DEFAULT, UI_DISABLED, UI_SECONDARY, UINode, ui_bool, ui_button,
    ui_buttons, ui_check, ui_choice, ui_dialog, ui_form, ui_hstack, ui_int,
    ui_dock_preview, ui_label, ui_page, ui_preview, ui_row, ui_spacer,
    ui_table, ui_tabs, ui_text, ui_vstack,
)
from .window import (
    EDGE_FLOAT, dock_order_edges, dock_order_spec, dock_spec, dock_spec_edge,
    dock_spec_home, EDGE_LEFT, EDGE_RIGHT, EDGE_TOP, edge_title,
)


comptime SECTION_GENERAL    = 0
comptime SECTION_APPEARANCE = 1
comptime SECTION_FEATURES   = 2
comptime SECTION_LANGUAGES  = 3
comptime SECTION_SPELLING   = 4
comptime SECTION_PROJECTS   = 5
comptime SECTION_PANELS     = 6


def _ls_keys() -> List[String]:
    """The Language Features checkboxes' keys, in display order."""
    return [
        String("ls_format_on_save"), String("ls_signature_help"),
        String("ls_document_highlight"), String("ls_document_links"),
        String("ls_inlay_hints"), String("ls_code_lens"),
        String("ls_document_colors"), String("ls_linked_editing"),
        String("ls_server_progress"),
    ]


def _ls_labels() -> List[String]:
    return [
        String("Format on save"),
        String("Signature help while typing"),
        String("Highlight occurrences of the symbol at the caret"),
        String("Clickable links in documents"),
        String("Inlay hints (inline types and parameter names)"),
        String("Code lens (actionable annotations)"),
        String("Color swatches"),
        String("Linked editing (rename matching tags together)"),
        String("Show language-server progress"),
    ]


def _digits(text: String, max_len: Int) -> String:
    """The leading ``max_len`` digits of ``text`` — what a numeric field
    keeps of a paste or a stray character."""
    var bytes = text.as_bytes()
    var out = String("")
    for ref byte in bytes:
        if byte >= UInt8(0x30) and byte <= UInt8(0x39) and len(out.as_bytes()) < max_len:
            out += chr(Int(byte))
    return out^


def _parse_digits(text: String, empty: Int) -> Int:
    """``text`` as a non-negative decimal, or ``empty`` when it isn't one."""
    var v = parse_int_all(text)
    return v if v >= 0 else empty


struct Settings(Movable, UIDialog):
    var active: Bool
    var dirty: Bool
    """Set when a setting has been mutated. The host applies and writes
    ``TurbokodConfig``; ``ack_dirty`` clears it."""
    var close_requested: Bool
    """Close was pressed; the host syncs the last edits, then closes."""
    var section: Int
    var config: TurbokodConfig
    """The working copy the dialog edits. The host copies its settings
    back into its own config field by field (``Desktop._sync_settings``):
    the rest of this copy — recents and the like — is a stale snapshot."""

    # General.
    var comma_text: String
    """Smart wrap's comma trigger as typed: digits, empty = off."""
    var max_windows_text: String
    """The open-document cap as typed: digits, empty = no limit."""

    # Appearance.
    var _theme_names: List[String]
    var font_choice: String
    var _font_names: List[String]
    """Host-provided font labels (the two built-in fonts first, then the
    system's monospace families). Empty on the terminal frontend, where
    the terminal owns the font."""
    var area_font_choices: List[String]
    """Each area's font label, indexed by font slot (``FONT_*`` in
    ``cell``); ``same_as_font_label`` when it has none of its own. The
    host sets them after ``open``."""
    var _font_effective_size: Int
    """The size actually rendering (resolves 0); reported by the host."""
    var _font_ideal_size: Int
    """The active font's design size, 0 when unknown; reported by the host."""
    var offer_native_ui: Bool
    """The host can show the macOS-style UI (the native macOS frontend)."""
    var palette_version: Int
    """Bumped by the host when the palette changes, so the preview repaints."""

    # Languages.
    var languages_view: List[LanguageSpec]
    """Built-in languages with the overrides applied — what the list shows."""
    var selected_language: Int
    var language_editor: LanguageEditor
    var font_chooser: FontChooser

    # Spelling.
    var dictionary_specs: List[DownloadableDictionary]
    var selected_dictionary: Int
    var pending_dictionary_install_language: String
    """When non-empty, the host starts installing this dictionary (and
    clears it with ``ack_dict_install``)."""
    var pending_dictionary_remove_language: String

    # Projects.
    var selected_project_dir: Int
    var project_input: String

    # Panels.
    var dock_order_selection: Int
    """The selected row of the edge order list."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.dirty = False
        self.close_requested = False
        self.section = SECTION_GENERAL
        self.config = TurbokodConfig()
        self.comma_text = String("")
        self.max_windows_text = String("")
        self._theme_names = theme_names()
        self.font_choice = String("")
        self._font_names = List[String]()
        self.area_font_choices = _same_as_font_for_all()
        self._font_effective_size = 0
        self._font_ideal_size = 0
        self.offer_native_ui = False
        self.palette_version = 0
        self.languages_view = List[LanguageSpec]()
        self.selected_language = -1
        self.language_editor = LanguageEditor()
        self.font_chooser = FontChooser()
        self.dictionary_specs = List[DownloadableDictionary]()
        self.selected_dictionary = -1
        self.pending_dictionary_install_language = String("")
        self.pending_dictionary_remove_language = String("")
        self.selected_project_dir = -1
        self.project_input = String("")
        self.dock_order_selection = 0

    def open(
        mut self, config: TurbokodConfig,
        current_language_ext: String = String(""),
        font: String = String(""),
        var font_names: List[String] = List[String](),
        font_effective_size: Int = 0,
        font_ideal_size: Int = 0,
    ):
        """Open on a copy of ``config``; ``font`` is its font's label, and
        ``font_names`` the host's font list (empty: no Font section)."""
        self = Settings()
        self.active = True
        self.config = config.copy()
        self.comma_text = String("") if config.smart_wrap_comma_threshold < 0 \
            else String(config.smart_wrap_comma_threshold)
        self.max_windows_text = String("") if config.max_open_windows <= 0 \
            else String(config.max_open_windows)
        self.font_choice = font
        self._font_names = font_names^
        self._font_effective_size = font_effective_size
        self._font_ideal_size = font_ideal_size
        self._rebuild_languages_view()
        # Open Languages on the focused editor's language: the row the
        # user most likely came to change.
        var language_index = -1
        if len(current_language_ext.as_bytes()) > 0:
            language_index = catalog_by_extension(
                self.languages_view, current_language_ext,
            )
        if language_index < 0 and len(self.languages_view) > 0:
            language_index = 0
        self.selected_language = language_index
        self.dictionary_specs = built_in_downloadable_dictionaries()
        self.selected_dictionary = 0 if len(self.dictionary_specs) > 0 else -1
        self.selected_project_dir = 0 if len(self.config.project_dirs) > 0 else -1

    def close(mut self):
        self = Settings()

    def update_font_info(mut self, effective: Int, ideal: Int):
        """The host reports the live effective / ideal sizes every frame (a
        family change moves both, a frame after it's applied). Display
        only; never dirties."""
        self._font_effective_size = effective
        self._font_ideal_size = ideal

    def ack_dirty(mut self):
        self.dirty = False

    def ack_dict_install(mut self):
        self.pending_dictionary_install_language = String("")

    def ack_dict_remove(mut self):
        self.pending_dictionary_remove_language = String("")

    def font_names(self) -> List[String]:
        return self._font_names.copy()

    def comma_threshold_value(self) -> Int:
        """Smart wrap's comma trigger: -1 when the field is empty (off)."""
        return _parse_digits(self.comma_text, -1)

    def max_open_windows_value(self) -> Int:
        """The open-document cap: 0 when the field is empty (no limit)."""
        return _parse_digits(self.max_windows_text, 0)

    # --- declarative UI -------------------------------------------------

    def ui(self) -> UINode:
        var pages = List[UINode]()
        pages.append(ui_page(String("General"), self._general_ui()))
        pages.append(ui_page(String("Appearance"), self._appearance_ui()))
        pages.append(ui_page(String("LSP Features"), self._features_ui()))
        pages.append(ui_page(String("Languages"), self._languages_ui()))
        pages.append(ui_page(String("Spelling"), self._spelling_ui()))
        pages.append(ui_page(String("Projects"), self._projects_ui()))
        pages.append(ui_page(String("Panels"), self._panels_ui()))
        var buttons = List[UINode]()
        buttons.append(ui_button(String("close"), String("Close"), UI_DEFAULT))
        var body = List[UINode]()
        body.append(ui_tabs(String("section"), self.section, pages^))
        body.append(ui_buttons(buttons^))
        return ui_dialog(String("Settings"), String("close"), ui_vstack(body^))

    def _general_ui(self) -> UINode:
        var rows = List[UINode]()
        rows.append(ui_row(String("Saving"), ui_choice(
            String("auto_save"), [String("Manual"), String("Automatic")],
            1 if self.config.auto_save else 0,
        )))
        rows.append(ui_row(String(""), ui_check(
            String("trim_trailing_whitespace"),
            String("Trim trailing whitespace on save"),
            self.config.trim_trailing_whitespace,
        )))
        rows.append(ui_row(String(""), ui_check(
            String("ensure_final_newline"),
            String("Ensure a final newline on save"), self.config.ensure_final_newline,
        )))
        rows.append(ui_row(String("Line wrapping"), ui_choice(
            String("wrap_mode"),
            [String("None"), String("Soft"), String("Smart")], self.config.wrap_mode,
        )))
        rows.append(ui_row(String("Smart wrap at commas"), ui_text(
            String("comma_threshold"), self.comma_text, String("Off"), width=8,
        )))
        rows.append(ui_row(String("Open documents"), ui_text(
            String("max_open_windows"), self.max_windows_text, String("No limit"),
            width=8,
        )))
        rows.append(ui_row(String(""), ui_check(
            String("compress_kwargs"), String("Compress keyword arguments"),
            self.config.compress_kwargs,
        )))
        rows.append(ui_row(String(""), ui_check(
            String("cursor_blink"), String("Blinking caret"), self.config.cursor_blink,
        )))
        rows.append(ui_row(String("Terminal panes"), ui_check(
            String("terminal_tmux"), String("Keep running in tmux across restarts"),
            self.config.terminal_tmux,
        )))
        return ui_form(rows^)

    def _font_size_shown(self) -> Int:
        if self.config.font_size > 0:
            return self.config.font_size
        if self._font_effective_size > 0:
            return self._font_effective_size
        return 16

    def _area_size_steps(self, slot: Int) -> UINode:
        """Area ``slot``'s size row: its own size, or the Font's, with
        Smaller / Larger and Same as Font. An area with a size of its own
        lays out its own grid of that font's cells."""
        var own = self.config.area_font_sizes[slot]
        var size = own if own > 0 else self._font_size_shown()
        # The code's own size is the Font's; its default is the cell's.
        var same = String("Default Size") if slot == Int(FONT_CODE) \
            else String("Same as Font")
        var steps = List[UINode]()
        steps.append(ui_label(
            String(size) + String(" pt") if own > 0 or slot == Int(FONT_CODE) else same,
        ))
        steps.append(ui_button(
            String("area_smaller_") + String(slot), String("Smaller"),
            0 if size > MIN_FONT_SIZE else UI_DISABLED,
        ))
        steps.append(ui_button(
            String("area_larger_") + String(slot), String("Larger"),
            0 if size < MAX_FONT_SIZE else UI_DISABLED,
        ))
        steps.append(ui_button(
            String("area_same_") + String(slot), same,
            0 if own > 0 else UI_DISABLED,
        ))
        return ui_hstack(steps^)

    def _set_area_size(mut self, id: String, prefix: String, delta: Int):
        """A size button of an area row: step its size by ``delta`` from
        what it shows, or clear it when ``delta`` is 0."""
        var slot = ui_int(String(id.removeprefix(prefix)))
        if slot < 0 or slot >= len(self.config.area_font_sizes):
            return
        var v = 0
        if delta != 0:
            var own = self.config.area_font_sizes[slot]
            var size = own if own > 0 else self._font_size_shown()
            v = max(MIN_FONT_SIZE, min(size + delta, MAX_FONT_SIZE))
        if v != self.config.area_font_sizes[slot]:
            self.config.area_font_sizes[slot] = v
            self.dirty = True

    def _look_index(self) -> Int:
        """The Look choice: Turbo Vision, macOS or Mac OS 9."""
        if self.config.native_ui:
            return 1
        if self.config.platinum_ui:
            return 2
        return 0

    def _appearance_ui(self) -> UINode:
        var rows = List[UINode]()
        if self.offer_native_ui:
            var looks = List[String]()
            looks.append(String("Turbo Vision"))
            looks.append(String("macOS"))
            looks.append(String("Mac OS 9"))
            rows.append(ui_row(String("Look"), ui_choice(
                String("look"), looks^, self._look_index(),
            )))
        var theme = 0
        for theme_name_index in range(len(self._theme_names)):
            if self._theme_names[theme_name_index] == self.config.theme:
                theme = theme_name_index
        rows.append(ui_row(String("Theme"), ui_choice(
            String("theme"), self._theme_names.copy(), theme,
        )))
        var builtins = List[String]()
        if len(self._font_names) > 0:
            # The Font is the code's, and every other area's unless it has
            # one of its own. In the Turbo Vision look the UI is the VGA
            # font at its ideal size, which fixes the cell, so there's no
            # UI font, and the code's size is an area size: a grid of its
            # own, like the terminal's.
            var tv_look = not self.config.native_ui and not self.config.platinum_ui
            rows.append(ui_row(String("Font"), _font_pick(
                String("pick_font"), self.font_choice,
            )))
            if not tv_look or not self.offer_native_ui:
                var size = self._font_size_shown()
                var ideal = self._font_ideal_size
                var steps = List[UINode]()
                steps.append(ui_label(String(size) + String(" pt")))
                steps.append(ui_button(
                    String("font_smaller"), String("Smaller"),
                    0 if size > MIN_FONT_SIZE else UI_DISABLED,
                ))
                steps.append(ui_button(
                    String("font_larger"), String("Larger"),
                    0 if size < MAX_FONT_SIZE else UI_DISABLED,
                ))
                steps.append(ui_button(
                    String("font_ideal"), String("Ideal Size"),
                    0 if ideal > 0 and ideal != size else UI_DISABLED,
                ))
                rows.append(ui_row(String("Size"), ui_hstack(steps^)))
            else:
                rows.append(ui_row(
                    String("Size"), self._area_size_steps(Int(FONT_CODE)),
                ))
            var areas = List[Int]()
            areas.append(Int(FONT_TERMINAL))
            areas.append(Int(FONT_DEBUGGER))
            if not tv_look:
                areas.append(Int(FONT_UI))
            for ref slot in areas:
                rows.append(ui_row(_area_font_title(slot), _font_pick(
                    String("pick_font_") + String(slot),
                    self.area_font_choices[slot],
                )))
                if slot != Int(FONT_UI):
                    rows.append(ui_row(
                        String("Size"), self._area_size_steps(slot),
                    ))
            for font_name_index in range(min(2, len(self._font_names))):
                builtins.append(self._font_names[font_name_index])
        rows.append(ui_row(String(""), ui_preview(
            self.font_choice, self.config.font_size, builtins^,
            String(self.palette_version),
        )))
        return ui_form(rows^)

    def _features_ui(self) -> UINode:
        var keys = _ls_keys()
        var labels = _ls_labels()
        var rows = List[UINode]()
        for key_index in range(len(keys)):
            rows.append(ui_check(keys[key_index], labels[key_index], self._ls_get(keys[key_index])))
        return ui_vstack(rows^)

    def _languages_ui(self) -> UINode:
        var rows = List[List[String]]()
        for ref spec in self.languages_view:
            var servers = String("")
            for candidate_index in range(len(spec.candidates)):
                if candidate_index > 0:
                    servers += String(", ")
                servers += join_args(spec.candidates[candidate_index].argv)
            rows.append([
                spec.language_id
                    + (String(" *") if _has_override(self.config.language_servers, spec.language_id)
                       else String("")),
                String(" ").join(spec.file_types),
                servers,
            ])
        var has = self.selected_language >= 0 \
            and self.selected_language < len(self.languages_view)
        var custom = has and _has_override(
            self.config.language_servers, self.languages_view[self.selected_language].language_id,
        )
        var buttons = List[UINode]()
        buttons.append(ui_button(String("lang_add"), String("Add…")))
        buttons.append(ui_button(String("lang_edit"), String("Edit…"), 0 if has else UI_DISABLED))
        buttons.append(ui_button(
            String("lang_remove"), String("Restore Default"), 0 if custom else UI_DISABLED,
        ))
        var body = List[UINode]()
        body.append(ui_label(
            String("Language servers per language, highest priority first. * marks your changes."),
            UI_SECONDARY,
        ))
        body.append(ui_table(
            String("languages"),
            [String("Language"), String("File types"), String("Servers")],
            rows^, self.selected_language, String("lang_edit"), 8,
        ))
        body.append(ui_hstack(buttons^))
        return ui_vstack(body^)

    def _spelling_ui(self) -> UINode:
        var rows = List[List[String]]()
        var selected_installed = False
        for spec_index in range(len(self.dictionary_specs)):
            var installed = language_dictionary_installed(self.dictionary_specs[spec_index].language_id)
            if spec_index == self.selected_dictionary:
                selected_installed = installed
            rows.append([
                self.dictionary_specs[spec_index].display, self.dictionary_specs[spec_index].language_id,
                String("Installed") if installed else String(""),
            ])
        var has = self.selected_dictionary >= 0 and self.selected_dictionary < len(self.dictionary_specs)
        var buttons = List[UINode]()
        buttons.append(ui_button(
            String("dict_install"), String("Install"),
            0 if has and not selected_installed else UI_DISABLED,
        ))
        buttons.append(ui_button(
            String("dict_remove"), String("Remove"),
            0 if has and selected_installed else UI_DISABLED,
        ))
        var body = List[UINode]()
        body.append(ui_label(
            String("English is built in. Install a dictionary to spell-check another language."),
            UI_SECONDARY,
        ))
        body.append(ui_table(
            String("dictionaries"),
            [String("Language"), String("Code"), String("Status")],
            rows^, self.selected_dictionary, String(""), 8,
        ))
        body.append(ui_hstack(buttons^))
        return ui_vstack(body^)

    def _projects_ui(self) -> UINode:
        var rows = List[List[String]]()
        for ref project_dir in self.config.project_dirs:
            rows.append([project_dir])
        var has = self.selected_project_dir >= 0 \
            and self.selected_project_dir < len(self.config.project_dirs)
        var add = List[UINode]()
        add.append(ui_row(String("Folder"), ui_text(
            String("project_input"), self.project_input, String("~/Projects"),
        )))
        var add_row = List[UINode]()
        add_row.append(ui_form(add^))
        add_row.append(ui_button(
            String("proj_add"), String("Add"),
            0 if len(String(self.project_input.strip()).as_bytes()) > 0 else UI_DISABLED,
        ))
        var buttons = List[UINode]()
        buttons.append(ui_button(String("proj_remove"), String("Remove"), 0 if has else UI_DISABLED))
        var body = List[UINode]()
        body.append(ui_label(
            String("Folders whose subfolders Quick open project lists."),
            UI_SECONDARY,
        ))
        body.append(ui_table(
            String("projects"), [String("Folder")], rows^,
            self.selected_project_dir, String(""), 8,
        ))
        body.append(ui_hstack(buttons^))
        body.append(ui_hstack(add_row^))
        return ui_vstack(body^)

    def _dock_kinds(self) -> List[Tuple[String, String, String, Bool]]:
        """Each kind of tool panel: its label, its keys' suffix, where it
        docks (a ``dock_spec``) and whether it auto-hides."""
        var out = List[Tuple[String, String, String, Bool]]()
        out.append((
            String("Terminals"), String("terminal"), self.config.dock_terminal,
            self.config.auto_hide_terminal,
        ))
        out.append((
            String("Run / Debug"), String("debug"), self.config.dock_debug,
            self.config.auto_hide_debug,
        ))
        out.append((
            String("Tests"), String("test"), self.config.dock_test,
            self.config.auto_hide_test,
        ))
        out.append((
            String("Find Results"), String("find_results"),
            self.config.dock_find_results, self.config.auto_hide_find_results,
        ))
        out.append((
            String("Tasks"), String("tasks"), self.config.dock_tasks,
            self.config.auto_hide_tasks,
        ))
        return out^

    def _panels_ui(self) -> UINode:
        """Where each kind of tool panel docks and whether it auto-hides,
        and the order the edges cut the window in, over a miniature of
        it."""
        var edges = List[String]()
        edges.append(String("Bottom"))
        edges.append(String("Top"))
        edges.append(String("Left"))
        edges.append(String("Right"))
        if self.offer_native_ui:
            edges.append(String("Floating"))
        var rows = List[UINode]()
        for dock_kind in self._dock_kinds():
            var edge = Int(dock_spec_edge(dock_kind[2]))
            if edge >= len(edges):
                edge = Int(dock_spec_home(dock_kind[2]))
            var line = List[UINode]()
            line.append(ui_choice(
                String("dock_") + dock_kind[1], edges.copy(), edge,
            ))
            line.append(ui_check(
                String("auto_hide_") + dock_kind[1], String("Auto-hide"), dock_kind[3],
            ))
            rows.append(ui_row(dock_kind[0], ui_hstack(line^)))
        var order = dock_order_edges(self.config.dock_order)
        var order_rows = List[List[String]]()
        for rank in range(len(order)):
            order_rows.append([
                String(rank + 1) + String(". ") + edge_title(order[rank]),
            ])
        var moves = List[UINode]()
        moves.append(ui_button(
            String("dock_up"), String("Move Up"),
            0 if self.dock_order_selection > 0 else UI_DISABLED,
        ))
        moves.append(ui_button(
            String("dock_down"), String("Move Down"),
            0 if self.dock_order_selection < len(order) - 1 else UI_DISABLED,
        ))
        moves.append(ui_spacer())
        var order_line = List[UINode]()
        order_line.append(ui_table(
            String("dock_order"), [String("Edge")], order_rows^,
            self.dock_order_selection, String(""), 4,
        ))
        order_line.append(ui_vstack(moves^))
        order_line.append(ui_dock_preview(self.config.dock_order))
        var body = List[UINode]()
        body.append(ui_label(
            String("Where each kind of panel docks. Auto-hide rolls it up "
                + "when an editor gets the focus."),
            UI_SECONDARY,
        ))
        body.append(ui_form(rows^))
        body.append(ui_label(
            String("The order the edges cut the window in: the first "
                + "takes its whole side, the next fits beside it."),
            UI_SECONDARY,
        ))
        body.append(ui_hstack(order_line^))
        return ui_vstack(body^)

    def _set_dock(mut self, suffix: String, value: String) -> Bool:
        """A kind's dock choice (an ``EDGE_*``). Floating keeps the edge it
        docked to as its home."""
        var e = ui_int(value)
        if e < 0 or e > Int(EDGE_FLOAT):
            return False
        var current: String
        if suffix == "terminal":
            current = self.config.dock_terminal
        elif suffix == "debug":
            current = self.config.dock_debug
        elif suffix == "test":
            current = self.config.dock_test
        elif suffix == "find_results":
            current = self.config.dock_find_results
        elif suffix == "tasks":
            current = self.config.dock_tasks
        else:
            return False
        var spec = dock_spec(UInt8(e), dock_spec_home(current))
        if e != Int(EDGE_FLOAT):
            spec = dock_spec(UInt8(e), UInt8(e))
        if suffix == "terminal":
            self.config.dock_terminal = spec^
        elif suffix == "debug":
            self.config.dock_debug = spec^
        elif suffix == "test":
            self.config.dock_test = spec^
        elif suffix == "tasks":
            self.config.dock_tasks = spec^
        else:
            self.config.dock_find_results = spec^
        return True

    def _move_dock_edge(mut self, delta: Int):
        """Move the selected edge of the order list up or down."""
        var order = dock_order_edges(self.config.dock_order)
        var from_index = self.dock_order_selection
        var j = from_index + delta
        if from_index < 0 or from_index >= len(order) or j < 0 or j >= len(order):
            return
        order.swap_elements(from_index, j)
        self.config.dock_order = dock_order_spec(order)
        self.dock_order_selection = j
        self.dirty = True

    def ui_set(mut self, key: String, value: String):
        if key == String("section"):
            var s = ui_int(value, self.section)
            if s >= 0 and s <= SECTION_PANELS:
                self.section = s
            return
        if key == String("languages"):
            var s = ui_int(value, self.selected_language)
            if s >= 0 and s < len(self.languages_view):
                self.selected_language = s
            return
        if key == String("dictionaries"):
            var s = ui_int(value, self.selected_dictionary)
            if s >= 0 and s < len(self.dictionary_specs):
                self.selected_dictionary = s
            return
        if key == String("projects"):
            var s = ui_int(value, self.selected_project_dir)
            if s >= 0 and s < len(self.config.project_dirs):
                self.selected_project_dir = s
            return
        if key == String("project_input"):
            self.project_input = value
            return
        if key == String("dock_order"):
            var s = ui_int(value, self.dock_order_selection)
            if s >= 0 and s < 4:
                self.dock_order_selection = s
            return
        # Everything below is a setting.
        if key == String("auto_save"):
            self.config.auto_save = ui_int(value) == 1
        elif key == String("wrap_mode"):
            var w = ui_int(value, self.config.wrap_mode)
            if w >= 0 and w <= 2:
                self.config.wrap_mode = w
        elif key == String("comma_threshold"):
            self.comma_text = _digits(value, 3)
        elif key == String("max_open_windows"):
            self.max_windows_text = _digits(value, 4)
        elif key == String("trim_trailing_whitespace"):
            self.config.trim_trailing_whitespace = ui_bool(value)
        elif key == String("ensure_final_newline"):
            self.config.ensure_final_newline = ui_bool(value)
        elif key == String("compress_kwargs"):
            self.config.compress_kwargs = ui_bool(value)
        elif key == String("cursor_blink"):
            self.config.cursor_blink = ui_bool(value)
        elif key == String("terminal_tmux"):
            self.config.terminal_tmux = ui_bool(value)
        elif key.startswith(String("dock_")):
            if not self._set_dock(String(key.removeprefix(String("dock_"))), value):
                return
        elif key == String("auto_hide_terminal"):
            self.config.auto_hide_terminal = ui_bool(value)
        elif key == String("auto_hide_debug"):
            self.config.auto_hide_debug = ui_bool(value)
        elif key == String("auto_hide_test"):
            self.config.auto_hide_test = ui_bool(value)
        elif key == String("auto_hide_find_results"):
            self.config.auto_hide_find_results = ui_bool(value)
        elif key == String("auto_hide_tasks"):
            self.config.auto_hide_tasks = ui_bool(value)
        elif key == String("look"):
            var look = ui_int(value)
            if look < 0 or look > 2:
                return
            self.config.native_ui = look == 1
            self.config.platinum_ui = look == 2
        elif key == String("theme"):
            var theme_name_index = ui_int(value)
            if theme_name_index < 0 or theme_name_index >= len(self._theme_names):
                return
            self.config.theme = self._theme_names[theme_name_index]
        elif key == String("font"):
            var font_name_index = ui_int(value)
            if font_name_index < 0 or font_name_index >= len(self._font_names):
                return
            self.font_choice = self._font_names[font_name_index]
        elif not self._ls_set(key, ui_bool(value)):
            return
        self.dirty = True

    def ui_act(mut self, id: String):
        if id == String("close"):
            self.close_requested = True
        elif id == String("dock_up"):
            self._move_dock_edge(-1)
        elif id == String("dock_down"):
            self._move_dock_edge(1)
        elif id == String("pick_font"):
            self.font_chooser.open(
                id, String("Font"), self._font_names.copy(), self.font_choice,
            )
        elif id.startswith(String("pick_font_")):
            var slot = ui_int(String(id.removeprefix(String("pick_font_"))))
            if slot >= 0 and slot < len(self.area_font_choices):
                var names = List[String]()
                names.append(same_as_font_label())
                for ref font_name in self._font_names:
                    names.append(font_name)
                self.font_chooser.open(
                    id, _area_font_title(slot), names^,
                    self.area_font_choices[slot],
                )
        elif id.startswith(String("area_smaller_")):
            self._set_area_size(id, String("area_smaller_"), -1)
        elif id.startswith(String("area_larger_")):
            self._set_area_size(id, String("area_larger_"), 1)
        elif id.startswith(String("area_same_")):
            self._set_area_size(id, String("area_same_"), 0)
        elif id == String("font_smaller"):
            self._set_font_size(self._font_size_shown() - 1)
        elif id == String("font_larger"):
            self._set_font_size(self._font_size_shown() + 1)
        elif id == String("font_ideal"):
            if self._font_ideal_size > 0:
                self._set_font_size(self._font_ideal_size)
        elif id == String("lang_add"):
            self.language_editor.open(String(""), List[String](), List[String](), False)
        elif id == String("lang_edit"):
            self._edit_language()
        elif id == String("lang_remove"):
            self._remove_language_override()
        elif id == String("dict_install"):
            self._request_dict(True)
        elif id == String("dict_remove"):
            self._request_dict(False)
        elif id == String("proj_add"):
            self._add_project_dir()
        elif id == String("proj_remove"):
            self._remove_project_dir()

    def _ls_get(self, key: String) -> Bool:
        if key == String("ls_format_on_save"): return self.config.lsp_format_on_save
        if key == String("ls_signature_help"): return self.config.lsp_signature_help
        if key == String("ls_document_highlight"): return self.config.lsp_document_highlight
        if key == String("ls_document_links"): return self.config.lsp_document_links
        if key == String("ls_inlay_hints"): return self.config.lsp_inlay_hints
        if key == String("ls_code_lens"): return self.config.lsp_code_lens
        if key == String("ls_document_colors"): return self.config.lsp_document_colors
        if key == String("ls_linked_editing"): return self.config.lsp_linked_editing
        return self.config.lsp_server_progress

    def _ls_set(mut self, key: String, on: Bool) -> Bool:
        """Set language-feature gate ``key``; False when it isn't one."""
        if key == String("ls_format_on_save"): self.config.lsp_format_on_save = on
        elif key == String("ls_signature_help"): self.config.lsp_signature_help = on
        elif key == String("ls_document_highlight"): self.config.lsp_document_highlight = on
        elif key == String("ls_document_links"): self.config.lsp_document_links = on
        elif key == String("ls_inlay_hints"): self.config.lsp_inlay_hints = on
        elif key == String("ls_code_lens"): self.config.lsp_code_lens = on
        elif key == String("ls_document_colors"): self.config.lsp_document_colors = on
        elif key == String("ls_linked_editing"): self.config.lsp_linked_editing = on
        elif key == String("ls_server_progress"): self.config.lsp_server_progress = on
        else:
            return False
        return True

    def _set_font_size(mut self, size: Int):
        var s = max(MIN_FONT_SIZE, min(size, MAX_FONT_SIZE))
        if s != self.config.font_size:
            self.config.font_size = s
            self.dirty = True

    # --- languages -------------------------------------------------------

    def _rebuild_languages_view(mut self):
        self.languages_view = apply_language_overrides(
            built_in_servers(), self.config.language_servers,
        )

    def _edit_language(mut self):
        if self.selected_language < 0 \
                or self.selected_language >= len(self.languages_view):
            return
        ref spec = self.languages_view[self.selected_language]
        var argvs = List[String]()
        for ref candidate in spec.candidates:
            argvs.append(join_args(candidate.argv))
        var is_built_in = catalog_by_language(
            built_in_servers(), spec.language_id,
        ) >= 0
        self.language_editor.open(
            spec.language_id, spec.file_types, argvs^, is_built_in,
        )

    def _remove_language_override(mut self):
        """Drop the user's override for the selected language: back to the
        built-in servers, or gone if the user added it."""
        if self.selected_language < 0 \
                or self.selected_language >= len(self.languages_view):
            return
        var id = self.languages_view[self.selected_language].language_id
        var rebuilt = List[LanguageServerOverride]()
        for ref server in self.config.language_servers:
            if server.language_id != id:
                rebuilt.append(server.copy())
        self.config.language_servers = rebuilt^
        self.dirty = True
        self._rebuild_languages_view()
        if self.selected_language >= len(self.languages_view):
            self.selected_language = len(self.languages_view) - 1

    def consume_font_chooser(mut self):
        """Take the font the chooser was submitted with into the setting
        it was opened for."""
        if not self.font_chooser.submitted:
            return
        var target = self.font_chooser.target
        var choice = self.font_chooser.choice
        self.font_chooser.close()
        if target == String("pick_font"):
            self.font_choice = choice
        else:
            var slot = ui_int(String(target.removeprefix(String("pick_font_"))))
            if slot < 0 or slot >= len(self.area_font_choices):
                return
            self.area_font_choices[slot] = choice
        self.dirty = True

    def consume_language_editor(mut self):
        """Store the language editor's result once it was saved."""
        if not self.language_editor.submitted:
            return
        var entry = self.language_editor.value()
        self.language_editor.close()
        if len(entry.language_id.as_bytes()) == 0:
            return
        var rebuilt = List[LanguageServerOverride]()
        var replaced = False
        for ref server in self.config.language_servers:
            if server.language_id == entry.language_id:
                rebuilt.append(entry.copy())
                replaced = True
            else:
                rebuilt.append(server.copy())
        if not replaced:
            rebuilt.append(entry.copy())
        self.config.language_servers = rebuilt^
        self.dirty = True
        self._rebuild_languages_view()
        for language_index in range(len(self.languages_view)):
            if self.languages_view[language_index].language_id == entry.language_id:
                self.selected_language = language_index
                break

    # --- spelling --------------------------------------------------------

    def _request_dict(mut self, install: Bool):
        """Queue an install / remove of the selected dictionary for the
        host — only when it would change something."""
        if self.selected_dictionary < 0 or self.selected_dictionary >= len(self.dictionary_specs):
            return
        var language = self.dictionary_specs[self.selected_dictionary].language_id
        var installed = language_dictionary_installed(language)
        if install and not installed:
            self.pending_dictionary_install_language = language
        elif not install and installed:
            self.pending_dictionary_remove_language = language

    # --- projects --------------------------------------------------------

    def _add_project_dir(mut self):
        """Append the typed folder (trailing slashes dropped, duplicates
        ignored) and clear the field."""
        var t = String(self.project_input.strip())
        var bytes = t.as_bytes()
        var length = len(bytes)
        while length > 1 and bytes[length - 1] == 0x2F:
            length -= 1
        if length == 0:
            return
        var path = String(StringSpan(unsafe_from_utf8=bytes[:length]))
        self.project_input = String("")
        for project_dir_index in range(len(self.config.project_dirs)):
            if self.config.project_dirs[project_dir_index] == path:
                self.selected_project_dir = project_dir_index
                return
        self.config.project_dirs.append(path^)
        self.selected_project_dir = len(self.config.project_dirs) - 1
        self.dirty = True

    def _remove_project_dir(mut self):
        if self.selected_project_dir < 0 \
                or self.selected_project_dir >= len(self.config.project_dirs):
            return
        _ = self.config.project_dirs.pop(self.selected_project_dir)
        if self.selected_project_dir >= len(self.config.project_dirs):
            self.selected_project_dir = len(self.config.project_dirs) - 1
        self.dirty = True


# --- helpers --------------------------------------------------------------


def _has_override(
    overrides: List[LanguageServerOverride], language_id: String,
) -> Bool:
    for ref override in overrides:
        if override.language_id == language_id:
            return True
    return False




def _same_as_font_for_all() -> List[String]:
    var out = List[String]()
    for _ in range(FONT_SLOTS):
        out.append(same_as_font_label())
    return out^


def _font_pick(var key: String, var current: String) -> UINode:
    """A font setting's row: what it is, and Choose… to search for another
    (``FontChooser``)."""
    var row = List[UINode]()
    row.append(ui_label(current^))
    row.append(ui_button(key^, String("Choose…")))
    return ui_hstack(row^)


def _area_font_title(slot: Int) -> String:
    """The Settings row label for area ``slot``'s font."""
    if slot == Int(FONT_TERMINAL):
        return String("Terminal font")
    if slot == Int(FONT_DEBUGGER):
        return String("Debugger font")
    return String("UI font")



