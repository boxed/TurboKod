"""Several lines of editable text, wrapped: ``TextField``'s editing over a
text with newlines in it.

The field owns the text, the caret, the selection and undo, and does the
keys that don't care about rows (typing, deleting, words, the clipboard). The
area lays the text out in rows and does the rest: Up / Down, Home / End,
clicks and drags, and scrolling once the text is taller than its rectangle.
What Enter means is the owner's business (``insert`` a newline, or submit).
"""

from std.collections.list import List

from .canvas import Canvas
from .clipboard import CLIP_PASTE, clipboard_chord, clipboard_paste
from .colors import DARK_GRAY, Attr
from .events import (
    ClickCycle, Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DELETE,
    KEY_DOWN, KEY_END, KEY_HOME,
    KEY_LEFT, KEY_RIGHT, KEY_UP, MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT,
)
from .geometry import Point, Rect
from .painter import Painter
from .posix import monotonic_ms
from .string_utils import byte_of_cell_in, byte_slice, cells_between, word_range_at
from .text_field import (
    TextField, TextFieldKeyResult, paint_input_caret, text_field_attr,
    text_field_selected_attr,
)
from .text_view import VisualLine, wrap_range


struct TextArea(Copyable, Movable):
    var field: TextField
    var _rows: List[VisualLine]
    """The text's rows (byte ranges in it), for ``_rows_text`` at
    ``_rows_width``."""
    var _rows_text: String
    var _rows_width: Int
    var _top: Int
    """The first row on screen."""
    var _goal: Int
    """The column Up / Down keep to across shorter rows; -1 for the
    caret's own."""
    var _dragging: Bool
    var _clicks: ClickCycle
    var _rect: Rect
    """Where the last ``paint`` put it."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.field = TextField()
        self._rows = List[VisualLine]()
        self._rows_text = String("")
        self._rows_width = -1
        self._top = 0
        self._goal = -1
        self._dragging = False
        self._clicks = ClickCycle()
        self._rect = Rect.empty()

    def text(self) -> String:
        return self.field.text

    def is_empty(self) -> Bool:
        return len(self.field.text.as_bytes()) == 0

    def set_text(mut self, var text: String):
        self.field.set_text(text^)
        self._goal = -1

    def clear(mut self):
        self.field.clear()
        self._goal = -1

    def insert(mut self, text: String):
        """Insert ``text`` at the caret, newlines included; other control
        characters (and the CR of a CRLF) are dropped, a tab is spaces."""
        var kept = List[UInt8]()
        for ref byte in text.as_bytes():
            if byte == 0x09:
                for _ in range(4):
                    kept.append(0x20)
            elif (byte >= 0x20 and byte != 0x7F) or byte == 0x0A:
                kept.append(byte)
        _ = self.field.insert(String(StringSpan(unsafe_from_utf8=Span(kept))))
        self._goal = -1

    # --- rows ------------------------------------------------------------

    def _layout(mut self, width: Int):
        if width == self._rows_width and self._rows_text == self.field.text \
                and len(self._rows) > 0:
            return
        self._rows_width = width
        self._rows_text = self.field.text
        self._rows = List[VisualLine]()
        var bytes = self._rows_text.as_bytes()
        var start = 0
        for offset in range(len(bytes) + 1):
            if offset == len(bytes) or bytes[offset] == 0x0A:
                wrap_range(self._rows, 0, self._rows_text, start, offset, width)
                start = offset + 1

    def row_count(mut self, width: Int) -> Int:
        """How many rows the text takes in ``width`` columns (one of them
        the caret's, past a full row)."""
        self._layout(max(width - 1, 1))
        return len(self._rows)

    def _row_of(self, offset: Int) -> Int:
        """The row the caret at byte ``offset`` is on."""
        var found = 0
        for row_index in range(len(self._rows)):
            if self._rows[row_index].byte_start > offset:
                break
            found = row_index
        return found

    def _cell_of(self, row: Int, offset: Int) -> Int:
        return cells_between(self.field.text, self._rows[row].byte_start, offset)

    def _offset_at(self, row: Int, cell: Int) -> Int:
        ref found = self._rows[row]
        var offset = byte_of_cell_in(
            self.field.text, found.byte_start, found.byte_end, cell,
        )
        # The end of a wrapped row is where the next one starts: stay on
        # this one.
        if offset == found.byte_end and row + 1 < len(self._rows) \
                and self._rows[row + 1].byte_start == offset \
                and offset > found.byte_start:
            return byte_of_cell_in(
                self.field.text, found.byte_start, found.byte_end,
                max(found.cell_count - 1, 0),
            )
        return offset

    def on_first_row(mut self) -> Bool:
        self._layout(max(self._rows_width, 1))
        return self._row_of(self.field.cursor) == 0

    def on_last_row(mut self) -> Bool:
        self._layout(max(self._rows_width, 1))
        return self._row_of(self.field.cursor) == len(self._rows) - 1

    # --- input -----------------------------------------------------------

    def handle_key(mut self, event: Event) -> TextFieldKeyResult:
        if event.kind != EVENT_KEY:
            return TextFieldKeyResult(False, False)
        self._layout(max(self._rows_width, 1))
        var extend = (event.mods & MOD_SHIFT) != 0
        var line_jump = (event.mods & MOD_META) != 0
        var row = self._row_of(self.field.cursor)
        if event.key == KEY_UP or event.key == KEY_DOWN:
            if line_jump:
                self.field._move(
                    0 if event.key == KEY_UP else len(self.field.text.as_bytes()), extend,
                )
                return TextFieldKeyResult(True, False)
            var to = row - 1 if event.key == KEY_UP else row + 1
            if to < 0 or to >= len(self._rows):
                return TextFieldKeyResult(False, False)
            if self._goal < 0:
                self._goal = self._cell_of(row, self.field.cursor)
            self.field._move(self._offset_at(to, self._goal), extend)
            return TextFieldKeyResult(True, False)
        self._goal = -1
        # Cmd+Backspace / Cmd+Delete: to the start / end of the row, as
        # Cmd+Left / Right go; at it, the line break, as without Cmd.
        if line_jump and event.key == KEY_BACKSPACE:
            var start = self._rows[row].byte_start
            if start == self.field.cursor:
                return TextFieldKeyResult(True, self.field.backspace())
            return TextFieldKeyResult(True, self.field.delete_to(start))
        if line_jump and event.key == KEY_DELETE:
            var end = self._offset_at(row, 1 << 30)
            if end == self.field.cursor:
                return TextFieldKeyResult(True, self.field.delete_forward())
            return TextFieldKeyResult(True, self.field.delete_to(end))
        if event.key == KEY_HOME or (event.key == KEY_LEFT and line_jump):
            self.field._move(self._rows[row].byte_start, extend)
            return TextFieldKeyResult(True, False)
        if event.key == KEY_END or (event.key == KEY_RIGHT and line_jump):
            self.field._move(self._offset_at(row, 1 << 30), extend)
            return TextFieldKeyResult(True, False)
        if clipboard_chord(event) == CLIP_PASTE:
            var before = self.field.text
            self.insert(clipboard_paste())
            return TextFieldKeyResult(True, before != self.field.text)
        return self.field.handle_key(event)

    def handle_mouse(mut self, event: Event) -> Bool:
        """Clicks, drags and the wheel, in the coordinates of ``paint``."""
        if event.kind != EVENT_MOUSE or self._rect.is_empty():
            return False
        if self._dragging and not event.pressed:
            self._dragging = False
            return True
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed:
            return False
        if event.motion and not self._dragging:
            return False
        if not event.motion and not self._rect.contains(event.pos):
            return False
        self._layout(max(self._rect.width() - 1, 1))
        var row = max(0, min(self._top + event.pos.y - self._rect.a.y, len(self._rows) - 1))
        var offset = self._offset_at(row, max(0, event.pos.x - self._rect.a.x))
        self._goal = -1
        if event.motion:
            self.field.cursor = offset
            return True
        self._dragging = True
        var clicks = self._clicks.press(offset, 0, monotonic_ms())
        if clicks == 2:
            var word = word_range_at(self.field.text, offset)
            self.field.anchor = word[0]
            self.field.cursor = word[1]
        elif clicks >= 3:
            self.field.anchor = self._rows[row].byte_start
            self.field.cursor = self._rows[row].byte_end
        else:
            self.field._move(offset, (event.mods & MOD_SHIFT) != 0)
        return True

    # --- paint -----------------------------------------------------------

    def paint(
        mut self, mut canvas: Canvas, rect: Rect, focused: Bool,
        placeholder: String = String(""),
    ):
        """``placeholder`` is shown dimmed while the text is empty, the
        caret on its first cell. In the UI's font
        (``Canvas.begin_chrome``)."""
        var font = canvas.begin_chrome()
        self._paint(canvas, rect, focused, placeholder)
        canvas.font = font

    def _paint(
        mut self, mut canvas: Canvas, rect: Rect, focused: Bool,
        placeholder: String,
    ):
        self._rect = rect
        if rect.is_empty():
            return
        var attr = text_field_attr()
        var selected_attr = text_field_selected_attr()
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), attr)
        self._layout(max(rect.width() - 1, 1))
        var height = rect.height()
        var caret = self._row_of(self.field.cursor)
        self._top = min(self._top, caret)
        self._top = max(self._top, caret - height + 1)
        self._top = max(0, min(self._top, len(self._rows) - height))
        var selected = self.field._selection_range()
        if len(self.field.text.as_bytes()) == 0 and len(placeholder.as_bytes()) > 0:
            _ = painter.put_text(
                canvas, rect.a, placeholder, Attr(DARK_GRAY, attr.bg),
            )
        for screen_row in range(min(height, len(self._rows) - self._top)):
            ref row = self._rows[self._top + screen_row]
            var y = rect.a.y + screen_row
            _ = painter.put_text(
                canvas, Point(rect.a.x, y),
                byte_slice(self.field.text, row.byte_start, row.byte_end), attr,
            )
            var lo = max(selected[0], row.byte_start)
            var hi = min(selected[1], row.byte_end)
            if lo < hi:
                var from_cell = cells_between(self.field.text, row.byte_start, lo)
                for x in range(from_cell, from_cell + cells_between(self.field.text, lo, hi)):
                    painter.set_attr(canvas, rect.a.x + x, y, selected_attr)
        if focused:
            var x = rect.a.x + self._cell_of(caret, self.field.cursor)
            var y = rect.a.y + caret - self._top
            if x < rect.b.x:
                var under = canvas.get(x, y)
                var glyph = under.glyph if under.width > 0 else String(" ")
                paint_input_caret(canvas, painter, x, y, glyph)
