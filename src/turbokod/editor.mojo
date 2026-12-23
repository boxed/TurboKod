"""Code editor widget — text buffer, cursor, scrolling, and key handling.

Inspired by what magiblot/turbo gets from Scintilla, but written from scratch
in pure Mojo. The data model is simple `List[String]`, one entry per line.

Editing operations are O(line-length) for in-line insert/delete (Mojo strings
are immutable so each edit rebuilds the affected line) and O(line-count) for
inserting / removing a line. Fine for source files up to a few thousand lines.
"""

from std.collections.list import List

from .canvas import (
    Canvas, paint_drop_shadow, popup_size_for_text,
    utf8_cell_map,
)
from .painter import paint_tooltip_popup, Painter
from .cell import Cell
from .clipboard import (
    CLIP_COPY, CLIP_CUT, CLIP_PASTE, CLIP_SELECT_ALL, clipboard_chord,
    clipboard_copy, clipboard_paste,
)
from .colors import (
    Attr, BG_TRUECOLOR, BLACK, blend_rgb, BLUE, CARET_BG, CARET_FG, CYAN,
    DARK_GRAY, DIFF_ADD_BG, DIFF_ADD_EMPH, DIFF_REM_BG, DIFF_REM_EMPH,
    EDITOR_BG, EDITOR_FG, FG_TRUECOLOR, LIGHT_BLUE, LIGHT_GRAY, LIGHT_GREEN,
    LIGHT_MAGENTA, LIGHT_RED, LIGHT_YELLOW, MAGENTA, STYLE_BOLD, STYLE_UNDERLINE,
    STYLE_UNDERLINE_CURLY, SYN_COMMENT, SYN_IDENT, SYN_STRING, WHITE, YELLOW,
)
from .diagnostic_menu import DiagnosticMenuRequest
from .diff import (
    MergeRegion, OP_EQUAL, diff3_regions, diff_lines,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOD_KEY, EVENT_MOUSE,
    KEY_BACKSPACE, KEY_DELETE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC, KEY_HOME,
    KEY_LEFT, KEY_NONE, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_SPACE, KEY_TAB,
    KEY_UP,
    MOD_ALT, MOD_CTRL, MOD_KEY_ALT, MOD_META, MOD_NONE, MOD_SHIFT,
    ClickCycle, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE, MOUSE_BUTTON_RIGHT,
    MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .editorconfig import EditorConfig, load_editorconfig_for_path
from .file_io import (
    FileInfo, read_existing_file, stat_file, write_file_stamped,
)
from .git_blame import BlameLine, BlameTable
from .git_changes import (
    GIT_CHANGE_ADDED, GIT_CHANGE_MODIFIED, GIT_CHANGE_NONE,
    GitRevertBlock, GitRevertRequest, compute_deletion_revert_block_lines,
    compute_revert_block_lines,
)
from .highlight import (
    CompletionRequest, DefinitionRequest, EditorContextMenuRequest,
    GrammarRegistry, Highlight, HighlightCache, HighlightList, HoverRequest,
    extension_of,
    highlight_comment_attr, highlight_string_attr,
    line_comment_for_extension, sync_highlights, word_at,
)
from .kwarg_conceal import (
    build_concealed_segment, kwarg_conceal_ranges,
    kwarg_separator_for_extension,
)
from .lsp_dispatch import (
    CodeAction, CodeActionFileEdit,
    CompletionItem, DIAGNOSTIC_SEVERITY_ERROR, DIAGNOSTIC_SEVERITY_HINT,
    DIAGNOSTIC_SEVERITY_INFO, DIAGNOSTIC_SEVERITY_WARNING, Diagnostic, TextEditEntry,
    uri_to_path,
)
from .spell import (
    Speller, SpellActionRequest, find_misspelled_runs,
    has_spell_noinspection_directive,
)
from .terminal import terminal_supports_extended_underline
from std.collections.optional import Optional
from .geometry import Point, Rect
from .posix import append_string_bytes, monotonic_ms, realpath_or_self
from .search_options import (
    SearchOptions, SearcherCache, default_search_options,
)
from .string_utils import (
    byte_of_cell_in, byte_slice, cells_between, codepoint_at, display_columns,
    is_ascii_ident_byte, is_printable_text_key, is_word_codepoint,
    leading_indent_bytes, next_token_end, past_empty_match,
    previous_codepoint_start, previous_token_start, same_text, seg_cell_offset,
    split_lines,
    split_lines_no_trailing, text_cells, trailing_ws_start,
    truncate_to_columns, utf8_byte_of_cell, utf8_cell_of_byte,
    utf8_codepoint_size, utf8_floor, utf8_step_forward, word_end_from,
    word_range_at, word_start_before,
)
from .text_view import (
    Selection, VisualLine, ordered_span, paint_selection_overlay, pos_less,
    word_drag_span,
    smart_wrap_lines, wrap_lines,
)
from .config import WRAP_NONE, WRAP_SMART
from .case_fold import swap_ascii_case
from .line_sort import sorted_order_ci
from .stable_sort import stable_sort


# --- Helpers ----------------------------------------------------------------



# ``Diagnostic.code`` of the ones an on-save action reported rather than
# a language server (``Editor.set_on_save_diagnostics``).
comptime ON_SAVE_DIAGNOSTIC_CODE = "turbokod.on-save"


def _completion_kind_name(kind: Int) -> String:
    """Map an LSP ``CompletionItemKind`` integer to its human-readable
    name. Unknown kinds get an empty string so the column stays blank
    rather than rendering noise.
    """
    if kind == 1:   return String("text")
    if kind == 2:   return String("method")
    if kind == 3:   return String("function")
    if kind == 4:   return String("constructor")
    if kind == 5:   return String("field")
    if kind == 6:   return String("variable")
    if kind == 7:   return String("class")
    if kind == 8:   return String("interface")
    if kind == 9:   return String("module")
    if kind == 10:  return String("property")
    if kind == 11:  return String("unit")
    if kind == 12:  return String("value")
    if kind == 13:  return String("enum")
    if kind == 14:  return String("keyword")
    if kind == 15:  return String("snippet")
    if kind == 16:  return String("color")
    if kind == 17:  return String("file")
    if kind == 18:  return String("reference")
    if kind == 19:  return String("folder")
    if kind == 20:  return String("enum member")
    if kind == 21:  return String("constant")
    if kind == 22:  return String("struct")
    if kind == 23:  return String("event")
    if kind == 24:  return String("operator")
    if kind == 25:  return String("type parameter")
    return String("")


def _is_completion_autotrigger_byte(key: UInt32) -> Bool:
    """True iff typing the ASCII byte ``key`` should kick off an
    as-you-type completion request.

    Word codepoints (letters, digits, underscore) extend the current
    identifier; ``.`` is the canonical member-access trigger across
    every language server we ship. We deliberately don't include
    ``(``, ``,``, ``=`` etc. — those tend to fire signature-help /
    auto-import suggestions that are noisy when invoked on every
    keystroke.
    """
    if key >= UInt32(0x80):
        return False
    return is_ascii_ident_byte(UInt8(key)) or key == UInt32(0x2E)  # or '.'



def _completion_overlap_start(
    line: String, cursor_col: Int, insert_text: String,
) -> Int:
    """Leftmost column on ``line`` such that ``line[col, cursor_col)``
    is a byte-exact prefix of ``insert_text`` — i.e. how much of what
    the user already typed gets eaten by accepting the completion.

    Fallback anchor for when the server didn't supply a ``textEdit``
    range. Handles the common path-style case: typing ``reviews/re``
    while ``reviews/reviews__tags.html`` is offered — the word-boundary
    anchor stops after the ``/`` and would yield
    ``reviews/reviews/reviews__tags.html``, but the overlap span here
    is the entire typed ``reviews/re`` (it's a prefix of the insert
    text), so accepting replaces all 10 bytes instead.

    Returns ``cursor_col`` (no widening) when nothing matches.
    """
    var line_bytes = line.as_bytes()
    var insert_text_bytes = insert_text.as_bytes()
    var max_overlap = cursor_col
    if max_overlap > len(insert_text_bytes):
        max_overlap = len(insert_text_bytes)
    if cursor_col > len(line_bytes):
        max_overlap = 0
    for try_len in range(max_overlap, 0, -1):
        var ok = True
        for offset in range(try_len):
            if line_bytes[cursor_col - try_len + offset] != insert_text_bytes[offset]:
                ok = False
                break
        if ok:
            return cursor_col - try_len
    return cursor_col


def _rtrim(text: String) -> String:
    """Drop trailing ASCII spaces and tabs. Used by ``_disk_text`` to honor
    the editorconfig ``trim_trailing_whitespace`` property."""
    var n = trailing_ws_start(text, len(text.as_bytes()))
    if n == len(text.as_bytes()):
        return text
    return byte_slice(text, 0, n)


@always_inline
def _span_cells(
    cell_map: List[Int], cell_count: Int, lo: Int, hi: Int,
) -> Tuple[Int, Int]:
    """The ``[start, end)`` cell columns a painted segment's bytes
    ``[lo, hi)`` cover, clamped to the segment. ``cell_map`` is the
    segment's byte → cell map and ``cell_count`` its total width; an
    empty result means the span misses the segment. Every paint overlay
    (syntax, spell, diagnostics, links, matches, …) maps through here, so
    a wide glyph is recolored once however many bytes feed it."""
    var b0 = max(lo, 0)
    var b1 = min(hi, len(cell_map))
    if b0 >= b1:
        return (0, 0)
    return (cell_map[b0], cell_map[b1] if b1 < len(cell_map) else cell_count)


@always_inline
def _paint_attr_span(
    mut canvas: Canvas, painter: Painter, x0: Int, x_max: Int, y: Int,
    cells: Tuple[Int, Int], attr: Attr,
):
    """Set ``attr`` on cells ``cells`` of the segment starting at screen
    column ``x0``, stopping at ``x_max`` (the content edge)."""
    for c in range(cells[0], cells[1]):
        if x0 + c >= x_max:
            break
        painter.set_attr(canvas, x0 + c, y, attr)


def _diagnostic_label(diagnostic: Diagnostic) -> String:
    """``[source] message`` — how a diagnostic reads in tooltips and menus
    (just the message when the server gave no source)."""
    if len(diagnostic.source.as_bytes()) > 0:
        return String("[") + diagnostic.source + String("] ") + diagnostic.message
    return diagnostic.message


def _diagnostic_intersects_row(diagnostic: Diagnostic, row: Int) -> Bool:
    """True iff ``diagnostic`` covers any byte on ``row``. LSP ranges can
    span multiple rows (e.g. an unclosed bracket marked from open to
    EOF), so the renderer needs to project per row."""
    return diagnostic.start_row <= row and row <= diagnostic.end_row


def _diagnostic_byte_start_for_row(diagnostic: Diagnostic, row: Int) -> Int:
    """Buffer-byte start column for ``diagnostic`` *on row ``row``*. For the
    first row of a multi-row diagnostic this is ``diagnostic.start_col``; for
    a continuation row the diagnostic starts at column 0 of that row."""
    if row == diagnostic.start_row:
        return diagnostic.start_col
    return 0


def _diagnostic_byte_end_for_row(diagnostic: Diagnostic, row: Int, line_len: Int) -> Int:
    """Buffer-byte end column for ``diagnostic`` *on row ``row``*. For rows
    strictly between start and end, the diagnostic occupies the whole
    line; ``end_col`` only applies on ``end_row``. ``line_len`` is the
    underlying byte length of the line so a multi-row range can clip to
    the actual line end on continuation rows. We also force a one-cell
    minimum span on a single-row range with start==end so empty
    diagnostics (e.g. "missing semicolon at end-of-line") still paint
    a visible squiggle on at least one column."""
    if row < diagnostic.end_row:
        var n = line_len
        if n < 1:
            n = 1
        return n
    # row == diag.end_row
    var hi = diagnostic.end_col
    if row == diagnostic.start_row and hi <= diagnostic.start_col:
        hi = diagnostic.start_col + 1
    return hi


def _diagnostic_covers_byte(diagnostic: Diagnostic, row: Int, byte_col: Int) -> Bool:
    """True iff ``(row, byte_col)`` falls inside ``diagnostic``'s range.

    Continuation rows (rows strictly between start and end) are treated
    as fully covered — that mirrors how the underline pass paints them.
    Zero-width single-row diagnostics ("missing semicolon at end of
    line") cover the one byte at ``start_col`` so the user can still
    hover them."""
    if not _diagnostic_intersects_row(diagnostic, row):
        return False
    if row > diagnostic.start_row and row < diagnostic.end_row:
        return byte_col >= 0
    var lo = _diagnostic_byte_start_for_row(diagnostic, row)
    if byte_col < lo:
        return False
    if row < diagnostic.end_row:
        # On the start row of a multi-row range — diagnostic continues
        # to end of line, so any byte at or past ``lo`` qualifies.
        return True
    # row == diag.end_row.
    var hi = diagnostic.end_col
    if row == diagnostic.start_row and hi <= diagnostic.start_col:
        hi = diagnostic.start_col + 1
    return byte_col < hi


def _diagnostic_severity_to_minimap_kind(severity: Int) -> Int:
    """Map LSP severity → the minimap-hover ``kind`` discriminant the
    tooltip-paint pass already understands. Errors=3, warnings=4,
    info=5, hints=6; unknown severities fall through to info so the
    tooltip still surfaces. Matches ``_minimap_kind_in_slice``'s
    numbering exactly so the rendering branches don't need to know
    where the hit came from."""
    if severity == DIAGNOSTIC_SEVERITY_ERROR:
        return 3
    if severity == DIAGNOSTIC_SEVERITY_WARNING:
        return 4
    if severity == DIAGNOSTIC_SEVERITY_HINT:
        return 6
    return 5


def _diagnostic_underline_color(severity: Int) -> UInt8:
    """Map LSP severity → squiggle color. Errors = LIGHT_RED, warnings
    = LIGHT_YELLOW, info = LIGHT_BLUE, hints = DARK_GRAY (subtle so
    they don't compete with real problems). Unknown severities default
    to LIGHT_BLUE — the spec says clients can ignore unknowns, but
    "color them as info" is friendlier than dropping them."""
    if severity == DIAGNOSTIC_SEVERITY_ERROR:
        return LIGHT_RED
    if severity == DIAGNOSTIC_SEVERITY_WARNING:
        return LIGHT_YELLOW
    if severity == DIAGNOSTIC_SEVERITY_HINT:
        return DARK_GRAY
    return LIGHT_BLUE


# Review context-dimming: how far an unchanged line's foreground is mixed
# toward its (already darkened) background, and how far its background is
# darkened toward black. Blending toward black darkens dark themes and turns
# light themes grayish — both make changed lines pop against the receding
# context, which is the whole point.
comptime _REVIEW_DIM_FG: Int = 38
comptime _REVIEW_DIM_BG: Int = 30


def _review_dim_attr(attr: Attr, palette: List[UInt32]) -> Attr:
    """Dim one unchanged-context cell: darken its background toward black,
    then mix its foreground toward that darkened background so the text
    recedes. Blends off the resolved palette RGB, so it works for any
    theme — dark surfaces get darker, light ones turn grayish."""
    var black = UInt32(0)
    var bg: UInt32
    if (attr.color_mode & BG_TRUECOLOR) != 0:
        bg = attr.bg_rgb
    elif Int(attr.bg) < len(palette):
        bg = palette[Int(attr.bg)]
    else:
        bg = black
    var new_bg = blend_rgb(bg, black, _REVIEW_DIM_BG)
    var fg: UInt32
    if (attr.color_mode & FG_TRUECOLOR) != 0:
        fg = attr.fg_rgb
    elif Int(attr.fg) < len(palette):
        fg = palette[Int(attr.fg)]
    else:
        fg = new_bg
    var new_fg = blend_rgb(fg, new_bg, _REVIEW_DIM_FG)
    return attr.with_fg_rgb(new_fg).with_bg_rgb(new_bg)


def _split_buffer_lines(text: String) -> List[String]:
    """Split disk bytes into the buffer's line-list shape.

    ``TextBuffer.__init__`` is built on it (split on ``\\n``; trailing
    ``\\r`` before each ``\\n`` is stripped so CRLF files share their
    line-list shape with LF files; a trailing ``\\n`` produces a
    trailing empty line). Used by the 3-way merge so the merge base,
    the buffer, and the new on-disk content line up cell-for-cell —
    any difference in how we tokenize lines would make the merge
    spuriously flag whole files as conflicts.
    """
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    var offset = 0
    while offset < len(bytes):
        if bytes[offset] == 0x0A:
            var line_end = offset
            if line_end > start and bytes[line_end - 1] == 0x0D:
                line_end -= 1
            out.append(byte_slice(text, start, line_end))
            start = offset + 1
        offset += 1
    var end = len(bytes)
    if end > start and bytes[end - 1] == 0x0D:
        end -= 1
    out.append(String(StringSpan(unsafe_from_utf8=bytes[start:end])))
    return out^


def _span_is(text: String, span: Span[UInt8, _]) -> Bool:
    var bytes = text.as_bytes()
    var length = len(bytes)
    if length != len(span):
        return False
    for offset in range(length):
        if bytes[offset] != span[offset]:
            return False
    return True


def _split_lines_sharing(text: String, like: List[String]) -> List[String]:
    """``_split_buffer_lines(text)``, except that a line ``like`` has in
    the same place — counted from the top, or from the bottom — is
    ``like``'s ``String`` rather than a new one, so the two lists share
    its bytes (a ``String`` copy does).

    For the copy of a file at ``HEAD`` next to its buffer: an unmodified
    file's every line is the buffer's, and a modified one's are on both
    sides of the edit, so the copy costs its list of 24-byte headers
    instead of the file's text a second time (1.9 MB to 0.5 on a 19k-line
    file)."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var count = 1
    for offset in range(length):
        if bytes[offset] == 0x0A:
            count += 1
    # Where a line counted from the bottom sits in ``like``.
    var shift = len(like) - count
    var out = List[String](capacity=count)
    var start = 0
    var line_index = 0
    for offset in range(length + 1):
        if offset < length and bytes[offset] != 0x0A:
            continue
        var end = offset
        if end > start and bytes[end - 1] == 0x0D:
            end -= 1
        var span = bytes[start:end]
        if line_index < len(like) and _span_is(like[line_index], span):
            out.append(like[line_index])
        elif shift != 0 and line_index + shift >= 0 and line_index + shift < len(like) \
                and _span_is(like[line_index + shift], span):
            out.append(like[line_index + shift])
        else:
            out.append(String(StringSpan(unsafe_from_utf8=span)))
        start = offset + 1
        line_index += 1
    return out^


def _mapped_row(row_map: List[Int], row: Int) -> Int:
    """Where ``row`` went, per ``row_map`` (new row of each old one, -1
    for a line that went): a gone line's row is as far below the last
    line before it that stayed. Clamped by whoever installs the caret."""
    if row < 0 or row >= len(row_map):
        return row
    var kept_row = row
    while kept_row >= 0 and row_map[kept_row] < 0:
        kept_row -= 1
    if kept_row < 0:
        return row
    return row_map[kept_row] + (row - kept_row)


def _detect_line_ending(text: String) -> String:
    """Pick a line-ending style for ``text``. Returns ``"crlf"`` when
    the majority of ``\\n`` line breaks are preceded by ``\\r``, and
    ``"lf"`` otherwise (including for empty / no-newline input).

    Used by ``Editor.from_file`` to remember a CRLF file's style so
    ``_disk_text`` can re-emit ``\\r\\n`` on save, preventing a
    full-file CRLF→LF diff on round-trip. ``editorconfig`` always wins
    if it sets ``end_of_line`` explicitly.
    """
    var bytes = text.as_bytes()
    var length = len(bytes)
    var newline_count = 0
    var crlf_count = 0
    var offset = 0
    while offset < length:
        if bytes[offset] == 0x0A:
            newline_count += 1
            if offset > 0 and bytes[offset - 1] == 0x0D:
                crlf_count += 1
        offset += 1
    if newline_count > 0 and crlf_count * 2 >= newline_count:
        return String("crlf")
    return String("lf")


# --- UTF-8 boundary helpers -------------------------------------------------
#
# The buffer's column model is byte-indexed (insert/delete need byte access),
# but the cursor must always land on a codepoint boundary so a multi-byte
# character behaves as one indivisible step. These helpers keep that invariant
# and translate between byte offsets and cell columns when vertical movement
# or a mouse click crosses lines whose byte and cell widths disagree.
# ``utf8_codepoint_size`` lives in ``string_utils`` so soft-wrap and cursor
# stepping share one source of truth for UTF-8 lead-byte decoding.


# --- TextBuffer -------------------------------------------------------------


def _bookmark_attr() -> Attr:
    """A bookmarked row's line-number cells (or its marker cell, with
    line numbers off), and its mark in the minimap."""
    return Attr(BLACK, LIGHT_MAGENTA)


def _merged_mark(
    head_mark: Bool, head_len: Int, tail_mark: Bool, tail_len: Int,
) -> Bool:
    """Whether the row made by joining a head and a tail is bookmarked.

    A bookmark belongs to its line's text, so it goes with whichever side
    keeps text: either side's mark when both do, the one side's mark when
    only one does. Deleting a bookmarked line's text and its newline
    (selecting from column 0 of it to column 0 of the next) leaves an
    empty head, so the bookmark goes with the deleted text rather than
    jumping onto the line below."""
    if head_len > 0 and tail_len > 0:
        return head_mark or tail_mark
    if head_len > 0:
        return head_mark
    if tail_len > 0:
        return tail_mark
    return head_mark or tail_mark


comptime _NO_EDIT = 1 << 60
"""``TextBuffer._edit_head`` / ``_edit_tail`` (and the editor's
``_highlight_clean_tail``) when nothing has been edited: more rows than any
buffer has."""


struct TextBuffer(Copyable, Movable):
    """Line-oriented buffer. Always has at least one (possibly empty) line."""
    var lines: List[String]
    var marks: List[Bool]
    """Bookmarked rows (Edit ▸ Bookmarks). Empty while nothing is
    bookmarked, so a buffer without bookmarks pays nothing; otherwise
    parallel to ``lines``. The structural edits below (``replace_range``
    and its wrappers — ``insert``, ``split``, ``delete_at`` /
    ``delete_before`` — ``insert_rows``, ``delete_rows``,
    ``replace_lines``) keep it in step, which is what makes a bookmark
    follow its line's text through edits. Reshaping ``lines`` directly
    instead leaves bookmarks on the wrong rows."""
    var mark_count: Int
    var _edit_head: Int
    """How many rows at the top the structural edits below have left
    alone since ``take_edit_span`` — and ``_edit_tail`` how many at the
    bottom. Between them is everything that was inserted, removed or
    rewritten, however the row numbers moved: a head row keeps its index,
    a tail row its distance from the end. ``_NO_EDIT`` for none; a new
    buffer starts as all edit. This is what lets the tokenizer (and
    anything else with per-row state) follow an edit that changes the line
    count instead of starting over. A row written through ``lines[r] =``
    isn't seen here; ``Editor._mark_highlight_dirty`` is told about those."""
    var _edit_tail: Int

    def __init__(out self):
        self.lines = List[String]()
        self.lines.append(String(""))
        self.marks = List[Bool]()
        self.mark_count = 0
        self._edit_head = 0
        self._edit_tail = 0

    def __init__(out self, var text: String):
        # CRLF is folded to LF here; the file's line ending is tracked
        # separately (``_detect_line_ending``) and re-emitted at save time
        # via ``EditorConfig.line_separator``.
        self.lines = _split_buffer_lines(text)
        self.marks = List[Bool]()
        self.mark_count = 0
        self._edit_head = 0
        self._edit_tail = 0

    def _note_edit(mut self, head: Int, tail: Int):
        """An edit left the first ``head`` rows and the last ``tail``
        alone."""
        if head < self._edit_head:
            self._edit_head = max(head, 0)
        if tail < self._edit_tail:
            self._edit_tail = max(tail, 0)

    def take_edit_span(mut self) -> Tuple[Int, Int]:
        """``(head, tail)``: the rows at the top and at the bottom that no
        structural edit has touched since the last call (``_NO_EDIT`` each
        when there was none)."""
        var span = (self._edit_head, self._edit_tail)
        self._edit_head = _NO_EDIT
        self._edit_tail = _NO_EDIT
        return span

    def line_count(self) -> Int:
        return len(self.lines)

    def line(self, row: Int) -> String:
        if 0 <= row and row < len(self.lines):
            return self.lines[row]
        return String("")

    def line_length(self, row: Int) -> Int:
        if 0 <= row and row < len(self.lines):
            return len(self.lines[row].as_bytes())
        return 0

    # --- bookmarks ---------------------------------------------------------

    def is_marked(self, row: Int) -> Bool:
        return 0 <= row and row < len(self.marks) and self.marks[row]

    def set_mark(mut self, row: Int, on: Bool):
        if row < 0 or row >= len(self.lines) or self.is_marked(row) == on:
            return
        if len(self.marks) != len(self.lines):
            self._fit_marks()
        self.marks[row] = on
        self.mark_count += 1 if on else -1
        if self.mark_count == 0:
            self.clear_marks()

    def move_mark(mut self, src: Int, dst: Int):
        """Move ``src``'s bookmark to ``dst`` (when ``src`` has one) — for
        an insert that pushed the bookmarked text down to another row."""
        if src == dst or not self.is_marked(src):
            return
        self.set_mark(dst, True)
        self.set_mark(src, False)

    def clear_marks(mut self):
        self.marks = List[Bool]()
        self.mark_count = 0

    def invert_marks(mut self):
        self._fit_marks()
        for mark_index in range(len(self.marks)):
            self.marks[mark_index] = not self.marks[mark_index]
        self.mark_count = len(self.marks) - self.mark_count
        if self.mark_count == 0:
            self.clear_marks()

    def _fit_marks(mut self):
        """Make ``marks`` parallel to ``lines`` (padding with unmarked
        rows) before writing one."""
        var length = len(self.lines)
        if len(self.marks) == length:
            return
        while len(self.marks) > length:
            _ = self.marks.pop()
        while len(self.marks) < length:
            self.marks.append(False)
        self.mark_count = 0
        for mark_index in range(length):
            if self.marks[mark_index]:
                self.mark_count += 1

    def _insert_marks(mut self, at: Int, k: Int):
        """Unmarked rows for ``k`` lines put in front of row ``at``."""
        if len(self.marks) == 0 or k <= 0:
            return
        var old = len(self.marks)
        for _ in range(k):
            self.marks.append(False)
        var mark_index = old - 1
        while mark_index >= at:
            self.marks[mark_index + k] = self.marks[mark_index]
            self.marks[mark_index] = False
            mark_index -= 1

    def _delete_marks(mut self, at: Int, k: Int):
        """Drop the marks of the ``k`` rows from ``at``."""
        if len(self.marks) == 0 or k <= 0:
            return
        var end = min(at + k, len(self.marks))
        for mark_index in range(at, end):
            if self.marks[mark_index]:
                self.mark_count -= 1
        var removed = end - at
        for mark_index in range(at, len(self.marks) - removed):
            self.marks[mark_index] = self.marks[mark_index + removed]
        for _ in range(removed):
            _ = self.marks.pop()
        if self.mark_count == 0:
            self.clear_marks()

    def delete_marked_rows(mut self) -> Int:
        """Remove every bookmarked row, returning how many went. One
        compacting pass that moves each surviving row once, so deleting
        thousands of scattered rows costs the same as deleting one."""
        var removed = self.mark_count
        if removed == 0:
            return 0
        var w = 0
        for r in range(len(self.lines)):
            if self.is_marked(r):
                continue
            if w != r:
                self.lines.swap_elements(w, r)
            w += 1
        while len(self.lines) > w:
            _ = self.lines.pop()
        self.clear_marks()
        if len(self.lines) == 0:
            self.lines.append(String(""))
        self._note_edit(0, 0)
        return removed

    # --- edits -------------------------------------------------------------

    def replace_range(
        mut self, start_row: Int, start_col: Int, end_row: Int, end_col: Int, text: String,
    ) -> Tuple[Int, Int]:
        """Replace ``[(start_row, start_col), (end_row, end_col))`` with ``text`` (``\n`` starts a
        new row) and return the position just past the inserted text —
        the one splice every insert / delete / replace goes through.
        Columns are clamped to their rows and the end to the start; a
        start row outside the buffer changes nothing.

        Bookmarks: the rows the range spanned collapse into one, bookmarked
        per ``_merged_mark`` on what survives of the first and last row;
        when only the last row's tail survives and ``text`` adds rows, the
        bookmark goes down with that tail (an insert at column 0 pushes the
        line's text, and so its bookmark, below the new rows)."""
        var n_rows = len(self.lines)
        if start_row < 0 or start_row >= n_rows:
            return (start_row, start_col)
        var clamped_end_row = min(max(end_row, start_row), n_rows - 1)
        var start_row_length = len(self.lines[start_row].as_bytes())
        var clamped_start_col = min(max(start_col, 0), start_row_length)
        var end_row_length = len(self.lines[clamped_end_row].as_bytes())
        var clamped_end_col = min(max(end_col, 0), end_row_length)
        if clamped_end_row == start_row and clamped_end_col < clamped_start_col:
            clamped_end_col = clamped_start_col
        var text_bytes = text.as_bytes()
        var text_length = len(text_bytes)
        var first_newline = -1
        var last_newline = -1
        for offset in range(text_length):
            if text_bytes[offset] == 0x0A:
                if first_newline < 0:
                    first_newline = offset
                last_newline = offset
        var head_end = text_length if first_newline < 0 else first_newline
        # The start row becomes head + the text up to its first newline
        # (+ the tail, with no newline); the tail goes on the last new row.
        var head = self.lines[start_row]
        var tail = self.lines[clamped_end_row]
        var head_bytes = head.as_bytes()
        var tail_bytes = tail.as_bytes()
        var tail_n = end_row_length - clamped_end_col
        var row0 = String()
        row0.reserve_bytes(clamped_start_col + head_end + (tail_n if first_newline < 0 else 0))
        row0 += StringSpan(unsafe_from_utf8=head_bytes[0:clamped_start_col])
        row0 += StringSpan(unsafe_from_utf8=text_bytes[0:head_end])
        var rows = List[String]()
        var inserted_end_row = start_row
        var inserted_end_col: Int
        if first_newline < 0:
            inserted_end_col = len(row0.as_bytes())
            row0 += StringSpan(unsafe_from_utf8=tail_bytes[clamped_end_col:end_row_length])
        else:
            var p = first_newline + 1
            while p <= last_newline:
                var q = p
                while text_bytes[q] != 0x0A:
                    q += 1
                rows.append(String(StringSpan(unsafe_from_utf8=text_bytes[p:q])))
                p = q + 1
            var last = String()
            last.reserve_bytes(text_length - last_newline - 1 + tail_n)
            last += StringSpan(unsafe_from_utf8=text_bytes[last_newline + 1:text_length])
            inserted_end_col = len(last.as_bytes())
            last += StringSpan(unsafe_from_utf8=tail_bytes[clamped_end_col:end_row_length])
            rows.append(last^)
            inserted_end_row = start_row + len(rows)
        if len(self.marks) > 0:
            var m = _merged_mark(
                self.is_marked(start_row), clamped_start_col, self.is_marked(clamped_end_row), tail_n,
            )
            # Mark ``clamped_end_row`` too, so clearing ``start_row`` can't drop the last
            # bookmark (and with it the list) before ``delete_rows``.
            self.set_mark(clamped_end_row, m)
            self.set_mark(start_row, m)
        self.lines[start_row] = row0^
        self.delete_rows(start_row + 1, clamped_end_row - start_row)
        if len(rows) > 0:
            self.insert_rows(start_row + 1, rows^)
            if clamped_start_col == 0 and tail_n > 0:
                self.move_mark(start_row, inserted_end_row)
        self._note_edit(start_row, len(self.lines) - 1 - inserted_end_row)
        return (inserted_end_row, inserted_end_col)

    def insert(mut self, row: Int, col: Int, text: String):
        _ = self.replace_range(row, col, row, col, text)

    def delete_at(mut self, row: Int, col: Int):
        """Delete one codepoint at (row, col). If past EOL, joins next line."""
        if row < 0 or row >= len(self.lines):
            return
        var length = len(self.lines[row].as_bytes())
        if col >= length:
            if row + 1 < len(self.lines):
                _ = self.replace_range(row, length, row + 1, 0, String(""))
            return
        var next_position = utf8_step_forward(self.lines[row], col)
        _ = self.replace_range(row, col, row, next_position, String(""))

    def delete_before(mut self, row: Int, col: Int) -> Tuple[Int, Int]:
        """Backspace one codepoint. Returns the new cursor (row, col)."""
        if col > 0:
            var previous_col = previous_codepoint_start(self.lines[row], col)
            _ = self.replace_range(row, previous_col, row, col, String(""))
            return (row, previous_col)
        if row > 0:
            var previous_len = len(self.lines[row - 1].as_bytes())
            _ = self.replace_range(row - 1, previous_len, row, 0, String(""))
            return (row - 1, previous_len)
        return (row, col)

    def split(mut self, row: Int, col: Int) -> Tuple[Int, Int]:
        """Split line at col (Enter key). Returns the new cursor (row+1, 0)."""
        return self.replace_range(row, col, row, col, String("\n"))

    def delete_rows(mut self, at: Int, k: Int):
        """Remove the ``k`` rows from ``at``, moving the rows below once:
        once per row, deleting a big selection took seconds."""
        if k <= 0:
            return
        self._delete_marks(at, k)
        self._note_edit(at, len(self.lines) - at - k)
        if k == 1:
            _ = self.lines.pop(at)
            return
        for row in range(at, len(self.lines) - k):
            self.lines.swap_elements(row, row + k)
        for _ in range(k):
            _ = self.lines.pop()

    def insert_rows(mut self, at: Int, var rows: List[String]):
        """Put ``rows`` in front of row ``at``, moving the rows below once
        for all of them: once per row, pasting thousands of lines into a
        big file took seconds."""
        var k = len(rows)
        if k == 0:
            return
        self._insert_marks(at, k)
        self._note_edit(at, len(self.lines) - at)
        if k == 1:
            self.lines.insert(at, rows[0])
            return
        var old = len(self.lines)
        for _ in range(k):
            self.lines.append(String(""))
        var row = old - 1
        while row >= at:
            self.lines.swap_elements(row, row + k)
            row -= 1
        for row_index in range(k):
            self.lines[at + row_index] = rows[row_index]

    def replace_lines(
        mut self, var new_lines: List[String], new_marks: List[Bool],
    ):
        """Swap in a whole new line list — undo / redo, a reload or merge
        from disk, a git revert — carrying the bookmarks across.

        Rows in the unchanged prefix and suffix keep their bookmarks (the
        suffix ones shifted by the line-count change). The changed rows
        between take ``new_marks``, which is parallel to ``new_lines`` or
        empty for none: what an undo snapshot remembered for them, so
        undoing Delete bookmarked lines brings the bookmarks back too.
        Costs one string compare per unchanged row, against the copy of
        every row the swap already made — a pointer compare when the two
        lists share their strings, as an undo's do."""
        if len(new_lines) == 0:
            new_lines.append(String(""))
        var old_n = len(self.lines)
        var new_n = len(new_lines)
        var lim = min(old_n, new_n)
        var p = 0
        while p < lim and same_text(self.lines[p], new_lines[p]):
            p += 1
        var s = 0
        while s < lim - p and same_text(self.lines[old_n - 1 - s], new_lines[new_n - 1 - s]):
            s += 1
        self._note_edit(p, s)
        if len(self.marks) == 0 and len(new_marks) == 0:
            self.lines = new_lines^
            return
        var marks = List[Bool](capacity=new_n)
        var count = 0
        for new_mark_index in range(new_n):
            var m: Bool
            if new_mark_index < p:
                m = self.is_marked(new_mark_index)
            elif new_mark_index >= new_n - s:
                m = self.is_marked(new_mark_index - new_n + old_n)
            else:
                m = new_mark_index < len(new_marks) and new_marks[new_mark_index]
            marks.append(m)
            if m:
                count += 1
        self.lines = new_lines^
        if count == 0:
            self.clear_marks()
        else:
            self.marks = marks^
            self.mark_count = count


@fieldwise_init
struct _WrapKey(ImplicitlyCopyable, Movable):
    """The inputs a wrapped measurement of the buffer depends on: its
    edit count, the text area's size, the wrap mode and the indent size
    (the hanging indent)."""
    var change_count: Int
    var content_h: Int
    var content_w: Int
    var wrap_mode: Int
    var indent: Int

    def __eq__(self, other: Self) -> Bool:
        return self.change_count == other.change_count \
            and self.content_h == other.content_h \
            and self.content_w == other.content_w \
            and self.wrap_mode == other.wrap_mode \
            and self.indent == other.indent


# --- Undo / redo ------------------------------------------------------------


comptime _UNDO_STACK_LIMIT = 500
"""Cap per-window undo history. A few hundred steps is comfortably more than
any realistic editing session needs. Only the newest entry holds the whole
buffer; the ones below it hold the rows that differ from the entry above
(``EditorSnapshot.compress``)."""


comptime _UNDO_STACK_BYTE_BUDGET = 64 * 1024 * 1024
"""Second cap on undo history, in bytes of buffered text.

The entry count alone doesn't bound memory. Entries are deltas (the rows
an edit changed), so ordinary editing costs little whatever the file's
size — but an edit that rewrites every row (Replace All, a reformat, a
reload) leaves an entry the size of the buffer, and a run of those would
cost ``entries x file size``.

That is per editor. Across all of a window's editors the history shares
one further budget (``Desktop.undo_budget_bytes``), or twenty open files
could each hold this much.

Before entries were deltas each one was a whole-buffer copy: 500 edits in
a 1 MB file retained ~500 MB per editor, times every open window."""


comptime _UNDO_STACK_MIN_ENTRIES = 8
"""Floor on the byte-budget trim: undo stays useful on a file so large
that even a handful of snapshots blows the budget. Worst case is
``8 x file size`` rather than the budget, which is the deliberate trade
— an editor whose Ctrl+Z does nothing is worse than one holding a few
snapshots of a 20 MB file."""


comptime _TOKENIZE_SLICE_MS = 10
"""How long ``flush_highlights`` goes on tokenizing past the rows on screen
before it leaves the rest for the next frame."""


comptime _BIG_BUFFER_LINE_BYTES = 5000
"""A single logical line longer than this (bytes) marks the buffer "big",
disabling soft/smart wrap and syntax tokenizing for the whole buffer. Both
reflow/scan every line; one minified 30 KB line (JS/CSS) makes that work
dominate — the TextMate/onig tokenizer took ~28 s on such a line. Real source
lines almost never exceed this — a line this long means generated/minified."""


comptime _BIG_BUFFER_TOTAL_BYTES = 2_000_000
"""Total buffer size (bytes) past which wrap + syntax highlighting are
disabled. Even with short lines, building the per-line visual-row table or
tokenizing a multi-megabyte buffer is too slow to redo on width/mode change."""


comptime _TYPING_DEBOUNCE_MS = 800
"""How long a typing run can pause before the next keystroke starts a new
undo step. 800 ms feels right in practice — fast enough that "type sentence,
think for a moment, type next sentence" produces two undo steps, slow enough
that a single sentence rarely splits."""

comptime _RUN_INSERT = 0
comptime _RUN_BACKSPACE = 1
comptime _RUN_DELETE = 2


comptime _ALT_TAP_HOLD_MS = 600
"""Maximum gap between an Alt-tap (press+release with no other input)
and the next Alt-press for that second press to count as the "hold"
half of a tap-then-hold gesture and enter column-draw mode."""


comptime _BRACKET_SCAN_ROWS = 5000
"""How far (rows) bracket matching looks for the partner before giving
up — it runs every frame the caret sits on a bracket."""


comptime _COMPLETION_POPUP_ROWS = 8
"""How many completion entries fit in the popup before scrolling."""

comptime _COMPLETION_POPUP_WIDTH_MIN = 18
"""Minimum popup width; the actual width grows to fit the longest
visible label."""

comptime _COMPLETION_POPUP_WIDTH_MAX = 60
"""Maximum popup width; longer labels get truncated with an ellipsis."""


comptime _COMPLETION_DEBOUNCE_MS = 120
"""How long the as-you-type auto-trigger waits for typing to settle
before forwarding a completion request to the LSP server. Without
debounce, fast typing fires one request per keystroke and the popup
visibly lags behind — each response reflects a prefix two or three
chars older than what the user just typed. 120 ms is short enough that
a deliberate pause feels instant, long enough that a steady typist
produces a single request per word fragment. Manual (Ctrl+Space)
requests bypass this — the user is explicitly waiting on results."""


comptime _HOVER_DWELL_MS = 400
"""How long the mouse must rest on the same word before a
``textDocument/hover`` request fires. Short enough to feel responsive,
long enough that a swipe across the code doesn't spam the server with
requests it'll only cancel."""


comptime _COPY_FLASH_DURATION_MS = 100
"""Lifetime of the whole-line copy flash (ms). The line overlay is
shown solidly for this long, then stops painting — a single brief
flash rather than a pulsing blink. Both frontends repaint ≤50 ms, so
this still guarantees a couple of painted frames; kept short so it
reads as a quick blip, not a lingering highlight."""


comptime _HOVER_POPUP_WIDTH_MAX = 70
"""Maximum width of the LSP hover popup (cells). Longer lines wrap to
the next line; the popup grows vertically up to the view height."""


comptime _LSP_DIDCHANGE_DEBOUNCE_MS = 150
"""How long the per-frame didChange sync waits for typing to settle
before flushing the buffer to the LSP server. Without this every
keystroke ships a full-document didChange — slow servers (pyright,
ty/iommi-lsp on a Django settings module) re-type-check the whole
file on every keystroke and the squiggly underline visibly lags
behind the cursor, snapping forward through stale states as old
``publishDiagnostics`` arrive. 150 ms keeps the server quiet through
a typing burst and lets it run once on the settled text. User-driven
requests (completion / definition / symbols) pre-flight their own
``_send_open_or_change``, so this debounce only gates the background
diagnostics sync — there's no added latency on the request paths."""


# --- External-change status codes ------------------------------------------
#
# Returned by ``Editor.check_for_external_change`` so callers (Window /
# Desktop) can react: clean reloads and clean merges are silent;
# conflicts trigger a diff window.

enum ExtChange(ImplicitlyCopyable, Equatable, Writable):
    """What ``Editor.check_for_external_change`` did (the ``EXT_CHANGE_*``
    aliases below say more)."""

    case none
    case reloaded
    case merged
    case conflict
    case unreadable


comptime EXT_CHANGE_NONE = ExtChange.none
"""No on-disk change detected (or the file vanished)."""

comptime EXT_CHANGE_RELOADED = ExtChange.reloaded
"""Buffer was clean; reloaded the new on-disk content verbatim."""

comptime EXT_CHANGE_MERGED = ExtChange.merged
"""Buffer was dirty; 3-way merge against the previous baseline applied
cleanly (no conflict regions)."""

comptime EXT_CHANGE_CONFLICT = ExtChange.conflict
"""Buffer was dirty; merge produced conflicts. The buffer is left
untouched; the structured merge regions are stashed in
``pending_merge_regions`` (``merge_pending`` set). The caller resolves
them interactively via ``consume_merge_regions`` + a ``MergeView``."""

comptime EXT_CHANGE_UNREADABLE = ExtChange.unreadable
"""The file changed but can't be read. Nothing changes, and the stat isn't
adopted, so the next check tries again."""


@fieldwise_init
struct Caret(ImplicitlyCopyable, Movable):
    """One caret + its anchor + remembered cell column.

    The editor's primary caret is ``Editor.selections[0]``, and any
    operation can be expressed as "set the primary to this caret, run
    the existing single-caret code, capture the result". Additional
    carets follow the primary in ``Editor.selections``; a list of one is
    the common case and reduces to the original single-caret model with
    no per-keystroke overhead.
    """
    var row: Int
    var col: Int
    var desired_col: Int
    var anchor_row: Int
    var anchor_col: Int

    def span(self) -> Tuple[Int, Int, Int, Int]:
        """The selection as ``(start_row, start_col, end_row, end_col)``
        in document order (a single point for an empty caret)."""
        return ordered_span(self.anchor_row, self.anchor_col, self.row, self.col)


def _row_is_expanded(
    buf_row: Int, carets: List[Caret], bracket_rows: List[Int],
) -> Bool:
    """True when ``buf_row`` must render its real text rather than the
    concealed form: it holds a caret, falls inside a caret's selection, or is
    one half of the highlighted bracket pair. Keyword-arg compression skips
    these rows so the line you're editing always shows what's actually there
    and cursor / selection / click math never touches a compressed row."""
    for caret in carets:
        if caret.row == buf_row:
            return True
        if not (caret.row == caret.anchor_row and caret.col == caret.anchor_col):
            var lo = caret.row if caret.row < caret.anchor_row else caret.anchor_row
            var hi = caret.row if caret.row > caret.anchor_row else caret.anchor_row
            if buf_row >= lo and buf_row <= hi:
                return True
    for bracket_row in bracket_rows:
        if bracket_row == buf_row:
            return True
    return False


@fieldwise_init
struct GutterMenuRequest(ImplicitlyCopyable, Movable):
    """A request to open something for a gutter row: the gutter menu
    (``handle_mouse``, on a right-click in the gutter) or the breakpoint
    dialog (the host, from the menu's Edit Breakpoint row). ``row`` is
    the buffer row; ``anchor_x``/``anchor_y`` are the clicked screen
    cell so it can open under the cursor."""
    var row: Int
    var anchor_x: Int
    var anchor_y: Int


@fieldwise_init
struct TestRunRequest(ImplicitlyCopyable, Movable):
    """Set by ``handle_mouse`` when the user clicks the gutter run-icon
    next to a detected test. ``row`` is the buffer row clicked; ``node_id``
    is the pytest node id to run (e.g. ``/abs/test_x.py::Class::method``);
    ``anchor_x``/``anchor_y`` are the clicked screen cell so the host can
    open the Run/Debug popup under the cursor."""
    var row: Int
    var node_id: String
    var anchor_x: Int
    var anchor_y: Int


@fieldwise_init
struct BlameInfoRequest(ImplicitlyCopyable, Movable):
    """Set by ``handle_mouse`` when the user clicks the blame gutter over a
    row that has attribution. ``blame`` is that row's record, carried whole
    so the host doesn't re-index ``blame_lines``; ``anchor_x``/``anchor_y``
    are the clicked screen cell so the detail popup opens under the
    cursor."""
    var row: Int
    var blame: BlameLine
    var anchor_x: Int
    var anchor_y: Int


def _lit_at(text: String, off: Int, lit: StaticString) -> Bool:
    """True if ``text``'s bytes at ``off`` equal ``lit`` exactly (bounds-safe).
    A literal, not a ``String``: the pytest scan asks three times a line
    of every line on every edit, and each was an allocation."""
    var s_bytes = text.as_bytes()
    var literal_bytes = lit.as_bytes()
    if off < 0 or off + len(literal_bytes) > len(s_bytes):
        return False
    for offset in range(len(literal_bytes)):
        if s_bytes[off + offset] != literal_bytes[offset]:
            return False
    return True


def _glob_match(name: String, pattern: String) -> Bool:
    """fnmatch-style wildcard match for ``*`` and ``?`` (case-sensitive),
    matching how pytest applies its ``python_files`` patterns. Iterative
    backtracking so ``*__tests.py`` etc. work without recursion."""
    var name_bytes = name.as_bytes()
    var pattern_bytes = pattern.as_bytes()
    var length = len(name_bytes)
    var m = len(pattern_bytes)
    var offset = 0
    var byte_offset = 0
    var star_j = -1
    var star_i = 0
    while offset < length:
        if byte_offset < m and (name_bytes[offset] == pattern_bytes[byte_offset] or Int(pattern_bytes[byte_offset]) == 0x3F):  # exact or '?'
            offset += 1
            byte_offset += 1
        elif byte_offset < m and Int(pattern_bytes[byte_offset]) == 0x2A:  # '*'
            star_j = byte_offset
            star_i = offset
            byte_offset += 1
        elif star_j >= 0:  # backtrack: let the last '*' swallow one more byte
            byte_offset = star_j + 1
            star_i += 1
            offset = star_i
        else:
            return False
    while byte_offset < m and Int(pattern_bytes[byte_offset]) == 0x2A:
        byte_offset += 1
    return byte_offset == m


def _file_is_test(path: String, globs: List[String]) -> Bool:
    """True if ``path``'s basename matches one of pytest's ``python_files``
    patterns (``globs``). Empty ``globs`` falls back to pytest's built-in
    defaults (``test_*.py`` / ``*_test.py``) so detection still works before
    a project's config is known. Files pytest wouldn't collect get no
    run-icons, so a mismatched icon never appears."""
    var bytes = path.as_bytes()
    var length = len(bytes)
    if length == 0:
        return False
    var base_start = 0
    for offset in range(length):
        if Int(bytes[offset]) == 0x2F:  # '/'
            base_start = offset + 1
    var base = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(base_start), length=length - base_start)))
    if len(globs) == 0:
        return _glob_match(base, String("test_*.py")) \
            or _glob_match(base, String("*_test.py"))
    for ref glob in globs:
        if _glob_match(base, glob):
            return True
    return False


def _test_ident_at(text: String, off_in: Int) -> String:
    """Read the Python identifier at/after ``off_in`` (skipping leading
    spaces). Empty string if there's no identifier there."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var off = off_in
    while off < length and Int(bytes[off]) == 0x20:
        off += 1
    var start = off
    while off < length:
        if not is_ascii_ident_byte(bytes[off]):
            break
        off += 1
    if off <= start:
        return String("")
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(start), length=off - start)))


struct EditorSnapshot(Copyable, Movable):
    """One reversible step. Captures everything ``undo`` needs to restore:
    the buffer contents and the full caret list. Scroll position is
    excluded on purpose — undoing shouldn't yank the viewport around if
    the user has scrolled since the edit. ``selections`` mirrors the
    Editor's field of the same name (non-empty, primary at index 0).

    On a history stack only the top entry holds the whole buffer. Each
    entry below is a *delta* against the one above it — the rows between
    their common prefix and suffix — so a stack costs the rows the edits
    touched rather than ``entries x file size``. ``_history_push`` /
    ``_history_pop`` keep that shape: pushing compresses the old top
    against the new one, popping rebuilds the new top from the entry
    taken off. A delta is never read against anything but the entry it
    was compressed against, so what the buffer did in between (a typing
    run, an edit that pushed nothing) can't corrupt it."""
    var lines: List[String]
    """The whole buffer, or with ``is_delta`` its rows
    ``[prefix, len - suffix)``."""
    var selections: List[Caret]
    var marks: List[Bool]
    """The buffer's bookmarks (``TextBuffer.marks``), for the rows
    ``TextBuffer.replace_lines`` can't carry across the restore."""
    var byte_size: Int
    """Bytes of text this snapshot holds, stamped whenever ``lines`` is.

    Cached rather than recomputed because the byte-budget trim runs on
    every push: measuring the stack by walking each entry's lines would
    be O(total bytes) per keystroke, while summing a stored int per entry
    is O(entries) — a few hundred integer adds."""
    var is_delta: Bool
    var prefix: Int
    """With ``is_delta``: how many leading rows are the base's."""
    var suffix: Int
    """With ``is_delta``: how many trailing rows are the base's."""

    def __init__(
        out self,
        var lines: List[String],
        var selections: List[Caret],
        var marks: List[Bool],
    ):
        self.lines = lines^
        self.selections = selections^
        self.marks = marks^
        self.byte_size = 0
        self.is_delta = False
        self.prefix = 0
        self.suffix = 0
        self._stamp_size()

    def _stamp_size(mut self):
        var total = 0
        for ref line in self.lines:
            total += len(line.as_bytes()) + 1
        self.byte_size = total

    def compress(mut self, base: List[String]):
        """Keep only the rows that differ from ``base`` (the entry pushed
        on top of this one)."""
        if self.is_delta:
            return
        var length = len(self.lines)
        var m = len(base)
        var p = 0
        while p < length and p < m and same_text(self.lines[p], base[p]):
            p += 1
        var suffix_length = 0
        while suffix_length < length - p and suffix_length < m - p \
                and same_text(self.lines[length - 1 - suffix_length], base[m - 1 - suffix_length]):
            suffix_length += 1
        var middle = List[String](capacity=length - p - suffix_length)
        for line_index in range(p, length - suffix_length):
            middle.append(self.lines[line_index])
        self.lines = middle^
        self.prefix = p
        self.suffix = suffix_length
        self.is_delta = True
        self._stamp_size()

    def materialize(mut self, base: List[String]):
        """Undo ``compress``: ``base`` must be the lines it was compressed
        against."""
        if not self.is_delta:
            return
        var m = len(base)
        var full = List[String](
            capacity=self.prefix + len(self.lines) + self.suffix,
        )
        for base_item_index in range(self.prefix):
            full.append(base[base_item_index])
        for ref line in self.lines:
            full.append(line)
        for base_item_index in range(m - self.suffix, m):
            full.append(base[base_item_index])
        self.lines = full^
        self.prefix = 0
        self.suffix = 0
        self.is_delta = False
        self._stamp_size()


def _history_push(mut stack: List[EditorSnapshot], var snap: EditorSnapshot):
    """Put the whole-buffer ``snap`` on ``stack``, compressing the entry
    it covers against it."""
    if len(stack) > 0:
        stack[len(stack) - 1].compress(snap.lines)
    stack.append(snap^)


def _history_pop(mut stack: List[EditorSnapshot]) -> EditorSnapshot:
    """Take the top (whole-buffer) entry off the non-empty ``stack``,
    rebuilding the one below it into the new whole-buffer top."""
    var snap = stack.pop()
    if len(stack) > 0:
        stack[len(stack) - 1].materialize(snap.lines)
    return snap^


# --- Editor widget ----------------------------------------------------------


struct Editor(Copyable, Movable):
    """Pure-Mojo text editor widget.

    Cursor model: a *primary* cursor, ``selections[0]`` at ``(row, col)``, plus its
    anchor ``(anchor_row, anchor_col)``, at the same coordinates when there is no selection. Any movement
    can be performed *with* or *without* the Shift modifier; with Shift we keep
    the anchor fixed (extending the selection), without Shift we collapse the
    anchor to the new cursor position. Word movement (Ctrl) and selection
    (Shift) are independent dimensions that compose cleanly.

    Multiple cursors live in ``selections`` (the primary first). Most edit / movement ops
    iterate every caret (primary + extras) and run the single-caret code
    once per caret — so the empty-extras path is identical to the
    pre-multi-cursor code. Bindings: Alt+click adds a caret, Ctrl+Alt+
    Up/Down stamps a caret one row above the topmost / below the
    bottommost existing caret, plain click drops back to a single caret.
    Edits that don't generalize cleanly across rows (Enter, cut,
    comment toggle, replace-all, …) collapse the extras first. Paste
    does not — it broadcasts to every caret (``_multi_paste``).
    """
    var buffer: TextBuffer
    # Unified selection storage. Always non-empty; ``selections[0]`` is
    # the primary caret (the one external callers think of as "the
    # cursor"). A single-cursor session is just ``len(selections) ==
    # 1`` — the multi-cursor case is the same shape with more entries.
    # Order is canonical: ``_install_carets`` sorts ascending by
    # ``(row, col)`` and dedupes / merges overlapping selections, so
    # ``selections[i]`` for ``i > 0`` is always strictly below or to
    # the right of the primary.
    #
    # Each ``Caret`` carries the cursor row+col, the anchor row+col
    # (== cursor when there's no selection), and the remembered
    # ``desired_col`` (visual column the user wants when moving
    # vertically — survives short lines, resets on horizontal motion).
    var selections: List[Caret]
    var scroll_y: Int
    var scroll_x: Int
    # Native macOS smooth-scroll anchor (the terminal frontend leaves both 0
    # and scrolls in whole buffer lines as before). The visible top of the
    # viewport is ``scroll_sub`` *visual* rows below ``scroll_y``'s first
    # wrapped segment, shifted up a further ``scroll_frac`` of a row. So the
    # continuous vertical position, in visual rows, is
    # ``(visual row of scroll_y) + scroll_sub + scroll_frac``. The core never
    # renders the sub-row offset — the Swift host applies ``scroll_sub +
    # scroll_frac`` as a pixel translate of an overdraw render (see
    # ``native_api.tk_editor_smooth_*`` / ``tk_editor_scroll_regions``). Small
    # <0 / >range ``scroll_frac`` occurs transiently during rubber-band.
    # ``scroll_sub`` is 0 when not wrapping. Both reset to 0 by
    # ``_scroll_to_cursor`` / ``reveal_cursor`` / the notch wheel so keyboard
    # nav, search jumps, and mouse-wheel notches snap to a whole visual row.
    var scroll_sub: Int
    var scroll_frac: Float64
    # The running sum of per-buffer-line *visual* row counts (under the
    # active wrap mode + width), so the smooth-scroll machinery can map a
    # global visual-row coordinate to a (buffer line, sub-row) anchor in
    # O(log n) without re-wrapping the whole document every event.
    # Rebuilt lazily by ``_ensure_vis_metrics`` when the width / wrap mode
    # changes or ``_visual_dirty`` is set by an edit. ``_visual_prefix[i]`` is the
    # number of visual rows in buffer lines ``[0, i)``; ``_visual_prefix[-1]`` is
    # the document total (a line's own count is the difference of two).
    # Empty / unused when not wrapping (visual row == buffer line there, so
    # no table is needed). 32-bit and sized once: it is a row per buffer
    # line for as long as a wrapped file is open.
    var _visual_prefix: List[Int32]
    var _visual_width: Int
    var _visual_mode: Int
    var _visual_dirty: Bool
    # ``max_scroll_y`` under wrap, cached by ``clamp_scroll`` (every frame,
    # for every editor) against what it depends on, so the scroll bar's
    # call in the same frame and the frames after it don't re-wrap the
    # buffer's last screenful again. ``_max_scroll_y_cache < 0``: nothing cached.
    var _max_scroll_y_cache: Int
    var _max_scroll_y_key: _WrapKey
    # ``longest_line_width``, -1 until measured or after an edit: it
    # measures every line, and the scroll bar wants it every frame.
    var _longest_w: Int
    # When True, the main ``paint`` skips the editor-body overlay popups
    # (minimap tooltip / LSP hover / completion). Set by the host's
    # smooth-scroll overdraw render (``paint_editor_region``) so a popup
    # anchored to a screen position isn't drawn into — and translated by —
    # the offset composite. Off in every normal paint.
    var _suppress_overlays: Bool
    # When True, ``paint_minimap_tooltip`` / ``paint_hover_popup`` skip the
    # cell-darkening drop shadow — the host draws it as a real translucent layer
    # over the live text instead. Mirrors ``Desktop.host_owns_shadows`` (the
    # Desktop pushes it onto every editor each frame). See that field for why
    # the native smooth-scroll path needs it. Off for the terminal frontend.
    var host_owns_shadows: Bool
    # File-backing (empty file_path means buffer is not file-backed):
    var file_path: String
    # The file's stat when the buffer last matched it (loaded or saved).
    var disk_stat: FileInfo
    var dirty: Bool
    # Last on-disk byte-content we observed for this file, used as the
    # merge base when ``check_for_external_change`` detects a stat
    # change while ``dirty`` is True. Updated on initial load
    # (``from_file``), every successful ``save`` / ``save_as``, and the
    # clean-reload branch of ``check_for_external_change``. Empty when
    # the buffer has no backing file.
    var disk_baseline: String
    # Resolved editorconfig settings (default-constructed when no
    # ``.editorconfig`` is found; in that case the editor falls back to
    # its pre-editorconfig behavior — 4-space tabs, ``\n`` line endings,
    # no trim/final-newline enforcement).
    var editorconfig: EditorConfig
    # Global Settings ▸ Editor fallbacks for the two on-save transforms,
    # pushed in by ``Desktop._apply_view_config``. They use the same
    # ``-1`` unset / ``0`` false / ``1`` true tri-state as the matching
    # ``EditorConfig`` fields. ``_disk_text`` only consults them when the
    # file's editorconfig leaves the property unset, so an explicit
    # ``.editorconfig`` still wins. Default ``-1`` keeps a bare Editor
    # (tests, direct construction) on its pre-config behavior.
    var default_trim_trailing_whitespace: Int
    var default_insert_final_newline: Int
    # Syntax highlighting overlay. ``_highlights_dirty`` makes the next
    # ``flush_highlights`` (driven by paint) re-tokenize;
    # ``_highlight_dirty_row`` says where to start re-tokenizing — every
    # row below it potentially has stale state (block comment
    # opened, scope changed, etc.). 0 means "the whole buffer"
    # (the conservative default for operations that may have
    # touched any row, e.g. undo / redo / file load).
    var highlights: HighlightList
    var _highlights_dirty: Bool
    var _highlight_dirty_row: Int
    # Companion to ``_highlight_dirty_row``: how many rows at the *bottom* no
    # edit has touched since the last flush, so the last edited row is
    # ``line_count - 1 - _highlight_clean_tail`` whatever the edits in between
    # did to the line count (``_NO_EDIT`` for none). An in-place
    # multi-row edit (toggle-comment, indent/dedent, multi-caret
    # typing) changes several rows' text, and without this the tokenizer
    # would early-exit at the first edited row whose post-stack rejoined
    # the cached trajectory and splice stale highlights for the edited
    # rows below it. Carried as ``min_row`` into the tokenizer to
    # suppress early-exit until every edited row has been re-tokenized.
    # Edits that add or remove rows report theirs through
    # ``TextBuffer.take_edit_span``; ``flush_highlights`` takes the
    # smaller of the two.
    var _highlight_clean_tail: Int
    var _highlight_order: List[Int]
    """Indices into ``highlights`` grouped by row (stable within a row):
    row ``r``'s are ``_highlight_order[_highlight_row_start[r] : _highlight_row_start[r + 1]]``.
    Built by ``flush_highlights`` — the overlay passes can leave
    ``highlights`` out of row order — so paint and the bracket match look
    at one row's spans instead of scanning the whole file's. Empty when
    ``highlights`` is already in row order, as a tokenizer's output is:
    position ``k`` is then index ``k`` (``_highlight_at``), and the file's
    highlights aren't shadowed by 8 bytes apiece."""
    var _highlight_row_start: List[Int32]
    var _highlight_indexed_count: Int
    """``len(highlights)`` when the index was built, ``-1`` for none. An
    index that doesn't match (highlights set some other way, or an edit
    changed the row count since) isn't used: see ``_highlight_rows``."""
    # Spell-check overlay. ``spell_highlights`` holds underline-only
    # ``Highlight`` entries painted *after* the syntax pass so a
    # misspelled word inside a comment stays cyan but gets a squiggle.
    # Kept in row order (paint binary-searches it for the first visible
    # row). ``spell_lines[i]`` is True iff buffer row ``i`` contains at least
    # one misspelling — the right-side minimap projects this list so
    # the user can scan the file at a glance.
    var spell_highlights: List[Highlight]
    var spell_lines: List[Bool]
    # Per-line spell results from the last refresh, keyed by the line's
    # text, so an edit re-checks only the lines it changed (see
    # ``_refresh_spell``). ``_spell_version`` is the ``Speller.word_version()``
    # they were computed against; a dictionary change drops them.
    var _spell_text: List[String]
    # The misspelled byte ranges of every row in one flat list of
    # ``start, end`` pairs; row ``r``'s are ``_spell_run_cols`` from index
    # ``_spell_run_start[r]`` up to ``_spell_run_start[r + 1]``. A list per
    # row was 24 bytes a line for lists that are nearly all empty.
    var _spell_run_start: List[Int32]
    var _spell_run_cols: List[Int32]
    var _spell_directive: List[Bool]
    var _spell_version: Int
    # LSP diagnostics overlay. ``diagnostics`` is the most recent set
    # routed in by ``Desktop.lsp_tick`` from
    # ``LspManager.take_diagnostics_for(file_path)``; the editor itself
    # never speaks LSP. Painted on top of syntax + spell as a third
    # underline pass — color keyed on severity (red curly = error,
    # yellow curly = warning, blue = info, dim gray = hint).
    # ``diagnostic_lines[i]`` is the highest severity present on
    # buffer row ``i`` (1=Error wins, 2=Warning, 3=Info, 4=Hint, 0=clean)
    # so the right-side minimap can color-code the marker.
    var diagnostics: List[Diagnostic]
    var diagnostic_lines: List[Int]
    # LSP ``textDocument/documentHighlight`` occurrences of the symbol
    # under the cursor, set by the host via ``set_document_highlights``.
    # Each entry is a range carrier (``TextEditEntry`` reused —
    # start/end line/char; ``new_text`` unused). Painted as a recolor
    # overlay next to the selection-match highlights. Gated by the host
    # behind the ``lsp_document_highlight`` setting before it ever calls
    # the setter, so the editor just paints whatever it's given.
    var occurrence_ranges: List[TextEditEntry]
    # End-of-line virtual annotations (simplified renders of LSP inlay
    # hints and code lens — see docs). Each is a (row, text) carrier
    # reusing ``TextEditEntry`` (``start_line`` = buffer row, ``new_text``
    # = the dim label). Painted after the line text at the end of the
    # row's last visual segment; they never affect buffer columns / cursor
    # math. The host sets them gated behind ``lsp_inlay_hints`` /
    # ``lsp_code_lens``.
    var inlay_notes: List[TextEditEntry]
    var codelens_notes: List[TextEditEntry]
    # LSP inline values (debug only): (row, text) carriers shown at the end
    # of the line, like inlay/code-lens. Set by the host when the debugger
    # is stopped; cleared on continue / session end.
    var inline_value_notes: List[TextEditEntry]
    # LSP ``selectionRange`` hierarchy at the cursor, innermost→outermost
    # (range carriers). When present, smart-select grow walks these
    # semantic ranges in preference to the syntactic heuristic; falls back
    # when empty/stale. Set by the host on cursor idle.
    var lsp_select_ranges: List[TextEditEntry]
    # LSP ``documentColor`` swatches: per-color ``Highlight``s whose ``attr``
    # carries the literal's actual color as a truecolor background, painted
    # over the color literal. Gated by the host behind ``lsp_document_colors``.
    var color_highlights: List[Highlight]
    # LSP ``foldingRange`` regions (start_line..end_line range carriers):
    # what ``toggle_fold_at`` can collapse (``folded_starts``, below). Set by
    # the host gated behind the server's foldingRangeProvider.
    var fold_regions: List[TextEditEntry]
    # Start lines of the fold regions the user has collapsed. A buffer row R
    # is hidden iff some collapsed region (start in here) has start < R <=
    # end — the start line stays visible (it shows the ⋯ marker). Render
    # skips hidden rows, vertical movement steps over them, and ``move_to``
    # snaps off them, so the cursor can never land on a hidden row.
    var folded_starts: List[Int]
    # LSP ``documentLink`` ranges: range carriers whose ``new_text`` is the
    # target uri. Painted underlined; Cmd+click on one opens the target
    # (the host checks ``document_link_at`` before firing definition).
    # Gated by the host behind ``lsp_document_links``.
    var document_links: List[TextEditEntry]
    # ``pending_spell_action`` is set when the user hits Alt+Enter on
    # a misspelled word — the host polls
    # ``consume_spell_action_request`` and forwards to whichever popup
    # menu it wants to surface (currently the "Add to user/project
    # dictionary" menu in ``Desktop``). Lives next to
    # ``pending_definition`` so multi-pending state is uniformly
    # consumed by the host on every paint.
    var pending_spell_action: Optional[SpellActionRequest]
    # ``pending_definition`` is set when the user Cmd+left-clicks an
    # identifier (delivered as Left+Alt by iTerm2) — the host polls
    # ``consume_definition_request`` and forwards to whichever LSP client
    # is active.
    var pending_definition: Optional[DefinitionRequest]
    # ``pending_context_menu`` is set when the user right-clicks plain
    # identifier text — the host polls ``consume_context_menu_request`` and
    # opens a symbol-actions popup (Rename / Go to Definition / Find
    # References) anchored at the click.
    var pending_context_menu: Optional[EditorContextMenuRequest]
    # Debugger gutter state. ``debug_gutter_width`` is 0 when no debug session
    # is associated with this file; when > 0 the leftmost columns are
    # reserved for breakpoint dots / current-execution arrow. The Desktop
    # repopulates ``breakpoint_lines`` and ``exec_line`` each frame from
    # the active ``DapManager`` — the editor itself owns no DAP state.
    var debug_gutter_width: Int
    var breakpoint_lines: List[Int]
    # Parallel to ``breakpoint_lines``. Drives gutter color:
    # disabled → gray, conditional → yellow, otherwise red. Both lists
    # populated together by Desktop's ``dap_tick`` so the entries
    # always line up; a length mismatch is treated as "render plain
    # red dots" by the paint code below.
    var breakpoint_enabled: List[Bool]
    var breakpoint_conditional: List[Bool]
    var exec_line: Int
    # Set by ``handle_mouse`` when the user left-clicks anywhere in the
    # gutter (debugger / line-number / change / blame strip). The host
    # polls ``consume_breakpoint_toggle`` and forwards the row to its
    # ``DapManager.toggle_breakpoint``; the editor itself owns no DAP
    # state, so the toggle has to round-trip through Desktop.
    var pending_breakpoint_toggle: Optional[Int]
    # The gutter menu's Edit Breakpoint row sets this — the
    # host opens the breakpoint-context dialog. ``anchor_*`` is the
    # clicked cell so the dialog opens near the click; ``row`` is the
    # buffer row the BP sits on.
    var pending_breakpoint_dialog: Optional[GutterMenuRequest]
    # Right-click anywhere in the gutter sets this — the host opens the
    # gutter menu (Toggle Blame / Copy Location / Toggle Bookmark /
    # Toggle Breakpoint) for ``row``, anchored at the clicked cell.
    var pending_gutter_menu: Optional[GutterMenuRequest]
    # Set by ``handle_mouse`` when the user left-clicks the per-line
    # change-bar in the git-changes gutter. The host polls
    # ``consume_git_revert_request``, opens its revert popup anchored at
    # the click, and on confirmation calls ``apply_revert_block`` with a
    # block computed from the cached HEAD baseline.
    var pending_git_revert: Optional[GitRevertRequest]
    # Set by ``handle_mouse`` when the user left-clicks the blame gutter
    # over a row that has attribution. The host polls
    # ``consume_blame_info_request``, fetches the full commit message, and
    # opens the read-only commit-detail popup anchored at the click.
    var pending_blame_info: Optional[BlameInfoRequest]
    # Set by ``handle_mouse`` when the user right-clicks a diagnostic
    # squiggle in the text area. The host polls
    # ``consume_diagnostic_menu_request`` and opens the diagnostic
    # context menu anchored at the click; the menu's only action
    # copies the captured message to the system clipboard so the user
    # can paste it into a search engine, chat, or bug tracker.
    var pending_diagnostic_menu: Optional[DiagnosticMenuRequest]
    # Detected pytest tests for the gutter run-icon. ``test_rows`` are the
    # buffer rows that get a ▶; ``test_nodes`` is the parallel pytest node
    # id per row. Recomputed lazily from ``_tests_dirty`` (set by edits)
    # in ``flush_highlights`` — only for files pytest would collect
    # (``test_*.py`` / ``*_test.py``); empty otherwise. ``pending_test_run``
    # is set by ``handle_mouse`` on a run-icon click and drained by the
    # host (``consume_test_run_request``) to open the Run/Debug popup.
    var test_rows: List[Int]
    var test_nodes: List[String]
    var _tests_dirty: Bool
    var change_count: Int
    """Bumped by every buffer edit (they all pass ``_buffer_changed``): a
    cheap "did the text change" for whoever watches it, without comparing
    the text."""
    var _lsp_text: String
    """``lsp_text``'s cached snapshot, valid while ``change_count`` still
    equals ``_lsp_text_change_count`` (-1: none yet)."""
    var _lsp_text_change_count: Int
    var pending_test_run: Optional[TestRunRequest]
    # pytest ``python_files`` globs for this buffer's project (e.g.
    # ``test_*.py``, ``*__tests.py``, ``helpers.py``). Pushed by the host
    # from the project's setup.cfg / pyproject.toml / pytest.ini / tox.ini.
    # Empty ⇒ pytest's built-in defaults. ``set_test_file_globs`` re-runs
    # detection when these change (e.g. once the project config loads).
    var test_file_globs: List[String]
    # Set by ``check_for_external_change`` when a 3-way merge against a
    # changed-on-disk file produces conflicts. Rather than mutate the
    # buffer with marker lines, we stash the structured merge regions
    # and let the host open the interactive ``MergeView`` modal.
    # ``merge_pending`` gates the host's poll; ``pending_merge_regions``
    # carries the stable/conflict runs. The buffer and ``disk_baseline``
    # are left untouched (the user's local edits stay put) until the
    # user resolves the merge; only ``disk_stat`` is
    # advanced so the next tick doesn't re-fire on the same write.
    # ``consume_merge_regions`` returns the regions and clears the flag.
    var merge_pending: Bool
    var pending_merge_regions: List[MergeRegion]
    # True from the moment a conflicting on-disk change is detected until
    # it's merged into the buffer (resolved in the ``MergeView``, or a
    # later re-merge comes out clean). While set, the file on disk holds
    # changes the buffer doesn't, so ``save`` must not write it: it
    # re-runs the merge instead and refuses on a conflict. Unlike
    # ``merge_pending`` this survives the host consuming the regions —
    # an open or cancelled merge view leaves it set, which is what keeps
    # autosave from writing the local text over the other change.
    var disk_conflict: Bool
    # The on-disk content the pending conflict was computed against.
    # Becomes the merge base once the user's resolution is written, so a
    # write that lands while the merge view is open is merged against
    # what the user actually saw rather than the pre-conflict baseline.
    var _conflict_disk_text: String
    # View options. ``line_numbers`` paints a right-aligned line-number
    # gutter to the right of the debugger gutter; its width is derived
    # from ``buffer.line_count()`` at paint time. ``wrap_mode`` is one of
    # ``WRAP_NONE`` (horizontal scroll), ``WRAP_SOFT`` (word-aware soft
    # wrap), or ``WRAP_SMART`` (break long bracketed calls one item per
    # line); any wrapping mode forces ``scroll_x = 0`` and breaks long
    # lines across multiple screen rows. Set from Settings ▸ Editor via
    # ``Desktop._apply_view_config``.
    var line_numbers: Bool
    # Sticky scroll: pin the enclosing-scope header lines to the top of
    # the editor, like VS Code's sticky scroll. The chain is the lines
    # above the viewport top whose leading indentation decreases step by
    # step — a pure indentation heuristic with no language parsing, so it
    # works for every language. Painted as an overlay in ``paint`` after
    # the text / caret passes; the rows come from ``_sticky_rows``.
    var sticky_scroll: Bool
    var wrap_mode: Int
    # True when the buffer is too big for per-line reflow/tokenize work (a
    # very long line — minified JS/CSS — or a very large total size).
    # Computed cheaply on every full buffer load (``_recompute_big_buffer``).
    # Gates two expensive passes: the host forces ``WRAP_NONE`` so
    # paint/scroll skip wrapping, and ``flush_highlights`` skips syntax
    # tokenizing (a 30 KB minified line through the TextMate/onig grammar
    # took ~28 s). The file still opens and scrolls — just uncolored.
    var _big_buffer: Bool
    # Smart-wrap (``WRAP_SMART``) extra break trigger: a bracketed call with
    # *more than* this many top-level commas is broken one-item-per-line even
    # when it fits the window width. ``-1`` disables it (window width is the
    # only trigger). Set from Settings ▸ Editor via ``_apply_view_config``;
    # ignored by ``WRAP_NONE`` / ``WRAP_SOFT``.
    var smart_wrap_comma_threshold: Int
    # Vertical-movement streak flag for soft-wrap visual up/down. While
    # ``True`` the primary caret's ``desired_col`` holds a *screen* column
    # (hanging-indent included) carried across visual rows, so repeated
    # up/down keeps the cursor under the same screen x even across short
    # wrapped rows. Reset to ``False`` by any horizontal/positional move
    # (``move_to(set_desired_col=True)``) and by paging; the next vertical move
    # then re-derives the screen column from the caret's actual position.
    # Only consulted by the wrapped (``WRAP_SOFT``/``WRAP_SMART``) path;
    # ``WRAP_NONE`` keeps ``desired_col`` as a logical cell column.
    var _vertical_move_streak: Bool
    # ``compress_kwargs`` (Settings ▸ Editor) renders redundant ``name=name``
    # call arguments with the label concealed on every line that doesn't hold
    # a caret — a paint-time effect only; the buffer is never modified. The
    # caret's own line (and any line touched by a selection) always shows the
    # real text. See ``kwarg_conceal.mojo``.
    var compress_kwargs: Bool
    # Blink gate for the caret block. Driven by the Desktop every paint from
    # ``config.cursor_blink`` + a clock (see ``Desktop._apply_view_config``):
    # ``True`` paints the caret, ``False`` is the dark half of a blink cycle.
    # Always ``True`` when blinking is disabled, so the caret is steady.
    var caret_visible: Bool
    # Whole-line copy flash. When ``copy_to_clipboard`` grabs the
    # current line with no selection, ``_copy_flash_line`` is the logical
    # line index and ``_copy_flash_start_ms`` the ``monotonic_ms()`` at
    # copy time. ``paint`` overlays that whole line (across all its
    # soft/smart-wrapped visual rows) with a solid highlight for
    # ``_COPY_FLASH_DURATION_MS`` so the user sees exactly what was
    # copied. ``-1`` means no flash is pending.
    var _copy_flash_line: Int
    var _copy_flash_start_ms: Int
    # The text of the last multi-caret whole-line copy/cut (no selection,
    # several carets). A clipboard ending in ``\n`` normally distributes
    # inline across carets, like a pasted column of values; only when it
    # is exactly this text does ``_multi_paste`` give each caret its line
    # *above* it, so copy-lines → paste over the same carets round-trips.
    var _line_copy_text: String
    # ``read_only`` makes every mutating operation a no-op: typing,
    # backspace/delete, paste, cut, undo/redo, replace_all,
    # toggle_comment, toggle_case. Cursor movement, selection, copy,
    # search, and scrolling stay enabled. Used by the docs viewer so
    # the user can browse rendered HTML without accidentally typing
    # into it.
    var read_only: Bool
    # ``review_mode`` marks an editor that's being hosted by ReviewMode.
    # The desktop's per-frame git-gutter loop special-cases it: the
    # +/~ change gutter stays on (and re-diffs against the *pinned*
    # baseline) even when ``read_only`` is True — staged/commit reviews
    # are read-only but still want the changeset gutter + change-chunk
    # navigation. The baseline is pinned via ``set_git_head_text`` by the
    # review host, so the normal lazy HEAD fetch is skipped.
    var review_mode: Bool
    # Active theme palette (256 packed 0xRRGGBB), pushed by the host onto the
    # review-hosted editor each frame. Used *only* by the review paint pass to
    # dim unchanged context lines (blend fg→bg, shift bg toward a contrast
    # target) so changed lines pop — that blend needs real RGB, not the
    # palette indices the rest of paint emits. Empty on non-review editors.
    var review_palette: List[UInt32]
    # Inline-diff phantom rows. When ``diff_active`` is set (review mode), the
    # editor is a NORMAL editor of the *after* file — sticky scroll, syntax,
    # folding, line numbers, the git gutter all work as usual — but
    # ``_layout_lines`` also weaves in *removed* lines as phantom visual rows
    # that belong to no buffer line (``line_index = -1``): no line number, a red
    # background, their own (before-file) syntax, and the cursor can't land on
    # them. ``diff_phantom_buckets[a]`` lists the indices (into
    # ``diff_phantom_text`` / ``diff_phantom_highlights``) of the removed lines shown
    # *before* after-file row ``a`` (index ``line_count`` = end of file).
    var diff_active: Bool
    var diff_phantom_text: List[String]
    var diff_phantom_highlights: List[List[Highlight]]
    var diff_phantom_buckets: List[List[Int]]
    # Intra-line change emphasis (byte ranges that actually changed within a
    # modified line). ``diff_phantom_emphasis`` is parallel to ``diff_phantom_text``
    # (the removed side); ``diff_emphasis_by_row`` is indexed by after-file buffer
    # row (the added side). Empty ⇒ whole-line change, no emphasis.
    var diff_phantom_emphasis: List[List[Tuple[Int, Int]]]
    var diff_emphasis_by_row: List[List[Tuple[Int, Int]]]
    # Git blame overlay. ``blame_lines[i]`` carries the short SHA and
    # author for buffer row ``i`` when the gutter is on; the list is
    # populated by the host (Desktop's ``EDITOR_TOGGLE_BLAME`` action
    # runs ``git blame --porcelain`` and feeds the result through
    # ``set_blame``). Off by default — adds a wide left gutter that
    # would be noise for casual editing. One record per commit, not per
    # line (``BlameTable``).
    var blame_lines: BlameTable
    var blame_visible: Bool
    # Git-changes gutter. ``git_change_lines[i]`` is one of
    # ``GIT_CHANGE_NONE/ADDED/MODIFIED`` for buffer row ``i``; the host
    # populates it by diffing the in-memory buffer against the file at
    # ``HEAD``. ``git_changes_visible`` mirrors the global config flag
    # (the column only renders when *visible* AND the lines list is
    # non-empty, so non-git files silently produce no column even when
    # the toggle is on).
    var git_changes_visible: Bool
    var git_change_lines: List[Int]
    # Parallel to ``git_change_lines``: ``git_deleted_below[i]`` is True
    # when one or more lines present at HEAD were *deleted* immediately
    # after buffer row ``i`` (a pure deletion — no replacement text). Such
    # runs leave no buffer row of their own to mark, so we flag the row
    # above and paint a ``_`` underscore there (reads as "content removed
    # here"); clicking it opens the same revert popup, restoring the lines.
    var git_deleted_below: List[Bool]
    # Right-side minimap gutter. When True, the right-edge column paints
    # a whole-file projection of row markers (independent
    # of ``scroll_y``). The gutter is zero-width whenever there's nothing
    # to project — no bookmarks, git changes, spell flags or diagnostics
    # (``_right_gutter``).
    var minimap_visible: Bool
    # ``_git_head_lines`` caches the file's content at HEAD so the
    # gutter can re-diff against the in-memory buffer on every edit
    # without re-spawning git. ``_git_head_loaded`` distinguishes "not
    # fetched yet" from "fetched and confirmed absent" (untracked
    # file) — only the former triggers a fetch on the next paint.
    # ``_git_head_present`` is True when the fetch produced a real
    # baseline; ``_git_changes_dirty`` is set on every buffer edit
    # (piggy-backing on ``_buffer_changed``) so the desktop paint pass
    # re-runs the line-diff.
    var _git_head_lines: List[String]
    """The HEAD text split as the gutter's diff wants it, once: done
    on every edit it cost 7 ms per keystroke on a 150k-line file. Kept
    as lines only — ``git_head_text`` joins them for the one caller that
    wants the text, rather than every tracked editor holding the file at
    HEAD twice."""
    var _git_head_loaded: Bool
    var _git_head_present: Bool
    var _git_changes_dirty: Bool
    # Cached "any line differs from HEAD", recomputed only when
    # ``git_change_lines`` is replaced — so ``has_uncommitted_changes``
    # (called per window per frame by the tab bar + file-tree tint) doesn't
    # rescan the whole list each call.
    var _git_has_changes: Bool
    # ``_lsp_dirty`` is True when the buffer has mutated since the last
    # didChange we sent to the LSP server. Set in ``_buffer_changed``
    # (every edit path) and consumed by ``Desktop.lsp_tick`` which sends
    # a didChange and clears it. Without this the server's view of the
    # file freezes at didOpen time, so its published diagnostics
    # describe stale text — old issues stick to lines the user has
    # since edited and new issues never appear.
    var _lsp_dirty: Bool
    # Wallclock (``monotonic_ms``) at which ``_lsp_dirty`` was last
    # raised. Read by ``consume_lsp_dirty`` so the per-frame didChange
    # sync can wait ``_LSP_DIDCHANGE_DEBOUNCE_MS`` past the last edit
    # before flushing — see the constant's docstring for the rationale.
    var _lsp_dirty_stamp_ms: Int
    # Buffer line count as of the last ``_buffer_changed`` call.
    # Compared against the current line count to derive a line-shift
    # delta on each edit. Per-row LSP diagnostics are then shifted (or
    # dropped, for rows that were deleted outright) so visible
    # squiggles stay attached to their original code during the
    # ~150 ms + server-latency window before publishDiagnostics
    # overwrites the whole set with fresh truth. Without this the
    # diagnostics would either blink off (drop-everything) or paint at
    # stale rows (do-nothing) — neither of which matches what users
    # expect from an editor that's responsive while typing.
    var _last_known_line_count: Int
    # Per-window undo history. ``_undo_stack`` grows on every mutating
    # command; ``_redo_stack`` is filled by ``undo`` and emptied by any
    # subsequent edit (the standard "branching breaks redo" model).
    var _undo_stack: List[EditorSnapshot]
    var _redo_stack: List[EditorSnapshot]
    # Typing-group debounce. While ``_typing_active`` is True and the gap
    # since ``_typing_last_ms`` is short, the next printable insert extends
    # the current undo step instead of pushing a new one. Any non-typing
    # operation (cursor move, backspace, mouse click, paste, …) clears
    # the flag so the next character starts a fresh group.
    # ``_typing_kind`` says what the run is (``_RUN_INSERT``,
    # ``_RUN_BACKSPACE``, ``_RUN_DELETE``): a run of plain Backspace or
    # Delete presses groups the same way, but never with a run of the
    # other kind — "type a word, rub it out" stays two undo steps.
    var _typing_active: Bool
    var _typing_last_ms: Int
    var _typing_kind: Int
    # Multi-click tracking: consecutive presses on one (row, col).
    # Double-click selects the word under the pointer; triple-click
    # selects the whole line. ``_double_click_active`` / ``_triple_click_active`` stay True
    # until release or a press elsewhere; while set, drag-motion extends
    # in whole-word / whole-line units anchored to the originally clicked
    # word (``_double_click_anchor_*``) or row (``_triple_click_anchor_row``).
    var _clicks: ClickCycle
    var _double_click_active: Bool
    var _double_click_anchor_row: Int
    var _double_click_anchor_start: Int
    var _double_click_anchor_end: Int
    var _triple_click_active: Bool
    var _triple_click_anchor_row: Int
    # Per-buffer incremental tokenizer state: the last pass's highlights
    # and each row's end-of-line scope stack, so an edit re-tokenizes from
    # the dirty row. The grammars themselves live in the shared
    # ``GrammarRegistry`` that ``flush_highlights`` is handed.
    var _highlight_cache: HighlightCache
    # Compiled search state for Find / Find-Next / Replace. Cached rather
    # than rebuilt per call because a compiled regex is never reclaimed
    # (``OnigRegex`` has no destructor), so recompiling on every F3 leaked.
    var _search_cache: SearcherCache
    # Smart-select expansion stack. Each Cmd+Up snapshots the current
    # caret + selection here before growing; Cmd+Down pops to walk back.
    # Cleared by any other key, click, or edit so the stack only ever
    # describes a contiguous Cmd+Up run.
    var _smart_select_stack: List[Caret]
    # Alt-tap / column-mode state. ``_alt_armed`` is True between an
    # Alt-press and the first subsequent key/mouse event — it tells us
    # whether the upcoming Alt-release qualifies as a "tap" (no other
    # input arrived in between). ``_last_alt_tap_ms`` remembers when
    # the most recent tap fired so the *next* Alt-press, if it lands
    # inside ``_ALT_TAP_HOLD_MS``, opens column-draw mode.
    # ``_column_mode`` is True while column-draw mode is live (Alt is
    # held after a recent tap); during this window, Alt+Up/Down stamps
    # an additional caret on the destination row instead of word-jumping.
    # All four are transient UI state — not snapshotted into undo.
    var _alt_armed: Bool
    var _last_alt_tap_ms: Int
    var _column_mode: Bool
    # Alt+click-drag box selection. ``_box_drag_active`` is True between
    # an Alt+left-press and its release; while set, every drag-motion
    # event rebuilds a vertical run of carets from ``_box_anchor_row``
    # (the press row) down/up to the row under the pointer, all parked at
    # ``_box_anchor_cell`` .. current cell column (clamped per line). The
    # mods bitmask is only sampled on press, so motion events never carry
    # MOD_ALT — this flag is how we remember the gesture is in flight.
    var _box_drag_active: Bool
    var _box_anchor_row: Int
    var _box_anchor_cell: Int
    # Selection ⇄ column-cursors toggle. When an Alt-tap converts a
    # multi-line selection into a column of carets, the original
    # selection (a single primary ``Caret``) is stashed here so the next
    # Alt-tap can toggle it back. Cleared by any keystroke or mouse
    # interaction, so the toggle-back only applies to an immediate
    # second Alt-tap — once the user edits or clicks, the saved
    # selection is stale and abandoned.
    var _block_edit_origin: Optional[Caret]
    # Hover-tooltip state, for minimap marks and for in-text hovers over
    # spell flags and LSP diagnostic underlines: hovering over a
    # misspelled word or a warning/error squiggle in the editor surface
    # produces the same tooltip box as the minimap-mark hover.
    # ``_tooltip_kind`` is 0 when nothing is hovered,
    # 1=git-change mark, 2=spell flag, 3..6=LSP diagnostic
    # (error/warning/info/hint).
    # ``_tooltip_buf_row`` is the buffer row the tooltip describes;
    # ``_tooltip_label`` is the label payload (misspelled word for
    # kind=2, full diagnostic message for kind=3..6, empty for kind=1);
    # ``_tooltip_x/y`` are the screen coords used to anchor the
    # tooltip box — for minimap-source hovers that's the cursor pos
    # (tooltip floats above-left); for text-area-source hovers that's
    # the leftmost cell of the underlined span and the row immediately
    # below it (tooltip floats below the underline, left-aligned).
    # ``_tooltip_below`` selects which fallback the paint code
    # uses if the preferred placement doesn't fit. Updated by hover
    # events flowing through ``handle_mouse``; consumed by
    # ``paint_minimap_tooltip`` after the main editor paint pass.
    var _tooltip_kind: Int
    var _tooltip_buf_row: Int
    var _tooltip_label: String
    var _tooltip_x: Int
    var _tooltip_y: Int
    var _tooltip_below: Bool
    # LSP completion popup. ``pending_completion_request`` is set when
    # the user invokes completion (Ctrl+Space) — the host polls
    # ``consume_completion_request`` and dispatches to its LSP
    # manager. When a response lands, ``set_completions`` populates
    # the list and flips ``completion_popup_visible`` on; key events
    # then route through the popup (Up/Down/Enter/Tab/Esc/typing) so
    # the user can pick an entry without taking their hands off the
    # keyboard.
    #
    # ``completion_anchor_row`` / ``completion_anchor_col`` is the
    # cursor position when the popup was opened *minus the length of
    # the in-progress identifier*: accepting an entry replaces
    # ``[anchor_col, cursor_col)`` with the chosen ``insert_text``,
    # so a user who typed "fo" before invoking and then picks ``foo``
    # ends up with just ``foo`` rather than ``fofoo``. The host also
    # uses these to position the popup below the start of the word.
    var pending_completion_request: Optional[CompletionRequest]
    # Set when the user types ``(`` or ``,`` — the host polls
    # ``consume_signature_help_request`` and (if enabled) asks the server
    # for ``textDocument/signatureHelp``. Reuses ``HoverRequest`` (row,col)
    # as the position payload.
    var pending_signature_help: Optional[HoverRequest]
    # Set when a single character (or newline) is inserted — the host polls
    # ``consume_on_type_request`` + ``on_type_char`` and, if the char is one
    # the server declared as an onTypeFormatting trigger, asks for
    # ``textDocument/onTypeFormatting``. Position is the cursor *after* the
    # insert (LSP wants the position following the typed char).
    var pending_on_type: Optional[HoverRequest]
    var pending_on_type_ch: String
    # LSP inline completion (ghost text). ``inline_completion_text`` is the
    # suggestion to show dimmed after the cursor (empty = none); it's
    # anchored at ``(inline_completion_row, inline_completion_col)`` and
    # only painted when the cursor is still there and at end-of-line. Tab
    # accepts (inserts it), any other key / cursor move dismisses. Set by
    # the host after a manual "Inline Suggestion" request.
    var inline_completion_text: String
    var inline_completion_row: Int
    var inline_completion_col: Int
    var completion_popup_visible: Bool
    var completion_items: List[CompletionItem]
    var completion_selected: Int
    var completion_scroll: Int
    var completion_anchor_row: Int
    var completion_anchor_col: Int
    # True when the popup is showing a synthetic message (currently only
    # ``<no completion found>`` from a manual Ctrl+Space that returned
    # empty). The single ``completion_items`` entry is non-acceptable —
    # Enter/Tab dismiss the popup rather than insert.
    var completion_is_message: Bool
    # ``monotonic_ms()`` reading from the last time
    # ``_stamp_completion_request`` (or Ctrl+Space) fired. The host's
    # ``consume_completion_request`` reads this to debounce as-you-type
    # requests — see ``_COMPLETION_DEBOUNCE_MS``.
    var _completion_request_stamp_ms: Int
    # Latched True when ``close_completion_popup`` runs: tells the host
    # to send ``$/cancelRequest`` for any LSP-side completion that is
    # still in flight so a late response doesn't pop the popup back open
    # after the user dismissed it (Esc / cursor-out-of-word / accept).
    var _completion_cancel_pending: Bool
    # --- LSP hover (mouse-dwell over an identifier) ----------------------
    # ``_hover_candidate_row``/``_col`` track the buffer position the
    # mouse currently sits on (in the text area, on a word) and
    # ``_hover_candidate_since_ms`` is the wallclock when the candidate
    # was first stamped. ``consume_hover_request`` returns Some once the
    # candidate has stayed put for ``_HOVER_DWELL_MS``; emitting sets
    # ``_hover_candidate_emitted`` so the same dwell only fires once.
    # ``_hover_candidate_anchor_x/y`` are the screen coords for placing
    # the popup at the bottom of the hovered word.
    var _hover_candidate_row: Int
    var _hover_candidate_col: Int
    var _hover_candidate_since_ms: Int
    var _hover_candidate_anchor_x: Int
    var _hover_candidate_anchor_y: Int
    var _hover_candidate_emitted: Bool
    # Parked hover response: ``_hover_result_text`` is the rendered text
    # (empty when nothing is shown); ``_hover_result_anchor_x/y`` is the
    # hovered word's first screen cell; the popup opens on the row below
    # it (above when there's no room).
    var _hover_result_text: String
    var _hover_result_anchor_x: Int
    var _hover_result_anchor_y: Int
    # A popup under the line an on-save action failed on, saying why
    # (``show_save_notice``). ``_save_notice_row`` is -1 when none is up.
    var _save_notice_row: Int
    var _save_notice_text: String

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self = Self(String(""))

    def __init__(out self, var text: String):
        self.buffer = TextBuffer(text^)
        self.selections = List[Caret]()
        self.selections.append(Caret(0, 0, 0, 0, 0))
        self.scroll_y = 0
        self.scroll_x = 0
        self.scroll_sub = 0
        self.scroll_frac = 0.0
        self._visual_prefix = List[Int32]()
        self._visual_width = -1
        self._visual_mode = -1
        self._visual_dirty = True
        self._max_scroll_y_cache = -1
        self._max_scroll_y_key = _WrapKey(0, 0, 0, 0, 0)
        self._longest_w = -1
        self._suppress_overlays = False
        self.host_owns_shadows = False
        self.file_path = String("")
        self.disk_stat = FileInfo.unknown()
        self.dirty = False
        self.disk_baseline = String("")
        self.editorconfig = EditorConfig()
        self.default_trim_trailing_whitespace = -1
        self.default_insert_final_newline = -1
        self.highlights = HighlightList()
        self._highlights_dirty = True
        self._highlight_dirty_row = 0
        self._highlight_clean_tail = _NO_EDIT
        self._highlight_order = List[Int]()
        self._highlight_row_start = List[Int32]()
        self._highlight_indexed_count = -1
        self.spell_highlights = List[Highlight]()
        self.spell_lines = List[Bool]()
        self._spell_text = List[String]()
        self._spell_run_start = List[Int32]()
        self._spell_run_cols = List[Int32]()
        self._spell_directive = List[Bool]()
        self._spell_version = -1
        self.diagnostics = List[Diagnostic]()
        self.diagnostic_lines = List[Int]()
        self.occurrence_ranges = List[TextEditEntry]()
        self.inlay_notes = List[TextEditEntry]()
        self.codelens_notes = List[TextEditEntry]()
        self.inline_value_notes = List[TextEditEntry]()
        self.lsp_select_ranges = List[TextEditEntry]()
        self.color_highlights = List[Highlight]()
        self.fold_regions = List[TextEditEntry]()
        self.folded_starts = List[Int]()
        self.document_links = List[TextEditEntry]()
        self.pending_spell_action = Optional[SpellActionRequest]()
        self.pending_definition = Optional[DefinitionRequest]()
        self.pending_context_menu = Optional[EditorContextMenuRequest]()
        self.debug_gutter_width = 0
        self.breakpoint_lines = List[Int]()
        self.breakpoint_enabled = List[Bool]()
        self.breakpoint_conditional = List[Bool]()
        self.exec_line = -1
        self.pending_breakpoint_toggle = Optional[Int]()
        self.pending_breakpoint_dialog = Optional[GutterMenuRequest]()
        self.pending_gutter_menu = Optional[GutterMenuRequest]()
        self.pending_git_revert = Optional[GitRevertRequest]()
        self.pending_blame_info = Optional[BlameInfoRequest]()
        self.pending_diagnostic_menu = Optional[DiagnosticMenuRequest]()
        self.test_rows = List[Int]()
        self.test_nodes = List[String]()
        self._tests_dirty = True
        self.change_count = 0
        self._lsp_text = String("")
        self._lsp_text_change_count = -1
        self.pending_test_run = Optional[TestRunRequest]()
        self.test_file_globs = List[String]()
        self.merge_pending = False
        self.pending_merge_regions = List[MergeRegion]()
        self.disk_conflict = False
        self._conflict_disk_text = String("")
        self.line_numbers = False
        self.sticky_scroll = True
        self.wrap_mode = WRAP_NONE
        self._big_buffer = False
        self.smart_wrap_comma_threshold = -1
        self._vertical_move_streak = False
        self.compress_kwargs = False
        self.caret_visible = True
        self._copy_flash_line = -1
        self._line_copy_text = String("")
        self._copy_flash_start_ms = 0
        self.read_only = False
        self.review_mode = False
        self.review_palette = List[UInt32]()
        self.diff_active = False
        self.diff_phantom_text = List[String]()
        self.diff_phantom_highlights = List[List[Highlight]]()
        self.diff_phantom_buckets = List[List[Int]]()
        self.diff_phantom_emphasis = List[List[Tuple[Int, Int]]]()
        self.diff_emphasis_by_row = List[List[Tuple[Int, Int]]]()
        self.blame_lines = BlameTable()
        self.blame_visible = False
        self.git_changes_visible = False
        self.git_change_lines = List[Int]()
        self.git_deleted_below = List[Bool]()
        self._git_has_changes = False
        self.minimap_visible = True
        self._git_head_lines = List[String]()
        self._git_head_loaded = False
        self._git_head_present = False
        self._git_changes_dirty = True
        self._lsp_dirty = False
        self._lsp_dirty_stamp_ms = 0
        self._last_known_line_count = self.buffer.line_count()
        self._undo_stack = List[EditorSnapshot]()
        self._redo_stack = List[EditorSnapshot]()
        self._typing_active = False
        self._typing_last_ms = 0
        self._typing_kind = _RUN_INSERT
        self._clicks = ClickCycle()
        self._double_click_active = False
        self._double_click_anchor_row = 0
        self._double_click_anchor_start = 0
        self._double_click_anchor_end = 0
        self._triple_click_active = False
        self._triple_click_anchor_row = 0
        self._highlight_cache = HighlightCache()
        self._search_cache = SearcherCache()
        self._smart_select_stack = List[Caret]()
        self._alt_armed = False
        self._last_alt_tap_ms = 0
        self._column_mode = False
        self._box_drag_active = False
        self._box_anchor_row = 0
        self._box_anchor_cell = 0
        self._block_edit_origin = Optional[Caret]()
        self._tooltip_kind = 0
        self._tooltip_buf_row = -1
        self._tooltip_label = String("")
        self._tooltip_x = 0
        self._tooltip_y = 0
        self._tooltip_below = False
        self.pending_completion_request = Optional[CompletionRequest]()
        self.pending_signature_help = Optional[HoverRequest]()
        self.pending_on_type = Optional[HoverRequest]()
        self.pending_on_type_ch = String("")
        self.inline_completion_text = String("")
        self.inline_completion_row = 0
        self.inline_completion_col = 0
        self.completion_popup_visible = False
        self.completion_items = List[CompletionItem]()
        self.completion_selected = 0
        self.completion_scroll = 0
        self.completion_anchor_row = 0
        self.completion_anchor_col = 0
        self.completion_is_message = False
        self._completion_request_stamp_ms = 0
        self._completion_cancel_pending = False
        self._hover_candidate_row = -1
        self._hover_candidate_col = -1
        self._hover_candidate_since_ms = 0
        self._hover_candidate_anchor_x = 0
        self._hover_candidate_anchor_y = 0
        self._hover_candidate_emitted = False
        self._hover_result_text = String("")
        self._hover_result_anchor_x = 0
        self._hover_result_anchor_y = 0
        self._save_notice_row = -1
        self._save_notice_text = String("")
        self._recompute_big_buffer()

    def _recompute_big_buffer(mut self):
        """Set ``_big_buffer`` when the buffer is too big for per-line
        reflow/tokenize work: any single line over
        ``_BIG_BUFFER_LINE_BYTES`` or a total size over
        ``_BIG_BUFFER_TOTAL_BYTES``. Cheap — scans O(1) line lengths (no
        wrap/tokenize analysis, no line copies) and early-exits the moment
        either threshold is crossed, so a minified file bails on its first
        long line."""
        var line_count = self.buffer.line_count()
        var total = 0
        for row in range(line_count):
            var length = self.buffer.line_length(row)
            if length > _BIG_BUFFER_LINE_BYTES:
                self._big_buffer = True
                return
            total += length
            if total > _BIG_BUFFER_TOTAL_BYTES:
                self._big_buffer = True
                return
        self._big_buffer = False

    @staticmethod
    def from_file(var path: String) raises -> Self:
        # Stat *before* reading: a write landing in between then leaves
        # the recorded stamp older than the bytes, which the next poll
        # sees as a change and re-reads. The other order would record the
        # newer stamp against the older bytes and miss that write forever.
        var info = stat_file(path)
        # A file that isn't there yet opens empty; one that's there but
        # can't be read must not, or saving would write over it.
        var text = read_existing_file(path) if info.ok else String("")
        # Keep a copy of the on-disk bytes as the merge base for any
        # later 3-way merge against an external write.
        var baseline = text
        var detected_eol = _detect_line_ending(text)
        var editor = Editor(text^)
        editor.editorconfig = load_editorconfig_for_path(path)
        # Adopt the file's actual line-ending style only when
        # .editorconfig doesn't pin one explicitly — without this a
        # CRLF file would silently round-trip to LF on save and produce
        # a full-file diff for no reason.
        if len(editor.editorconfig.end_of_line.as_bytes()) == 0:
            editor.editorconfig.end_of_line = detected_eol
        editor.file_path = path^
        editor._adopt_stat(info)
        editor.dirty = False
        editor.disk_baseline = baseline^
        # No inline tokenization: ``_highlights_dirty`` is True
        # from ``__init__``, so the next ``flush_highlights`` call
        # from the render path will populate ``editor.highlights``.
        # Tests that need synchronous highlights call
        # ``editor.flush_highlights(local_registry)`` directly.
        return editor^

    def release_search_cache(mut self):
        """Give back the compiled regex the Find path is holding.

        Teardown only (``Desktop.shutdown``). The searcher's ``OnigRegex``
        isn't reclaimed by the editor going out of scope — libonig's
        allocations are owned by the shim's registry — and it isn't
        reachable from the ``GrammarRegistry``, so it needs its own
        release. Idempotent; a later Find just recompiles."""
        self._search_cache.release()

    def flush_highlights(
        mut self, mut registry: GrammarRegistry, mut speller: Speller,
        need_row: Int = -1, slice_ms: Int = _TOKENIZE_SLICE_MS,
        view_top: Int = -1,
    ):
        """Bring ``self.highlights`` up to date by tokenizing against
        the shared ``GrammarRegistry``. No-op if not ``_highlights_dirty``.

        Also recomputes ``spell_highlights`` and ``spell_lines`` from
        the fresh syntax pass, so the spell overlay always reflects
        the current buffer state. ``speller`` is the process-shared
        wordlist; if it isn't loaded yet we trigger a lazy load on the
        first call.

        Called from the render path (``Desktop.paint`` walks all
        editors before drawing). Edit methods on ``Editor`` no
        longer tokenize inline — they just set the dirty flag and
        the dirty-row marker via ``_mark_highlight_dirty``, so highlights
        stay slightly stale between an edit and the next paint.
        Tests that need synchronous highlights call this directly.

        ``need_row`` is the last row that has to be right when this
        returns — the bottom of what's on screen, with a margin. Given
        one, tokenizing stops there once ``slice_ms`` is spent and the
        next paint carries on (``highlights_pending``): a big
        file's first screen is colored in its first frame instead of
        after the whole file, and so is an edit that changes the scope of
        everything below it. Without one the result is complete.
        ``view_top`` is the first row on screen, for a window that is far
        below what has been tokenized: its rows are colored on a guess
        at once and corrected when the pass reaches them
        (``highlight._speculate``).
        """
        # Refresh the gutter run-icons first — cheap line scan, and
        # independent of syntax tokenizing, so it runs even when the
        # highlight pass below early-returns.
        if self._tests_dirty:
            self._recompute_tests()
            self._tests_dirty = False
        if not self._highlights_dirty:
            return
        # Big buffers (minified / very long lines) skip syntax tokenizing:
        # a 30 KB line through the TextMate/onig grammar took ~28 s. Leave
        # highlights empty (plain, uncolored text) so the file opens fast.
        var span = self.buffer.take_edit_span()
        if self._big_buffer:
            self.highlights = HighlightList()
            self._highlights_dirty = False
            self._highlight_dirty_row = self.buffer.line_count()
            self._highlight_clean_tail = _NO_EDIT
            self._index_highlights()
            self.spell_highlights = List[Highlight]()
            self.spell_lines = List[Bool]()
            return
        var ext = extension_of(self.file_path)
        # The edited rows, from what the edit handlers reported and what
        # the buffer saw happen to its rows: everything above the first
        # and below the last is as it was at the last flush.
        var last_edited = self.buffer.line_count() - 1 \
            - min(self._highlight_clean_tail, span[1])
        sync_highlights(
            ext, self.buffer.lines, min(self._highlight_dirty_row, span[0]),
            registry, self._highlight_cache, self.highlights,
            max(last_edited, -1), need_row, slice_ms, view_top,
        )
        # Still dirty while rows wait their turn: the next paint resumes.
        self._highlights_dirty = self._highlight_cache.pending()
        # Mark the cache as fully clean by parking the dirty row
        # past the end of the buffer. Any subsequent edit will
        # bring it back to a real row via ``_mark_highlight_dirty``, and the
        # clean tail back to a real count.
        self._highlight_dirty_row = self.buffer.line_count()
        self._highlight_clean_tail = _NO_EDIT
        self._index_highlights()
        speller.load_default()
        self._refresh_spell(speller)

    def highlights_pending(self) -> Bool:
        """A sliced tokenize pass has rows left (``flush_highlights``'
        ``need_row``): the host should keep the frames coming."""
        return self._highlights_dirty and self._highlight_cache.pending()

    def _index_highlights(mut self):
        """Build ``_highlight_order`` / ``_highlight_row_start``: a counting sort of
        ``highlights`` by row, O(highlights + rows)."""
        var n_rows = self.buffer.line_count()
        var start = List[Int32](length=n_rows + 1, fill=0)
        var length = len(self.highlights)
        var in_order = True
        var previous = 0
        for highlight_index in range(length):
            var r = self.highlights.row(highlight_index)
            if 0 <= r and r < n_rows:
                start[r + 1] += 1
                if r < previous:
                    in_order = False
                previous = r
            else:
                in_order = False
        for row in range(n_rows):
            start[row + 1] += start[row]
        if in_order:
            self._highlight_order = List[Int]()
            self._highlight_row_start = start^
            self._highlight_indexed_count = length
            return
        var fill = List[Int](capacity=n_rows)
        for row in range(n_rows):
            fill.append(Int(start[row]))
        var order = List[Int](length=Int(start[n_rows]), fill=0)
        for highlight_index in range(length):
            var r = self.highlights.row(highlight_index)
            if 0 <= r and r < n_rows:
                order[fill[r]] = highlight_index
                fill[r] += 1
        self._highlight_order = order^
        self._highlight_row_start = start^
        self._highlight_indexed_count = length

    def _hl_indexed(self) -> Bool:
        """Whether ``_highlight_order`` describes the current ``highlights``."""
        return self._highlight_indexed_count == len(self.highlights) \
            and len(self._highlight_row_start) == self.buffer.line_count() + 1

    def _highlight_rows(self, row: Int) -> Tuple[Int, Int]:
        """``(lo, hi)`` such that ``_highlight_at(k)`` for ``k`` in ``[lo, hi)``
        covers every highlight on ``row``: row ``row``'s slice of the index,
        or (no usable index) every highlight, for the caller to filter by
        row."""
        if not self._hl_indexed():
            return (0, len(self.highlights))
        if row < 0 or row + 1 >= len(self._highlight_row_start):
            return (0, 0)
        return (
            Int(self._highlight_row_start[row]), Int(self._highlight_row_start[row + 1]),
        )

    def _highlight_at(self, k: Int) -> Int:
        """The ``highlights`` index at position ``k`` of a ``_highlight_rows``
        range."""
        if self._hl_indexed() and len(self._highlight_order) > 0:
            return self._highlight_order[k]
        return k

    def _node_id(self, enclosing: List[String], leaf: String) -> String:
        """Build a pytest node id ``<file>::<Class>::…::<leaf>`` from the
        enclosing Test-class chain and the leaf class/function name. pytest
        accepts an absolute path, so ``self.file_path`` is used verbatim —
        no project-root resolution needed."""
        var s = self.file_path
        for ref class_name in enclosing:
            s = s + String("::") + class_name
        s = s + String("::") + leaf
        return s

    def _recompute_tests(mut self):
        """Scan the buffer for pytest-collectable tests — ``def test*``
        and ``class Test*`` — recording each one's buffer row and pytest
        node id so the gutter can paint a clickable run-icon.

        Tracks the enclosing Test-class stack by indentation to build
        ``file::Class::method`` ids and to honor pytest's collection rules:
        a ``test*`` def is collected only at module level or directly
        inside a ``Test*`` class (not nested in a function or a non-Test
        class). A deliberate line-convention scan rather than the LSP —
        synchronous, no language server needed, and pytest discovery is
        itself name-based."""
        self.test_rows = List[Int]()
        self.test_nodes = List[String]()
        if not _file_is_test(self.file_path, self.test_file_globs):
            return
        # Enclosing collectable Test classes: parallel (indent, name).
        var open_indents = List[Int]()
        var open_names = List[String]()
        var line_count = self.buffer.line_count()
        for row in range(line_count):
            var line = self.buffer.line(row)
            var indent = leading_indent_bytes(line)
            if indent >= len(line.as_bytes()):
                continue  # blank / whitespace-only line
            # Pop classes we've dedented back out of.
            while len(open_indents) > 0 \
                    and indent <= open_indents[len(open_indents) - 1]:
                _ = open_indents.pop()
                _ = open_names.pop()
            # pytest collects only at module level (indent 0, no enclosing
            # class) or directly inside an enclosing Test class.
            var collectable: Bool
            if len(open_indents) == 0:
                collectable = indent == 0
            else:
                collectable = indent > open_indents[len(open_indents) - 1]
            if _lit_at(line, indent, "class "):
                var class_name = _test_ident_at(line, indent + 6)
                if collectable and _lit_at(class_name, 0, "Test"):
                    self.test_rows.append(row)
                    self.test_nodes.append(self._node_id(open_names, class_name))
                    open_indents.append(indent)
                    open_names.append(class_name^)
            else:
                var doff = -1
                if _lit_at(line, indent, "async def "):
                    doff = indent + 10
                elif _lit_at(line, indent, "def "):
                    doff = indent + 4
                if doff >= 0:
                    var function_name = _test_ident_at(line, doff)
                    if collectable and _lit_at(function_name, 0, "test"):
                        self.test_rows.append(row)
                        self.test_nodes.append(self._node_id(open_names, function_name))

    def _refresh_spell(mut self, speller: Speller):
        """Rebuild ``spell_highlights`` and ``spell_lines`` from the
        buffer text. Every word is checked — identifiers included,
        split at underscores, digits and camelCase
        (``find_misspelled_runs``) — independent of the syntax
        highlighting, with the same rules as Project ▸ Spelling
        (``spell_scan.misspelled_spans``).

        On terminals that support the colon-separated SGR extensions
        (iTerm2, kitty, vte, Windows Terminal, …) the misspelled word
        keeps its syntax color and gets a *red curly underline* —
        ``SGR 4:3`` + ``SGR 58:5:1`` — the classic VS Code squiggle.
        On terminals that don't (Apple Terminal.app, basic xterm) we
        fall back to ``LIGHT_RED`` foreground + plain ``SGR 4`` so the
        flag is at least visible; the underline alone takes the text
        color and would blend in.

        ``spell_lines[i]`` is set True for any row that gained a
        highlight so the right-side minimap can project a marker.

        Incremental: this runs after every edit, and checking every word
        of a 16k-line file took 23 ms. Per-line results are cached with
        the line's text; the unchanged rows at the top and bottom of the
        buffer (matched from both ends, so inserting or deleting lines
        doesn't invalidate everything below) are reused, and only the
        rows between are re-checked. A ``noinspection`` directive
        covers the next row too, so suppression is reapplied over the
        whole buffer from the cached per-row flags each time."""
        self.spell_highlights = List[Highlight]()
        self.spell_lines = List[Bool](
            length=self.buffer.line_count(), fill=False,
        )
        if not speller.is_loaded():
            return
        # The stored attr only carries the squiggle: paint layers its
        # style / underline color onto whatever syntax color the cell
        # already has (see the spell overlay pass), so a misspelled
        # identifier keeps its identifier color.
        var squiggle: Attr
        if terminal_supports_extended_underline():
            # Curly red underline as its own channel; fg untouched.
            squiggle = Attr(EDITOR_FG, EDITOR_BG, STYLE_UNDERLINE | STYLE_UNDERLINE_CURLY) \
                .with_underline_color(Int16(LIGHT_RED))
        else:
            # Plain underline takes the fg color, so paint the word red
            # to make the flag visible at all.
            squiggle = Attr(LIGHT_RED, EDITOR_BG, STYLE_UNDERLINE)
        if self._spell_version != speller.word_version() \
                or len(self._spell_run_start) != len(self._spell_text) + 1:
            self._spell_text = List[String]()
            self._spell_run_start = List[Int32]()
            self._spell_run_cols = List[Int32]()
            self._spell_directive = List[Bool]()
            self._spell_version = speller.word_version()
        ref lines = self.buffer.lines
        var length = len(lines)
        var old_n = len(self._spell_text)
        # An unchanged row still shares its bytes with the cached copy
        # (String copies are copy-on-write), so ``same_text`` settles
        # nearly every row on a pointer compare instead of a memcmp of
        # the whole file per edit.
        var pre = 0
        while pre < length and pre < old_n \
                and same_text(lines[pre], self._spell_text[pre]):
            pre += 1
        var suffix_length = 0
        while suffix_length < length - pre and suffix_length < old_n - pre \
                and same_text(lines[length - 1 - suffix_length], self._spell_text[old_n - 1 - suffix_length]):
            suffix_length += 1
        # The runs: the unchanged rows' copied across, the rows between
        # re-checked. Rebuilt whole each time — a few integers a row.
        var old_start = List[Int32]()
        var old_cols = List[Int32]()
        swap(old_start, self._spell_run_start)
        swap(old_cols, self._spell_run_cols)
        var run_start = List[Int32](capacity=length + 1)
        var run_cols = List[Int32](capacity=len(old_cols) + 16)
        run_start.append(0)
        for r in range(pre):
            for col_index in range(Int(old_start[r]), Int(old_start[r + 1])):
                run_cols.append(old_cols[col_index])
            run_start.append(Int32(len(run_cols)))
        for r in range(pre, length - suffix_length):
            var found = find_misspelled_runs(speller, lines[r])
            for ref found_item in found:
                run_cols.append(Int32(found_item[0]))
                run_cols.append(Int32(found_item[1]))
            run_start.append(Int32(len(run_cols)))
        for r in range(old_n - suffix_length, old_n):
            for col_index in range(Int(old_start[r]), Int(old_start[r + 1])):
                run_cols.append(old_cols[col_index])
            run_start.append(Int32(len(run_cols)))
        self._spell_run_start = run_start^
        self._spell_run_cols = run_cols^
        if length == old_n:
            # Same row count (typing, in-place edits): the changed rows'
            # text and flags are updated where they are.
            for r in range(pre, length - suffix_length):
                self._spell_text[r] = lines[r]
                self._spell_directive[r] = has_spell_noinspection_directive(lines[r])
        else:
            var text = List[String](capacity=length)
            var directive = List[Bool](capacity=length)
            for r in range(pre):
                # Taken from the list being replaced, not copied.
                text.append(String())
                swap(text[len(text) - 1], self._spell_text[r])
                directive.append(self._spell_directive[r])
            for r in range(pre, length - suffix_length):
                text.append(lines[r])
                directive.append(has_spell_noinspection_directive(lines[r]))
            for r in range(old_n - suffix_length, old_n):
                text.append(String())
                swap(text[len(text) - 1], self._spell_text[r])
                directive.append(self._spell_directive[r])
            self._spell_text = text^
            self._spell_directive = directive^
        for row in range(length):
            if self._spell_directive[row] \
                    or (row > 0 and self._spell_directive[row - 1]):
                continue
            var run_index = Int(self._spell_run_start[row])
            var k_end = Int(self._spell_run_start[row + 1])
            while run_index < k_end:
                self.spell_highlights.append(Highlight(
                    row, Int(self._spell_run_cols[run_index]),
                    Int(self._spell_run_cols[run_index + 1]), squiggle,
                ))
                self.spell_lines[row] = True
                run_index += 2

    def invalidate_spell(mut self):
        """Force ``flush_highlights`` to rerun ``_refresh_spell`` on
        the next paint. Used after the speller's word list changes
        (e.g. user added a word to the user/project dictionary) so the
        underline goes away on this same frame.

        Sets ``_highlights_dirty`` because ``flush_highlights`` returns
        early without it, and that is the only way to ``_refresh_spell``
        (there's no spell-only entry point). ``_refresh_spell`` reads only
        the buffer text; the speller's new ``word_version`` is what makes
        it re-check every row. The grammar pass hits the incremental cache
        so the extra cost is microseconds."""
        self._highlights_dirty = True
        self._highlight_dirty_row = 0

    def set_document_highlights(mut self, var ranges: List[TextEditEntry]):
        """Replace the LSP document-highlight occurrence ranges. Each entry
        is a range carrier (start/end line/char; ``new_text`` ignored). The
        host gates this behind the ``lsp_document_highlight`` setting."""
        self.occurrence_ranges = ranges^

    def clear_document_highlights(mut self):
        if len(self.occurrence_ranges) > 0:
            self.occurrence_ranges = List[TextEditEntry]()

    def set_inlay_hints(mut self, var notes: List[TextEditEntry]):
        """Replace the end-of-line inlay-hint annotations. Each entry is a
        (row, text) carrier. Host gates behind ``lsp_inlay_hints``."""
        self.inlay_notes = notes^

    def set_code_lens(mut self, var notes: List[TextEditEntry]):
        """Replace the end-of-line code-lens annotations (row, text)."""
        self.codelens_notes = notes^

    def set_inline_values(mut self, var notes: List[TextEditEntry]):
        """Replace the debug inline-value annotations (row, text), shown at
        end-of-line. Pass an empty list to clear (on continue / stop)."""
        self.inline_value_notes = notes^

    def add_inline_value(mut self, row: Int, var text: String):
        """Append one inline-value annotation (e.g. an async DAP-evaluated
        ``expr = value``) without disturbing the existing ones."""
        self.inline_value_notes.append(TextEditEntry(row, 0, row, 0, text^))

    def set_fold_regions(mut self, var regions: List[TextEditEntry]):
        """Replace the LSP folding regions (start_line..end_line). A
        collapsed region's start line shows a ``⋯N`` end-of-line marker.
        Host gates behind the server's foldingRangeProvider. Any collapsed
        fold whose start no longer begins a region (the buffer changed) is
        dropped so stale folds can't hide the wrong rows."""
        self.fold_regions = regions^
        if len(self.folded_starts) > 0:
            var kept = List[Int]()
            for ref fold_start in self.folded_starts:
                if self._fold_end_for_start(fold_start) >= 0:
                    kept.append(fold_start)
            self.folded_starts = kept^

    def has_foldable_at(self, row: Int) -> Bool:
        """True iff ``row`` starts or is inside a fold region — i.e.
        ``toggle_fold_at(row)`` would do something. Used to gate the
        Toggle Fold menu item."""
        for ref region in self.fold_regions:
            if region.start_line == row \
                    or (region.start_line < row
                        and row <= region.end_line):
                return True
        return False

    def _fold_end_for_start(self, start: Int) -> Int:
        """End line of the fold region beginning at ``start``, or -1."""
        for ref region in self.fold_regions:
            if region.start_line == start:
                return region.end_line
        return -1

    def _is_row_hidden(self, row: Int) -> Bool:
        """True iff ``row`` is inside a collapsed region (start < row <=
        end). The start line itself stays visible."""
        for ref folded_start in self.folded_starts:
            if folded_start < row and row <= self._fold_end_for_start(folded_start):
                return True
        return False

    def _next_visible_row(self, row: Int, going_down: Bool) -> Int:
        """Step ``row`` off any collapsed region in the given direction to
        the nearest visible row (clamped to the buffer)."""
        var r = row
        var line_count = self.buffer.line_count()
        while r >= 0 and r < line_count and self._is_row_hidden(r):
            if going_down:
                r += 1
            else:
                r -= 1
        if r < 0:
            r = 0
        if r >= line_count:
            r = line_count - 1
        return r

    def toggle_fold_at(mut self, row: Int):
        """Collapse / expand the fold region the cursor is on: prefer a
        region that *starts* at ``row``, else the innermost region
        containing it. On collapse, move the caret to the fold's start line
        if it was inside the now-hidden span."""
        var start = -1
        var end = -1
        for ref region in self.fold_regions:
            var fold_start = region.start_line
            var fold_end = region.end_line
            if fold_start == row:
                start = fold_start
                end = fold_end
                break
            if fold_start < row and row <= fold_end and fold_start > start:
                start = fold_start
                end = fold_end
        if start < 0:
            return
        var index = -1
        for fold_start_index in range(len(self.folded_starts)):
            if self.folded_starts[fold_start_index] == start:
                index = fold_start_index
                break
        if index >= 0:
            _ = self.folded_starts.pop(index)  # expand
        else:
            self.folded_starts.append(start)  # collapse
            if self.selections[0].row > start \
                    and self.selections[0].row <= end:
                var cursor_col = self.selections[0].col
                var start_length = self.buffer.line_length(start)
                self.move_to(start, cursor_col if cursor_col < start_length else start_length, False)

    def set_selection_ranges(mut self, var ranges: List[TextEditEntry]):
        """Replace the LSP selectionRange hierarchy (innermost→outermost
        range carriers) used to back smart-select grow."""
        self.lsp_select_ranges = ranges^

    def set_color_swatches(mut self, var highlights: List[Highlight]):
        """Replace the documentColor swatch highlights (each ``attr`` has a
        truecolor bg = the literal's color). Host gates behind
        ``lsp_document_colors``."""
        self.color_highlights = highlights^

    def set_inline_completion(
        mut self, var text: String, row: Int, col: Int,
    ):
        """Show ``text`` as ghost text anchored at ``(row, col)``. Cleared
        on the next keystroke unless it's the Tab that accepts it."""
        self.inline_completion_text = text^
        self.inline_completion_row = row
        self.inline_completion_col = col

    def has_inline_completion(self) -> Bool:
        return len(self.inline_completion_text.as_bytes()) > 0

    def clear_inline_completion(mut self):
        if len(self.inline_completion_text.as_bytes()) > 0:
            self.inline_completion_text = String("")

    def accept_inline_completion(mut self) -> Bool:
        """Insert the ghost text at its anchor if the cursor is still
        there, leaving the caret at the end, then clear. Returns False
        (no-op) when there's no suggestion, the buffer is read-only, or the
        cursor moved off the anchor."""
        if not self.has_inline_completion() or self.read_only:
            self.clear_inline_completion()
            return False
        if self.selections[0].row != self.inline_completion_row \
                or self.selections[0].col != self.inline_completion_col:
            self.clear_inline_completion()
            return False
        var text = self.inline_completion_text
        self.clear_inline_completion()
        self.clear_extra_carets()
        # paste_text pushes its own undo step and inserts verbatim
        # (handling embedded newlines for a multi-line suggestion),
        # advancing the caret to the end.
        self.paste_text(text)
        return True

    def begin_linked_edit(mut self, ranges: List[TextEditEntry]):
        """Place synchronized point carets at the LSP linked-editing ranges
        so typing/backspace edits them all together (reusing the
        multi-caret machinery). The caret already inside one range stays
        primary; a caret is added at the corresponding offset in each other
        range. No-op when read-only, fewer than two ranges, or the cursor
        isn't inside any range. Esc / a click clears the extra carets as
        usual. (Assumes single-line ranges — the LSP word ranges are.)"""
        if self.read_only or len(ranges) < 2:
            return
        var caret_row = self.selections[0].row
        var caret_col = self.selections[0].col
        var host = -1
        for range_index in range(len(ranges)):
            if caret_row == ranges[range_index].start_line and caret_col >= ranges[range_index].start_char \
                    and caret_col <= ranges[range_index].end_char:
                host = range_index
                break
        if host < 0:
            return
        var offset = caret_col - ranges[host].start_char
        self.clear_extra_carets()
        for range_index in range(len(ranges)):
            if range_index == host:
                continue
            # A range from a response to an older version of the buffer
            # can point past its end; a caret there aborted on the next
            # keystroke, taking every unsaved buffer with it.
            if ranges[range_index].start_line < 0 \
                    or ranges[range_index].start_line >= self.buffer.line_count():
                continue
            var col = ranges[range_index].start_char + offset
            if col > ranges[range_index].end_char:
                col = ranges[range_index].end_char
            col = utf8_floor(self.buffer.line(ranges[range_index].start_line), col)
            self._add_caret(
                Caret(ranges[range_index].start_line, col, col, ranges[range_index].start_line, col)
            )

    def color_at(self, row: Int, col: Int) -> Optional[Highlight]:
        """Return the documentColor swatch covering ``(row, col)`` (its
        range + the color in ``attr.bg_rgb``), or None. Used by the host to
        offer colorPresentation (change color format) at the cursor."""
        for ref color_highlight in self.color_highlights:
            if color_highlight.row == row and col >= color_highlight.col_start and col < color_highlight.col_end:
                return Optional[Highlight](color_highlight)
        return Optional[Highlight]()

    def set_document_links(mut self, var links: List[TextEditEntry]):
        """Replace the LSP documentLink ranges (range carrier + target uri
        in ``new_text``). Host gates behind ``lsp_document_links``.

        Links whose span covers a Django/Jinja template tag (``{% %}`` /
        ``{{ }}``) are dropped: an HTML language server that doesn't parse
        Django emits a naive documentLink over the whole
        ``href="{% static '…' %}"`` value, which underlines the entire tag
        and hijacks Cmd+click away from the project-aware template
        resolution (``Desktop._try_open_template_include``). Dropping them
        lets that path handle the click and removes the misleading
        underline."""
        var kept = List[TextEditEntry]()
        for ref link in links:
            if not self._link_covers_template_tag(link):
                kept.append(link)
        self.document_links = kept^

    def _link_covers_template_tag(self, link: TextEditEntry) -> Bool:
        """True when the link's span contains a ``{%`` or ``{{`` opener."""
        var line_count = self.buffer.line_count()
        for row in range(link.start_line, link.end_line + 1):
            if row < 0 or row >= line_count:
                continue
            var line = self.buffer.line(row)
            var bytes = line.as_bytes()
            var length = len(bytes)
            var lo = link.start_char if row == link.start_line else 0
            var hi = link.end_char if row == link.end_line else length
            if lo < 0:
                lo = 0
            if hi > length:
                hi = length
            var offset = lo
            while offset < hi - 1:
                if bytes[offset] == 0x7B and (bytes[offset + 1] == 0x25 or bytes[offset + 1] == 0x7B):
                    return True
                offset += 1
        return False

    def document_link_at(self, row: Int, col: Int) -> String:
        """Return the target uri of the document link covering ``(row,
        col)`` (buffer coordinates), or empty when none. Used by the host
        to open a link on Cmd+click instead of firing a definition."""
        for ref link in self.document_links:
            if row < link.start_line or row > link.end_line:
                continue
            var lo = link.start_char if row == link.start_line else 0
            var hi = link.end_char if row == link.end_line else col + 1
            if col >= lo and col < hi:
                return link.new_text
        return String("")

    def set_diagnostics(mut self, var diagnostics: List[Diagnostic]):
        """Replace the LSP diagnostic set with ``diagnostics`` and rebuild the
        per-row severity index used by the minimap. On-save diagnostics
        (``set_on_save_diagnostics``) aren't the server's to replace, so
        they're kept.

        The host owns when this fires — typically once per frame from
        ``Desktop.lsp_tick`` after draining ``LspManager.take_diagnostics_for``.
        Severity priority on a single row: error > warning > info >
        hint; ``diagnostic_lines[i]`` carries the winning severity
        (or 0 for "clean") so the right-side minimap can color a row
        without re-scanning the whole list."""
        for ref diagnostic in self.diagnostics:
            if diagnostic.code == ON_SAVE_DIAGNOSTIC_CODE:
                diagnostics.append(diagnostic)
        var per_row = self._diagnostic_row_index(diagnostics)
        self.diagnostics = diagnostics^
        self.diagnostic_lines = per_row^

    def set_on_save_diagnostics(
        mut self, source: String, var diagnostics: List[Diagnostic],
    ):
        """Replace the diagnostics on-save action ``source`` reported
        (a formatter that couldn't parse the file) with ``diagnostics``; an
        empty list clears them, which is what a clean run does. They
        sit in ``diagnostics`` beside the LSP's, tagged with
        ``ON_SAVE_DIAGNOSTIC_CODE``, so they paint, hover and shift with
        edits like any other."""
        if len(diagnostics) == 0:
            self.clear_save_notice()
        var kept = List[Diagnostic]()
        for ref diagnostic in self.diagnostics:
            if diagnostic.code == ON_SAVE_DIAGNOSTIC_CODE and diagnostic.source == source:
                continue
            kept.append(diagnostic)
        for ref diagnostic in diagnostics:
            kept.append(diagnostic)
        var per_row = self._diagnostic_row_index(kept)
        self.diagnostics = kept^
        self.diagnostic_lines = per_row^

    def show_save_notice(mut self, row: Int, var text: String):
        """Pop ``text`` up under buffer row ``row``: an on-save action
        failed there. It stays until the next key or click, so it's seen
        when it arrives and gone once the user acts on it; the line's
        diagnostic outlives it."""
        self._save_notice_row = row
        self._save_notice_text = text^

    def clear_save_notice(mut self):
        self._save_notice_row = -1
        self._save_notice_text = String("")

    def clear_diagnostics(mut self):
        """Drop all diagnostics and the per-row severity index. Used
        when an LSP server fails / restarts and the prior diagnostics
        no longer reflect reality."""
        self.diagnostics = List[Diagnostic]()
        self.diagnostic_lines = List[Int]()

    def _adjust_diagnostics(mut self, from_row: Int, line_delta: Int):
        """Speculatively keep per-row LSP diagnostics aligned with the
        buffer after an edit so visible squiggles stay attached to
        their original code during the ~150 ms + server-latency window
        before ``publishDiagnostics`` overwrites the set with fresh
        truth.

        ``from_row`` is the lowest row the edit could have touched
        (passed through from ``_mark_highlight_dirty``). ``line_delta`` is
        ``new_line_count - old_line_count``:

        * ``line_delta == 0`` (inline edit): no-op. The edited row's
          column-level offsets may now be slightly wrong, but the
          row positions are still correct and the LSP refresh will
          catch any token-level invalidation. Better than blinking
          every visible squiggle off on every keystroke.
        * ``line_delta > 0`` (lines inserted): shift diagnostics with
          ``start_row >= from_row`` down by ``line_delta`` so they
          stay on the same code.
        * ``line_delta < 0`` (lines deleted): drop diagnostics whose
          ``start_row`` falls in the deleted range
          ``[from_row, from_row - line_delta]`` (their code is gone),
          shift the rest below by ``line_delta``. The over-drop on
          backspace-at-col-0 (which removes one row but also mutates
          the row above) is intentional — slightly aggressive but the
          LSP refresh repopulates within 150 ms.

        The earlier "drop everything from the edit row down" approach
        was correct but visually disruptive: every keystroke blanked
        all visible squiggles below the cursor, and the LSP roundtrip
        made that gap obvious. This mirrors what users see in
        editors with similar latency budgets (VS Code, IntelliJ).
        """
        if line_delta == 0:
            return
        if len(self.diagnostics) == 0 and len(self.diagnostic_lines) == 0:
            return
        var floor = from_row
        if floor < 0:
            floor = 0
        # For deletions, the rows ``[floor, drop_hi]`` were removed
        # outright; their diagnostics have nowhere to go.
        var drop_hi = floor - 1
        if line_delta < 0:
            drop_hi = floor + (-line_delta) - 1
        var kept = List[Diagnostic]()
        for ref diagnostic in self.diagnostics:
            var d = diagnostic
            if d.start_row < floor:
                kept.append(d)
                continue
            if d.start_row <= drop_hi:
                continue  # row was deleted
            d.start_row += line_delta
            d.end_row += line_delta
            kept.append(d)
        self.diagnostics = kept^
        var per_row = self._diagnostic_row_index(self.diagnostics)
        self.diagnostic_lines = per_row^

    def consume_lsp_dirty(mut self, now_ms: Int = 0) -> Bool:
        """Return whether the buffer has been edited since the last
        time this was called, and clear the flag. The host drives this
        from ``Desktop.lsp_tick`` to send a didChange and keep the
        server's text in sync with what's on screen.

        ``now_ms`` enables the debounce gate: when non-zero, the dirty
        flag is only consumed (and reported) once
        ``_LSP_DIDCHANGE_DEBOUNCE_MS`` has elapsed since the last edit.
        Within that window the flag stays raised so the next tick will
        check again. ``now_ms == 0`` is the unconditional / test-path
        flavor used by callers that are about to flush the buffer
        themselves (``_dispatch_completion_request`` pre-flights its
        own didChange and just needs the flag cleared)."""
        if not self._lsp_dirty:
            return False
        if now_ms != 0 \
                and now_ms - self._lsp_dirty_stamp_ms \
                    < _LSP_DIDCHANGE_DEBOUNCE_MS:
            return False
        self._lsp_dirty = False
        return True

    def invalidate_highlight_cache(mut self):
        """Drop the per-buffer tokenizer state and force a full
        retokenize on the next ``flush_highlights``. Used after a
        grammar download lands so the editor immediately picks up the
        newly-installed ``.tmLanguage.json`` instead of continuing to
        paint stale (or empty) highlights from before the download."""
        self._highlight_cache = HighlightCache()
        self._highlights_dirty = True
        self._highlight_dirty_row = 0
        # The language (so smart wrap) may have changed with the path.
        self._max_scroll_y_cache = -1

    def _mark_highlight_dirty(mut self, row: Int, max_row: Int = -1):
        """Note that ``row`` (and possibly later rows) need
        re-tokenizing. The dirty pointer only ever moves *up*
        toward the top of the buffer — once row 5 is dirty,
        subsequent edits at row 12 don't lift it back to 12.

        ``row < 0`` is the conservative "I don't know which row
        was touched" signal; it sets the dirty pointer to 0,
        forcing a full retokenize.

        ``max_row`` is the *highest* row this edit touched, for
        in-place multi-row edits (toggle-comment, indent/dedent,
        multi-caret typing) that change several rows without changing
        the line count. It feeds ``_highlight_clean_tail`` so the incremental
        tokenizer doesn't early-exit before re-tokenizing every edited
        row. Defaults to ``row`` — a single-row edit's last row is its
        own. Rows an edit added or removed needn't be covered: the
        buffer reports those itself (``TextBuffer.take_edit_span``)."""
        var r = row
        if r < 0:
            r = 0
        if r < self._highlight_dirty_row:
            self._highlight_dirty_row = r
        var hi = max_row if max_row >= r else r
        var below = max(self.buffer.line_count() - 1 - hi, 0)
        if below < self._highlight_clean_tail:
            self._highlight_clean_tail = below
        self._buffer_changed(r)

    def _buffer_changed(mut self, row: Int):
        """What follows any change to the buffer, whichever rows it was
        (``row`` the first, for the diagnostics): the highlights and every
        cache keyed on the text are stale."""
        self._highlights_dirty = True
        # A buffer edit can change wrap counts, so the smooth-scroll
        # visual-row metrics cache must rebuild on next access.
        self._visual_dirty = True
        self._longest_w = -1
        # Every code path that mutates the buffer eventually flows
        # through here — same hook drives the change-bar gutter so
        # we don't need to thread a separate "buffer changed" signal
        # to every edit handler.
        self._git_changes_dirty = True
        self._tests_dirty = True
        self.change_count += 1
        self._lsp_dirty = True
        self._lsp_dirty_stamp_ms = monotonic_ms()
        # Speculatively keep per-row diagnostics aligned with the
        # buffer so visible squiggles stay attached to their code
        # while we wait for the LSP refresh roundtrip. Inline edits
        # are a no-op (column-staleness only); line inserts/deletes
        # shift below-edit diagnostics by the line delta. See
        # ``_adjust_diagnostics`` for the exact semantics.
        var current_lines = self.buffer.line_count()
        var line_delta = current_lines - self._last_known_line_count
        self._adjust_diagnostics(row, line_delta)
        self._last_known_line_count = current_lines

    def _buffer_edited(mut self, row: Int, max_row: Int = -1):
        """An edit changed the buffer from ``row`` (to ``max_row``): mark
        it modified and note the rows for re-tokenizing (``_mark_highlight_dirty``).
        ``_restore`` is the one edit that doesn't come through here — it can
        land back on the saved bytes."""
        self.dirty = True
        self._mark_highlight_dirty(row, max_row)

    def refresh_highlights(mut self):
        """Mark highlights dirty so the next ``flush_highlights``
        call (driven by the render path) re-tokenizes. Use this
        when the host changes the buffer through a path that
        bypassed the normal edit-handlers — setting ``file_path``
        directly is the canonical example.

        We *don't* tokenize inline here: the actual work needs the
        shared ``GrammarRegistry`` which lives at the layer above.
        Callers that need a synchronous refresh in test code can
        call ``flush_highlights(local_registry)`` instead.
        """
        self._mark_highlight_dirty(0)

    # --- undo / redo ------------------------------------------------------

    def _snapshot(self) -> EditorSnapshot:
        return EditorSnapshot(
            self.buffer.lines.copy(),
            self.selections.copy(),
            self.buffer.marks.copy(),
        )

    def _push_undo(mut self):
        """Record the current state on the undo stack and clear redo.

        Call this *before* applying a mutation so ``undo`` rewinds to the
        pre-edit state. Any new edit invalidates the redo branch — that's
        the standard linear-history model and matches what users expect
        from a Turbo-Vision-era editor.
        """
        _history_push(self._undo_stack, self._snapshot())
        self._trim_undo_stack()
        self._redo_stack = List[EditorSnapshot]()
        # Pushing a snapshot ends any typing run that was in flight. The
        # printable-insert path explicitly re-sets the flag after this
        # call when it wants the new char to anchor a fresh group.
        self._typing_active = False

    def _trim_undo_stack(mut self):
        """Drop the oldest history until it fits both caps.

        Two caps, because the entry count alone doesn't bound memory:
        an edit that rewrites the whole buffer leaves a whole-buffer
        entry, so a stack of those costs ``entries x file size`` (see
        ``_UNDO_STACK_BYTE_BUDGET``).

        Dropping from the front is ``pop(0)`` — O(n) in *element moves*,
        with n at most a few hundred. The rebuild-a-tail-slice this
        replaced deep-copied every surviving snapshot instead, so once
        the stack was full each keystroke paid an O(500 x file size)
        memcpy and briefly doubled the peak.
        """
        var total = 0
        for ref snapshot in self._undo_stack:
            total += snapshot.byte_size
        while len(self._undo_stack) > _UNDO_STACK_LIMIT or (
            total > _UNDO_STACK_BYTE_BUDGET
            and len(self._undo_stack) > _UNDO_STACK_MIN_ENTRIES
        ):
            total -= self._undo_stack[0].byte_size
            _ = self._undo_stack.pop(0)

    def undo_bytes(self) -> Int:
        """Bytes of text the undo and redo history hold, as the byte
        budgets count them (``EditorSnapshot.byte_size``)."""
        var total = 0
        for ref snapshot in self._undo_stack:
            total += snapshot.byte_size
        for ref snapshot in self._redo_stack:
            total += snapshot.byte_size
        return total

    def shed_undo(mut self, want: Int) -> Int:
        """Drop history, oldest first, until ``want`` bytes are gone or
        only the newest ``_UNDO_STACK_MIN_ENTRIES`` steps of each stack
        are left; the bytes dropped. For ``Desktop``'s budget across all
        of its editors, which this editor's own caps know nothing of.

        The far end of each stack goes: the oldest undo steps, then the
        redo steps furthest from where the buffer is now. An entry is a
        delta against the one above it, so the bottom one can always go."""
        var freed = 0
        while freed < want and len(self._undo_stack) > _UNDO_STACK_MIN_ENTRIES:
            freed += self._undo_stack[0].byte_size
            _ = self._undo_stack.pop(0)
        while freed < want and len(self._redo_stack) > _UNDO_STACK_MIN_ENTRIES:
            freed += self._redo_stack[0].byte_size
            _ = self._redo_stack.pop(0)
        return freed

    def _restore(mut self, var snap: EditorSnapshot):
        # ``undo`` / ``redo`` popped ``snap`` and are done with it: take its
        # lines rather than copying the whole buffer once more.
        var lines = List[String]()
        swap(lines, snap.lines)
        self.buffer.replace_lines(lines^, snap.marks)
        swap(self.selections, snap.selections)
        # Reset the primary's ``desired_col`` from the restored cursor
        # position so vertical movement after the undo lands where the
        # user expects. The snapshot already carries each caret's
        # remembered desired_col, but a buffer rewind can leave it
        # pointing at a column that no longer exists on that row.
        self.selections[0].desired_col = utf8_cell_of_byte(
            self.buffer.line(self.selections[0].row),
            self.selections[0].col,
        )
        # A restore is the one mutation that can land the buffer back on
        # the last-saved bytes, and that state is genuinely unmodified.
        # Raising ``dirty`` unconditionally there made focus-out autosave
        # rewrite a byte-identical file — bumping its mtime and re-running
        # the on-save formatters for an edit the user had taken back — and
        # left the modified marker up with nothing to save. So compare
        # what a save would write against the baseline instead of assuming
        # every restore is a change. The extra serialization is noise
        # against what ``_restore`` already costs: it copies every line.
        self.dirty = not self.matches_disk_baseline()
        # Which rows differ is ``replace_lines``' to say (it compared the
        # two line lists, and the buffer's edit span has the result), so
        # the tokenizer redoes those rather than the whole file.
        self._buffer_changed(0)
        # Undo/redo restores wholesale buffer state; speculative
        # shift can't make sense of the jump, so clear and let the
        # LSP refresh repopulate from the restored text.
        self.clear_diagnostics()
        self._last_known_line_count = self.buffer.line_count()
        # Undo/redo lands on a saved state; the next typing should start a
        # new group rather than extend whatever was running before.
        self._typing_active = False

    # --- multi-cursor helpers --------------------------------------------
    #
    # ``selections`` is the only storage. ``selections[0]`` is the primary
    # caret (what external callers think of as "the cursor"). The
    # ``has_extra_carets`` / ``caret_count`` helpers below are cheap
    # questions on the list's length; ``_install_carets`` sorts and
    # deduplicates the list on every mutation so subsequent reads see a
    # canonical order.

    def has_extra_carets(self) -> Bool:
        return len(self.selections) > 1

    def caret_count(self) -> Int:
        return len(self.selections)

    def primary_caret(self) -> Caret:
        return self.selections[0]

    def _apply_caret(mut self, caret: Caret):
        self.selections[0] = caret

    def clear_extra_carets(mut self):
        """Drop every extra caret. The primary keeps its position and
        selection. Called on plain mouse click, on collapsing
        operations (Enter, cut, comment toggle, …), and from the
        host when the user presses Esc with no modal open."""
        if len(self.selections) > 1:
            var only_primary = List[Caret]()
            only_primary.append(self.selections[0])
            self.selections = only_primary^

    def _typing_key_edit(
        mut self, kind: Int, was_typing: Bool, previous_kind: Int,
        previous_ms: Int, pre_dirty_row: Int, text: String = String(""),
    ):
        """One single-caret keystroke edit of ``kind`` — ``_RUN_INSERT``
        (type ``text``), ``_RUN_BACKSPACE`` or ``_RUN_DELETE`` — with a
        selection or extra carets collapsed first.

        A run of plain keystrokes of the same kind (no selection, no
        extras, within ``_TYPING_DEBOUNCE_MS`` of the last) is one undo
        step; anything else pushes one, unless there is nothing to change
        (Backspace at the very start, Delete at the very end). Typed text
        replacing a selection starts a run too, so the characters after it
        join its undo step; a deleted selection doesn't."""
        var plain = not self.has_extra_carets() and not self.has_selection()
        var now = monotonic_ms()
        var row = self.selections[0].row
        var col = self.selections[0].col
        var can_edit = True
        if kind == _RUN_BACKSPACE:
            can_edit = col > 0 or row > 0
        elif kind == _RUN_DELETE:
            can_edit = col < self.buffer.line_length(row) \
                or row + 1 < self.buffer.line_count()
        var extend_run = plain and was_typing and previous_kind == kind \
            and now - previous_ms <= _TYPING_DEBOUNCE_MS
        if not extend_run and (not plain or can_edit):
            self._push_undo()
        self.clear_extra_carets()
        var replaced = self.has_selection()
        if replaced:
            self._delete_selection()
        if kind == _RUN_INSERT:
            # Cursor columns are byte offsets into the line, so advance by
            # the inserted text's UTF-8 byte length — not a bare +1: å/ä/ö
            # are 2 bytes, and a +1 left the cursor mid-codepoint.
            row = self.selections[0].row
            col = self.selections[0].col
            self.buffer.insert(row, col, text)
            self.move_to(row, col + len(text.as_bytes()), False)
        elif replaced:
            pass
        elif kind == _RUN_BACKSPACE:
            var p = self.buffer.delete_before(row, col)
            self.move_to(p[0], p[1], False)
        else:
            self.buffer.delete_at(row, col)
        if plain or kind == _RUN_INSERT:
            self._typing_active = True
            self._typing_last_ms = now
            self._typing_kind = kind
        self._buffer_edited(pre_dirty_row)

    def _collapse_extras_with_undo(mut self):
        """When extras are present, push an undo snapshot capturing
        them and then drop them — so undo restores the multi-caret
        state. Used by ops that don't generalize to multi-caret
        (Enter, cut, comment toggle, …): each falls through
        to the original single-caret code paths after this call,
        and those may push their own further undo steps. The user
        then walks back through both via repeated undo."""
        if self.has_extra_carets():
            self._push_undo()
            self.clear_extra_carets()

    def _all_carets_asc(self) -> List[Caret]:
        """Return ``selections`` sorted ascending by ``(row, col)``.
        ``_install_carets`` keeps the list canonically ordered, so in
        the steady state this is just a defensive copy. Used by every
        multi-caret iteration; the insertion sort below is a no-op
        when the list is already sorted."""
        var out = List[Caret]()
        for ref selection in self.selections:
            out.append(selection)
        _sort_carets(out, False)
        return out^

    def _install_carets(mut self, var carets: List[Caret]):
        """Write a fresh caret list into ``selections`` after deduping
        identical-position carets and merging carets whose selection
        ranges touch or overlap.

        Two passes:
          1. Sort by ``(row, col)`` and collapse runs at the same
             cursor position — what the user expects when ten carets
             all run ``Home`` and end up on top of each other. Ties
             keep the entry with the longer selection span.
          2. Sort by selection-range start and absorb each caret into
             its predecessor whenever the ranges touch or overlap.
             Two carets whose Shift+arrow ranges grew into each other
             become a single caret carrying the union — same UX as
             VS Code / Sublime, and the canonical fix for the "two
             overlapping selection rectangles" visual.

        Pre-condition: ``carets`` is non-empty. ``selections`` always
        carries at least the primary caret; passing an empty list
        here would break the rest of the editor's assumptions."""
        if len(carets) == 0:
            return
        # Every caret on a real row, on a character start: one outside the
        # buffer aborts the next edit.
        var last_row = self.buffer.line_count() - 1
        for ref caret in carets:
            caret.row = min(max(caret.row, 0), last_row)
            caret.col = utf8_floor(self.buffer.lines[caret.row], caret.col)
            caret.anchor_row = min(max(caret.anchor_row, 0), last_row)
            caret.anchor_col = utf8_floor(
                self.buffer.lines[caret.anchor_row], caret.anchor_col,
            )
        # Sort ascending by (row, col).
        _sort_carets(carets, False)
        # Dedupe: collapse runs of carets at the same (row, col).
        var unique = List[Caret]()
        for ref c in carets:
            if len(unique) > 0:
                var previous = unique[len(unique) - 1]
                if previous.row == c.row and previous.col == c.col:
                    # Keep whichever has the larger selection span;
                    # equal-span ties break in favor of the existing
                    # entry (insertion order = ``carets`` order).
                    var previous_span = _caret_anchor_span(previous)
                    var current_span = _caret_anchor_span(c)
                    if current_span > previous_span:
                        unique[len(unique) - 1] = c
                    continue
            unique.append(c)
        # Selection-range merge pass.
        if len(unique) > 1:
            var by_range = List[Caret]()
            for ref caret in unique:
                by_range.append(caret)
            _sort_carets(by_range, True)
            var merged = List[Caret]()
            merged.append(by_range[0])
            for edit_index in range(1, len(by_range)):
                var previous = merged[len(merged) - 1]
                var current = by_range[edit_index]
                var m = _try_merge_carets(previous, current, self.buffer)
                if m:
                    merged[len(merged) - 1] = m.value()
                else:
                    merged.append(current)
            # Re-sort by cursor (row, col) so the primary slot is the
            # topmost caret, matching the rest of the editor.
            _sort_carets(merged, False)
            unique = merged^
        self.selections = unique^

    def _add_caret(mut self, caret: Caret):
        """Append a caret and renormalize. Public-facing convenience for
        the host (Alt+click, Ctrl+Alt+Up/Down, …)."""
        var all_c = self._all_carets_asc()
        all_c.append(caret)
        self._install_carets(all_c^)

    def add_caret_above(mut self):
        """Stamp a new caret one row above the topmost existing caret,
        column-cell-aligned to the primary caret's ``desired_col``. Bound
        to Ctrl+Alt+Up. No-op when the topmost caret is already on row 0
        — there's nowhere above to stamp."""
        var all_c = self._all_carets_asc()
        self._add_caret_at_row(all_c[0].row - 1)

    def add_caret_below(mut self):
        """Stamp a new caret one row below the bottommost existing caret.
        Bound to Ctrl+Alt+Down. No-op when there's no row below."""
        var all_c = self._all_carets_asc()
        self._add_caret_at_row(all_c[len(all_c) - 1].row + 1)

    def _add_caret_at_row(mut self, row: Int):
        """A caret on ``row`` at the primary caret's remembered column; a
        no-op off the buffer."""
        if row < 0 or row >= self.buffer.line_count():
            return
        var desired_col = self.selections[0].desired_col
        var next_col = utf8_byte_of_cell(self.buffer.line(row), desired_col)
        self._add_caret(Caret(row, next_col, desired_col, row, next_col))

    def _all_carets_inline_safe(
        self, op: Int,
    ) -> Bool:
        """``op``: ``_RUN_INSERT``, ``_RUN_BACKSPACE`` or ``_RUN_DELETE``.
        Returns True iff no caret would cross a row boundary and at least
        one has something to do; a bare caret that can't backspace /
        delete (row start / end) is skipped. A *same-row* selection on a caret
        satisfies the boundary check for backspace / delete — the
        selection itself is what gets deleted, so no neighboring
        character has to be touched. A cross-row selection on any
        caret still forces a fallback to the single-caret path,
        because deleting it would shift the row numbers of every
        caret below.

        Used by the keystroke handler to decide whether to take the
        multi-caret fast path or to collapse extras first."""
        var carets = self._all_carets_asc()
        var any_acts = op == _RUN_INSERT
        for ref caret in carets:
            if caret.row != caret.anchor_row:
                # Cross-row selection — fall back.
                return False
            if caret.col != caret.anchor_col:
                # Same-row selection: the selection is what's edited.
                any_acts = True
                continue
            # A bare caret that can't backspace/delete (col 0 / end of
            # row, e.g. a short row in a block selection) is skipped by
            # ``_multi_edit_inline`` rather than aborting the whole edit.
            if op == _RUN_BACKSPACE and caret.col > 0:
                any_acts = True
            elif op == _RUN_DELETE and caret.col < self.buffer.line_length(caret.row):
                any_acts = True
        return any_acts

    def _all_carets_col0(self) -> Bool:
        """Returns True iff every caret sits at column 0 with no
        selection. This is the pre-condition for the multi-caret
        backspace *join* path (``_multi_join_backward``): each caret
        merges its row into the row above. A caret mid-line or carrying
        a selection means a plain inline delete instead, which the
        ``_all_carets_inline_safe`` fast path already covers."""
        var carets = self._all_carets_asc()
        for ref caret in carets:
            if caret.col != 0 or caret.anchor_col != 0 or caret.row != caret.anchor_row:
                return False
        return True

    def undo(mut self) -> Bool:
        """Roll back the last mutation. Returns False when the stack is empty.

        The caller is responsible for re-scrolling — pass the editor's view
        rect to ``reveal_cursor`` afterwards if you want the cursor on screen.
        """
        if self.read_only:
            return False
        if len(self._undo_stack) == 0:
            return False
        var snap = _history_pop(self._undo_stack)
        _history_push(self._redo_stack, self._snapshot())
        self._restore(snap^)
        return True

    def redo(mut self) -> Bool:
        """Replay the most recently undone mutation. False when nothing to redo."""
        if self.read_only:
            return False
        if len(self._redo_stack) == 0:
            return False
        var snap = _history_pop(self._redo_stack)
        _history_push(self._undo_stack, self._snapshot())
        # Redo pushes onto the undo stack too, so it needs the same trim —
        # otherwise a long undo/redo walk grows past both caps. The redo
        # stack itself needs none: it only ever receives what ``undo``
        # pops off the (already capped) undo stack.
        self._trim_undo_stack()
        self._restore(snap^)
        return True

    def consume_definition_request(mut self) -> Optional[DefinitionRequest]:
        """Return any pending ``DefinitionRequest`` and clear the slot."""
        var request = self.pending_definition
        self.pending_definition = Optional[DefinitionRequest]()
        return request

    def consume_context_menu_request(
        mut self,
    ) -> Optional[EditorContextMenuRequest]:
        """Return any pending ``EditorContextMenuRequest`` and clear it."""
        var request = self.pending_context_menu
        self.pending_context_menu = Optional[EditorContextMenuRequest]()
        return request

    def consume_completion_request(
        mut self, now_ms: Int = 0,
    ) -> Optional[CompletionRequest]:
        """Return any pending ``CompletionRequest`` and clear the slot.

        Set by ``handle_key`` when the user invokes completion (Ctrl+Space
        or the as-you-type auto-trigger). The host forwards to its LSP
        manager and routes the response back via ``set_completions``.

        ``now_ms`` (``monotonic_ms()`` from the host) gates as-you-type
        requests behind ``_COMPLETION_DEBOUNCE_MS``: a request keeps
        getting refreshed in the slot while the user types, and only
        becomes consumable after typing settles. Manual requests
        (Ctrl+Space) bypass the gate. ``now_ms == 0`` (the default) is
        the test escape hatch — tests don't carry monotonic time and
        the debounce check is unrelated to what they verify.
        """
        if not self.pending_completion_request:
            return Optional[CompletionRequest]()
        var request = self.pending_completion_request.value()
        if now_ms != 0 and not request.manual:
            if now_ms - self._completion_request_stamp_ms \
                    < _COMPLETION_DEBOUNCE_MS:
                return Optional[CompletionRequest]()
        self.pending_completion_request = Optional[CompletionRequest]()
        return Optional[CompletionRequest](request)

    def consume_signature_help_request(mut self) -> Optional[HoverRequest]:
        """Return any pending signature-help position (stamped on ``(`` /
        ``,``) and clear the slot."""
        var request = self.pending_signature_help
        self.pending_signature_help = Optional[HoverRequest]()
        return request

    def consume_on_type_request(mut self) -> Optional[HoverRequest]:
        """Return any pending on-type-formatting position (stamped on a
        char/newline insert) and clear the slot. Pair with
        ``on_type_char`` to read which character was typed."""
        var request = self.pending_on_type
        self.pending_on_type = Optional[HoverRequest]()
        return request

    def on_type_char(self) -> String:
        """The character that produced the most recent pending on-type
        request (``\\n`` for Enter). Read after ``consume_on_type_request``;
        stays valid until the next char insert overwrites it."""
        return self.pending_on_type_ch

    def consume_hover_request(
        mut self, now_ms: Int = 0,
    ) -> Optional[HoverRequest]:
        """Return a ``HoverRequest`` once the mouse has dwelled on the
        same word for ``_HOVER_DWELL_MS``. Idempotent per dwell — once
        emitted, subsequent calls return None until the candidate
        position changes (mouse moves to a different word). The host
        forwards to its LSP manager and routes the response back via
        ``set_hover_result``.

        ``now_ms == 0`` is the test escape hatch: tests don't carry
        monotonic time and the dwell check is unrelated to what they
        verify.
        """
        if self._hover_candidate_row < 0 or self._hover_candidate_emitted:
            return Optional[HoverRequest]()
        if now_ms != 0 \
                and now_ms - self._hover_candidate_since_ms < _HOVER_DWELL_MS:
            return Optional[HoverRequest]()
        self._hover_candidate_emitted = True
        return Optional[HoverRequest](HoverRequest(
            self._hover_candidate_row, self._hover_candidate_col,
        ))

    def set_hover_result(
        mut self, row: Int, col: Int, var text: String,
    ):
        """Park an LSP hover response for the next paint pass. Only
        applied when the candidate the host requested for matches the
        word the mouse is currently dwelling on — a late response that
        arrived after the user already moved to a different identifier
        is dropped so it doesn't pop up under the wrong place.

        Empty ``text`` clears any existing result (servers reply with
        ``contents: null`` for symbols they don't recognize).
        """
        if self._hover_candidate_row != row \
                or self._hover_candidate_col != col:
            return
        if len(text.as_bytes()) == 0:
            self._clear_hover_result()
            return
        self._hover_result_text = text^
        self._hover_result_anchor_x = self._hover_candidate_anchor_x
        self._hover_result_anchor_y = self._hover_candidate_anchor_y

    def clear_hover_state(mut self):
        """Drop both the dwell candidate and any displayed result. Called
        when the editor loses focus, on key events, or when the mouse
        leaves the text area — anywhere a stale hover popup would feel
        wrong (e.g. floating over no longer relevant code)."""
        self._hover_candidate_row = -1
        self._hover_candidate_col = -1
        self._hover_candidate_emitted = False
        self._clear_hover_result()

    def _clear_hover_result(mut self):
        """Drop the displayed hover popup (the dwell candidate stays)."""
        self._hover_result_text = String("")

    def consume_completion_cancel(mut self) -> Bool:
        """Return and clear the cancel-pending latch.

        Set by ``close_completion_popup`` whenever the popup is
        dismissed. The host translates a True return into
        ``LspManager.cancel_completion()`` so a late response on a
        previously-issued request doesn't reopen the popup after the
        user has explicitly dismissed it."""
        var pending = self._completion_cancel_pending
        self._completion_cancel_pending = False
        return pending

    def close_completion_popup(mut self):
        """Hide and clear the completion popup. Idempotent.

        Also clears any queued ``pending_completion_request`` and
        latches ``_completion_cancel_pending`` so the host sends
        ``$/cancelRequest`` for any LSP-side request still in flight.
        Without the cancel a late response would call back into
        ``set_completions`` and pop the popup right back open — the
        user dismisses via Esc, sees the popup go away, then it
        reappears 100 ms later. Cheap when nothing is in flight (the
        host's ``cancel_completion`` is a no-op in that case)."""
        self.completion_popup_visible = False
        self.completion_items = List[CompletionItem]()
        self.completion_selected = 0
        self.completion_scroll = 0
        self.completion_is_message = False
        self.pending_completion_request = Optional[CompletionRequest]()
        self._completion_cancel_pending = True

    def set_completions(
        mut self, var items: List[CompletionItem],
        anchor_row: Int, anchor_col: Int,
    ):
        """Park ``items`` on the popup and make it visible.

        ``anchor_row`` / ``anchor_col`` is the start of the identifier
        the completion will replace — usually a few cells left of the
        cursor when the user invoked completion partway through a
        word. Accepting an entry replaces ``[anchor_col, cursor_col)``
        on ``anchor_row`` with the chosen ``insert_text``. Empty
        ``items`` closes the popup (a server response with no matches
        is identical, UX-wise, to dismissing the popup). Hosts that
        want to surface "no matches" to the user (e.g. when the user
        explicitly invoked completion) should call
        ``show_no_completion_message`` instead.
        """
        if len(items) == 0:
            self.close_completion_popup()
            return
        self.completion_items = items^
        self.completion_popup_visible = True
        self.completion_selected = 0
        self.completion_scroll = 0
        self.completion_anchor_row = anchor_row
        self.completion_anchor_col = anchor_col
        self.completion_is_message = False

    def patch_completion_item(
        mut self, index: Int, var extra_edits: List[TextEditEntry], detail: String,
    ):
        """Merge a ``completionItem/resolve`` result into the parked
        item at ``index`` — fill in the auto-import edits and detail the
        server deferred. Marks the item ``resolved`` either way so the
        host's prefetch doesn't ask again. No-op when the popup is a
        message or ``index`` is out of range (the list may have been
        replaced while the resolve was in flight; the host also guards
        by identity, this is the belt-and-braces bound check)."""
        if self.completion_is_message:
            return
        if index < 0 or index >= len(self.completion_items):
            return
        if len(extra_edits) > 0:
            self.completion_items[index].additional_text_edits = extra_edits^
        if len(detail.as_bytes()) > 0:
            self.completion_items[index].detail = detail
        self.completion_items[index].resolved = True

    def show_no_completion_message(
        mut self, anchor_row: Int, anchor_col: Int,
    ):
        """Surface a ``<no completion found>`` popup at the anchor.

        Used by hosts when a user-invoked (Ctrl+Space) completion
        request returned no results — silently doing nothing leaves
        the user wondering whether anything happened. The popup
        renders a single non-acceptable entry; Enter / Tab dismiss
        rather than insert, arrow keys are no-ops."""
        var items = List[CompletionItem]()
        items.append(
            CompletionItem(
                String("<no completion found>"),
                String(""), 0, String(""), String(""),
                False, 0, 0, 0, 0,
                List[TextEditEntry](),
            )
        )
        self.completion_items = items^
        self.completion_popup_visible = True
        self.completion_selected = 0
        self.completion_scroll = 0
        self.completion_anchor_row = anchor_row
        self.completion_anchor_col = anchor_col
        self.completion_is_message = True

    def completion_prefix_start(self) -> Int:
        """Cursor's identifier start col on the current line. Walks
        backward through word codepoints until hitting a non-word char
        or the start of the line. Used to anchor the completion popup
        so accepting an entry replaces what the user already typed."""
        return word_start_before(
            self.buffer.line(self.selections[0].row), self.selections[0].col,
        )

    def _cursor_after_word_codepoint(self) -> Bool:
        """True iff the codepoint immediately to the left of the cursor
        is a word codepoint (letter, digit, or underscore). Used by the
        as-you-type completion auto-trigger to decide whether the
        cursor is still inside an identifier after a backspace."""
        var col = self.selections[0].col
        return word_start_before(self.buffer.line(self.selections[0].row), col) < col

    def _stamp_completion_request(mut self, manual: Bool = False):
        """Stamp ``pending_completion_request`` at the current cursor.
        Shared by Ctrl+Space (``manual=True``) and the as-you-type
        auto-trigger paths. On an auto-trigger an empty response silently
        dismisses the popup rather than showing ``<no completion found>``.

        Also refreshes ``_completion_request_stamp_ms``: while the user
        is typing this keeps resetting and the host's debounced
        ``consume_completion_request`` leaves the slot alone — only
        once typing pauses for ``_COMPLETION_DEBOUNCE_MS`` does the
        host actually forward the request."""
        var start_col = self.completion_prefix_start()
        self.pending_completion_request = Optional[CompletionRequest](
            CompletionRequest(
                self.selections[0].row, self.selections[0].col, start_col, manual,
            ),
        )
        self._completion_request_stamp_ms = monotonic_ms()

    def _apply_buffer_edit_raw(
        mut self, start_row: Int, start_col: Int, end_row: Int, end_col: Int, new_text: String,
    ) -> Tuple[Int, Int, Int, Int]:
        """Apply one LSP ``TextEdit`` at absolute buffer coordinates.

        Replaces the half-open range ``[(start_row, start_col), (end_row, end_col))`` with
        ``new_text`` (which may contain ``\\n`` to introduce new
        lines). Coordinates are clamped to existing buffer extents
        rather than raising — a server occasionally points past EOF
        when the file has been edited mid-flight, and silently
        clamping is less disruptive than dropping the whole edit.

        Returns ``(line_delta, end_row, end_col, suffix_col)``: the net
        line-count change, the clamped end row/col of the replaced span,
        and the byte column the replaced span's tail now sits at. Caller
        feeds these to ``_shift_pos_after_edit`` to relocate cursor /
        anchor — this helper leaves both alone so it composes cleanly
        when applying multiple edits in sequence.
        """
        var n_lines = self.buffer.line_count()
        if n_lines == 0 or start_row < 0:
            return (0, -1, 0, 0)
        var clamped_start_col = start_col
        if start_row >= n_lines:
            # past the last line, as when a server appends to a file
            # without a final newline: the end of the buffer
            return self._apply_buffer_edit_raw(
                n_lines - 1, len(self.buffer.line(n_lines - 1).as_bytes()),
                max(end_row, n_lines - 1), end_col, new_text,
            )
        if clamped_start_col < 0: clamped_start_col = 0
        var s_line = self.buffer.line(start_row)
        var start_length = len(s_line.as_bytes())
        if clamped_start_col > start_length: clamped_start_col = start_length

        var clamped_end_row = end_row
        var clamped_end_col = end_col
        if clamped_end_row < start_row:
            clamped_end_row = start_row
            clamped_end_col = clamped_start_col
        if clamped_end_row >= n_lines:
            clamped_end_row = n_lines - 1
            clamped_end_col = len(self.buffer.line(clamped_end_row).as_bytes())
        var e_line = self.buffer.line(clamped_end_row)
        var end_length = len(e_line.as_bytes())
        if clamped_end_col < 0: clamped_end_col = 0
        if clamped_end_col > end_length: clamped_end_col = end_length
        # A column inside a character (stale, or from a server counting
        # in other units) would split it into invalid UTF-8.
        clamped_start_col = utf8_floor(s_line, clamped_start_col)
        clamped_end_col = utf8_floor(e_line, clamped_end_col)
        if clamped_end_row == start_row and clamped_end_col < clamped_start_col:
            clamped_end_col = clamped_start_col

        # The replaced span's tail lands where the inserted text ends: any
        # cursor that sat at/after the original ``(clamped_end_row, clamped_end_col)`` relocates
        # relative to that column.
        var end = self.buffer.replace_range(start_row, clamped_start_col, clamped_end_row, clamped_end_col, new_text)
        var suffix_col = end[1]
        return (self.buffer.line_count() - n_lines, clamped_end_row, clamped_end_col, suffix_col)

    def _shift_pos_after_edit(
        self, row: Int, col: Int,
        edit_end_row: Int, edit_end_col: Int, line_delta: Int, suffix_col: Int,
    ) -> Tuple[Int, Int]:
        """Map a ``(row, col)`` position from before an
        ``_apply_buffer_edit_raw`` edit to after it.

        Positions strictly below the edit's end row shift by the line
        delta. A position on the end row at or after the edit's end
        column tracks the relocated suffix — so a same-row
        ``additionalTextEdits`` entry before the caret doesn't leave the
        caret stranded at a stale (possibly mid-codepoint) byte offset."""
        if row > edit_end_row:
            return (row + line_delta, col)
        if row == edit_end_row and col >= edit_end_col:
            return (edit_end_row + line_delta, suffix_col + (col - edit_end_col))
        return (row, col)

    def accept_completion(mut self) -> Bool:
        """Apply the currently highlighted completion to the buffer.

        Replaces ``[anchor_col, cursor_col)`` on ``anchor_row`` with the
        selected item's ``insert_text`` and parks the cursor at the end
        of the replacement. Closes the popup. Returns False (no-op)
        when the popup isn't visible, the highlight is out of range,
        or the anchor row no longer matches the cursor row (the user
        clicked away to another row while the popup was up).

        For the ``<no completion found>`` message popup, Enter / Tab
        just dismiss — there is nothing to insert."""
        if not self.completion_popup_visible:
            return False
        if self.completion_is_message:
            self.close_completion_popup()
            return True
        if self.read_only:
            self.close_completion_popup()
            return False
        if self.completion_selected < 0 \
                or self.completion_selected >= len(self.completion_items):
            self.close_completion_popup()
            return False
        if self.completion_anchor_row != self.selections[0].row:
            self.close_completion_popup()
            return False
        var item = self.completion_items[self.completion_selected].copy()
        var pre = self.selections[0].row
        var line = self.buffer.line(self.selections[0].row)
        var length = len(line.as_bytes())
        var start = self.completion_anchor_col
        var end = self.selections[0].col
        if end > length:
            end = length
        # Pick the widest sensible replacement span. Priority:
        # 1. LSP ``textEdit`` range — the server's authoritative answer.
        # 2. Longest typed-prefix overlap with ``insert_text`` — catches
        #    path completions (``reviews/re`` → ``reviews/reviews__tags
        #    .html``) where the word-boundary anchor stops at the ``/``
        #    and would leave a duplicated prefix on the line.
        # 3. Word-boundary anchor (already in ``start``) — the
        #    conservative default.
        # End stays at the cursor so chars typed between request and
        # accept get folded into the replacement rather than left
        # dangling past the inserted text.
        if item.has_range \
                and item.range_start_line == self.selections[0].row \
                and item.range_end_line == self.selections[0].row:
            start = item.range_start_char
        else:
            var overlap = _completion_overlap_start(
                line, end, item.insert_text,
            )
            if overlap < start:
                start = overlap
        if start < 0:
            start = 0
        if end < start:
            end = start
        if start > length:
            start = length
        self._push_undo()
        self._typing_active = False
        # Replace the prefix span. Both ends go to a character boundary
        # (a server range can land inside one, and a multibyte prefix like
        # ``Godkänn`` has to go whole).
        var row = self.selections[0].row
        var ins_end = self.buffer.replace_range(
            row, utf8_floor(line, start), row, utf8_floor(line, end),
            item.insert_text,
        )
        self.move_to(ins_end[0], ins_end[1], False)
        # Apply ``additionalTextEdits`` (typically the auto-import line
        # that pyright/etc. attach to a name-completion). Sort
        # descending by start position so an edit at a lower row /
        # earlier column doesn't shift positions of the edits we still
        # have to apply. Cursor row is then nudged once per edit that
        # lands fully above it — ``insert_text`` rarely contains '\n',
        # but the import edits do (they end with ``\n``), and without
        # the nudge the cursor would float into the wrong row.
        var lowest_row = pre
        var highest_row = pre
        self._apply_edits_description(
            item.additional_text_edits.copy(), lowest_row, highest_row,
        )
        self._buffer_edited(lowest_row, highest_row)
        self.close_completion_popup()
        return True

    def _completion_step(mut self, delta: Int):
        """Move the popup highlight by ``delta`` (clamped). No-op when
        the popup isn't visible or when showing a message popup (the
        sole entry isn't selectable, so arrow keys have nothing to do).
        """
        if not self.completion_popup_visible:
            return
        if self.completion_is_message:
            return
        var length = len(self.completion_items)
        if length == 0:
            return
        var stepped = self.completion_selected + delta
        if stepped < 0:
            stepped = 0
        elif stepped >= length:
            stepped = length - 1
        self.completion_selected = stepped
        # Keep the highlight in view. Popup renders _COMPLETION_POPUP_ROWS
        # rows at a time; scroll the window when the highlight steps
        # outside it.
        if self.completion_selected < self.completion_scroll:
            self.completion_scroll = self.completion_selected
        elif self.completion_selected \
                >= self.completion_scroll + _COMPLETION_POPUP_ROWS:
            self.completion_scroll = (
                self.completion_selected - _COMPLETION_POPUP_ROWS + 1
            )

    def consume_spell_action_request(
        mut self,
    ) -> Optional[SpellActionRequest]:
        """Return any pending ``SpellActionRequest`` and clear the slot.

        Set by ``handle_key`` when the user hits Alt+Enter while the
        cursor sits inside a misspelled-word range. The host opens its
        spell-action popup against the returned row/col span."""
        var request = self.pending_spell_action
        self.pending_spell_action = Optional[SpellActionRequest]()
        return request

    def spell_run_at_cursor(self) -> Optional[SpellActionRequest]:
        """Return the misspelled-word range at the current cursor, or
        ``None`` if the cursor isn't inside one. Treats the trailing
        boundary as inclusive (``col_start <= cursor_col <= col_end``)
        so a cursor parked just past the last letter still finds the
        word — typing usually leaves the cursor there."""
        for spell_highlight_index in range(len(self.spell_highlights)):
            var highlight = self.spell_highlights[spell_highlight_index]
            if highlight.row != self.selections[0].row:
                continue
            if highlight.col_start <= self.selections[0].col \
                    and self.selections[0].col <= highlight.col_end:
                var line = self.buffer.line(highlight.row)
                var bytes = line.as_bytes()
                var lo = highlight.col_start
                var hi = highlight.col_end
                if lo < 0:
                    lo = 0
                if hi > len(bytes):
                    hi = len(bytes)
                if lo >= hi:
                    return Optional[SpellActionRequest]()
                var word = String(
                    StringSpan(unsafe_from_utf8=bytes[lo:hi])
                )
                return Optional[SpellActionRequest](
                    SpellActionRequest(highlight.row, lo, hi, word)
                )
        return Optional[SpellActionRequest]()

    def _best_diagnostic_at(self, row: Int, col: Int) -> Int:
        """Index of the most severe diagnostic covering ``(row, col)``, or
        -1. ``severity`` is the LSP integer (1=Error, …, 4=Hint) — lowest
        wins, so an error squiggle isn't masked by an info hint that
        happens to overlap it. Shared by Alt+Enter, right-click and the
        hover tooltip so they agree on which diagnostic they pick."""
        var best = -1
        for diagnostic_index in range(len(self.diagnostics)):
            if not _diagnostic_covers_byte(self.diagnostics[diagnostic_index], row, col):
                continue
            if best < 0 or self.diagnostics[diagnostic_index].severity \
                    < self.diagnostics[best].severity:
                best = diagnostic_index
        return best

    def _diagnostic_row_index(self, diagnostics: List[Diagnostic]) -> List[Int]:
        """Per buffer row, the most severe diagnostic severity starting on
        it (0 = clean) — what the minimap colors a row by. Empty when no
        row has one."""
        var n_lines = self.buffer.line_count()
        var per_row = List[Int]()
        for ref diagnostic in diagnostics:
            var row = diagnostic.start_row
            var severity = diagnostic.severity
            if row < 0 or row >= n_lines or severity <= 0:
                continue
            # A row per line only once there is something to flag: a
            # server publishes an empty set for every file it has open,
            # and that was 8 bytes a line for each of them, rebuilt on
            # every Enter.
            if len(per_row) == 0:
                per_row = List[Int](length=n_lines, fill=0)
            # Lower numeric value wins (1=Error beats 2=Warning).
            if per_row[row] == 0 or severity < per_row[row]:
                per_row[row] = severity
        return per_row^

    def diagnostic_at_cursor(self) -> Optional[Diagnostic]:
        """Return the most-severe diagnostic whose range covers the
        current cursor position, or ``None`` if the cursor isn't inside
        one. Same hit logic as the right-click squiggle path
        (``_maybe_request_diagnostic_menu``) so Alt+Enter and right-click
        agree on which diagnostic they pick when several overlap on the
        same cell. ``severity`` is the LSP integer (1=Error, …, 4=Hint)
        — lowest wins so an error squiggle isn't masked by an info hint
        that happens to overlap it."""
        var best_index = self._best_diagnostic_at(
            self.selections[0].row, self.selections[0].col,
        )
        if best_index < 0:
            return Optional[Diagnostic]()
        return Optional[Diagnostic](self.diagnostics[best_index])

    def apply_code_action_edits(
        mut self, var file_edits: List[CodeActionFileEdit],
    ) -> Bool:
        """Apply the subset of a LSP ``CodeAction``'s WorkspaceEdit that
        targets *this* editor's file. Returns True iff at least one edit
        was applied.

        Multi-file actions are partially supported: edits for files that
        aren't this editor are silently skipped (the host opens the
        affected files separately and replays this method on each). For
        this file, edits are sorted descending by start position so an
        earlier edit doesn't shift positions of later ones — mirrors the
        ``additionalTextEdits`` path in ``accept_completion``. Cursor is
        nudged for line-count deltas above it so it doesn't float into
        the wrong row when the action inserts e.g. an import line at
        the top of the file."""
        if self.read_only:
            return False
        # By path, not URI: servers encode paths their own ways ("(" as
        # is or %28, %c3 or %C3), and an edit for this file that didn't
        # match was dropped, leaving a rename half done.
        var my_path = realpath_or_self(self.file_path)
        var edits = List[TextEditEntry]()
        for ref file_edit in file_edits:
            if realpath_or_self(uri_to_path(file_edit.uri)) == my_path:
                for ref edit in file_edit.edits:
                    edits.append(edit)
        return self.apply_text_edits(edits^)

    def _apply_edits_description(
        mut self, var edits: List[TextEditEntry], mut lowest_row: Int,
        mut highest_row: Int,
    ):
        """Apply ``edits`` (buffer coordinates) without touching undo.
        They're sorted descending by start first, so applying one never
        shifts the coordinates of those still to come; every caret
        and its anchor are relocated past each edit (by the line delta when
        it ended above them, tracking the relocated tail when it ended on
        their row). ``lowest_row`` / ``highest_row`` are widened to the rows
        touched, for ``_mark_highlight_dirty``.

        Inserts at the same position must come out in array order (LSP),
        so those are applied last first: each lands in front of the one
        applied before it. Reversing before the (stable) sort does that."""
        var m = len(edits)
        edits.reverse()
        stable_sort(
            edits,
            lambda (a, b): a.start_line > b.start_line or (
                a.start_line == b.start_line and a.start_char > b.start_char
            ),
        )
        for edit_index in range(m):
            var ed = edits[edit_index]
            var res = self._apply_buffer_edit_raw(
                ed.start_line, ed.start_char,
                ed.end_line, ed.end_char, ed.new_text,
            )
            for selection_index in range(len(self.selections)):
                var current = self._shift_pos_after_edit(
                    self.selections[selection_index].row, self.selections[selection_index].col,
                    res[1], res[2], res[0], res[3],
                )
                var anchor = self._shift_pos_after_edit(
                    self.selections[selection_index].anchor_row, self.selections[selection_index].anchor_col,
                    res[1], res[2], res[0], res[3],
                )
                self.selections[selection_index].row = current[0]
                self.selections[selection_index].col = current[1]
                self.selections[selection_index].anchor_row = anchor[0]
                self.selections[selection_index].anchor_col = anchor[1]
            if ed.start_line < lowest_row:
                lowest_row = ed.start_line
            if ed.end_line > highest_row:
                highest_row = ed.end_line

    def apply_text_edits(mut self, var edits: List[TextEditEntry]) -> Bool:
        """Apply a flat ``TextEdit[]`` to this buffer. Used by formatting
        (a whole-file ``TextEdit[]``) and by ``apply_code_action_edits``
        after it filters a WorkspaceEdit down to this file. Edits are
        sorted descending by start position so an earlier edit doesn't
        shift positions of later ones; the cursor/anchor are nudged for
        line-count deltas. Returns True iff at least one edit applied."""
        if self.read_only:
            return False
        if len(edits) == 0:
            return False
        self._push_undo()
        self._typing_active = False
        var lowest_row = self.selections[0].row
        # High-water mark: the *highest* row any edit touches. A rename
        # replaces the symbol at several rows in place (no line-count
        # change), so without this the incremental tokenizer early-exits
        # at the topmost edited row — whose post-stack rejoins the cached
        # trajectory immediately — and splices stale highlights over the
        # renamed rows below it. Rows an edit adds or removes the buffer
        # reports itself (``TextBuffer.take_edit_span``), and
        # ``flush_highlights`` takes the more cautious of the two, so the
        # pre-edit ``end_line`` that ``_apply_edits_description`` tracks is enough.
        var highest_row = -1
        var finer = List[TextEditEntry]()
        for edit in edits:
            for f in self._finer_edits(edit):
                finer.append(f)
        self._apply_edits_description(finer^, lowest_row, highest_row)
        # A caret inside a range taken out stays where it was: back into
        # the buffer with it, merged with any it now sits on
        self._install_carets(self.selections.copy())
        self._buffer_edited(lowest_row, highest_row)
        return True

    def _finer_edits(self, e: TextEditEntry) -> List[TextEditEntry]:
        """``e`` as one edit per run of lines it changes, leaving out the
        lines it puts back as they were. Formatters send the whole file to
        change a few lines: applied as is, that takes every bookmark along,
        and the caret off its line."""
        var out = List[TextEditEntry]()
        var line_count = self.buffer.line_count()
        var start_line = e.start_line
        var start_char = e.start_char
        var end_line = e.end_line
        var end_char = e.end_char
        if end_line >= line_count:
            end_line = line_count - 1
            end_char = self.buffer.line_length(end_line)
        if start_line < 0 or start_line > end_line or start_char < 0 or end_char < 0 \
                or start_char > self.buffer.line_length(start_line) \
                or end_char > self.buffer.line_length(end_line) \
                or (start_line == end_line and start_char > end_char) \
                or (start_line == end_line and not "\n" in e.new_text):
            out.append(e)
            return out^
        # Both sides as the pieces between their newlines
        var old = List[String]()
        for r in range(start_line, end_line + 1):
            var line = self.buffer.line(r)
            var a = start_char if r == start_line else 0
            var b = end_char if r == end_line else len(line.as_bytes())
            old.append(byte_slice(line, a, b))
        var new = split_lines(e.new_text)
        var ops = diff_lines(old, new)
        var old_index = 0
        var new_index = 0
        var i0 = -1
        var j0 = -1
        for op_index in range(len(ops) + 1):
            if op_index < len(ops) and ops[op_index].kind != OP_EQUAL:
                if i0 < 0:
                    i0 = old_index
                    j0 = new_index
                if ops[op_index].a_index >= 0:
                    old_index += 1
                else:
                    new_index += 1
                continue
            if i0 >= 0:
                out.append(self._piece_edit(old, new, start_line, start_char, end_line, end_char, i0, old_index, j0, new_index))
                i0 = -1
            old_index += 1
            new_index += 1
        return out^

    def _piece_edit(
        self, old: List[String], new: List[String], start_line: Int, start_char: Int,
        end_line: Int, end_char: Int, i0: Int, i1: Int, j0: Int, j1: Int,
    ) -> TextEditEntry:
        """The edit putting ``new[j0:j1]`` in place of ``old[i0:i1]``, the
        pieces of ``_finer_edits``: each piece but the last ends in a
        newline, so a run reaching the end trades its newline in front."""
        var text = String("")
        if i1 < len(old):
            for new_index in range(j0, j1):
                text += new[new_index] + "\n"
            return TextEditEntry(
                start_line + i0, start_char if i0 == 0 else 0, start_line + i1, start_char if i1 == 0 else 0, text^,
            )
        for new_index in range(j0, j1):
            if new_index > j0:
                text += "\n"
            text += new[new_index]
        if i0 == len(old):
            # only added after the last piece
            return TextEditEntry(end_line, end_char, end_line, end_char, "\n" + text)
        if j0 == j1:
            # only removed up to the end: with the newline before
            var r = start_line + i0 - 1
            var c = len(old[i0 - 1].as_bytes()) + (start_char if i0 == 1 else 0)
            return TextEditEntry(r, c, end_line, end_char, String(""))
        return TextEditEntry(start_line + i0, start_char if i0 == 0 else 0, end_line, end_char, text^)

    def consume_breakpoint_toggle(mut self) -> Optional[Int]:
        """Return any pending gutter-click row and clear the slot."""
        var row = self.pending_breakpoint_toggle
        self.pending_breakpoint_toggle = Optional[Int]()
        return row

    def consume_breakpoint_dialog_request(
        mut self,
    ) -> Optional[GutterMenuRequest]:
        """Return any pending breakpoint-dialog request (the gutter
        menu's Edit Breakpoint row) and clear the slot. The host opens
        the breakpoint-context dialog anchored at the request's screen
        cell."""
        var request = self.pending_breakpoint_dialog
        self.pending_breakpoint_dialog = Optional[GutterMenuRequest]()
        return request

    def consume_gutter_menu(mut self) -> Optional[GutterMenuRequest]:
        """Return any pending gutter right-click and clear the slot."""
        var request = self.pending_gutter_menu
        self.pending_gutter_menu = Optional[GutterMenuRequest]()
        return request

    def consume_git_revert_request(mut self) -> Optional[GitRevertRequest]:
        """Return any pending git revert request and clear the slot.
        Set by ``handle_mouse`` when the user clicks the per-line bar
        in the git-changes column over a row that's actually changed
        from HEAD."""
        var request = self.pending_git_revert^
        self.pending_git_revert = Optional[GitRevertRequest]()
        return request^

    def consume_blame_info_request(mut self) -> Optional[BlameInfoRequest]:
        """Return any pending blame-gutter click and clear the slot. Set by
        ``handle_mouse`` when the user clicks the blame columns over a row
        that has attribution; the host opens the commit-detail popup."""
        var request = self.pending_blame_info^
        self.pending_blame_info = Optional[BlameInfoRequest]()
        return request^

    def consume_test_run_request(mut self) -> Optional[TestRunRequest]:
        """Return any pending gutter run-icon click and clear the slot.
        Set by ``handle_mouse`` when the user clicks the ▶ next to a
        detected test; the host opens the Run/Debug popup from it."""
        var request = self.pending_test_run
        self.pending_test_run = Optional[TestRunRequest]()
        return request

    def set_test_file_globs(mut self, globs: List[String]):
        """Set the pytest ``python_files`` globs (from the host's project
        config) used to decide whether this buffer is a test file. Only
        re-triggers detection on an actual change, so the host can call it
        every frame cheaply — the first call after a project loads flips
        the gutter on without churning on idle frames."""
        if globs != self.test_file_globs:
            self.test_file_globs = globs.copy()
            self._tests_dirty = True

    def consume_diagnostic_menu_request(
        mut self,
    ) -> Optional[DiagnosticMenuRequest]:
        """Return any pending diagnostic-context-menu request and clear
        the slot. Set by ``handle_mouse`` when the user right-clicks a
        diagnostic squiggle in the text area."""
        var request = self.pending_diagnostic_menu
        self.pending_diagnostic_menu = Optional[DiagnosticMenuRequest]()
        return request

    def apply_revert_block(mut self, var block: GitRevertBlock):
        """Replace ``buffer.lines[buf_start:buf_end_excl]`` with
        ``block.head_lines``. Used by the git-gutter revert popup;
        leaves the cursor at the start of the reverted block."""
        if self.read_only:
            return
        var bs = block.buf_start
        var be = block.buf_end_excl
        if bs < 0 or bs > self.buffer.line_count():
            return
        if be < bs:
            return
        if be > self.buffer.line_count():
            be = self.buffer.line_count()
        self._push_undo()
        # Build a new line list with the slice replaced. Doing this as
        # one rebuild keeps the operation atomic for undo and avoids
        # repeated mid-list pops/inserts.
        var new_lines = List[String]()
        for line_index in range(bs):
            new_lines.append(self.buffer.lines[line_index])
        for ref head_line in block.head_lines:
            new_lines.append(head_line)
        for line_index in range(be, self.buffer.line_count()):
            new_lines.append(self.buffer.lines[line_index])
        # An empty buffer still needs to hold one (empty) line so the
        # rest of the editor can index lines[0] safely.
        if len(new_lines) == 0:
            new_lines.append(String(""))
        self.buffer.replace_lines(new_lines^, List[Bool]())
        # One caret, there (``move_to`` clamps): others could be past the
        # end now
        self.clear_extra_carets()
        self.move_to(bs, 0, False)
        self._buffer_edited(bs)

    def _build_revert_request(
        self, view: Rect, target_row: Int, anchor_x: Int, anchor_y: Int,
    ) -> Optional[GitRevertRequest]:
        """Compute the full payload for the git-gutter revert popup at
        ``target_row``: the change block (via the cached HEAD baseline)
        plus the screen geometry the popup needs to paint the old code
        aligned with the new code.

        Empty Optional when there's no HEAD baseline for this file or
        ``target_row`` doesn't fall inside a change block."""
        return self._revert_request(view, target_row, anchor_x, anchor_y, False)

    def _build_deletion_revert_request(
        self, view: Rect, marker_row: Int, anchor_x: Int, anchor_y: Int,
    ) -> Optional[GitRevertRequest]:
        """Payload for the revert popup opened by clicking a ``_`` deletion
        marker. ``marker_row`` is the row the underscore sits on (the row
        above the removed run); the popup previews the deleted HEAD lines
        on the row just below it and offers to restore them.

        Empty Optional when there's no HEAD baseline or no pure deletion
        below ``marker_row``."""
        return self._revert_request(view, marker_row, anchor_x, anchor_y, True)

    def _revert_request(
        self, view: Rect, row: Int, anchor_x: Int, anchor_y: Int,
        deletion: Bool,
    ) -> Optional[GitRevertRequest]:
        if not self._git_head_present:
            return Optional[GitRevertRequest]()
        var block_opt = compute_deletion_revert_block_lines(
            self._git_head_lines, self.buffer.lines, row,
        ) if deletion else compute_revert_block_lines(
            self._git_head_lines, self.buffer.lines, row,
        )
        guard case .some(block) = block_opt else:
            return Optional[GitRevertRequest]()
        var layout = self._layout_lines(view.height(), self._content_width(view))
        # A deletion's preview sits on the row below its marker — exactly
        # where the lines used to live — so it's anchored on the marker
        # row and one row tall.
        var top_row = row if deletion else block.buf_start
        var marker_row = self._screen_row_for(layout, top_row, 0)
        var new_count = 1 if deletion \
            else block.buf_end_excl - block.buf_start
        return Optional[GitRevertRequest](GitRevertRequest(
            row, anchor_x, anchor_y,
            view.a.x + self._total_gutter(),
            (view.a.y + marker_row) if marker_row >= 0 else -1,
            new_count, block.head_lines.copy(), deletion,
        ))

    def _is_change_chunk_start(self, row: Int) -> Bool:
        """Row ``row`` is changed and the row above it isn't."""
        return self.git_change_lines[row] != GIT_CHANGE_NONE \
            and (row == 0 or self.git_change_lines[row - 1] == GIT_CHANGE_NONE)

    def _find_change_chunk_start(self, from_row: Int, direction: Int) -> Int:
        """Buffer row of the start of the next (``direction > 0``) or
        previous (``direction < 0``) contiguous run of changed lines
        relative to ``from_row``. A "chunk start" is a changed row whose
        predecessor is unchanged. Returns -1 when there's no such chunk
        (no wrap-around)."""
        var length = len(self.git_change_lines)
        if length == 0:
            return -1
        if direction > 0:
            for row in range(max(from_row + 1, 0), length):
                if self._is_change_chunk_start(row):
                    return row
            return -1
        for row in range(min(from_row - 1, length - 1), -1, -1):
            if self._is_change_chunk_start(row):
                return row
        return -1

    def goto_change_chunk(
        mut self, direction: Int, view: Rect, popup: Bool = True,
    ) -> Bool:
        """Move the cursor to the start of the next/previous git-change
        chunk and scroll it into view. With ``popup`` (default) it also
        stamps a ``pending_git_revert`` so the host opens the inline-diff
        popup there; ReviewMode passes ``popup=False`` because its own
        change navigation must not spawn a modal that eats the next
        keypress/click. Returns False (no-op) when there's no baseline or
        no further chunk in that direction."""
        if not self._git_has_changes:
            return False
        var target = self._find_change_chunk_start(
            self.selections[0].row, direction,
        )
        if target < 0:
            return False
        self.move_to(target, 0, False)
        # A jump to a change is a deliberate navigation, so park it at the
        # golden-ratio line — same as every other jump-to (see CLAUDE.md).
        self.reveal_cursor(view, golden=True)
        if not popup:
            return True
        var req_opt = self._build_revert_request(view, target, 0, 0)
        if not req_opt:
            return False
        var request = req_opt.value().copy()
        # Anchor fallback at the block's top-left, where it'll actually open.
        request.anchor_x = request.text_x
        request.anchor_y = request.block_top_y if request.block_top_y >= 0 else view.a.y
        self.pending_git_revert = Optional[GitRevertRequest](request^)
        return True

    def goto_change_edge(mut self, direction: Int, view: Rect) -> Bool:
        """Jump to the *first* (``direction > 0``) or *last* change chunk in
        the buffer and golden-center it, without spawning the revert popup.
        Used by ReviewMode when a prev/next-change rolls into an adjacent
        file. Returns False when there are no changes."""
        if not self._git_has_changes:
            return False
        # The first chunk after "row -1", or the last before "row n".
        var target = self._find_change_chunk_start(-1, 1) if direction > 0 \
            else self._find_change_chunk_start(len(self.git_change_lines), -1)
        if target < 0:
            return False
        self.move_to(target, 0, False)
        self.reveal_cursor(view, golden=True)
        return True

    def revert_chunk_at_cursor(mut self) -> Bool:
        """Revert the git-change chunk under the primary caret back to
        HEAD (Cmd+Alt+Z). Returns False when there's no baseline or the
        cursor isn't on a changed line."""
        if self.read_only or not self._git_head_present:
            return False
        var block_opt = compute_revert_block_lines(
            self._git_head_lines, self.buffer.lines, self.selections[0].row,
        )
        if not block_opt:
            return False
        self.apply_revert_block(block_opt.value().copy())
        self.invalidate_git_changes()
        return True

    def consume_merge_regions(mut self) -> List[MergeRegion]:
        """Return the structured merge regions stashed by
        ``check_for_external_change`` on an ``EXT_CHANGE_CONFLICT`` and
        clear the pending flag. The host feeds these to a ``MergeView``
        modal for interactive resolution.
        """
        var r = self.pending_merge_regions.copy()
        self.pending_merge_regions = List[MergeRegion]()
        self.merge_pending = False
        return r^

    def apply_resolved_merge(mut self, var text: String) raises -> Bool:
        """Replace the buffer with the user's resolved merge ``text`` and
        write it to disk in one step (the merge view's "save on finish"
        behavior). Clears any pending-merge state and returns whatever
        ``save`` returns. Snapshots undo first so a stray resolution is
        recoverable with Ctrl+Z."""
        self._push_undo()
        self._swap_in_lines(_split_buffer_lines(text))
        self._recompute_big_buffer()
        self.clear_diagnostics()
        self._last_known_line_count = self.buffer.line_count()
        self._clamp_cursor_after_reload()
        self.merge_pending = False
        self.pending_merge_regions = List[MergeRegion]()
        self.disk_conflict = False
        self.disk_baseline = self._conflict_disk_text^
        self._conflict_disk_text = String("")
        self.refresh_highlights()
        return self.save()

    def check_for_external_change(mut self) raises -> ExtChange:
        """Re-stat the backing file and react to any out-of-band write.

        Returns one of the ``EXT_CHANGE_*`` codes:

        * ``EXT_CHANGE_NONE`` — no change detected.
        * ``EXT_CHANGE_RELOADED`` — buffer was clean; loaded the new
          on-disk content verbatim.
        * ``EXT_CHANGE_MERGED`` — buffer was dirty; 3-way merge against
          ``disk_baseline`` produced a clean result and was applied.
        * ``EXT_CHANGE_CONFLICT`` — buffer was dirty; merge produced
          conflicts. The buffer is left untouched; the structured merge
          regions are stashed in ``pending_merge_regions`` (with
          ``merge_pending`` set) for the host to resolve interactively
          via ``consume_merge_regions`` + a ``MergeView`` modal.
        * ``EXT_CHANGE_UNREADABLE`` — the file changed but can't be read;
          nothing changes, and the next check tries again.

        The stat info is updated on every return but ``NONE`` and
        ``UNREADABLE`` so the next
        tick won't re-trigger on the same write. ``disk_baseline`` is
        updated on reload and clean merge, but deliberately left at the
        previous content on a conflict so the stashed regions stay valid
        until the user resolves the merge.
        """
        if len(self.file_path.as_bytes()) == 0:
            return EXT_CHANGE_NONE
        # Review-hosted editors show a *pinned snapshot* (a commit / index
        # blob, or the worktree file frozen behind static phantom diff
        # rows), with ``file_path`` set only for LSP / file identity — not
        # as a live mirror of disk. The transient blob buffer is created
        # without stat info, so the first sweep would otherwise see a
        # spurious "external change" and clean-reload the on-disk file over
        # the snapshot, dropping the changes the review is meant to show.
        if self.review_mode:
            return EXT_CHANGE_NONE
        var info = stat_file(self.file_path)
        if not info.ok:
            return EXT_CHANGE_NONE
        # Size + mtime to the nanosecond: ``st_mtime`` alone is 1 s
        # granularity, which misses a same-size rewrite within the second
        # — exactly what flipping between two branches produces.
        if info.same_content_stamp(self.disk_stat):
            return EXT_CHANGE_NONE
        return self._reconcile_with_disk(info)

    def restore_unsaved(mut self, text: String, base: String) raises:
        """Put back edits that couldn't be saved before the last quit (a
        draft): ``text``, made against ``base``, over the file as just
        loaded, as an undo step. When the file changed on disk since
        ``base``, the two merge as any change made on disk under unsaved
        edits does — a conflict goes to the merge view."""
        var lines = _split_buffer_lines(text)
        if lines == self.buffer.lines:
            return
        var on_disk = self.disk_baseline
        self._push_undo()
        self._swap_in_lines(lines^)
        self._after_buffer_swap()
        self.dirty = True
        if base != on_disk and len(self.file_path.as_bytes()) > 0:
            var info = stat_file(self.file_path)
            if info.ok:
                self.disk_baseline = base
                _ = self._reconcile_with_disk(info)

    def _reconcile_with_disk(mut self, info: FileInfo) raises -> ExtChange:
        """Bring the buffer up to date with the on-disk file whose stat is
        ``info``: reload when clean, 3-way merge when dirty. Returns the
        ``EXT_CHANGE_*`` outcome; see ``check_for_external_change``."""
        var text: String
        try:
            text = read_existing_file(self.file_path)
        except:
            # Taking it as empty would reload a clean buffer as empty.
            return EXT_CHANGE_UNREADABLE
        if not self.dirty:
            # Clean reload: buffer matches the previous baseline, just
            # adopt the new bytes.
            var baseline = text
            var lines = _split_buffer_lines(text)
            if lines != self.buffer.lines:
                # An undo step of its own: otherwise the next undo goes
                # back past it to the text before the last edit, and the
                # changes made on disk are gone at the next save.
                self._push_undo()
            self._swap_in_lines(lines^)
            self._recompute_big_buffer()
            self.disk_baseline = baseline^
            self._adopt_stat(info)
            self._clear_disk_conflict()
            self._after_buffer_swap()
            return EXT_CHANGE_RELOADED
        # Dirty: 3-way merge against the previous on-disk content.
        var base_lines = _split_buffer_lines(self.disk_baseline)
        var ours_lines = self.buffer.lines.copy()
        var theirs_lines = _split_buffer_lines(text)
        var regions = diff3_regions(base_lines, ours_lines, theirs_lines)
        var conflicts = 0
        for ref region in regions:
            if region.is_conflict():
                conflicts += 1
        if conflicts > 0:
            # Conflicting merge: leave the buffer and ``disk_baseline``
            # untouched — the user's local edits stay exactly as they
            # are. Stash the structured regions for the host to resolve
            # interactively in a ``MergeView`` and advance the stat so
            # the next tick doesn't re-fire on the same write. Keeping
            # ``disk_baseline`` at the previous on-disk content means the
            # stashed regions stay valid until the user resolves them.
            self.pending_merge_regions = regions^
            self.merge_pending = True
            self.disk_conflict = True
            self._conflict_disk_text = text^
            self._adopt_stat(info)
            return EXT_CHANGE_CONFLICT
        # Clean merge: every region is STABLE, so concatenating them
        # yields the merged buffer (identical to the no-conflict output
        # of a marker-style diff3).
        var merged = List[String]()
        for ref region in regions:
            if case .stable(ref lines) = region:
                merged.extend(lines.copy())
        # Snapshot for undo before mutating — gives the user a single
        # Ctrl+Z to back out of the merge if they don't like it.
        self._push_undo()
        self._swap_in_lines(merged^)
        self.disk_baseline = text^
        self._adopt_stat(info)
        self._clear_disk_conflict()
        # Clean merge: dirty iff the merged buffer differs from what's
        # currently on disk. (Equal happens when ``theirs`` already
        # contained all of our local edits.)
        self.dirty = self.buffer.lines != theirs_lines
        self._after_buffer_swap()
        return EXT_CHANGE_MERGED

    def _clear_disk_conflict(mut self):
        self.disk_conflict = False
        self._conflict_disk_text = String("")

    def _after_buffer_swap(mut self):
        """Bookkeeping after a reload or merge replaced the buffer
        wholesale. Speculative diagnostic shifting can't track arbitrary
        content changes, so diagnostics are cleared for the LSP refresh to
        repopulate; highlights are redone; the cursor is pulled back in
        bounds with its selection collapsed."""
        self.clear_diagnostics()
        self._last_known_line_count = self.buffer.line_count()
        self.refresh_highlights()
        self._clamp_cursor_after_reload()

    def _swap_in_lines(mut self, var new_lines: List[String]):
        """Replace the buffer with ``new_lines`` (a reload or merge), the
        bookmarks and carets staying with the lines they were on: a line
        the new text has too takes them along, and a caret on one it
        hasn't goes as far below the last line it has as it was."""
        var ops = diff_lines(self.buffer.lines, new_lines)
        var row_map = List[Int](length=self.buffer.line_count(), fill=-1)
        var marks = List[Bool]()
        if self.buffer.mark_count > 0:
            marks = List[Bool](length=len(new_lines), fill=False)
        for op in ops:
            if op.kind == OP_EQUAL:
                row_map[op.a_index] = op.b_index
                if len(marks) > 0:
                    marks[op.b_index] = self.buffer.is_marked(op.a_index)
        for selection_index in range(len(self.selections)):
            self.selections[selection_index].row = _mapped_row(row_map, self.selections[selection_index].row)
            self.selections[selection_index].anchor_row = _mapped_row(row_map, self.selections[selection_index].anchor_row)
        self.buffer.replace_lines(new_lines^, marks)

    def _clamp_cursor_after_reload(mut self):
        """Pull every caret back inside the new buffer bounds with its
        selection collapsed, and recompute ``desired_col``. Used after a
        reload or merge replaces ``buffer.lines`` so a caret that was past
        the previous EOL doesn't end up dangling: one past the last line
        aborts the next keystroke."""
        for selection_index in range(len(self.selections)):
            self.selections[selection_index].anchor_row = self.selections[selection_index].row
            self.selections[selection_index].anchor_col = self.selections[selection_index].col
        self._install_carets(self.selections.copy())
        for selection_index in range(len(self.selections)):
            self.selections[selection_index].desired_col = utf8_cell_of_byte(
                self.buffer.line(self.selections[selection_index].row), self.selections[selection_index].col,
            )

    # --- saving ------------------------------------------------------------

    def text_snapshot(self) -> String:
        """Concatenate buffer lines with ``\\n`` separators (no trailing
        newline appended — a file that originally ended in ``\\n`` produces
        a trailing empty line in the buffer, which round-trips correctly).
        Used by the LSP layer for didOpen/didChange payloads. Saving uses
        ``_disk_text`` instead so editorconfig transforms (line endings,
        trailing-whitespace trim, final newline) are only applied on disk
        — the LSP server should see the buffer as-is.

        Accumulates into a byte buffer to keep this O(N): ``String +
        String`` allocates a fresh String each call, so the obvious
        loop is O(N²) and a single snapshot of a 10k-line file is
        multi-GB of churn — felt as a perceptible hang on the UI
        thread because the LSP completion path calls this on every
        keystroke.
        """
        var line_count = self.buffer.line_count()
        if line_count == 0:
            return String("")
        # Sized up front: grown by doubling, the buffer left as much again
        # behind in outgrown blocks on every snapshot of a large file.
        var total = line_count
        for row in range(line_count):
            total += len(self.buffer.line(row).as_bytes())
        var buffer = List[UInt8](capacity=total)
        for row in range(line_count):
            if row > 0:
                buffer.append(UInt8(0x0A))
            append_string_bytes(buffer, self.buffer.line(row))
        return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=len(buffer))))

    def lsp_text(mut self) -> String:
        """``text_snapshot`` cached per edit, for the LSP request paths.

        A cursor move fires several requests (selection range, document
        highlight, inlay hints, code lens, …) and each one needs the text
        to pre-flight its didChange. Joining the buffer for every one of
        them was a full copy per request per cursor move; the cache makes
        all but the first after an edit free (a ``String`` copy shares
        its buffer). Keyed on ``change_count``, which every edit bumps
        through ``_buffer_changed`` — so this is only for the live-editing
        paths, never for code that rewrites ``buffer.lines`` directly.
        """
        if self._lsp_text_change_count != self.change_count:
            self._lsp_text = self.text_snapshot()
            self._lsp_text_change_count = self.change_count
        return self._lsp_text

    def _disk_text(self) -> String:
        """Build the byte sequence to write to disk for the current buffer,
        applying any active editorconfig transforms.

        Three editorconfig properties feed in here:

        * ``trim_trailing_whitespace`` — strip trailing spaces/tabs from
          every line.
        * ``insert_final_newline`` — ensure (or forbid) a trailing newline.
          The buffer convention encodes a trailing newline as a final
          empty line, so we add or drop that empty line accordingly.
        * ``end_of_line`` — replaces the line separator (``\\n`` by
          default) with the configured byte sequence.

        When no ``.editorconfig`` was found, ``editorconfig`` is
        default-constructed and this reduces to the same join-with-``\\n``
        behavior that ``text_snapshot`` produces.
        """
        # editorconfig wins when it sets the property; otherwise fall
        # back to the global Settings ▸ Editor default. Both use ``-1``
        # for "unset", so the fallback only fires when neither source
        # has an opinion.
        var trim_setting = self.editorconfig.trim_trailing_whitespace
        if trim_setting < 0:
            trim_setting = self.default_trim_trailing_whitespace
        var trim = trim_setting == 1
        var newline_setting = self.editorconfig.insert_final_newline
        if newline_setting < 0:
            newline_setting = self.default_insert_final_newline
        var sep = self.editorconfig.line_separator()
        var line_count = self.buffer.line_count()
        # ``has_trailing_newline``: by buffer convention, a file that ends
        # in ``\n`` produces a final empty line. Use that as the test.
        var has_trailing_newline = line_count > 0 \
            and len(self.buffer.line(line_count - 1).as_bytes()) == 0
        var emit_count = line_count
        if newline_setting == 1 and not has_trailing_newline:
            # Pretend there's an extra empty line at the end.
            emit_count = line_count + 1
        elif newline_setting == 0 and has_trailing_newline:
            # Drop the trailing empty line.
            emit_count = line_count - 1
        # Accumulate into a byte buffer (same O(N) reason as
        # ``text_snapshot``): ``out = out + line`` reallocates the whole
        # payload per line, which is O(N²) on a large file at save time.
        # Sized up front (trimming only shortens a line), for the same
        # reason as in ``text_snapshot``.
        var total = 0
        var sep_n = len(sep.as_bytes())
        for row in range(line_count):
            total += len(self.buffer.line(row).as_bytes()) + sep_n
        var buffer = List[UInt8](capacity=total + sep_n)
        for row in range(emit_count):
            var line: String
            if row < line_count:
                line = self.buffer.line(row)
            else:
                line = String("")
            if trim:
                line = _rtrim(line)
            if row > 0:
                append_string_bytes(buffer, sep)
            append_string_bytes(buffer, line)
        return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=len(buffer))))

    def matches_disk_baseline(self) -> Bool:
        """True when a ``save`` right now would write exactly the bytes
        already recorded in ``disk_baseline`` — i.e. the buffer is back
        on the last-saved (or as-loaded) content.

        One asymmetry worth knowing: for a *loaded* file whose content
        needs trimming or a final newline, ``disk_baseline`` holds the
        raw file while ``_disk_text`` holds the normalized form, so such
        a buffer reads as modified even with no edits. That's the
        conservative direction — a save really would change the file.
        """
        return self._disk_text() == self.disk_baseline

    def save(mut self) raises -> Bool:
        """Write the buffer back to ``file_path``. Returns False if the
        editor has no backing path (caller should trigger Save As), the
        write fails, or the file on disk holds changes the buffer hasn't
        merged yet (see below).

        **Never writes over a change it hasn't seen.** Outside writes are
        normally picked up by the per-frame ``check_for_external_change``
        poll, but a save can land between such a write and the next poll
        — and since a save adopts the new stat, the other write would
        then be lost without a trace. So the file is re-stat'ed first,
        and a change is merged in exactly as the poll would: a clean merge
        is applied and the merged buffer written, a conflict stashes the
        regions for the host's ``MergeView`` and nothing is written.

        The same goes while ``disk_conflict`` is set (a merge view is open
        or was cancelled): the merge is re-run against the current disk,
        and the save only goes ahead once it comes out clean.
        """
        if len(self.file_path.as_bytes()) == 0:
            return False
        if self.merge_pending:
            # Regions already stashed for the host; resolving them is the
            # only way forward.
            return False
        # Read-only review buffers don't track the file's stat (see
        # ``check_for_external_change``), so there's nothing to compare. An
        # editable one is the file itself, loaded with its stat: written
        # unchecked, it went over whatever was saved to it meanwhile.
        if not (self.review_mode and self.read_only):
            var info = stat_file(self.file_path)
            if info.ok and (
                self.disk_conflict
                or not info.same_content_stamp(self.disk_stat)
            ):
                var status = self._reconcile_with_disk(info)
                if status == EXT_CHANGE_CONFLICT \
                        or status == EXT_CHANGE_UNREADABLE:
                    # Writing would lose a change we couldn't read.
                    return False
                if status == EXT_CHANGE_RELOADED:
                    # The buffer was clean: it now *is* the disk content,
                    # so there's nothing of ours left to write.
                    return True
        var disk = self._disk_text()
        var stamp = write_file_stamped(self.file_path, disk)
        if not stamp.ok:
            return False
        self._adopt_written(disk^, stamp)
        return True

    def _adopt_written(mut self, var disk: String, stamp: FileInfo):
        """After writing ``disk`` to ``file_path``: record the stat of the
        file we wrote (``write_file_stamped``'s, taken before the rename,
        so a later write by someone else still reads as a change), adopt
        the bytes as the new merge base, and go clean."""
        self._adopt_stat(stamp)
        self.disk_baseline = disk^
        self.dirty = False
        self._clear_disk_conflict()

    def save_as(mut self, var path: String) raises -> Bool:
        """Write the buffer to ``path`` and adopt it as the new backing file.

        Resolves editorconfig for the destination *before* writing so disk
        transforms (line endings, trailing-whitespace trim, final newline)
        reflect the new path. If the write fails the previous backing path
        and editorconfig are restored — observable state matches the
        original "noop on failure" contract.
        """
        var previous_path = self.file_path
        var previous_config = self.editorconfig
        self.editorconfig = load_editorconfig_for_path(path)
        self.file_path = path^
        var disk = self._disk_text()
        var stamp = write_file_stamped(self.file_path, disk)
        if not stamp.ok:
            self.file_path = previous_path^
            self.editorconfig = previous_config^
            return False
        self._adopt_written(disk^, stamp)
        # Extension may have changed (e.g., ``.txt`` → ``.mojo``): the cached
        # tokenizer state belongs to the old grammar, so retokenize from
        # scratch, and rescan the test gutter under the new language.
        self.invalidate_highlight_cache()
        self._tests_dirty = True
        return True

    def replace_all(
        mut self, find: String, replacement: String,
        opts: SearchOptions = default_search_options(),
    ) -> Int:
        """Replace every occurrence of ``find`` with ``replacement`` in the
        buffer. Returns the number of replacements; sets ``dirty`` if > 0.
        Does not move the cursor (caller may want to clamp it).

        The undo step is pushed when the first match is found, so a bulk
        replace that finds nothing leaves the undo and redo history alone.
        No-op when the editor is read-only.

        ``opts`` honors the Cc / W / .* search-mode flags; matching runs
        through ``LineSearcher``, which takes the branchless SIMD byte
        scan per line where that's equivalent to libonig and the regex
        where it isn't. Replacement is always literal (no ``$1``
        backrefs) — that's a deliberate scope limit, not a bug."""
        if self.read_only:
            return 0
        if len(find.as_bytes()) == 0:
            return 0
        var searcher = self._search_cache.get(find, opts)
        if not searcher.usable():
            return 0
        var count = 0
        var replacement_length = len(replacement.as_bytes())
        for row in range(self.buffer.line_count()):
            var m = searcher.search(self.buffer.lines[row], 0)
            if not m:
                continue
            if count == 0:
                self._push_undo()
            var line = self.buffer.lines[row]
            var bytes = line.as_bytes()
            var h = len(bytes)
            var rebuilt = String()
            rebuilt.reserve_bytes(h + replacement_length)
            var seg_start = 0
            while m:
                var found = m.value()
                if found.start > seg_start:
                    rebuilt += StringSpan(unsafe_from_utf8=bytes[seg_start:found.start])
                rebuilt += replacement
                count += 1
                var pos: Int
                if found.end == found.start:
                    # Zero-width match (regex mode only): advance one
                    # character so the loop can't spin forever.
                    seg_start = found.start
                    pos = past_empty_match(bytes, found.start)
                else:
                    seg_start = found.end
                    pos = found.end
                if pos > h:
                    break
                m = searcher.search(line, pos)
            if seg_start < h:
                rebuilt += StringSpan(unsafe_from_utf8=bytes[seg_start:h])
            self.buffer.lines[row] = rebuilt^
        if count > 0:
            # ``replace_all`` may have touched any number of lines;
            # we don't track the lowest, so force a full retokenize.
            self._buffer_edited(0)
            # Clamp the cursor (line lengths may have changed under it).
            var max_row = self.buffer.line_count() - 1
            if self.selections[0].row > max_row: self.selections[0].row = max_row
            var line_length = self.buffer.line_length(self.selections[0].row)
            if self.selections[0].col > line_length: self.selections[0].col = line_length
            self.selections[0].anchor_row = self.selections[0].row
            self.selections[0].anchor_col = self.selections[0].col
        return count

    # --- selection state ---------------------------------------------------

    def has_selection(self) -> Bool:
        return (self.selections[0].row != self.selections[0].anchor_row) \
            or (self.selections[0].col != self.selections[0].anchor_col)

    def selection(self) -> Tuple[Int, Int, Int, Int]:
        """Normalized ``(start_row, start_col, end_row, end_col)`` (start <= end)."""
        return self.selections[0].span()

    def _line_op_range(self) -> Tuple[Int, Int]:
        """Inclusive ``(start_row, end_row)`` for line-level commands like
        Tab/Shift+Tab indent. With no selection both bounds are the cursor's
        row. With a selection that ends at column 0 of a row, that row is
        excluded — matching the visual intuition that the trailing line
        wasn't actually part of the selection."""
        if not self.has_selection():
            return (self.selections[0].row, self.selections[0].row)
        var selection = self.selection()
        var start_row = selection[0]
        var end_row = selection[2]
        var end_col = selection[3]
        if end_row > start_row and end_col == 0:
            end_row -= 1
        return (start_row, end_row)

    def _indent_rows(mut self, start_row: Int, end_row: Int, pre_dirty_row: Int):
        """Prepend one indent unit (per editorconfig) to every row in
        ``[start_row, end_row]``. Cursor and anchor cols on affected rows shift right
        by the inserted byte count so the selection stays anchored to the
        same characters."""
        if end_row < start_row:
            return
        var indent = self.editorconfig.indent_string()
        var indent_n = len(indent.as_bytes())
        if indent_n == 0:
            return
        self._push_undo()
        for row in range(start_row, end_row + 1):
            var joined = indent + self.buffer.lines[row]
            self.buffer.lines[row] = joined^
        if self.selections[0].row >= start_row and self.selections[0].row <= end_row:
            self.selections[0].col += indent_n
        if self.selections[0].anchor_row >= start_row and self.selections[0].anchor_row <= end_row:
            self.selections[0].anchor_col += indent_n
        self.selections[0].desired_col = utf8_cell_of_byte(
            self.buffer.line(self.selections[0].row), self.selections[0].col,
        )
        self._buffer_edited(pre_dirty_row, end_row)

    def _dedent_rows(mut self, start_row: Int, end_row: Int, pre_dirty_row: Int):
        """Remove up to one indent unit of leading whitespace from every
        row in ``[start_row, end_row]``. A leading tab counts as one unit; otherwise
        up to ``effective_indent_size`` leading spaces are removed. Lines
        with no leading whitespace are left alone — and if no row would
        change, the call is a no-op (no undo entry burned)."""
        if end_row < start_row:
            return
        var width = self.editorconfig.effective_indent_size()
        if width < 1:
            width = 4
        var removed = List[Int]()
        var any_change = False
        for row in range(start_row, end_row + 1):
            var line = self.buffer.line(row)
            var bytes = line.as_bytes()
            var length = len(bytes)
            var removed_count = 0
            if length > 0 and bytes[0] == 0x09:  # leading tab
                removed_count = 1
            else:
                while removed_count < width and removed_count < length and bytes[removed_count] == 0x20:  # leading space
                    removed_count += 1
            removed.append(removed_count)
            if removed_count > 0:
                any_change = True
        if not any_change:
            return
        self._push_undo()
        for row in range(start_row, end_row + 1):
            var removed_count = removed[row - start_row]
            if removed_count > 0:
                var line = self.buffer.line(row)
                self.buffer.lines[row] = byte_slice(line, removed_count, len(line.as_bytes()))
        if self.selections[0].row >= start_row and self.selections[0].row <= end_row:
            var removed_at_caret = removed[self.selections[0].row - start_row]
            var next_col = self.selections[0].col - removed_at_caret
            if next_col < 0: next_col = 0
            self.selections[0].col = next_col
        if self.selections[0].anchor_row >= start_row and self.selections[0].anchor_row <= end_row:
            var removed_at_anchor = removed[self.selections[0].anchor_row - start_row]
            var anchor_col = self.selections[0].anchor_col - removed_at_anchor
            if anchor_col < 0: anchor_col = 0
            self.selections[0].anchor_col = anchor_col
        self.selections[0].desired_col = utf8_cell_of_byte(
            self.buffer.line(self.selections[0].row), self.selections[0].col,
        )
        self._buffer_edited(pre_dirty_row, end_row)

    def move_to(mut self, row: Int, col: Int, extend: Bool = False, set_desired_col: Bool = True):
        """Place the cursor at ``(row, col)`` (``col`` is a byte offset, must
        sit on a codepoint boundary).

        ``set_desired_col=True`` (the default) updates ``desired_col`` to the cell
        column of ``col`` — any movement that the user perceives as horizontal
        (click, type, arrow-left/right, Home/End, ...) should use this.
        Vertical-only moves (up/down/PgUp/PgDn) pass ``set_desired_col=False`` so
        the remembered column survives a hop through a short line. The
        cell-column representation is what makes this survive lines whose
        byte and visual widths disagree (multi-byte UTF-8 characters).
        """
        # Safety net: no caret may land inside a collapsed fold. If a
        # target row is hidden (click, word-move, go-to-line, …), snap up
        # to the fold's start line and clamp the column. Skipped entirely
        # when nothing is folded, so normal editing is unchanged.
        # And none outside the buffer or inside a character: a location
        # from a server or the nav history can be stale, and typing there
        # would split the character into invalid UTF-8.
        var trow = min(max(row, 0), self.buffer.line_count() - 1)
        var target_col = utf8_floor(self.buffer.lines[trow], col)
        if len(self.folded_starts) > 0 and self._is_row_hidden(trow):
            trow = self._next_visible_row(trow, False)
            var line_length = self.buffer.line_length(trow)
            if target_col > line_length:
                target_col = line_length
        self.selections[0].row = trow
        self.selections[0].col = target_col
        if set_desired_col:
            self.selections[0].desired_col = utf8_cell_of_byte(self.buffer.line(trow), target_col)
            # A horizontal/positional move ends any vertical streak, so the
            # next up/down re-derives its screen column from here.
            self._vertical_move_streak = False
        if not extend:
            self.selections[0].anchor_row = trow
            self.selections[0].anchor_col = target_col

    # --- view options ------------------------------------------------------

    def _adopt_stat(mut self, info: FileInfo):
        """Record ``info`` as the on-disk state this buffer last matched,
        so ``check_for_external_change`` doesn't flag our own write/load."""
        self.disk_stat = info

    def set_blame(mut self, var lines: List[BlameLine]):
        """Replace the blame attribution list and turn the blame
        gutter on. Pass an empty list to clear the cache (the gutter
        also auto-hides when there's nothing to show)."""
        self.blame_lines = BlameTable.from_lines(lines)
        self.blame_visible = True

    def toggle_blame(mut self):
        """Show / hide the blame gutter. The host loads ``blame_lines``
        on the same tick the user enables it; toggling off doesn't
        discard the cache, so the next toggle-on is instant."""
        self.blame_visible = not self.blame_visible

    def _blame_gutter(self) -> Int:
        """Width of the blame gutter in cells: 8-char short SHA + space
        + author truncated to 14 cells + one trailing separator. Zero
        when blame is hidden or no data has been loaded yet."""
        if not self.blame_visible or len(self.blame_lines) == 0:
            return 0
        return 8 + 1 + 14 + 1

    def set_git_head_text(mut self, var text: String, present: Bool):
        """Cache the file's content at ``HEAD`` for the change-bar
        gutter. ``present=False`` records "no baseline" (file is
        untracked, brand new, or git couldn't resolve the path) — the
        column then renders nothing for this editor.

        Setting the baseline arms ``_git_changes_dirty`` so the next
        paint re-diffs the buffer against it.

        CRLF line endings are normalized away on ingress: the buffer
        strips trailing ``\\r`` from each line at load time, so a raw
        CRLF blob from ``git show`` would otherwise diff against every
        single buffer row (gutter shows ``MODIFIED`` everywhere) and
        ``apply_revert_block`` would splice ``\\r``-laden lines back
        into the buffer.
        """
        self._git_head_lines = _split_lines_sharing(text, self.buffer.lines)
        self._git_head_loaded = True
        self._git_head_present = present
        self._git_changes_dirty = True

    def set_git_changes(mut self, var lines: List[Int]):
        """Replace the per-line change-status cache. The desktop paint
        pass calls this after running the buffer-vs-HEAD diff."""
        self.git_change_lines = lines^
        self._git_changes_dirty = False
        var any_change = False
        for ref git_change_line in self.git_change_lines:
            if git_change_line != GIT_CHANGE_NONE:
                any_change = True
                break
        self._git_has_changes = any_change

    def set_git_deletions(mut self, var deleted: List[Bool]):
        """Replace the per-row pure-deletion markers (the ``_`` gutter
        underscores). The desktop paint pass calls this right after
        ``set_git_changes`` with the matching :func:`diff_buffer_marks`
        output, so both stay length-aligned with the buffer."""
        self.git_deleted_below = deleted^

    def git_head_text(self) -> Optional[String]:
        """Return the cached HEAD content for this file, or empty
        Optional when no baseline has been fetched (file is untracked,
        new, or git isn't reachable). Used by the gutter revert popup
        so it doesn't re-spawn git on every confirmation."""
        if not self._git_head_present:
            return Optional[String]()
        return Optional[String](String("\n").join(self._git_head_lines))

    def invalidate_git_changes(mut self):
        """Drop the cached HEAD baseline and per-line change status.
        The next paint with the toggle on re-fetches HEAD via
        ``git show`` and re-runs the diff. Call this on save / file
        reload so the column reflects the freshly written state — the
        on-disk HEAD blob may itself have changed (commit, checkout)
        between when we cached it and now."""
        self.git_change_lines = List[Int]()
        self.git_deleted_below = List[Bool]()
        self._git_has_changes = False
        self._git_head_lines = List[String]()
        self._git_head_loaded = False
        self._git_head_present = False
        self._git_changes_dirty = True

    def has_uncommitted_changes(self) -> Bool:
        """True if the buffer has unsaved edits or any cached
        line-vs-HEAD diff entry. Used by the tab bar to tint the
        filename. ``git_change_lines`` may be empty (non-git file or
        baseline not yet fetched) — that's not "uncommitted", just
        "unknown", so we report False."""
        return self.dirty or self._git_has_changes

    def _is_wrapping(self) -> Bool:
        """True when any wrapping mode is active (``WRAP_SOFT`` or
        ``WRAP_SMART``). Both reflow vertically and force ``scroll_x = 0``;
        only ``WRAP_NONE`` keeps horizontal scroll."""
        return self.wrap_mode != WRAP_NONE

    def _smart_html_mode(self) -> Bool:
        """Whether ``WRAP_SMART`` breaks HTML structure (a tag one
        attribute per row, a ``;``-separated value — ``style``, an ``on*``
        handler, … — one part per row) rather than bracketed calls. Gated
        to HTML."""
        var ext = extension_of(self.file_path)
        return (
            ext == String("html") or ext == String("htm")
            or ext == String("xhtml")
        )

    def _smart_wrap_supported(self) -> Bool:
        """Whether ``WRAP_SMART`` attempts delimiter breaking for this
        buffer's language. Smart wrap targets python-style / algol-style
        languages that use ``call(arg, arg)`` syntax plus HTML (tags and
        their attributes, ``;``-separated values like ``style``);
        markup, prose, and config formats otherwise fall back to soft wrap.
        Gated by extension so the layout decision is cheap and
        frontend-agnostic."""
        if self._smart_html_mode():
            return True
        var ext = extension_of(self.file_path)
        return (
            ext == String("py") or ext == String("pyi")
            or ext == String("mojo") or ext == String("🔥")
            or ext == String("js") or ext == String("jsx")
            or ext == String("ts") or ext == String("tsx")
            or ext == String("mjs") or ext == String("cjs")
            or ext == String("c") or ext == String("h")
            or ext == String("cpp") or ext == String("cc")
            or ext == String("cxx") or ext == String("hpp")
            or ext == String("hh") or ext == String("hxx")
            or ext == String("rs") or ext == String("go")
            or ext == String("java") or ext == String("kt")
            or ext == String("kts") or ext == String("swift")
            or ext == String("cs") or ext == String("php")
            or ext == String("scala") or ext == String("dart")
            or ext == String("rb") or ext == String("zig")
        )

    def _line_number_gutter(self) -> Int:
        """Width of the line-number gutter in cells, including a trailing
        space. With line numbers off it's the one cell that shows the
        bookmarks, or zero when there are none."""
        if not self.line_numbers:
            return 1 if self.buffer.mark_count > 0 else 0
        var line_count = self.buffer.line_count()
        var digits = 1
        var v = line_count
        while v >= 10:
            v //= 10
            digits += 1
        return digits + 1

    def _git_changes_gutter(self) -> Int:
        """Width of the git-changes gutter in cells (one column for the
        bar, no trailing separator — line-number gutter already gives a
        space, and the blame / text columns abut directly). Zero when
        the toggle is off or no change data has been loaded — non-git
        files produce no column."""
        if not self.git_changes_visible:
            return 0
        if len(self.git_change_lines) == 0:
            return 0
        return 1

    def _test_gutter(self) -> Int:
        """Width of the test run-icon gutter in cells. One column,
        immediately left of the text, shown only when this buffer has
        detected pytest tests (``_recompute_tests`` populated
        ``test_rows``). Sits at the right end of the gutter so it doesn't
        shift the breakpoint / line-number / git / blame columns."""
        if len(self.test_rows) == 0:
            return 0
        return 1

    def _right_gutter(self) -> Int:
        """Width of the right-side gutter in cells. A single column
        reserved on the right edge of the editor for at-a-glance row
        annotations (``_minimap_attr_for_slice``): magenta squares for
        bookmarks, text-colored ones for uncommitted-change lines, cyan for
        spell issues, plus red/yellow/blue/dark-gray for LSP errors /
        warnings / info / hints. Zero when no annotation source is active so
        editors with nothing to show give the full width back to text."""
        if not self.minimap_visible:
            return 0
        if self.buffer.mark_count > 0:
            return 1
        if len(self.git_change_lines) > 0:
            return 1
        if self._has_spell_issues():
            return 1
        if self._has_diagnostic_lines():
            return 1
        return 0

    def _has_spell_issues(self) -> Bool:
        for ref spell_line in self.spell_lines:
            if spell_line:
                return True
        return False

    def _has_diagnostic_lines(self) -> Bool:
        for ref diagnostic_line in self.diagnostic_lines:
            if diagnostic_line != 0:
                return True
        return False

    def _minimap_total_lines(self) -> Int:
        """Largest source length — sets the file-row span the minimap
        projects onto its content_h screen rows. Sources may differ in
        length (e.g. ``git_change_lines`` is empty for non-git files
        even when ``spell_lines`` has entries) so we take the max
        rather than locking to ``buffer.line_count()``."""
        var length = len(self.git_change_lines)
        if len(self.spell_lines) > length:
            length = len(self.spell_lines)
        if len(self.diagnostic_lines) > length:
            length = len(self.diagnostic_lines)
        if self.buffer.mark_count > 0 and self.buffer.line_count() > length:
            length = self.buffer.line_count()
        return length

    def _minimap_buf_range_for_screen_row(
        self, sy: Int, content_h: Int,
    ) -> Tuple[Int, Int]:
        """Map screen row ``sy`` (relative to the editor's view) onto the
        slice of buffer rows the minimap projects onto it. Returns
        ``(start, end)`` with ``start == end`` when the row is past the
        end of the projection. Single source of truth for both painting
        (``_paint_right_gutter``) and hit-testing (hover/click)."""
        var n_lines = self._minimap_total_lines()
        if n_lines == 0:
            return (0, 0)
        var rows = content_h
        if rows < 1:
            rows = 1
        var start: Int
        var end: Int
        if n_lines <= rows:
            start = sy
            end = sy + 1
        else:
            start = (sy * n_lines) // rows
            end = ((sy + 1) * n_lines) // rows
            if end <= start:
                end = start + 1
        if start > n_lines:
            start = n_lines
        if end > n_lines:
            end = n_lines
        return (start, end)

    def _minimap_kind_in_slice(self, start: Int, end: Int) -> Int:
        """Return the priority-winning source kind for the slice.

        Kinds: ``0`` (clean), ``1`` (git change), ``2`` (spell),
        ``3`` (LSP error), ``4`` (LSP warning), ``5`` (LSP info),
        ``6`` (LSP hint), ``7`` (bookmark). Priority order, highest
        first: error → warning → bookmark → git → spell → info → hint.
        Errors and warnings outrank git/spell so a real problem isn't
        hidden behind a 1-character whitespace edit; bookmarks outrank
        the automatic marks because the user put them there to find them
        again; info / hint sit below spell so a 'consider renaming' hint
        doesn't overpower a real misspelling."""
        return self._minimap_first_mark(start, end)[0]

    def _minimap_first_mark(self, start: Int, end: Int) -> Tuple[Int, Int]:
        """``(kind, row)`` of the priority-winning mark in ``[start, end)``
        — the first row carrying the highest-priority kind — or
        ``(0, -1)`` for a clean slice. See ``_minimap_kind_in_slice`` for
        the kinds and their order."""
        # One pass over the slice, keeping the first row of the best rank
        # seen (rank 0 = error ... 6 = hint), instead of a pass per kind.
        var best = 7
        var best_row = -1
        var n_diagnostic = len(self.diagnostic_lines)
        var n_git = len(self.git_change_lines)
        var n_spell = len(self.spell_lines)
        var marks = self.buffer.mark_count > 0
        for li in range(max(start, 0), end):
            var rank = 7
            if li < n_diagnostic:
                var severity = self.diagnostic_lines[li]
                if severity == DIAGNOSTIC_SEVERITY_ERROR:
                    rank = 0
                elif severity == DIAGNOSTIC_SEVERITY_WARNING:
                    rank = 1
                elif severity == DIAGNOSTIC_SEVERITY_INFO:
                    rank = 5
                elif severity == DIAGNOSTIC_SEVERITY_HINT:
                    rank = 6
            if rank > 2 and marks and self.buffer.is_marked(li):
                rank = 2
            if rank > 3 and li < n_git \
                    and self.git_change_lines[li] != GIT_CHANGE_NONE:
                rank = 3
            if rank > 4 and li < n_spell and self.spell_lines[li]:
                rank = 4
            if rank < best:
                best = rank
                best_row = li
                if best == 0:
                    break
        if best_row < 0:
            return (0, -1)
        # Rank back to kind: error, warning, bookmark, git, spell, info, hint.
        var kind = 6
        if best == 0:
            kind = 3
        elif best == 1:
            kind = 4
        elif best == 2:
            kind = 7
        elif best == 3:
            kind = 1
        elif best == 4:
            kind = 2
        elif best == 5:
            kind = 5
        return (kind, best_row)

    def _minimap_attr_for_slice(self, start: Int, end: Int) -> Optional[Attr]:
        """Source registry for the right-side projection — same priority
        order as ``_minimap_kind_in_slice``, returning the Attr to paint."""
        var kind = self._minimap_kind_in_slice(start, end)
        if kind == 1:
            return Optional[Attr](Attr(EDITOR_FG, EDITOR_BG))
        if kind == 2:
            return Optional[Attr](Attr(CYAN, EDITOR_BG))
        if kind == 3:
            return Optional[Attr](Attr(LIGHT_RED, EDITOR_BG))
        if kind == 4:
            return Optional[Attr](Attr(LIGHT_YELLOW, EDITOR_BG))
        if kind == 5:
            return Optional[Attr](Attr(LIGHT_BLUE, EDITOR_BG))
        if kind == 6:
            return Optional[Attr](Attr(DARK_GRAY, EDITOR_BG))
        if kind == 7:
            return Optional[Attr](Attr(LIGHT_MAGENTA, EDITOR_BG))
        return Optional[Attr]()

    def _minimap_first_misspelled_word(self, row: Int) -> String:
        """The first misspelled word on ``row``, sliced from the buffer
        line using ``spell_highlights``. Empty string if none — callers
        fall back to a generic 'spelling issue' label."""
        for spell_highlight_index in range(len(self.spell_highlights)):
            var hl = self.spell_highlights[spell_highlight_index]
            if hl.row == row:
                var line = self.buffer.line(row)
                return byte_slice(line, hl.col_start, hl.col_end)
        return String("")

    def _minimap_first_diagnostic_message(self, row: Int) -> String:
        """The first diagnostic message that intersects ``row``, with
        the source name prepended in brackets when present (so the user
        can distinguish "[pyright] …" from "[ruff] …" when both
        servers contribute). Empty string if no diagnostic covers that
        row."""
        for diagnostic_index in range(len(self.diagnostics)):
            var diagnostic = self.diagnostics[diagnostic_index]
            if not _diagnostic_intersects_row(diagnostic, row):
                continue
            var msg = _diagnostic_label(diagnostic)
            return msg^
        return String("")

    def _is_minimap_hit(self, pos: Point, view: Rect) -> Bool:
        """True when ``pos`` lands on the minimap column for ``view``."""
        if not self.minimap_visible:
            return False
        if self._right_gutter() == 0:
            return False
        if pos.x != view.b.x - 1:
            return False
        var sy = pos.y - view.a.y
        if sy < 0 or sy >= view.height():
            return False
        return True

    def clear_tooltip(mut self):
        self._tooltip_kind = 0
        self._tooltip_buf_row = -1
        self._tooltip_label = String("")
        self._tooltip_below = False

    def _update_tooltip(mut self, pos: Point, view: Rect):
        """Refresh hover-tooltip state from a mouse position.

        Two hit surfaces, in order:
        1. The right-edge minimap column — kind/buf_row/label come from
           the projection (existing behavior).
        2. The text area itself — if the cursor sits on a cell covered
           by a diagnostic span or a spell-highlight underline, surface
           the same tooltip we'd show for a minimap mark of that kind,
           anchored at the cursor's screen position.

        Anything else (gutters, blank space past EOL, plain text) clears
        the hover state. The tooltip-paint code reads these fields in
        both cases, so the user gets one consistent visual.

        Also stamps the LSP-hover dwell candidate when the mouse is
        resting on a word in the text area, so ``consume_hover_request``
        can emit a ``textDocument/hover`` request once the dwell
        elapses."""
        self.clear_tooltip()
        if self._is_minimap_hit(pos, view):
            self._clear_hover_candidate()
            self._update_tooltip_from_minimap(pos, view)
            return
        # One layout for both: resolving lays the text area out.
        var resolved = self._resolve_text_area_buf_pos(pos, view)
        self._update_tooltip_from_text_area(pos, resolved)
        self._update_hover_candidate(pos, resolved)

    def _update_tooltip_from_minimap(
        mut self, pos: Point, view: Rect,
    ):
        """Minimap-column branch of ``_update_tooltip``."""
        var sy = pos.y - view.a.y
        var row_range = self._minimap_buf_range_for_screen_row(sy, view.height())
        var mark = self._minimap_first_mark(row_range[0], row_range[1])
        var kind = mark[0]
        if kind == 0:
            return
        var buf_row = mark[1]
        if buf_row < 0:
            buf_row = row_range[0]
        self._tooltip_kind = kind
        self._tooltip_buf_row = buf_row
        self._tooltip_x = pos.x
        self._tooltip_y = pos.y
        if kind == 2:
            self._tooltip_label = self._minimap_first_misspelled_word(
                buf_row
            )
        elif kind == 3 or kind == 4 or kind == 5 or kind == 6:
            self._tooltip_label = self._minimap_first_diagnostic_message(
                buf_row,
            )

    def _update_tooltip_from_text_area(
        mut self, pos: Point,
        resolved: Optional[Tuple[Int, Int, Int, Int, Int]],
    ):
        """Text-area branch of ``_update_tooltip``: hit-test the
        cursor against per-cell diagnostic ranges and spell highlights,
        and (when something hits) anchor the tooltip immediately below
        the underlined span with the box's left edge aligned to the
        leftmost cell of the underline.

        Diagnostic ranges win over spell when both cover the same cell —
        a real warning is more important to surface than a misspelling
        in a comment. Within diagnostics, lower numeric severity wins
        (error > warning > info > hint) so the most actionable popup
        gets shown when ranges overlap. ``resolved`` is
        ``_resolve_text_area_buf_pos`` of ``pos``.
        """
        guard case .some(rc) = resolved else:
            return
        var row = rc[0]
        var byte_col = rc[1]
        var seg_byte_start = rc[2]
        var seg_byte_end = rc[3]
        var seg_x0 = rc[4]
        # Diagnostic hit test. Pick the lowest-severity-numbered (most
        # severe) match on this cell so an error squiggle isn't masked
        # by an info hint that happens to overlap it.
        var best_diagnostic_index = self._best_diagnostic_at(row, byte_col)
        if best_diagnostic_index >= 0:
            var diagnostic = self.diagnostics[best_diagnostic_index]
            var kind = _diagnostic_severity_to_minimap_kind(diagnostic.severity)
            var span_start = _diagnostic_byte_start_for_row(diagnostic, row)
            self._set_text_hover_anchor(
                row, span_start, seg_byte_start, seg_byte_end, seg_x0,
                pos.y,
            )
            self._tooltip_kind = kind
            self._tooltip_buf_row = row
            var label = _diagnostic_label(diagnostic)
            self._tooltip_label = label^
            return
        # Spell hit test. Spell highlights are stored as
        # ``Highlight(row, col_start, col_end, attr)`` so the same
        # byte-range cover check works.
        for spell_highlight_index in range(len(self.spell_highlights)):
            var sh = self.spell_highlights[spell_highlight_index]
            if sh.row != row:
                continue
            if byte_col < sh.col_start or byte_col >= sh.col_end:
                continue
            self._set_text_hover_anchor(
                row, sh.col_start, seg_byte_start, seg_byte_end, seg_x0,
                pos.y,
            )
            self._tooltip_kind = 2
            self._tooltip_buf_row = row
            self._tooltip_label = byte_slice(
                self.buffer.line(row), sh.col_start, sh.col_end,
            )
            return

    def _update_hover_candidate(
        mut self, pos: Point,
        resolved: Optional[Tuple[Int, Int, Int, Int, Int]],
    ):
        """Refresh the LSP-hover dwell candidate from a mouse position.

        The candidate is the word the mouse is currently resting on. We
        only re-stamp ``_hover_candidate_since_ms`` when the *word*
        changes — sliding the mouse around inside the same identifier
        keeps the dwell timer running so a small jitter doesn't reset
        the countdown. Whitespace, punctuation, gutters, blank space
        past EOL all clear the candidate (and any displayed result), so
        the popup disappears as soon as the mouse leaves the word.

        The anchor is the screen cell of the word's first byte; the popup
        goes on the row below it. We
        use the word start (not the live mouse position) so the popup
        doesn't drift sideways as the cursor wanders inside the
        identifier. ``resolved`` is ``_resolve_text_area_buf_pos`` of the
        mouse position."""
        if not resolved:
            self._clear_hover_candidate()
            return
        var hit = resolved.value()
        var row = hit[0]
        var byte_col = hit[1]
        var seg_byte_start = hit[2]
        var seg_byte_end = hit[3]
        var seg_x0 = hit[4]
        var line = self.buffer.line(row)
        var word_range = word_range_at(line, byte_col)
        var word_start = word_range[0]
        var word_end = word_range[1]
        if word_end <= word_start:
            self._clear_hover_candidate()
            return
        # Skip non-identifier runs (whitespace clusters, punctuation
        # clusters). Hover only makes sense for an actual symbol the
        # server can resolve.
        var first_cp = codepoint_at(line, word_start)
        if not is_word_codepoint(first_cp[0]):
            self._clear_hover_candidate()
            return
        if self._hover_candidate_row == row \
                and self._hover_candidate_col == word_start:
            # Same word as before — keep the dwell timer ticking and the
            # currently-displayed result (if any) in place.
            return
        # New word: clear any prior result and stamp the dwell timer.
        # Anchor at the word's first cell on this visible segment; clamp
        # to the segment's left edge when the word wraps in from above.
        var cell_off = _seg_cell_of_byte(
            line, seg_byte_start, seg_byte_end, word_start,
        )
        self._hover_candidate_row = row
        self._hover_candidate_col = word_start
        self._hover_candidate_since_ms = monotonic_ms()
        self._hover_candidate_anchor_x = seg_x0 + cell_off
        self._hover_candidate_anchor_y = pos.y
        self._hover_candidate_emitted = False
        self._clear_hover_result()

    def _clear_hover_candidate(mut self):
        """Drop the dwell candidate and any displayed result. Used when
        the mouse leaves the text area (gutters, minimap, blank space)
        so the popup doesn't stick after the pointer wanders off."""
        if self._hover_candidate_row < 0 \
                and len(self._hover_result_text.as_bytes()) == 0:
            return
        self.clear_hover_state()

    def _maybe_request_diagnostic_menu(
        mut self, pos: Point, view: Rect,
    ) -> Bool:
        """Hit-test ``pos`` against diagnostic ranges in the text area
        and, if it lands on one, stash a ``DiagnosticMenuRequest`` so
        the host can open the copy-message context menu. Returns True iff
        a diagnostic was hit (and a request stashed) — the right-click
        handler uses that to decide whether to fall back to the
        symbol-actions context menu instead.

        Same hit logic as the hover-tooltip path: pick the lowest
        numeric severity (most severe) match on the cell so an error
        squiggle isn't masked by an info hint that happens to overlap
        it. ``[source]`` prefix matches the tooltip label so the menu
        copies the same string the user just read."""
        var resolved = self._resolve_text_area_buf_pos(pos, view)
        guard case .some(rc) = resolved else:
            return False
        var row = rc[0]
        var byte_col = rc[1]
        var best_index = self._best_diagnostic_at(row, byte_col)
        if best_index < 0:
            return False
        var diagnostic = self.diagnostics[best_index]
        var label = _diagnostic_label(diagnostic)
        self.pending_diagnostic_menu = Optional[DiagnosticMenuRequest](
            DiagnosticMenuRequest(label^, pos.x, pos.y, diagnostic),
        )
        return True

    def _maybe_request_context_menu(
        mut self, pos: Point, view: Rect,
    ):
        """Hit-test ``pos`` against the text area and stash an
        ``EditorContextMenuRequest`` so the host opens the context popup.
        Called only when no diagnostic was hit. The word under the click
        (empty on blank space) decides whether the symbol actions show;
        the location actions always do."""
        var resolved = self._resolve_text_area_buf_pos(pos, view)
        guard case .some(rc) = resolved else:
            return
        var row = rc[0]
        var byte_col = rc[1]
        var word = word_at(self.buffer.line(row), byte_col)
        self.pending_context_menu = Optional[EditorContextMenuRequest](
            EditorContextMenuRequest(row, byte_col, word, pos.x, pos.y),
        )

    def _cursor_screen_point(self, view: Rect) -> Optional[Point]:
        """Screen cell of the primary caret, or empty when the caret is
        scrolled out of the painted area."""
        return self._screen_point_of(
            view, self.selections[0].row, self.selections[0].col,
        )

    def _layout_point(
        self, layout: List[VisualLine], text_x0: Int, top: Int,
        row: Int, col: Int,
    ) -> Optional[Point]:
        """Screen cell of buffer position ``(row, col)`` in ``layout``
        (painted from ``text_x0`` / ``top``), or empty when no visual row
        of the layout holds it. Unclipped: callers check it against their
        content area. The one place the caret / anchor geometry lives."""
        var screen_row = self._screen_row_for(layout, row, col)
        if screen_row < 0:
            return Optional[Point]()
        var x = text_x0 + layout[screen_row].indent_cells + _seg_cell_of_byte(
            self.buffer.lines[row], layout[screen_row].byte_start,
            layout[screen_row].byte_end, col,
        )
        return Optional[Point](Point(x, top + screen_row))

    def _screen_point_of(
        self, view: Rect, row: Int, col: Int,
    ) -> Optional[Point]:
        """Screen cell of buffer position ``(row, col)``, or empty when
        it's scrolled out of the painted area. Mirrors the gutter +
        cell-offset geometry of ``paint`` / ``_paint_one_caret`` so an
        anchor lands exactly where the caret would."""
        var miss = Optional[Point]()
        if view.is_empty():
            return miss
        var total_gutter = self._total_gutter()
        var right_gutter = self._right_gutter()
        var text_x0 = view.a.x + total_gutter
        var content_right = view.b.x - right_gutter
        var content_bottom = view.b.y
        var content_h = view.height()
        var content_w = self._content_width(view)
        var layout = self._layout_lines(content_h, content_w)
        var point = self._layout_point(layout, text_x0, view.a.y, row, col)
        guard case .some(p) = point else:
            return miss
        if not (view.a.x <= p.x and p.x < content_right
                and view.a.y <= p.y and p.y < content_bottom):
            return miss
        return point

    def request_context_menu_at_cursor(mut self, view: Rect) -> Bool:
        """Stash an ``EditorContextMenuRequest`` anchored at the primary
        caret — the keyboard (Alt+Enter) counterpart to a right-click.
        Returns False (nothing stashed) when the caret is scrolled out of
        view."""
        var row = self.selections[0].row
        var col = self.selections[0].col
        var word = word_at(self.buffer.line(row), col)
        var anchor_point = self._cursor_screen_point(view)
        guard case .some(pt) = anchor_point else:
            return False
        self.pending_context_menu = Optional[EditorContextMenuRequest](
            EditorContextMenuRequest(row, col, word, pt.x, pt.y),
        )
        return True

    def _set_text_hover_anchor(
        mut self, row: Int, span_start: Int,
        seg_byte_start: Int, seg_byte_end: Int, seg_x0: Int,
        screen_y: Int,
    ):
        """Compute and store the tooltip anchor for an in-text hover.

        The tooltip's top-left should land at the leftmost cell of the
        underlined span on this visual segment, one row below the
        underline. ``span_start`` is the diagnostic / spell highlight's
        leftmost byte on this buffer row; if it sits before the visible
        segment (e.g. the underline starts on a previous wrapped line),
        clamp to ``seg_byte_start`` so the tooltip still aligns to
        whatever is on screen rather than scrolling out of view."""
        var line = self.buffer.line(row)
        var cell_off = _seg_cell_of_byte(
            line, seg_byte_start, seg_byte_end, span_start,
        )
        self._tooltip_x = seg_x0 + cell_off
        self._tooltip_y = screen_y + 1
        self._tooltip_below = True

    def _resolve_text_area_buf_pos(
        self, pos: Point, view: Rect,
    ) -> Optional[Tuple[Int, Int, Int, Int, Int]]:
        """Map a screen position onto buffer + segment info if it lands
        inside the editor's text area. Returns
        ``(buf_row, byte_col, seg_byte_start, seg_byte_end, seg_x0)``
        — enough to convert any other byte position on the same visual
        segment back to its screen x via ``_seg_cell_of_byte``, which
        is what the hover path needs to anchor its tooltip to the
        leftmost cell of an underlined span.

        Returns ``None`` for the gutters, the right-side minimap
        column, positions outside the view, and positions past the end
        of the visible content row. Past-EOL hovers are reported as
        ``None`` rather than clamping so a tooltip doesn't fire on
        blank space whose 'nearest' diagnostic might be far away."""
        var miss = Optional[Tuple[Int, Int, Int, Int, Int]]()
        if not view.contains(pos):
            return miss
        var total_gutter = self._total_gutter()
        var right_gutter = self._right_gutter()
        var rel_x = pos.x - view.a.x
        if total_gutter > 0 and rel_x < total_gutter:
            return miss
        if right_gutter > 0 and pos.x >= view.b.x - right_gutter:
            return miss
        var content_h = view.height()
        var content_w = view.width() - total_gutter - right_gutter
        if content_w < 1:
            return miss
        var layout = self._layout_lines(content_h, content_w)
        var screen_row = pos.y - view.a.y
        if screen_row < 0 or screen_row >= len(layout):
            return miss
        var row = layout[screen_row].line_index
        var seg_start = layout[screen_row].byte_start
        var seg_end = layout[screen_row].byte_end
        var seg_indent = layout[screen_row].indent_cells
        var seg_x0 = view.a.x + total_gutter + seg_indent
        var cell_x = rel_x - total_gutter - seg_indent
        if cell_x < 0:
            return miss
        if row < 0:
            return miss
        ref line = self.buffer.lines[row]
        var line_n = len(line.as_bytes())
        var vis_end = min(seg_end, line_n)
        if cell_x >= cells_between(line, seg_start, vis_end):
            return miss
        var col = byte_of_cell_in(line, seg_start, vis_end, cell_x)
        return Optional[Tuple[Int, Int, Int, Int, Int]](
            (row, col, seg_start, seg_end, seg_x0)
        )

    def _try_minimap_click(mut self, pos: Point, view: Rect) -> Bool:
        """Handle a left-click on the minimap column: jump to the
        corresponding item in the code — place the cursor on that buffer
        row and golden-ratio-reveal it (a deliberate jump, like a link
        click or go-to-line, so the landing re-anchors the view rather
        than edge-scrolling). For rows flagged by the speller, the cursor
        lands on the first misspelled word so spell-fix actions (Alt+Enter)
        work immediately; otherwise it lands at column 0. Returns True
        if the click was on the minimap (and was therefore consumed).
        Window focus is moved by the click-routing layer
        (``WindowManager._handle_press`` + ``_focus_dock``)."""
        if not self._is_minimap_hit(pos, view):
            return False
        var sy = pos.y - view.a.y
        var content_h = view.height()
        var row_range = self._minimap_buf_range_for_screen_row(sy, content_h)
        if row_range[0] >= row_range[1]:
            return False
        var mark = self._minimap_first_mark(row_range[0], row_range[1])
        var kind = mark[0]
        var buf_row = mark[1]
        if buf_row < 0:
            buf_row = row_range[0]
        var n_lines = self.buffer.line_count()
        if buf_row >= n_lines:
            buf_row = n_lines - 1
        if buf_row < 0:
            buf_row = 0
        var col = 0
        if kind == 2:
            for spell_highlight_index in range(len(self.spell_highlights)):
                var hl = self.spell_highlights[spell_highlight_index]
                if hl.row == buf_row:
                    col = hl.col_end
                    break
        elif kind == 3 or kind == 4 or kind == 5 or kind == 6:
            for diagnostic_index in range(len(self.diagnostics)):
                var diagnostic = self.diagnostics[diagnostic_index]
                if not _diagnostic_intersects_row(diagnostic, buf_row):
                    continue
                col = _diagnostic_byte_start_for_row(diagnostic, buf_row)
                break
        self.move_to(buf_row, col, False)
        self.reveal_cursor(view, golden=True)
        return True

    def _completion_popup_rect_at(
        self, view: Rect, anchor_x: Int, anchor_y: Int,
    ) -> Rect:
        """Screen rect the popup occupies when anchored at
        (``anchor_x``, ``anchor_y``). Shared by ``_paint_completion_popup_at``
        and the click-routing in ``handle_mouse`` / desktop so dismissing
        the popup on a click outside its bounds uses the same geometry
        the renderer drew."""
        var n_items = len(self.completion_items)
        var visible_rows = n_items
        if visible_rows > _COMPLETION_POPUP_ROWS:
            visible_rows = _COMPLETION_POPUP_ROWS
        var height = visible_rows
        var longest_label = 0
        var longest_kind = 0
        var first = self.completion_scroll
        var last = first + visible_rows
        if last > n_items:
            last = n_items
        for completion_item_index in range(first, last):
            var label_width = display_columns(self.completion_items[completion_item_index].label)
            if label_width > longest_label:
                longest_label = label_width
            var kind_width = display_columns(_completion_kind_name(
                self.completion_items[completion_item_index].kind,
            ))
            if kind_width > longest_kind:
                longest_kind = kind_width
        var kind_col_w = longest_kind + 2 if longest_kind > 0 else 0
        var width: Int
        if kind_col_w > 0:
            width = longest_label + kind_col_w + 2
        else:
            width = longest_label + 2
        if width < _COMPLETION_POPUP_WIDTH_MIN:
            width = _COMPLETION_POPUP_WIDTH_MIN
        if width > _COMPLETION_POPUP_WIDTH_MAX:
            width = _COMPLETION_POPUP_WIDTH_MAX
        var x = anchor_x
        if x + width > view.b.x:
            x = view.b.x - width
            if x < view.a.x:
                x = view.a.x
        var y = anchor_y + 1
        if y + height > view.b.y:
            y = anchor_y - height
            if y < view.a.y:
                y = view.a.y
        if width > view.width():
            width = view.width()
        if height > view.height():
            height = view.height()
        if x + width > view.b.x:
            x = view.b.x - width
        if x < view.a.x:
            x = view.a.x
        if y + height > view.b.y:
            y = view.b.y - height
        if y < view.a.y:
            y = view.a.y
        return Rect(x, y, x + width, y + height)

    def completion_popup_screen_rect(self, view: Rect) -> Optional[Rect]:
        """Screen rect the popup currently occupies, or empty if the
        popup isn't visible / can't be positioned. Used by click
        routing to dismiss the popup when the user clicks outside it.
        """
        if not self.completion_popup_visible:
            return Optional[Rect]()
        if len(self.completion_items) == 0:
            return Optional[Rect]()
        var total_gutter = self._total_gutter()
        var content_h = view.height()
        var content_w = self._content_width(view)
        var layout = self._layout_lines(content_h, content_w)
        var point = self._layout_point(
            layout, view.a.x + total_gutter, view.a.y,
            self.completion_anchor_row, self.completion_anchor_col,
        )
        if not point:
            return Optional[Rect]()
        return Optional[Rect](
            self._completion_popup_rect_at(view, point.value().x, point.value().y)
        )

    def _paint_completion_popup_at(
        self, mut canvas: Canvas, view: Rect, anchor_x: Int, anchor_y: Int,
    ):
        """Render the completion popup anchored at the start of the
        identifier being completed (``anchor_x`` / ``anchor_y`` are
        screen cells). Floats one row below the anchor when there's
        room, flips above when not. The width fits the longest visible
        label plus a right-aligned kind column that's sized for the
        longest visible kind name, clamped to
        ``[_COMPLETION_POPUP_WIDTH_MIN, _COMPLETION_POPUP_WIDTH_MAX]``.
        """
        var n_items = len(self.completion_items)
        if n_items == 0:
            return
        var visible_rows = n_items
        if visible_rows > _COMPLETION_POPUP_ROWS:
            visible_rows = _COMPLETION_POPUP_ROWS
        # Scan visible items to size the kind column for the painting
        # loop below; the popup rect itself is computed by
        # ``_completion_popup_rect_at`` so click-outside detection uses
        # exactly the same geometry. Kind column = [1 dark-gray pad]
        # [name][1 dark-gray pad].
        var longest_kind = 0
        var first = self.completion_scroll
        var last = first + visible_rows
        if last > n_items:
            last = n_items
        for completion_item_index in range(first, last):
            var kind_width = len(_completion_kind_name(
                self.completion_items[completion_item_index].kind
            ).as_bytes())
            if kind_width > longest_kind:
                longest_kind = kind_width
        var kind_col_w = longest_kind + 2 if longest_kind > 0 else 0
        var rect = self._completion_popup_rect_at(view, anchor_x, anchor_y)
        var attr = Attr(BLACK, LIGHT_GRAY)
        var selected_attr = Attr(BLACK, LIGHT_GREEN)
        # The right-edge kind column gets its own background so the
        # kind name doesn't visually merge with the label text. It
        # stays the same color across all rows (including the
        # selected one), forming a continuous stripe down the popup.
        var kind_attr = Attr(WHITE, DARK_GRAY)
        var pop_painter = Painter(rect)
        pop_painter.fill(canvas, rect, String(" "), attr)
        # Kind column hugs the right edge — no padding after it.
        # ``kind_col_left`` is the first cell of the dark-gray kind
        # stripe; the cell just left of it (``kind_col_left - 1``) is
        # the single-cell pad between label and kind, painted in the
        # popup bg by default and overpainted by the selection bg when
        # the row is highlighted.
        var kind_col_left: Int
        if kind_col_w > 0:
            kind_col_left = rect.b.x - kind_col_w
        else:
            kind_col_left = rect.b.x
        var label_left = rect.a.x + 1
        var label_right: Int
        if kind_col_w > 0:
            label_right = kind_col_left - 1
        else:
            label_right = rect.b.x - 1
        if label_right < label_left:
            label_right = label_left
        var label_w = label_right - label_left
        for row in range(visible_rows):
            var index = self.completion_scroll + row
            if index >= n_items:
                break
            var item_y = rect.a.y + row
            var item = self.completion_items[index].copy()
            var is_highlighted = (index == self.completion_selected)
            var row_attr = selected_attr if is_highlighted else attr
            if is_highlighted:
                # Selection spans the left pad, label area, and the
                # pad-before-kind cell. When there's no kind column we
                # extend to the right pad so the whole row is green.
                var selection_right = kind_col_left if kind_col_w > 0 else rect.b.x
                pop_painter.fill(
                    canvas, Rect(rect.a.x, item_y, selection_right, item_y + 1),
                    String(" "), row_attr,
                )
            if kind_col_w > 0:
                pop_painter.fill(
                    canvas, Rect(kind_col_left, item_y, rect.b.x, item_y + 1),
                    String(" "), kind_attr,
                )
            var label = item.label
            var max_label = label_w
            if max_label < 1:
                max_label = 1
            if display_columns(label) > max_label:
                # Reserve one column for the ellipsis; truncate by display
                # columns so a multi-byte label isn't sliced mid-codepoint.
                label = truncate_to_columns(label, max_label - 1) + String("…")
            _ = pop_painter.put_text(
                canvas, Point(label_left, item_y),
                label, row_attr,
            )
            if kind_col_w > 0:
                _ = pop_painter.put_text(
                    canvas, Point(kind_col_left + 1, item_y),
                    _completion_kind_name(item.kind), kind_attr,
                )

    def _minimap_tooltip_layout(
        self, view: Rect,
    ) -> Optional[Tuple[Int, Int, Int, Int, String]]:
        """Anchor + size + label for the right-side minimap hover tooltip:
        ``(bx, by, w, h, label)`` in screen cells, or ``None`` when nothing
        is hovered or there's no room to draw.

        Factored out of ``paint_minimap_tooltip`` so ``active_overlay_bounds``
        can report the *exact same* rect — the macOS smooth-scroll compositor
        re-blits that rect from the main frame on top of the body overdraw, so
        the painted box and the reported rect must agree cell-for-cell."""
        if self._tooltip_kind == 0:
            return None
        var label: String
        if self._tooltip_kind == 1:
            label = String("Modified line ") \
                + String(self._tooltip_buf_row + 1)
        elif self._tooltip_kind == 2:
            if len(self._tooltip_label.as_bytes()) > 0:
                label = String("Suspected spelling error: ") \
                    + self._tooltip_label
            else:
                label = String("Suspected spelling error on line ") \
                    + String(self._tooltip_buf_row + 1)
        elif self._tooltip_kind == 3 \
                or self._tooltip_kind == 4 \
                or self._tooltip_kind == 5 \
                or self._tooltip_kind == 6:
            var prefix: String
            if self._tooltip_kind == 3:
                prefix = String("Error: ")
            elif self._tooltip_kind == 4:
                prefix = String("Warning: ")
            elif self._tooltip_kind == 5:
                prefix = String("Info: ")
            else:
                prefix = String("Hint: ")
            if len(self._tooltip_label.as_bytes()) > 0:
                label = prefix + self._tooltip_label
            else:
                label = prefix + String("line ") \
                    + String(self._tooltip_buf_row + 1)
        elif self._tooltip_kind == 7:
            label = String("Bookmark on line ") \
                + String(self._tooltip_buf_row + 1)
        else:
            return None
        # Reserve 2 cells on the right of ``view`` for the drop-shadow
        # strip so the shadow doesn't bleed past the editor area when
        # the popup is anchored near the right edge.
        var max_box_w = view.width() - 2
        if max_box_w < 5:
            max_box_w = view.width()
        var size = popup_size_for_text(label, max_box_w, view.height())
        var w = size[0]
        var height = size[1]
        if w == 0 or height == 0:
            return None
        # Two anchor modes, selected by ``_tooltip_below``:
        #
        # * Text-area hover (below=True): tooltip top-left is the
        #   anchor — the leftmost cell of the underlined span on the
        #   row immediately below the underline. Falls back upward
        #   (above the underline) when there's no room below; clamps
        #   horizontally so the box always fits within ``view``.
        # * Minimap hover (below=False): tooltip is anchored *above
        #   and to the left of* the cursor — preserves the original
        #   right-edge minimap behavior so the popup floats away from
        #   the cursor toward the text body.
        var bx: Int
        var by: Int
        if self._tooltip_below:
            bx = self._tooltip_x
            by = self._tooltip_y
            # No room below? Flip above the underline. The underline
            # sits at ``_tooltip_y - 1``, so the tooltip's last row is
            # ``_tooltip_y - 2``, directly above it.
            if by + height > view.b.y:
                by = self._tooltip_y - 1 - height
            if by < view.a.y:
                by = view.a.y
            if bx + w > view.b.x:
                bx = view.b.x - w
            if bx < view.a.x:
                bx = view.a.x
        else:
            bx = self._tooltip_x - w
            if bx < view.a.x:
                bx = view.a.x
            if bx + w > view.b.x:
                bx = view.b.x - w
            by = self._tooltip_y - 1
            if by < view.a.y:
                by = view.a.y
            if by + height > view.b.y:
                by = view.b.y - height
        return (bx, by, w, height, label)

    def paint_minimap_tooltip(
        self, mut canvas: Canvas, view: Rect,
    ):
        """Render the hover tooltip for the right-side minimap. Called
        after the editor's main paint pass so it overlays the text.

        Built on the framework's standard popup chrome — drop shadow,
        boxed border, light-gray background, soft-wrapped body text —
        so a long diagnostic message wraps inside the box instead of
        bleeding past its right edge."""
        var lay = self._minimap_tooltip_layout(view)
        guard case .some(l) = lay else:
            return
        var w = l[2]
        var h = l[3]
        var label = l[4]
        paint_tooltip_popup(
            canvas, Rect(l[0], l[1], l[0] + w, l[1] + h), label,
            shadow=not self.host_owns_shadows,
        )

    def _hover_popup_layout(
        self, view: Rect,
    ) -> Optional[Tuple[Int, Int, Int, Int, String]]:
        """Anchor + size + label for the LSP-hover popup: ``(bx, by, w, h,
        label)`` in screen cells, or ``None`` when no result is parked (or a
        minimap tooltip is up, which suppresses it). Shared by
        ``paint_hover_popup`` and ``active_overlay_bounds`` — see
        ``_minimap_tooltip_layout`` for why they must agree."""
        if self._tooltip_kind != 0:
            return None
        if len(self._hover_result_text.as_bytes()) == 0:
            return None
        var max_box_w = view.width() - 2
        if max_box_w > _HOVER_POPUP_WIDTH_MAX:
            max_box_w = _HOVER_POPUP_WIDTH_MAX
        if max_box_w < 5:
            max_box_w = view.width()
        var label = self._hover_result_text
        var size = popup_size_for_text(label, max_box_w, view.height())
        var w = size[0]
        var height = size[1]
        if w == 0 or height == 0:
            return None
        # Prefer below the hovered word; flip above if there's no room.
        var bx = self._hover_result_anchor_x
        var by = self._hover_result_anchor_y + 1
        if by + height > view.b.y:
            by = self._hover_result_anchor_y - height
        if by < view.a.y:
            by = view.a.y
        if bx + w > view.b.x:
            bx = view.b.x - w
        if bx < view.a.x:
            bx = view.a.x
        return (bx, by, w, height, label)

    def paint_hover_popup(self, mut canvas: Canvas, view: Rect):
        """Render the LSP-hover popup if a result is parked. Suppressed
        while a minimap / diagnostic / spell tooltip is up — those
        anchor to the same cells and stacking them would be confusing.

        Anchored just below the hovered word; flips above when there's
        no room below. Soft-wrapped to ``_HOVER_POPUP_WIDTH_MAX``."""
        var lay = self._hover_popup_layout(view)
        guard case .some(l) = lay else:
            return
        var w = l[2]
        var h = l[3]
        var label = l[4]
        paint_tooltip_popup(
            canvas, Rect(l[0], l[1], l[0] + w, l[1] + h), label,
            shadow=not self.host_owns_shadows,
        )

    def _save_notice_layout(
        self, view: Rect,
    ) -> Optional[Tuple[Int, Int, Int, Int, String]]:
        """Anchor + size + label for the on-save notice, as
        ``_hover_popup_layout``: under the failing line's first
        character, above it when there's no room. ``None`` when there's
        no notice, its line is scrolled away, or a hover / minimap
        tooltip has the spot."""
        if self._save_notice_row < 0 \
                or self._save_notice_row >= self.buffer.line_count():
            return None
        if self._tooltip_kind != 0 \
                or len(self._hover_result_text.as_bytes()) > 0:
            return None
        var line = self.buffer.line(self._save_notice_row).as_bytes()
        var col = 0
        while col < len(line) and (line[col] == 0x20 or line[col] == 0x09):
            col += 1
        var anchor_point = self._screen_point_of(view, self._save_notice_row, col)
        guard case .some(pt) = anchor_point else:
            return None
        # Rows under the sticky-scroll band are as good as scrolled away.
        var top = view.a.y + self.sticky_row_count(view)
        if pt.y < top:
            return None
        var max_box_w = view.width() - 2
        if max_box_w > _HOVER_POPUP_WIDTH_MAX:
            max_box_w = _HOVER_POPUP_WIDTH_MAX
        if max_box_w < 5:
            max_box_w = view.width()
        var label = self._save_notice_text
        var size = popup_size_for_text(label, max_box_w, view.height())
        var w = size[0]
        var height = size[1]
        if w == 0 or height == 0:
            return None
        var bx = pt.x
        var by = pt.y + 1
        if by + height > view.b.y:
            by = pt.y - height
        if by < top:
            by = top
        if bx + w > view.b.x:
            bx = view.b.x - w
        if bx < view.a.x:
            bx = view.a.x
        return (bx, by, w, height, label)

    def paint_save_notice(self, mut canvas: Canvas, view: Rect):
        """Render the on-save notice (``show_save_notice``), if one is up
        and its line is on screen."""
        var lay = self._save_notice_layout(view)
        guard case .some(l) = lay else:
            return
        paint_tooltip_popup(
            canvas, Rect(l[0], l[1], l[0] + l[2], l[1] + l[3]), l[4],
            shadow=not self.host_owns_shadows,
        )

    def active_overlay_bounds(self, view: Rect) -> Optional[Rect]:
        """Screen-space bounding rect of whichever screen-anchored body overlay
        is currently shown — the minimap / diagnostic / spell tooltip, else the
        LSP hover popup, else the on-save notice. ``None`` when none is up.

        The macOS smooth-scroll compositor overdraws the editor body translated
        by a sub-cell pixel offset (with overlays suppressed) and would
        otherwise paint over these popups. The host re-blits this rect from the
        main frame on top of that overdraw so the popup survives.

        When the host owns the drop shadow (``host_owns_shadows`` — the native
        path) this is the **box only**: the host derives the L-shaped shadow
        strips from it and paints them as a real translucent layer over the live
        text, so the box must not include them. Otherwise (no host-drawn shadow)
        the rect is widened 2 cells right and 1 row below to cover the baked
        cell shadow (see ``paint_drop_shadow``)."""
        var lay = self._minimap_tooltip_layout(view)
        if not lay:
            lay = self._hover_popup_layout(view)
        if not lay:
            lay = self._save_notice_layout(view)
        guard case .some(l) = lay else:
            return None
        if self.host_owns_shadows:
            return Rect(l[0], l[1], l[0] + l[2], l[1] + l[3])
        return Rect(l[0], l[1], l[0] + l[2] + 2, l[1] + l[3] + 1)

    def _paint_right_gutter(
        self, mut canvas: Canvas, painter: Painter,
        view: Rect, content_h: Int,
    ):
        """Paint the right-edge minimap column. Each screen row owns an
        evenly-sized slice of buffer rows; for that slice we ask
        ``_minimap_attr_for_slice`` which (if any) source has a hit and
        paint a square in that color. When the file fits in
        ``content_h`` rows the slices collapse to one buffer row each,
        so the projection lines up cell-for-cell with the text."""
        var n_lines = self._minimap_total_lines()
        if n_lines == 0:
            return
        var rows = content_h
        if rows < 1:
            rows = 1
        for sy in range(rows):
            var rng = self._minimap_buf_range_for_screen_row(sy, content_h)
            if rng[0] >= n_lines:
                break
            if rng[0] >= rng[1]:
                continue
            var attr_opt = self._minimap_attr_for_slice(rng[0], rng[1])
            if attr_opt:
                painter.set(
                    canvas, view.b.x - 1, view.a.y + sy,
                    Cell(String("■"), attr_opt.value(), 1),
                )

    def _total_gutter(self) -> Int:
        return self._gutters().total()

    def _gutters(self) -> _GutterCols:
        """Where each left gutter column sits — the one layout paint and
        click hit-testing both read."""
        return _GutterCols(
            self._line_number_gutter(), self.debug_gutter_width,
            self._git_changes_gutter(), self._blame_gutter(),
            self._test_gutter(),
        )

    def _layout_lines(
        self, content_h: Int, text_width: Int,
    ) -> List[VisualLine]:
        """Per-screen-row visual layout for the painted window.

        ``WRAP_NONE``: synthesizes one ``VisualLine`` per visible buffer
        row covering ``[scroll_x, line_length)`` — preserves the editor's
        horizontal-scroll semantics (``scroll_x``) which the shared wrap
        primitives don't model.

        ``WRAP_SOFT``: delegates to ``text_view.wrap_lines`` with the
        editor's word-aware / hanging-indent options enabled (the same
        primitive the DebugPane uses with indent_size=0).

        ``WRAP_SMART``: for supported languages, delegates to
        ``smart_wrap_lines`` (break long bracketed calls one item per
        line, falling back to soft wrap per-line); for unsupported
        languages, behaves exactly like ``WRAP_SOFT``.
        """
        # Clamp ``content_h`` to non-negative. ``wrap_lines`` reads
        # negative values as "unbounded" (the DebugPane idiom) and
        # would otherwise wrap the entire buffer when callers pass
        # ``view.height()`` of an empty / collapsed view.
        var max_rows = content_h
        if max_rows < 0:
            max_rows = 0
        var n_lines = self.buffer.line_count()
        var buf_row = self.scroll_y
        if self.wrap_mode == WRAP_NONE:
            var out = List[VisualLine]()
            while buf_row < n_lines and len(out) < max_rows:
                # Inline-diff: weave in the removed (phantom) rows that belong
                # just before this after-file row. Phantom VisualLines carry
                # ``line_index = -1`` (no buffer line → no line number) and stash
                # their phantom-store index in ``byte_start``.
                if self.diff_active and buf_row < len(self.diff_phantom_buckets):
                    for phantom_index in range(len(self.diff_phantom_buckets[buf_row])):
                        if len(out) >= max_rows:
                            break
                        out.append(VisualLine(
                            -1, self.diff_phantom_buckets[buf_row][phantom_index], 0, 0, 0, 0,
                        ))
                    if len(out) >= max_rows:
                        return out^
                # Skip rows hidden inside a collapsed fold (the start line
                # is never hidden, so the fold header still renders).
                if self._is_row_hidden(buf_row):
                    buf_row += 1
                    continue
                var n = self.buffer.line_length(buf_row)
                out.append(VisualLine(buf_row, self.scroll_x, n, 0, 0, 0))
                buf_row += 1
            # Phantoms anchored past the last line (deletions at end of file)
            # show once we've scrolled to the bottom.
            if self.diff_active and buf_row >= n_lines \
                    and n_lines < len(self.diff_phantom_buckets):
                for phantom_index in range(len(self.diff_phantom_buckets[n_lines])):
                    if len(out) >= max_rows:
                        break
                    out.append(VisualLine(
                        -1, self.diff_phantom_buckets[n_lines][phantom_index], 0, 0, 0, 0,
                    ))
            return out^
        var w = text_width
        if w < 1:
            w = 1
        var wrapped = self._wrap(self.buffer.lines, w, self.scroll_y, max_rows)
        if len(self.folded_starts) == 0:
            return wrapped^
        # Drop visual rows whose buffer line is hidden by a collapsed fold.
        var vis = List[VisualLine]()
        for ref wrapped_line in wrapped:
            if not self._is_row_hidden(wrapped_line.line_index):
                vis.append(wrapped_line)
        return vis^

    def _cursor_screen_row(
        self, layout: List[VisualLine],
    ) -> Int:
        """Convenience wrapper around ``_screen_row_for`` that uses the
        primary caret: ``_fit_cursor_in_row``'s check that the cursor's
        visual row is on screen."""
        return self._screen_row_for(layout, self.selections[0].row, self.selections[0].col)

    def _paint_one_caret(
        self, mut canvas: Canvas, painter: Painter, view: Rect,
        layout: List[VisualLine],
        text_x0: Int, content_right: Int, content_bottom: Int,
        row: Int, col: Int,
    ):
        """Paint a single caret block at buffer position ``(row, col)``.
        Identical visual to the original primary-caret block; called
        once per caret from ``paint``. Out-of-view carets are skipped."""
        var pt = self._layout_point(layout, text_x0, view.a.y, row, col)
        if not pt:
            return
        var caret_x = pt.value().x
        var caret_y = pt.value().y
        if not (caret_x < content_right
                and view.a.y <= caret_y and caret_y < content_bottom):
            return
        if col < self.buffer.line_length(row):
            painter.set_attr(canvas, caret_x, caret_y, Attr(CARET_FG, CARET_BG))
        else:
            painter.set(canvas, caret_x, caret_y, Cell(String(" "), Attr(CARET_FG, CARET_BG), 1))

    def _paint_attr_at(
        self, mut canvas: Canvas, painter: Painter, view: Rect,
        layout: List[VisualLine],
        text_x0: Int, content_right: Int, content_bottom: Int,
        row: Int, col: Int, attr: Attr,
    ):
        """Overlay ``attr`` on the cell at buffer position ``(row, col)``.
        Same byte→cell map as the caret block; used by the bracket-match
        overlay so the highlighted brackets land on the right column even
        when earlier glyphs on the row are multi-byte."""
        if col >= self.buffer.line_length(row):
            return
        var pt = self._layout_point(layout, text_x0, view.a.y, row, col)
        if not pt:
            return
        var sx = pt.value().x
        var sy = pt.value().y
        if not (sx < content_right
                and view.a.y <= sy and sy < content_bottom):
            return
        painter.set_attr(canvas, sx, sy, attr)

    def _bracket_in_skip_scope(self, row: Int, col: Int) -> Bool:
        """True if byte ``(row, col)`` falls inside a string or comment
        highlight span — bracket matching ignores those bytes so a
        ``(`` inside ``"foo("`` doesn't fool the scan. Identifying via
        the attr (rather than a stored scope kind) works because
        ``_scope_attr`` only assigns the string / comment attrs to
        scopes that start with ``string`` / ``comment``; the generic
        fallback tokenizer in ``highlight.mojo`` does the same."""
        var s_attr = highlight_string_attr()
        var c_attr = highlight_comment_attr()
        var span = self._highlight_rows(row)
        for highlight_index in range(span[0], span[1]):
            var h = self.highlights[self._highlight_at(highlight_index)]
            if h.row != row:
                continue
            if not (h.col_start <= col and col < h.col_end):
                continue
            if h.attr == s_attr or h.attr == c_attr:
                return True
        return False

    def _find_bracket_match_at_cursor(
        self,
    ) -> Optional[Tuple[Int, Int, Int, Int]]:
        """If the cursor is on or directly after a bracket, return
        ``(src_row, src_col, match_row, match_col)`` for the pair.
        Bracket bytes inside string / comment scopes are ignored on
        both sides — the source skips if it's in a string, and the
        scan skips other brackets in strings while looking for the
        partner. Falls back to plain byte scan when no highlights are
        available (unhighlighted buffer / unsupported language).

        Preference order matches the typical editor convention: the
        bracket *at* the cursor wins over the one immediately behind, so
        ``foo(|)`` (cursor on ``)``) matches the leading ``(``."""
        var row = self.selections[0].row
        var col = self.selections[0].col
        if row < 0 or row >= self.buffer.line_count():
            return Optional[Tuple[Int, Int, Int, Int]]()
        var line = self.buffer.line(row)
        var bytes = line.as_bytes()
        var length = len(bytes)
        var src_col = -1
        if col < length:
            var b = Int(bytes[col])
            if (_is_open_bracket(b) or _is_close_bracket(b)) \
                    and not self._bracket_in_skip_scope(row, col):
                src_col = col
        if src_col < 0 and col > 0 and col <= length:
            var b = Int(bytes[col - 1])
            if (_is_open_bracket(b) or _is_close_bracket(b)) \
                    and not self._bracket_in_skip_scope(row, col - 1):
                src_col = col - 1
        if src_col < 0:
            return Optional[Tuple[Int, Int, Int, Int]]()
        var src_b = Int(bytes[src_col])
        var forward = _is_open_bracket(src_b)
        var partner = self._scan_partner(
            row, src_col,
            src_b if forward else _matching_opener(src_b),
            _matching_closer(src_b) if forward else src_b,
            forward, True,
        )
        guard case .some(p) = partner else:
            return Optional[Tuple[Int, Int, Int, Int]]()
        return Optional[Tuple[Int, Int, Int, Int]]((row, src_col, p[0], p[1]))

    def _scan_partner(
        self, row: Int, col: Int, open_b: Int, close_b: Int, forward: Bool,
        skip_scopes: Bool, max_rows: Int = _BRACKET_SCAN_ROWS,
    ) -> Optional[Tuple[Int, Int]]:
        """The bracket pairing with the one at ``(row, col)``: scanning
        forward from an ``open_b`` for its ``close_b``, or backward from a
        ``close_b`` for its ``open_b``, counting nesting of that one type.
        With ``skip_scopes``, brackets inside a string or comment highlight
        don't count. Gives up after ``max_rows`` rows (``-1``: never), so
        an unmatched bracket in a huge file doesn't cost the per-frame
        bracket match a whole-file scan."""
        var near = open_b if forward else close_b
        var far = close_b if forward else open_b
        var n_lines = self.buffer.line_count()
        var depth = 1
        var r = row
        var reach = max_rows if max_rows >= 0 else n_lines
        var stop = min(row + reach, n_lines) if forward \
            else max(row - reach, -1)
        var c = col + 1 if forward else col - 1
        while r != stop:
            var bytes = self.buffer.lines[r].as_bytes()
            var length = len(bytes)
            if not forward and c >= length:
                c = length - 1
            while 0 <= c and c < length:
                var b = Int(bytes[c])
                if (b == near or b == far) and not (
                    skip_scopes and self._bracket_in_skip_scope(r, c)
                ):
                    if b == near:
                        depth += 1
                    else:
                        depth -= 1
                        if depth == 0:
                            return Optional[Tuple[Int, Int]]((r, c))
                c += 1 if forward else -1
            r += 1 if forward else -1
            if forward:
                c = 0
            elif r >= 0:
                c = self.buffer.line_length(r) - 1
        return Optional[Tuple[Int, Int]]()

    def _screen_row_for(
        self, layout: List[VisualLine],
        row: Int, col: Int,
    ) -> Int:
        """Index into ``layout`` of the screen row that hosts the caret
        at ``(row, col)``, or -1 if it lies outside the painted layout.
        The caret sits on a buffer-row segment when its byte column
        falls in the segment's range; ties at the segment boundary go
        to the *next* segment (so a caret parked at a wrap point shows
        up at the start of the next visual line, matching most
        editors)."""
        for screen_row in range(len(layout)):
            var buf_row = layout[screen_row].line_index
            if buf_row != row:
                continue
            var segment_start = layout[screen_row].byte_start
            var segment_end = layout[screen_row].byte_end
            var is_last = (screen_row + 1 >= len(layout)) or (
                layout[screen_row + 1].line_index != row
            )
            if col < segment_start:
                continue
            if col < segment_end:
                return screen_row
            if is_last:
                return screen_row
        return -1

    # --- painting ----------------------------------------------------------

    def _concealed_display_rows(
        self,
        layout: List[VisualLine],
        highlight_buckets: List[List[Int]],
        vis_lo: Int,
        carets: List[Caret],
        bracket_rows: List[Int],
        max_cells: Int,
        mut display_rows: List[String],
        mut cell_maps: List[List[Int]],
        mut cell_counts: List[Int],
    ):
        """Per visual row: the string to paint, its ``byte → cell`` map, and
        the display cell count — appended to the three out-lists, since a
        returned tuple had to be copied apart again, every frame.

        When ``compress_kwargs`` is on, rows that don't hold a caret and sit
        outside every selection (and aren't a bracket-match partner) get their
        redundant ``name=name`` call arguments concealed via
        ``kwarg_conceal``. Every other row — and every row when the feature is
        off or the language has no keyword-arg separator — falls back to the
        raw slice + ``utf8_byte_cell_map``, so the caller can index the arrays
        unconditionally. String/comment spans are read from the row's syntax
        highlights so separators inside literals never trigger a match.

        An uncompressed row is clipped just past ``max_cells`` cells (the
        content width): with wrapping off a row's segment runs to the end
        of the line, and slicing and mapping a minified line's whole tail
        every frame cost per line length, not per screen width. The clip
        keeps the count past the right edge, so an end-of-line annotation
        anchored at it stays off screen, as it would be."""
        var sep = -1
        # Concealing redundant ``name=name`` args collapses bytes to a single
        # ``≡`` cell, which throws off the intra-line diff column alignment in
        # review mode — so leave call args expanded while reviewing.
        if self.compress_kwargs and not self.review_mode:
            sep = kwarg_separator_for_extension(extension_of(self.file_path))
        for visual_index in range(len(layout)):
            var visual_row = layout[visual_index]
            var buf_row = visual_row.line_index
            # Phantom inline-diff (removed) rows have no buffer line; the
            # normal text pass paints nothing for them and ``_paint_phantom_rows``
            # fills them in. Emit empty placeholders so the arrays stay aligned.
            if buf_row < 0:
                display_rows.append(String(""))
                cell_maps.append(List[Int]())
                cell_counts.append(0)
                continue
            var line = self.buffer.line(buf_row)
            var line_n = len(line.as_bytes())
            var start_byte = visual_row.byte_start
            var end_byte = visual_row.byte_end
            var compress = sep >= 0 and start_byte < min(end_byte, line_n) \
                and not _row_is_expanded(buf_row, carets, bracket_rows)
            if not compress and end_byte - start_byte > max_cells:
                # A codepoint is at least one cell, so a segment longer
                # in bytes than the width may run past it: cut it one
                # cell past the right edge.
                end_byte = byte_of_cell_in(
                    line, start_byte, end_byte, max_cells + 1,
                )
            var seg: String
            if start_byte >= line_n:
                seg = String("")
            else:
                seg = byte_slice(line, start_byte, end_byte)
            var seg_n = len(seg.as_bytes())
            if compress:
                # String/comment byte spans (line coordinates) from this
                # row's highlight bucket.
                var literal_spans = List[Tuple[Int, Int]]()
                var visible_index = buf_row - vis_lo
                if visible_index >= 0 and visible_index < len(highlight_buckets):
                    ref bucket = highlight_buckets[visible_index]
                    for bucket_index in range(len(bucket)):
                        var highlight = self.highlights[bucket[bucket_index]]
                        if highlight.attr.fg == SYN_STRING \
                                or highlight.attr.fg == SYN_COMMENT:
                            literal_spans.append((highlight.col_start, highlight.col_end))
                var line_hide = kwarg_conceal_ranges(line, sep, literal_spans)
                # Intersect line-coordinate hide ranges into this segment.
                var seg_hide = List[Tuple[Int, Int]]()
                for hi in range(len(line_hide)):
                    var hide_start = line_hide[hi][0]
                    var hide_end = line_hide[hi][1]
                    if hide_end <= start_byte or hide_start >= end_byte:
                        continue
                    var segment_lo = hide_start - start_byte
                    var segment_hi = hide_end - start_byte
                    if segment_lo < 0:
                        segment_lo = 0
                    if segment_hi > seg_n:
                        segment_hi = seg_n
                    if segment_hi > segment_lo:
                        seg_hide.append((segment_lo, segment_hi))
                if len(seg_hide) > 0:
                    var built = build_concealed_segment(
                        seg, seg_hide, String("≡"),
                    )
                    display_rows.append(built[0])
                    cell_maps.append(built[1].copy())
                    cell_counts.append(built[2])
                    continue
            var cell_map = List[Int](capacity=seg_n)
            cell_counts.append(utf8_cell_map(seg, cell_map))
            cell_maps.append(cell_map^)
            display_rows.append(seg^)

    def _indent_cols(self, row: Int) -> Int:
        """Leading-whitespace width of ``row`` in columns, or ``-1`` when
        the line is blank / all-whitespace (those don't open a scope).
        Tabs count as one indent step (``effective_indent_size``) so a
        tab-indented file ranks the same as a space-indented one. Feeds
        ``_sticky_rows``."""
        var line = self.buffer.line(row)
        var bytes = line.as_bytes()
        var length = len(bytes)
        var lead = leading_indent_bytes(line)
        if lead >= length:
            return -1
        var step = self.editorconfig.effective_indent_size()
        if step < 1:
            step = 1
        var cols = 0
        for offset in range(lead):
            if Int(bytes[offset]) == 9:  # tab → next tab stop
                cols += step - (cols % step)
            else:
                cols += 1
        return cols

    def _line_bracket_delta(self, row: Int) -> Int:
        """Net bracket balance of ``row`` — opens (``([{``) minus closes
        (``)]}``) — skipping anything inside single/double-quoted strings
        and after a ``#`` or ``//`` line comment. Used to find multi-line
        logical lines (an unbalanced opener continues onto the next row).
        Triple-quoted strings aren't modeled, but logical-line edges are
        only probed on dedented structural rows, never docstring bodies."""
        var bytes = self.buffer.line(row).as_bytes()
        var length = len(bytes)
        var depth = 0
        var offset = 0
        var in_squote = False
        var in_dquote = False
        while offset < length:
            var ch = Int(bytes[offset])
            if in_squote:
                if ch == 92:  # backslash escapes the next byte
                    offset += 2
                    continue
                if ch == 39:
                    in_squote = False
                offset += 1
                continue
            if in_dquote:
                if ch == 92:
                    offset += 2
                    continue
                if ch == 34:
                    in_dquote = False
                offset += 1
                continue
            if ch == 35:  # '#' — comment to end of line
                break
            if ch == 47 and offset + 1 < length and Int(bytes[offset + 1]) == 47:  # '//'
                break
            if ch == 39:
                in_squote = True
            elif ch == 34:
                in_dquote = True
            elif ch == 40 or ch == 91 or ch == 123:  # ( [ {
                depth += 1
            elif ch == 41 or ch == 93 or ch == 125:  # ) ] }
                depth -= 1
            offset += 1
        return depth

    def _logical_start(self, row: Int) -> Int:
        """First physical row of the logical line containing ``row``.
        Walks upward while preceding rows leave brackets open (so a
        ``):`` continuation snaps back to the ``def f(`` that opened it).
        Bounded so a stray unbalanced bracket above can't run away."""
        var start = row
        var bal = 0
        var r = row - 1
        var steps = 0
        while r >= 0 and steps < 50:
            bal += self._line_bracket_delta(r)
            if bal > 0:
                start = r  # ``row`` sits inside brackets opened at ``r``
            elif bal < 0:
                break  # a deeper group closed above — boundary reached
            r -= 1
            steps += 1
        return start

    def _logical_end(self, start: Int) -> Int:
        """Last physical row of the logical line beginning at ``start``:
        consume rows until the brackets opened on ``start`` balance out
        (a single-line statement returns ``start`` unchanged). Bounded so
        a naive miscount can't expand without limit."""
        var bal = self._line_bracket_delta(start)
        var e = start
        var r = start
        var line_count = self.buffer.line_count()
        while bal > 0 and r + 1 < line_count and (r - start) < 30:
            r += 1
            bal += self._line_bracket_delta(r)
            e = r
        return e

    def sticky_row_count(self, view: Rect) -> Int:
        """How many sticky-scroll header rows are pinned at the top of the
        viewport right now (0 when the feature is off, the view is too short,
        or the top line has no enclosing scope). The native smooth-scroll
        compositor reads this so it can leave the (fixed) band alone and only
        translate the scrolling body below it. Mirrors the gate + budget the
        ``paint`` sticky block uses."""
        if not self.sticky_scroll:
            return 0
        var content_h = view.height()
        if content_h < 4:
            return 0
        var budget = (content_h - 2) // 2
        if budget > 8:
            budget = 8
        var top_row = self.scroll_y
        if top_row < 0:
            top_row = 0
        return len(self._sticky_rows(top_row, budget))

    def _sticky_rows(self, top: Int, budget: Int) -> List[Int]:
        """Buffer rows to pin above the viewport: the chain of enclosing
        scope headers for the line at ``top`` (the first visible buffer
        row), outermost first. Walk upward collecting each line whose
        indentation is strictly smaller than the running minimum — the
        ``class`` / ``def`` / ``if`` / ``for`` line that opened each
        nesting level. A multi-line header (a broken ``def f(\\n ...\\n):``
        signature, or an opener like ``target = (`` whose body sits below
        it) is grabbed in full: the picked row snaps to its logical start
        and expands to its logical end. Capped at ``budget`` rows; blank
        lines are skipped."""
        var out = List[Int]()
        if budget < 1 or top <= 0:
            return out^
        # Seed the threshold from the topmost non-blank line at/below the
        # viewport top — a blank top line borrows the indent of the first
        # real line it sits above.
        var threshold = -1
        var probe = top
        var line_count = self.buffer.line_count()
        while probe < line_count:
            var ind = self._indent_cols(probe)
            if ind >= 0:
                threshold = ind
                break
            probe += 1
        if threshold <= 0:
            return out^  # top-level line — nothing encloses it
        # Collect ancestor *logical-start* rows, innermost-first.
        var heads = List[Int]()
        var r = top - 1
        while r >= 0 and len(heads) < budget:
            var ind = self._indent_cols(r)
            if ind < 0:
                r -= 1
                continue
            if ind < threshold:
                var start = self._logical_start(r)
                heads.append(start)
                var sind = self._indent_cols(start)
                if sind < 0:
                    sind = ind
                threshold = sind
                if threshold == 0:
                    break
                r = start - 1  # resume above the header, skipping its body
                continue
            r -= 1
        # ``heads`` is innermost-first; paint outermost at the top, each
        # expanded to its full logical span. ``last`` guards against an
        # outer header's span overlapping an inner one.
        var last = -1
        for head_index in range(len(heads) - 1, -1, -1):
            var s = heads[head_index]
            var e = self._logical_end(s)
            var folded_row = s
            while folded_row <= e and len(out) < budget:
                if folded_row > last:
                    out.append(folded_row)
                    last = folded_row
                folded_row += 1
        return out^

    def _paint_phantom_rows(
        self, mut canvas: Canvas, view: Rect, layout: List[VisualLine],
        selection_active: Bool, selection_s_line: Int, selection_e_line: Int, selection_eol: Bool,
        selected_attr: Attr,
    ):
        """Fill the inline-diff *removed* (phantom) rows. Real rows are
        painted by the normal pass (which skips ``line_index < 0``); these have
        no buffer line, so we paint them here: a red wash, a red change bar,
        no line number, and the removed line's own (before-file) syntax.
        ``byte_start`` on a phantom ``VisualLine`` carries its index into
        ``diff_phantom_text`` / ``diff_phantom_highlights``.

        When ``selection_active``, a phantom row that falls inside the primary
        selection is recolored with ``selected_attr`` so it reads as selected —
        the same rows ``_diff_selection_text`` splices into the copy. A
        phantom block ``diff_phantom_buckets[a]`` renders just before row
        ``a``; the anchoring row is the first real row at or below it in the
        layout (its ``line_index``), or the buffer's end for an EOF block."""
        var painter = Painter(view)
        var total_gutter = self._total_gutter()
        var right_gutter = self._right_gutter()
        var text_x0 = view.a.x + total_gutter
        var content_right = view.b.x - right_gutter
        # The change bar sits in the git-changes gutter column; with that
        # column off, phantom rows get none.
        var g = self._gutters()
        var git_gutter = g.git
        var bar_x = view.a.x + g.git_x()
        for screen_row in range(len(layout)):
            if layout[screen_row].line_index >= 0:
                continue
            var p_index = layout[screen_row].byte_start
            if p_index < 0 or p_index >= len(self.diff_phantom_text):
                continue
            var y = view.a.y + screen_row
            var removed_attr = Attr(SYN_IDENT, DIFF_REM_BG)
            painter.fill(
                canvas, Rect(view.a.x, y, content_right, y + 1),
                String(" "), removed_attr,
            )
            if git_gutter > 0:
                _ = painter.put_text(
                    canvas, Point(bar_x, y), String("▌"), Attr(LIGHT_RED, DIFF_REM_BG),
                )
            # Horizontal scroll: real rows are sliced at byte ``scroll_x``, so
            # slice the removed line the same way (snapped to a codepoint
            # boundary of *its* text) and shift its byte-keyed spans to match.
            var full = self.diff_phantom_text[p_index]
            var skip = 0
            if self.scroll_x > 0:
                var full_n = len(full.as_bytes())
                if self.scroll_x >= full_n:
                    skip = full_n
                else:
                    skip = utf8_byte_of_cell(
                        full, utf8_cell_of_byte(full, self.scroll_x),
                    )
            var text = byte_slice(full, skip, len(full.as_bytes()))
            _ = painter.put_text(canvas, Point(text_x0, y), text, removed_attr)
            # Before-file syntax overlay (fg only, keep the red wash bg).
            if p_index < len(self.diff_phantom_highlights) \
                    and len(self.diff_phantom_highlights[p_index]) > 0:
                var b2c = List[Int]()
                var cells = utf8_cell_map(text, b2c)
                for highlight_index in range(len(self.diff_phantom_highlights[p_index])):
                    var highlight = self.diff_phantom_highlights[p_index][highlight_index]
                    var span = _span_cells(
                        b2c, cells, highlight.col_start - skip, highlight.col_end - skip,
                    )
                    for cell in range(span[0], span[1]):
                        var sx = text_x0 + cell
                        if sx >= content_right:
                            break
                        var current = canvas.attr_at(sx, y)
                        var na: Attr
                        if (highlight.attr.color_mode & FG_TRUECOLOR) != 0:
                            na = current.with_fg_rgb(highlight.attr.fg_rgb)
                        else:
                            na = current.with_fg(highlight.attr.fg)
                        canvas.set_attr(sx, y, na.with_style(highlight.attr.style))
            # Intra-line emphasis: a stronger red on the characters that
            # actually changed within this (modified) line.
            if p_index < len(self.diff_phantom_emphasis) \
                    and len(self.diff_phantom_emphasis[p_index]) > 0:
                var emphasis_cell_map = List[Int]()
                var emphasis_cells = utf8_cell_map(text, emphasis_cell_map)
                for emphasis_index in range(len(self.diff_phantom_emphasis[p_index])):
                    var emphasis_range = self.diff_phantom_emphasis[p_index][emphasis_index]
                    var span = _span_cells(
                        emphasis_cell_map, emphasis_cells, emphasis_range[0] - skip, emphasis_range[1] - skip,
                    )
                    for cell in range(span[0], span[1]):
                        var sx = text_x0 + cell
                        if sx >= content_right:
                            break
                        var current = canvas.attr_at(sx, y)
                        canvas.set_attr(sx, y, current.with_bg(DIFF_REM_EMPH))
            # Selection wash: when this phantom row is inside the primary
            # selection, recolor it like a selected line (same rule as
            # ``_diff_selection_text``). A trailing marker cell shows the
            # removed line's newline is part of the selection too.
            if selection_active:
                var anchor = self.buffer.line_count()
                for below in range(screen_row + 1, len(layout)):
                    if layout[below].line_index >= 0:
                        anchor = layout[below].line_index
                        break
                var in_selection: Bool
                if anchor < self.buffer.line_count():
                    in_selection = selection_s_line < anchor and anchor <= selection_e_line
                else:
                    in_selection = selection_eol \
                        and selection_e_line == self.buffer.line_count() - 1
                if in_selection:
                    var text_cell_count = text_cells(text)
                    var cell = 0
                    while cell <= text_cell_count:
                        var sx = text_x0 + cell
                        if sx >= content_right:
                            break
                        if cell < text_cell_count:
                            painter.set_attr(canvas, sx, y, selected_attr)
                        else:
                            painter.set(
                                canvas, sx, y, Cell(String(" "), selected_attr, 1),
                            )
                        cell += 1

    def paint(self, mut canvas: Canvas, view: Rect, focused: Bool):
        # Nothing to draw when the host workspace has collapsed (e.g.
        # the debug pane is maximized and the editor area shrinks to
        # zero or negative height). Without this early return,
        # ``content_h = view.height()`` becomes negative, and the
        # negative value sails past ``wrap_lines``'s ``max_rows >= 0``
        # gate to walk the entire buffer every frame — ~200 ms on a
        # large file, enough to peg the main loop at 100 % CPU.
        if view.is_empty():
            return
        # Default text: LIGHT_GREEN on BLUE — identifiers / variables
        # are the bulk of "unhighlighted" tokens in code, so this is
        # what every scope-less span lands as. Keywords / strings /
        # comments / numbers / operators paint over this via the
        # highlight overlay; ``YELLOW`` stays reserved for tokens
        # that *want* to stand out against the green baseline (e.g.
        # the exec-line marker in the gutter, dirty-buffer asterisk,
        # selection inversion below).
        var attr = Attr(SYN_IDENT, EDITOR_BG)
        var selected_attr = Attr(SYN_IDENT, CYAN)
        # Single Painter for the entire editor view. Every gutter,
        # text, caret, and overlay write below routes through it so an
        # over-long highlight or a stray cell write at the right edge
        # can't bleed into the neighboring window's chrome.
        var painter = Painter(view)
        painter.fill(canvas, view, String(" "), attr)
        # Stacked left gutters: line-number gutter sits at the very
        # left (right-aligned, one trailing space), then the debugger
        # gutter (breakpoint dot and exec arrow, owned by Desktop),
        # then the optional blame gutter ("<sha> <author>"), then the
        # git-changes column. Any of them can be zero-width.
        var g = self._gutters()
        var dap_gutter = g.dap
        var line_number_gutter = g.line_numbers
        var git_gutter = g.git
        var blame_gutter = g.blame
        var test_gutter = g.test
        var right_gutter = self._right_gutter()
        var total_gutter = g.total()
        var text_x0 = view.a.x + total_gutter
        var content_right = view.b.x - right_gutter
        var content_bottom = view.b.y
        var content_h = view.height()
        var content_w = view.width() - total_gutter - right_gutter
        if content_w < 1:
            content_w = 1
        # Layout drives every per-screen-row decision below: with soft-
        # wrap off it's a 1:1 mapping (one tuple per buffer row from
        # ``scroll_y``); with soft-wrap on each buffer row produces one
        # tuple per visual segment.
        var layout = self._layout_lines(content_h, content_w)
        # Gutter pass — debugger markers + line numbers, both painted
        # before the text overlay so they aren't clobbered downstream.
        # Markers / line numbers are only stamped on the *first* visual
        # segment of each buffer row (start_byte == 0 in the segment, AND
        # this segment isn't a continuation row produced by soft-wrap).
        if total_gutter > 0:
            var gutter_attr = Attr(EDITOR_FG, EDITOR_BG)
            var breakpoint_attr = Attr(LIGHT_RED, EDITOR_BG)
            var exec_attr = Attr(LIGHT_YELLOW, EDITOR_BG)
            var number_attr = Attr(DARK_GRAY, EDITOR_BG)
            for screen_row in range(len(layout)):
                var buf_row = layout[screen_row].line_index
                var seg_start = layout[screen_row].byte_start
                var row_y = view.a.y + screen_row
                for gx in range(total_gutter):
                    painter.set(
                        canvas, view.a.x + gx, row_y,
                        Cell(String(" "), gutter_attr, 1),
                    )
                # Each layout entry is the *first* visual segment of its
                # buffer row when either wrapping is off (one segment per
                # row) or this segment starts at byte 0 of the row.
                var is_first_seg = (self.wrap_mode == WRAP_NONE) or (seg_start == 0)
                # ``buf_row < 0`` marks a phantom diff row (a removed line in
                # the review's inline diff): it belongs to no buffer line, so
                # it gets no line number — the blank gutter is what visually
                # distinguishes it from the real, numbered lines.
                var marked = is_first_seg and self.buffer.is_marked(buf_row)
                if marked:
                    # Bookmark: a block behind the number, leaving the
                    # separator column (the whole cell with no numbers).
                    for gx in range(max(line_number_gutter - 1, 1)):
                        painter.set(
                            canvas, view.a.x + gx, row_y,
                            Cell(String(" "), _bookmark_attr(), 1),
                        )
                if self.line_numbers and is_first_seg and buf_row >= 0:
                    var number_str = String(buf_row + 1)
                    var number_w = len(number_str.as_bytes())
                    # Right-align inside the line-number gutter, leaving
                    # the trailing column as a one-cell separator.
                    var sx = view.a.x + (line_number_gutter - 1) - number_w
                    if sx < view.a.x:
                        sx = view.a.x
                    _ = painter.put_text(
                        canvas, Point(sx, row_y), number_str,
                        _bookmark_attr() if marked else number_attr,
                    )
                if dap_gutter > 0 and is_first_seg:
                    for breakpoint_line_index in range(len(self.breakpoint_lines)):
                        if self.breakpoint_lines[breakpoint_line_index] == buf_row:
                            # Per-row color:
                            #   * disabled BP   → DARK_GRAY (parked)
                            #   * conditional   → LIGHT_YELLOW (gates on expression)
                            #   * otherwise     → LIGHT_RED (default firing BP)
                            # The two metadata lists are populated in
                            # lockstep with ``breakpoint_lines`` by the
                            # Desktop's ``dap_tick``; a length mismatch
                            # falls back to the plain red default.
                            var dot_attr = breakpoint_attr
                            if breakpoint_line_index < len(self.breakpoint_enabled) \
                                    and not self.breakpoint_enabled[breakpoint_line_index]:
                                dot_attr = Attr(DARK_GRAY, EDITOR_BG)
                            elif breakpoint_line_index < len(self.breakpoint_conditional) \
                                    and self.breakpoint_conditional[breakpoint_line_index]:
                                dot_attr = Attr(LIGHT_YELLOW, EDITOR_BG)
                            painter.set(
                                canvas, view.a.x + g.dap_x(), row_y,
                                Cell(String("●"), dot_attr, 1),
                            )
                            break
                    if buf_row == self.exec_line:
                        var ax = view.a.x + g.dap_x() \
                            + (1 if dap_gutter >= 2 else 0)
                        painter.set(canvas, ax, row_y, Cell(String("▶"), exec_attr, 1))
                if git_gutter > 0 and is_first_seg \
                        and buf_row >= 0 \
                        and buf_row < len(self.git_change_lines):
                    var status = self.git_change_lines[buf_row]
                    var gx = view.a.x + g.git_x()
                    if status != GIT_CHANGE_NONE:
                        # In review every changed buffer row is the *new*
                        # side of a change (the old text of a modified line is
                        # its own red phantom row), so the bar is green. The
                        # plain editor keeps the neutral foreground bar.
                        var bar_fg = EDITOR_FG
                        if self.review_mode:
                            bar_fg = LIGHT_GREEN
                        var bar_attr = Attr(bar_fg, EDITOR_BG)
                        painter.set(canvas, gx, row_y, Cell(String("│"), bar_attr, 1))
                    elif not self.review_mode \
                            and buf_row < len(self.git_deleted_below) \
                            and self.git_deleted_below[buf_row]:
                        # Lines were deleted just below this row (a pure
                        # deletion with no replacement). Mark the row above
                        # with a red ``_`` — reads as "content removed here";
                        # clicking it opens the revert popup to restore them.
                        # (Review mode draws its own red phantom rows for
                        # deletions, so the underscore is suppressed there.)
                        painter.set(
                            canvas, gx, row_y,
                            Cell(String("_"), Attr(LIGHT_RED, EDITOR_BG), 1),
                        )
                if blame_gutter > 0 and is_first_seg \
                        and buf_row >= 0 \
                        and buf_row < len(self.blame_lines):
                    var blame = self.blame_lines[buf_row]
                    var blame_x = view.a.x + g.blame_x()
                    # Blame columns: clip to ``[blame_x, blame_x + blame_gutter - 1)``
                    # via a sub-painter so a long author/commit can't
                    # bleed into the trailing separator or the text.
                    var blame_painter = painter.sub(
                        Rect(blame_x, row_y, blame_x + blame_gutter - 1, row_y + 1),
                    )
                    _ = blame_painter.put_text(
                        canvas, Point(blame_x, row_y), blame.short_sha, number_attr,
                    )
                    var ax = blame_x + 8 + 1
                    _ = blame_painter.put_text(
                        canvas, Point(ax, row_y), blame.author, number_attr,
                    )
                # Test run-icon: green ▶ at the right end of the gutter
                # (just left of the text) on each detected-test row. Green
                # distinguishes it from the yellow exec-arrow above.
                if test_gutter > 0 and is_first_seg:
                    for ref test_row in self.test_rows:
                        if test_row == buf_row:
                            var test_x = view.a.x + g.test_x()
                            painter.set(
                                canvas, test_x, row_y,
                                Cell(String("▶"), Attr(LIGHT_GREEN, EDITOR_BG), 1),
                            )
                            break
        # Right-side gutter: a fixed-height projection of the whole
        # file, independent of ``scroll_y``. ``_paint_right_gutter``
        # handles slicing + per-source priority — see
        # ``_minimap_attr_for_slice`` for the source registry.
        if right_gutter > 0:
            self._paint_right_gutter(canvas, painter, view, content_h)
        # Per-row state the text + overlay passes share. The syntax-highlight
        # buckets and caret list are built up front because the keyword-arg
        # conceal pre-pass needs them to decide what to hide.
        var all_carets_paint = self._all_carets_asc()
        var highlight_buckets = List[List[Int]]()
        # Spell + diagnostic overlays index these by row the same way the
        # syntax pass uses ``highlight_buckets`` — built once here instead of
        # rescanning every spell highlight / diagnostic for each visible row.
        var spell_buckets = List[List[Int]]()
        var diagnostic_buckets = List[List[Int]]()
        var color_buckets = List[List[Int]]()
        var vis_lo = 0
        # First real (non-phantom) buffer row in the layout — phantom diff
        # rows carry ``line_index = -1`` and must not skew the bucket range.
        var first_real = -1
        for li in range(len(layout)):
            if layout[li].line_index >= 0:
                first_real = layout[li].line_index
                break
        if first_real >= 0:
            vis_lo = first_real
            var vis_hi = first_real
            for li in range(len(layout)):
                var r = layout[li].line_index
                if r < 0:
                    continue
                if r < vis_lo:
                    vis_lo = r
                if r > vis_hi:
                    vis_hi = r
            for _ in range(vis_hi - vis_lo + 1):
                highlight_buckets.append(List[Int]())
                spell_buckets.append(List[Int]())
                diagnostic_buckets.append(List[Int]())
                color_buckets.append(List[Int]())
            # Syntax highlights through the row index: O(visible spans),
            # not a pass over the whole file's every frame.
            if self._hl_indexed():
                var in_order = len(self._highlight_order) == 0
                for row in range(vis_lo, min(vis_hi + 1, len(self._highlight_row_start) - 1)):
                    for ordered_index in range(Int(self._highlight_row_start[row]), Int(self._highlight_row_start[row + 1])):
                        highlight_buckets[row - vis_lo].append(
                            ordered_index if in_order else self._highlight_order[ordered_index],
                        )
            else:
                for highlight_index in range(len(self.highlights)):
                    var r = self.highlights.row(highlight_index)
                    if r >= vis_lo and r <= vis_hi:
                        highlight_buckets[r - vis_lo].append(highlight_index)
            for color_index in range(len(self.color_highlights)):
                var r = self.color_highlights[color_index].row
                if r >= vis_lo and r <= vis_hi:
                    color_buckets[r - vis_lo].append(color_index)
            # Spell highlights are built top to bottom, so in row order:
            # binary-search the first visible one.
            var spell_lo = 0
            var spell_hi = len(self.spell_highlights)
            while spell_lo < spell_hi:
                var mid = (spell_lo + spell_hi) // 2
                if self.spell_highlights[mid].row < vis_lo:
                    spell_lo = mid + 1
                else:
                    spell_hi = mid
            for spell_index in range(spell_lo, len(self.spell_highlights)):
                var r = self.spell_highlights[spell_index].row
                if r > vis_hi:
                    break
                spell_buckets[r - vis_lo].append(spell_index)
            for diagnostic_index in range(len(self.diagnostics)):
                ref visible_diagnostic = self.diagnostics[diagnostic_index]
                for row in range(max(visible_diagnostic.start_row, vis_lo), min(visible_diagnostic.end_row, vis_hi) + 1):
                    diagnostic_buckets[row - vis_lo].append(diagnostic_index)
        # Bracket-match partner rows stay expanded too, so the pair highlight
        # lands on real geometry; same guard as the bracket overlay below.
        var bracket_rows = List[Int]()
        # Computed once here and reused by the bracket overlay below — the
        # cursor can't move within a single paint, so a second call would
        # rescan the buffer for the identical result.
        var bracket_match = Optional[Tuple[Int, Int, Int, Int]]()
        if focused and not self.has_extra_carets() \
                and not self.has_selection():
            bracket_match = self._find_bracket_match_at_cursor()
            if bracket_match:
                var bracket_pair = bracket_match.value()
                bracket_rows.append(bracket_pair[0])
                bracket_rows.append(bracket_pair[2])
        # Conceal pre-pass: per visual row, the string to paint plus its
        # byte→cell map and cell count — raw on caret/selection/bracket rows,
        # keyword-arg-compressed elsewhere when ``compress_kwargs`` is on. The
        # text pass and every overlay below index these so they stay aligned
        # with what's actually drawn.
        var display_rows = List[String]()
        var cell_maps = List[List[Int]]()
        var cell_counts = List[Int]()
        self._concealed_display_rows(
            layout, highlight_buckets, vis_lo, all_carets_paint, bracket_rows,
            content_w, display_rows, cell_maps, cell_counts,
        )
        # Text pass — paint each row's (possibly concealed) display string.
        # ``layout`` already accounts for ``indent_cells``; clip to the text
        # column so the gutters are left untouched.
        var text_view = Rect(text_x0, view.a.y, content_right, content_bottom)
        var text_painter = Painter(text_view)
        for segment_index in range(len(layout)):
            _ = text_painter.put_text(
                canvas,
                Point(
                    text_view.a.x + layout[segment_index].indent_cells,
                    text_view.a.y + segment_index,
                ),
                display_rows[segment_index], attr,
            )
        # Per-row overlay loop. Highlights and spell-check sit between text
        # and selection, so the visual order is text → syntax → spell →
        # selection → cursor. The per-row ``cell_maps`` / ``cell_counts``
        # (built above) are what these overlays index; selection moved out
        # to a separate pass below.
        # Match-highlight setup: when a non-trivial single-line
        # selection is active (and there are no multi-carets in
        # play), every byte-equal occurrence of the selected text in
        # the visible rows gets recolored below — same idea as
        # VSCode's "highlight matches of selection". Multi-line
        # selections and very short / all-whitespace selections are
        # excluded because the noise would outweigh the help.
        var match_active = False
        var match_needle = String("")
        var match_needle_n = 0
        var match_selection_row = 0
        var match_selection_byte = 0
        var match_attr = Attr(LIGHT_GREEN, MAGENTA)
        if self.has_selection() and not self.has_extra_carets():
            var selection_norm = self.selection()
            if selection_norm[0] == selection_norm[2] and selection_norm[3] > selection_norm[1]:
                var cand = byte_slice(
                    self.buffer.line(selection_norm[0]), selection_norm[1], selection_norm[3],
                )
                var cand_bytes = cand.as_bytes()
                var cand_n = len(cand_bytes)
                var is_blank = True
                for ci in range(cand_n):
                    var b = Int(cand_bytes[ci])
                    if b != 32 and b != 9:
                        is_blank = False
                        break
                if cand_n >= 2 and not is_blank:
                    match_active = True
                    match_needle = cand
                    match_needle_n = cand_n
                    match_selection_row = selection_norm[0]
                    match_selection_byte = selection_norm[1]
        # Loop-invariant (a chain of getenv lookups); evaluate once.
        var diagnostic_extended = terminal_supports_extended_underline()
        for screen_row in range(len(layout)):
            var buf_row = layout[screen_row].line_index
            # Phantom inline-diff (removed) rows have no buffer line — they're
            # painted entirely by ``_paint_phantom_rows``; skip every per-row
            # overlay here (and avoid the out-of-range ``buffer.line(-1)``).
            if buf_row < 0:
                continue
            var start_byte = layout[screen_row].byte_start
            var end_byte = layout[screen_row].byte_end
            var seg_x0 = text_x0 + layout[screen_row].indent_cells
            var line = self.buffer.line(buf_row)
            # ``cell_maps`` / ``cell_counts`` come from the conceal pre-pass:
            # the map has one entry per *raw* segment byte (so highlight byte
            # offsets index it directly), and concealed bytes collapse to the
            # display cell they sit in — overlays land on the painted text.
            ref visible_cell_map = cell_maps[screen_row]
            var visible_cell_count = cell_counts[screen_row]
            var segment_y = view.a.y + screen_row
            # Syntax-highlight overlay: change the attr on cells covered by
            # any highlight that targets this buffer row. Glyphs come from
            # the text pass above; we only adjust attributes here.
            ref row_bucket = highlight_buckets[buf_row - vis_lo]
            for highlight_index in row_bucket:
                var highlight = self.highlights[highlight_index]
                var hl_cells = _span_cells(
                    visible_cell_map, visible_cell_count, highlight.col_start - start_byte, highlight.col_end - start_byte,
                )
                if hl_cells[0] >= hl_cells[1]:
                    continue
                # Walk by codepoint via the cell map: each new cell column
                # we hit gets recolored exactly once even though several
                # bytes feed into it.
                _paint_attr_span(
                    canvas, painter, seg_x0, content_right, segment_y, hl_cells,
                    highlight.attr,
                )
            # documentColor swatch overlay: recolor the color literal's
            # cells to the literal's actual color (truecolor bg).
            ref color_bucket = color_buckets[buf_row - vis_lo]
            for color_position in range(len(color_bucket)):
                ref color_highlight = self.color_highlights[color_bucket[color_position]]
                var color_cells = _span_cells(
                    visible_cell_map, visible_cell_count, color_highlight.col_start - start_byte, color_highlight.col_end - start_byte,
                )
                if color_cells[0] >= color_cells[1]:
                    continue
                _paint_attr_span(
                    canvas, painter, seg_x0, content_right, segment_y, color_cells,
                    color_highlight.attr,
                )
            # Spell-check overlay: same byte-to-cell mapping as the
            # syntax pass above. A misspelling can sit on any token, so
            # — like the diagnostic pass below — read the cell's syntax
            # attr and layer the squiggle (style + underline color, and
            # the red fg on terminals without a separate underline
            # color) onto it.
            ref spell_bucket = spell_buckets[buf_row - vis_lo]
            for spell_position in range(len(spell_bucket)):
                ref spell_highlight = self.spell_highlights[spell_bucket[spell_position]]
                var spell_cells = _span_cells(
                    visible_cell_map, visible_cell_count, spell_highlight.col_start - start_byte, spell_highlight.col_end - start_byte,
                )
                if spell_cells[0] >= spell_cells[1]:
                    continue
                var curly = (spell_highlight.attr.style & STYLE_UNDERLINE_CURLY) != 0
                for cell_off in range(spell_cells[0], spell_cells[1]):
                    var spell_x = seg_x0 + cell_off
                    if spell_x >= content_right:
                        break
                    var cell_attr = canvas.attr_at(spell_x, segment_y) \
                        .add_style(spell_highlight.attr.style)
                    if curly:
                        cell_attr = cell_attr.with_underline_color(
                            spell_highlight.attr.underline_color,
                        )
                    else:
                        cell_attr = cell_attr.with_fg(spell_highlight.attr.fg)
                    painter.set_attr(canvas, spell_x, segment_y, cell_attr)
            # Diagnostic overlay: third underline pass. Like spell, a
            # diagnostic can land anywhere (operators, identifiers,
            # even whitespace), so we read
            # the existing cell attr, OR in the underline + set the
            # underline_color, and write back. That preserves the
            # syntax color underneath while making severity readable
            # via the squiggle color.
            ref diagnostic_bucket = diagnostic_buckets[buf_row - vis_lo]
            for db in range(len(diagnostic_bucket)):
                ref diagnostic = self.diagnostics[diagnostic_bucket[db]]
                var d_lo = _diagnostic_byte_start_for_row(diagnostic, buf_row)
                var d_hi = _diagnostic_byte_end_for_row(
                    diagnostic, buf_row, len(line.as_bytes()),
                )
                var d_cells = _span_cells(
                    visible_cell_map, visible_cell_count, d_lo - start_byte, d_hi - start_byte,
                )
                if d_cells[0] >= d_cells[1]:
                    continue
                var underline_color = _diagnostic_underline_color(diagnostic.severity)
                var add_style: UInt8
                if diagnostic_extended:
                    add_style = STYLE_UNDERLINE | STYLE_UNDERLINE_CURLY
                else:
                    add_style = STYLE_UNDERLINE
                for cell_off in range(d_cells[0], d_cells[1]):
                    var diagnostic_x = seg_x0 + cell_off
                    if diagnostic_x >= content_right:
                        break
                    var existing = canvas.attr_at(diagnostic_x, segment_y)
                    var new_attr = existing.add_style(add_style) \
                        .with_underline_color(Int16(underline_color))
                    if not diagnostic_extended:
                        # Legacy underline picks up the foreground
                        # color, so override fg to make the severity
                        # visible on its own.
                        new_attr = new_attr.with_fg(underline_color)
                    painter.set_attr(canvas, diagnostic_x, segment_y, new_attr)
            # Document-link overlay: underline the link spans (LSP
            # documentLink). Read the existing cell attr and OR in
            # STYLE_UNDERLINE so the syntax color underneath is kept;
            # Cmd+click on the span opens the target (host-side).
            for link_index in range(len(self.document_links)):
                ref link = self.document_links[link_index]
                if buf_row < link.start_line or buf_row > link.end_line:
                    continue
                var link_line_length = len(line.as_bytes())
                var link_lo = link.start_char if buf_row == link.start_line else 0
                var link_hi = link.end_char if buf_row == link.end_line else link_line_length
                var link_cells = _span_cells(
                    visible_cell_map, visible_cell_count, link_lo - start_byte, link_hi - start_byte,
                )
                if link_cells[0] >= link_cells[1]:
                    continue
                for cell_off in range(link_cells[0], link_cells[1]):
                    var link_x = seg_x0 + cell_off
                    if link_x >= content_right:
                        break
                    var link_attr = canvas.attr_at(link_x, segment_y).add_style(
                        STYLE_UNDERLINE,
                    )
                    painter.set_attr(canvas, link_x, segment_y, link_attr)
            # Match-highlight overlay: byte-equality search of the
            # selection text within this row's visible segment. Sits
            # before the selection pass below so the actual selection
            # still visually dominates; the single occurrence at the
            # selection's own byte offset is skipped. Search starts
            # ``needle_n - 1`` bytes before ``start_byte`` so a needle
            # crossing a soft-wrap boundary still partially highlights
            # on this side.
            if match_active:
                var line_bytes = line.as_bytes()
                var line_length = len(line_bytes)
                var needle_bytes = match_needle.as_bytes()
                var search_lo = start_byte - (match_needle_n - 1)
                if search_lo < 0:
                    search_lo = 0
                var search_hi = end_byte
                if search_hi > line_length - match_needle_n + 1:
                    search_hi = line_length - match_needle_n + 1
                var match_start = search_lo
                while match_start < search_hi:
                    var matched = True
                    for offset in range(match_needle_n):
                        if line_bytes[match_start + offset] != needle_bytes[offset]:
                            matched = False
                            break
                    if matched:
                        if not (buf_row == match_selection_row \
                                and match_start == match_selection_byte):
                            _paint_attr_span(
                                canvas, painter, seg_x0, content_right, segment_y,
                                _span_cells(
                                    visible_cell_map, visible_cell_count,
                                    match_start - start_byte,
                                    match_start + match_needle_n - start_byte,
                                ),
                                match_attr,
                            )
                        match_start += match_needle_n
                    else:
                        match_start += 1
            # Document-highlight overlay: LSP occurrences of the symbol
            # under the cursor. Same byte→cell recolor as the syntax pass,
            # driven by explicit ranges rather than byte-equality. Painted
            # after match-highlight so both can coexist (they usually
            # agree); sits before the selection pass so the selection still
            # dominates visually.
            for occurrence_index in range(len(self.occurrence_ranges)):
                ref occurrence = self.occurrence_ranges[occurrence_index]
                if buf_row < occurrence.start_line or buf_row > occurrence.end_line:
                    continue
                var occurrence_line_length = len(line.as_bytes())
                var occurrence_lo = occurrence.start_char if buf_row == occurrence.start_line else 0
                var occurrence_hi = occurrence.end_char if buf_row == occurrence.end_line else occurrence_line_length
                var occurrence_cells = _span_cells(
                    visible_cell_map, visible_cell_count, occurrence_lo - start_byte, occurrence_hi - start_byte,
                )
                if occurrence_cells[0] >= occurrence_cells[1]:
                    continue
                _paint_attr_span(
                    canvas, painter, seg_x0, content_right, segment_y, occurrence_cells,
                    match_attr,
                )
            # End-of-line virtual annotations (inlay hints + code lens).
            # Only on the last visual segment of a buffer row so a
            # soft-wrapped line shows them once, at the true line end.
            if end_byte >= len(line.as_bytes()):
                var note = String("")
                for lens_index in range(len(self.codelens_notes)):
                    if self.codelens_notes[lens_index].start_line == buf_row:
                        if len(note.as_bytes()) > 0:
                            note = note + String("  ")
                        note = note + self.codelens_notes[lens_index].new_text
                for inlay_index in range(len(self.inlay_notes)):
                    if self.inlay_notes[inlay_index].start_line == buf_row:
                        if len(note.as_bytes()) > 0:
                            note = note + String("  ")
                        note = note + self.inlay_notes[inlay_index].new_text
                for value_index in range(len(self.inline_value_notes)):
                    if self.inline_value_notes[value_index].start_line == buf_row:
                        if len(note.as_bytes()) > 0:
                            note = note + String("  ")
                        note = note + self.inline_value_notes[value_index].new_text
                # LSP foldingRange: a collapsed region's start line shows a
                # dim ``⋯N`` (N = hidden line count) so the fold is visible.
                for fold_index in range(len(self.folded_starts)):
                    if self.folded_starts[fold_index] == buf_row:
                        var fold_end = self._fold_end_for_start(buf_row)
                        if fold_end > buf_row:
                            if len(note.as_bytes()) > 0:
                                note = note + String("  ")
                            note = note + String("⋯") + String(fold_end - buf_row)
                        break
                if len(note.as_bytes()) > 0:
                    var note_attr = Attr(DARK_GRAY, EDITOR_BG)
                    var note_x = seg_x0 + visible_cell_count + 2
                    # One clipped ``put_text`` so wide glyphs advance two
                    # cells, as everywhere else.
                    _ = painter.sub(
                        Rect(note_x, segment_y, content_right, segment_y + 1)
                    ).put_text(canvas, Point(note_x, segment_y), note, note_attr)
                # LSP inline-completion ghost text: dim, right after the
                # caret. Only on its anchor row, only while the caret is
                # still at the anchor, and only when that anchor is at
                # end-of-line (so the ghost can't overlap real text).
                if len(self.inline_completion_text.as_bytes()) > 0 \
                        and buf_row == self.inline_completion_row \
                        and self.selections[0].row \
                            == self.inline_completion_row \
                        and self.selections[0].col \
                            == self.inline_completion_col \
                        and self.inline_completion_col >= len(line.as_bytes()):
                    var bytes = self.inline_completion_text.as_bytes()
                    var ghost_length = len(bytes)
                    for ghost_index in range(len(bytes)):
                        if bytes[ghost_index] == 0x0A:  # first line only
                            ghost_length = ghost_index
                            break
                    var ghost_x = seg_x0 + visible_cell_count
                    var ghost_attr = Attr(DARK_GRAY, EDITOR_BG)
                    _ = painter.sub(
                        Rect(ghost_x, segment_y, content_right, segment_y + 1)
                    ).put_text(
                        canvas, Point(ghost_x, segment_y),
                        byte_slice(self.inline_completion_text, 0, ghost_length),
                        ghost_attr,
                    )
        # Selection pass — one ``paint_selection_overlay`` call per
        # caret with a non-empty selection. ``extend_past_eol`` opts
        # into the editor's "show the trailing newline" UX, so empty
        # rows in the middle of a multi-line selection still paint a
        # one-cell marker.
        for ci in range(len(all_carets_paint)):
            var c = all_carets_paint[ci]
            if c.row == c.anchor_row and c.col == c.anchor_col:
                continue
            var caret_selection = Selection(
                True, False,
                c.anchor_row, c.anchor_col, c.row, c.col,
            )
            paint_selection_overlay(
                canvas, text_view, self.buffer.lines, layout,
                0, len(layout), caret_selection, selected_attr,
                extend_past_eol=True,
            )
        # Whole-line copy flash: a brief green overlay on the line that
        # ``copy_to_clipboard`` just grabbed with no selection. Spans every
        # visual row of the line, so under soft/smart wrap the user sees the
        # full extent of what was copied. Timed from ``monotonic_ms()`` here
        # (both frontends repaint ≤50 ms, the same cadence the caret blink
        # relies on) and stops painting once the lifetime elapses; the stale
        # ``_copy_flash_line`` is harmless.
        if self._copy_flash_line >= 0:
            var flash_elapsed = monotonic_ms() - self._copy_flash_start_ms
            if flash_elapsed >= 0 \
                    and flash_elapsed < _COPY_FLASH_DURATION_MS \
                    and self._copy_flash_line < len(self.buffer.lines):
                var flash_line_n = len(
                    self.buffer.lines[self._copy_flash_line].as_bytes()
                )
                var flash_selection = Selection(
                    True, False,
                    self._copy_flash_line, 0,
                    self._copy_flash_line, flash_line_n,
                )
                paint_selection_overlay(
                    canvas, text_view, self.buffer.lines, layout,
                    0, len(layout), flash_selection, Attr(BLACK, LIGHT_GREEN),
                    extend_past_eol=False,
                )
        # Bracket-match overlay: when the primary caret sits on / right
        # after a bracket and the matching one exists, recolor both
        # with ``bracket_attr``. White-on-magenta + bold is distinct
        # from the cursor (the theme caret block), selection (LIGHT_GREEN on
        # CYAN), and search-match (LIGHT_GREEN on MAGENTA — same bg
        # but the fg differs and bracket-match is single-cell so
        # confusion is low). Skipped during selection / multi-cursor
        # because the visual would compete with the selection overlay
        # and add no navigation value. The cursor block below repaints
        # the source-side cell with the caret colors so the cursor stays
        # readable when it sits *on* the source bracket.
        if bracket_match:
            var p = bracket_match.value()
            var bracket_attr = Attr(
                WHITE, MAGENTA, STYLE_BOLD,
            )
            self._paint_attr_at(
                canvas, painter, view, layout, text_x0,
                content_right, content_bottom,
                p[0], p[1], bracket_attr,
            )
            self._paint_attr_at(
                canvas, painter, view, layout, text_x0,
                content_right, content_bottom,
                p[2], p[3], bracket_attr,
            )
        # Cursor block: a reverse-video cell on every caret position
        # when the editor is focused. The primary and any extras paint
        # identically — the user reads "this line is the focus" from
        # the cursor's color, not from any difference between primary
        # and secondary carets. ``caret_visible`` is the blink gate
        # (always True when blinking is off) — the dark half of a blink
        # cycle simply skips the block so the underlying cell shows.
        if focused and self.caret_visible:
            for ci in range(len(all_carets_paint)):
                var c = all_carets_paint[ci]
                self._paint_one_caret(
                    canvas, painter, view, layout, text_x0,
                    content_right, content_bottom,
                    c.row, c.col,
                )
        # Sticky scroll: pin the enclosing-scope headers (class / def /
        # block openers) for the top visible line to the top rows of the
        # editor, overlaying the scrolled content so the context that owns
        # the viewport stays on screen. Overlay-not-reserve matches VS
        # Code; the bottom row gets an underline divider. Painted after
        # text / selection / caret but before the popups below so the
        # completion / hover / minimap tooltips still float over it.
        if self.sticky_scroll and not self._suppress_overlays \
                and len(layout) > 0 and content_h >= 4:
            var top_row = layout[0].line_index
            # Leave at least 2 content rows below the band; cap at 8 rows
            # (a little headroom over the ~5 nesting levels we'd show, so
            # a multi-line header's continuation lines still fit).
            var budget = (content_h - 2) // 2
            if budget > 8:
                budget = 8
            var sticky = self._sticky_rows(top_row, budget)
            var n_sticky = len(sticky)
            if n_sticky > 0:
                var number_attr = Attr(DARK_GRAY, EDITOR_BG)
                var base_attr = Attr(SYN_IDENT, EDITOR_BG)
                var blank_attr = Attr(EDITOR_FG, EDITOR_BG)
                for si in range(n_sticky):
                    var line_row = sticky[si]
                    var sy = view.a.y + si
                    # Clear the row (gutter + text columns) before repaint.
                    for gx in range(view.a.x, view.b.x):
                        painter.set(
                            canvas, gx, sy, Cell(String(" "), blank_attr, 1),
                        )
                    # Line number, right-aligned in the line-number gutter.
                    var marked = self.buffer.is_marked(line_row)
                    if marked:
                        for gx in range(max(line_number_gutter - 1, 1)):
                            painter.set(
                                canvas, view.a.x + gx, sy,
                                Cell(String(" "), _bookmark_attr(), 1),
                            )
                    if self.line_numbers:
                        var number_str = String(line_row + 1)
                        var number_w = len(number_str.as_bytes())
                        var note_x = view.a.x + (line_number_gutter - 1) - number_w
                        if note_x < view.a.x:
                            note_x = view.a.x
                        _ = painter.put_text(
                            canvas, Point(note_x, sy), number_str,
                            _bookmark_attr() if marked else number_attr,
                        )
                    # Line text from column 0 — sticky headers live at the
                    # left margin, so ignore horizontal scroll; clip to the
                    # text column so a long header can't reach the gutters.
                    var line = self.buffer.line(line_row)
                    var text_p = painter.sub(
                        Rect(text_x0, sy, content_right, sy + 1),
                    )
                    _ = text_p.put_text(
                        canvas, Point(text_x0, sy), line, base_attr,
                    )
                    # Re-apply this row's syntax highlights so the sticky
                    # header is colored exactly like the real line.
                    var cell_map = List[Int]()
                    var cell_count = utf8_cell_map(line, cell_map)
                    var highlight_span = self._highlight_rows(line_row)
                    for sticky_index in range(highlight_span[0], highlight_span[1]):
                        var highlight = self.highlights[self._highlight_at(sticky_index)]
                        if highlight.row != line_row:
                            continue
                        _paint_attr_span(
                            canvas, painter, text_x0, content_right, sy,
                            _span_cells(cell_map, cell_count, highlight.col_start, highlight.col_end),
                            highlight.attr,
                        )
                # Divider under the band: underline every cell of the
                # bottom sticky row (glyphs + syntax colors survive; both
                # frontends render underline).
                var div_y = view.a.y + (n_sticky - 1)
                for gx in range(view.a.x, view.b.x):
                    var divider_cell = canvas.get(gx, div_y)
                    painter.set_attr(
                        canvas, gx, div_y, divider_cell.attr.add_style(STYLE_UNDERLINE),
                    )
        # Review changeset shading: changed lines get a faint, theme-derived
        # green (added) / red (modified) wash so they stand out, while every
        # unchanged context line is *dimmed* (fg + bg blended toward a
        # contrast target) so the changes pop against a receding backdrop —
        # darker on dark themes, grayer on light ones. Only touches cells
        # still on the default editor background, so selection, the caret
        # block, and search highlights keep their own color. Painted after
        # the text + selection passes, before the overlay popups.
        if self.review_mode and self.git_changes_visible \
                and len(self.git_change_lines) > 0:
            var have_pal = len(self.review_palette) > 0
            var wash_right = view.b.x - right_gutter
            for wash_row in range(len(layout)):
                var line_row = layout[wash_row].line_index
                if line_row < 0 or line_row >= len(self.git_change_lines):
                    continue
                var change = self.git_change_lines[line_row]
                var wash_y = view.a.y + wash_row
                for wash_x in range(view.a.x, wash_right):
                    var wash_cell = canvas.get(wash_x, wash_y)
                    if wash_cell.attr.bg != EDITOR_BG \
                            or (wash_cell.attr.color_mode & BG_TRUECOLOR) != 0:
                        continue
                    if change == GIT_CHANGE_ADDED or change == GIT_CHANGE_MODIFIED:
                        # Both are the *new* side of the change → green wash.
                        # The old text of a modified line is its own red
                        # phantom row.
                        canvas.set_attr(wash_x, wash_y, wash_cell.attr.with_bg(DIFF_ADD_BG))
                    elif have_pal:
                        canvas.set_attr(
                            wash_x, wash_y,
                            _review_dim_attr(wash_cell.attr, self.review_palette),
                        )
                # Intra-line emphasis: a stronger green over the characters
                # that actually changed on this (modified) line.
                if (change == GIT_CHANGE_ADDED or change == GIT_CHANGE_MODIFIED) \
                        and line_row < len(self.diff_emphasis_by_row) \
                        and len(self.diff_emphasis_by_row[line_row]) > 0:
                    var line = self.buffer.line(line_row)
                    var emphasis_cell_map = List[Int]()
                    var emphasis_cells = utf8_cell_map(line, emphasis_cell_map)
                    for emphasis_index in range(len(self.diff_emphasis_by_row[line_row])):
                        var emphasis_range = self.diff_emphasis_by_row[line_row][emphasis_index]
                        var span = _span_cells(emphasis_cell_map, emphasis_cells, emphasis_range[0], emphasis_range[1])
                        for cc in range(span[0], span[1]):
                            var sx = text_x0 + cc
                            if sx >= wash_right:
                                break
                            var current = canvas.attr_at(sx, wash_y)
                            canvas.set_attr(sx, wash_y, current.with_bg(DIFF_ADD_EMPH))
        # Inline-diff removed (phantom) rows: red wash + before-file syntax,
        # no line number. Painted after the wash/dim so it owns those rows.
        if self.diff_active:
            # Primary-selection bounds drive the phantom-row selection wash
            # (the copy uses ``selections[0]`` too — keep them in lockstep).
            var phantom_selection_on = self.has_selection()
            var phantom_start = 0
            var phantom_end = 0
            var phantom_eol = False
            if phantom_selection_on:
                var phantom_selection = self.selection()
                phantom_start = phantom_selection[0]
                phantom_end = phantom_selection[2]
                phantom_eol = phantom_selection[3] >= len(self.buffer.line(phantom_end).as_bytes())
            self._paint_phantom_rows(
                canvas, view, layout, phantom_selection_on, phantom_start, phantom_end, phantom_eol, selected_attr,
            )
        # Editor-body overlay popups (minimap tooltip / LSP hover /
        # completion). Skipped under ``_suppress_overlays`` — the host's
        # smooth-scroll overdraw render sets it so a popup anchored to a
        # screen position isn't drawn into the region buffer and then
        # translated by the pixel offset. (The scroll-region query also
        # declines smooth scroll while the completion popup is open, so in
        # practice the overdraw path only ever suppresses the transient
        # hover / minimap tooltips.)
        if not self._suppress_overlays:
            # The hover tooltip (minimap mark, spell flag or diagnostic
            # underline) first, over the text; the LSP hover popup, the
            # save notice and the completion popup follow. The hover state
            # is set by ``_update_tooltip`` on bare-hover events; when
            # nothing is hovered this is a no-op.
            self.paint_minimap_tooltip(canvas, view)
            # LSP hover popup (mouse-dwell type info). Painted right after
            # the minimap tooltip so it overlays the same way; the popup
            # suppresses itself when a minimap tooltip is up so the two
            # don't stack on top of each other.
            self.paint_hover_popup(canvas, view)
            # The on-save notice, where a hover or minimap tooltip
            # doesn't already have the spot.
            self.paint_save_notice(canvas, view)
            # Completion popup: floats just below (or above) the column
            # where the in-progress identifier starts. Painted last so it
            # overlays both the text and the minimap tooltip. ``focused``
            # gates it — when the user clicked away the popup gets
            # painted by whichever editor is focused now (none, in this
            # case) rather than the stale frame.
            if focused and self.completion_popup_visible \
                    and len(self.completion_items) > 0:
                var pt = self._layout_point(
                    layout, text_x0, view.a.y, self.completion_anchor_row,
                    self.completion_anchor_col,
                )
                if pt:
                    self._paint_completion_popup_at(
                        canvas, view, pt.value().x, pt.value().y,
                    )

    # --- multi-caret movement / inline-edit dispatchers -------------------

    def _dispatch_move_one(
        mut self, kind: Int, extend: Bool, page_height: Int, content_w: Int,
    ):
        """Single-caret movement step. ``kind`` selects the operation;
        the existing ``_move_*`` / ``move_to`` helpers each operate on
        the primary caret, so the multi-caret iterator can call this
        once per caret with the primary already swapped in. ``content_w``
        is the editor text width — used by the soft-wrap-aware up/down
        (kinds 4/5) to step visual rows."""
        if kind == 0:
            self._move_left(extend)
        elif kind == 1:
            self._move_right(extend)
        elif kind == 2:
            self._move_word_left(extend)
        elif kind == 3:
            self._move_word_right(extend)
        elif kind == 4:
            self._move_up(extend, content_w)
        elif kind == 5:
            self._move_down(extend, content_w)
        elif kind == 6:
            self.move_to(self.selections[0].row, 0, extend)
        elif kind == 7:
            self.move_to(
                self.selections[0].row,
                self.buffer.line_length(self.selections[0].row),
                extend,
            )
        elif kind == 8:
            self._vertical_move_streak = False
            var target_row = self.selections[0].row - page_height
            if target_row < 0:
                target_row = 0
            var next_col = utf8_byte_of_cell(self.buffer.line(target_row), self.selections[0].desired_col)
            self.move_to(target_row, next_col, extend, False)
        elif kind == 9:
            self._vertical_move_streak = False
            var target_row = self.selections[0].row + page_height
            var max_row = self.buffer.line_count() - 1
            if target_row > max_row:
                target_row = max_row
            var next_col = utf8_byte_of_cell(self.buffer.line(target_row), self.selections[0].desired_col)
            self.move_to(target_row, next_col, extend, False)
        elif kind == 10:
            # Smart-home (Cmd+Left): first non-whitespace column; a
            # second press from there falls all the way to col 0.
            var line_str = self.buffer.line(self.selections[0].row)
            var first_ns = leading_indent_bytes(line_str)
            var target = first_ns if self.selections[0].col > first_ns else 0
            self.move_to(self.selections[0].row, target, extend)

    def _multi_move(
        mut self, kind: Int, extend: Bool, page_height: Int, content_w: Int,
    ):
        """Apply a movement to every caret. With no extras the primary
        is moved in place (no list churn). The two-pass design — collect
        carets, run the op once per caret, install the merged result —
        keeps the existing single-caret movement code as the only
        source of truth for what each direction does."""
        if not self.has_extra_carets():
            self._dispatch_move_one(kind, extend, page_height, content_w)
            return
        var carets = self._all_carets_asc()
        var new_carets = List[Caret]()
        # ``_vertical_move_streak`` (soft-wrap visual up/down) is editor-wide, but the
        # first caret's move flips it — restore the pre-move value before each
        # caret so every one decides "reuse carried column vs re-derive" from
        # the same starting state instead of inheriting the prior caret's.
        var streak_before = self._vertical_move_streak
        for ref caret in carets:
            self._vertical_move_streak = streak_before
            self._apply_caret(caret)
            self._dispatch_move_one(kind, extend, page_height, content_w)
            new_carets.append(self.primary_caret())
        self._install_carets(new_carets^)

    def _multi_edit_inline(mut self, text: String, op: Int):
        """Per-caret inline edit, processed left-to-right with a
        cumulative column-shift accumulator so multiple carets on the
        same row stay aligned to their original bytes.

        ``op`` selects the no-selection fallback:
          * ``_RUN_INSERT``: insert ``text`` (typing / Tab)
          * ``_RUN_BACKSPACE``: delete one char before the cursor
          * ``_RUN_DELETE``: delete one char after the cursor

        Every caret with a same-row selection has the selection
        replaced by ``text`` regardless of ``op`` — so a backspace /
        delete on a caret carrying a selection deletes the selection
        (with ``text=""``), matching how the single-caret path
        already behaves.

        Pre-condition: ``_all_carets_inline_safe(op)`` is True. That
        guarantees no caret has a cross-row selection (which would
        renumber rows below) and that a no-selection caret which can't
        perform ``op`` is skipped rather than joining rows."""
        self._multi_replace_inline([text], op)

    def _multi_replace_inline(mut self, texts: List[String], op: Int):
        """``_multi_edit_inline`` with one text per caret (ascending), or
        one text for all of them."""
        var carets = self._all_carets_asc()
        var new_carets = List[Caret]()
        var previous_row = -1
        var column_shift = 0
        for caret_index in range(len(carets)):
            var c = carets[caret_index]
            if c.row != previous_row:
                column_shift = 0
                previous_row = c.row
            ref text = texts[caret_index] if len(texts) > 1 else texts[0]
            var n_text = len(text.as_bytes())
            var actual_current = c.col + column_shift
            var actual_anchor = c.anchor_col + column_shift
            var has_selection = c.col != c.anchor_col
            var actual_start_col: Int
            var actual_end_col: Int
            if has_selection:
                if actual_current < actual_anchor:
                    actual_start_col = actual_current
                    actual_end_col = actual_anchor
                else:
                    actual_start_col = actual_anchor
                    actual_end_col = actual_current
            else:
                var line_ro = self.buffer.line(c.row)
                if (op == _RUN_BACKSPACE and actual_current <= 0) \
                        or (op == _RUN_DELETE and actual_current >= len(line_ro.as_bytes())):
                    # Nothing to delete for this caret: keep it as is.
                    new_carets.append(
                        Caret(c.row, actual_current, c.desired_col, c.row, actual_current),
                    )
                    continue
                if op == _RUN_BACKSPACE:
                    actual_start_col = previous_codepoint_start(line_ro, actual_current)
                    actual_end_col = actual_current
                elif op == _RUN_DELETE:
                    actual_start_col = actual_current
                    actual_end_col = utf8_step_forward(line_ro, actual_current)
                else:
                    actual_start_col = actual_current
                    actual_end_col = actual_current
            _ = self.buffer.replace_range(
                c.row, actual_start_col, c.row, actual_end_col, text,
            )
            var new_col = actual_start_col + n_text
            var new_desired = utf8_cell_of_byte(
                self.buffer.line(c.row), new_col,
            )
            new_carets.append(
                Caret(c.row, new_col, new_desired, c.row, new_col),
            )
            column_shift += n_text - (actual_end_col - actual_start_col)
        self._install_carets(new_carets^)

    def _multi_join_backward(mut self):
        """Multi-caret backspace at column 0: each caret merges its row
        into the row above (deletes the preceding newline) and lands at
        the join column — the end of what used to be the previous row.

        Carets are processed in ascending row order with a ``removed``
        accumulator, because every join pops one row and shifts every
        row below it up by one. A run of consecutive col-0 carets thus
        collapses those rows into a single line, leaving one caret per
        original line break. A caret on row 0 has nothing above it, so
        it stays put at (0, 0).

        Pre-condition: ``_all_carets_col0()`` is True."""
        var carets = self._all_carets_asc()
        var new_carets = List[Caret]()
        var removed = 0
        for ref caret in carets:
            var row = caret.row - removed
            if row <= 0:
                new_carets.append(Caret(0, 0, 0, 0, 0))
                continue
            var previous_len = self.buffer.line_length(row - 1)
            _ = self.buffer.delete_before(row, 0)
            removed += 1
            var desired = utf8_cell_of_byte(
                self.buffer.line(row - 1), previous_len,
            )
            new_carets.append(
                Caret(row - 1, previous_len, desired, row - 1, previous_len),
            )
        self._install_carets(new_carets^)

    def _any_caret_has_selection(self) -> Bool:
        """True when at least one caret — primary or extra — has a non-empty
        selection. ``has_selection`` only asks about the primary, which is
        the wrong question for a multi-caret op."""
        for selection in self.selections:
            if selection.row != selection.anchor_row or selection.col != selection.anchor_col:
                return True
        return False


    def _remap_past_edit(
        self, row: Int, col: Int,
        from_row: Int, from_col: Int, to_row: Int, to_col: Int,
    ) -> Tuple[Int, Int]:
        """Where ``(r, c)`` — a position in the *pre-edit* buffer at or after
        ``(from_row, from_col)`` — now lives, given that the pre-edit
        position ``(from_row, from_col)`` ended up at ``(to_row, to_col)``.

        Everything at or after the edit's end is displaced identically:
        by a whole number of rows, plus a byte offset that applies only to
        the row the edit ended on. One such pair therefore captures the
        cumulative effect of *every* edit before it, which is what lets
        ``_multi_paste`` walk carets top-down carrying a single mapping."""
        if row == from_row:
            return (to_row, to_col + (col - from_col))
        return (row + (to_row - from_row), col)

    def _multi_paste(mut self, text: String, line_mode: Bool):
        """Paste at every caret. Two shapes, matching Sublime Text:

        * **Distribute** — the clipboard splits into exactly as many lines
          as there are carets, so caret *i* (in canonical top-to-bottom
          order) gets line *i*. This is the round trip for a column of
          values: multi-select a column, copy it elsewhere, paste it back
          into another column.
        * **Broadcast** — otherwise every caret gets the whole clipboard,
          newlines and all.

        Each caret's selection (if any) is replaced, exactly as the
        single-caret path does.

        ``line_mode`` is ``paste_clipboard_text``'s whole-line-clipboard
        flag: each caret gets the lines inserted *above* its own row and
        keeps its column — the multi-caret reading of the single-caret
        behavior. Distributed, that holds only for the text of our own
        multi-caret line copy (``_line_copy_text``), giving one line above
        each caret; any other trailing-newline clipboard distributes inline.

        Carets are walked top-down, remapping each one's coordinates
        through ``_remap_past_edit`` before it is used, because an edit
        renumbers every row below it and shifts the columns on the row it
        ended on. (Walking bottom-up dodges the remap for the *edits* but
        not for the resulting caret positions, which is the same problem
        one step later.)"""
        if self.read_only:
            return
        var carets = self._all_carets_asc()
        var length = len(carets)
        if len(text.as_bytes()) == 0 and not self._any_caret_has_selection():
            return
        var segs = split_lines_no_trailing(text)
        var distribute = length > 1 and len(segs) == length
        # Distributed, a trailing-newline clipboard is usually a column of
        # values meant to land inline; it keeps its whole-line meaning only
        # when it came from our own multi-caret line copy.
        var line_above = line_mode and (
            not distribute or text == self._line_copy_text
        )
        var pre_dirty_row = carets[0].row
        self._push_undo()
        var new_carets = List[Caret]()
        # Mapping from pre-edit to current coordinates, established by the
        # previous caret's edit. ``from_row < 0`` means "no edit yet".
        var from_row = -1
        var from_col = 0
        var to_row = 0
        var to_col = 0
        for index in range(length):
            var c = carets[index]
            # Canonical (start <= end) selection range, pre-edit coords.
            var span = c.span()
            var original_start_row = span[0]
            var original_start_col = span[1]
            var original_end_row = span[2]
            var original_end_col = span[3]
            var start_row = original_start_row
            var start_col = original_start_col
            var end_row = original_end_row
            var end_col = original_end_col
            if from_row >= 0:
                var ms = self._remap_past_edit(
                    original_start_row, original_start_col, from_row, from_col, to_row, to_col,
                )
                start_row = ms[0]
                start_col = ms[1]
                var me = self._remap_past_edit(
                    original_end_row, original_end_col, from_row, from_col, to_row, to_col,
                )
                end_row = me[0]
                end_col = me[1]
            if start_row != end_row or start_col != end_col:
                self._delete_range(start_row, start_col, end_row, end_col)
            var piece = segs[index] if distribute else text
            if distribute and line_above:
                piece += String("\n")
            var row: Int
            var col: Int
            if line_above:
                var inserted = self._insert_text_at(start_row, 0, piece)
                row = inserted[0]
                col = start_col
                var line_n = self.buffer.line_length(row)
                if col > line_n:
                    col = line_n
                to_row = inserted[0]
                to_col = inserted[1] + start_col
            else:
                var pi = self._insert_text_at(start_row, start_col, piece)
                row = pi[0]
                col = pi[1]
                to_row = pi[0]
                to_col = pi[1]
            from_row = original_end_row
            from_col = original_end_col
            new_carets.append(
                Caret(
                    row, col, utf8_cell_of_byte(self.buffer.line(row), col),
                    row, col,
                ),
            )
        self._install_carets(new_carets^)
        self._buffer_edited(pre_dirty_row)

    def apply_fill_strings(mut self, texts: List[String]) -> Bool:
        """Insert one string per caret, in canonical (ascending) caret
        order. Same column-shift accounting as ``_multi_edit_inline`` so
        multiple carets on the same row stay aligned to their original
        bytes. Any caret with a selection has the selection replaced.

        Returns True on success, False when ``texts`` doesn't match the
        caret count or the editor is read-only. Cross-row selections
        force a no-op (False) — the caller is expected to collapse such
        selections first or skip the operation.
        """
        if self.read_only:
            return False
        var carets = self._all_carets_asc()
        if len(carets) != len(texts):
            return False
        for ref caret in carets:
            if caret.row != caret.anchor_row:
                return False
        var pre_dirty_row = carets[0].row
        self._push_undo()
        self._multi_replace_inline(texts, _RUN_INSERT)
        self._buffer_edited(pre_dirty_row)
        return True

    # --- smart-select (Cmd+Up / Cmd+Down) ---------------------------------
    #
    # Cmd+Up grows the selection to the next-larger syntactic scope and
    # pushes the previous caret state onto a stack so Cmd+Down can rewind
    # through every step. The stack is cleared by any other interaction
    # (handle_key default branch, handle_mouse), so the rewind is always
    # contiguous with the run of Cmd+Up presses that produced it.
    #
    # Levels (smallest → largest):
    #   1. word at cursor
    #   2. dotted symbol (``foo.bar.baz``)
    #   3. interior of enclosing string literal (without quotes)
    #   4. enclosing string literal with its quotes
    #   5. interior of enclosing bracket pair ``( ) / [ ] / { }``
    #   6. enclosing bracket pair including the brackets
    #   7. line content (leading / trailing whitespace stripped)
    #   8. whole line (start-of-line .. end-of-line)
    #   9. enclosing indent block (rows at >= current indent)
    #   N. whole file
    #
    # Each level is *attempted in order*; the first one that strictly
    # grows the current selection wins, so steps 3 / 5 / 9 silently skip
    # when the cursor isn't inside the relevant scope. Selections drop
    # any extra carets — multi-caret + smart-select isn't a meaningful
    # combination and would just complicate the snapshot model.

    def _smart_select_set(
        mut self, start_row: Int, start_col: Int, end_row: Int, end_col: Int,
    ):
        """Install ``[start_row, start_col) .. [end_row, end_col)`` as the primary caret's
        anchor / cursor and refresh ``desired_col``. The anchor sits at
        the start so the cursor lands at the end — this matches what
        Shift-arrow selections produce, and keeps subsequent right /
        down arrows extending in the same direction the user expects."""
        self.selections[0].anchor_row = start_row
        self.selections[0].anchor_col = start_col
        self.selections[0].row = end_row
        self.selections[0].col = end_col
        self.selections[0].desired_col = utf8_cell_of_byte(self.buffer.line(end_row), end_col)

    def _smart_select_grow(mut self):
        """Expand the primary caret's selection to the next-larger
        smart-select level and push the previous state onto the stack.
        No-op once the selection covers the whole file."""
        # Smart-select operates on the primary caret only — drop extras.
        # No undo snapshot: smart-select doesn't change the buffer, and
        # the user can always re-add carets after rewinding via Cmd+Down.
        self.clear_extra_carets()
        var before = self.primary_caret()
        var selection = self.selection()
        var start_row = selection[0]
        var start_col = selection[1]
        var end_row = selection[2]
        var end_col = selection[3]
        var expansion = self._smart_compute_expansion(start_row, start_col, end_row, end_col)
        if expansion[0] == start_row and expansion[1] == start_col and expansion[2] == end_row and expansion[3] == end_col:
            return
        self._smart_select_stack.append(before)
        self._smart_select_set(expansion[0], expansion[1], expansion[2], expansion[3])

    def _smart_select_shrink(mut self):
        """Pop the most-recently captured snapshot and restore it.
        No-op when the stack is empty — Cmd+Down outside a smart-select
        run does nothing rather than guessing what to shrink."""
        if len(self._smart_select_stack) == 0:
            return
        self.clear_extra_carets()
        var c = self._smart_select_stack[len(self._smart_select_stack) - 1]
        self._smart_select_stack.resize(
            len(self._smart_select_stack) - 1, Caret(0, 0, 0, 0, 0),
        )
        self._apply_caret(c)

    def _smart_compute_expansion(
        self, start_row: Int, start_col: Int, end_row: Int, end_col: Int,
    ) -> Tuple[Int, Int, Int, Int]:
        """Return the next-larger range strictly containing
        ``[start_row, start_col) .. [end_row, end_col)``, or the same range if no expansion
        applies (selection already covers the whole file)."""
        # 0) LSP selectionRange hierarchy, when the host has cached one for
        #    the cursor: pick the smallest cached range that strictly
        #    contains the current selection. Falls through to the
        #    syntactic ladder below when none qualifies (empty cache,
        #    stale, or already at the outermost range).
        if len(self.lsp_select_ranges) > 0:
            var best = -1
            for range_index in range(len(self.lsp_select_ranges)):
                var candidate = self.lsp_select_ranges[range_index]
                if _smart_strictly_inside(
                    start_row, start_col, end_row, end_col,
                    candidate.start_line, candidate.start_char, candidate.end_line, candidate.end_char,
                ):
                    if best < 0:
                        best = range_index
                    else:
                        # Prefer the smaller (tighter) containing range.
                        var b = self.lsp_select_ranges[best]
                        if _smart_strictly_inside(
                            candidate.start_line, candidate.start_char,
                            candidate.end_line, candidate.end_char,
                            b.start_line, b.start_char,
                            b.end_line, b.end_char,
                        ):
                            best = range_index
            if best >= 0:
                var w = self.lsp_select_ranges[best]
                return (w.start_line, w.start_char, w.end_line, w.end_char)
        # 1) Empty selection → word at cursor.
        if start_row == end_row and start_col == end_col:
            var line = self.buffer.line(start_row)
            var w = _word_run_at_or_left(line, start_col)
            if w[0] != w[1]:
                return (start_row, w[0], start_row, w[1])
            # No word at or before cursor: try line content; failing
            # that, fall through to the whole-line / file ladder below.
            var content = _smart_line_content_range(line)
            if content[0] != content[1]:
                return (start_row, content[0], start_row, content[1])
        # 2) Dotted symbol — only meaningful when the selection sits on
        #    a single line and is contained within one identifier run.
        if start_row == end_row:
            var line = self.buffer.line(start_row)
            var dotted = _smart_dotted_extend(line, start_col, end_col)
            if _smart_strictly_inside(
                start_row, start_col, end_row, end_col, start_row, dotted[0], start_row, dotted[1],
            ):
                return (start_row, dotted[0], start_row, dotted[1])
        # 3) The enclosing same-line string literal: its interior, then
        #    with the quotes (the next step out from the interior itself).
        if start_row == end_row:
            var q = _smart_string_around(self.buffer.line(start_row), start_col, end_col)
            if q:
                var lo = q.value()[0]
                var hi = q.value()[1]
                if _smart_strictly_inside(start_row, start_col, end_row, end_col, start_row, lo + 1, start_row, hi):
                    return (start_row, lo + 1, start_row, hi)
                if _smart_strictly_inside(start_row, start_col, end_row, end_col, start_row, lo, start_row, hi + 1):
                    return (start_row, lo, start_row, hi + 1)
        # 4) The enclosing bracket pair (cross-line): its interior, then
        #    with the brackets.
        var b = self._smart_find_enclosing_bracket(start_row, start_col, end_row, end_col)
        if b:
            var p = b.value()
            if _smart_strictly_inside(start_row, start_col, end_row, end_col, p[0], p[1] + 1, p[2], p[3]):
                return (p[0], p[1] + 1, p[2], p[3])
            if _smart_strictly_inside(start_row, start_col, end_row, end_col, p[0], p[1], p[2], p[3] + 1):
                return (p[0], p[1], p[2], p[3] + 1)
        # 5) Line content (single-line selection only).
        if start_row == end_row:
            var line = self.buffer.line(start_row)
            var content = _smart_line_content_range(line)
            if _smart_strictly_inside(
                start_row, start_col, end_row, end_col, start_row, content[0], start_row, content[1],
            ):
                return (start_row, content[0], start_row, content[1])
        # 6) Whole line(s).
        var line_end = self.buffer.line_length(end_row)
        if _smart_strictly_inside(
            start_row, start_col, end_row, end_col, start_row, 0, end_row, line_end,
        ):
            return (start_row, 0, end_row, line_end)
        # 7) Indent block.
        var indent_block = self._smart_indent_block(start_row, end_row)
        if indent_block:
            var p = indent_block.value()
            var block_start_row = p[0]
            var block_end_row = p[1]
            var block_end_col = self.buffer.line_length(block_end_row)
            if _smart_strictly_inside(
                start_row, start_col, end_row, end_col, block_start_row, 0, block_end_row, block_end_col,
            ):
                return (block_start_row, 0, block_end_row, block_end_col)
        # 8) Whole file.
        var line_count = self.buffer.line_count()
        if line_count > 0:
            var last = line_count - 1
            var last_len = self.buffer.line_length(last)
            if _smart_strictly_inside(
                start_row, start_col, end_row, end_col, 0, 0, last, last_len,
            ):
                return (0, 0, last, last_len)
        return (start_row, start_col, end_row, end_col)

    def _smart_find_enclosing_bracket(
        self, start_row: Int, start_col: Int, end_row: Int, end_col: Int,
    ) -> Optional[Tuple[Int, Int, Int, Int]]:
        """Find the smallest bracket pair ``( ) / [ ] / { }`` that
        strictly encloses ``[start_row, start_col) .. [end_row, end_col)``. Returns
        ``(open_row, open_col, close_row, close_col)`` of the bracket
        bytes themselves, or ``None`` when no enclosing pair exists.

        Backward scan tracks one skip-counter per bracket type — when we
        encounter a closer we owe a same-type opener; when we encounter
        an opener we either pay the debt or, if no debt outstanding, we
        found the enclosing opener. Mismatched brackets (``f(x]``) keep
        the counters from steering us into a wrong pair as long as the
        actual nesting balances. Once the opener is known, a forward
        scan finds the matching closer with a single same-type depth
        counter (``_scan_partner``); brackets of other types pass through
        untouched. Both scans ignore brackets inside a string or comment,
        as bracket matching does.
        """
        var paren_skip = 0
        var bracket_skip = 0
        var brace_skip = 0
        var r = start_row
        var c = start_col - 1
        var opener_r = -1
        var opener_c = -1
        var opener_b = 0
        # Walk back; the loop only enters a row's byte-scan when ``c >= 0``.
        # When ``start_col == 0`` the initial ``c == -1`` falls straight through
        # the row-skip block and lands us on the previous row's last byte,
        # rather than wrapping forward into the start row's tail.
        while r >= 0:
            if c < 0:
                r -= 1
                if r < 0: break
                c = self.buffer.line_length(r) - 1
                continue
            var line = self.buffer.line(r)
            var bytes = line.as_bytes()
            if c >= len(bytes):
                c = len(bytes) - 1
            while c >= 0:
                var b = Int(bytes[c])
                if (_is_open_bracket(b) or _is_close_bracket(b)) \
                        and self._bracket_in_skip_scope(r, c):
                    c -= 1
                    continue
                if b == 0x29:
                    paren_skip += 1
                elif b == 0x5D:
                    bracket_skip += 1
                elif b == 0x7D:
                    brace_skip += 1
                elif b == 0x28:
                    if paren_skip > 0:
                        paren_skip -= 1
                    else:
                        opener_r = r; opener_c = c; opener_b = b
                        break
                elif b == 0x5B:
                    if bracket_skip > 0:
                        bracket_skip -= 1
                    else:
                        opener_r = r; opener_c = c; opener_b = b
                        break
                elif b == 0x7B:
                    if brace_skip > 0:
                        brace_skip -= 1
                    else:
                        opener_r = r; opener_c = c; opener_b = b
                        break
                c -= 1
            if opener_r >= 0:
                break
            r -= 1
            if r < 0: break
            c = self.buffer.line_length(r) - 1
        if opener_r < 0:
            return Optional[Tuple[Int, Int, Int, Int]]()
        var closer = self._scan_partner(
            opener_r, opener_c, opener_b, _matching_closer(opener_b),
            True, True, -1,
        )
        if not closer:
            return Optional[Tuple[Int, Int, Int, Int]]()
        var opener_row = closer.value()[0]
        var opener_col = closer.value()[1]
        # The found pair must strictly enclose the cursor's *end* —
        # otherwise the user's caret sits outside this pair (e.g. starts
        # in the middle of a closer scan after a partial selection past
        # the bracket) and we should report nothing.
        if (opener_row > end_row) or (opener_row == end_row and opener_col >= end_col):
            return Optional[Tuple[Int, Int, Int, Int]](
                (opener_r, opener_c, opener_row, opener_col),
            )
        return Optional[Tuple[Int, Int, Int, Int]]()

    def _indent_extent(self, from_row: Int, step: Int, min_indent: Int) -> Int:
        """The farthest row from ``from_row`` in direction ``step`` reached
        through rows indented at least ``min_indent``, blank rows passed
        over but never ending on one; ``from_row`` when there's none."""
        var last = from_row
        var r = from_row + step
        while 0 <= r and r < self.buffer.line_count():
            var line = self.buffer.line(r)
            if not _is_blank_line(line):
                if leading_indent_bytes(line) < min_indent:
                    break
                last = r
            r += step
        return last

    def _smart_indent_block(
        self, start_row: Int, end_row: Int,
    ) -> Optional[Tuple[Int, Int]]:
        """Expand ``[start_row, end_row]`` outward to consecutive rows whose leading
        indent is ``>=`` the minimum non-blank indent of the selection.
        Trailing blank lines are excluded — they're rejoined to the
        sibling block above unless that block ends *at* a blank.

        Returns the new ``(start_row, end_row)`` if expansion succeeded,
        otherwise widens the selection by dropping one indent level (the
        introducer line above the current block enters the selection).
        Returns ``None`` only when nothing larger remains.
        """
        var line_count = self.buffer.line_count()
        if line_count == 0:
            return Optional[Tuple[Int, Int]]()
        var min_indent = -1
        for row in range(start_row, end_row + 1):
            var line = self.buffer.line(row)
            if _is_blank_line(line):
                continue
            var lead = leading_indent_bytes(line)
            if min_indent < 0 or lead < min_indent:
                min_indent = lead
        if min_indent < 0:
            min_indent = 0
        # Phase A: include neighbors at the same-or-greater indent, up
        # and down; blank lines on the way don't end the block but only
        # count once a non-blank line past them does.
        var new_start_row = self._indent_extent(start_row, -1, min_indent)
        var new_end_row = self._indent_extent(end_row, 1, min_indent)
        if new_start_row < start_row or new_end_row > end_row:
            return Optional[Tuple[Int, Int]]((new_start_row, new_end_row))
        # Phase B: drop one indent level — the introducer above the
        # current block (e.g. the ``def foo():`` line above an indented
        # body) joins the selection. We stop right after attaching the
        # introducer; the next Cmd+Up press will run Phase A again at
        # the parent's indent level and grow to its siblings, so the
        # user sees one scope per keypress instead of jumping straight
        # to top-level.
        if min_indent <= 0:
            return Optional[Tuple[Int, Int]]()
        var intro_row = start_row - 1
        while intro_row >= 0 and _is_blank_line(self.buffer.line(intro_row)):
            intro_row -= 1
        if intro_row < 0:
            return Optional[Tuple[Int, Int]]()
        var intro_indent = leading_indent_bytes(self.buffer.line(intro_row))
        if intro_indent >= min_indent:
            return Optional[Tuple[Int, Int]]()
        return Optional[Tuple[Int, Int]]((intro_row, end_row))

    # --- event handling ----------------------------------------------------

    def handle_mod_key(mut self, event: Event) -> Bool:
        """React to a bare modifier-key transition delivered by the native
        wrapper (``EVENT_MOD_KEY``). Only the Alt key is consumed today —
        it drives two related gestures:

        * **Alt tap**: press and release Alt with no other input in
          between. If a multi-line selection is live at release time,
          collapse it into a vertical column of cursors at the
          selection's start column (``_convert_selection_to_block_edit``)
          and stash the selection so the *next* Alt-tap toggles it back.
          With no selection (and no toggle pending) the tap instead arms
          the next Alt-press as the "hold" half of a tap-then-hold.

        * **Tap-then-hold**: a second Alt-press that lands within
          ``_ALT_TAP_HOLD_MS`` of the prior tap-release enters column-
          draw mode. While the mode is live, Alt+Up/Down stamps a new
          caret one row above the topmost / below the bottommost
          existing caret (same gesture as ``Ctrl+Alt+Up/Down``). The
          mode ends on Alt-release.

        Returns True iff the event was a recognized Alt transition; the
        caller only uses this to decide whether to fall through to
        other handlers — there aren't any today, so the return is
        cosmetic, but matches the other ``handle_*`` signatures."""
        if event.kind != EVENT_MOD_KEY:
            return False
        if event.key != MOD_KEY_ALT:
            return False
        if event.pressed:
            var now = monotonic_ms()
            if self._last_alt_tap_ms > 0 \
                    and (now - self._last_alt_tap_ms) <= _ALT_TAP_HOLD_MS:
                self._column_mode = True
                # Consume the tap so a third press doesn't re-trigger.
                self._last_alt_tap_ms = 0
            self._alt_armed = True
            return True
        # Alt released.
        if self._alt_armed:
            # No other input arrived between press and release → tap.
            if self._block_edit_origin:
                # Toggle back: a previous Alt-tap converted a selection
                # into a column of cursors; this tap restores it.
                var origin = self._block_edit_origin.value()
                var only = List[Caret]()
                only.append(origin)
                self.selections = only^
                self._block_edit_origin = Optional[Caret]()
                self._last_alt_tap_ms = 0
            elif self.has_selection() \
                    and self.selections[0].row != self.selections[0].anchor_row:
                # Stash the selection so the next Alt-tap can toggle it
                # back, then collapse it into a column of cursors.
                self._block_edit_origin = Optional[Caret](self.selections[0])
                self._convert_selection_to_block_edit()
                self._last_alt_tap_ms = 0
            else:
                self._last_alt_tap_ms = monotonic_ms()
        self._alt_armed = False
        self._column_mode = False
        return True

    def _convert_selection_to_block_edit(mut self):
        """Turn the current multi-line selection into a vertical column
        of zero-width carets — one per selected row, the selection
        itself removed. The column sits at the cell column of the
        selection's *start* (its top-most point) and each caret clamps
        to its own row's length, so short rows park their caret at
        end-of-line ("as far as possible"). ``handle_mod_key`` stashes
        the original selection into ``_block_edit_origin`` before calling
        this, so a second Alt-tap can toggle the selection back.

        A trailing row whose selection ends at column 0 is excluded —
        users select whole lines via Shift+Down, which lands the
        caret on the *next* row's column 0, but they don't
        intuitively expect a caret on that uninvolved row."""
        var top: Int
        var bot: Int
        var top_col: Int
        var bot_col: Int
        if self.selections[0].row < self.selections[0].anchor_row:
            top = self.selections[0].row
            top_col = self.selections[0].col
            bot = self.selections[0].anchor_row
            bot_col = self.selections[0].anchor_col
        else:
            top = self.selections[0].anchor_row
            top_col = self.selections[0].anchor_col
            bot = self.selections[0].row
            bot_col = self.selections[0].col
        if bot > top and bot_col == 0:
            bot -= 1
        # Anchor the column on the selection start's cell column; each
        # row resolves it back to a byte offset clamped to that row.
        var col_cell = utf8_cell_of_byte(self.buffer.line(top), top_col)
        var carets = List[Caret]()
        for r in range(top, bot + 1):
            var line = self.buffer.line(r)
            var b = utf8_byte_of_cell(line, col_cell)
            carets.append(Caret(r, b, utf8_cell_of_byte(line, b), r, b))
        self._install_carets(carets^)

    def handle_key(mut self, event: Event, view: Rect) -> Bool:
        if event.kind != EVENT_KEY:
            return False
        # Any key event breaks the "Alt was held alone" condition. A
        # subsequent Alt-release will no longer count as a tap.
        self._alt_armed = False
        # …and abandons any pending selection⇄column toggle: once the
        # user types or moves, the stashed selection is stale.
        self._block_edit_origin = Optional[Caret]()
        # Any keystroke means the user has shifted attention away from
        # the hovered identifier — drop the dwell candidate and any
        # popup so it doesn't float over edits we're about to make. The
        # on-save notice has been seen by now, too.
        self.clear_hover_state()
        self.clear_save_notice()
        # LSP inline-completion (ghost text) intercept. Tab accepts the
        # suggestion; Esc or any other key dismisses it (other keys then
        # fall through to be handled normally so typing isn't swallowed).
        # Skipped while the completion popup owns Tab.
        if self.has_inline_completion() and not self.completion_popup_visible:
            if event.key == KEY_TAB and event.mods == MOD_NONE:
                return self.accept_inline_completion()
            if event.key == KEY_ESC:
                self.clear_inline_completion()
                return True
            self.clear_inline_completion()
        # LSP completion-popup intercept. While the popup is visible
        # the navigation keys steer it rather than the cursor;
        # Enter/Tab accept; Esc dismisses. Typing / backspace / arrow
        # keys fall through to the normal handler — the as-you-type
        # auto-trigger at the bottom of ``handle_key`` decides
        # whether to re-stamp a request (keeping the popup alive) or
        # close it.
        if self.completion_popup_visible:
            var popup_key = event.key
            var no_mods = event.mods == MOD_NONE
            if no_mods and popup_key == KEY_ESC:
                self.close_completion_popup()
                return True
            if no_mods and popup_key == KEY_UP:
                self._completion_step(-1)
                return True
            if no_mods and popup_key == KEY_DOWN:
                self._completion_step(1)
                return True
            if no_mods and popup_key == KEY_PAGEUP:
                self._completion_step(-_COMPLETION_POPUP_ROWS)
                return True
            if no_mods and popup_key == KEY_PAGEDOWN:
                self._completion_step(_COMPLETION_POPUP_ROWS)
                return True
            if no_mods and (popup_key == KEY_ENTER or popup_key == KEY_TAB):
                if self.accept_completion():
                    self._scroll_to_cursor(view)
                    return True
                return True
        # Ctrl+Space — request completions from the LSP server. The
        # actual round-trip is the host's job; we just emit the
        # request payload. Terminals canonicalize to
        # ``(KEY_SPACE, MOD_CTRL)``; the bare NUL byte some terminals
        # send for Ctrl+Space arrives as ``KEY_NONE`` with no mods,
        # so accept that too.
        if (event.mods == MOD_CTRL and event.key == KEY_SPACE) \
                or (event.mods == MOD_NONE and event.key == KEY_NONE):
            self._stamp_completion_request(manual=True)
            return True
        # Capture the typing-group flag before any branch touches it, then
        # default to "broken" — every non-typing path (cursor moves, edits,
        # clipboard ops, …) leaves the flag false so the next keystroke
        # starts a fresh undo group. The printable-insert branch reads
        # ``was_typing`` to decide whether to extend, then explicitly
        # re-arms the flag at the end of its work.
        var was_typing = self._typing_active
        var previous_typing_ms = self._typing_last_ms
        var previous_typing_kind = self._typing_kind
        self._typing_active = False
        # As-you-type completion: set to True by the typing / backspace
        # branches when they stamp a fresh ``pending_completion_request``.
        # At the bottom of this method, ``False`` + a still-visible
        # popup means the user did something that should dismiss the
        # popup (moved the cursor, typed a non-word char, etc.).
        var did_auto_trigger = False
        # Capture the lowest pre-edit row that any selection or
        # cursor-line edit could touch. The dirty-row marker the
        # tokenizer reads must be ``<=`` the actual lowest changed
        # row, so we take the min of cursor + anchor *before* any
        # mutation moves them, and pass that to ``_buffer_edited``
        # below. Subsequent moves of the cursor don't matter — we
        # already captured the floor.
        var pre_dirty_row = self.selections[0].row
        if self.selections[0].anchor_row < pre_dirty_row:
            pre_dirty_row = self.selections[0].anchor_row
        var key = event.key
        # Single source of truth for the clipboard chords (Ctrl+A / C /
        # X / V). The four branches further down read this instead of
        # re-checking ``mods & MOD_CTRL && key == ord(...)`` each time.
        var chord = clipboard_chord(event)
        var extend = (event.mods & MOD_SHIFT) != 0
        # Either Ctrl or Alt triggers word jumps. Ctrl is the Linux/Windows
        # convention; Alt is the macOS convention (and what iTerm2/Terminal.app
        # send by default for Option+Arrow via the readline ``ESC f``/``ESC b``
        # sequences, which the terminal parser translates to KEY_RIGHT/LEFT +
        # MOD_ALT).
        var word = (event.mods & MOD_CTRL) != 0 or (event.mods & MOD_ALT) != 0
        # Multi-cursor stamp bindings — Ctrl+Alt+Up/Down adds a caret one
        # row above the topmost / below the bottommost existing caret.
        # Both modifiers required so this doesn't collide with the
        # word-jump bindings above (which fire on Ctrl OR Alt, not both).
        var has_ctrl = (event.mods & MOD_CTRL) != 0
        var has_alt = (event.mods & MOD_ALT) != 0
        # Smart-select bindings — plain Cmd+Up grows, plain Cmd+Down
        # rewinds. Only the Meta bit may be set: Cmd+Shift+Up doesn't
        # trigger smart-select (host bindings can use it for something
        # else), and any other modifier combination falls through to
        # the existing handlers. Checked before the smart-select stack
        # gets cleared below so the run survives.
        if event.mods == MOD_META and key == KEY_UP:
            self._smart_select_grow()
            self._scroll_to_cursor(view)
            return True
        if event.mods == MOD_META and key == KEY_DOWN:
            self._smart_select_shrink()
            self._scroll_to_cursor(view)
            return True
        # Anything else breaks the smart-select run — the user has
        # moved the cursor, edited, or otherwise shifted intent, so
        # subsequent Cmd+Down should not undo their action.
        self._smart_select_stack = List[Caret]()
        # Cmd+Right / Cmd+Left — line-level horizontal navigation.
        # Cmd+Right jumps to end of line; Cmd+Left jumps to the first
        # non-space, or to col 0 if the cursor is already at or before
        # the first non-space (so a second press from the indent column
        # falls all the way to the margin). Shift extends the selection.
        # Routed through ``_multi_move`` so every caret runs the op on
        # its own row — the multi-cursor case has each caret jump
        # within its own line, matching what plain Home/End already do.
        if (event.mods == MOD_META or event.mods == (MOD_META | MOD_SHIFT)):
            var extend_line = (event.mods & MOD_SHIFT) != 0
            if key == KEY_RIGHT:
                self._multi_move(7, extend_line, view.height(), self._content_width(view))
                self._scroll_to_cursor(view)
                return True
            if key == KEY_LEFT:
                self._multi_move(10, extend_line, view.height(), self._content_width(view))
                self._scroll_to_cursor(view)
                return True
        if has_ctrl and has_alt and key == KEY_UP:
            self.add_caret_above()
            self._scroll_to_cursor(view)
            return True
        if has_ctrl and has_alt and key == KEY_DOWN:
            self.add_caret_below()
            self._scroll_to_cursor(view)
            return True
        # Git-change navigation — Ctrl+Shift+Up/Down jumps to the previous /
        # next chunk of local changes and opens the inline-diff revert popup
        # there (the host drains ``pending_git_revert``). Swallowed even when
        # there's nothing to jump to, so it never beeps on a clean file.
        var has_shift = (event.mods & MOD_SHIFT) != 0
        var has_meta = (event.mods & MOD_META) != 0
        if has_ctrl and has_shift and not has_alt and not has_meta \
                and key == KEY_UP:
            _ = self.goto_change_chunk(-1, view)
            return True
        if has_ctrl and has_shift and not has_alt and not has_meta \
                and key == KEY_DOWN:
            _ = self.goto_change_chunk(1, view)
            return True
        # Cmd+Alt+Z reverts the git-change chunk under the caret straight to
        # HEAD (no popup). Consumed on a git file even when the caret isn't on
        # a change, so it never falls through to insert a literal 'z'.
        if has_meta and has_alt and not has_ctrl and not has_shift \
                and key == UInt32(ord("z")):
            _ = self.revert_chunk_at_cursor()
            return True
        # Column-draw mode (set by tap-then-hold-Alt in ``handle_mod_key``):
        # while Alt is still held, Up/Down stamps a fresh caret on the
        # adjacent row instead of word-jumping. Up/Down with no other
        # modifier shouldn't be touching the word-jump path — Alt is
        # held but ``_column_mode`` says "use that hold for drawing,
        # not for word steering."
        if self._column_mode and has_alt and not has_ctrl and key == KEY_UP:
            self.add_caret_above()
            self._scroll_to_cursor(view)
            return True
        if self._column_mode and has_alt and not has_ctrl and key == KEY_DOWN:
            self.add_caret_below()
            self._scroll_to_cursor(view)
            return True
        # Pre-edit floor for the highlight dirty-row marker — has to be
        # the lowest row any caret could affect, so look across the
        # primary's cursor + anchor *and* every extra caret. The
        # ``_max`` companion is the highest such row: a multi-caret
        # inline edit changes several rows in place (no line-count
        # change), so it's the high-water mark that stops the
        # incremental tokenizer from early-exiting before it re-colors
        # every caret's row.
        var pre_dirty_row_multi = self.selections[0].row
        if self.selections[0].anchor_row < pre_dirty_row_multi:
            pre_dirty_row_multi = self.selections[0].anchor_row
        var pre_dirty_row_multi_max = self.selections[0].row
        if self.selections[0].anchor_row > pre_dirty_row_multi_max:
            pre_dirty_row_multi_max = self.selections[0].anchor_row
        for selection_index in range(1, len(self.selections)):
            var c = self.selections[selection_index]
            if c.row < pre_dirty_row_multi:
                pre_dirty_row_multi = c.row
            if c.anchor_row < pre_dirty_row_multi:
                pre_dirty_row_multi = c.anchor_row
            if c.row > pre_dirty_row_multi_max:
                pre_dirty_row_multi_max = c.row
            if c.anchor_row > pre_dirty_row_multi_max:
                pre_dirty_row_multi_max = c.anchor_row
        if key == KEY_LEFT:
            if word:
                self._multi_move(2, extend, view.height(), self._content_width(view))
            else:
                self._multi_move(0, extend, view.height(), self._content_width(view))
        elif key == KEY_RIGHT:
            if word:
                self._multi_move(3, extend, view.height(), self._content_width(view))
            else:
                self._multi_move(1, extend, view.height(), self._content_width(view))
        elif key == KEY_UP:
            self._multi_move(4, extend, view.height(), self._content_width(view))
        elif key == KEY_DOWN:
            self._multi_move(5, extend, view.height(), self._content_width(view))
        elif key == KEY_HOME:
            self._multi_move(6, extend, view.height(), self._content_width(view))
        elif key == KEY_END:
            self._multi_move(7, extend, view.height(), self._content_width(view))
        elif key == KEY_PAGEUP:
            self._multi_move(8, extend, view.height(), self._content_width(view))
        elif key == KEY_PAGEDOWN:
            self._multi_move(9, extend, view.height(), self._content_width(view))
        elif key == KEY_BACKSPACE:
            if self.read_only:
                return True
            # Alt/Ctrl+Backspace deletes the whole word to the left
            # (macOS Option+Delete, Windows/Linux Ctrl+Backspace) by
            # selecting from the previous word boundary to the cursor and
            # deleting that. Scoped to a single caret with no active
            # selection: a backspace on a selection just clears it, and
            # the multi-caret cases fall through to the per-caret one-char
            # paths below.
            if word and not self.has_selection() \
                    and not self.has_extra_carets() \
                    and (self.selections[0].col > 0 or self.selections[0].row > 0):
                self._push_undo()
                var p = self._previous_word_pos(
                    self.selections[0].row, self.selections[0].col,
                )
                self.move_to(p[0], p[1], True)
                self._delete_selection()
                # ``p[0]`` is the (possibly earlier) row the deletion
                # starts on — at col 0 the word boundary is on the line
                # above, so this is the true lowest changed row.
                self._buffer_edited(p[0])
            # Multi-caret fast path: every caret can run an inline
            # backspace (either has a same-row selection it can replace
            # with nothing, or is mid-line). Cross-row selections and
            # col-0 carets still fall through to single-caret.
            elif self.has_extra_carets() \
                    and self._all_carets_inline_safe(_RUN_BACKSPACE):
                self._push_undo()
                self._multi_edit_inline(String(""), _RUN_BACKSPACE)
                self._buffer_edited(pre_dirty_row_multi, pre_dirty_row_multi_max)
            elif self.has_extra_carets() and self._all_carets_col0():
                # Every caret sits at column 0: backspace joins each
                # caret's row into the row above. A run of consecutive
                # col-0 carets collapses those rows into one line. Lands
                # here rather than the inline path above because col-0
                # carets fail _all_carets_inline_safe(_RUN_BACKSPACE). The highlight
                # floor drops one row — the join touches the row above
                # the topmost caret.
                self._push_undo()
                self._multi_join_backward()
                self._buffer_edited(max(pre_dirty_row_multi - 1, 0))
            else:
                # Single-caret fallback. Push once, capturing extras
                # if any, so a single undo restores the multi-caret
                # state. The original "no-op when nothing to delete"
                # guard becomes "no-op when nothing to delete AND no
                # extras" — collapsing extras is itself state worth
                # rolling back.
                # A run of plain one-character backspaces is one undo
                # step, like a run of typed characters: a snapshot per
                # press copied the line list every time.
                self._typing_key_edit(
                    _RUN_BACKSPACE, was_typing, previous_typing_kind,
                    previous_typing_ms, pre_dirty_row,
                )
            # As-you-type completion: when the popup is visible and
            # the cursor is still inside an identifier after the
            # backspace, re-stamp a request so the filtered list
            # refreshes. Stepping out of the word lets the
            # end-of-handler check close the popup naturally.
            if self.completion_popup_visible \
                    and self._cursor_after_word_codepoint():
                self._stamp_completion_request()
                did_auto_trigger = True
        elif key == KEY_DELETE:
            if self.read_only:
                return True
            if self.has_extra_carets() \
                    and self._all_carets_inline_safe(_RUN_DELETE):
                self._push_undo()
                self._multi_edit_inline(String(""), _RUN_DELETE)
                self._buffer_edited(pre_dirty_row_multi, pre_dirty_row_multi_max)
            else:
                # Single-caret fallback. As with backspace, push once
                # capturing extras so a single undo walks back to the
                # multi-caret state.
                self._typing_key_edit(
                    _RUN_DELETE, was_typing, previous_typing_kind,
                    previous_typing_ms, pre_dirty_row,
                )
        elif key == KEY_ENTER:
            # Alt+Enter on a misspelled word stamps a pending
            # ``SpellActionRequest`` for the host to surface its
            # spell-action popup. The naked ``KEY_ENTER`` path below
            # would split the line, so this *must* check the modifier
            # before falling through. We don't move the cursor, edit
            # the buffer, or touch undo — the pending request is the
            # only side effect.
            if has_alt:
                var sa = self.spell_run_at_cursor()
                if sa:
                    self.pending_spell_action = sa
                    return True
                # Diagnostic at the cursor? Open the diagnostic menu
                # anchored at the caret (which sits inside the squiggle) so
                # the user can pick a quickfix (e.g. "import typing.Any") —
                # same code path as right-clicking the squiggle. The caret
                # point accounts for gutters, wrap and multibyte text; the
                # menu's ``_rect`` clamps to screen.
                var found_diagnostic = self.diagnostic_at_cursor()
                if found_diagnostic:
                    var diagnostic = found_diagnostic.value()
                    var ax = view.a.x
                    var ay = view.a.y
                    var caret = self._cursor_screen_point(view)
                    if caret:
                        ax = caret.value().x
                        ay = caret.value().y
                    var label = _diagnostic_label(diagnostic)
                    self.pending_diagnostic_menu = Optional[
                        DiagnosticMenuRequest
                    ](DiagnosticMenuRequest(label^, ax, ay, diagnostic))
                    return True
                # Anywhere else: open the context menu at the caret — the
                # keyboard counterpart to a right-click. The host drains
                # ``pending_context_menu``.
                if self.request_context_menu_at_cursor(view):
                    return True
                # Caret scrolled out of view: leave the event for the
                # caller to bind to a hotkey of its own.
                return False
            if self.read_only:
                return True
            # Enter splits a row, which would shift every caret below;
            # multi-caret Enter isn't supported in this MVP. Push once
            # before clearing extras so a single undo restores the
            # multi-caret state.
            self._push_undo()
            self.clear_extra_carets()
            if self.has_selection():
                self._delete_selection()
            # Compute the new line's indent before splitting so we can
            # mirror the source line's leading whitespace (and add one
            # extra step when the cursor sits after a brace, bracket,
            # paren, or Python ``:``).
            var previous_line = self.buffer.line(self.selections[0].row)
            var indent = _smart_indent_for_enter(
                previous_line, self.selections[0].col, self.editorconfig,
            )
            var p = self.buffer.split(self.selections[0].row, self.selections[0].col)
            self.move_to(p[0], p[1], False)
            if len(indent.as_bytes()) > 0:
                self.buffer.insert(self.selections[0].row, self.selections[0].col, indent)
                self.move_to(
                    self.selections[0].row,
                    self.selections[0].col + len(indent.as_bytes()),
                    False,
                )
            self._buffer_edited(pre_dirty_row)
            # On-type formatting trigger for newline (many servers reindent
            # on '\n'): stamp the post-split cursor + the newline char.
            self.pending_on_type = Optional[HoverRequest](
                HoverRequest(self.selections[0].row, self.selections[0].col),
            )
            self.pending_on_type_ch = String("\n")
        elif key == KEY_TAB:
            if self.read_only:
                return True
            var shift_tab = (event.mods & MOD_SHIFT) != 0
            if shift_tab:
                self._collapse_extras_with_undo()
                # Shift+Tab dedents the cursor's line, or every line in
                # the selection when one is active.
                var row_range = self._line_op_range()
                self._dedent_rows(row_range[0], row_range[1], pre_dirty_row)
            elif self.has_selection():
                self._collapse_extras_with_undo()
                # Tab on a selection indents every line in the selection.
                var row_range = self._line_op_range()
                self._indent_rows(row_range[0], row_range[1], pre_dirty_row)
            else:
                # No primary selection: Tab is an inline insert of the
                # indent string. The multi-caret path also runs through
                # ``_multi_edit_inline`` so a caret carrying a same-row
                # selection (e.g. a double-clicked word) has its
                # selection replaced by the indent rather than the
                # editor silently dropping it.
                self._push_undo()
                var indent = self.editorconfig.indent_string()
                if self.has_extra_carets() \
                        and self._all_carets_inline_safe(_RUN_INSERT):
                    self._multi_edit_inline(indent, _RUN_INSERT)
                else:
                    # Either single-caret or one of the extras has a
                    # cross-row selection — collapse and fall back.
                    if self.has_extra_carets():
                        self._collapse_extras_with_undo()
                    var indent_n = len(indent.as_bytes())
                    self.buffer.insert(
                        self.selections[0].row, self.selections[0].col, indent,
                    )
                    self.move_to(
                        self.selections[0].row, self.selections[0].col + indent_n, False,
                    )
                self._buffer_edited(pre_dirty_row_multi, pre_dirty_row_multi_max)
        elif chord == CLIP_SELECT_ALL:
            self.select_all()
        elif chord == CLIP_COPY:
            # Ctrl+C — non-mutating copy. No undo snapshot needed. The
            # carets stay: a multi-caret copy is usually followed by a
            # paste back over the same column.
            self.copy_to_clipboard()
        elif chord == CLIP_CUT:
            if self.read_only:
                return True
            self.cut_to_clipboard()
        elif chord == CLIP_PASTE:
            if self.read_only:
                return True
            # Multi-caret paste is supported (``_multi_paste``), so no
            # collapse here — the extras are what makes it a broadcast.
            self.paste_from_clipboard()
        elif is_printable_text_key(key):
            # Printable text — the range and the reasoning behind each
            # exclusion live in ``is_printable_text_key``.
            # Modified letters are commands, not text — defer to whatever
            # the caller wants to do with them (e.g., a hotkey table).
            # MOD_SHIFT is fine: capitals already arrive with a different
            # codepoint, so a leftover SHIFT bit just means a shifted
            # printable that the terminal pre-folded. ``MOD_META`` has
            # to be in the check too — without it, Cmd+B (which isn't
            # bound to any hotkey or editor command) used to fall
            # through and insert ``b`` into the buffer.
            if (event.mods & (MOD_CTRL | MOD_ALT | MOD_META)) != 0:
                return False
            if self.read_only:
                return True
            var now = monotonic_ms()
            # Multi-caret typing: collapse to a fresh undo step (the
            # debounce-extension logic would interact awkwardly with
            # carets coming and going) and broadcast via the inline
            # helper. Same-row selections per caret are handled — each
            # selection is replaced by the typed char. Cross-row
            # selections on any caret still force a fallback.
            if self.has_extra_carets() \
                    and self._all_carets_inline_safe(_RUN_INSERT):
                self._push_undo()
                self._multi_edit_inline(chr(Int(key)), _RUN_INSERT)
                self._typing_active = True
                self._typing_last_ms = now
                self._typing_kind = _RUN_INSERT
                self._buffer_edited(pre_dirty_row_multi, pre_dirty_row_multi_max)
            else:
                # Cross-row selections + multi-caret typing isn't
                # supported; snapshot the multi-state so undo can
                # restore it, then collapse so the destructive replace
                # below only runs on the primary.
                self._collapse_extras_with_undo()
                # Group consecutive printable inserts into a single undo
                # step. Boundaries: a typing pause longer than
                # ``_TYPING_DEBOUNCE_MS``, an active selection (typing-
                # into-selection is a destructive replace, not a
                # continuation), or anything that already cleared
                # ``was_typing`` (cursor move, edit, paste, mouse, …).
                self._typing_key_edit(
                    _RUN_INSERT, was_typing, previous_typing_kind,
                    previous_typing_ms, pre_dirty_row, chr(Int(key)),
                )
            # As-you-type completion. Stamp a fresh request whenever
            # the typed byte extends an identifier (ASCII letter,
            # digit, or underscore) or is a member-access trigger
            # (``.``). Non-word punctuation falls through to the
            # bottom-of-handler logic, which closes any visible popup.
            if _is_completion_autotrigger_byte(key):
                self._stamp_completion_request()
                did_auto_trigger = True
            # Signature-help trigger: opening a call or stepping to the
            # next argument. The host gates the actual request behind the
            # ``lsp_signature_help`` setting + server capability.
            if key == UInt32(ord("(")) or key == UInt32(ord(",")):
                self.pending_signature_help = Optional[HoverRequest](
                    HoverRequest(
                        self.selections[0].row, self.selections[0].col,
                    ),
                )
            # On-type formatting trigger: stamp the just-typed char + the
            # post-insert cursor. The host fires a request only when the
            # char is in the server's declared trigger set.
            self.pending_on_type = Optional[HoverRequest](
                HoverRequest(
                    self.selections[0].row, self.selections[0].col,
                ),
            )
            self.pending_on_type_ch = chr(Int(key))
        else:
            return False
        self._scroll_to_cursor(view)
        # As-you-type popup management. ``did_auto_trigger`` is True
        # iff this keystroke explicitly re-stamped a completion
        # request (typing an identifier char or backspacing inside
        # one). For other paths (cursor moves, etc.), keep the popup
        # alive as long as the cursor is still inside the *same*
        # identifier we anchored on — left/right arrow inside the
        # prefix re-filters the popup rather than dismissing it,
        # which matches every modern IDE. Leaving the identifier
        # (jumping rows, moving past the anchor, landing on a non-
        # word char) closes the popup.
        if self.completion_popup_visible and not did_auto_trigger:
            if self.selections[0].row == self.completion_anchor_row \
                    and self.selections[0].col >= self.completion_anchor_col \
                    and self.completion_prefix_start() \
                        == self.completion_anchor_col:
                self._stamp_completion_request()
            else:
                self.close_completion_popup()
        # Re-tokenize only when this keystroke actually mutated the
        # buffer. Mutating branches report the rows they changed to
        # ``_buffer_edited``, which sets ``dirty`` and calls
        # ``_mark_highlight_dirty``; the actual tokenization is deferred to the
        # render path's ``Editor.flush_highlights`` call so we don't
        # need a ``GrammarRegistry`` parameter on every edit method.
        return True

    # --- clipboard / programmatic edit API --------------------------------

    def selection_text(self) -> String:
        """Return the currently-selected text (empty when no selection).
        Delegates to ``Selection.extracted_text`` — same byte-slice
        iteration the DebugPane output panel uses for its Cmd+C copy.

        In an inline-diff view (review mode) the removed (phantom) rows are
        woven into the copy in the order they're shown, so dragging across a
        change and copying yields exactly what's on screen — kept and deleted
        lines interleaved. See ``_diff_selection_text``."""
        if self.has_extra_carets() and self._any_caret_has_selection():
            return self._multi_selection_text()
        if self.diff_active and self.has_selection():
            return self._diff_selection_text()
        return self._selection_view().extracted_text(self.buffer.lines)

    def _multi_selection_text(self) -> String:
        """``selection_text`` with several carets: each caret's selection,
        top to bottom, joined by newlines. A caret with an empty selection
        contributes an empty line rather than being skipped, so the line
        count always equals the caret count — which is what lets
        ``_multi_paste`` distribute the copy back one line per caret."""
        var carets = self._all_carets_asc()
        var out = String("")
        for caret_index in range(len(carets)):
            var c = carets[caret_index]
            if caret_index > 0:
                out += String("\n")
            out += Selection(
                True, False, c.anchor_row, c.anchor_col, c.row, c.col,
            ).extracted_text(self.buffer.lines)
        return out^

    def _diff_selection_text(self) -> String:
        """``selection_text`` for an inline-diff view: the selected real
        rows with the removed (phantom) lines that render *between* them
        spliced back in, so the copy mirrors the on-screen diff.

        The caret can only land on real buffer rows (a click on a phantom row
        snaps to the nearest real row), so the selection endpoints are real;
        a phantom block in ``diff_phantom_buckets[a]`` renders just before
        row ``a``, hence sits inside the selection exactly when
        ``s_line < a <= e_line``. ``_paint_phantom_rows`` highlights the same
        rows with the identical rule so the overlay and the copy agree."""
        var r = self.selection()
        var s_line = r[0]; var s_col = r[1]
        var e_line = r[2]; var e_col = r[3]
        if s_line == e_line:
            return byte_slice(self.buffer.line(s_line), s_col, e_col)
        var first_line = self.buffer.line(s_line)
        var out = byte_slice(first_line, s_col, len(first_line.as_bytes()))
        for a in range(s_line + 1, e_line + 1):
            if a < len(self.diff_phantom_buckets):
                for ref phantom_index in self.diff_phantom_buckets[a]:
                    if 0 <= phantom_index and phantom_index < len(self.diff_phantom_text):
                        out = out + String("\n") + self.diff_phantom_text[phantom_index]
            if a < e_line:
                out = out + String("\n") + self.buffer.line(a)
            else:
                out = out + String("\n") + byte_slice(
                    self.buffer.line(a), 0, e_col,
                )
        # Trailing deletions at EOF render *after* the last row, so they're
        # only part of the selection when it runs through the end of it.
        var n_lines = self.buffer.line_count()
        var last_n = len(self.buffer.line(e_line).as_bytes())
        if e_line == n_lines - 1 and e_col >= last_n \
                and n_lines < len(self.diff_phantom_buckets):
            for ref phantom_index in self.diff_phantom_buckets[n_lines]:
                if 0 <= phantom_index and phantom_index < len(self.diff_phantom_text):
                    out = out + String("\n") + self.diff_phantom_text[phantom_index]
        return out^

    def _selection_view(self) -> Selection:
        """The primary caret (``selections[0]``) as a ``Selection`` value,
        for the shared text-extraction logic."""
        return Selection(
            self.has_selection(), False,
            self.selections[0].anchor_row, self.selections[0].anchor_col,
            self.selections[0].row, self.selections[0].col,
        )

    def cut_selection(mut self) -> String:
        """Remove and return the selected text. Pushes an undo step iff a
        selection actually existed (so calling cut with no selection is a
        true no-op). No-op (returns empty string) when the editor is
        read-only. The selection half of ``cut_to_clipboard``, which tests
        can drive without the system clipboard."""
        if self.read_only:
            return String("")
        var text = self.selection_text()
        if self.has_selection():
            var pre = self.selections[0].row
            if self.selections[0].anchor_row < pre:
                pre = self.selections[0].anchor_row
            self._push_undo()
            self._delete_selection()
            self._buffer_edited(pre)
        return text

    def paste_text(mut self, text: String):
        """Replace any selection then insert ``text`` (newlines split lines).
        Pushes an undo step when there's something to do — a paste with
        empty clipboard and no selection is a no-op and won't disturb the
        undo history. No-op when the editor is read-only.

        With multiple cursors active the text lands at *every* caret —
        see ``_multi_paste`` for the distribute-vs-broadcast rule."""
        if self.read_only:
            return
        if self.has_extra_carets():
            self._multi_paste(text, False)
            return
        if len(text.as_bytes()) == 0 and not self.has_selection():
            return
        var pre_dirty_row = self.selections[0].row
        if self.has_selection() and self.selections[0].anchor_row < pre_dirty_row:
            pre_dirty_row = self.selections[0].anchor_row
        self._push_undo()
        if self.has_selection():
            self._delete_selection()
        self._insert_text(text)
        self._buffer_edited(pre_dirty_row)

    def select_all(mut self):
        """Select the whole buffer — the Ctrl/Cmd+A action.

        Pure selection move: no buffer mutation, no undo, no extras (a
        select-all on top of multi-cursor would collapse to one selection
        anyway). Anchor at (0, 0), cursor at end of the last line — same
        direction as a Shift-Down/End drive, so subsequent shift-arrows
        extend the way the user expects.

        A method rather than a branch inside ``handle_key`` because the
        desktop's ``edit:select-all`` action (Edit menu / ``Cmd+A`` matched
        by the host menu before the keystroke reaches us) has to reach the
        same code.
        """
        self.clear_extra_carets()
        var n_rows = self.buffer.line_count()
        if n_rows > 0:
            var last = n_rows - 1
            self.move_to(0, 0, False)
            self.move_to(last, self.buffer.line_length(last), True)

    def copy_to_clipboard(mut self):
        """Copy the current selection to the system clipboard. With no
        selection, copy the whole current line including its trailing
        newline — matches the behavior in VS Code/Sublime/JetBrains
        where Ctrl+C with an empty selection grabs the cursor's line.

        With several carets, any of them holding a selection makes this a
        multi-selection copy (see ``_multi_selection_text``)."""
        if self.has_selection() or (
            self.has_extra_carets() and self._any_caret_has_selection()
        ):
            clipboard_copy(self.selection_text())
        elif self.has_extra_carets():
            self._line_copy_text = self._caret_lines_text()
            clipboard_copy(self._line_copy_text)
        else:
            var r = self.selections[0].row
            clipboard_copy(self.buffer.line(r) + String("\n"))
            # No selection means nothing on screen marks what was grabbed,
            # so flash the whole copied line — most useful under soft/smart
            # wrap, where the line spans several visual rows. ``paint``
            # reads these two fields and blinks the overlay.
            self._copy_flash_line = r
            self._copy_flash_start_ms = monotonic_ms()

    def cut_to_clipboard(mut self):
        """Copy the selection to the clipboard, then remove it from the
        buffer. With no selection, cut the whole current line (including
        its trailing newline). Read-only editors fall through to a copy
        without mutating the buffer.

        With several carets holding selections, every caret's selection is
        copied (newline-joined, see ``_multi_selection_text``) and removed,
        leaving a caret where each one was."""
        if self.has_extra_carets() and self._any_caret_has_selection():
            clipboard_copy(self.selection_text())
            if not self.read_only:
                # An empty paste over every caret is exactly "delete each
                # selection, keep the carets", with the undo step.
                self._multi_paste(String(""), False)
            return
        if self.has_selection():
            if self.read_only:
                clipboard_copy(self.selection_text())
                return
            clipboard_copy(self.cut_selection())
            return
        if self.has_extra_carets():
            self._line_copy_text = self._caret_lines_text()
            clipboard_copy(self._line_copy_text)
            if not self.read_only:
                self._cut_caret_lines()
            return
        # Whole-line mode.
        var r = self.selections[0].row
        var text = self.buffer.line(r) + String("\n")
        if self.read_only:
            clipboard_copy(text)
            return
        clipboard_copy(text)
        self._push_undo()
        if self.buffer.line_count() == 1:
            # Only line in the buffer — keep one (now empty) line.
            self.buffer.lines[0] = String("")
            self.buffer.clear_marks()
            self.move_to(0, 0, False)
        else:
            self.buffer.delete_rows(r, 1)
            self.move_to(r, 0, False)
        self._buffer_edited(r)

    def _caret_rows_asc(self) -> List[Int]:
        """The distinct rows holding a caret, top to bottom."""
        var carets = self._all_carets_asc()
        var rows = List[Int]()
        for ref caret in carets:
            var r = caret.row
            if len(rows) == 0 or rows[len(rows) - 1] != r:
                rows.append(r)
        return rows^

    def _caret_lines_text(self) -> String:
        """The no-selection multi-caret copy: every caret's whole line,
        each with its trailing newline, top to bottom (a row with two
        carets is copied once). The trailing newline makes it a
        line-clipboard, so pasting it back over the same carets puts each
        line above its own caret — see ``_multi_paste``."""
        var rows = self._caret_rows_asc()
        var out = String("")
        for ref row in rows:
            out += self.buffer.line(row) + String("\n")
        return out^

    def _cut_caret_lines(mut self):
        """Remove every caret's line (the no-selection multi-caret cut),
        leaving one caret at column 0 of the line that moved up into each
        removed line's place. Keeps one empty line if the cut empties
        the buffer, like the single-caret cut."""
        var rows = self._caret_rows_asc()
        self._push_undo()
        var row_index = len(rows) - 1
        while row_index >= 0:
            self.buffer.delete_rows(rows[row_index], 1)
            row_index -= 1
        if self.buffer.line_count() == 0:
            # Every row (and so every bookmark) is gone.
            self.buffer.lines.append(String(""))
        var max_row = self.buffer.line_count() - 1
        var carets = List[Caret]()
        for removed_index in range(len(rows)):
            # ``removed_index`` removed rows sat above this one.
            var target_row = rows[removed_index] - removed_index
            if target_row > max_row:
                target_row = max_row
            carets.append(Caret(target_row, 0, 0, target_row, 0))
        self._install_carets(carets^)
        self._buffer_edited(rows[0])

    def paste_from_clipboard(mut self):
        """Replace any selection with the system clipboard's contents.
        With no selection, a clipboard whose text ends in ``\\n`` is
        treated as a line-clipboard and inserted as new lines above the
        current line (cursor stays on its original line, now displaced
        down)."""
        self.paste_clipboard_text(clipboard_paste())

    def paste_clipboard_text(mut self, text: String):
        """``paste_from_clipboard`` with the clipboard text supplied by the
        caller — used by the native host, which reads (and Unicode-normalizes)
        the system pasteboard itself before handing the text down. Shares the
        line-clipboard handling so host pastes behave identically to the
        in-core ``clipboard_paste`` path."""
        var bytes = text.as_bytes()
        var length = len(bytes)
        var line_mode = (
            not self._any_caret_has_selection()
            and length > 0
            and bytes[length - 1] == 0x0A
        )
        if self.has_extra_carets():
            self._multi_paste(text, line_mode)
        elif line_mode:
            self._paste_as_line(text)
        else:
            self.paste_text(text)

    def _paste_as_line(mut self, text: String):
        """Insert ``text`` (which ends in ``\\n``) above the cursor's
        current line, leaving the cursor on its original line at the
        same column."""
        if self.read_only:
            return
        if len(text.as_bytes()) == 0:
            return
        var pre_dirty_row = self.selections[0].row
        self._push_undo()
        var original_col = self.selections[0].col
        self.move_to(self.selections[0].row, 0, False)
        self._insert_text(text)
        # ``_insert_text`` parks the cursor at column 0 of the line that
        # *was* the original current line. Restore the column (clamped).
        var line_n = self.buffer.line_length(self.selections[0].row)
        var col = original_col
        if col > line_n:
            col = line_n
        self.move_to(self.selections[0].row, col, False)
        self._buffer_edited(pre_dirty_row)

    # --- bookmarks --------------------------------------------------------
    #
    # TextPad-style line bookmarks. The flags live on ``TextBuffer`` (see
    # ``TextBuffer.marks``), whose structural edits keep each one on its
    # line; these are the commands on top. Each is at most one pass over
    # the rows, so they stay instant on files of hundreds of thousands of
    # lines. Setting or clearing bookmarks isn't an undo step (like
    # TextPad); deleting the lines is, and undoing it restores them.

    def bookmark_count(self) -> Int:
        return self.buffer.mark_count

    def toggle_bookmark(mut self):
        """Toggle the bookmark on every caret's line."""
        var rows = self._caret_rows_asc()
        for ref row in rows:
            self.buffer.set_mark(row, not self.buffer.is_marked(row))

    def toggle_bookmark_at(mut self, row: Int):
        """Toggle the bookmark on ``row`` (the gutter menu's row, not the
        carets')."""
        if row >= 0 and row < self.buffer.line_count():
            self.buffer.set_mark(row, not self.buffer.is_marked(row))

    def clear_bookmarks(mut self):
        self.buffer.clear_marks()

    def invert_bookmarks(mut self):
        self.buffer.invert_marks()

    def mark_matching_lines(
        mut self, needle: String, opts: SearchOptions, on: Bool,
    ) -> Int:
        """Bookmark (``on``) or un-bookmark every line with a match for
        ``needle``, through the same cached searcher as Find. Returns how
        many lines changed. A zero-width match counts, so the regex
        ``^$`` marks the blank lines."""
        if len(needle.as_bytes()) == 0:
            return 0
        var searcher = self._search_cache.get(needle, opts)
        if not searcher.usable():
            return 0
        var changed = 0
        for row in range(self.buffer.line_count()):
            if self.buffer.is_marked(row) == on:
                continue
            if searcher.search(self.buffer.lines[row], 0):
                self.buffer.set_mark(row, on)
                changed += 1
        return changed

    def goto_bookmark(mut self, forward: Bool, view: Rect) -> Bool:
        """Jump to the next (``forward``) or previous bookmarked line,
        wrapping around the file. False when there are no bookmarks."""
        if self.buffer.mark_count == 0:
            return False
        var line_count = self.buffer.line_count()
        var current = self.selections[0].row
        for step in range(1, line_count + 1):
            var r = current + step if forward else current - step
            if r >= line_count:
                r -= line_count
            elif r < 0:
                r += line_count
            if self.buffer.is_marked(r):
                self.clear_extra_carets()
                self.move_to(r, 0, False)
                self.reveal_cursor(view, golden=True)
                return True
        return False

    def bookmarked_text(self) -> String:
        """Every bookmarked line with its newline, top to bottom: a
        line-clipboard, like the no-selection copy, so pasting puts the
        lines back as whole lines."""
        var out = String("")
        if self.buffer.mark_count == 0:
            return out^
        for row in range(self.buffer.line_count()):
            if self.buffer.is_marked(row):
                out += self.buffer.lines[row]
                out += String("\n")
        return out^

    def copy_bookmarked_lines(mut self) -> Int:
        """Copy the bookmarked lines; returns how many."""
        var n = self.buffer.mark_count
        if n > 0:
            clipboard_copy(self.bookmarked_text())
        return n

    def cut_bookmarked_lines(mut self) -> Int:
        """Copy the bookmarked lines, then delete them (copy only when the
        buffer is read-only, like the plain cut). Returns how many."""
        var n = self.copy_bookmarked_lines()
        if n > 0 and not self.read_only:
            _ = self.delete_bookmarked_lines()
        return n

    def delete_bookmarked_lines(mut self) -> Int:
        """Delete every bookmarked line as one undo step; returns how
        many. The caret stays on its line, or moves to the line after it
        when its own line goes."""
        if self.read_only or self.buffer.mark_count == 0:
            return 0
        self._push_undo()
        var current = self.selections[0].row
        var first = -1
        var above = 0
        for row in range(self.buffer.line_count()):
            if self.buffer.is_marked(row):
                if first < 0:
                    first = row
                if row < current:
                    above += 1
        var n = self.buffer.delete_marked_rows()
        self.clear_extra_carets()
        self.move_to(current - above, 0, False)
        # Scattered deletions defeat the speculative diagnostic shift;
        # the LSP refresh repopulates them.
        self.clear_diagnostics()
        self._buffer_edited(first)
        return n

    # --- turbo-style editor commands --------------------------------------

    def goto_line(mut self, one_based_line: Int):
        """Move the cursor to the start of ``one_based_line`` (clamped)."""
        self.move_to(one_based_line - 1, 0, False)

    def selection_is_search_match(
        mut self, needle: String,
        opts: SearchOptions = default_search_options(),
    ) -> Bool:
        """True when the current selection is *itself* a hit for
        ``needle`` under ``opts``.

        This is the question the Replace button asks: a selection that
        matches gets replaced, one that doesn't just steps forward to the
        first real match (same UX as VS Code / JetBrains). It runs
        through the same cached searcher as ``find_next``, so the two
        can't disagree about what a given set of toggles matches, and
        Replace doesn't compile a second (never-freed) regex for a needle
        the walk already compiled.
        """
        if len(needle.as_bytes()) == 0:
            return False
        var selection = self.selection_text()
        return self._search_cache.get(needle, opts).matches_whole(selection)

    def find_next(
        mut self, needle: String,
        opts: SearchOptions = default_search_options(),
    ) -> Bool:
        """Search forward from the cursor for ``needle``; select on hit.

        ``opts`` carries the Cc / W / .* toggles from the Find prompt.
        Both the literal and the regex mode run through one loop over
        lines; ``LineSearcher`` decides per line whether the branchless
        SIMD byte scan is equivalent to libonig or whether that line
        needs the regex. We skip the current selection by starting one
        byte past ``cursor_col`` on the cursor's row, so a repeated
        press steps to the next match."""
        if len(needle.as_bytes()) == 0:
            return False
        var searcher = self._search_cache.get(needle, opts)
        if not searcher.usable():
            return False
        # Search the rest of the current line, then subsequent lines, then wrap.
        var start_row = self.selections[0].row
        var start_col = self.selections[0].col + 1   # skip past current match
        for pass_index in range(2):
            var r0 = start_row if pass_index == 0 else 0
            var r1 = self.buffer.line_count() if pass_index == 0 else start_row + 1
            for r in range(r0, r1):
                var line = self.buffer.line(r)
                var first_col = start_col if (pass_index == 0 and r == start_row) else 0
                var m = searcher.search(line, first_col)
                if m:
                    var found = m.value()
                    if found.end <= found.start:
                        continue
                    self.move_to(r, found.start, False)
                    self.move_to(r, found.end, True)
                    return True
        return False

    def find_previous(
        mut self, needle: String,
        opts: SearchOptions = default_search_options(),
    ) -> Bool:
        """Search backward from the cursor for ``needle``; select on hit.
        Wraps around to the file end when nothing earlier matches.

        Mirrors ``find_next``: one loop over lines, with
        ``LineSearcher`` picking the SIMD byte scan or libonig per line.
        Neither has a reverse search, so within a line we walk forward
        keeping the right-most hit that starts at or before the start
        (``LineSearcher.rsearch``)."""
        if len(needle.as_bytes()) == 0:
            return False
        var searcher = self._search_cache.get(needle, opts)
        if not searcher.usable():
            return False
        # Start: the leftmost end of the current selection / cursor. We
        # subtract one byte so a repeated press steps to the *previous*
        # match instead of re-finding the one already selected.
        var selection = self.selection()
        var start_row = selection[0]
        var start_col = selection[1] - 1
        # First pass walks rows from start_row down to 0 inclusive;
        # second pass wraps and walks from the last row back up to
        # start_row + 1 (so the start row's earlier columns get a
        # chance on the first pass, never twice).
        for pass_index in range(2):
            var r_top: Int
            var r_bot: Int
            if pass_index == 0:
                r_top = 0
                r_bot = start_row
            else:
                r_top = start_row + 1
                r_bot = self.buffer.line_count() - 1
            var r = r_bot
            while r >= r_top:
                var line = self.buffer.line(r)
                var limit: Int
                if pass_index == 0 and r == start_row:
                    limit = start_col
                else:
                    limit = len(line.as_bytes())
                var m = searcher.rsearch(line, limit)
                if m:
                    var found = m.value()
                    if found.end > found.start:
                        self.move_to(r, found.start, False)
                        self.move_to(r, found.end, True)
                        return True
                r -= 1
        return False

    def toggle_comment(mut self, prefix: String = String("")):
        """Toggle a line-comment prefix on every line touched by the selection
        (or the current line if no selection). No-op when the editor is
        read-only.

        The prefix is inserted at the start of the non-whitespace content
        on each line. When multiple lines are selected the column is the
        shared leading whitespace across all non-blank lines, so a block
        like ``    foo()`` / ``        bar()`` keeps the inner indentation
        intact: the outer four spaces are preserved and the prefix lands
        at column 4 on both rows. Blank / whitespace-only lines are
        skipped — there is no non-whitespace position to mark.

        When ``prefix`` is empty (the default), the prefix is derived from
        the buffer's file extension via ``line_comment_for_extension`` —
        ``# `` for Python/Mojo/YAML/shell, ``-- `` for SQL/Lua, etc. Falls
        back to ``// `` for unknown / file-less buffers."""
        if self.read_only:
            return
        var effective_prefix = prefix
        if len(effective_prefix.as_bytes()) == 0:
            effective_prefix = line_comment_for_extension(
                extension_of(self.file_path)
            )
            if len(effective_prefix.as_bytes()) == 0:
                effective_prefix = String("// ")
        self._push_undo()
        var rows = self._line_op_range()
        var start_row = rows[0]
        var end_row = rows[1]
        var prefix_length = len(effective_prefix.as_bytes())
        var effective_prefix_bytes = effective_prefix.as_bytes()

        # Common leading-whitespace bytes across all non-blank lines in
        # the range. Tracked as (reference byte vector, current shared
        # length) so we can shrink to the longest matching prefix as new
        # lines are encountered. Mixed tabs/spaces collapse the shared
        # prefix at the first byte that diverges.
        var common_bytes = List[UInt8]()
        var common_len = 0
        var saw_nonblank = False
        for row in range(start_row, end_row + 1):
            var line = self.buffer.line(row)
            var line_bytes = line.as_bytes()
            var leading = leading_indent_bytes(line)
            if leading == len(line_bytes):
                continue  # blank / whitespace-only
            if not saw_nonblank:
                for offset in range(leading):
                    common_bytes.append(line_bytes[offset])
                common_len = leading
                saw_nonblank = True
            else:
                var shared_max = common_len if common_len < leading else leading
                var offset = 0
                while offset < shared_max and common_bytes[offset] == line_bytes[offset]:
                    offset += 1
                common_len = offset

        # If every non-blank line already carries the prefix at the
        # shared-indent column, the toggle strips; otherwise it adds.
        var all_commented = saw_nonblank
        for row in range(start_row, end_row + 1):
            if not all_commented:
                break
            var line = self.buffer.line(row)
            var line_bytes = line.as_bytes()
            if leading_indent_bytes(line) == len(line_bytes):
                continue  # blank: doesn't participate in the vote
            if len(line_bytes) < common_len + prefix_length:
                all_commented = False
                break
            for offset in range(prefix_length):
                if line_bytes[common_len + offset] != effective_prefix_bytes[offset]:
                    all_commented = False
                    break

        for row in range(start_row, end_row + 1):
            var line = self.buffer.line(row)
            var line_length = len(line.as_bytes())
            if leading_indent_bytes(line) == line_length:
                continue  # leave blank lines alone
            if all_commented:
                var before = byte_slice(line, 0, common_len)
                var after = byte_slice(line, common_len + prefix_length, line_length)
                self.buffer.lines[row] = before + after
            else:
                var before = byte_slice(line, 0, common_len)
                var after = byte_slice(line, common_len, line_length)
                self.buffer.lines[row] = before + effective_prefix + after
        # Toggle-comment edits every row in ``start_row..er`` in place (the
        # line count doesn't change), so the incremental tokenizer
        # can't see the edit from the line count alone. Pass ``end_row`` as
        # the high-water mark so the post-stack early-exit can't fire
        # before re-tokenizing all the commented rows — a single-line
        # comment returns to the base stack right after ``start_row``, which
        # would otherwise leave ``start_row+1..er`` painted with stale,
        # uncommented highlights.
        self._buffer_edited(start_row, end_row)

    def toggle_case(mut self):
        """Invert ASCII case across the current selection (no-op if empty
        or when the editor is read-only)."""
        if self.read_only:
            return
        if not self.has_selection():
            return
        self._push_undo()
        var selection = self.selection()
        var start_row = selection[0]; var start_col = selection[1]
        var end_row = selection[2]; var end_col = selection[3]
        for row in range(start_row, end_row + 1):
            var line = self.buffer.line(row)
            var bytes = line.as_bytes()
            var col_start = start_col if row == start_row else 0
            var col_end = end_col if row == end_row else len(bytes)
            var new_bytes = List[UInt8]()
            for offset in range(len(bytes)):
                if col_start <= offset and offset < col_end:
                    new_bytes.append(swap_ascii_case(bytes[offset]))
                else:
                    new_bytes.append(bytes[offset])
            self.buffer.lines[row] = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=new_bytes.unsafe_ptr(), length=len(new_bytes))))
        # ``toggle_case`` edits ``start_row..er`` in place; ``start_row`` is the
        # lowest changed row, ``end_row`` the high-water mark that keeps the
        # incremental tokenizer from early-exiting before it re-colors
        # every edited row.
        self._buffer_edited(start_row, end_row)

    def sort_lines(mut self):
        """Sort the lines touched by the selection alphabetically, ignoring
        case; with no selection, sort the whole buffer. Ordered by the
        user's locale where the platform can collate, by Unicode case fold
        otherwise (see ``line_sort.mojo``). Stable, so lines differing only
        in case keep their relative order. No-op when read-only or when the
        lines are already in order."""
        if self.read_only:
            return
        var start_row = 0
        var end_row = self.buffer.line_count() - 1
        var ends_at_next_row = False
        if self.has_selection():
            var rng = self._line_op_range()
            start_row = rng[0]
            end_row = rng[1]
            ends_at_next_row = self.selection()[2] > end_row
        if end_row <= start_row:
            return
        var rows = List[String]()
        for row in range(start_row, end_row + 1):
            rows.append(self.buffer.line(row))
        var order = sorted_order_ci(rows)
        var changed = False
        for row_index in range(len(rows)):
            if rows[order[row_index]] != rows[row_index]:
                changed = True
                break
        if not changed:
            return
        self._push_undo()
        # A bookmark goes with its line's text
        var marked = List[Bool](capacity=len(rows))
        for row_index in range(len(rows)):
            marked.append(self.buffer.is_marked(start_row + row_index))
        for rank in range(len(order)):
            self.buffer.lines[start_row + rank] = rows[order[rank]]
            self.buffer.set_mark(start_row + rank, marked[order[rank]])
        self.move_to(start_row, 0, False)
        if ends_at_next_row:
            self.move_to(end_row + 1, 0, True)
        else:
            self.move_to(end_row, len(self.buffer.line(end_row).as_bytes()), True)
        self._buffer_edited(start_row, end_row)

    def _insert_text_at(
        mut self, row: Int, col: Int, text: String,
    ) -> Tuple[Int, Int]:
        """Insert ``text`` at ``(row, col)`` — splitting the line on every
        ``\\n`` — and return the position just past the inserted text.
        Touches no caret, so a multi-caret loop can drive it once per
        caret; ``_insert_text`` is the primary-caret wrapper."""
        if row < 0 or row >= self.buffer.line_count():
            return (row, col)
        return self.buffer.replace_range(row, col, row, col, text)

    def _insert_text(mut self, text: String):
        var p = self._insert_text_at(
            self.selections[0].row, self.selections[0].col, text,
        )
        self.move_to(p[0], p[1], False)

    def longest_line_width(self) -> Int:
        """Widest line in *display columns* — used by the surrounding window
        to size its horizontal scroll bar and to clamp horizontal scroll.

        Painted cells (not byte length): the scroll axis and the bar's
        ``visible`` extent are both in cells, so measuring the line in bytes
        inflated the range on multi-byte lines and let the editor scroll past
        the content into blank space. ``text_cells`` rather than
        ``display_columns`` so tabs count at their expanded width, as painted.

        Cached by ``clamp_scroll`` (every frame) until the next edit."""
        if self._longest_w >= 0:
            return self._longest_w
        var m = 0
        for row in range(self.buffer.line_count()):
            var n = text_cells(self.buffer.line(row))
            if n > m: m = n
        # Inline-diff removed (phantom) rows scroll with the code, so a
        # removed line wider than every current one must widen the range
        # too, or its end could never be scrolled into view.
        if self.diff_active:
            for ref phantom_line in self.diff_phantom_text:
                var n = text_cells(phantom_line)
                if n > m: m = n
        return m

    def handle_mouse(mut self, event: Event, view: Rect) -> Bool:
        if event.kind != EVENT_MOUSE:
            return False
        # Bare hover (no button held, motion=True under xterm 1003): it
        # only drives the hover tooltips (minimap marks, spell /
        # diagnostic underlines) and the LSP-hover dwell candidate.
        # Don't touch typing state or selection — the user hasn't
        # actually clicked.
        if event.button == MOUSE_BUTTON_NONE:
            self._update_tooltip(event.pos, view)
            return True
        # Any actual mouse interaction breaks an active typing run —
        # clicking, dragging or scrolling means the user has shifted
        # attention and the next keystroke should anchor a new undo
        # step. Same idea for the smart-select stack: clicking elsewhere
        # is a fresh caret intent, so abandon the rewind history. And
        # for the Alt-tap flag — a click during an Alt-down session
        # disqualifies the upcoming Alt-release from being a tap (the
        # user was doing Alt+click, not tapping Alt).
        self._typing_active = False
        self._smart_select_stack = List[Caret]()
        self._alt_armed = False
        # A mouse interaction also abandons any pending selection⇄column
        # toggle — the stashed selection no longer reflects intent.
        self._block_edit_origin = Optional[Caret]()
        # Clicks / drags / wheel scrolls all invalidate any in-flight
        # hover popup: the absolute screen anchor would be stale after
        # a scroll, and a click means the user is acting, not dwelling.
        self.clear_hover_state()
        self.clear_save_notice()
        # A click on the minimap column is a "scroll-to-here" gesture,
        # not a text-area interaction — short-circuit before the gutter /
        # text-area branches below try to interpret it as a caret move.
        if event.button == MOUSE_BUTTON_LEFT \
                and event.pressed and not event.motion:
            if self._try_minimap_click(event.pos, view):
                self.clear_tooltip()
                return True
        # Wheel events scroll the view without moving the cursor. Holding
        # Shift turns the wheel into a *horizontal* scroll (matching the
        # convention every GUI uses) — the host also routes a trackpad's
        # horizontal swipe here as a Shift+wheel event. No-op while wrapping,
        # where ``max_scroll_x`` is 0 and the text reflows instead.
        if (event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN) \
                and event.mods & MOD_SHIFT != 0:
            if event.pressed:
                var max_x = self.max_scroll_x(view)
                var dir = -6 if event.button == MOUSE_WHEEL_UP else 6
                self.scroll_x += dir
                if self.scroll_x < 0: self.scroll_x = 0
                if self.scroll_x > max_x: self.scroll_x = max_x
            return True
        if event.button == MOUSE_WHEEL_UP:
            if event.pressed:
                # Notch scroll snaps off any smooth-scroll sub-row offset.
                self.scroll_sub = 0
                self.scroll_frac = 0.0
                self.scroll_y -= 3
                if self.scroll_y < 0: self.scroll_y = 0
            return True
        if event.button == MOUSE_WHEEL_DOWN:
            if event.pressed:
                self.scroll_sub = 0
                self.scroll_frac = 0.0
                var max_y = self.max_scroll_y(view)
                self.scroll_y += 3
                if self.scroll_y > max_y: self.scroll_y = max_y
            return True
        # Right-click anywhere in the gutter opens the gutter menu (blame,
        # copy location, bookmark, breakpoint) for the clicked row. We
        # resolve the row by replaying the same layout the paint path
        # uses; inline-diff phantom rows map to no line and are ignored.
        # In the text area, a right-click that lands on a diagnostic
        # squiggle opens a "Copy message" context menu, one on a word the
        # symbol-actions menu. Other right-clicks are ignored.
        if event.button == MOUSE_BUTTON_RIGHT:
            if event.pressed and not event.motion:
                var total_g = self._total_gutter()
                var right_g = self._right_gutter()
                var rel = event.pos.x - view.a.x
                if total_g > 0 and rel >= 0 and rel < total_g:
                    var content_h = view.height()
                    var content_w = view.width() - total_g - right_g
                    if content_w < 1:
                        content_w = 1
                    var layout = self._layout_lines(content_h, content_w)
                    var screen_row = event.pos.y - view.a.y
                    if screen_row >= 0 and screen_row < len(layout) \
                            and layout[screen_row].line_index >= 0:
                        self.pending_gutter_menu = \
                            Optional[GutterMenuRequest](
                                GutterMenuRequest(
                                    layout[screen_row].line_index,
                                    event.pos.x, event.pos.y,
                                ),
                            )
                else:
                    if not self._maybe_request_diagnostic_menu(
                        event.pos, view,
                    ):
                        self._maybe_request_context_menu(event.pos, view)
            return True
        if event.button != MOUSE_BUTTON_LEFT:
            return False
        if not event.pressed:
            # Left-button release ends any in-flight multi-click drag
            # (``_clicks`` remembers it, so the next press can still
            # promote to a double- or triple-click).
            if not event.motion:
                self._double_click_active = False
                self._triple_click_active = False
                self._box_drag_active = False
            return False
        # The gutter (debugger + line numbers + change bar + blame)
        # occupies the leftmost columns. A click there is a breakpoint
        # toggle on the corresponding buffer row — same effect as F9 on
        # that line. We stash the row and let Desktop forward to the
        # active DapManager (the editor itself owns no DAP state).
        var total_gutter = self._total_gutter()
        var rel_x = event.pos.x - view.a.x
        var in_gutter = total_gutter > 0 and rel_x >= 0 and rel_x < total_gutter
        var cell_x = rel_x - total_gutter
        if cell_x < 0: cell_x = 0
        # Map the click's screen row through the same layout used by
        # paint, so soft-wrapped buffer rows resolve to their wrapped
        # segment instead of advancing buffer rows 1:1.
        var content_h = view.height()
        var content_w = self._content_width(view)
        var layout = self._layout_lines(content_h, content_w)
        var screen_row = event.pos.y - view.a.y
        if screen_row < 0:
            screen_row = 0
        var row: Int
        var seg_start: Int
        var seg_end: Int
        var seg_indent: Int
        var on_real_row = False
        if len(layout) == 0:
            row = 0
            seg_start = 0
            seg_end = 0
            seg_indent = 0
        elif screen_row >= len(layout):
            var last = layout[len(layout) - 1]
            row = last.line_index
            seg_start = last.byte_start
            seg_end = last.byte_end
            seg_indent = last.indent_cells
        else:
            row = layout[screen_row].line_index
            seg_start = layout[screen_row].byte_start
            seg_end = layout[screen_row].byte_end
            seg_indent = layout[screen_row].indent_cells
            on_real_row = True
        if row < 0:
            # Clicked an inline-diff phantom (removed) row — it maps to no
            # buffer line, so snap to the nearest real row below (then above)
            # and don't treat it as a gutter-actionable row.
            var snapped = -1
            var start_screen_row = screen_row
            if start_screen_row >= len(layout):
                start_screen_row = len(layout) - 1
            for screen_index in range(start_screen_row, len(layout)):
                if layout[screen_index].line_index >= 0:
                    snapped = layout[screen_index].line_index
                    break
            if snapped < 0:
                var screen_index = start_screen_row - 1
                while screen_index >= 0:
                    if layout[screen_index].line_index >= 0:
                        snapped = layout[screen_index].line_index
                        break
                    screen_index -= 1
            if snapped < 0:
                snapped = 0
            row = snapped
            seg_start = 0
            seg_end = self.buffer.line_length(row)
            seg_indent = 0
            on_real_row = False
        if in_gutter:
            # Drag-motion that started in the gutter is ignored — no
            # selection extend, no toggle. Initial-press only, on a row
            # that actually maps to buffer content.
            if not event.motion and on_real_row:
                # Hit-test: is the click on the git-changes column
                # specifically, over a row that has a change marker?
                # That's an "open the revert popup" gesture; everything
                # else in the gutter remains a breakpoint toggle.
                var g = self._gutters()
                var on_git_column = g.git > 0 and rel_x >= g.git_x() \
                    and rel_x < g.git_x() + g.git
                var has_change = (
                    row >= 0 and row < len(self.git_change_lines)
                    and self.git_change_lines[row] != GIT_CHANGE_NONE
                )
                var has_deletion = (
                    row >= 0 and row < len(self.git_deleted_below)
                    and self.git_deleted_below[row]
                )
                # Test run-icon column (right end of the gutter): a click on
                # a detected-test row stashes a run request for the host's
                # Run/Debug popup. Clicks on the column over a non-test row
                # fall through to the breakpoint toggle like the rest.
                var on_test = g.test > 0 and rel_x >= g.test_x() \
                    and rel_x < g.test_x() + g.test
                var test_index = -1
                if on_test:
                    for test_row_index in range(len(self.test_rows)):
                        if self.test_rows[test_row_index] == row:
                            test_index = test_row_index
                            break
                # Blame columns ("<sha> <author>", between the line numbers /
                # debugger column and the change bar): a click opens the read-only
                # commit-detail popup. Rows with no attribution (past the
                # end of the blame data, e.g. lines added since it loaded)
                # fall through to the breakpoint toggle.
                var on_blame = (
                    g.blame > 0 and rel_x >= g.blame_x()
                    and rel_x < g.blame_x() + g.blame
                    and row >= 0 and row < len(self.blame_lines)
                    and len(self.blame_lines[row].short_sha.as_bytes()) > 0
                )
                if test_index >= 0:
                    self.pending_test_run = Optional[TestRunRequest](
                        TestRunRequest(
                            row, self.test_nodes[test_index],
                            event.pos.x, event.pos.y,
                        )
                    )
                elif on_git_column and has_change:
                    # Move the caret into the clicked chunk so a follow-up
                    # Ctrl+Shift+Up/Down keeps navigating from here, then
                    # stamp the full inline-diff payload (old code + screen
                    # geometry). Falls back to a bare request if there's no
                    # HEAD baseline, so the popup still opens.
                    self.move_to(row, 0, False)
                    var req_opt = self._build_revert_request(
                        view, row, event.pos.x, event.pos.y,
                    )
                    if req_opt:
                        self.pending_git_revert = req_opt^
                    else:
                        self.pending_git_revert = Optional[GitRevertRequest](
                            GitRevertRequest(
                                row, event.pos.x, event.pos.y,
                                event.pos.x, -1, 1, List[String](),
                                False,
                            )
                        )
                elif on_git_column and has_deletion:
                    # Click on a ``_`` deletion marker: open the revert popup
                    # previewing the removed lines, with a restore action.
                    self.move_to(row, 0, False)
                    var del_opt = self._build_deletion_revert_request(
                        view, row, event.pos.x, event.pos.y,
                    )
                    if del_opt:
                        self.pending_git_revert = del_opt^
                elif on_blame:
                    self.pending_blame_info = Optional[BlameInfoRequest](
                        BlameInfoRequest(
                            row, self.blame_lines[row],
                            event.pos.x, event.pos.y,
                        )
                    )
                else:
                    self.pending_breakpoint_toggle = Optional[Int](row)
            return True
        # Continuation segments paint their text shifted right by the
        # hanging indent; subtract that here so a click on the indent
        # area lands at the segment start.
        cell_x -= seg_indent
        if cell_x < 0:
            cell_x = 0
        # Translate cell offset within the visible segment to a byte
        # offset, so a click on a multi-byte glyph lands at the start of
        # that codepoint instead of in the middle of its UTF-8 sequence.
        var line = self.buffer.line(row)
        var line_n = len(line.as_bytes())
        var col = min(
            byte_of_cell_in(line, seg_start, min(seg_end, line_n), cell_x),
            line_n,
        )
        # Cmd+click: capture a go-to-definition request without moving
        # the cursor. The host polls ``consume_definition_request`` and
        # forwards to whichever LSP client is wired up. (No effect
        # during drag-extend — that's still a selection gesture.) The
        # native wrapper now sends a distinct meta bit for super so
        # this no longer collides with Alt/Option+click.
        if (event.mods & MOD_META) != 0 and not event.motion:
            var word = word_at(self.buffer.line(row), col)
            if len(word.as_bytes()) > 0:
                self.pending_definition = Optional[DefinitionRequest](
                    DefinitionRequest(row, col, word),
                )
            return True
        # Alt/Option+click: stamp an extra caret at the click point
        # without disturbing the primary or any existing extras.
        # Drag-motion carries no MOD_ALT bit (the mods are sampled on
        # press), so this fires only on the initial press. Skip the
        # multi-click cycle bookkeeping — Alt+click is a separate
        # gesture and shouldn't promote into double-click word
        # selection.
        if (event.mods & MOD_ALT) != 0 and not event.motion:
            # Arm a box-selection drag: remember the press point so each
            # subsequent motion event (which won't carry MOD_ALT) can
            # rebuild the vertical caret run. We also stamp a caret here
            # so a bare Alt+click with no drag keeps the long-standing
            # "add a caret" behavior — the box rebuild on the first
            # motion replaces it.
            self._box_drag_active = True
            self._box_anchor_row = row
            self._box_anchor_cell = utf8_cell_of_byte(line, col)
            self._add_caret(Caret(row, col, self._box_anchor_cell,
                                   row, col))
            return True
        # Shift+click: extend the selection from the existing anchor (the
        # last cursor position) to the clicked point — identical to holding
        # Shift and moving the cursor there. Keeps the primary anchor frozen
        # (move_to extend=True) and skips the multi-click cycle so it stays a
        # pure range-select gesture rather than promoting into word/line
        # selection.
        if (event.mods & MOD_SHIFT) != 0 and not event.motion:
            self.clear_extra_carets()
            self._double_click_active = False
            self._triple_click_active = False
            self.move_to(row, col, True)
            self._scroll_to_cursor(view)
            return True
        if event.motion:
            # Alt+drag box selection: rebuild a vertical run of carets
            # from the press row to the row under the pointer. Takes
            # priority over the multi-click snap modes — an Alt-press
            # never starts those.
            if self._box_drag_active:
                self._update_box_drag(row, cell_x)
                self._scroll_to_cursor(view)
                return True
            # Drag-motion: extend the selection. While a multi-click
            # gesture is in progress, snap the moving end to whole-word
            # (double-click) or whole-line (triple-click) boundaries
            # anchored on the originally clicked region.
            if self._triple_click_active:
                self._extend_line_drag(row)
            elif self._double_click_active:
                self._extend_word_drag(row, col)
            else:
                self.move_to(row, col, True)
            self._scroll_to_cursor(view)
            return True
        # Initial plain press. Drop any extra carets that an earlier
        # Alt+click / Ctrl+Alt+Up/Down had stamped — the user has
        # picked a single position and that becomes the new primary.
        self.clear_extra_carets()
        # Consecutive presses at the same cell within the double-click
        # window cycle through single → double → triple before
        # resetting; the count drives word vs. line selection.
        var clicks = self._clicks.press(row, col, monotonic_ms())
        if clicks == 2:
            var word_range = word_range_at(line, col)
            self._double_click_active = True
            self._triple_click_active = False
            self._double_click_anchor_row = row
            self._double_click_anchor_start = word_range[0]
            self._double_click_anchor_end = word_range[1]
            self.move_to(row, word_range[0], False)
            self.move_to(row, word_range[1], True)
        elif clicks == 3:
            self._triple_click_active = True
            self._double_click_active = False
            self._triple_click_anchor_row = row
            var line_range = self._line_select_range(row)
            self.move_to(line_range[0], line_range[1], False)
            self.move_to(line_range[2], line_range[3], True)
        else:
            self._double_click_active = False
            self._triple_click_active = False
            self.move_to(row, col, False)
        self._scroll_to_cursor(view)
        return True

    def _extend_word_drag(mut self, row: Int, col: Int):
        """Word-snapped selection extend used while the user is
        double-click-dragging. The originally double-clicked word stays
        anchored; the moving end snaps to the start or end of whichever
        word the pointer is currently over."""
        var word_range = word_range_at(self.buffer.line(row), col)
        var span = word_drag_span(
            self._double_click_anchor_row, self._double_click_anchor_start, self._double_click_anchor_end,
            row, word_range[0], word_range[1],
        )
        self.move_to(span[0], span[1], False)
        self.move_to(span[2], span[3], True)

    def _line_select_range(self, row: Int) -> Tuple[Int, Int, Int, Int]:
        """Return ``(start_row, start_col, end_row, end_col)`` for
        selecting the entire line at ``row``. Includes the trailing
        newline by extending to col 0 of the next line; on the last line
        we extend to end-of-line instead since there's no newline to
        grab."""
        var line_count = self.buffer.line_count()
        if row + 1 < line_count:
            return (row, 0, row + 1, 0)
        return (row, 0, row, self.buffer.line_length(row))

    def _extend_line_drag(mut self, row: Int):
        """Line-snapped selection extend used while the user is
        triple-click-dragging. The originally triple-clicked row stays
        anchored; the selection grows to cover whole lines from the
        anchor row to the row under the pointer."""
        var ar = self._triple_click_anchor_row
        var lc = self.buffer.line_count()
        if row >= ar:
            self.move_to(ar, 0, False)
            if row + 1 < lc:
                self.move_to(row + 1, 0, True)
            else:
                self.move_to(row, self.buffer.line_length(row), True)
        else:
            if ar + 1 < lc:
                self.move_to(ar + 1, 0, False)
            else:
                self.move_to(ar, self.buffer.line_length(ar), False)
            self.move_to(row, 0, True)

    def _update_box_drag(mut self, row: Int, target_cell: Int):
        """Rebuild the Alt+drag box selection. Stamps one caret on every
        row from ``_box_anchor_row`` (the press row) to ``row`` (the row
        under the pointer), inclusive. Each caret's anchor sits at cell
        column ``_box_anchor_cell`` and its cursor at ``target_cell``,
        both translated to byte offsets clamped to that row's length —
        so the run stays vertical and a short line simply stops at its
        end ("as far as possible given line lengths"). When the two cell
        columns coincide the carets are zero-width: a plain vertical
        stack of cursors. ``_install_carets`` drops the topmost caret
        into the primary slot, which is what the surrounding scroll /
        paint code expects."""
        var r0 = self._box_anchor_row
        var step = 1
        if row < r0:
            step = -1
        var carets = List[Caret]()
        var r = r0
        while True:
            var line = self.buffer.line(r)
            var anchor_byte = utf8_byte_of_cell(line, self._box_anchor_cell)
            var current_byte = utf8_byte_of_cell(line, target_cell)
            carets.append(
                Caret(
                    r, current_byte, utf8_cell_of_byte(line, current_byte),
                    r, anchor_byte,
                )
            )
            if r == row:
                break
            r += step
        self._install_carets(carets^)

    # --- buffer-level helpers ---------------------------------------------

    def _delete_range(mut self, start_row: Int, start_col: Int, end_row: Int, end_col: Int):
        """Excise the byte range ``(start_row, start_col)``–``(end_row, end_col)`` from the buffer
        without touching any caret. ``_delete_selection`` is the
        caret-moving wrapper; the multi-caret paste path needs the raw
        splice because it drives every caret's range itself and can't have
        the primary yanked along the way."""
        _ = self.buffer.replace_range(start_row, start_col, end_row, end_col, String(""))

    def _delete_selection(mut self):
        var selection = self.selection()
        self._delete_range(selection[0], selection[1], selection[2], selection[3])
        self.move_to(selection[0], selection[1], False)

    # --- cursor movement primitives ---------------------------------------

    def _move_left(mut self, extend: Bool):
        if self.selections[0].col > 0:
            var line = self.buffer.line(self.selections[0].row)
            var next_col = previous_codepoint_start(line, self.selections[0].col)
            self.move_to(self.selections[0].row, next_col, extend)
        elif self.selections[0].row > 0:
            var previous = self.buffer.line_length(self.selections[0].row - 1)
            self.move_to(self.selections[0].row - 1, previous, extend)

    def _move_right(mut self, extend: Bool):
        var n = self.buffer.line_length(self.selections[0].row)
        if self.selections[0].col < n:
            var line = self.buffer.line(self.selections[0].row)
            var next_col = utf8_step_forward(line, self.selections[0].col)
            self.move_to(self.selections[0].row, next_col, extend)
        elif self.selections[0].row + 1 < self.buffer.line_count():
            self.move_to(self.selections[0].row + 1, 0, extend)

    def _content_width(self, view: Rect) -> Int:
        """Text columns available to the editor body — view width minus
        the left gutters and the right (minimap/scrollbar) gutter. The
        same value ``_layout_lines`` wraps to; clamped to >= 1 so a
        collapsed view still wraps deterministically. Threaded into the
        vertical-movement path so visual up/down wraps lines the same way
        ``paint`` does."""
        var w = view.width() - self._total_gutter() - self._right_gutter()
        if w < 1:
            w = 1
        return w

    def _wrap_one_logical_line(
        self, row: Int, content_w: Int,
    ) -> List[VisualLine]:
        """Visual segments of a single logical line, independent of
        ``scroll_y`` and the painted height (the line can wrap to more
        rows than fit on screen). Mirrors ``_layout_lines``'s mode
        dispatch but for one line so visual up/down can step segment by
        segment. ``WRAP_NONE`` callers don't use this — they keep the
        logical-line path — but it still returns one full-line segment
        for completeness."""
        var w = content_w
        if w < 1:
            w = 1
        if self.wrap_mode == WRAP_NONE:
            var segs = List[VisualLine]()
            segs.append(VisualLine(row, 0, self.buffer.line_length(row), 0, 0, 0))
            return segs^
        return self._wrap(self.buffer.lines, w, row, end_line=row + 1)

    def _seg_index_for_col(
        self, segs: List[VisualLine], col: Int,
    ) -> Int:
        """Index of the segment hosting byte ``col`` (segments all belong
        to one logical line). Matches ``_screen_row_for``'s tie-break: a
        caret parked exactly on a wrap boundary belongs to the *next*
        segment (start of the next visual row)."""
        var length = len(segs)
        if length == 0:
            return 0
        for segment_index in range(length):
            if col < segs[segment_index].byte_start:
                continue
            if col < segs[segment_index].byte_end:
                return segment_index
            if segment_index + 1 >= length:
                return segment_index
            # col >= byte_end and not last: belongs to a later segment.
        return length - 1

    def _visual_vmove(mut self, down: Bool, extend: Bool, content_w: Int):
        """Move the primary caret one *visual* row (soft-wrap aware).

        When a logical line wraps across several screen rows, down/up step
        between those segments instead of jumping the whole logical line,
        so navigation behaves the same whether code is hard-wrapped into
        multiple lines or soft-wrapped into multiple visual rows.

        The desired screen column (hanging indent included) is carried in
        ``desired_col`` for the duration of a vertical streak
        (``_vertical_move_streak``); a fresh streak re-derives it from the caret's
        actual position. Landing on a shorter row clamps to that row's end
        but keeps the wanted column, so passing through a short row and
        continuing restores the original column."""
        var row = self.selections[0].row
        var col = self.selections[0].col
        var line = self.buffer.line(row)
        var segs = self._wrap_one_logical_line(row, content_w)
        if len(segs) == 0:
            return
        var ci = self._seg_index_for_col(segs, col)
        # Wanted screen column: reuse the streak's carried column, else
        # derive it from where the caret actually sits right now.
        var visual_col: Int
        if self._vertical_move_streak:
            visual_col = self.selections[0].desired_col
        else:
            visual_col = segs[ci].indent_cells + seg_cell_offset(
                line, segs[ci].byte_start, segs[ci].byte_end, col,
            )
        # Resolve the target visual row: the adjacent segment of this line
        # when there is one, otherwise the first/last segment of the
        # neighboring logical line.
        var trow = row
        var target_segments = segs^
        var target_segment_index: Int
        if down:
            if ci + 1 < len(target_segments):
                target_segment_index = ci + 1
            elif row + 1 < self.buffer.line_count():
                trow = row + 1
                target_segments = self._wrap_one_logical_line(trow, content_w)
                target_segment_index = 0
            else:
                # Last visual row of the last line — nowhere to go; keep
                # the carried column so a later up/down still tracks it.
                self.selections[0].desired_col = visual_col
                self._vertical_move_streak = True
                return
        else:
            if ci > 0:
                target_segment_index = ci - 1
            elif row > 0:
                trow = row - 1
                target_segments = self._wrap_one_logical_line(trow, content_w)
                target_segment_index = len(target_segments) - 1
            else:
                self.selections[0].desired_col = visual_col
                self._vertical_move_streak = True
                return
        var target_line = line if trow == row else self.buffer.line(trow)
        var target_segment = target_segments[target_segment_index]
        var want = visual_col - target_segment.indent_cells
        if want < 0:
            want = 0
        var target_byte = byte_of_cell_in(
            target_line, target_segment.byte_start, target_segment.byte_end, want,
        )
        # On a non-final segment, ``byte_end`` is the wrap boundary, which
        # renders at the *start* of the next visual row. Stepping back one
        # codepoint keeps an over-long column parked on this row instead
        # of silently dropping down a line.
        var is_last_seg = (target_segment_index + 1 >= len(target_segments))
        if target_byte >= target_segment.byte_end and not is_last_seg \
                and target_segment.byte_end > target_segment.byte_start:
            target_byte = previous_codepoint_start(target_line, target_segment.byte_end)
        self.move_to(trow, target_byte, extend, set_desired_col=False)
        self.selections[0].desired_col = visual_col
        self._vertical_move_streak = True

    def _move_up(mut self, extend: Bool, content_w: Int):
        self._move_vertical(False, extend, content_w)

    def _move_down(mut self, extend: Bool, content_w: Int):
        self._move_vertical(True, extend, content_w)

    def _move_vertical(mut self, down: Bool, extend: Bool, content_w: Int):
        """One row up or down at the remembered column — one visual row
        when soft-wrapping. Steps over a collapsed fold."""
        if self.wrap_mode != WRAP_NONE:
            self._visual_vmove(down, extend, content_w)
            return
        self._vertical_move_streak = False
        var target_row = self.selections[0].row + (1 if down else -1)
        if target_row < 0 or target_row >= self.buffer.line_count():
            return
        target_row = self._next_visible_row(target_row, down)
        var next_col = utf8_byte_of_cell(
            self.buffer.line(target_row), self.selections[0].desired_col,
        )
        self.move_to(target_row, next_col, extend, False)

    def _move_word_right(mut self, extend: Bool):
        var p = self._next_word_pos(self.selections[0].row, self.selections[0].col)
        self.move_to(p[0], p[1], extend)

    def _move_word_left(mut self, extend: Bool):
        var p = self._previous_word_pos(self.selections[0].row, self.selections[0].col)
        self.move_to(p[0], p[1], extend)

    def _next_word_pos(self, row: Int, col: Int) -> Tuple[Int, Int]:
        """The end of the next token on this line (``next_token_end``);
        at end of line, the start of the next line. One press = one
        meaningful jump."""
        var n = self.buffer.line_length(row)
        if col >= n:
            if row + 1 < self.buffer.line_count():
                return (row + 1, 0)
            return (row, n)
        return (row, next_token_end(self.buffer.lines[row], col))

    def _previous_word_pos(self, row: Int, col: Int) -> Tuple[Int, Int]:
        """The start of the previous token on this line
        (``previous_token_start``); at column 0, the end of the line above."""
        if col == 0:
            if row > 0:
                return (row - 1, self.buffer.line_length(row - 1))
            return (0, 0)
        return (row, previous_token_start(self.buffer.line(row), col))

    def _scroll_to_cursor(mut self, view: Rect):
        """The plain edge scroll: just bring the cursor into view —
        ``reveal_cursor`` with no context rows."""
        self.reveal_cursor(view, margin_below=0, margin_above=0)

    def _fit_cursor_in_row(mut self, height: Int, w: Int):
        """Finish a vertical scroll: keep the cursor on screen along the
        other axis. Wrapping has no horizontal scroll (text reflows), so
        instead make sure the cursor's *visual* row fits — if the row's
        wraps push it past the bottom, anchor ``scroll_y`` to the cursor
        row. Otherwise scroll horizontally, in cell columns converted back
        to a byte offset so ``scroll_x`` always lands on a codepoint
        boundary (``paint``'s slicing would corrupt UTF-8 otherwise)."""
        if self._is_wrapping():
            self.scroll_x = 0
            var layout = self._layout_lines(height, w)
            if self._cursor_screen_row(layout) < 0:
                self.scroll_y = self.selections[0].row
            return
        var line = self.buffer.line(self.selections[0].row)
        var current_cell = utf8_cell_of_byte(line, self.selections[0].col)
        var scroll_cell = utf8_cell_of_byte(line, self.scroll_x)
        if current_cell < scroll_cell:
            scroll_cell = current_cell
        elif current_cell >= scroll_cell + w:
            scroll_cell = current_cell - w + 1
        self.scroll_x = utf8_byte_of_cell(line, scroll_cell)

    def _line_visual_rows(self, index: Int, content_w: Int) -> Int:
        """Number of *visual* rows buffer line ``index`` occupies under the
        active wrap mode at content width ``content_w`` — i.e. how many
        screen rows it paints to. 1 when not wrapping or the line fits.
        Uses the same wrap routine ``_layout_lines`` paints with so the
        count matches what's on screen."""
        var w = content_w
        if w < 1:
            w = 1
        if not self._is_wrapping():
            return 1
        var length = len(self._wrap(self.buffer.lines, w, index, end_line=index + 1))
        return 1 if length < 1 else length

    def _wrap(
        self, lines: List[String], w: Int, start_line: Int = 0,
        max_rows: Int = -1, end_line: Int = -1,
    ) -> List[VisualLine]:
        """Wrap ``lines`` at width ``w`` with the active (non-``WRAP_NONE``)
        mode: smart wrap for languages that support it, soft word-aware
        wrap with hanging indent otherwise. The single dispatch that
        painting, cursor movement and scroll-range measurement share, so
        they can't disagree about where a line breaks."""
        var tab = self.editorconfig.effective_indent_size()
        if self.wrap_mode == WRAP_SMART and self._smart_wrap_supported():
            return smart_wrap_lines(
                lines, w, tab,
                line_comment=line_comment_for_extension(
                    extension_of(self.file_path)
                ),
                start_line=start_line, max_rows=max_rows,
                comma_threshold=self.smart_wrap_comma_threshold,
                html_attr=self._smart_html_mode(),
                end_line=end_line,
            )
        return wrap_lines(
            lines, w, indent_size=tab, word_aware=True,
            start_line=start_line, max_rows=max_rows, end_line=end_line,
        )

    def max_scroll_y(self, view: Rect) -> Int:
        """Largest valid ``scroll_y`` for ``view``.

        Not wrapping (``WRAP_NONE``): simply ``line_count - view.height()`` — one buffer row
        per visual row, so the last view-height rows of the buffer sit at
        the bottom.

        Wrapping (soft or smart): walk lines from the END of the buffer backwards summing
        their visual-row counts. The smallest buffer row whose suffix
        ``[row..end]`` still fits in ``view.height()`` visual rows is the
        max ``scroll_y``. Without this, the buffer-line cap
        (``line_count - view.height()``) underestimates the scrollable
        range whenever lines wrap — the wheel and scrollbar drag get
        stuck before the bottom of the wrapped content scrolls into view.
        """
        var n_lines = self.buffer.line_count()
        if n_lines <= 0:
            return 0
        var content_h = view.height()
        if content_h < 1:
            return 0
        if not self._is_wrapping():
            var m = n_lines - content_h
            return 0 if m < 0 else m
        var content_w = self._content_width(view)
        if self._max_scroll_y_cache >= 0 \
                and self._max_scroll_y_key == self._wrap_key(content_h, content_w):
            return self._max_scroll_y_cache
        # Measure each line with the SAME wrap routine ``_layout_lines``
        # paints with, or the scrollbar/wheel range desyncs from what's on
        # screen.
        var rows = 0
        var first_row = n_lines - 1
        while first_row >= 0:
            var line_rows = self._line_visual_rows(first_row, content_w)
            if rows + line_rows > content_h:
                break
            rows += line_rows
            first_row -= 1
        var ms = first_row + 1
        if ms < 0:
            ms = 0
        if ms > n_lines - 1:
            ms = n_lines - 1
        return ms

    def _wrap_key(self, content_h: Int, content_w: Int) -> _WrapKey:
        """What a wrapped measurement of the buffer depends on, for
        ``max_scroll_y``'s cache."""
        return _WrapKey(
            self.change_count, content_h, content_w, self.wrap_mode,
            self.editorconfig.effective_indent_size(),
        )

    def _ensure_vis_metrics(mut self, content_w: Int):
        """Rebuild the per-line visual-row count table + prefix sums when the
        width / wrap mode changed or an edit dirtied them. The native
        smooth-scroll machinery uses them to map a global visual-row
        coordinate to a (buffer line, sub-row) anchor without re-wrapping the
        whole document on every scroll event. No-op when not wrapping —
        visual row == buffer line there, so no table is needed."""
        if not self._is_wrapping():
            return
        var w = content_w if content_w > 0 else 1
        if (not self._visual_dirty) and w == self._visual_width \
                and self.wrap_mode == self._visual_mode \
                and len(self._visual_prefix) == self.buffer.line_count() + 1:
            return
        var line_count = self.buffer.line_count()
        self._visual_prefix = List[Int32](capacity=line_count + 1)
        self._visual_prefix.append(0)
        var total = 0
        for row in range(line_count):
            total += self._line_visual_rows(row, w)
            self._visual_prefix.append(Int32(total))
        self._visual_width = w
        self._visual_mode = self.wrap_mode
        self._visual_dirty = False

    def smooth_begin(mut self, view: Rect) -> Tuple[Float64, Float64]:
        """For the native smooth-scroll host: the current vertical position
        and the maximum, both as continuous *visual-row* coordinates from the
        document top. The host seeds its gesture from these and clamps its
        rubber-band against ``max``. Cheap for non-wrapping editors; O(lines)
        once for wrapping editors (then the table is cached until an edit /
        resize)."""
        var content_h = view.height()
        if content_h < 1:
            content_h = 1
        if not self._is_wrapping():
            var line_count = self.buffer.line_count()
            var max_scroll = Float64(line_count - content_h)
            if max_scroll < 0.0:
                max_scroll = 0.0
            return (Float64(self.scroll_y) + self.scroll_frac, max_scroll)
        self._ensure_vis_metrics(self._content_width(view))
        var total = Int(self._visual_prefix[len(self._visual_prefix) - 1])
        var max_scroll = Float64(total - content_h)
        if max_scroll < 0.0:
            max_scroll = 0.0
        var scroll_y = self.scroll_y
        if scroll_y < 0:
            scroll_y = 0
        if scroll_y > len(self._visual_prefix) - 2:
            scroll_y = len(self._visual_prefix) - 2
        if scroll_y < 0:
            scroll_y = 0
        var current = Float64(Int(self._visual_prefix[scroll_y]) + self.scroll_sub) \
            + self.scroll_frac
        return (current, max_scroll)

    def smooth_set(mut self, view: Rect, vis: Float64):
        """Set the smooth-scroll anchor from a global visual-row coordinate
        ``vis`` (the host's continuous position). The integer part is clamped
        to ``[0, max]`` and mapped to a (buffer line, sub-row) anchor; the
        leftover fraction — which can sit slightly outside ``[0, 1)`` during
        a rubber-band overshoot — is stored verbatim in ``scroll_frac``."""
        var content_h = view.height()
        if content_h < 1:
            content_h = 1
        if not self._is_wrapping():
            var max_scroll = self.buffer.line_count() - content_h
            if max_scroll < 0:
                max_scroll = 0
            var base = Int(vis)
            if base < 0:
                base = 0
            if base > max_scroll:
                base = max_scroll
            self.scroll_y = base
            self.scroll_sub = 0
            self.scroll_frac = vis - Float64(base)
            return
        self._ensure_vis_metrics(self._content_width(view))
        var total = Int(self._visual_prefix[len(self._visual_prefix) - 1])
        var max_scroll = total - content_h
        if max_scroll < 0:
            max_scroll = 0
        var base = Int(vis)
        if base < 0:
            base = 0
        if base > max_scroll:
            base = max_scroll
        # Largest buffer line L with prefix[L] <= base (binary search).
        var lo = 0
        var hi = len(self._visual_prefix) - 2
        if hi < 0:
            self.scroll_y = 0
            self.scroll_sub = 0
            self.scroll_frac = vis - Float64(base)
            return
        while lo < hi:
            var mid = (lo + hi + 1) // 2
            if Int(self._visual_prefix[mid]) <= base:
                lo = mid
            else:
                hi = mid - 1
        self.scroll_y = lo
        self.scroll_sub = base - Int(self._visual_prefix[lo])
        self.scroll_frac = vis - Float64(base)

    def minimap_to(mut self, view: Rect, frac: Float64):
        """Scroll proportionally from a minimap / scrollbar drag: ``frac`` is
        the pointer's position down the minimap in [0, 1] (0 = top of the
        document, 1 = the bottom of the scrollable range). The host computes
        ``frac`` from the *raw* pointer Y, not the cell row, so dragging on a
        large file scrolls finely instead of jumping a whole minimap cell.
        Pure scroll — it does not move the cursor. Reuses the smooth-scroll
        anchor so the drag rests at a sub-row offset like a wheel scroll."""
        var f = frac
        if f < 0.0:
            f = 0.0
        if f > 1.0:
            f = 1.0
        var m = self.smooth_begin(view)
        self.smooth_set(view, f * m[1])

    def max_scroll_x(self, view: Rect) -> Int:
        """Largest valid ``scroll_x`` for ``view`` — the horizontal twin of
        ``max_scroll_y``. Always 0 on any wrap mode (text reflows instead of
        scrolling). The range is measured against the *text content width*
        (interior minus the left gutters and the right minimap gutter), so it
        matches ``clamp_scroll`` and ``paint`` — without subtracting the
        gutters the bar stops short and the last columns of the longest line
        can never scroll into view."""
        if self._is_wrapping():
            return 0
        var m = self.longest_line_width() - self._content_width(view)
        return 0 if m < 0 else m

    def clamp_scroll(mut self, view: Rect):
        """Pull ``scroll_x`` / ``scroll_y`` back inside their valid ranges.

        Called every frame from ``WindowManager.fit_into``. The interesting
        case is a grow-resize: the user scrolled right while the window
        was narrow, then widened the window so the horizontal scroll bar
        disappears entirely — without this clamp, ``scroll_x`` would
        stay positive and hide leading characters that the user can no
        longer scroll back to. Vertical axis is clamped symmetrically.
        """
        if self._longest_w < 0 and not self._is_wrapping():
            self._longest_w = self.longest_line_width()
        if self._is_wrapping():
            self.scroll_x = 0
        elif self.scroll_x != 0:
            # Only when horizontally scrolled. At ``scroll_x == 0`` every
            # step below is provably a no-op — ``max_x`` can't go negative
            # so the clamps don't fire, and the codepoint re-snap maps
            # byte 0 to cell 0 and back — but ``longest_line_width``
            # walks the whole buffer measuring display columns per line to
            # get there. ``fit_into`` calls this for every editor every
            # frame, so on a 14k-line file that no-op cost 3.2 ms of every
            # frame (a third of the whole frame, measured by
            # ``bench/git_frame_bench.mojo``), and horizontal scroll is
            # zero almost always.
            var content_w = self._content_width(view)
            var max_x = self.longest_line_width() - content_w
            if max_x < 0: max_x = 0
            if self.scroll_x > max_x:
                self.scroll_x = max_x
            if self.scroll_x < 0:
                self.scroll_x = 0
            # Re-snap to a codepoint boundary on the cursor row so a
            # multi-byte glyph isn't sliced by paint's substring. Only
            # within the row: past its end there's no glyph to split, and
            # ``utf8_byte_of_cell`` clamps to the row's length — which
            # yanked the view back whenever the caret sat on a line shorter
            # than the scroll offset.
            var line = self.buffer.line(self.selections[0].row)
            if self.scroll_x < len(line.as_bytes()):
                var cell = utf8_cell_of_byte(line, self.scroll_x)
                self.scroll_x = utf8_byte_of_cell(line, cell)
        var max_y = self.max_scroll_y(view)
        if self._is_wrapping():
            self._max_scroll_y_cache = max_y
            self._max_scroll_y_key = self._wrap_key(
                view.height(), self._content_width(view),
            )
        var previous_scroll_y = self.scroll_y
        if self.scroll_y > max_y:
            self.scroll_y = max_y
        if self.scroll_y < 0:
            self.scroll_y = 0
        # A resize that pulled scroll_y back in range also invalidates any
        # smooth-scroll sub-row offset anchored to the old position.
        if self.scroll_y != previous_scroll_y:
            self.scroll_sub = 0
            self.scroll_frac = 0.0

    def reveal_cursor(
        mut self, view: Rect,
        margin_below: Int = 5, margin_above: Int = 0,
        golden: Bool = False,
    ):
        """Scroll so the cursor is visible with up to ``margin_above``
        rows of context above it and ``margin_below`` below (each
        clamped to the file boundaries).

        Used after non-incremental jumps (e.g. goto-definition,
        find-next / find-prev): plain ``_scroll_to_cursor`` brings the
        cursor *just* into view, which leaves it stuck at the edge
        with no surrounding code visible — fine for typing, jarring
        for landings.

        With ``golden=True`` the cursor line is parked at the golden-
        ratio point of the viewport instead of merely brought into view:
        ~38.2% of the rows above it, the larger ~61.8% below (you read
        downward into a landing, so the extra context belongs below).
        Used for *deliberate* jumps to a line — link clicks, the
        command-line ``turbokod://`` open, go-to-line, goto-definition —
        where re-anchoring the whole view is wanted, not the minimal edge
        scroll. Clamped at the file boundaries so a target near EOF doesn't
        leave blank rows. Honored under soft/smart wrap too: the walk-back
        counts wrapped *visual* rows so the cursor's visual row lands at the
        golden point even when lines above it wrap to several rows.
        """
        var height = view.height()
        var w = self._content_width(view)
        # Any cursor-driven scroll snaps off the smooth-scroll sub-row +
        # fraction: a goto / search / edit / arrow-key that moves the
        # viewport lands on a whole visual row, not a stale offset. The
        # cursor math below assumes the viewport top is ``scroll_y``'s
        # first segment (sub == 0), so this keeps it valid.
        self.scroll_sub = 0
        self.scroll_frac = 0.0
        var max_row = self.buffer.line_count() - 1
        if golden and self._is_wrapping():
            # ``scroll_y`` is a buffer row, but vertical position is in
            # visual rows. Walk back from the cursor row accumulating each
            # line's wrapped row count until ~38.2% of the viewport sits
            # above the cursor's visual row, then anchor the top there.
            var above = _golden_rows_above(height)
            var acc = 0
            var top = self.selections[0].row
            while top > 0:
                var previous_rows = self._line_visual_rows(top - 1, w)
                if acc + previous_rows > above:
                    break
                acc += previous_rows
                top -= 1
            self.scroll_y = top
            var ms = self.max_scroll_y(view)
            if self.scroll_y > ms:
                self.scroll_y = ms
            if self.scroll_y < 0:
                self.scroll_y = 0
            self.scroll_x = 0
            return
        if golden:
            var above = _golden_rows_above(height)
            self.scroll_y = self.selections[0].row - above
            var max_scroll = max_row - height + 1
            if max_scroll < 0:
                max_scroll = 0
            if self.scroll_y > max_scroll:
                self.scroll_y = max_scroll
            if self.scroll_y < 0:
                self.scroll_y = 0
        else:
            var top = self.selections[0].row - margin_above
            if top < 0:
                top = 0
            var bottom = self.selections[0].row + margin_below
            if bottom > max_row:
                bottom = max_row
            if top < self.scroll_y:
                self.scroll_y = top
            elif bottom >= self.scroll_y + height:
                self.scroll_y = bottom - height + 1
            if self.scroll_y < 0:
                self.scroll_y = 0
        self._fit_cursor_in_row(height, w)


def _golden_rows_above(height: Int) -> Int:
    """Rows of a ``height``-row viewport above a golden-ratio landing:
    1 - 1/φ ≈ 0.382 of the usable rows."""
    return max(((height - 1) * 382) // 1000, 0)


def _sort_carets(mut carets: List[Caret], by_range: Bool):
    """Sort ``carets`` in place, ascending and stably: by cursor
    ``(row, col)``, or with ``by_range`` by where each selection starts."""
    if by_range:
        stable_sort(carets, _caret_range_less)
    else:
        stable_sort(carets, _caret_less)


def _caret_less(a: Caret, b: Caret) -> Bool:
    """Strict ``<`` ordering on (row, col). Used by the caret-iteration
    helpers; ties on position are broken by the dedupe step that
    follows."""
    if a.row != b.row:
        return a.row < b.row
    return a.col < b.col


def _caret_anchor_span(caret: Caret) -> Int:
    """Cheap "is this caret carrying a selection?" measure used when
    deduping two carets that landed on the same ``(row, col)``. The
    caret with the longer selection span wins so a real selection
    isn't silently dropped on top of an empty one."""
    if caret.row == caret.anchor_row:
        var d = caret.col - caret.anchor_col
        return d if d >= 0 else -d
    var d = caret.row - caret.anchor_row
    return d if d >= 0 else -d


def _caret_range_start(caret: Caret) -> Tuple[Int, Int]:
    """Lower end of the caret's selection range (the caret itself when
    empty)."""
    var span = caret.span()
    return (span[0], span[1])


def _caret_range_end(caret: Caret) -> Tuple[Int, Int]:
    """Upper end of the caret's selection range."""
    var span = caret.span()
    return (span[2], span[3])


def _caret_range_less(a: Caret, b: Caret) -> Bool:
    """Strict ordering by selection-range start. Ties on start break
    so the *wider* range (later end) comes first — keeps the merge
    pass deterministic when an empty caret sits exactly at the start
    of a longer selection."""
    var a_start = _caret_range_start(a)
    var b_start = _caret_range_start(b)
    if a_start[0] != b_start[0]:
        return a_start[0] < b_start[0]
    if a_start[1] != b_start[1]:
        return a_start[1] < b_start[1]
    var a_end = _caret_range_end(a)
    var b_end = _caret_range_end(b)
    if a_end[0] != b_end[0]:
        return a_end[0] > b_end[0]
    return a_end[1] > b_end[1]


def _try_merge_carets(
    a: Caret, b: Caret, buffer: TextBuffer,
) -> Optional[Caret]:
    """If carets ``a`` and ``b`` have selection ranges that touch or
    overlap, return their merged caret; otherwise return an empty
    Optional. Pre-condition: ``a`` precedes ``b`` in range-start order
    (so checking ``b.start <= a.end`` is sufficient).

    Merge direction (where the merged caret's cursor lands):
      * forward (cursor at union end) if either input is forward,
        or if both are empty — matches the common Shift+arrow-extension
        case where the user is pushing the selection outward;
      * backward (cursor at union start) only when *both* inputs are
        explicitly backward (cursor < anchor) — preserves the direction
        of a Shift+Left/Shift+Up gesture.

    ``desired_col`` is recomputed from the surviving cursor's byte
    position via the buffer's line — vertical-movement bookkeeping
    after the merge stays consistent with the new cursor."""
    var a_end = _caret_range_end(a)
    var b_start = _caret_range_start(b)
    if pos_less(a_end[0], a_end[1], b_start[0], b_start[1]):
        return Optional[Caret]()
    var a_start = _caret_range_start(a)
    var b_end = _caret_range_end(b)
    var u_start_r = a_start[0]
    var u_start_c = a_start[1]
    if pos_less(b_start[0], b_start[1], u_start_r, u_start_c):
        u_start_r = b_start[0]
        u_start_c = b_start[1]
    var u_end_r = a_end[0]
    var u_end_c = a_end[1]
    if pos_less(u_end_r, u_end_c, b_end[0], b_end[1]):
        u_end_r = b_end[0]
        u_end_c = b_end[1]
    var a_forward = pos_less(a.anchor_row, a.anchor_col, a.row, a.col)
    var b_forward = pos_less(b.anchor_row, b.anchor_col, b.row, b.col)
    var a_empty = a.row == a.anchor_row and a.col == a.anchor_col
    var b_empty = b.row == b.anchor_row and b.col == b.anchor_col
    var forward = a_forward or b_forward or (a_empty and b_empty)
    var current_row: Int
    var current_col: Int
    var anchor_row: Int
    var anchor_col: Int
    if forward:
        current_row = u_end_r; current_col = u_end_c
        anchor_row = u_start_r; anchor_col = u_start_c
    else:
        current_row = u_start_r; current_col = u_start_c
        anchor_row = u_end_r; anchor_col = u_end_c
    var desired = utf8_cell_of_byte(buffer.line(current_row), current_col)
    return Optional[Caret](Caret(current_row, current_col, desired, anchor_row, anchor_col))


def _smart_indent_for_enter(
    line: String, split_col: Int, config: EditorConfig,
) -> String:
    """Indent the new line produced by Enter inside ``line`` at byte
    ``split_col``: copy the source line's leading whitespace, and add
    one indent step when the prefix (right-trimmed) ends with a block
    opener (``{``, ``(``, ``[``, ``:``).

    The block-opener heuristic is intentionally simple — covers
    C-family / JS / Rust / Go (`{`, `(`, `[`) and Python (`:`). A real
    LSP-driven ``onTypeFormatting`` exchange would do better but isn't
    cheap to plumb through synchronously; this captures the 80% case.
    """
    var bytes = line.as_bytes()
    var base = byte_slice(line, 0, leading_indent_bytes(line))
    var p = trailing_ws_start(line, split_col)
    if p > 0:
        var last = bytes[p - 1]
        if last == 0x7B or last == 0x28 or last == 0x5B or last == 0x3A:
            return base + config.indent_string()
    return base


@fieldwise_init
struct _GutterCols(ImplicitlyCopyable, Movable):
    """The editor's left gutter columns, left to right, by width (0 when
    off): line numbers, the debugger's (breakpoints, exec arrow), blame,
    the git change bar, the test run icons. The change bar comes after
    blame so it stays next to the text, as it is without blame, and the
    blame columns follow the line numbers' separator directly."""
    var line_numbers: Int
    var dap: Int
    var git: Int
    var blame: Int
    var test: Int

    def dap_x(self) -> Int:
        return self.line_numbers

    def blame_x(self) -> Int:
        return self.dap_x() + self.dap

    def git_x(self) -> Int:
        return self.blame_x() + self.blame

    def test_x(self) -> Int:
        return self.git_x() + self.git

    def total(self) -> Int:
        return self.test_x() + self.test


# --- Smart-select helpers ---------------------------------------------------
#
# These power Cmd+Up / Cmd+Down: each press of Cmd+Up grows the selection
# to the next syntactic scope (word → dotted symbol → string → enclosing
# brackets → line → block → file); Cmd+Down rewinds through the snapshots
# captured on the stack. Helpers operate on raw byte ranges and don't
# touch the editor — keeping them pure makes the levels easy to test.


def _word_run_at_or_left(line: String, col: Int) -> Tuple[Int, Int]:
    """Word range covering ``col``. If ``col`` sits on whitespace or
    punctuation, the word just left of it, so a click just past the end
    of an identifier still selects it. Empty result when neither side is
    a word character. Walks by UTF-8 codepoint so non-ASCII identifiers
    select cleanly."""
    var length = len(line.as_bytes())
    var c = col
    if c >= length:
        c = previous_codepoint_start(line, length)
    if c < 0:
        return (0, 0)
    if is_word_codepoint(codepoint_at(line, c)[0]):
        return (word_start_before(line, c), word_end_from(line, c))
    var start = word_start_before(line, c)
    if start < c:
        return (start, c)
    return (col, col)


def _smart_dotted_extend(
    line: String, start_col: Int, end_col: Int,
) -> Tuple[Int, Int]:
    """Extend ``[start_col, end_col)`` over surrounding ``.``-joined word runs. So
    ``bar`` inside ``foo.bar.baz`` grows to the whole dotted path. No-op
    when nothing on either side qualifies."""
    var bytes = line.as_bytes()
    var length = len(bytes)
    var s = start_col
    var e = end_col
    while s >= 2 and Int(bytes[s - 1]) == 0x2E:
        var before_dot = previous_codepoint_start(line, s - 1)
        var info = codepoint_at(line, before_dot)
        if not is_word_codepoint(info[0]):
            break
        s = word_start_before(line, before_dot)
    while e + 1 < length and Int(bytes[e]) == 0x2E:
        var after_dot = e + 1
        var info = codepoint_at(line, after_dot)
        if not is_word_codepoint(info[0]):
            break
        e = word_end_from(line, after_dot)
    return (s, e)


def _is_string_quote(b: Int) -> Bool:
    """ASCII single, double, and back-tick quotes — the three string
    delimiters we recognize for smart-select."""
    return b == 0x22 or b == 0x27 or b == 0x60


def _smart_string_around(
    line: String, start_col: Int, end_col: Int,
) -> Optional[Tuple[Int, Int]]:
    """Find the nearest matching pair of ASCII quote characters on
    ``line`` whose interior contains ``[start_col, end_col)``. Returns
    ``(open_index, close_index)`` of the quote bytes themselves.

    Same-line only: multi-line strings would need grammar awareness to
    handle correctly, so we sidestep them. Pairs are found by scanning
    left and right from the selection to the *next* same-quote char,
    which works for the common one-quote-per-side case but doesn't try
    to skip escapes — a backslash-escaped quote can mis-pair. Acceptable
    for an interactive grow-selection: the worst case is one extra
    Cmd+Up to land on the right scope.
    """
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = start_col - 1
    while offset >= 0:
        if _is_string_quote(Int(bytes[offset])):
            var byte = Int(bytes[offset])
            var byte_offset = end_col
            while byte_offset < length:
                if Int(bytes[byte_offset]) == byte:
                    return Optional[Tuple[Int, Int]]((offset, byte_offset))
                byte_offset += 1
            return Optional[Tuple[Int, Int]]()
        offset -= 1
    return Optional[Tuple[Int, Int]]()


def _is_blank_line(line: String) -> Bool:
    """A line of zero or more spaces / tabs is blank for the purpose of
    smart-select indent block detection."""
    return leading_indent_bytes(line) == len(line.as_bytes())


def _smart_line_content_range(line: String) -> Tuple[Int, Int]:
    """Byte range of the non-whitespace content on ``line`` — leading
    whitespace and trailing whitespace stripped. Empty range for blank
    lines."""
    var s = leading_indent_bytes(line)
    return (s, max(s, trailing_ws_start(line, len(line.as_bytes()))))


def _smart_strictly_inside(
    start_row1: Int, start_col1: Int, end_row1: Int, end_col1: Int,
    start_row2: Int, start_col2: Int, end_row2: Int, end_col2: Int,
) -> Bool:
    """``True`` if range 2 is a *strictly* larger range than range 1 —
    i.e. range 2 contains range 1 and they aren't equal. Used to decide
    whether a candidate expansion actually grows the current selection."""
    if pos_less(start_row1, start_col1, start_row2, start_col2) or pos_less(end_row2, end_col2, end_row1, end_col1):
        return False    # range 2 doesn't contain range 1
    return pos_less(start_row2, start_col2, start_row1, start_col1) or pos_less(end_row1, end_col1, end_row2, end_col2)


def _matching_closer(opener: Int) -> Int:
    """Closing-bracket byte for an opener byte. Returns ``0`` for
    non-bracket inputs so callers can guard with a nonzero check."""
    if opener == 0x28: return 0x29  # ( )
    if opener == 0x5B: return 0x5D  # [ ]
    if opener == 0x7B: return 0x7D  # { }
    return 0


def _matching_opener(closer: Int) -> Int:
    """Opening-bracket byte for a closer byte. Returns ``0`` for
    non-bracket inputs so callers can guard with a nonzero check."""
    if closer == 0x29: return 0x28  # ) (
    if closer == 0x5D: return 0x5B  # ] [
    if closer == 0x7D: return 0x7B  # } {
    return 0


def _is_open_bracket(b: Int) -> Bool:
    return b == 0x28 or b == 0x5B or b == 0x7B


def _is_close_bracket(b: Int) -> Bool:
    return b == 0x29 or b == 0x5D or b == 0x7D


def _seg_cell_of_byte(
    line: String, seg_start: Int, seg_end: Int, byte: Int,
) -> Int:
    """Cells from the left edge of ``line``'s visible segment ``[seg_start,
    seg_end)`` to byte ``byte`` — clamped to that edge when ``byte`` sits
    before it (a span wrapping in from the row above). A byte past the
    segment's text counts one virtual cell each, as ``utf8_cell_of_byte``
    does past a line's end."""
    var off = byte - seg_start
    if off <= 0:
        return 0
    var visible = max(min(seg_end, len(line.as_bytes())) - seg_start, 0)
    if off <= visible:
        return cells_between(line, seg_start, byte)
    return cells_between(line, seg_start, seg_start + visible) + off - visible
