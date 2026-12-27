"""Single-line text-field model + handler shared by every dialog with
an editable input strip (``Prompt``, ``QuickOpen``, ``SaveAsDialog``,
``SymbolPick``, ``DocPick``, ``ProjectFind``, ``FindSymbol``,
the ``LocalChanges`` commit overlay, the debug pane's ``>>>`` console
line, and every declarative dialog's text fields via ``GridForm``).

``TextField`` owns the text, cursor (byte offset), and selection
anchor for one input strip. It implements editor-style cursor
movement so a dialog field behaves like a tiny one-line editor:

* Left/Right arrow walks one codepoint; Ctrl/Alt+Left/Right walks
  one word (``\\w`` clusters, same class as the editor).
* Home/End jumps to the start/end of the field.
* Shift+<any movement> extends the selection.
* Backspace / Delete remove the selection if any, else one char;
  with Ctrl/Alt, one word (to where Ctrl/Alt+Left/Right go); with
  Cmd, the rest of the line in that direction.
* Cmd+A / Ctrl+A selects all the field's text.
* Ctrl+C copies the selection (or the whole field when nothing is
  selected) to the system clipboard.
* Ctrl+X copies the selection then deletes it; with no selection,
  copies + clears the whole field.
* Ctrl+V pastes (replacing the selection if any). Paste payload is
  filtered to printable bytes — single-line semantics.
* Mouse click positions the cursor at the clicked cell; drag
  extends the selection.

The ``handle_key`` entrypoint returns a ``TextFieldKeyResult`` so
the caller can branch on consumed-vs-changed without re-checking
the keystroke (existing pickers gate their refilter on ``changed``).
"""

from std.collections.list import List

from .canvas import Canvas
from .painter import Painter
from .cell import Cell
from .clipboard import (
    CLIP_COPY, CLIP_CUT, CLIP_PASTE, CLIP_SELECT_ALL, clipboard_chord,
    clipboard_copy, clipboard_paste,
)
from .colors import Attr, BLACK, BLUE, CARET_BG, CARET_FG, CYAN, WHITE


# Standard single-line input style, shared by every dialog. Cyan bg
# is the "this is an input field" marker that pops against both the
# light-gray and blue dialog bodies used elsewhere in the codebase.
# Exposed via free fns so callers that need to color an adjacent
# label or rebuild a bordered strip can match the field color
# without re-hardcoding the constants.

def text_field_attr() -> Attr:
    return Attr(BLACK, CYAN)

def text_field_selected_attr() -> Attr:
    return Attr(WHITE, BLUE)


def paint_input_caret(
    mut canvas: Canvas, painter: Painter, x: Int, y: Int, glyph: String,
):
    """A text input's caret block at ``(x, y)`` over ``glyph``: the editor's
    — the theme's caret colors, hidden in the dark half of a blink
    (``Canvas.caret_on``)."""
    if canvas.caret_on:
        painter.set(canvas, x, y, Cell(glyph, Attr(CARET_FG, CARET_BG), 1))
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_BACKSPACE, KEY_DELETE, KEY_END,
    KEY_HOME, KEY_LEFT, KEY_RIGHT, MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT,
    ClickCycle, MOUSE_BUTTON_LEFT,
)
from .posix import monotonic_ms
from .geometry import Point, Rect
from .string_utils import (
    is_printable_text_key, leading_indent_bytes, next_token_end,
    previous_codepoint_start, previous_token_start, text_cells, utf8_byte_of_cell,
    utf8_cell_of_byte, utf8_step_forward, word_range_at,
)


from .terminal import beep


# How long a typing run can pause before the next keystroke starts a
# fresh undo group. Matches the editor's debounce so single-line input
# undo grouping feels the same as multi-line. Non-typing mutations
# (backspace, paste, cut, delete-forward) always break the run, so this
# only applies to consecutive printable inserts.
comptime _TYPING_DEBOUNCE_MS = 800
# Cap on the per-field undo stack. Single-line inputs don't accumulate
# state the way an editor buffer does, so a small ceiling is plenty.
comptime _UNDO_STACK_LIMIT = 200


@fieldwise_init
struct _Snapshot(ImplicitlyCopyable, Movable):
    """One reversible step of a ``TextField``. Captures the text and the
    caret / anchor so undo restores both content and selection."""
    var text: String
    var cursor: Int
    var anchor: Int


@fieldwise_init
struct TextFieldKeyResult(Copyable, Movable):
    """Outcome of ``TextField.handle_key``.

    ``consumed`` — True if the helper handled the event; the caller
    should ``return True`` from its own ``handle_key`` and skip its
    normal printable / backspace / arrow branches.

    ``changed`` — True if the field's text was mutated. Callers that
    derive state from the field (filter results, dirty markers,
    debouncers) should refresh on True; cursor-only events leave the
    field untouched and report False.
    """
    var consumed: Bool
    var changed: Bool


# --- TextField: the canonical single-line input model --------------------


struct TextField(Copyable, Movable):
    """One-line editable text + cursor + selection anchor.

    ``cursor`` and ``anchor`` are byte offsets within ``text``; they
    must always sit on UTF-8 codepoint boundaries. When ``cursor ==
    anchor`` the field has no selection.

    Construct with the default ``__init__`` (empty), then populate
    via ``set_text`` if you have a prefill. ``handle_key`` is the
    main entry; ``handle_mouse`` accepts a single-row ``input_rect``
    and positions the cursor at the clicked cell.
    """

    var text: String
    var cursor: Int       # byte offset of caret in text
    var anchor: Int       # byte offset of selection anchor
    var _drag: Bool       # True between mouse-down and mouse-up
    # Cell offset of the leftmost visible cell within ``text``. Only
    # nonzero when the text is wider than the strip and the cursor has
    # walked past what fits — see ``_ensure_visible``. Mutated by
    # ``paint`` (which knows the strip width) and by ``handle_mouse``
    # before translating a click coordinate, so clicks on the
    # currently-visible portion land on the right codepoint.
    var _scroll: Int
    # Linear undo / redo history. Snapshots are pushed *before* a
    # mutation so ``undo`` rewinds to the pre-edit state; a fresh
    # mutation after an undo clears ``_redo`` (standard linear model).
    # Consecutive printable inserts are coalesced into one snapshot
    # via ``_typing_active`` + ``_typing_last_ms`` so one Cmd+Z
    # rolls back a whole typed word rather than letter-by-letter.
    var _undo: List[_Snapshot]
    var _redo: List[_Snapshot]
    var _typing_active: Bool
    var _typing_last_ms: Int
    # Multi-click tracking for double-click-to-word / triple-click-to-all:
    # consecutive presses on one byte (the editor's cycle). During a multi-click drag, ``_double_click_active`` /
    # ``_triple_click_active`` flag which mode the drag-extend is anchored on so
    # the moving end snaps to word / line boundaries.
    var _clicks: ClickCycle
    var _double_click_active: Bool
    var _triple_click_active: Bool
    # Word range that anchored the most recent double-click. Drag-extend
    # in double-click mode unions the moving end's word with this anchor
    # range so dragging past whole words snaps to whole-word selections.
    var _double_click_anchor_start: Int
    var _double_click_anchor_end: Int

    def __init__(out self):
        self.text = String("")
        self.cursor = 0
        self.anchor = 0
        self._drag = False
        self._scroll = 0
        self._undo = List[_Snapshot]()
        self._redo = List[_Snapshot]()
        self._typing_active = False
        self._typing_last_ms = 0
        self._clicks = ClickCycle()
        self._double_click_active = False
        self._triple_click_active = False
        self._double_click_anchor_start = 0
        self._double_click_anchor_end = 0

    # --- programmatic mutation -----------------------------------------

    def set_text(mut self, var t: String):
        """Replace the text; place the cursor at the end and clear
        any selection. The most common pattern when seeding a field
        from a prefill — the user typically wants to keep typing
        from where the existing text leaves off.

        Undo history is dropped: a prefill is a fresh starting state,
        not an edit the user should be able to rewind through.
        """
        self.text = t^
        self.cursor = len(self.text.as_bytes())
        self.anchor = self.cursor
        self._drag = False
        # Reset scroll; ``paint`` will adjust on the next call once it
        # knows the strip width. Without the reset, a previous long
        # text's scroll offset could leave the new (possibly short)
        # text drawn off-screen until the cursor moves.
        self._scroll = 0
        self._undo = List[_Snapshot]()
        self._redo = List[_Snapshot]()
        self._typing_active = False
        self._typing_last_ms = 0

    def clear(mut self):
        self.text = String("")
        self.cursor = 0
        self.anchor = 0
        self._drag = False
        self._scroll = 0
        self._undo = List[_Snapshot]()
        self._redo = List[_Snapshot]()
        self._typing_active = False
        self._typing_last_ms = 0

    # --- undo / redo --------------------------------------------------

    def _snapshot(self) -> _Snapshot:
        return _Snapshot(self.text, self.cursor, self.anchor)

    def _push_undo(mut self):
        """Record the current state on the undo stack and clear redo.

        Call this *before* applying a mutation so ``undo`` rewinds to
        the pre-edit state. Any new edit invalidates the redo branch —
        standard linear-history model. Also breaks any typing run
        that was in flight; the printable-insert path explicitly
        re-arms the flag afterwards when it wants the new char to
        anchor a fresh group.
        """
        self._undo.append(self._snapshot())
        if len(self._undo) > _UNDO_STACK_LIMIT:
            _ = self._undo.pop(0)
        self._redo = List[_Snapshot]()
        self._typing_active = False

    def _restore(mut self, snap: _Snapshot):
        self.text = snap.text
        self.cursor = snap.cursor
        self.anchor = snap.anchor
        # Restoring lands on a saved state; the next keystroke should
        # start a fresh undo group rather than extend whatever ran
        # before.
        self._typing_active = False

    def undo(mut self) -> Bool:
        """Roll back the last mutation. Returns False when the stack
        is empty (no edits since ``set_text`` / construction)."""
        if len(self._undo) == 0:
            return False
        var snap = self._undo.pop()
        self._redo.append(self._snapshot())
        self._restore(snap)
        return True

    def redo(mut self) -> Bool:
        """Replay the most recently undone mutation. False when
        nothing to redo."""
        if len(self._redo) == 0:
            return False
        var snap = self._redo.pop()
        self._undo.append(self._snapshot())
        self._restore(snap)
        return True

    # --- selection -----------------------------------------------------

    def has_selection(self) -> Bool:
        return self.cursor != self.anchor

    def _selection_range(self) -> Tuple[Int, Int]:
        if self.cursor < self.anchor:
            return (self.cursor, self.anchor)
        return (self.anchor, self.cursor)

    def selection_text(self) -> String:
        if not self.has_selection():
            return String("")
        var selected = self._selection_range()
        var bytes = self.text.as_bytes()
        return String(StringSpan(unsafe_from_utf8=bytes[selected[0]:selected[1]]))

    def select_all(mut self):
        self.anchor = 0
        self.cursor = len(self.text.as_bytes())

    def delete_selection(mut self) -> Bool:
        """Delete the active selection (if any), collapsing the cursor
        to where the selection started. Returns True if anything was
        removed.

        Doesn't push undo by itself — callers wrap this in their own
        ``_push_undo`` so a single user action (Backspace,
        Cut, ``insert`` that replaces a selection, …) ends up as one
        undo step rather than two stacked entries.
        """
        if not self.has_selection():
            return False
        var selected = self._selection_range()
        self.text = _splice(self.text, selected[0], selected[1], String(""))
        self.cursor = selected[0]
        self.anchor = selected[0]
        return True

    # --- cursor movement ----------------------------------------------

    def _move(mut self, new_cursor: Int, extend: Bool):
        self.cursor = new_cursor
        if not extend:
            self.anchor = new_cursor

    def _step_left(mut self, extend: Bool):
        if not extend and self.has_selection():
            self._move(self._selection_range()[0], False)
            return
        self._move(previous_codepoint_start(self.text, self.cursor), extend)

    def _step_right(mut self, extend: Bool):
        if not extend and self.has_selection():
            self._move(self._selection_range()[1], False)
            return
        self._move(utf8_step_forward(self.text, self.cursor), extend)

    def _word_left(mut self, extend: Bool):
        self._move(previous_token_start(self.text, self.cursor), extend)

    def _word_right(mut self, extend: Bool):
        self._move(next_token_end(self.text, self.cursor), extend)

    def _home(mut self, extend: Bool):
        self._move(0, extend)

    def _end(mut self, extend: Bool):
        self._move(len(self.text.as_bytes()), extend)

    def _smart_home(mut self, extend: Bool):
        """Mirror the editor's Cmd+Left: jump to the first non-space
        column; if the cursor is already at or before that column,
        fall all the way to byte 0. Two presses from anywhere in the
        body land at the margin — same muscle memory as the editor."""
        var first_ns = leading_indent_bytes(self.text)
        var target = first_ns if self.cursor > first_ns else 0
        self._move(target, extend)

    # --- mutation ------------------------------------------------------

    def insert(mut self, text: String) -> Bool:
        """Insert ``text`` at the cursor (replacing the selection if any).
        Returns True if anything actually changed (text grew or a
        selection was deleted).

        Pushes one undo snapshot for the combined replace + insert so
        undo rolls back the whole operation in one step. The typing
        path is special-cased in ``handle_key`` and bypasses this
        snapshotting to coalesce consecutive keystrokes.
        """
        var had_selection = self.has_selection()
        var will_change = had_selection or len(text.as_bytes()) > 0
        if will_change:
            self._push_undo()
        if had_selection:
            _ = self.delete_selection()
        if len(text.as_bytes()) == 0:
            return had_selection
        self.text = _splice(self.text, self.cursor, self.cursor, text)
        self.cursor = self.cursor + len(text.as_bytes())
        self.anchor = self.cursor
        return True

    def backspace(mut self) -> Bool:
        if self.has_selection():
            self._push_undo()
            return self.delete_selection()
        if self.cursor == 0:
            return False
        self._push_undo()
        var previous = previous_codepoint_start(self.text, self.cursor)
        self.text = _splice(self.text, previous, self.cursor, String(""))
        self.cursor = previous
        self.anchor = previous
        return True

    def delete_forward(mut self) -> Bool:
        if self.has_selection():
            self._push_undo()
            return self.delete_selection()
        var length = len(self.text.as_bytes())
        if self.cursor >= length:
            return False
        self._push_undo()
        var next_position = utf8_step_forward(self.text, self.cursor)
        self.text = _splice(self.text, self.cursor, next_position, String(""))
        return True

    def delete_to(mut self, offset: Int) -> Bool:
        """Delete from the caret to byte ``offset``, on either side of it,
        as one undo step. A selection goes instead, as with Backspace."""
        if self.has_selection():
            self._push_undo()
            return self.delete_selection()
        var start = min(offset, self.cursor)
        var end = max(offset, self.cursor)
        if start == end:
            return False
        self._push_undo()
        self.text = _splice(self.text, start, end, String(""))
        self.cursor = start
        self.anchor = start
        return True

    def delete_word_backward(mut self) -> Bool:
        """Alt / Ctrl+Backspace: back to where Alt / Ctrl+Left goes."""
        return self.delete_to(previous_token_start(self.text, self.cursor))

    def delete_word_forward(mut self) -> Bool:
        """Alt / Ctrl+Delete: up to where Alt / Ctrl+Right goes."""
        return self.delete_to(next_token_end(self.text, self.cursor))

    # --- main key entrypoint ------------------------------------------

    def handle_key(mut self, event: Event) -> TextFieldKeyResult:
        """Apply ``event`` to this field. Returns
        ``(consumed, changed)``; ``consumed`` is True when the event
        was handled (caller should not run its own printable /
        backspace / arrow paths). ``changed`` is True when the
        field's text was mutated (caller should refilter / mark
        dirty)."""
        if event.kind != EVENT_KEY:
            return TextFieldKeyResult(False, False)
        var key = event.key
        var extend = (event.mods & MOD_SHIFT) != 0
        # Word-jump on Ctrl OR Alt — same convention as the editor
        # (``editor.handle_key`` line ~2229). macOS terminals deliver
        # Option+Arrow as KEY_LEFT/RIGHT + MOD_ALT; Linux/Windows
        # terminals deliver Ctrl+Arrow + MOD_CTRL.
        var word_jump = (event.mods & MOD_CTRL) != 0 \
            or (event.mods & MOD_ALT) != 0
        # Cmd+Left / Cmd+Right — line-level horizontal navigation
        # mirroring the editor. Same shared muscle memory: Cmd+Right
        # jumps to end of (single-line) text; Cmd+Left smart-homes
        # to the first non-space, or to byte 0 if already there.
        # Shift extends the selection. Cmd takes precedence over the
        # Ctrl/Alt word-jump fallback so MOD_CTRL+MOD_META (the editor
        # also accepts this combo) still picks the line-level path.
        var line_jump = (event.mods & MOD_META) != 0
        # --- cursor / selection movement ---
        if key == KEY_LEFT:
            if line_jump:
                self._smart_home(extend)
            elif word_jump:
                self._word_left(extend)
            else:
                self._step_left(extend)
            return TextFieldKeyResult(True, False)
        if key == KEY_RIGHT:
            if line_jump:
                self._end(extend)
            elif word_jump:
                self._word_right(extend)
            else:
                self._step_right(extend)
            return TextFieldKeyResult(True, False)
        if key == KEY_HOME:
            self._home(extend)
            return TextFieldKeyResult(True, False)
        if key == KEY_END:
            self._end(extend)
            return TextFieldKeyResult(True, False)
        # --- editing ---
        if key == KEY_BACKSPACE:
            if line_jump:
                return TextFieldKeyResult(True, self.delete_to(0))
            if word_jump:
                return TextFieldKeyResult(True, self.delete_word_backward())
            return TextFieldKeyResult(True, self.backspace())
        if key == KEY_DELETE:
            if line_jump:
                return TextFieldKeyResult(
                    True, self.delete_to(len(self.text.as_bytes())),
                )
            if word_jump:
                return TextFieldKeyResult(True, self.delete_word_forward())
            return TextFieldKeyResult(True, self.delete_forward())
        # --- clipboard / select-all ---
        # Chord recognition lives in clipboard.mojo so the editor and
        # this field can't drift on which keystrokes count.
        var chord = clipboard_chord(event)
        if chord == CLIP_SELECT_ALL:
            self.select_all()
            return TextFieldKeyResult(True, False)
        if chord == CLIP_COPY:
            if self.has_selection():
                clipboard_copy(self.selection_text())
            else:
                clipboard_copy(self.text)
            return TextFieldKeyResult(True, False)
        if chord == CLIP_CUT:
            if self.has_selection():
                clipboard_copy(self.selection_text())
                self._push_undo()
                _ = self.delete_selection()
                return TextFieldKeyResult(True, True)
            clipboard_copy(self.text)
            var had = len(self.text.as_bytes()) > 0
            if had:
                # Whole-field cut: snapshot before clearing so undo
                # restores the deleted text.
                self._push_undo()
                self.text = String("")
                self.cursor = 0
                self.anchor = 0
                self._scroll = 0
            return TextFieldKeyResult(True, had)
        if chord == CLIP_PASTE:
            var pasted = _sanitize_single_line(clipboard_paste())
            if len(pasted.as_bytes()) == 0:
                # Still consume the chord (a paste of pure whitespace
                # / control bytes shouldn't fall through to the
                # caller's printable branch and inject a literal V).
                return TextFieldKeyResult(True, False)
            # ``insert`` already snapshots once for the whole
            # replace-and-insert, so undo rolls back the full paste
            # in a single step.
            return TextFieldKeyResult(True, self.insert(pasted))
        # --- undo / redo ---
        # Cmd+Z / Ctrl+Z = undo; Cmd+Shift+Z or Cmd+Y / Ctrl+Y = redo.
        # Both modifier families work so the binding matches whatever
        # the host's editor accepts (the editor binds these on
        # MOD_META; Linux/Windows users typing with MOD_CTRL get the
        # same affordance inside dialog fields).
        var chord_mod = (event.mods & (MOD_CTRL | MOD_META)) != 0
        var is_shift = (event.mods & MOD_SHIFT) != 0
        if chord_mod and key == UInt32(ord("z")):
            if is_shift:
                return TextFieldKeyResult(True, self.redo())
            return TextFieldKeyResult(True, self.undo())
        if chord_mod and not is_shift and key == UInt32(ord("y")):
            return TextFieldKeyResult(True, self.redo())
        # Any chord modifier (Ctrl / Cmd / Alt) reaching this point
        # means the keystroke wasn't a clipboard / select-all / undo
        # chord and isn't editing the field. Modal text fields are
        # leaf input handlers — there's no global hotkey table behind
        # them, so falling through to the printable-insert branch
        # below would smuggle the letter into the buffer (Cmd+B
        # inserting ``b``). Consume the event instead; beep on
        # Ctrl/Cmd so the user knows the chord wasn't bound. Alt is
        # silently swallowed because some terminals deliver
        # ``MOD_ALT`` for Option-as-Meta and Unicode-compose dead
        # keys, where beeping on every press would be obnoxious.
        if (event.mods & (MOD_CTRL | MOD_META)) != 0:
            beep()
            return TextFieldKeyResult(True, False)
        if (event.mods & MOD_ALT) != 0:
            return TextFieldKeyResult(True, False)
        # Printable text: insert at cursor. The range is the editor's —
        # see ``is_printable_text_key`` — not ASCII-only, which is what
        # this branch used to test. An ``ö`` arrives as codepoint 0xF6
        # from both frontends, failed the ASCII gate, fell out of
        # ``handle_key`` unconsumed, and was swallowed by the caller: no
        # character, no beep. Every dialog input strip in the app is one
        # of these fields, so that was every non-ASCII letter in Find in
        # Project, Save As, Go to Line, Settings, all of them.
        #
        # Coalesce consecutive presses into one undo group so Cmd+Z
        # rolls back a whole typed word rather than one character at a
        # time. A selection replacement or a paused-then-resumed run
        # breaks the group: the user expects undo to stop at those
        # natural boundaries.
        if is_printable_text_key(key):
            var now = monotonic_ms()
            var in_run = self._typing_active \
                and now - self._typing_last_ms <= _TYPING_DEBOUNCE_MS \
                and not self.has_selection()
            var ch = chr(Int(key))
            var changed: Bool
            if in_run:
                # Bypass ``insert`` entirely so we don't push a per-key
                # snapshot. The first key in the run already snapshotted.
                self.text = _splice(self.text, self.cursor, self.cursor, ch)
                self.cursor = self.cursor + len(ch.as_bytes())
                self.anchor = self.cursor
                changed = True
            else:
                # First key of a (potentially) new run: ``insert``
                # pushes one snapshot covering this key — and the
                # selection-delete if any.
                changed = self.insert(ch)
            self._typing_active = True
            self._typing_last_ms = now
            return TextFieldKeyResult(True, changed)
        return TextFieldKeyResult(False, False)

    # --- mouse --------------------------------------------------------

    def handle_mouse(
        mut self, event: Event, input_rect: Rect,
    ) -> Bool:
        """Position the cursor for a click inside ``input_rect`` and
        run the drag / multi-click gestures on top of it. Returns True
        if the event was consumed (click landed in the strip, or a
        drag from a previous press is in progress).

        ``input_rect`` is the one-row strip where ``self.text`` is
        drawn, in screen coordinates. Cell-to-byte translation is
        UTF-8 aware so a click on a multi-byte glyph lands at the
        codepoint start.

        Multi-click cycle (matches the editor's): single click parks
        the cursor; second press within 500 ms at the same cell
        selects the surrounding word; third selects the whole field.
        Holding the button after a double / triple snaps the moving
        end of the selection to whole-word / whole-field boundaries.
        """
        if event.kind != EVENT_MOUSE:
            return False
        if event.button != MOUSE_BUTTON_LEFT:
            # A wheel event etc. on the strip isn't ours to handle —
            # let the caller route it elsewhere.
            return False
        # Reconcile scroll with the strip width *before* translating a
        # click. If the field has been resized or the text mutated
        # since the last paint, ``_scroll`` may be stale; the
        # translation below adds it to the click cell, so correctness
        # depends on it matching what's actually drawn.
        self._ensure_visible(input_rect.b.x - input_rect.a.x)
        var inside = input_rect.contains(event.pos)
        if event.pressed and not event.motion:
            # Press outside the strip: not our event. Press inside:
            # park the cursor and (if appropriate) bump the click
            # counter for word / line selection.
            if not inside:
                return False
            var byte = self._byte_at_x(event.pos.x - input_rect.a.x)
            var clicks = self._clicks.press(byte, 0, monotonic_ms())
            self._drag = True
            self._double_click_active = False
            self._triple_click_active = False
            if clicks == 2:
                # Word select: anchor the surrounding word range so a
                # following drag snaps to whole-word boundaries.
                var word_range = word_range_at(self.text, byte)
                self._double_click_active = True
                self._double_click_anchor_start = word_range[0]
                self._double_click_anchor_end = word_range[1]
                self.anchor = word_range[0]
                self.cursor = word_range[1]
            elif clicks == 3:
                # Whole-field select.
                self._triple_click_active = True
                self.anchor = 0
                self.cursor = len(self.text.as_bytes())
            else:
                self.cursor = byte
                self.anchor = byte
            return True
        if event.motion and self._drag:
            # Drag extends the selection; clamp to the field bounds.
            var x = event.pos.x - input_rect.a.x
            if x < 0:
                x = 0
            var byte = self._byte_at_x(x)
            if self._triple_click_active:
                # Whole-field gesture: nothing to extend, the whole
                # field is already selected.
                pass
            elif self._double_click_active:
                # Snap to word boundaries unioned with the anchor word.
                var word_range = word_range_at(self.text, byte)
                var lo = word_range[0]
                var hi = word_range[1]
                if self._double_click_anchor_start < lo:
                    lo = self._double_click_anchor_start
                if self._double_click_anchor_end > hi:
                    hi = self._double_click_anchor_end
                # Direction follows the drag: cursor on the moving end.
                if byte >= self._double_click_anchor_end:
                    self.anchor = lo
                    self.cursor = hi
                else:
                    self.anchor = hi
                    self.cursor = lo
            else:
                self.cursor = byte
            return True
        if not event.pressed and self._drag:
            self._drag = False
            return True
        return False

    def _byte_at_x(self, cell_x: Int) -> Int:
        """Translate a cell offset within the strip to a byte offset
        in ``self.text``, accounting for ``_scroll`` (the cell at
        strip column 0 is text cell ``_scroll``). Past-text cells map
        to ``len(text)`` so a click well past the last character
        parks the cursor at the end. Caller must have called
        ``_ensure_visible`` first so ``_scroll`` matches the strip
        width."""
        var local_x = cell_x
        if local_x < 0:
            local_x = 0
        return utf8_byte_of_cell(self.text, self._scroll + local_x)

    # --- rendering helpers --------------------------------------------

    def cursor_cell(self) -> Int:
        """Cell column of the cursor relative to the start of
        ``self.text``."""
        return utf8_cell_of_byte(self.text, self.cursor)

    def _ensure_visible(mut self, width: Int):
        """Adjust ``_scroll`` so that the cursor sits within the
        ``width``-cell visible window. Also pulls scroll back to the
        left when shrinking text would otherwise leave empty cells at
        the right end of the strip — we'd rather show leading text
        than blanks. ``width`` is the cell width of the strip
        (``rect.b.x - rect.a.x``)."""
        if width <= 0:
            self._scroll = 0
            return
        var c = self.cursor_cell()
        if c < self._scroll:
            self._scroll = c
        elif c >= self._scroll + width:
            self._scroll = c - width + 1
        # If text + caret-cell don't fill the window, slide left so we
        # show as much leading text as possible.
        var n_cells = text_cells(self.text)
        var max_useful = n_cells + 1 - width
        if max_useful < 0:
            max_useful = 0
        if self._scroll > max_useful:
            self._scroll = max_useful
        if self._scroll < 0:
            self._scroll = 0

    def paint(
        mut self, mut canvas: Canvas, rect: Rect, focused: Bool,
    ):
        """Render ``self.text`` into ``rect`` (one row) using the
        standard input-field colors: cyan background, white-on-blue
        selection. The cursor cell is the editor's caret block
        (``paint_input_caret``) when ``focused`` is True.

        ``rect`` is the strip the text occupies — typically one row
        tall. Painting clips at ``rect.b.x`` so the field never
        bleeds past the dialog frame. For a one-line strip
        ``rect.b.y - rect.a.y`` is 1; the helper renders only the
        first row regardless.

        When the text is wider than the strip the field scrolls
        horizontally so the caret stays visible — see
        ``_ensure_visible``. Takes ``mut self`` to update the scroll
        offset.

        Every dialog with an editable input strip routes through this
        method so the cyan-field idiom is consistent across the app. In
        the UI's font (``Canvas.begin_chrome``).
        """
        var font = canvas.begin_chrome()
        self._paint(canvas, rect, focused)
        canvas.font = font

    def _paint(mut self, mut canvas: Canvas, rect: Rect, focused: Bool):
        var attr = text_field_attr()
        var selected_attr = text_field_selected_attr()
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), attr)
        var width = rect.b.x - rect.a.x
        if width <= 0:
            return
        self._ensure_visible(width)
        # Render only the visible slice of text so a long string
        # doesn't spill UTF-8 past the strip — and so scroll > 0
        # actually shifts the visible characters left.
        var bytes = self.text.as_bytes()
        var start_byte = utf8_byte_of_cell(self.text, self._scroll)
        if start_byte < len(bytes):
            var visible = String(
                StringSpan(unsafe_from_utf8=bytes[start_byte:])
            )
            _ = painter.put_text(
                canvas, Point(rect.a.x, rect.a.y), visible, attr,
            )
        # Selection overlay: recolor the visible portion of the
        # selection without rewriting glyphs.
        if self.has_selection():
            var selected = self._selection_range()
            var start_cell = utf8_cell_of_byte(self.text, selected[0])
            var end_cell = utf8_cell_of_byte(self.text, selected[1])
            var x = rect.a.x + start_cell - self._scroll
            var stop = rect.a.x + end_cell - self._scroll
            if x < rect.a.x:
                x = rect.a.x
            if stop > rect.b.x:
                stop = rect.b.x
            while x < stop:
                painter.set_attr(canvas, x, rect.a.y, selected_attr)
                x += 1
        if focused:
            var current_x = rect.a.x + self.cursor_cell() - self._scroll
            if current_x < rect.b.x and current_x >= rect.a.x:
                # Inside a selection we still paint it — the user expects
                # to see *where* their caret sits.
                var glyph: String
                # Use the existing glyph at that cell if we painted one
                # (so a selected char shows under the caret), else " ".
                if current_x < self._text_end_x(rect.a.x):
                    glyph = canvas.get(current_x, rect.a.y).glyph
                else:
                    glyph = String(" ")
                paint_input_caret(canvas, painter, current_x, rect.a.y, glyph)

    def _text_end_x(self, base_x: Int) -> Int:
        """Strip column just past the last visible codepoint of
        ``self.text``, anchored at ``base_x``. Used by ``paint`` to
        decide whether the caret sits over a glyph (preserve it under
        the inverted cell) or past EOL (paint a space). Accounts for
        ``_scroll`` so a scrolled field's caret-on-glyph check uses
        the visible position."""
        return base_x + text_cells(self.text) - self._scroll


# --- internals -----------------------------------------------------------


def _sanitize_single_line(text: String) -> String:
    """Strip CR / LF / TAB and other control bytes from a paste payload.

    A clipboard chunk with embedded newlines would otherwise smuggle
    real ``\\n`` bytes into a single-row input strip — ``put_text``
    doesn't render them and the dialog's submit logic wouldn't expect
    them either. Tabs are dropped for the same reason. Printable
    bytes >= 0x20 and UTF-8 continuation bytes (>= 0x80) are
    preserved so a paste of e.g. ``café`` survives.
    """
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    for ref byte in bytes:
        if byte < 0x20 or byte == 0x7F:
            continue
        out.append(byte)
    if len(out) == 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=len(out))))


def _splice(text: String, start: Int, end: Int, replacement: String) -> String:
    """Return ``text`` with bytes ``[start, end)`` replaced by
    ``replacement``. Boundary-clamped so callers don't have to
    pre-validate."""
    var text_bytes = text.as_bytes()
    var length = len(text_bytes)
    var s = start
    var e = end
    if s < 0:
        s = 0
    if e > length:
        e = length
    if s > e:
        s = e
    var replacement_bytes = replacement.as_bytes()
    var out = List[UInt8]()
    for offset in range(s):
        out.append(text_bytes[offset])
    for ref byte in replacement_bytes:
        out.append(byte)
    for offset in range(e, length):
        out.append(text_bytes[offset])
    if len(out) == 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=len(out))))
