"""Interactive three-way merge modal.

Opened by ``Desktop.process_external_changes`` when a file changed on
disk while the buffer was dirty *and* the auto 3-way merge
(``diff3_regions``) produced at least one genuine conflict. The view
shows the merged document — auto-merged "stable" runs as plain text and
each conflict inline as a LOCAL block + DISK block + an action bar:

    [◀ Local]  [Disk ▶]  [Both]  [Edit]

Picking ``Local``/``Disk``/``Both`` resolves that hunk; ``Edit`` drops
into a small inline editor seeded from the current choice so the user
can hand-craft the resolution. When every conflict is resolved, Apply
assembles the result, writes it into the editor buffer, and saves to
disk in one step (the host does the buffer swap + save).

It's an in-grid modal — modeled on ``ConfirmDialog`` — painted into the
Desktop ``Canvas`` and routed through ``Desktop.handle_event``, so it
works identically under the terminal and native-macOS frontends with no
frontend-specific code. The text between conflicts is already merged —
it keeps the changes only one side made — so resolving every conflict
to ``Disk`` still keeps your non-conflicting edits, and every conflict
to ``Local`` still takes the disk's non-conflicting changes.
"""

from .buttons import (
    BUTTON_FIRED, BUTTON_NONE,
    ShadowButton, paint_shadow_button,
)
from .canvas import Canvas, paint_drop_shadow
from .painter import Painter
from .colors import (
    Attr, BLACK, BLUE, CYAN, GREEN, LIGHT_GRAY, WHITE, YELLOW,
)
from .diff import MergeRegion
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DOWN, KEY_END, KEY_ENTER,
    KEY_ESC, KEY_HOME, KEY_LEFT, KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_TAB,
    KEY_UP, MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT,
    MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .file_io import basename
from .geometry import Point, Rect, center_in
from .scrollbar import ScrollBarArea
from .string_utils import (
    display_columns, is_printable_text_key, previous_codepoint_start,
    utf8_codepoint_size,
)
from .view import FocusGroup
from .window import close_button_clicked, paint_close_button


# --- per-conflict resolution choice -------------------------------------

comptime CHOICE_NONE  = 0
comptime CHOICE_LOCAL = 1
comptime CHOICE_DISK  = 2
comptime CHOICE_BOTH  = 3
comptime CHOICE_EDIT  = 4


@fieldwise_init
struct ConflictState(Copyable, Movable):
    """Resolution state for one CONFLICT region (parallel to the
    conflict subsequence of ``MergeView.regions``). ``edited_lines`` is
    only meaningful when ``choice == CHOICE_EDIT``."""
    var choice: Int
    var edited_lines: List[String]


# --- bottom-bar focus slots ---------------------------------------------

comptime _SLOT_APPLY  = 0
comptime _SLOT_CANCEL = 1

comptime _APPLY_LABEL  = String(" Apply ")
comptime _CANCEL_LABEL = String(" Cancel ")


# --- virtual render rows ------------------------------------------------
# The merged document is flattened into a geometry-independent list of
# RenderRows; paint maps a scroll window of them onto screen rows, and
# handle_mouse re-derives the same list to hit-test the action bars.

comptime _ROW_TEXT      = 0   # stable / agreed line
comptime _ROW_HEADER    = 1   # "── Conflict N/M ──"
comptime _ROW_LABEL     = 2   # "LOCAL (your edits):" / "ON DISK:"
comptime _ROW_LOCAL     = 3   # one of the local lines
comptime _ROW_DISK      = 4   # one of the disk lines
comptime _ROW_EDIT      = 5   # one editable line (choice == CHOICE_EDIT)
comptime _ROW_ACTIONBAR = 6   # the [◀ Local] [Disk ▶] [Both] [Edit] row


@fieldwise_init
struct RenderRow(Copyable, Movable):
    var kind: Int
    var text: String
    var ordinal: Int    # conflict ordinal for conflict-related rows, else -1
    var line_index: Int   # ROW_EDIT: index into edited_lines (for the caret), else -1


@fieldwise_init
struct _Span(Copyable, Movable):
    """A horizontal click target on the action bar."""
    var x0: Int
    var x1: Int
    var action: Int   # CHOICE_LOCAL / CHOICE_DISK / CHOICE_BOTH / CHOICE_EDIT


comptime _BUTTON_LOCAL = String("[◀ Local]")
comptime _BUTTON_DISK  = String("[Disk ▶]")
comptime _BUTTON_BOTH  = String("[Both]")
comptime _BUTTON_EDIT  = String("[Edit]")
comptime _BUTTON_GAP   = 2


struct MergeView(Movable):
    """Modal three-way merge resolver. Single-instance on ``Desktop``;
    ``open`` re-arms it from a fresh set of regions, ``close`` clears it.

    Persistent ``ShadowButton``s for the bottom Apply/Cancel bar (their
    press latch must survive across paints — same reason as
    ``ConfirmDialog``). The per-hunk action bar is hand-rolled bracketed
    text hit-tested against recomputed spans, because there's an
    arbitrary number of conflicts and a fixed button widget per hunk
    wouldn't fit a virtualized, scrolling list.
    """
    var active: Bool
    var done: Bool
    """All conflicts resolved and the user pressed Apply — the host
    reads ``resolved_text`` then calls ``close``."""
    var cancelled: Bool
    """User backed out (Esc / close button / Cancel) — host discards."""
    var regions: List[MergeRegion]
    var states: List[ConflictState]
    """One entry per CONFLICT region, in conflict order."""
    var _rows_cache: List[RenderRow]
    """Cached output of ``_build_rows``; rebuilt only when ``_rows_dirty``."""
    var _rows_dirty: Bool
    var conflict_count: Int
    var current: Int
    """Which conflict (0-based ordinal) the keyboard actions target."""
    var scroll: Int
    var _bar: ScrollBarArea
    var edit_mode: Bool
    var edit_row: Int
    var edit_col: Int
    """Byte offset of the caret within the current edited line."""
    var target_index: Int
    """Window index the host seeded at open() — re-validated on Apply."""
    var file_path: String
    var _apply_button: ShadowButton
    var _cancel_button: ShadowButton
    var _focus: FocusGroup

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.active = False
        self.done = False
        self.cancelled = False
        self.regions = List[MergeRegion]()
        self.states = List[ConflictState]()
        self._rows_cache = List[RenderRow]()
        self._rows_dirty = True
        self.conflict_count = 0
        self.current = 0
        self.scroll = 0
        self._bar = ScrollBarArea()
        self.edit_mode = False
        self.edit_row = 0
        self.edit_col = 0
        self.target_index = -1
        self.file_path = String("")
        self._apply_button = ShadowButton(_APPLY_LABEL, 0, 0)
        self._cancel_button = ShadowButton(_CANCEL_LABEL, 0, 0)
        self._focus = FocusGroup(2)

    def open(
        mut self,
        var regions: List[MergeRegion],
        target_index: Int,
        var file_path: String,
    ):
        self.conflict_count = 0
        var states = List[ConflictState]()
        for ref region in regions:
            if region.is_conflict():
                self.conflict_count += 1
                states.append(ConflictState(CHOICE_NONE, List[String]()))
        self.regions = regions^
        self.states = states^
        self._rows_dirty = True
        self.file_path = file_path^
        self.target_index = target_index
        self.active = True
        self.done = False
        self.cancelled = False
        self.current = 0
        self.scroll = 0
        self.edit_mode = False
        self.edit_row = 0
        self.edit_col = 0
        self._focus.focus_force(_SLOT_APPLY)
        self._apply_button.reset_press()
        self._cancel_button.reset_press()

    def close(mut self):
        self.active = False
        self.done = False
        self.cancelled = False
        self.regions = List[MergeRegion]()
        self.states = List[ConflictState]()
        # One row per line of the merged file: don't hold it until the
        # next merge.
        self._rows_cache = List[RenderRow]()
        self._rows_dirty = True
        self.conflict_count = 0
        self.current = 0
        self.scroll = 0
        self.edit_mode = False
        self.file_path = String("")
        self.target_index = -1

    # --- resolution ------------------------------------------------------

    def _first_unresolved(self) -> Int:
        for state_index in range(len(self.states)):
            if self.states[state_index].choice == CHOICE_NONE:
                return state_index
        return -1

    # --- native host (macOS-style UI) ------------------------------------

    def native_choose(mut self, conflict_index: Int, choice: Int, var edited: List[String]):
        """Resolve conflict ``conflict_index``: ``CHOICE_LOCAL`` / ``_DISK`` / ``_BOTH``,
        or ``CHOICE_EDIT`` with the edited lines (set directly — the grid's
        ``_set_choice`` would open its in-grid line editor)."""
        if conflict_index < 0 or conflict_index >= len(self.states):
            return
        self.states[conflict_index].choice = choice
        if choice == CHOICE_EDIT:
            self.states[conflict_index].edited_lines = edited^
        self.current = conflict_index
        self._rows_dirty = True

    def native_first_unresolved(self) -> Int:
        """The first conflict without a choice, or -1 when all have one."""
        return self._first_unresolved()

    def _try_apply(mut self):
        """Finish when every conflict is resolved; otherwise move to the
        first one that isn't."""
        var first = self._first_unresolved()
        if first < 0:
            self.done = True
        else:
            self.current = first

    def _choice_lines(self, region_index: Int, conflict_index: Int) -> List[String]:
        """The lines conflict ``conflict_index`` (region ``region_index``) resolves to under its
        current choice. Unpicked resolves like LOCAL."""
        var choice = self.states[conflict_index].choice
        if choice == CHOICE_EDIT:
            return self.states[conflict_index].edited_lines.copy()
        guard case .conflict(ref ours, ref theirs, _) = self.regions[region_index] else:
            return List[String]()
        if choice == CHOICE_DISK:
            return theirs.copy()
        var out = ours.copy()
        if choice == CHOICE_BOTH:
            out.extend(theirs.copy())
        return out^

    def resolved_text(self) -> String:
        """Assemble the merged buffer text from the stable runs and each
        conflict's chosen resolution. Joined with ``\\n`` so the host can
        feed it straight to ``TextBuffer(...)``."""
        var out = List[String]()
        var conflict_index = 0
        for region_index in range(len(self.regions)):
            match self.regions[region_index]:
                case .stable(ref lines):
                    out.extend(lines.copy())
                case .conflict(_, _, _):
                    out.extend(self._choice_lines(region_index, conflict_index))
                    conflict_index += 1
        var text = String("\n").join(out)
        return text^

    # --- virtual layout --------------------------------------------------

    def _ensure_rows(mut self):
        """Refresh ``_rows_cache`` from ``_build_rows`` only when one of its
        inputs (regions / states / conflict_count) changed. Navigation, edit
        cursor, and scroll do not invalidate it."""
        if self._rows_dirty:
            self._rows_cache = self._build_rows()
            self._rows_dirty = False

    def _build_rows(self) -> List[RenderRow]:
        var rows = List[RenderRow]()
        var conflict_index = 0
        for region_index in range(len(self.regions)):
            match self.regions[region_index]:
                case .stable(ref lines):
                    for ref line in lines:
                        rows.append(RenderRow(_ROW_TEXT, line, -1, -1))
                case .conflict(ref ours, ref theirs, _):
                    var st_choice = self.states[conflict_index].choice
                    var header = String("── Conflict ") + String(conflict_index + 1) \
                        + String("/") + String(self.conflict_count) + String(" ──")
                    if st_choice != CHOICE_NONE:
                        header += String("  ✓")
                    rows.append(RenderRow(_ROW_HEADER, header^, conflict_index, -1))
                    if st_choice == CHOICE_EDIT:
                        ref ed = self.states[conflict_index].edited_lines
                        if len(ed) == 0:
                            rows.append(RenderRow(_ROW_EDIT, String(""), conflict_index, 0))
                        else:
                            for edited_index in range(len(ed)):
                                rows.append(RenderRow(_ROW_EDIT, ed[edited_index], conflict_index, edited_index))
                    else:
                        rows.append(RenderRow(
                            _ROW_LABEL, String("LOCAL (your edits):"), conflict_index, -1))
                        for ref our_line in ours:
                            rows.append(RenderRow(_ROW_LOCAL, our_line, conflict_index, -1))
                        rows.append(RenderRow(_ROW_LABEL, String("ON DISK:"), conflict_index, -1))
                        for ref their_line in theirs:
                            rows.append(RenderRow(_ROW_DISK, their_line, conflict_index, -1))
                    rows.append(RenderRow(_ROW_ACTIONBAR, String(""), conflict_index, -1))
                    conflict_index += 1
        return rows^

    def _action_spans(self, content_x: Int) -> List[_Span]:
        var spans = List[_Span]()
        var x = content_x
        var width = display_columns(_BUTTON_LOCAL)
        spans.append(_Span(x, x + width, CHOICE_LOCAL)); x += width + _BUTTON_GAP
        width = display_columns(_BUTTON_DISK)
        spans.append(_Span(x, x + width, CHOICE_DISK)); x += width + _BUTTON_GAP
        width = display_columns(_BUTTON_BOTH)
        spans.append(_Span(x, x + width, CHOICE_BOTH)); x += width + _BUTTON_GAP
        width = display_columns(_BUTTON_EDIT)
        spans.append(_Span(x, x + width, CHOICE_EDIT)); x += width + _BUTTON_GAP
        return spans^

    def _header_vrow_of(self, rows: List[RenderRow], ordinal: Int) -> Int:
        """Virtual-row index of the header for conflict ``ordinal``."""
        for row_index in range(len(rows)):
            if rows[row_index].kind == _ROW_HEADER and rows[row_index].ordinal == ordinal:
                return row_index
        return -1

    def _layout(self, container_bounds: Rect) -> Rect:
        var width = max(30, min(100, container_bounds.b.x - 4))
        var height = max(10, min(40, container_bounds.b.y - 4))
        return center_in(container_bounds, width, height)

    def _content_rect(self, rect: Rect) -> Rect:
        # Box border (1) + title row (1) at top; status row + button row
        # + button shadow + bottom border (4) at the bottom.
        return Rect(
            rect.a.x + 2, rect.a.y + 2,
            rect.b.x - 2, rect.b.y - 4,
        )

    def _clamp_scroll(mut self, total: Int, visible: Int):
        var max_scroll = total - visible
        if max_scroll < 0:
            max_scroll = 0
        if self.scroll > max_scroll:
            self.scroll = max_scroll
        if self.scroll < 0:
            self.scroll = 0

    def _ensure_current_visible(mut self, container_bounds: Rect):
        var content = self._content_rect(self._layout(container_bounds))
        var visible = content.height()
        if visible < 1:
            return
        self._ensure_rows()
        var header_row = self._header_vrow_of(self._rows_cache, self.current)
        var row_count = len(self._rows_cache)
        if header_row < 0:
            return
        if header_row < self.scroll:
            self.scroll = header_row
        elif header_row >= self.scroll + visible:
            self.scroll = header_row - visible + 1
        self._clamp_scroll(row_count, visible)

    # --- paint -----------------------------------------------------------

    def paint(mut self, mut canvas: Canvas, container_bounds: Rect):
        if not self.active:
            return
        var body = Attr(BLACK, LIGHT_GRAY)
        var rect = self._layout(container_bounds)
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), body)
        painter.draw_box(canvas, rect, body, False)
        paint_close_button(canvas, Point(rect.a.x, rect.a.y), body)
        var title = String("  Merge: ") + basename(self.file_path)
        _ = painter.put_text(canvas, Point(rect.a.x + 4, rect.a.y), title, body)

        var content = self._content_rect(rect)
        var visible = content.height()
        var content_x = content.a.x
        self._ensure_rows()
        self._clamp_scroll(len(self._rows_cache), visible)
        ref rows = self._rows_cache

        var cp = Painter(content)
        for visible_row in range(visible):
            var visual_row = self.scroll + visible_row
            if visual_row >= len(rows):
                break
            ref row = rows[visual_row]
            var y = content.a.y + visible_row
            var is_current = row.ordinal == self.current and row.ordinal >= 0
            if row.kind == _ROW_TEXT:
                _ = cp.put_text(canvas, Point(content_x, y), row.text,
                    Attr(BLACK, LIGHT_GRAY))
            elif row.kind == _ROW_HEADER:
                var header_attr = Attr(WHITE, BLUE) if is_current else Attr(BLUE, LIGHT_GRAY)
                cp.fill(canvas, Rect(content.a.x, y, content.b.x, y + 1),
                    String(" "), header_attr)
                _ = cp.put_text(canvas, Point(content_x, y), row.text, header_attr)
            elif row.kind == _ROW_LABEL:
                _ = cp.put_text(canvas, Point(content_x, y), row.text,
                    Attr(BLACK, LIGHT_GRAY, UInt8(1)))
            elif row.kind == _ROW_LOCAL:
                _ = cp.put_text(canvas, Point(content_x + 2, y), row.text,
                    Attr(WHITE, BLUE))
            elif row.kind == _ROW_DISK:
                _ = cp.put_text(canvas, Point(content_x + 2, y), row.text,
                    Attr(BLACK, GREEN))
            elif row.kind == _ROW_EDIT:
                _ = cp.put_text(canvas, Point(content_x + 2, y), row.text,
                    Attr(BLACK, CYAN))
                if self.edit_mode and is_current and row.line_index == self.edit_row:
                    var pre = row.text.as_bytes()[0:self.edit_col]
                    var caption_x = content_x + 2 + display_columns(
                        String(StringSpan(unsafe_from_utf8=pre)))
                    cp.set_attr(canvas, caption_x, y, Attr(CYAN, BLACK))
            elif row.kind == _ROW_ACTIONBAR:
                self._paint_action_bar(canvas, cp, content_x, y, row.ordinal)

        # The bar sits on the frame's right edge, as in Turbo Vision.
        self._bar.paint(
            canvas, Rect(rect.a.x + 1, content.a.y, rect.b.x, content.b.y),
            len(self._rows_cache), self.scroll, body,
        )
        self._paint_footer(canvas, painter, rect)

    def _paint_action_bar(
        self, mut canvas: Canvas, cp: Painter,
        content_x: Int, y: Int, ordinal: Int,
    ):
        var spans = self._action_spans(content_x + 2)
        var choice = self.states[ordinal].choice
        for span_index in range(len(spans)):
            var selection = choice == spans[span_index].action
            var attr = Attr(BLACK, YELLOW) if selection else Attr(BLACK, CYAN)
            # spans align with the four buttons by index; pick the constant
            # directly instead of building a 4-element List every row.
            var label = _BUTTON_LOCAL
            if span_index == 1:
                label = _BUTTON_DISK
            elif span_index == 2:
                label = _BUTTON_BOTH
            elif span_index == 3:
                label = _BUTTON_EDIT
            _ = cp.put_text(canvas, Point(spans[span_index].x0, y), label, attr)

    def _paint_footer(mut self, mut canvas: Canvas, painter: Painter, rect: Rect):
        var body = Attr(BLACK, LIGHT_GRAY)
        var resolved = 0
        for ref state in self.states:
            if state.choice != CHOICE_NONE:
                resolved += 1
        var status: String
        if self.edit_mode:
            status = String("editing — Esc to finish this hunk")
        else:
            status = String(resolved) + String("/") + String(self.conflict_count) \
                + String(" resolved · Tab move · L/D/B choose · E edit · Enter apply")
        var separator_y = rect.b.y - 4
        _ = painter.put_text(canvas, Point(rect.a.x + 2, separator_y), status, body)

        # Apply / Cancel buttons, centered, two rows from the bottom border.
        var by = rect.b.y - 3
        var apply_w = self._apply_button.total_width()
        var cancel_w = self._cancel_button.total_width()
        var gap = 2
        var total = apply_w + gap + cancel_w
        var button_x = rect.a.x + (rect.width() - total) // 2
        if button_x < rect.a.x + 2:
            button_x = rect.a.x + 2
        self._apply_button.move_to(button_x, by)
        self._cancel_button.move_to(button_x + apply_w + gap, by)
        self._focus.update(
            _SLOT_APPLY,
            Rect(button_x, by, button_x + self._apply_button.face_width(), by + 1))
        self._focus.update(
            _SLOT_CANCEL,
            Rect(button_x + apply_w + gap, by,
                 button_x + apply_w + gap + self._cancel_button.face_width(), by + 1))
        var apply_face: Attr
        var cancel_face: Attr
        if self._focus.is_focused(_SLOT_APPLY):
            apply_face = Attr(WHITE, BLUE)
            cancel_face = Attr(BLACK, GREEN)
        else:
            apply_face = Attr(BLACK, GREEN)
            cancel_face = Attr(WHITE, BLUE)
        paint_shadow_button(canvas, self._apply_button, apply_face, LIGHT_GRAY)
        paint_shadow_button(canvas, self._cancel_button, cancel_face, LIGHT_GRAY)

    # --- keyboard --------------------------------------------------------

    def _set_choice(mut self, action: Int):
        if self.conflict_count == 0:
            return
        if action == CHOICE_EDIT:
            self._enter_edit_mode()
            return
        self.states[self.current].choice = action
        self._rows_dirty = True

    def _enter_edit_mode(mut self):
        if self.conflict_count == 0:
            return
        var conflict_index = self.current
        var region_index = self._current_region_index()
        # Seed the editable lines from what the current choice resolves to.
        var seed = self._choice_lines(region_index, conflict_index)
        if len(seed) == 0:
            seed.append(String(""))
        self.states[conflict_index].edited_lines = seed^
        self.states[conflict_index].choice = CHOICE_EDIT
        self._rows_dirty = True
        self.edit_mode = True
        self.edit_row = 0
        self.edit_col = 0

    def _current_region_index(self) -> Int:
        var conflict_index = 0
        for region_index in range(len(self.regions)):
            if self.regions[region_index].is_conflict():
                if conflict_index == self.current:
                    return region_index
                conflict_index += 1
        return 0

    def handle_key(mut self, event: Event) -> Bool:
        if not self.active:
            return False
        if event.kind != EVENT_KEY:
            return True
        if self.edit_mode:
            self._edit_key(event)
            return True
        var key = event.key
        if key == KEY_ESC:
            self.cancelled = True
            return True
        if key == KEY_TAB:
            if self.conflict_count > 0:
                var backward = (event.mods & MOD_SHIFT) != 0
                if backward:
                    self.current = (self.current - 1 + self.conflict_count) \
                        % self.conflict_count
                else:
                    self.current = (self.current + 1) % self.conflict_count
            return True
        if key == KEY_UP:
            self.scroll = max(0, self.scroll - 1)
            return True
        if key == KEY_DOWN:
            self.scroll += 1
            return True
        if key == KEY_PAGEUP:
            self.scroll = max(0, self.scroll - 10)
            return True
        if key == KEY_PAGEDOWN:
            self.scroll += 10
            return True
        if key == KEY_ENTER:
            self._try_apply()
            return True
        # Letter shortcuts (raw codepoints; no char constants exist).
        if key == UInt32(0x6C) or key == UInt32(0x4C):       # l / L
            self._set_choice(CHOICE_LOCAL)
            return True
        if key == UInt32(0x64) or key == UInt32(0x44):       # d / D
            self._set_choice(CHOICE_DISK)
            return True
        if key == UInt32(0x62) or key == UInt32(0x42):       # b / B
            self._set_choice(CHOICE_BOTH)
            return True
        if key == UInt32(0x65) or key == UInt32(0x45):       # e / E
            self._set_choice(CHOICE_EDIT)
            return True
        return True

    def _edit_key(mut self, event: Event):
        var key = event.key
        var conflict_index = self.current
        if key == KEY_ESC:
            self.edit_mode = False
            return
        if key == KEY_LEFT:
            if self.edit_col > 0:
                self.edit_col = previous_codepoint_start(
                    self.states[conflict_index].edited_lines[self.edit_row], self.edit_col)
            return
        if key == KEY_RIGHT:
            var line = self.states[conflict_index].edited_lines[self.edit_row]
            if self.edit_col < len(line.as_bytes()):
                self.edit_col += utf8_codepoint_size(
                    Int(line.as_bytes()[self.edit_col]))
            return
        if key == KEY_UP:
            if self.edit_row > 0:
                self.edit_row -= 1
                self._clamp_edit_col()
            return
        if key == KEY_DOWN:
            if self.edit_row < len(self.states[conflict_index].edited_lines) - 1:
                self.edit_row += 1
                self._clamp_edit_col()
            return
        if key == KEY_HOME:
            self.edit_col = 0
            return
        if key == KEY_END:
            self.edit_col = len(self.states[conflict_index].edited_lines[self.edit_row].as_bytes())
            return
        if key == KEY_BACKSPACE:
            self._edit_backspace()
            return
        if key == KEY_ENTER:
            self._edit_split()
            return
        # Printable insert: the same range the editor and the dialog
        # input fields use — see ``is_printable_text_key``.
        if is_printable_text_key(key):
            if (event.mods & (MOD_CTRL | MOD_ALT | MOD_META)) != 0:
                return
            self._edit_insert(chr(Int(key)))

    def _clamp_edit_col(mut self):
        var bytes = self.states[self.current].edited_lines[self.edit_row].as_bytes()
        var length = len(bytes)
        if self.edit_col > length:
            self.edit_col = length
        if self.edit_col < 0:
            self.edit_col = 0
        # Vertical movement preserves a byte offset that was valid on the old
        # row; on a row with a multi-byte glyph it can land mid-codepoint, so
        # snap back off any continuation byte to the glyph's start.
        while self.edit_col > 0 and self.edit_col < length \
                and (Int(bytes[self.edit_col]) & 0xC0) == 0x80:
            self.edit_col -= 1

    def _edit_insert(mut self, text: String):
        var conflict_index = self.current
        var line = self.states[conflict_index].edited_lines[self.edit_row]
        var bytes = line.as_bytes()
        var head = String(StringSpan(unsafe_from_utf8=bytes[0:self.edit_col]))
        var tail = String(StringSpan(unsafe_from_utf8=bytes[self.edit_col:len(bytes)]))
        self.states[conflict_index].edited_lines[self.edit_row] = head + text + tail
        self.edit_col += len(text.as_bytes())
        self._patch_edit_row()

    def _patch_edit_row(mut self):
        """Carry an edit that stayed on one line into ``_rows_cache``:
        typing changes that one row's text, so the other rows (the whole
        file's lines) needn't be rebuilt per keystroke."""
        if self._rows_dirty:
            return
        var conflict_index = self.current
        for ref cached_row in self._rows_cache:
            if cached_row.kind == _ROW_EDIT \
                    and cached_row.ordinal == conflict_index \
                    and cached_row.line_index == self.edit_row:
                cached_row.text = \
                    self.states[conflict_index].edited_lines[self.edit_row]
                return
        self._rows_dirty = True

    def _edit_backspace(mut self):
        var conflict_index = self.current
        if self.edit_col > 0:
            var line = self.states[conflict_index].edited_lines[self.edit_row]
            var bytes = line.as_bytes()
            var start = previous_codepoint_start(line, self.edit_col)
            var head = String(StringSpan(unsafe_from_utf8=bytes[0:start]))
            var tail = String(StringSpan(unsafe_from_utf8=bytes[self.edit_col:len(bytes)]))
            self.states[conflict_index].edited_lines[self.edit_row] = head + tail
            self.edit_col = start
            self._patch_edit_row()
            return
        elif self.edit_row > 0:
            # Join with the previous line.
            var previous = self.states[conflict_index].edited_lines[self.edit_row - 1]
            var current = self.states[conflict_index].edited_lines[self.edit_row]
            self.edit_col = len(previous.as_bytes())
            self.states[conflict_index].edited_lines[self.edit_row - 1] = previous + current
            _ = self.states[conflict_index].edited_lines.pop(self.edit_row)
            self.edit_row -= 1
        self._rows_dirty = True

    def _edit_split(mut self):
        var conflict_index = self.current
        var line = self.states[conflict_index].edited_lines[self.edit_row]
        var bytes = line.as_bytes()
        var head = String(StringSpan(unsafe_from_utf8=bytes[0:self.edit_col]))
        var tail = String(StringSpan(unsafe_from_utf8=bytes[self.edit_col:len(bytes)]))
        self.states[conflict_index].edited_lines[self.edit_row] = head
        self.states[conflict_index].edited_lines.insert(self.edit_row + 1, tail)
        self.edit_row += 1
        self.edit_col = 0
        self._rows_dirty = True

    # --- mouse -----------------------------------------------------------

    def handle_mouse(mut self, event: Event, container_bounds: Rect) -> Bool:
        if not self.active:
            return False
        if event.kind != EVENT_MOUSE:
            return True
        var rect = self._layout(container_bounds)
        if close_button_clicked(rect, event):
            self.cancelled = True
            return True
        var bar_scroll = self._bar.handle_mouse(event)
        if bar_scroll >= 0:
            self.scroll = bar_scroll
            return True
        # Mouse wheel scrolls the merged document.
        if event.button == MOUSE_WHEEL_UP:
            self.scroll = max(0, self.scroll - 3)
            return True
        if event.button == MOUSE_WHEEL_DOWN:
            self.scroll += 3
            return True
        # Action-bar hit-testing (only on a real left press).
        if event.button == MOUSE_BUTTON_LEFT and event.pressed \
                and not event.motion and not self.edit_mode:
            var content = self._content_rect(rect)
            if content.contains(event.pos):
                self._ensure_rows()
                var visual_row = self.scroll + (event.pos.y - content.a.y)
                if 0 <= visual_row and visual_row < len(self._rows_cache):
                    # Snapshot what we need before any mut-self call so no ref
                    # into _rows_cache is held while it might be rebuilt.
                    var row_kind = self._rows_cache[visual_row].kind
                    var row_ordinal = self._rows_cache[visual_row].ordinal
                    if row_kind == _ROW_ACTIONBAR:
                        var spans = self._action_spans(content.a.x + 2)
                        for ref span in spans:
                            if span.x0 <= event.pos.x \
                                    and event.pos.x < span.x1:
                                self.current = row_ordinal
                                self._set_choice(span.action)
                                return True
                    elif row_ordinal >= 0:
                        # Click anywhere in a conflict block selects it.
                        self.current = row_ordinal
                        return True
        # Bottom Apply / Cancel buttons.
        _ = self._focus.handle_click(event)
        var s = self._apply_button.handle_mouse(event)
        if s != BUTTON_NONE:
            if s == BUTTON_FIRED:
                self._try_apply()
            return True
        s = self._cancel_button.handle_mouse(event)
        if s != BUTTON_NONE:
            if s == BUTTON_FIRED:
                self.cancelled = True
            return True
        return True
