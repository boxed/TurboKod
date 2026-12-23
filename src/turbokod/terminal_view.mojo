"""Shared Vt-grid view: selection, grid paint, and key/mouse encoding.

Both the shell terminal (``terminal_pane.mojo``) and the test runner
(``test_pane.mojo``) render a ``Vt`` emulator grid into a bottom-docked
pane and let the user select / copy / scroll it and (for the shell)
type into it. The grid-view behavior — the cell+cursor paint loop, the
mouse-driven selection state machine (cell / word / line drag), and the
key→pty / mouse→pty forwarding — is identical between them and lives here
so neither pane reimplements it. The wire encodings themselves are Ghostty's
(``Vt.encode_key`` / ``Vt.encode_mouse``), so they track whatever modes the
program enabled.

The owning pane keeps the ``Vt`` and the ``PtyProcess`` (the pty is a
kernel handle the pane's lifecycle owns). The helpers that deliver input
take the pane's ``PtyProcess`` and write to it themselves
(``forward_key_to_pty``, ``paste_to_pty``, ``flush_vt_side_effects``);
``GridSelection.encode_mouse_forward`` and ``cursor_keys_to_click``
return the bytes for the pane to write.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas, SCALE_ONE
from .cell import Cell, FONT_TERMINAL, FONT_UI
from .clipboard import clipboard_copy
from .colors import (
    Attr, BG_TRUECOLOR, FG_TRUECOLOR, PANE_BG, PANE_FG,
)
from .events import (
    Event, KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, MOD_ALT, MOD_CTRL,
    MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .grid_frame import floor_div
from .output_links import LinkLatch, OutputLink, paint_row_links
from .painter import Painter
from .posix import DRAIN_EOF, drain_fd
from .pty import PtyProcess
from .scrollbar import ScrollBarArea
from .test_results import TestResultsView
from .text_view import word_drag_span

from .string_utils import display_columns
from .vt import Vt


comptime _EDGE_SCROLL_MS = 50
"""Least time between two steps of a drag's edge scroll — a rate of its
own, whatever the frontend's frame rate."""
comptime _EDGE_SCROLL_MAX = 6
"""Most rows one step scrolls, however far past the edge the pointer is."""


struct GridSelection(Copyable, Movable):
    """Mouse selection state over a ``Vt`` grid, in (row, col)
    coordinates whose row is *absolute* — counted from the top of the
    scrollback (``view_top``), not from the viewport — so a selection
    stays on its text while the view scrolls or new output pushes it up. Drives the inverted overlay during paint and the
    extracted text on copy. Cell / word / line drag modes mirror the
    editor's selection gestures. ``_last_body`` is the body rect from
    the last paint, used to map screen positions back to grid coords.

    A selection can be longer than the view, the same three ways as in
    the editor: scroll the wheel mid-drag (``redrag``), drag past the top
    or bottom edge (``edge_scroll``, stepped by the pane's tick), or
    click, scroll, and Shift+click where it should end (``click`` with
    ``extend``)."""
    var selection_active: Bool
    """True when a finished selection is on screen."""
    var selection_dragging: Bool
    """True between LMB-press and LMB-release while extending by drag."""
    var selection_anchor_r: Int
    var selection_anchor_c: Int
    var selection_focus_r: Int
    var selection_focus_c: Int
    var _drag_word: Bool
    """True while a double-click drag is in flight: the moving end snaps
    to whole-word boundaries, anchored on the double-clicked word."""
    var _drag_line: Bool
    """True while a triple-click drag is in flight: the selection grows
    by whole rows, anchored on the triple-clicked row."""
    var _double_click_anchor_row: Int
    var _double_click_anchor_lo: Int
    var _double_click_anchor_hi: Int
    """Grid bounds (row, lo-inclusive, hi-exclusive) of the double-clicked
    word — the fixed end of a word-snapped drag."""
    var _triple_click_anchor_row: Int
    """Row the triple-click landed on — the fixed end of a line drag."""
    var _anchored: Bool
    """A press has put the anchor somewhere, so a Shift+click has a
    place to extend from. Dropped with the selection (``clear``)."""
    var _drag_pos: Point
    """Where the pointer last was during the drag in flight, in grid
    cells like ``_last_body`` — what the selection is re-extended to when
    the view scrolls under a still pointer."""
    var _edge_ms: Int
    """When ``edge_scroll`` last stepped."""
    var _last_body: Rect
    """Body rect from the last paint, in grid cells from the body's
    top-left corner: the body itself unless the terminal font has a
    size of its own. ``Rect.empty`` means the body wasn't laid out
    (minimized / first frame)."""
    var _scale_x: Int
    var _scale_y: Int
    """The grid's cell size in thousandths of a screen cell
    (``Canvas.scale_of``), for ``grid_event``."""

    def __init__(out self):
        self.selection_active = False
        self.selection_dragging = False
        self.selection_anchor_r = 0
        self.selection_anchor_c = 0
        self.selection_focus_r = 0
        self.selection_focus_c = 0
        self._drag_word = False
        self._drag_line = False
        self._double_click_anchor_row = 0
        self._double_click_anchor_lo = 0
        self._double_click_anchor_hi = 0
        self._triple_click_anchor_row = 0
        self._anchored = False
        self._drag_pos = Point(0, 0)
        self._edge_ms = 0
        self._last_body = Rect.empty()
        self._scale_x = SCALE_ONE
        self._scale_y = SCALE_ONE

    # --- frame ---------------------------------------------------------

    def set_frame(mut self, canvas: Canvas, body: Rect, cols: Int, rows: Int):
        """Record this paint's grid: ``cols`` x ``rows`` cells in the
        terminal font's cell size, shown from ``body``'s top-left."""
        var scale = canvas.scale_of(FONT_TERMINAL)
        self._scale_x = scale[0]
        self._scale_y = scale[1]
        self._last_body = Rect(
            body.a.x, body.a.y, body.a.x + cols, body.a.y + rows,
        )

    def grid_event(self, event: Event) -> Event:
        """``event`` with ``pos`` in grid cells (offset from the body's
        corner, like ``_last_body``), from its fine position when the grid
        has a cell size of its own. Unchanged otherwise."""
        if self._scale_x == SCALE_ONE and self._scale_y == SCALE_ONE:
            return event
        if self._last_body.is_empty():
            return event
        var fine_pos = event.fine_pos()
        var dx = fine_pos.x - self._last_body.a.x * 1000
        var dy = fine_pos.y - self._last_body.a.y * 1000
        var e = event
        e.pos = Point(
            self._last_body.a.x + floor_div(dx, self._scale_x),
            self._last_body.a.y + floor_div(dy, self._scale_y),
        )
        return e

    # --- query ---------------------------------------------------------

    def has_selection(self) -> Bool:
        return self.selection_active

    def cell_in_selection(self, row: Int, col: Int) -> Bool:
        if not (self.selection_active or self.selection_dragging):
            return False
        var start_row = self.selection_anchor_r
        var start_col = self.selection_anchor_c
        var end_row = self.selection_focus_r
        var end_col = self.selection_focus_c
        # Order so (sr0, sc0) is the top-left in reading order.
        if end_row < start_row or (end_row == start_row and end_col < start_col):
            var swapped_row = start_row; start_row = end_row; end_row = swapped_row
            var swapped_col = start_col; start_col = end_col; end_col = swapped_col
        if row < start_row or row > end_row:
            return False
        if start_row == end_row:
            return col >= start_col and col < end_col
        if row == start_row:
            return col >= start_col
        if row == end_row:
            return col < end_col
        return True

    def clear(mut self):
        self.selection_active = False
        self.selection_dragging = False
        self._drag_word = False
        self._drag_line = False
        self._anchored = False

    def shift_rows(mut self, delta: Int):
        """Move everything held ``delta`` rows down: the same text has
        other absolute rows in another emulator (a tmux pane's captured
        history against its live screen)."""
        self.selection_anchor_r += delta
        self.selection_focus_r += delta
        self._double_click_anchor_row += delta
        self._triple_click_anchor_row += delta

    def reaches_above(self, row: Int) -> Bool:
        """Whether the selection — or, with none, the anchor a Shift+click
        would extend from — has a row above absolute row ``row``."""
        if self.selection_active or self.selection_dragging:
            return min(self.selection_anchor_r, self.selection_focus_r) < row
        return self._anchored and self.selection_anchor_r < row

    def shown_from(self, row: Int) -> Bool:
        """Whether a finished selection covers absolute row ``row`` or
        rows below it."""
        return self.selection_active \
            and max(self.selection_anchor_r, self.selection_focus_r) >= row

    # --- copy ----------------------------------------------------------

    def selected_text(self, vt: Vt) -> String:
        if not self.selection_active:
            return String("")
        return self._extract_selection(vt)

    def copy_to_clipboard(self, vt: Vt) -> Bool:
        var text = self.selected_text(vt)
        if len(text.as_bytes()) == 0:
            return False
        clipboard_copy(text)
        return True

    def _extract_selection(self, vt: Vt) -> String:
        var start_row = self.selection_anchor_r
        var start_col = self.selection_anchor_c
        var end_row = self.selection_focus_r
        var end_col = self.selection_focus_c
        if end_row < start_row or (end_row == start_row and end_col < start_col):
            var swapped_row = start_row; start_row = end_row; end_row = swapped_row
            var swapped_col = start_col; start_col = end_col; end_col = swapped_col
        # Rows scrolled out of the view are only readable through the
        # viewport, so scroll a (handle-aliasing) copy over them and put
        # the view back where the user left it.
        var v = vt
        var original_offset = v.view_offset()
        var rows = v.rows()
        var out = String("")
        for r in range(start_row, end_row + 1):
            var c_start = start_col if r == start_row else 0
            var c_end   = end_col if r == end_row else v.cols()
            if c_end > v.cols(): c_end = v.cols()
            if c_start < 0: c_start = 0
            var view_row = r - view_top(v)
            if view_row < 0:
                v.scroll_view_by(-view_row)
                view_row = r - view_top(v)
            elif view_row >= rows:
                v.scroll_view_by(-(view_row - rows + 1))
                view_row = r - view_top(v)
            if 0 <= view_row and view_row < rows:
                out += v.row_text(view_row, c_start, c_end)
            if r < end_row:
                out = out + String("\n")
        if v.view_offset() != original_offset:
            if original_offset == 0:
                v.reset_view()
            else:
                v.scroll_view_by(original_offset - v.view_offset())
        return out^

    # --- screen→grid mapping -------------------------------------------

    def grid_row_col_at(self, vt: Vt, pos: Point) -> Tuple[Int, Int]:
        """Convert a screen position to ``(row, col)`` in the VT grid,
        the row absolute (see the struct docstring). Out-of-body positions
        clamp to the nearest edge — that's what you want for a drag that
        left the body."""
        if self._last_body.is_empty():
            return (0, 0)
        var r = pos.y - self._last_body.a.y
        var c = pos.x - self._last_body.a.x
        var rows = vt.rows()
        var cols = vt.cols()
        if r < 0: r = 0
        if r >= rows: r = rows - 1
        if c < 0: c = 0
        if c > cols: c = cols
        return (r + view_top(vt), c)

    # --- drag ----------------------------------------------------------

    def continue_drag(mut self, vt: Vt, event: Event) -> Bool:
        """Feed an in-flight drag selection: a left release ends it, motion
        extends it. Runs before the pane's body hit-test so a fast drag
        that overshoots the edge keeps selecting. True when consumed."""
        if not self.selection_dragging:
            return False
        if event.button == MOUSE_BUTTON_LEFT and not event.pressed:
            self.end_drag(vt, event.pos)
            return True
        if event.motion:
            self.extend_drag(vt, event.pos)
            return True
        return False

    def click(mut self, vt: Vt, event: Event, extend: Bool = False):
        """A left press in the body: triple-click selects the row,
        double-click the word under the pointer, a single click starts a
        cell drag. ``click_count`` comes from the input parser, so no
        timing state lives here.

        ``extend`` is a Shift+click: the selection then runs from the
        anchor — the last plain click, or where the selection started —
        to here, however far the view scrolled in between. With no
        anchor yet it is a plain click."""
        if event.click_count >= 3:
            self.select_line_at(vt, event.pos)
        elif event.click_count == 2:
            self.select_word_at(vt, event.pos)
        elif extend and self._anchored:
            self.selection_dragging = True
            self._drag_word = False
            self._drag_line = False
            self.extend_drag(vt, event.pos)
        else:
            self.begin_drag(vt, event.pos)

    def redrag(mut self, vt: Vt):
        """The view scrolled under a drag in flight: the moving end is
        whatever is under the (still) pointer now."""
        if self.selection_dragging:
            var pos = self._drag_pos
            self.extend_drag(vt, pos)

    def edge_scroll(mut self, now_ms: Int) -> Int:
        """Rows the drag in flight asks the view to scroll: into history
        (positive) while the pointer is above the body, toward the live
        tail below it, more the further out it is. 0 with no such drag,
        and between steps. The pane scrolls by it and calls ``redrag``."""
        if not self.selection_dragging or self._last_body.is_empty():
            return 0
        var rows = 0
        if self._drag_pos.y < self._last_body.a.y:
            rows = self._last_body.a.y - self._drag_pos.y
        elif self._drag_pos.y >= self._last_body.b.y:
            rows = self._last_body.b.y - 1 - self._drag_pos.y
        if rows == 0 or now_ms - self._edge_ms < _EDGE_SCROLL_MS:
            return 0
        self._edge_ms = now_ms
        return max(-_EDGE_SCROLL_MAX, min(rows, _EDGE_SCROLL_MAX))

    def begin_drag(mut self, vt: Vt, pos: Point):
        var cell = self.grid_row_col_at(vt, pos)
        self.selection_anchor_r = cell[0]
        self.selection_anchor_c = cell[1]
        self.selection_focus_r  = cell[0]
        self.selection_focus_c  = cell[1]
        self._anchored = True
        self._drag_pos = pos
        self.selection_dragging = True
        self.selection_active   = False
        # A plain single-click drag selects cell-by-cell, not snapped.
        self._drag_word = False
        self._drag_line = False

    def extend_drag(mut self, vt: Vt, pos: Point):
        # While a double-/triple-click drag is in flight the moving end
        # snaps to whole-word / whole-line boundaries.
        self._drag_pos = pos
        var cell = self.grid_row_col_at(vt, pos)
        if self._drag_line:
            self._extend_line_drag(vt, cell[0])
        elif self._drag_word:
            self._extend_word_drag(vt, cell[0], cell[1])
        else:
            self.selection_focus_r = cell[0]
            self.selection_focus_c = cell[1]

    def end_drag(mut self, vt: Vt, pos: Point):
        self.extend_drag(vt, pos)
        self.selection_dragging = False
        self._drag_word = False
        self._drag_line = False
        # Tiny drag (or single click) → no selection. Saves the user
        # from clobbering the clipboard with a one-cell capture when
        # they meant to focus the pane.
        if self.selection_anchor_r == self.selection_focus_r \
                and self.selection_anchor_c == self.selection_focus_c:
            self.selection_active = False
            return
        self.selection_active = True

    def _word_bounds_at(
        self, vt: Vt, r_abs: Int, c_in: Int,
    ) -> Tuple[Int, Int]:
        """``(lo, hi)`` of the word-class run around column ``c_in`` on
        row ``r`` — ``lo`` inclusive, ``hi`` exclusive. A separator cell
        returns just that single cell. ``r_abs`` is absolute and must be
        in the view (it's the row under the pointer)."""
        var grid = vt.grid()
        var r = r_abs - view_top(vt)
        if r < 0 or r >= grid.rows:
            return (c_in, c_in + 1)
        var c = c_in
        if c >= grid.cols: c = grid.cols - 1
        if c < 0: c = 0
        if not _is_word_glyph(grid.cell(r, c).glyph):
            return (c, c + 1)
        var lo = c
        while lo > 0:
            if not _is_word_glyph(grid.cell(r, lo - 1).glyph):
                break
            lo -= 1
        var hi = c
        while hi + 1 < grid.cols:
            if not _is_word_glyph(grid.cell(r, hi + 1).glyph):
                break
            hi += 1
        return (lo, hi + 1)

    def select_word_at(mut self, vt: Vt, pos: Point):
        """Select the word under ``pos`` and arm a word-snapped drag."""
        var cell = self.grid_row_col_at(vt, pos)
        var r = cell[0]
        var c = cell[1]
        if c >= vt.cols(): c = vt.cols() - 1
        if c < 0:
            self.selection_active = False
            return
        var bounds = self._word_bounds_at(vt, r, c)
        self.selection_anchor_r = r
        self.selection_anchor_c = bounds[0]
        self.selection_focus_r = r
        self.selection_focus_c = bounds[1]
        self.selection_active = True
        self._anchored = True
        self._drag_pos = pos
        # Stay "dragging" so a drag without lifting keeps consuming
        # motion, and remember the clicked word as the fixed anchor.
        self.selection_dragging = True
        self._drag_word = True
        self._drag_line = False
        self._double_click_anchor_row = r
        self._double_click_anchor_lo = bounds[0]
        self._double_click_anchor_hi = bounds[1]

    def _extend_word_drag(mut self, vt: Vt, row: Int, col: Int):
        """Word-snapped extend: the double-clicked word stays anchored;
        the moving end snaps to whichever word the pointer is over."""
        var bounds = self._word_bounds_at(vt, row, col)
        var span = word_drag_span(
            self._double_click_anchor_row, self._double_click_anchor_lo, self._double_click_anchor_hi,
            row, bounds[0], bounds[1],
        )
        self.selection_anchor_r = span[0]
        self.selection_anchor_c = span[1]
        self.selection_focus_r = span[2]
        self.selection_focus_c = span[3]
        self.selection_active = True

    def select_line_at(mut self, vt: Vt, pos: Point):
        """Select the full visual row at ``pos`` (triple-click) and arm
        a line-snapped drag."""
        var cell = self.grid_row_col_at(vt, pos)
        var r = cell[0]
        self.selection_anchor_r = r
        self.selection_anchor_c = 0
        self.selection_focus_r = r
        self.selection_focus_c = vt.cols()
        self.selection_active = True
        self._anchored = True
        self._drag_pos = pos
        self.selection_dragging = True
        self._drag_word = False
        self._drag_line = True
        self._triple_click_anchor_row = r

    def _extend_line_drag(mut self, vt: Vt, row: Int):
        """Line-snapped extend: whole rows from the triple-clicked anchor
        row to the row under the pointer."""
        var ar = self._triple_click_anchor_row
        if row >= ar:
            self.selection_anchor_r = ar
            self.selection_anchor_c = 0
            self.selection_focus_r = row
            self.selection_focus_c = vt.cols()
        else:
            self.selection_anchor_r = ar
            self.selection_anchor_c = vt.cols()
            self.selection_focus_r = row
            self.selection_focus_c = 0
        self.selection_active = True

    # --- mouse forward -------------------------------------------------

    def encode_mouse_forward(
        self, vt: Vt, event: Event, action: Int,
    ) -> String:
        """Convert a mouse ``Event`` in grid cells (from ``grid_event``,
        the frame ``_last_body`` is in) to the mouse report the child
        asked for (``action`` is a ``vt.MOUSE_*`` value). Returns empty
        outside the body, or when the child enabled no report for it. The
        caller writes the bytes to the pty."""
        if self._last_body.is_empty():
            return String("")
        var row = event.pos.y - self._last_body.a.y
        var col = event.pos.x - self._last_body.a.x
        if row < 0 or row >= vt.rows() or col < 0 or col >= vt.cols():
            return String("")
        return vt.encode_mouse(action, event.button, col, row, event.mods)


# --- grid paint -----------------------------------------------------------


def grid_size(canvas: Canvas, body: Rect) -> Tuple[Int, Int]:
    """Columns and rows of the terminal grid ``body`` shows: its own size,
    or more or fewer when the terminal font has a size of its own."""
    return canvas.sub_grid_size(FONT_TERMINAL, body)


def new_grid(cols: Int, rows: Int, bg: Attr) -> Canvas:
    """A ``cols`` x ``rows`` canvas in the terminal font, cleared to
    ``bg``, for ``paint_grid`` and then ``place_grid``."""
    var grid = Canvas(cols, rows)
    grid.font = FONT_TERMINAL
    grid.clear(bg)
    return grid^


def paint_grid_links(
    mut grid: Canvas, v: Vt, origin: Point, mut links: List[OutputLink],
):
    """Underline the traceback / ``path:N`` / URL spans of ``v``'s
    on-screen rows in ``grid`` and append them to ``links`` for click
    hit-testing, in the coordinates ``grid_event`` maps clicks into
    (``origin`` is ``GridSelection._last_body.a``). Cell offsets from the
    scanners are cell columns, matching the grid (a wide glyph takes two
    cells in both). Shared by the pty panes."""
    var cells = v.grid()
    for row in range(cells.rows):
        var line = cells.row_text(row)
        if len(line.as_bytes()) == 0:
            continue
        paint_row_links(grid, line, row, 0, grid.width, origin, links)



def place_grid(mut canvas: Canvas, body: Rect, var grid: Canvas):
    """Show a grid from ``new_grid`` in ``body``."""
    canvas.place_sub_grid(FONT_TERMINAL, body, grid^)


def paint_grid(
    mut grid: Canvas, vt: Vt, selection: GridSelection, focused: Bool,
):
    """Paint the ``Vt`` grid into ``grid`` (from ``new_grid``) at its
    top-left. Overlays the selection and, when ``focused``, a
    reverse-video cursor caret.

    Reads the viewport — scrollback included when the user has scrolled
    up — from one snapshot, so a frame costs one pass over the cells."""
    var body = Rect(0, 0, grid.width, grid.height)
    _paint_grid_cells(grid, Painter(body), vt, selection, body, focused)


def _paint_grid_cells(
    mut canvas: Canvas, painter: Painter, vt: Vt,
    selection: GridSelection, body: Rect, focused: Bool,
):
    var grid = vt.grid()
    var top = view_top(vt)
    for r in range(grid.rows):
        for c in range(grid.cols):
            var cell = grid.cell(r, c)
            # Selection overlay: invert the selected cells — the same
            # affordance every terminal uses (xterm, iTerm, alacritty).
            if selection.cell_in_selection(top + r, c):
                cell.attr = _invert_attr(cell.attr)
            painter.set(canvas, body.a.x + c, body.a.y + r, cell)
    # Cursor caret: reverse-video block over the cursor cell when the
    # pane is focused, the child hasn't hidden the cursor (``?25l``),
    # the cursor is in bounds, and the user isn't scrolled back (a
    # scrolled-back view is read-only history; painting the live cursor
    # on a historical row would be confusing).
    if focused and vt.cursor_visible() and vt.view_offset() == 0:
        var cursor_row = vt.cursor_row()
        var cursor_col = vt.cursor_col()
        if 0 <= cursor_row and cursor_row < grid.rows and 0 <= cursor_col and cursor_col < grid.cols:
            var cell = grid.cell(cursor_row, cursor_col)
            painter.set(
                canvas, body.a.x + cursor_col, body.a.y + cursor_row,
                Cell(cell.glyph, _invert_attr(cell.attr), cell.width),
            )


# --- visual helpers -------------------------------------------------------


def view_top(vt: Vt) -> Int:
    """Absolute row (counted from the top of the scrollback) of the
    viewport's first row — what ``GridSelection`` adds to a view row."""
    return vt.scrollback_rows() - vt.view_offset()


def _is_word_glyph(glyph: String) -> Bool:
    """Classify a cell's glyph for double-click word selection. Word
    characters are letters / digits / underscore / dot / slash / dash —
    generous enough that file paths and identifiers stay one word, but
    separators like spaces, brackets, and quotes split. Same broad
    definition every modern terminal uses."""
    var bytes = glyph.as_bytes()
    var length = len(bytes)
    if length == 0:
        return False
    # Look at the first codepoint only — good enough for ASCII content
    # and for CJK / emoji cells (treat any non-ASCII as "word" so a
    # boundary doesn't cut a Chinese / Japanese identifier in half).
    var c = Int(bytes[0])
    if c >= 0x80:
        return True
    if c >= 0x30 and c <= 0x39: return True  # 0-9
    if c >= 0x41 and c <= 0x5A: return True  # A-Z
    if c >= 0x61 and c <= 0x7A: return True  # a-z
    if c == 0x5F: return True                # _
    if c == 0x2E: return True                # .
    if c == 0x2D: return True                # -
    if c == 0x2F: return True                # /
    return False


def _invert_attr(attr: Attr) -> Attr:
    """Swap fg/bg for selection / cursor overlay. We don't toggle
    ``STYLE_REVERSE`` because the underlying cell may already have it
    set (vim's status line) — swapping fg/bg lands at the same visual
    either way and saves the parity branch."""
    var r = Attr(attr.bg, attr.fg, attr.style)
    r.underline_color = attr.underline_color
    # Swap truecolor channels too: a selected/cursored truecolor cell
    # must invert its real RGB, not just the folded index.
    r.fg_rgb = attr.bg_rgb
    r.bg_rgb = attr.fg_rgb
    var mode = UInt8(0)
    if (attr.color_mode & BG_TRUECOLOR) != 0:
        mode = mode | FG_TRUECOLOR
    if (attr.color_mode & FG_TRUECOLOR) != 0:
        mode = mode | BG_TRUECOLOR
    r.color_mode = mode
    return r


def drain_pty(mut pty: PtyProcess, mut vt: Vt) -> Tuple[Int, Bool]:
    """Feed what the pty's master has ready into ``vt``: ``(bytes fed, saw
    EOF)``. At most 64 KB a tick, so a child flooding output (``cat
    big.log``, a test dumping a huge log) doesn't lock up the UI loop —
    the rest drains next frame. EOF means the child closed its side; what
    to do about it is the pane's call."""
    var buffer = List[UInt8]()
    if pty.tmux.on:
        # tmux escapes the program's bytes (about twice the size), so a
        # tick takes more of it to keep up the same output rate.
        var r = drain_fd(pty.master_fd, buffer, 4 * 65536)
        var out = List[UInt8]()
        pty.tmux.feed(Span(buffer), out)
        pty.send_tmux_commands()
        vt.feed(Span(out))
        return (len(out), r[1] == DRAIN_EOF)
    var r = drain_fd(pty.master_fd, buffer, 65536)
    vt.feed(Span(buffer))
    return (r[0], r[1] == DRAIN_EOF)


def flush_vt_side_effects(mut pty: PtyProcess, mut vt: Vt):
    """Deliver what the last ``Vt.feed`` queued: DSR / DA / OSC replies go
    back to the child, OSC 52 clipboard writes to the system clipboard.
    Without the replies, prompts that probe (oh-my-zsh / starship) stall;
    without the clipboard, ``vim`` / ``tmux`` yanks silently drop."""
    var reply = vt.take_reply()
    if pty.tmux.on and not reply.startswith("\x1b]7501"):
        # tmux is the program's terminal and answers its queries itself;
        # a second answer would reach the program as typed input. Only
        # the program status probe is ours to answer.
        reply = String("")
    if len(reply.as_bytes()) > 0:
        pty.write_all(reply)
    var clip = vt.take_clipboard()
    if len(clip.as_bytes()) > 0:
        clipboard_copy(clip)


def paste_to_pty(mut pty: PtyProcess, vt: Vt, text: String):
    """Send pasted ``text`` to the child — wrapped in ``ESC[200~`` /
    ``ESC[201~`` when it enabled bracketed paste (DECSET 2004), so a
    multi-line paste into a shell or vim doesn't run each line as a
    command."""
    pty.paste(text, vt.bracketed_paste())


def forward_key_to_pty(
    mut pty: PtyProcess, mut vt: Vt, mut selection: GridSelection, event: Event,
) -> Bool:
    """The key handling a pty pane shares once its own chrome keys (Cmd+W,
    ESC) are dealt with: Shift+PgUp/PgDn scroll the scrollback, Cmd+C
    copies an active selection (otherwise it falls through so the child
    gets a real Ctrl+C), any other key clears the selection, snaps the
    view back to the live tail and goes to the child encoded."""
    if event.key == KEY_PAGEUP and (event.mods & MOD_SHIFT) != 0:
        vt.scroll_view_by(vt.rows() - 2)
        return True
    if event.key == KEY_PAGEDOWN and (event.mods & MOD_SHIFT) != 0:
        vt.scroll_view_by(-(vt.rows() - 2))
        return True
    if event.key == UInt32(ord("c")) and event.mods == MOD_META \
            and selection.selection_active:
        _ = selection.copy_to_clipboard(vt)
        selection.clear()
        return True
    # Any keystroke clears a finished selection (and what a Shift+click
    # would extend from), and typing snaps back to the live tail — same
    # as every terminal app.
    selection.selection_active = False
    selection._anchored = False
    if vt.view_offset() != 0:
        vt.reset_view()
    var word = _word_motion(vt, event)
    if len(word.as_bytes()) > 0:
        pty.write_all(word)
        return True
    var encoded = vt.encode_key(event.key, event.mods)
    if len(encoded.as_bytes()) > 0:
        pty.write_all(encoded)
        return True
    return False


def _word_motion(vt: Vt, event: Event) -> String:
    """Option/Ctrl+Left/Right as Terminal.app sends them: ``ESC b`` /
    ``ESC f``, which shells and line editors read as word back / forward
    (the xterm ``CSI 1;3D`` form needs an inputrc / zle binding to mean
    anything). On the alternate screen the program gets the real chord —
    vim and the like bind it, and ``ESC`` would leave insert mode."""
    if vt.using_alt():
        return String("")
    if event.mods != MOD_ALT and event.mods != MOD_CTRL:
        return String("")
    if event.key == KEY_LEFT:
        return String("\x1bb")
    if event.key == KEY_RIGHT:
        return String("\x1bf")
    return String("")


def cursor_keys_to_click(vt: Vt, selection: GridSelection, pos: Point) -> String:
    """The arrow presses that walk the cursor to the cell at ``pos``, as
    Terminal.app sends for an Option-click: the cells between the two are
    read as one line (a long command wraps), one press per glyph, so a
    wide glyph is one press. A click past the end of a row's text stops
    at its end, where the line being edited does. Empty in the
    scrollback, or when the cursor is already there."""
    if vt.view_offset() != 0:
        return String("")
    var cell = selection.grid_row_col_at(vt, pos)
    var cols = vt.cols()
    var target_row = cell[0] - view_top(vt)
    var target_col = min(cell[1], cols - 1)
    var cursor_row = vt.cursor_row()
    var cursor_col = vt.cursor_col()
    var cells = vt.grid()
    var end = display_columns(cells.row_text(target_row))
    if target_row == cursor_row:
        end = max(end, cursor_col)
    target_col = min(target_col, end)
    var current = cursor_row * cols + cursor_col
    var target = target_row * cols + target_col
    var lo = min(current, target)
    var hi = max(current, target)
    var presses = 0
    for p in range(lo, hi):
        if cells.cell(p // cols, p % cols).width != 0:
            presses += 1
    if presses == 0:
        return String("")
    var key = vt.encode_key(KEY_RIGHT if target > current else KEY_LEFT, 0)
    var out = String("")
    for _ in range(presses):
        out += key
    return out^


# --- shared by the pty panes (TerminalPane, TestPane) ----------------------


def is_click_press(event: Event) -> Bool:
    """A button going down — not a drag, a hover or a release. What
    focuses a pane inside it and unfocuses it outside."""
    return event.button != MOUSE_BUTTON_NONE and event.pressed \
        and not event.motion


def wheel_rows(event: Event) -> Int:
    """Scrollback rows one wheel step moves: 3 into history going up."""
    return 3 if event.button == MOUSE_WHEEL_UP else -3


def body_without_bar(canvas: Canvas, body: Rect) -> Rect:
    """``body`` less the right-hand column(s) its scroll bar takes, so
    the bar never covers output."""
    return Rect(
        body.a.x, body.a.y, body.b.x - canvas.scroll_bar_cells, body.b.y,
    )


def paint_scrollback_bar(
    mut canvas: Canvas, painter: Painter, mut bar: ScrollBarArea,
    bar_area: Rect, body: Rect, v: Vt, scrollback: Int,
):
    """Clear the bar column(s) right of ``body`` inside ``bar_area`` and
    draw ``v``'s scrollback bar there when it has ``scrollback`` rows of
    history; hide it when it has none."""
    var attr = Attr(PANE_FG, PANE_BG)
    for y in range(bar_area.a.y, bar_area.b.y):
        for x in range(body.b.x, bar_area.b.x):
            painter.set(canvas, x, y, Cell(String(" "), attr, 1))
    if scrollback > 0:
        bar.paint(
            canvas, bar_area, scrollback + v.rows(),
            scrollback - v.view_offset(), attr,
        )
    else:
        bar.hide()


def scrollback_bar_delta(
    mut bar: ScrollBarArea, event: Event, v: Vt, scrollback: Int,
) -> Optional[Int]:
    """The scroll (``scroll_view_by`` rows) a mouse event on the bar
    asks for; None when the bar didn't take it."""
    var top = bar.handle_mouse(event)
    if top < 0:
        return None
    return Optional[Int](scrollback - top - v.view_offset())


def paint_results_grid(
    mut canvas: Canvas, area: Rect, bg: Attr, mut results: TestResultsView,
    running: Bool, started: Bool, exited: Bool, exit_code: Int,
):
    """Paint the test results view over ``area``: its chrome in the UI's
    cells, the detail's text in the terminal font's (like the grid it
    replaces)."""
    var font = canvas.font
    canvas.font = FONT_UI
    results.paint(
        canvas, area, bg, FONT_TERMINAL, running, started, exited, exit_code,
    )
    canvas.font = font


def results_handle_mouse(
    mut results: TestResultsView, event: Event, inside: Bool,
    mut focused: Bool, mut link_click: LinkLatch,
) -> Bool:
    """Route a screen-cell mouse event to the results view: a press
    focuses the pane (or, unused, unfocuses it), and a clicked link goes
    to ``link_click``. False when the view didn't use it."""
    if not results.handle_mouse(event, inside):
        if is_click_press(event):
            focused = False
        return False
    if event.pressed and not event.motion:
        focused = True
    var link = results.take_link()
    if link:
        link_click.set(link.value())
    return True
