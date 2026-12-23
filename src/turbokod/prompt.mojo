"""Simple modal prompt for commands like Find and Go-to-Line.

Open it with ``open(label)`` to capture all subsequent key events. The user
types into ``input``; Enter sets ``submitted=True`` (the caller reads
``input.text`` and then calls ``close()``); Esc closes without submitting.

The dialog is 60 columns wide. A short ``label`` shares the line with the
input (``Find: ▮``); a label that doesn't fit in 60 cells goes through
``Canvas.put_wrapped_text`` and the input drops onto its own line below.
Both layouts read off the same ``wrap_to_width`` framework primitive, so
confirm prompts that embed a long install command stay inside the
dialog instead of bleeding across the workspace.

The input strip is a full ``TextField`` — arrow keys, word jumps,
Home/End, selection (shift+arrow), Cmd+A select-all, and mouse
positioning all behave the same as in any editor field.

``open_replace(label, second_label)`` switches the dialog into its
two-field Find / Replace mode: two input rows separated by a blank
spacer, with a button row underneath carrying [ Find next ],
[ Replace ], [ Replace all ]. Tab cycles between the two text fields;
Enter is wired to Find Next. The caller reads ``submit_kind`` to learn
which button fired and decides whether to keep the dialog open between
submissions (the host typically keeps it open through Find Next and
Replace, and closes it on Replace All).

``open(..., mark_buttons=True)`` (the in-file Find) puts a button row
under the single field too: [ Find next ], [ Mark all ], [ Unmark all ],
the last two bookmarking / un-bookmarking every line with a match.
Alt+Enter and Alt+Shift+Enter are their keyboard equivalents.
"""

from .buttons import (
    BUTTON_FIRED, OptionToggle, ShadowButton,
    paint_option_toggle, paint_shadow_button,
)
from .canvas import Canvas, wrap_to_width
from .string_utils import text_cells
from .painter import Painter
from .colors import Attr, BLACK, DARK_GRAY, GREEN, LIGHT_GRAY, YELLOW
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_ENTER, KEY_ESC, KEY_TAB, MOD_ALT,
    MOD_SHIFT,
)
from .geometry import Point, Rect
from .search_options import SearchOptions
from .text_field import TextField
from .view import FocusGroup, centered_row_start
from .window import close_button_clicked, paint_modal_frame


# Stable slot indices for the two-field Replace dialog. Single-field
# Find / Go-to-Line prompts use only ``_SLOT_INPUT``; ``_SLOT_SECOND``
# is registered with ``visitable=False`` in that mode so Tab / clicks
# don't see it.
comptime _SLOT_INPUT  = 0
comptime _SLOT_SECOND = 1


comptime _DEFAULT_WIDTH = 60
comptime _MIN_INLINE_INPUT = 10
"""Cells reserved for the input strip when the label shares its row.
Below this we drop the input onto its own line so the user always has a
visible place to type."""

# ``submit_kind`` values — set by the prompt when the host should run
# the corresponding action. ``SUBMIT_DEFAULT`` is the Enter-key path
# (host decides what Enter means for the current prompt — for the
# two-field Replace dialog it's wired to "find next" so repeated Enter
# walks matches). Button clicks set the explicit kinds. The host reads
# ``submit_kind`` in its prompt-submit handler and decides whether to
# leave the dialog open afterwards.
comptime SUBMIT_DEFAULT     = UInt8(0)
comptime SUBMIT_FIND_NEXT   = UInt8(1)
comptime SUBMIT_REPLACE     = UInt8(2)
comptime SUBMIT_REPLACE_ALL = UInt8(3)
comptime SUBMIT_MARK_ALL    = UInt8(4)
comptime SUBMIT_UNMARK_ALL  = UInt8(5)


struct Prompt(Movable):
    var label: String
    var input: TextField
    var active: Bool
    var submitted: Bool
    # Distinguishes the trigger that set ``submitted=True`` so the host
    # can run the right action. Defaults to ``SUBMIT_DEFAULT`` (Enter).
    # Two-field Replace also produces ``SUBMIT_FIND_NEXT`` /
    # ``SUBMIT_REPLACE`` / ``SUBMIT_REPLACE_ALL`` from its button row.
    var submit_kind: UInt8
    # Optional second input strip — used by Replace to put the
    # "find" and "replace with" fields in the same dialog. When
    # ``has_second`` is False the dialog renders as before with just
    # ``input``. Tab cycles focus between the two fields via
    # ``_focus`` (the framework focus manager); the slot for
    # ``second_input`` is registered with ``visitable=False`` in
    # single-field mode so Tab and clicks skip it.
    var has_second: Bool
    var second_label: String
    var second_input: TextField
    var _focus: FocusGroup
    # Action buttons painted on the two-field Replace dialog. Each
    # one carries its own ``ShadowButton.handle_mouse`` press latch
    # so it survives across paint cycles — re-instantiating per
    # frame would drop the latch mid-press.
    var _button_find_next: ShadowButton
    var _button_replace: ShadowButton
    var _button_replace_all: ShadowButton
    # The Find dialog's button row (``show_mark_buttons``), which also
    # uses ``_button_find_next``.
    var show_mark_buttons: Bool
    var _button_mark_all: ShadowButton
    var _button_unmark_all: ShadowButton
    # Cached rect for the input strip, captured on the most recent
    # ``paint`` so ``handle_mouse`` can route clicks back to the
    # field without re-running the layout. Negative width means "no
    # paint yet" — mouse handling falls back to a no-op.
    var _input_rect: Rect
    var _second_input_rect: Rect
    # Search-mode toggles. The three flags persist across ``open()``
    # calls so the user's "Cc"/"W"/".*" choice carries from one Find
    # to the next; ``show_options`` decides whether they actually
    # render and consume mouse events for the current prompt session
    # (Find / Replace turn it on; Go-to-Line and other prompts do
    # not). Tooltip text comes from each toggle's ``tooltip`` field
    # and is painted on the row below the input whenever a toggle is
    # under the cursor.
    var show_options: Bool
    var toggle_case: OptionToggle
    var toggle_word: OptionToggle
    var toggle_regex: OptionToggle

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.label = String("")
        self.input = TextField()
        self.active = False
        self.submitted = False
        self.submit_kind = SUBMIT_DEFAULT
        self.has_second = False
        self.second_label = String("")
        self.second_input = TextField()
        self._focus = FocusGroup(2)
        self._focus.focus_force(_SLOT_INPUT)
        self._input_rect = Rect(0, 0, 0, 0)
        self._second_input_rect = Rect(0, 0, 0, 0)
        self.show_options = False
        self.toggle_case = OptionToggle(
            String("Cc"), String("Match case"),
        )
        self.toggle_word = OptionToggle(
            String("W"), String("Whole word"),
        )
        self.toggle_regex = OptionToggle(
            String(".*"), String("Regular expression"),
        )
        self._button_find_next = ShadowButton(
            String(" Find next "), 0, 0,
        )
        self._button_replace = ShadowButton(
            String(" Replace "), 0, 0,
        )
        self._button_replace_all = ShadowButton(
            String(" Replace all "), 0, 0,
        )
        self.show_mark_buttons = False
        self._button_mark_all = ShadowButton(String(" Mark all "), 0, 0)
        self._button_unmark_all = ShadowButton(String(" Unmark all "), 0, 0)

    def open(
        mut self,
        var label: String,
        var prefill: String = String(""),
        select_prefill: Bool = False,
        show_options: Bool = False,
        mark_buttons: Bool = False,
    ):
        """Open the prompt with ``label`` and an optional ``prefill``.

        ``select_prefill=True`` leaves the prefilled text fully selected
        so the next typed key replaces it — used by Find when seeded
        from the editor's current selection, where the user almost
        always wants to either keep it (Enter) or type something else.

        ``show_options=True`` paints the search-mode toggles on the
        right edge of the input row. The toggle state persists across
        opens so the user keeps their last choice; pass False (the
        default) for non-search prompts so the toggles stay hidden.

        ``mark_buttons=True`` adds the Find / Mark all / Unmark all
        button row (it needs ``show_options`` for the row above it).
        """
        self.label = label^
        self.input = TextField()
        self.input.set_text(prefill^)
        if select_prefill:
            self.input.select_all()
        self.active = True
        self.submitted = False
        self.submit_kind = SUBMIT_DEFAULT
        self.has_second = False
        self.second_label = String("")
        self.second_input = TextField()
        self._focus.focus_force(_SLOT_INPUT)
        self._input_rect = Rect(0, 0, 0, 0)
        self._second_input_rect = Rect(0, 0, 0, 0)
        self.show_options = show_options
        self.show_mark_buttons = mark_buttons and show_options

    def open_replace(
        mut self,
        var label: String,
        var second_label: String,
        var prefill: String = String(""),
        var second_prefill: String = String(""),
        select_prefill: Bool = False,
        show_options: Bool = False,
    ):
        """Open the prompt with two input rows — a Find / Replace pair.

        The first row carries ``label`` + ``prefill``; the second row
        carries ``second_label`` + ``second_prefill``. Tab cycles focus
        between them. Enter submits both at once — the caller reads
        ``input.text`` and ``second_input.text`` and then calls
        ``close()``.

        When ``prefill`` is non-empty the cursor starts on the second
        field — the common case for "I selected what I want to replace,
        now tell me what to replace it with." Otherwise focus starts on
        the first field. ``select_prefill`` still applies to the
        first-field prefill the same way the single-field ``open`` does.
        """
        var has_prefill = len(prefill.as_bytes()) > 0
        self.label = label^
        self.second_label = second_label^
        self.input = TextField()
        self.input.set_text(prefill^)
        if select_prefill:
            self.input.select_all()
        self.second_input = TextField()
        self.second_input.set_text(second_prefill^)
        self.has_second = True
        if has_prefill:
            self._focus.focus_force(_SLOT_SECOND)
        else:
            self._focus.focus_force(_SLOT_INPUT)
        self.active = True
        self.submitted = False
        self.submit_kind = SUBMIT_DEFAULT
        self._input_rect = Rect(0, 0, 0, 0)
        self._second_input_rect = Rect(0, 0, 0, 0)
        self.show_options = show_options
        self.show_mark_buttons = False

    def close(mut self):
        self.active = False
        self.submitted = False
        self.submit_kind = SUBMIT_DEFAULT
        self.label = String("")
        self.input = TextField()
        self.has_second = False
        self.second_label = String("")
        self.second_input = TextField()
        self._focus.focus_force(_SLOT_INPUT)
        self._input_rect = Rect(0, 0, 0, 0)
        self._second_input_rect = Rect(0, 0, 0, 0)
        self.show_options = False
        self.show_mark_buttons = False
        # Drop hover state so a stale tooltip doesn't pop the next time
        # the prompt opens before the cursor has moved.
        self.toggle_case.hovered = False
        self.toggle_word.hovered = False
        self.toggle_regex.hovered = False
        # Reset button press latches so a stale "pressed" state from
        # the previous open can't bleed into the next dialog.
        self._button_find_next.reset_press()
        self._button_replace.reset_press()
        self._button_replace_all.reset_press()
        self._button_mark_all.reset_press()
        self._button_unmark_all.reset_press()

    def search_options(self) -> SearchOptions:
        """Read back the toggle states as a ``SearchOptions``. Caller
        uses this after Enter to drive ``find_next`` / ``replace_all``."""
        return SearchOptions(
            self.toggle_case.on,
            self.toggle_word.on,
            self.toggle_regex.on,
        )

    def set_search_options(mut self, opts: SearchOptions):
        """Restore toggle states from a previously captured
        ``SearchOptions``. Used to seed a fresh prompt with whatever
        flags the user had on for the previous Find."""
        self.toggle_case.on = opts.case_sensitive
        self.toggle_word.on = opts.whole_word
        self.toggle_regex.on = opts.regex

    def _wrap_label(self, text_w: Int) -> Tuple[List[String], Bool, Int]:
        """Wrap ``self.label`` to ``text_w`` and decide whether it fits
        inline with the input. Returns ``(label_lines, inline,
        last_label_w)``. ``_layout`` and ``paint`` both read these
        numbers off this one helper so their geometry can't drift."""
        var label_lines = wrap_to_width(self.label, text_w)
        var inline = False
        var last_label_w = 0
        if len(label_lines) <= 1:
            if len(label_lines) == 1:
                last_label_w = text_cells(label_lines[0])
            if last_label_w + _MIN_INLINE_INPUT <= text_w:
                inline = True
        return (label_lines^, inline, last_label_w)

    def _layout(self, container_bounds: Rect) -> Rect:
        """Compute the dialog rect for the current label.

        Width caps at ``_DEFAULT_WIDTH`` (or whatever the screen
        allows); height grows to fit the wrapped label. Paint reads
        the same numbers — kept here so the cursor row and the
        painter agree even when the label is long enough to wrap.

        With ``show_options=True`` the dialog reserves an extra row
        below the input for the toggle tooltip strip (always present
        so the layout doesn't jump when the user hovers a toggle).
        """
        var width = _DEFAULT_WIDTH
        if width > container_bounds.b.x - 4:
            width = container_bounds.b.x - 4
        if width < 8:
            width = 8
        var text_w = width - 4
        if text_w < 1:
            text_w = 1
        var wrapped = self._wrap_label(text_w)
        var label_lines = wrapped[0].copy()
        var inline = wrapped[1]
        var height: Int
        if inline:
            height = 3
        else:
            var lines = len(label_lines)
            if lines < 1:
                lines = 1
            height = 2 + lines + 1   # top border + label rows + input row + bottom
        if self.has_second:
            # Two-field Replace dialog: row 1 = Find input,
            # row 2 = spacer (doubles as tooltip strip when a toggle
            # is hovered), row 3 = Replace input, row 4 = spacer,
            # row 5 = button row, row 6 = button shadow row. Plus the
            # single input row the single-field path already counted
            # = 5 extra rows.
            height += 5
        elif self.show_options:
            height += 1   # toggle-tooltip row under the input
            if self.show_mark_buttons:
                height += 2   # button row + its shadow row
        if height > container_bounds.b.y - 4:
            height = container_bounds.b.y - 4
        if height < 3:
            height = 3
        var x = (container_bounds.b.x - width) // 2
        var y = (container_bounds.b.y - height) // 2
        if x < 0:
            x = 0
        if y < 0:
            y = 0
        return Rect(x, y, x + width, y + height)

    def paint(mut self, mut canvas: Canvas, container_bounds: Rect):
        if not self.active:
            return
        var attr = Attr(BLACK, LIGHT_GRAY)
        var rect = self._layout(container_bounds)
        var painter = paint_modal_frame(canvas, rect, attr)
        var content_x = rect.a.x + 2
        var clip_x = rect.b.x - 1
        var text_w = rect.width() - 4
        if text_w < 1:
            text_w = 1
        if self.has_second:
            self._paint_two_field(canvas, rect, attr, painter, content_x, clip_x, text_w)
            return
        var wrapped = self._wrap_label(text_w)
        var inline = wrapped[1]
        var last_label_w = wrapped[2]
        var max_label_rows = rect.height() - 2
        if not inline:
            max_label_rows -= 1   # reserve a row for the input
        if max_label_rows < 0:
            max_label_rows = 0
        # Paint the label through the canvas's wrap primitive so this
        # path can never paint outside the dialog interior, even if
        # ``wrap_to_width`` produces more lines than we have rows for.
        var label_rect = Rect(
            content_x, rect.a.y + 1,
            clip_x, rect.a.y + 1 + max_label_rows,
        )
        var visible = canvas.put_wrapped_text(label_rect, self.label, attr)
        var input_y: Int
        var input_x: Int
        if inline:
            input_y = rect.a.y + 1
            input_x = content_x + last_label_w
        else:
            input_y = rect.a.y + 1 + visible
            input_x = content_x
        if input_y >= rect.b.y - 1:
            # No room for the input row; clamp to the last interior row
            # so we still draw a cursor instead of silently dropping it.
            input_y = rect.b.y - 2
            if input_y < rect.a.y + 1:
                input_y = rect.a.y + 1
        var input_right = clip_x
        if self.show_options:
            # Lay the three toggles out right-aligned with one cell of
            # gap between each, then shrink the input field's right
            # edge so the cursor never overruns the toggles.
            var gap = 1
            var total_w = self.toggle_case.width() \
                + gap + self.toggle_word.width() \
                + gap + self.toggle_regex.width()
            var toggle_x = clip_x - total_w
            self.toggle_case.move_to(toggle_x, input_y)
            toggle_x += self.toggle_case.width() + gap
            self.toggle_word.move_to(toggle_x, input_y)
            toggle_x += self.toggle_word.width() + gap
            self.toggle_regex.move_to(toggle_x, input_y)
            input_right = self.toggle_case.x - 1
            if input_right < input_x + 1:
                input_right = input_x + 1
        var input_rect = Rect(input_x, input_y, input_right, input_y + 1)
        self._input_rect = input_rect
        # Single-field mode: only ``_SLOT_INPUT`` participates in
        # focus. Mark ``_SLOT_SECOND`` non-visitable so Tab and clicks
        # ignore the (unpainted) second field.
        self._focus.update(_SLOT_INPUT, input_rect, True)
        self._focus.update(_SLOT_SECOND, Rect(0, 0, 0, 0), False)
        self.input.paint(canvas, input_rect, True)
        if self.show_options:
            # Toggles paint after the input so any cursor on the
            # rightmost input cell can't bleed over them. Off state
            # uses the dialog body color; on state inverts to the
            # standard yellow chip.
            var off_attr = attr   # BLACK on LIGHT_GRAY
            var on_attr  = Attr(BLACK, YELLOW)
            paint_option_toggle(canvas, self.toggle_case, off_attr, on_attr, clip_x)
            paint_option_toggle(canvas, self.toggle_word, off_attr, on_attr, clip_x)
            paint_option_toggle(canvas, self.toggle_regex, off_attr, on_attr, clip_x)
            # Tooltip row under the input. Always painted (blank when
            # nothing is hovered) so the dialog's height doesn't jump
            # as the cursor moves over the chips.
            var tip_y = input_y + 1
            if tip_y < rect.b.y - 1:
                var tip = String("")
                if self.toggle_case.hovered:
                    tip = self.toggle_case.tooltip
                elif self.toggle_word.hovered:
                    tip = self.toggle_word.tooltip
                elif self.toggle_regex.hovered:
                    tip = self.toggle_regex.tooltip
                # Clear the row first so the previous frame's tooltip
                # never lingers when the cursor leaves a chip.
                painter.fill(
                    canvas, Rect(content_x, tip_y, clip_x, tip_y + 1),
                    String(" "), attr,
                )
                if len(tip.as_bytes()) > 0:
                    _ = painter.put_text(
                        canvas, Point(content_x, tip_y), tip, attr,
                    )
                elif self.show_mark_buttons:
                    _ = painter.put_text(
                        canvas, Point(content_x, tip_y),
                        String("Alt+Enter marks all, Alt+Shift+Enter unmarks"),
                        Attr(DARK_GRAY, LIGHT_GRAY),
                    )
            if self.show_mark_buttons:
                self._paint_buttons(canvas, rect, clip_x, input_y + 2, True)

    def _paint_two_field(
        mut self, mut canvas: Canvas, rect: Rect, attr: Attr,
        painter: Painter, content_x: Int, clip_x: Int, text_w: Int,
    ):
        """Paint the two-field Find / Replace layout.

        Row breakdown inside the dialog interior (rect.a.y+1 .. rect.b.y-1):
        ``Find`` row, spacer (doubles as the tooltip strip when a toggle
        is hovered), ``Replace`` row, spacer, button row, button shadow
        row. Both inputs share a starting x derived from the wider of
        the two labels so the input columns line up.
        """
        var label_w_1 = text_cells(self.label)
        var label_w_2 = text_cells(self.second_label)
        var label_col = label_w_1
        if label_w_2 > label_col:
            label_col = label_w_2
        if label_col + _MIN_INLINE_INPUT > text_w:
            label_col = text_w - _MIN_INLINE_INPUT
            if label_col < 0:
                label_col = 0
        var find_y = rect.a.y + 1
        var tip_y = rect.a.y + 2
        var replace_y = rect.a.y + 3
        var button_y = rect.a.y + 5
        _ = painter.put_text(
            canvas, Point(content_x, find_y), self.label, attr,
        )
        _ = painter.put_text(
            canvas, Point(content_x, replace_y), self.second_label, attr,
        )
        var input_x = content_x + label_col
        var input_right = clip_x
        if self.show_options:
            var gap = 1
            var total_w = self.toggle_case.width() \
                + gap + self.toggle_word.width() \
                + gap + self.toggle_regex.width()
            var toggle_x = clip_x - total_w
            self.toggle_case.move_to(toggle_x, find_y)
            toggle_x += self.toggle_case.width() + gap
            self.toggle_word.move_to(toggle_x, find_y)
            toggle_x += self.toggle_word.width() + gap
            self.toggle_regex.move_to(toggle_x, find_y)
            input_right = self.toggle_case.x - 1
            if input_right < input_x + 1:
                input_right = input_x + 1
        var find_rect = Rect(input_x, find_y, input_right, find_y + 1)
        var replace_rect = Rect(input_x, replace_y, clip_x, replace_y + 1)
        self._input_rect = find_rect
        self._second_input_rect = replace_rect
        self._focus.update(_SLOT_INPUT, find_rect, True)
        self._focus.update(_SLOT_SECOND, replace_rect, True)
        self.input.paint(canvas, find_rect, self._focus.is_focused(_SLOT_INPUT))
        self.second_input.paint(canvas, replace_rect, self._focus.is_focused(_SLOT_SECOND))
        if self.show_options:
            var off_attr = attr
            var on_attr  = Attr(BLACK, YELLOW)
            paint_option_toggle(canvas, self.toggle_case, off_attr, on_attr, clip_x)
            paint_option_toggle(canvas, self.toggle_word, off_attr, on_attr, clip_x)
            paint_option_toggle(canvas, self.toggle_regex, off_attr, on_attr, clip_x)
            var tip = String("")
            if self.toggle_case.hovered:
                tip = self.toggle_case.tooltip
            elif self.toggle_word.hovered:
                tip = self.toggle_word.tooltip
            elif self.toggle_regex.hovered:
                tip = self.toggle_regex.tooltip
            painter.fill(
                canvas, Rect(content_x, tip_y, clip_x, tip_y + 1),
                String(" "), attr,
            )
            if len(tip.as_bytes()) > 0:
                _ = painter.put_text(
                    canvas, Point(content_x, tip_y), tip, attr,
                )
        self._paint_buttons(canvas, rect, clip_x, button_y, False)

    def _paint_buttons(
        mut self, mut canvas: Canvas, rect: Rect, clip_x: Int,
        button_y: Int, mark: Bool,
    ):
        """Center the three action buttons on ``button_y``: Find next,
        then Mark all / Unmark all (``mark``) or Replace / Replace all.
        The row claims its own y plus the row below for the drop shadow,
        which is why ``_layout`` reserves an extra row above the bottom
        border."""
        var b1_w = self._button_find_next.total_width()
        var b2_w = self._button_mark_all.total_width() if mark \
            else self._button_replace.total_width()
        var b3_w = self._button_unmark_all.total_width() if mark \
            else self._button_replace_all.total_width()
        var button_gap = 2
        var buttons_width = b1_w + button_gap + b2_w + button_gap + b3_w
        var button_x = centered_row_start(rect, buttons_width)
        self._button_find_next.move_to(button_x, button_y)
        var face = Attr(BLACK, GREEN)
        paint_shadow_button(canvas, self._button_find_next, face, LIGHT_GRAY, clip_x)
        button_x += b1_w + button_gap
        if mark:
            self._button_mark_all.move_to(button_x, button_y)
            button_x += b2_w + button_gap
            self._button_unmark_all.move_to(button_x, button_y)
            paint_shadow_button(canvas, self._button_mark_all, face, LIGHT_GRAY, clip_x)
            paint_shadow_button(canvas, self._button_unmark_all, face, LIGHT_GRAY, clip_x)
        else:
            self._button_replace.move_to(button_x, button_y)
            button_x += b2_w + button_gap
            self._button_replace_all.move_to(button_x, button_y)
            paint_shadow_button(canvas, self._button_replace, face, LIGHT_GRAY, clip_x)
            paint_shadow_button(canvas, self._button_replace_all, face, LIGHT_GRAY, clip_x)

    def handle_key(mut self, event: Event) -> Bool:
        """Returns True if the event was consumed by the prompt."""
        if not self.active:
            return False
        if event.kind != EVENT_KEY:
            return True   # swallow non-keys while modal
        var key = event.key
        if key == KEY_ENTER:
            self.submitted = True
            # Two-field Replace dialog: Enter walks matches the same way
            # repeatedly hitting Find Next would. The dedicated buttons
            # are how the user triggers Replace / Replace All.
            if self.show_mark_buttons and (event.mods & MOD_ALT) != 0:
                self.submit_kind = SUBMIT_UNMARK_ALL \
                    if (event.mods & MOD_SHIFT) != 0 else SUBMIT_MARK_ALL
            elif self.has_second:
                self.submit_kind = SUBMIT_FIND_NEXT
            else:
                self.submit_kind = SUBMIT_DEFAULT
            return True
        if key == KEY_ESC:
            self.close()
            return True
        if self.has_second and key == KEY_TAB:
            # Tab cycles focus across the registered visitable slots —
            # the framework owns the order, the dialog just registers
            # widgets in declaration order.
            self._focus.cycle()
            return True
        if self.has_second and self._focus.is_focused(_SLOT_SECOND):
            var r = self.second_input.handle_key(event)
            if r.consumed:
                return True
            return True
        var r = self.input.handle_key(event)
        if r.consumed:
            return True
        return True

    def handle_mouse(mut self, event: Event, container_bounds: Rect) -> Bool:
        if not self.active:
            return False
        if event.kind != EVENT_MOUSE:
            return True
        # Standard ``[■]`` close button — equivalent to ESC / cancel.
        # Checked before any other routing so a click on the chrome
        # glyph always dismisses the modal regardless of which field
        # currently owns focus.
        var dialog_rect = self._layout(container_bounds)
        if close_button_clicked(dialog_rect, event):
            self.close()
            return True
        if self.show_options:
            # Route through the toggles first so a click on a chip
            # doesn't leak into the input field below. ``handle_mouse``
            # also updates ``hovered`` on every event so bare motion
            # under xterm 1003 mode pops the tooltip on the next paint.
            var case_result = self.toggle_case.handle_mouse(event)
            if case_result == BUTTON_FIRED:
                self.toggle_case.on = not self.toggle_case.on
                return True
            var word_result = self.toggle_word.handle_mouse(event)
            if word_result == BUTTON_FIRED:
                self.toggle_word.on = not self.toggle_word.on
                return True
            var regex_result = self.toggle_regex.handle_mouse(event)
            if regex_result == BUTTON_FIRED:
                self.toggle_regex.on = not self.toggle_regex.on
                return True
            # If any toggle has captured the press, swallow the event
            # so the input field doesn't try to position the cursor
            # while the user is dragging on a chip.
            if self.toggle_case.pressed or self.toggle_word.pressed \
                    or self.toggle_regex.pressed:
                return True
        if self.has_second:
            # Route through the three action buttons first. Each one
            # owns its own press/move/release state machine (see
            # ``ShadowButton.handle_mouse``), and a captured press
            # must keep getting events through to release — gate on
            # ``pressed`` so a drag off the button still routes here
            # rather than landing in an input.
            var find_next_result = self._button_find_next.handle_mouse(event)
            if find_next_result == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_FIND_NEXT
                return True
            if self._button_find_next.pressed:
                return True
            var replace_result = self._button_replace.handle_mouse(event)
            if replace_result == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_REPLACE
                return True
            if self._button_replace.pressed:
                return True
            var replace_all_result = self._button_replace_all.handle_mouse(event)
            if replace_all_result == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_REPLACE_ALL
                return True
            if self._button_replace_all.pressed:
                return True
            # Focus follows a *click* (press-and-not-motion); hover and
            # drag-motion never shift focus. The framework's FocusGroup
            # encapsulates that policy so this dialog (and every other)
            # stops reinventing it. After the focus possibly shifts,
            # forward the event to whichever field now owns focus so
            # the cursor lands at the press point and drag-extends
            # subsequent motion events.
            _ = self._focus.handle_click(event)
            if self._focus.is_focused(_SLOT_SECOND):
                _ = self.second_input.handle_mouse(
                    event, self._second_input_rect,
                )
                return True
            _ = self.input.handle_mouse(event, self._input_rect)
            return True
        if self.show_mark_buttons:
            # Same press-latch routing as the Replace buttons above.
            if self._button_find_next.handle_mouse(event) == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_FIND_NEXT
                return True
            if self._button_find_next.pressed:
                return True
            if self._button_mark_all.handle_mouse(event) == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_MARK_ALL
                return True
            if self._button_mark_all.pressed:
                return True
            if self._button_unmark_all.handle_mouse(event) == BUTTON_FIRED:
                self.submitted = True
                self.submit_kind = SUBMIT_UNMARK_ALL
                return True
            if self._button_unmark_all.pressed:
                return True
        if self._input_rect.width() <= 0:
            return True
        _ = self.input.handle_mouse(event, self._input_rect)
        return True
