"""Grid projector for declarative UI (see ``ui_tree.mojo``).

``GridForm`` lays a ``UINode`` tree out in cells, paints it with the
existing widgets (``TextField``, ``Dropdown``, ``Checkbox``,
``ShadowButton``, ``ListBox``), and turns keys and clicks into
``UIEvent``s — ``set(key, value)`` / ``act(id)`` — for the dialog to apply.
The dialog never sees widgets; the projector never sees the dialog's state.

One set of layout rules replaces per-dialog hand placement, so every grid
dialog lines up the same way:

* a frame with the title on its top border, a margin of two columns and
  one row inside it;
* form labels right-aligned in one column, their controls sharing one left
  edge two columns further;
* one blank row between a stack's children (``ui_vstack`` spacing);
* button rows centered, buttons two columns apart; text fields and tables
  stretch to the width they're given;
* a path field (``ui_path``) gets a Browse button two columns to its right,
  which opens a file dialog over the form.

Widget state that isn't the dialog's business — a field's cursor and
selection, a pop-up being open, a button's press latch, a table's scroll —
lives here, keyed by the node's ``key`` (keys are unique per dialog).
"""

from std.collections.list import List

from .buttons import (
    BUTTON_FIRED, Checkbox, ShadowButton, button_face, paint_checkbox,
    paint_shadow_button,
)
from .canvas import Canvas
from .cell import Cell
from .colors import (
    Attr, BLACK, BLUE, CYAN, DARK_GRAY, EDITOR_BG, EDITOR_FG, GREEN,
    LIGHT_GRAY, LIGHT_GREEN, LIGHT_RED, LIGHT_YELLOW, PANE_BG, PANE_FG, RED, SYN_COMMENT, SYN_DECORATOR, SYN_IDENT, SYN_KEYWORD,
    SYN_NUMBER, SYN_OPERATOR, SYN_STRING, WHITE, YELLOW,
)
from .dropdown import DROPDOWN_HIT_BODY, DROPDOWN_HIT_POPUP, Dropdown
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_LEFT,
    KEY_PAGEDOWN, KEY_PAGEUP, KEY_RIGHT, KEY_SPACE, KEY_TAB, KEY_UP, MOD_ALT,
    MOD_CTRL, MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT,
)
from .file_dialog import FileDialog
from .geometry import Point, Rect, center_in
from .list_box import ListBox
from .painter import Painter
from .string_utils import display_columns, truncate_to_columns
from .text_field import TextField
from .type_ahead import TypeAhead, is_type_ahead_key, type_ahead_pick
from .ui_tree import (
    UIDialog, UI_BROWSE, UI_BUTTON, UI_CENTER, UI_CHECK, UI_CHECKABLE,
    UI_CHOICE, UI_DEFAULT, UI_DESTRUCTIVE, UI_DIALOG, UI_FORM, UI_HEADING,
    UI_HOTKEY, UI_HSTACK, UI_LABEL, UI_ROW, UI_SECONDARY, UI_SEPARATOR,
    UI_SPACER, UI_DISABLED, UI_DOCK_PREVIEW, UI_PREVIEW, UI_TABLE, UI_TABS,
    UI_TEXT, UI_VSTACK,
    UINode, UI_CLICK, UI_CODE, UI_LARGE, UI_LIST, UI_MULTI, UI_NAV, UI_RGB, UI_TONE,
    TONE_ATTENTION, TONE_BAD, TONE_DIM, TONE_GOOD, TONE_WARN, ui_button,
    ui_list_anchor, ui_list_selected, ui_list_selection,
)
from .scrollbar import ScrollBarArea
from .window import (
    DOCK_PREVIEW_EDITOR, EDGE_LEFT, EDGE_RIGHT, EDGE_TOP,
    close_button_clicked, dock_preview_regions, edge_title, paint_modal_frame,
    paint_window_title,
)


comptime _MARGIN_X = 2
comptime _MARGIN_Y = 1
comptime _LABEL_GAP = 2
comptime _TEXT_MIN_W = 24
comptime _TABLE_MIN_W = 30
comptime _CHOICE_MIN_W = 10
comptime _COLUMN_MAX_W = 24
"""A table column (but the last) never grows past this; longer cells are
cut with an ellipsis, so one long value can't push the rest off."""
comptime _BROWSE_PREFIX = "browse:"
"""The grid's own action for a path field's Browse button — handled here,
never reported to the dialog."""


@fieldwise_init
struct UIEvent(Copyable, Movable):
    """What the user did: an edit (``is_action`` False: ``key`` gets
    ``value``) or a button / command (``is_action`` True: run ``key``)."""
    var is_action: Bool
    var key: String
    var value: String


def apply_ui_events[D: UIDialog](mut dialog: D, events: List[UIEvent]):
    """Give ``dialog`` the user's edits and actions, in order."""
    for ref event in events:
        if event.is_action:
            dialog.ui_act(event.key)
        else:
            dialog.ui_set(event.key, event.value)


def ui_set(var key: String, var value: String) -> UIEvent:
    return UIEvent(False, key^, value^)


def ui_act(var key: String) -> UIEvent:
    return UIEvent(True, key^, String(""))


@fieldwise_init
struct _Placed(Copyable, Movable):
    """A leaf (or a tab header) where the last layout put it."""
    var node: UINode
    var rect: Rect


def _is_focusable(node: UINode) -> Bool:
    if not node.enabled():
        return False
    if node.kind == UI_LIST:
        return not node.has(UI_CODE)
    return node.kind == UI_TEXT or node.kind == UI_CHECK or node.kind == UI_CHOICE \
        or node.kind == UI_TABLE or node.kind == UI_BUTTON or node.kind == UI_TABS


def _button_label(node: UINode) -> String:
    return String(" ") + node.text + String(" ")


def _column_widths(node: UINode) -> List[Int]:
    var widths = List[Int]()
    for option_index in range(len(node.options)):
        widths.append(display_columns(node.options[option_index]))
    for row_index in range(len(node.rows)):
        for c in range(len(node.rows[row_index])):
            if c >= len(widths):
                widths.append(0)
            var width = display_columns(node.rows[row_index][c])
            if node.has(UI_CHECKABLE) and c == 0:
                width = 3
            if width > widths[c]:
                widths[c] = width
    for col in range(len(widths) - 1):
        widths[col] = min(widths[col], _COLUMN_MAX_W)
    return widths^


def _fit(text: String, width: Int) -> String:
    """``text`` cut to ``width`` columns, with an ellipsis when it was cut."""
    if display_columns(text) <= width:
        return text
    if width <= 1:
        return truncate_to_columns(text, width)
    return truncate_to_columns(text, width - 1) + String("…")


def _form_label(text: String) -> String:
    """A form row's label as painted: ``Text:`` (an empty one stays empty,
    for a checkbox that labels itself)."""
    if len(text.as_bytes()) == 0:
        return text
    return text + String(":")


def _measure(node: UINode) -> Tuple[Int, Int]:
    var k = node.kind
    if k == UI_LABEL:
        return (display_columns(node.text), 1)
    if k == UI_TEXT:
        var w = node.number + 2 if node.number > 0 \
            else max(_TEXT_MIN_W, display_columns(node.value) + 2)
        if node.has(UI_BROWSE):
            return (w + _LABEL_GAP + _measure(_browse_button(node))[0], 2)
        return (w, 1)
    if k == UI_CHECK:
        return (display_columns(node.text) + 6, 1)
    if k == UI_CHOICE:
        var w = _CHOICE_MIN_W
        for ref option in node.options:
            w = max(w, display_columns(option) + 4)
        return (w, 1)
    if k == UI_BUTTON:
        return (ShadowButton(_button_label(node), 0, 0).total_width(), 2)
    if k == UI_SEPARATOR:
        return (1, 1)
    if k == UI_SPACER:
        return (0, 0)
    if k == UI_PREVIEW:
        return (40, len(_preview_lines()))
    if k == UI_DOCK_PREVIEW:
        return (28, 10)
    if k == UI_LIST:
        return (60, max(node.height, 3))
    if k == UI_TABLE:
        var widths = _column_widths(node)
        var w = 2
        for width_index in range(len(widths)):
            w += widths[width_index] + (2 if width_index > 0 else 0)
        return (max(_TABLE_MIN_W, min(w, 90)), max(node.height, 3) + 1)
    if k == UI_ROW:
        var c = _measure(node.children[0])
        return (display_columns(_form_label(node.text)) + _LABEL_GAP + c[0], c[1])
    if k == UI_FORM:
        var label_w = 0
        var control_w = 0
        var h = 0
        for child_index in range(len(node.children)):
            label_w = max(label_w, display_columns(_form_label(node.children[child_index].text)))
            var c = _measure(node.children[child_index].children[0])
            control_w = max(control_w, c[0])
            h += c[1] + _form_gap(node, child_index)
        return (label_w + _LABEL_GAP + control_w, h)
    if k == UI_VSTACK:
        var w = 0
        var h = 0
        var shown = 0
        for ref child in node.children:
            var c = _measure(child)
            w = max(w, c[0])
            if _takes_no_room(child):
                continue
            if shown > 0:
                h += node.number
            h += c[1]
            shown += 1
        return (w, h)
    if k == UI_HSTACK:
        var w = 0
        var h = 0
        for child_index in range(len(node.children)):
            var c = _measure(node.children[child_index])
            if child_index > 0:
                w += node.number
            w += c[0]
            h = max(h, c[1])
        return (w, h)
    if k == UI_TABS:
        var header = 0
        var w = 0
        var h = 0
        for ref child in node.children:
            header += display_columns(child.text) + 3
            var c = _measure(child)
            w = max(w, c[0])
            h = max(h, c[1])
        return (max(header, w), h + 2)
    if k == UI_DIALOG:
        var c = _measure(node.children[0])
        var w = max(c[0], display_columns(node.text) + 8)
        return (w + 2 * (_MARGIN_X + 1), c[1] + 2 + _MARGIN_Y + _bottom_margin(node))
    return (0, 0)


def grid_dialog_size(root: UINode, screen: Rect) -> Tuple[Int, Int]:
    """The frame a dialog takes centered on ``screen``, frame included: its
    natural size, or most of the screen for a ``UI_LARGE`` one."""
    var m = _measure(root)
    var w = min(m[0], screen.width() - 2)
    var height = min(m[1], screen.height() - 2)
    if root.has(UI_LARGE):
        w = max(w, min(screen.width() - 4, screen.width() * 4 // 5))
        height = max(height, screen.height() - 4)
    return (max(w, 10), max(height, 5))


def _takes_no_room(node: UINode) -> Bool:
    """A stack child with no height and no gap around it: a spacer (it gets
    spare height instead), or a label with nothing to say right now — a
    status line, say, which is always in the tree so the native projectors
    see the same shape (and keep their views and focus) as it comes and
    goes."""
    return node.kind == UI_SPACER or (node.kind == UI_LABEL and len(node.text.as_bytes()) == 0)


def _ends_with_buttons(node: UINode) -> Bool:
    """True when the bottom row of ``node`` is a row of buttons."""
    if node.kind == UI_BUTTON:
        return True
    if node.kind == UI_HSTACK:
        for ref child in node.children:
            if _ends_with_buttons(child):
                return True
        return False
    if node.kind == UI_VSTACK or node.kind == UI_DIALOG:
        for child_index in range(len(node.children) - 1, -1, -1):
            if node.children[child_index].kind != UI_SPACER:
                return _ends_with_buttons(node.children[child_index])
    return False


def _bottom_margin(dialog: UINode) -> Int:
    """Rows between the content and the bottom border. A closing button
    row's shadow is margin enough — Turbo Vision puts the shadow right on
    the row above the frame."""
    if _ends_with_buttons(dialog):
        return max(_MARGIN_Y - 1, 0)
    return _MARGIN_Y


def _browse_button(node: UINode) -> UINode:
    """The Browse button a path field (``UI_BROWSE``) is drawn with."""
    var b = ui_button(String(_BROWSE_PREFIX) + node.key, String("Browse"))
    if not node.enabled():
        b.flags |= UI_DISABLED
    return b^


def _browse_seed(path: String) -> String:
    """Where Browse starts: the directory of the path already typed, else
    the root."""
    var bytes = path.as_bytes()
    var offset = len(bytes) - 1
    while offset >= 0 and bytes[offset] != 0x2F:
        offset -= 1
    if offset <= 0:
        return String("/")
    return String(StringSpan(unsafe_from_utf8=bytes[:offset]))


def _form_gap(node: UINode, index: Int) -> Int:
    """Blank rows above form row ``index``: the form's spacing, except inside a
    cluster of checkboxes that label themselves (no form label), which stay
    together like a Turbo Vision check-box group."""
    if index == 0:
        return 0
    ref a = node.children[index - 1]
    ref b = node.children[index]
    if len(a.text.as_bytes()) == 0 and len(b.text.as_bytes()) == 0 \
            and a.children[0].kind == UI_CHECK and b.children[0].kind == UI_CHECK:
        return 0
    # A Browse button's shadow row already separates it from the next row.
    if a.children[0].kind == UI_TEXT and a.children[0].has(UI_BROWSE):
        return max(0, node.number - 1)
    return node.number


def _stretches(node: UINode) -> Bool:
    """Takes spare width in a row (fields and tables), versus keeping its
    natural width (labels, checkboxes, choices, buttons)."""
    return (node.kind == UI_TEXT and node.number == 0) or node.kind == UI_TABLE \
        or node.kind == UI_LIST \
        or node.kind == UI_SEPARATOR \
        or node.kind == UI_FORM or node.kind == UI_VSTACK or node.kind == UI_TABS \
        or node.kind == UI_PREVIEW


def _arrange(node: UINode, rect: Rect, mut out: List[_Placed]):
    var k = node.kind
    if k == UI_VSTACK:
        var heights = List[Int]()
        var used = 0
        var spacers = 0
        var shown = 0
        for ref child in node.children:
            var c = _measure(child)
            heights.append(c[1])
            if child.kind == UI_SPACER:
                spacers += 1
                continue
            if _takes_no_room(child):
                continue
            if shown > 0:
                used += node.number
            used += c[1]
            shown += 1
        var spare = rect.height() - used
        # Spare height goes to spacers, else to the last table (a list
        # that can show more rows) — which is also what gives rows back
        # when the screen is too short for the whole dialog.
        if spacers == 0 or spare < 0:
            for child_index in range(len(node.children) - 1, -1, -1):
                if node.children[child_index].kind == UI_TABLE or (
                    node.children[child_index].kind == UI_TABS
                ) or node.children[child_index].kind == UI_LIST:
                    var h = max(heights[child_index] + spare, 2)
                    spare -= h - heights[child_index]
                    heights[child_index] = h
                    break
        # Still too short: close up the gaps between children.
        var gap = node.number
        if spare < 0 and shown > 1:
            spare += (shown - 1) * gap
            gap = 0
        spare = max(spare, 0)
        var y = rect.a.y
        shown = 0
        for child_index in range(len(node.children)):
            var h = heights[child_index]
            if node.children[child_index].kind == UI_SPACER:
                h = spare // spacers if spacers > 0 else 0
            elif _takes_no_room(node.children[child_index]):
                h = 0
            elif shown > 0:
                y += gap
            if not _takes_no_room(node.children[child_index]):
                shown += 1
            _arrange(node.children[child_index], Rect(rect.a.x, y, rect.b.x, min(y + h, rect.b.y)), out)
            y += h
        return
    if k == UI_HSTACK:
        var widths = List[Int]()
        var used = 0
        var stretchers = 0
        for child_index in range(len(node.children)):
            var c = _measure(node.children[child_index])
            widths.append(c[0])
            used += c[0] + (node.number if child_index > 0 else 0)
            if _stretches(node.children[child_index]):
                stretchers += 1
        var spare = max(0, rect.width() - used)
        var x = rect.a.x
        if stretchers > 0:
            var share = spare // stretchers
            for child_index in range(len(node.children)):
                if _stretches(node.children[child_index]):
                    widths[child_index] += share
        elif node.has(UI_CENTER):
            x += spare // 2
        for child_index in range(len(node.children)):
            if child_index > 0:
                x += node.number
            var c = _measure(node.children[child_index])
            _arrange(
                node.children[child_index], Rect(x, rect.a.y, min(x + widths[child_index], rect.b.x), rect.a.y + c[1]),
                out,
            )
            x += widths[child_index]
        return
    if k == UI_FORM:
        var label_w = 0
        for ref child in node.children:
            label_w = max(label_w, display_columns(_form_label(child.text)))
        # The gaps between rows go first when the screen is short.
        var spaced = _measure(node)[1] <= rect.height()
        var y = rect.a.y
        for child_index in range(len(node.children)):
            if spaced:
                y += _form_gap(node, child_index)
            ref row = node.children[child_index]
            var c = _measure(row.children[0])
            # Right-aligned label, controls sharing one left edge.
            var lab = UINode(UI_LABEL)
            lab.text = _form_label(row.text)
            var label_width = display_columns(lab.text)
            if not row.children[0].enabled():
                lab.flags = UI_SECONDARY
            out.append(_Placed(lab^, Rect(rect.a.x + label_w - label_width, y, rect.a.x + label_w, y + 1)))
            var control_x = rect.a.x + label_w + _LABEL_GAP
            var control_width = rect.b.x - control_x if _stretches(row.children[0]) else c[0]
            _arrange(row.children[0], Rect(control_x, y, min(control_x + control_width, rect.b.x), y + c[1]), out)
            y += c[1]
        return
    if k == UI_ROW:
        var f = UINode(UI_FORM)
        f.children.append(node.copy())
        _arrange(f, rect, out)
        return
    if k == UI_TABS:
        out.append(_Placed(node.copy(), Rect(rect.a.x, rect.a.y, rect.b.x, rect.a.y + 1)))
        var selection = node.number
        if selection >= 0 and selection < len(node.children):
            _arrange(node.children[selection], Rect(rect.a.x, rect.a.y + 2, rect.b.x, rect.b.y), out)
        return
    if k == UI_DIALOG:
        _arrange(node.children[0], rect, out)
        return
    if k == UI_SPACER:
        return
    if k == UI_TEXT and node.has(UI_BROWSE):
        var b = _browse_button(node)
        var button_width = _measure(b)[0]
        var field_width = max(1, rect.width() - button_width - _LABEL_GAP)
        out.append(_Placed(node.copy(), Rect(rect.a.x, rect.a.y, rect.a.x + field_width, rect.a.y + 1)))
        var button_x = rect.a.x + field_width + _LABEL_GAP
        out.append(_Placed(b^, Rect(button_x, rect.a.y, button_x + button_width, rect.a.y + 2)))
        return
    # Leaves keep their natural size unless they stretch.
    var m = _measure(node)
    var w = rect.width() if _stretches(node) else min(m[0], rect.width())
    var height = rect.height() if node.kind == UI_TABLE or node.kind == UI_LIST \
        else min(m[1], rect.height())
    out.append(_Placed(node.copy(), Rect(rect.a.x, rect.a.y, rect.a.x + w, rect.a.y + height)))


struct GridForm(Movable):
    """The grid projection of one open dialog: layout, paint and input,
    plus the widget state the dialog doesn't own. ``reset`` it when the
    dialog opens so stale cursors / scrolls / focus don't leak in."""
    var focus_key: String
    var _placed: List[_Placed]
    var _frame: Rect
    var _cancel: String
    var _field_keys: List[String]
    var _fields: List[TextField]
    var _drop_keys: List[String]
    var _drops: List[Dropdown]
    var _list_keys: List[String]
    var _lists: List[ListBox]
    var _list_marks: List[Int]
    """A code view's marked line as last revealed, parallel to ``_lists``."""
    var _button_keys: List[String]
    var _buttons: List[ShadowButton]
    var _screen: Rect
    var _file_dialog: FileDialog
    var _browse_key: String
    """The path field the open file dialog will fill."""
    var _type_ahead: TypeAhead
    var fill: Bool
    """Lay the dialog out over the whole screen rather than centered at its
    natural size — for a host window that is the dialog (classic macOS
    Settings)."""
    var own_title: Bool
    """Filling a host window that has no title bar of its own (the Turbo
    Vision look's dialog window): the frame keeps the title."""
    var embedded: Bool
    """The body of a tool pane rather than a dialog: laid out over the
    whole rect given, with no frame, title or margins, in the pane's colors
    (see ``Desktop.pane_ui_tree``). Keys the form has no use for (Esc, Tab)
    are left to the pane."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.focus_key = String("")
        self._placed = List[_Placed]()
        self._frame = Rect(0, 0, 0, 0)
        self._cancel = String("")
        self._field_keys = List[String]()
        self._fields = List[TextField]()
        self._drop_keys = List[String]()
        self._drops = List[Dropdown]()
        self._list_keys = List[String]()
        self._lists = List[ListBox]()
        self._list_marks = List[Int]()
        self._button_keys = List[String]()
        self._buttons = List[ShadowButton]()
        self._screen = Rect(0, 0, 0, 0)
        self._file_dialog = FileDialog()
        self._browse_key = String("")
        self._type_ahead = TypeAhead()
        self.fill = False
        self.own_title = False
        self.embedded = False

    def reset(mut self):
        self.focus_key = String("")
        self._placed = List[_Placed]()
        self._field_keys = List[String]()
        self._fields = List[TextField]()
        self._drop_keys = List[String]()
        self._drops = List[Dropdown]()
        self._list_keys = List[String]()
        self._lists = List[ListBox]()
        self._list_marks = List[Int]()
        self._button_keys = List[String]()
        self._buttons = List[ShadowButton]()
        self._file_dialog.close()
        self._browse_key = String("")
        self._type_ahead.reset()

    # --- widget state, keyed by node key ------------------------------

    def _field(mut self, node: UINode) -> Int:
        for field_key_index in range(len(self._field_keys)):
            if self._field_keys[field_key_index] == node.key:
                # The dialog's value wins unless the user is editing it
                # here (then this field *is* the source of the edits).
                if self._fields[field_key_index].text != node.value and node.key != self.focus_key:
                    self._fields[field_key_index].set_text(node.value)
                return field_key_index
        var f = TextField()
        f.set_text(node.value)
        self._field_keys.append(node.key)
        self._fields.append(f^)
        return len(self._fields) - 1

    def _drop(mut self, node: UINode) -> Int:
        for drop_key_index in range(len(self._drop_keys)):
            if self._drop_keys[drop_key_index] == node.key:
                if self._drops[drop_key_index].options != node.options:
                    self._drops[drop_key_index] = Dropdown(node.options.copy(), node.number)
                elif not self._drops[drop_key_index].is_open:
                    self._drops[drop_key_index].index = node.number
                return drop_key_index
        self._drop_keys.append(node.key)
        self._drops.append(Dropdown(node.options.copy(), node.number))
        return len(self._drops) - 1

    def _table_list(mut self, node: UINode) -> Int:
        for list_key_index in range(len(self._list_keys)):
            if self._list_keys[list_key_index] == node.key:
                if self._lists[list_key_index].selected != node.number:
                    self._lists[list_key_index].set_selected(node.number)
                return list_key_index
        var list_box = ListBox(False)
        list_box.set_selected(node.number)
        self._list_keys.append(node.key)
        self._lists.append(list_box^)
        # Parallel to ``_lists`` (a table has no mark, but a code view
        # after it indexes by the same slot).
        self._list_marks.append(-1)
        return len(self._lists) - 1

    def _vlist(mut self, node: UINode) -> Int:
        """A ``UI_LIST``'s ``ListBox``: its scroll and its selection,
        synced from the dialog's (a code view has none)."""
        var code = node.has(UI_CODE)
        for list_key_index in range(len(self._list_keys)):
            if self._list_keys[list_key_index] == node.key:
                if not code and self._selection_of(node, list_key_index) != node.text:
                    self._select(list_key_index, node)
                return list_key_index
        var list_box = ListBox(node.has(UI_MULTI))
        self._list_keys.append(node.key)
        self._lists.append(list_box^)
        self._list_marks.append(-1)
        var list_index = len(self._lists) - 1
        if code:
            self._lists[list_index].set_selected(-1)
        else:
            self._select(list_index, node)
        return list_index

    def _selection_of(self, node: UINode, index: Int) -> String:
        """List ``index``'s selection as its value (``ui_list_selection``)."""
        ref list_box = self._lists[index]
        if not node.has(UI_MULTI):
            return String(list_box.selected)
        return ui_list_selection(list_box.anchor(), list_box.selected, list_box.selected_indices())

    def _select(mut self, index: Int, node: UINode):
        var row = node.number
        var anchor = ui_list_anchor(node.text)
        if not self._lists[index].multi:
            self._lists[index].set_selected(row)
            return
        self._lists[index].set_selection(ui_list_selected(node.text), row, anchor, node.count)

    def _button(mut self, node: UINode, rect: Rect) -> Int:
        for button_key_index in range(len(self._button_keys)):
            if self._button_keys[button_key_index] == node.key:
                if self._buttons[button_key_index].label != _button_label(node):
                    self._buttons[button_key_index] = ShadowButton(_button_label(node), 0, 0)
                self._buttons[button_key_index].move_to(rect.a.x, rect.a.y)
                return button_key_index
        var b = ShadowButton(_button_label(node), 0, 0)
        b.move_to(rect.a.x, rect.a.y)
        self._button_keys.append(node.key)
        self._buttons.append(b^)
        return len(self._buttons) - 1

    # --- layout --------------------------------------------------------

    def _layout(mut self, root: UINode, screen: Rect):
        self._screen = screen
        self._cancel = root.key
        var body: Rect
        if self.embedded:
            self._frame = screen
            body = screen
        else:
            var size = grid_dialog_size(root, screen)
            self._frame = screen if self.fill else center_in(screen, size[0], size[1])
            body = Rect(
                self._frame.a.x + 1 + _MARGIN_X, self._frame.a.y + 1 + _MARGIN_Y,
                self._frame.b.x - 1 - _MARGIN_X, self._frame.b.y - 1 - _bottom_margin(root),
            )
        self._placed = List[_Placed]()
        _arrange(root, body, self._placed)
        # Widgets follow the tree; buttons learn where they are.
        # The widget helpers take ``mut self``, so the placed nodes are
        # lent out of ``self`` for the walk rather than copied one by one
        # (a list node carries all its rows) — on every paint and event.
        var placed = List[_Placed]()
        swap(placed, self._placed)
        for ref p in placed:
            if p.node.kind == UI_TEXT:
                _ = self._field(p.node)
            elif p.node.kind == UI_CHOICE:
                _ = self._drop(p.node)
            elif p.node.kind == UI_TABLE:
                _ = self._table_list(p.node)
            elif p.node.kind == UI_LIST:
                _ = self._vlist(p.node)
            elif p.node.kind == UI_BUTTON:
                _ = self._button(p.node, p.rect)
        swap(placed, self._placed)
        # Keep focus on something focusable that still exists.
        var keep = False
        var first = String("")
        for ref placed_node in self._placed:
            if _is_focusable(placed_node.node):
                if len(first.as_bytes()) == 0:
                    first = placed_node.node.key
                if placed_node.node.key == self.focus_key:
                    keep = True
        if not keep:
            self.focus_key = first
            # A field that takes the focus this way (the dialog opening)
            # starts fully selected, so typing replaces the seeded text.
            for field_key_index in range(len(self._field_keys)):
                if self._field_keys[field_key_index] == first:
                    self._fields[field_key_index].select_all()

    def frame(self) -> Rect:
        return self._frame

    def dragging(self) -> Bool:
        """A list in the form has the mouse until the button comes up."""
        for ref list in self._lists:
            if list.dragging():
                return True
        return False

    # --- paint ---------------------------------------------------------

    def paint(
        mut self, root: UINode, mut canvas: Canvas, screen: Rect,
        active: Bool = True,
    ):
        """Draw the dialog. ``active`` False draws it without focus — a
        dialog stacked under another one."""
        self._layout(root, screen)
        var bg = Attr(BLACK, LIGHT_GRAY)
        if self.embedded:
            bg = Attr(PANE_FG, PANE_BG)
        else:
            _ = paint_modal_frame(canvas, self._frame, bg)
        # Filling a host window, the window's own title bar has the title.
        if not self.embedded and len(root.text.as_bytes()) > 0 \
                and (self.own_title or not self.fill):
            paint_window_title(
                canvas, self._frame, String(" ") + root.text + String(" "), bg, bg,
            )
        var painter = Painter(self._frame)
        var popup = -1
        var popup_rect = Rect(0, 0, 0, 0)
        # Lent out of ``self`` for the walk, as in ``_layout``.
        var placed = List[_Placed]()
        swap(placed, self._placed)
        for ref p in placed:
            var focused = active and p.node.key == self.focus_key \
                and _is_focusable(p.node)
            var k = p.node.kind
            if k == UI_LABEL:
                var attr = bg
                if p.node.has(UI_SECONDARY):
                    attr = Attr(DARK_GRAY, bg.bg)
                elif p.node.has(UI_HEADING):
                    attr = Attr(BLUE, bg.bg)
                _ = painter.put_text(
                    canvas, p.rect.a, _fit(p.node.text, p.rect.width()), attr,
                )
            elif k == UI_TEXT:
                var fi = self._field(p.node)
                if p.node.enabled():
                    self._fields[fi].paint(canvas, p.rect, focused)
                    if not focused and len(self._fields[fi].text.as_bytes()) == 0:
                        _ = painter.put_text(
                            canvas, Point(p.rect.a.x + 1, p.rect.a.y),
                            _fit(p.node.placeholder, p.rect.width() - 1),
                            Attr(DARK_GRAY, CYAN),
                        )
                else:
                    painter.fill(canvas, p.rect, String(" "), Attr(DARK_GRAY, LIGHT_GRAY))
                    _ = painter.put_text(
                        canvas, p.rect.a, p.node.value, Attr(DARK_GRAY, LIGHT_GRAY),
                    )
            elif k == UI_CHECK:
                if p.node.enabled():
                    var checkbox = Checkbox(p.node.text, p.rect.a.x, p.rect.a.y, p.node.number != 0)
                    paint_checkbox(
                        canvas, checkbox, Attr(BLACK, CYAN), Attr(BLACK, GREEN), focused,
                        p.rect.b.x,
                    )
                else:
                    _ = painter.put_text(
                        canvas, p.rect.a,
                        String(" [") + (String("x") if p.node.number != 0 else String(" "))
                        + String("] ") + p.node.text,
                        Attr(DARK_GRAY, LIGHT_GRAY),
                    )
            elif k == UI_CHOICE:
                var di = self._drop(p.node)
                if p.node.enabled():
                    self._drops[di].paint(
                        canvas, p.rect, focused, Attr(WHITE, BLUE), Attr(BLACK, CYAN),
                    )
                    if self._drops[di].is_open:
                        popup = di
                        popup_rect = p.rect
                else:
                    painter.fill(canvas, p.rect, String(" "), Attr(DARK_GRAY, LIGHT_GRAY))
                    if p.node.number >= 0 and p.node.number < len(p.node.options):
                        _ = painter.put_text(
                            canvas, p.rect.a, String(" ") + p.node.options[p.node.number],
                            Attr(DARK_GRAY, LIGHT_GRAY),
                        )
            elif k == UI_BUTTON:
                var button_index = self._button(p.node, p.rect)
                var face = button_face(focused, p.node.enabled())
                if p.node.has(UI_DESTRUCTIVE) and p.node.enabled():
                    face = Attr(YELLOW if focused else WHITE, RED)
                paint_shadow_button(canvas, self._buttons[button_index], face, LIGHT_GRAY)
            elif k == UI_SEPARATOR:
                for x in range(p.rect.a.x, p.rect.b.x):
                    painter.set(canvas, x, p.rect.a.y, _sep_cell())
            elif k == UI_TABLE:
                self._paint_table(canvas, p.node, p.rect, focused)
            elif k == UI_LIST:
                self._paint_list(canvas, p.node, p.rect, focused)
            elif k == UI_PREVIEW:
                _paint_preview(canvas, painter, p.rect)
            elif k == UI_DOCK_PREVIEW:
                _paint_dock_preview(canvas, painter, p.rect, p.node.value)
            elif k == UI_TABS:
                self._paint_tabs(canvas, p.node, p.rect, focused)
        swap(placed, self._placed)
        # Open pop-ups overlay the rest.
        if popup >= 0:
            self._drops[popup].paint_popup(canvas, popup_rect, screen)
        if self._file_dialog.active:
            self._file_dialog.paint(canvas, screen)

    def _paint_table(mut self, mut canvas: Canvas, node: UINode, rect: Rect, focused: Bool):
        var widths = _column_widths(node)
        var painter = Painter(rect)
        # Header row.
        var x = rect.a.x + 1
        for option_index in range(len(node.options)):
            var w = widths[option_index] if option_index < len(widths) else 0
            _ = painter.put_text(
                canvas, Point(x, rect.a.y),
                _fit(node.options[option_index], w) if option_index + 1 < len(node.options) else node.options[option_index],
                Attr(DARK_GRAY, LIGHT_GRAY),
            )
            x += (widths[option_index] if option_index < len(widths) else 0) + 2
        var body = Rect(rect.a.x, rect.a.y + 1, rect.b.x, rect.b.y)
        var li = self._table_list(node)
        # Labels for the visible rows only, from the scroll offset.
        var first = self._lists[li].prepare(body, len(node.rows))
        var labels = List[String]()
        for row_index in range(first, min(first + body.height(), len(node.rows))):
            var line = String("")
            for c in range(len(node.rows[row_index])):
                var cell = node.rows[row_index][c]
                if node.has(UI_CHECKABLE) and c == 0:
                    cell = String("[x]") if cell == String("1") else String("[ ]")
                var w = widths[c] if c < len(widths) else 0
                if c + 1 < len(node.rows[row_index]):
                    cell = _fit(cell, w)
                line += cell
                if c + 1 < len(node.rows[row_index]):
                    line += String(" ") * (max(0, w - display_columns(cell)) + 2)
            labels.append(line^)
        self._lists[li].paint_rows(canvas, body, labels, focused, Attr(BLACK, CYAN))

    def _paint_list(mut self, mut canvas: Canvas, node: UINode, rect: Rect, focused: Bool):
        var li = self._vlist(node)
        var code = node.has(UI_CODE)
        var body_attr = Attr(SYN_IDENT, EDITOR_BG) if code else (
            Attr(PANE_FG, PANE_BG) if self.embedded else Attr(BLACK, CYAN)
        )
        if code and node.number != self._list_marks[li]:
            # A new line to show: put it at the golden-ratio line.
            self._list_marks[li] = node.number
            self._lists[li].scroll_to(node.number - rect.height() * 38 // 100)
        var first = self._lists[li].prepare(rect, node.count)
        # The primary text's column: as wide as the widest in the window,
        # but leaving room for the detail.
        var w0 = 0
        if not code:
            for ref row in node.rows:
                if len(row) > 0:
                    w0 = max(w0, display_columns(row[0]))
            w0 = min(w0, max(rect.width() // 2, 20))
        var labels = List[String]()
        var end = min(first + rect.height(), node.count)
        for row in range(first, end):
            var j = row - node.first
            if j < 0 or j >= len(node.rows):
                labels.append(String(""))
                continue
            labels.append(_list_label(node.rows[j], w0, code))
        self._lists[li].paint_rows(canvas, rect, labels, focused, body_attr)
        # Recolor on top: the marked line, the details, the spans.
        var clip = rect
        if ScrollBarArea.overflows(rect, node.count):
            clip = Rect(rect.a.x, rect.a.y, rect.b.x - canvas.scroll_bar_cells, rect.b.y)
        var painter = Painter(clip)
        for label_index in range(first, end):
            var j = label_index - node.first
            if j < 0 or j >= len(node.rows):
                continue
            var y = rect.a.y + (label_index - first)
            var selection = not code and self._lists[li].is_selected(label_index)
            var row_attr = body_attr
            if selection:
                row_attr = Attr(WHITE, BLUE) if focused else Attr(BLACK, GREEN)
            elif code and label_index == node.number:
                row_attr = Attr(BLACK, CYAN)
                painter.fill(canvas, Rect(rect.a.x, y, rect.b.x, y + 1), String(" "), row_attr)
                _ = painter.put_text(canvas, Point(rect.a.x + 1, y), labels[label_index - first], row_attr)
            ref cells = node.rows[j]
            if not code and len(cells) > 1 and not selection:
                _ = painter.put_text(
                    canvas, Point(rect.a.x + 1 + w0 + 2, y), cells[1],
                    Attr(DARK_GRAY, body_attr.bg),
                )
            for span_index in range(len(node.spans)):
                ref span = node.spans[span_index]
                if span.row != label_index or span.col >= len(cells) or span.col > 1:
                    continue
                var text = cells[span.col]
                var bytes = text.as_bytes()
                var a = max(0, min(span.start, len(bytes)))
                var e = max(a, min(span.end, len(bytes)))
                if e <= a:
                    continue
                var cell_x = rect.a.x + 1 + (0 if span.col == 0 else w0 + 2)
                var x = cell_x + _code_columns(String(StringSpan(unsafe_from_utf8=bytes[:a])))
                if span.col == 0 and not code and x >= cell_x + w0:
                    continue
                var attr = row_attr
                if span.fg >= UI_TONE:
                    if not selection:
                        attr = attr.with_fg(tone_color(span.fg - UI_TONE))
                elif span.fg >= UI_RGB:
                    attr = attr.with_fg_rgb(UInt32(span.fg & 0xFFFFFF))
                elif span.fg >= 0 and not selection:
                    attr = attr.with_fg(UInt8(span.fg))
                if span.bg >= UI_RGB:
                    attr = attr.with_bg_rgb(UInt32(span.bg & 0xFFFFFF))
                elif span.bg >= 0:
                    attr = attr.with_bg(UInt8(span.bg))
                var piece = String(StringSpan(unsafe_from_utf8=bytes[a:e])).replace(
                    String("\t"), String("    "),
                )
                if span.col == 0 and not code:
                    piece = truncate_to_columns(piece, max(0, cell_x + w0 - x))
                _ = painter.put_text(canvas, Point(x, y), piece, attr)

    def _list_nav(mut self, node: UINode, event: Event, page: Int, mut out: List[UIEvent]):
        """Up / Down / Page / Home / End on list ``node``: report the new
        selection (with Shift on a ``UI_MULTI`` list, the range)."""
        var li = self._vlist(node)
        var before = self._selection_of(node, li)
        var local_event = event
        if not node.has(UI_MULTI):
            local_event.mods = local_event.mods & ~MOD_SHIFT
        _ = self._lists[li].handle_nav_key(local_event, node.count, page)
        self._report_selection(node, li, before, out)

    def _report_selection(
        self, node: UINode, li: Int, before: String, mut out: List[UIEvent],
    ):
        var now = self._selection_of(node, li)
        if now != before:
            out.append(ui_set(node.key, now))

    def _nav_list_index(self) -> Int:
        """The placed list a ``UI_NAV`` field drives: the first one that
        isn't a code view."""
        for placed_node_index in range(len(self._placed)):
            ref n = self._placed[placed_node_index].node
            if n.kind == UI_LIST and not n.has(UI_CODE):
                return placed_node_index
        return -1

    def _tab_spans(self, node: UINode, rect: Rect) -> List[Tuple[Int, Int]]:
        var out = List[Tuple[Int, Int]]()
        var x = rect.a.x
        for ref child in node.children:
            var width = display_columns(child.text) + 2
            out.append((x, x + width))
            x += width + 1
        return out^

    def _paint_tabs(self, mut canvas: Canvas, node: UINode, rect: Rect, focused: Bool):
        var painter = Painter(rect)
        var spans = self._tab_spans(node, rect)
        for child_index in range(len(node.children)):
            var attr = Attr(BLACK, LIGHT_GRAY)
            if child_index == node.number:
                attr = Attr(BLACK, GREEN) if focused else Attr(WHITE, BLUE)
            _ = painter.put_text(
                canvas, Point(spans[child_index][0], rect.a.y),
                String(" ") + node.children[child_index].text + String(" "), attr,
            )

    # --- input ---------------------------------------------------------

    def _focusables(self) -> List[String]:
        var out = List[String]()
        for ref placed_node in self._placed:
            if _is_focusable(placed_node.node):
                out.append(placed_node.node.key)
        return out^

    def _focused(self) -> Int:
        for placed_node_index in range(len(self._placed)):
            if self._placed[placed_node_index].node.key == self.focus_key \
                    and _is_focusable(self._placed[placed_node_index].node):
                return placed_node_index
        return -1

    def _cycle(mut self, backward: Bool):
        self._close_drop()
        var keys = self._focusables()
        if len(keys) == 0:
            return
        var at = 0
        for key_index in range(len(keys)):
            if keys[key_index] == self.focus_key:
                at = key_index
        at = (at + len(keys) - 1) % len(keys) if backward else (at + 1) % len(keys)
        self.focus_key = keys[at]

    def _close_drop(mut self):
        for ref drop in self._drops:
            drop.close()

    def _default_action(self) -> String:
        for ref placed_node in self._placed:
            ref n = placed_node.node
            if n.kind == UI_BUTTON and n.has(UI_DEFAULT) and n.enabled():
                return n.key
        return String("")

    def handle_event(
        mut self, root: UINode, event: Event, screen: Rect,
    ) -> List[UIEvent]:
        """Route ``event`` and report what it did. Every event is the
        dialog's while it's open (modal)."""
        self._layout(root, screen)
        var out = List[UIEvent]()
        if self._file_dialog.active:
            # Browse's file dialog is modal over the form.
            if event.kind == EVENT_KEY:
                _ = self._file_dialog.handle_key(event)
            elif event.kind == EVENT_MOUSE:
                _ = self._file_dialog.handle_mouse(event, screen)
            if self._file_dialog.submitted:
                out.append(ui_set(self._browse_key, self._file_dialog.selected_path))
                self.focus_key = self._browse_key
                self._file_dialog.close()
            return out^
        # Where each list's view starts, to report the ones that move.
        var tops = List[Int]()
        for ref list in self._lists:
            tops.append(list.scroll())
        if event.kind == EVENT_KEY:
            self._key(event, out)
        elif event.kind == EVENT_MOUSE:
            self._mouse(event, out)
        for list_index in range(min(len(tops), len(self._lists))):
            if self._lists[list_index].scroll() != tops[list_index]:
                out.append(ui_set(
                    self._list_keys[list_index] + String("@top"), String(self._lists[list_index].scroll()),
                ))
        # A Browse button is the grid's own business: open the file dialog
        # at the field's directory.
        var kept = List[UIEvent]()
        for ref current_event in out:
            if current_event.is_action and current_event.key.startswith(_BROWSE_PREFIX):
                var key = String(StringSpan(
                    unsafe_from_utf8=current_event.key.as_bytes()[len(String(_BROWSE_PREFIX).as_bytes()):]
                ))
                var seed = String("")
                for ref placed_node in self._placed:
                    if placed_node.node.key == key:
                        seed = placed_node.node.value
                self._browse_key = key
                self._file_dialog.open(_browse_seed(seed))
            else:
                kept.append(current_event.copy())
        return kept^

    def _key(mut self, event: Event, mut out: List[UIEvent]):
        var key = event.key
        var fi = self._focused()
        # An open pop-up takes the keys first.
        for drop_index in range(len(self._drops)):
            if self._drops[drop_index].is_open:
                if key == KEY_ESC:
                    self._drops[drop_index].close()
                    return
                var before = self._drops[drop_index].index
                _ = self._drops[drop_index].handle_key(event)
                if self._drops[drop_index].index != before or not self._drops[drop_index].is_open:
                    out.append(ui_set(self._drop_keys[drop_index], String(self._drops[drop_index].index)))
                return
        if key == KEY_ESC:
            if not self.embedded:
                out.append(ui_act(self._cancel))
            return
        if key == KEY_TAB:
            if not self.embedded:
                self._cycle((event.mods & MOD_SHIFT) != 0)
            return
        if fi < 0:
            if key == KEY_ENTER:
                var d = self._default_action()
                if len(d.as_bytes()) > 0:
                    out.append(ui_act(d))
            return
        var n = self._placed[fi].node.copy()
        var kind = n.kind
        # One-key answers (Cancel / Delete / Save) outside text fields.
        if kind != UI_TEXT and (event.mods & (MOD_CTRL | MOD_META | MOD_ALT)) == 0 \
                and key >= 0x21 and key < 0x7F:
            var ch = key | 0x20 if key >= 0x41 and key <= 0x5A else key
            for ref placed_node in self._placed:
                ref b = placed_node.node
                if b.kind == UI_BUTTON and b.has(UI_HOTKEY) and b.enabled():
                    var bytes = b.text.as_bytes()
                    if len(bytes) > 0:
                        var first = UInt32(bytes[0])
                        if first >= 0x41 and first <= 0x5A:
                            first |= 0x20
                        if first == ch:
                            out.append(ui_act(b.key))
                            return
        if kind == UI_TEXT and n.has(UI_NAV):
            var target = self._nav_list_index()
            if target >= 0:
                var list_node = self._placed[target].node.copy()
                if key == KEY_UP or key == KEY_DOWN or key == KEY_PAGEUP \
                        or key == KEY_PAGEDOWN:
                    var page = max(self._placed[target].rect.height() - 1, 1)
                    self._list_nav(list_node, event, page, out)
                    return
                if key == KEY_ENTER and len(list_node.value.as_bytes()) > 0:
                    out.append(ui_act(list_node.value))
                    return
        if kind == UI_TEXT:
            if key == KEY_ENTER:
                var d = self._default_action()
                if len(d.as_bytes()) > 0:
                    out.append(ui_act(d))
                return
            var field_index = self._field(n)
            var before = self._fields[field_index].text
            _ = self._fields[field_index].handle_key(event)
            if self._fields[field_index].text != before:
                out.append(ui_set(n.key, self._fields[field_index].text))
            return
        if kind == UI_CHECK:
            if key == KEY_SPACE or key == KEY_ENTER:
                out.append(ui_set(n.key, String("0") if n.number != 0 else String("1")))
            return
        if kind == UI_CHOICE:
            var drop_index = self._drop(n)
            if key == KEY_ENTER or key == KEY_SPACE:
                self._drops[drop_index].toggle()
                return
            var before = self._drops[drop_index].index
            _ = self._drops[drop_index].handle_key(event)
            if self._drops[drop_index].index != before:
                out.append(ui_set(n.key, String(self._drops[drop_index].index)))
            return
        if kind == UI_BUTTON:
            if key == KEY_ENTER or key == KEY_SPACE:
                out.append(ui_act(n.key))
            elif key == KEY_LEFT or key == KEY_RIGHT:
                self._cycle(key == KEY_LEFT)
            return
        if kind == UI_TABS:
            if key == KEY_LEFT and n.number > 0:
                out.append(ui_set(n.key, String(n.number - 1)))
            elif key == KEY_RIGHT and n.number + 1 < len(n.children):
                out.append(ui_set(n.key, String(n.number + 1)))
            return
        if kind == UI_LIST:
            if key == KEY_ENTER:
                if len(n.value.as_bytes()) > 0:
                    out.append(ui_act(n.value))
                return
            var page = max(self._placed[fi].rect.height() - 1, 1)
            self._list_nav(n, event, page, out)
            return
        if kind == UI_TABLE:
            if key == KEY_ENTER:
                if len(n.value.as_bytes()) > 0:
                    out.append(ui_act(n.value))
                else:
                    var d = self._default_action()
                    if len(d.as_bytes()) > 0:
                        out.append(ui_act(d))
                return
            if key == KEY_SPACE and n.has(UI_CHECKABLE):
                if n.number >= 0:
                    out.append(ui_act(String("toggle:") + String(n.number)))
                return
            if is_type_ahead_key(event) and key != KEY_SPACE:
                # Type-to-jump on the row's first text column.
                var labels = List[String]()
                var col = 1 if n.has(UI_CHECKABLE) else 0
                for row_index in range(len(n.rows)):
                    labels.append(n.rows[row_index][col] if col < len(n.rows[row_index]) else String(""))
                var hit = type_ahead_pick(
                    self._type_ahead, labels, String(chr(Int(key))),
                )
                if hit >= 0 and hit != n.number:
                    out.append(ui_set(n.key, String(hit)))
                return
            var list_index = self._table_list(n)
            var page = max(self._placed[fi].rect.height() - 2, 1)
            _ = self._lists[list_index].handle_nav_key(event, len(n.rows), page)
            if self._lists[list_index].selected != n.number:
                out.append(ui_set(n.key, String(self._lists[list_index].selected)))
            return

    def _mouse(mut self, event: Event, mut out: List[UIEvent]):
        if not self.embedded and close_button_clicked(self._frame, event):
            out.append(ui_act(self._cancel))
            return
        # Buttons track their own press → release.
        for placed_node_index in range(len(self._placed)):
            var p = self._placed[placed_node_index].copy()
            if p.node.kind != UI_BUTTON or not p.node.enabled():
                continue
            var button_index = self._button(p.node, p.rect)
            if self._buttons[button_index].handle_mouse(event) == BUTTON_FIRED:
                self.focus_key = p.node.key
                out.append(ui_act(p.node.key))
                return
        # An open pop-up overlays everything.
        for placed_node_index in range(len(self._placed)):
            var p = self._placed[placed_node_index].copy()
            if p.node.kind != UI_CHOICE:
                continue
            var di = self._drop(p.node)
            if not self._drops[di].is_open:
                continue
            var before = self._drops[di].index
            var hit = self._drops[di].handle_mouse(p.rect, self._screen, event)
            if self._drops[di].index != before:
                out.append(ui_set(p.node.key, String(self._drops[di].index)))
            if hit == DROPDOWN_HIT_POPUP or hit == DROPDOWN_HIT_BODY:
                return
        # A scroll-bar drag takes every event up to the release.
        for placed_node_index in range(len(self._placed)):
            var p = self._placed[placed_node_index].copy()
            if p.node.kind != UI_LIST:
                continue
            var li = self._vlist(p.node)
            if self._lists[li].dragging():
                var before = self._selection_of(p.node, li)
                if self._lists[li].handle_mouse_drag(event, p.rect, p.node.count):
                    if not p.node.has(UI_CODE):
                        self._report_selection(p.node, li, before, out)
                    return
        # A drag continues in the field it started in.
        var fi = self._focused()
        if event.motion and fi >= 0 and self._placed[fi].node.kind == UI_TEXT:
            var focused = self._placed[fi].copy()
            var field_index = self._field(focused.node)
            _ = self._fields[field_index].handle_mouse(event, focused.rect)
            return
        var press = event.button == MOUSE_BUTTON_LEFT and event.pressed and not event.motion
        for placed_node_index in range(len(self._placed) - 1, -1, -1):
            var p = self._placed[placed_node_index].copy()
            if not p.rect.contains(event.pos) or not p.node.enabled():
                continue
            var kind = p.node.kind
            if kind == UI_LIST:
                var li = self._vlist(p.node)
                var code = p.node.has(UI_CODE)
                if press and not code:
                    self.focus_key = p.node.key
                var before = self._selection_of(p.node, li)
                var on_row = not self._lists[li].on_bar(event.pos)
                if self._lists[li].handle_mouse_press(event, p.rect, p.node.count):
                    if code:
                        # A code view only scrolls.
                        self._lists[li].set_selected(-1)
                        self._lists[li].end_row_drag()
                        return
                    self._report_selection(p.node, li, before, out)
                    if press and on_row and len(p.node.value.as_bytes()) > 0 \
                            and (event.click_count >= 2 or p.node.has(UI_CLICK)):
                        out.append(ui_act(p.node.value))
                return
            if kind == UI_TABLE:
                # Wheel or click: the list scrolls / selects itself.
                var body = Rect(p.rect.a.x, p.rect.a.y + 1, p.rect.b.x, p.rect.b.y)
                var li = self._table_list(p.node)
                if press:
                    self.focus_key = p.node.key
                if self._lists[li].handle_mouse_press(event, body, len(p.node.rows)):
                    var selection = self._lists[li].selected
                    if selection != p.node.number:
                        out.append(ui_set(p.node.key, String(selection)))
                    if press and p.node.has(UI_CHECKABLE) and selection >= 0 \
                            and event.pos.x < body.a.x + 5:
                        out.append(ui_act(String("toggle:") + String(selection)))
                    elif press and event.click_count >= 2 \
                            and len(p.node.value.as_bytes()) > 0:
                        out.append(ui_act(p.node.value))
                return
            if not press:
                continue
            if kind == UI_TEXT:
                self.focus_key = p.node.key
                var input_index = self._field(p.node)
                _ = self._fields[input_index].handle_mouse(event, p.rect)
                return
            if kind == UI_CHECK:
                self.focus_key = p.node.key
                out.append(ui_set(p.node.key, String("0") if p.node.number != 0 else String("1")))
                return
            if kind == UI_CHOICE:
                self.focus_key = p.node.key
                var di = self._drop(p.node)
                _ = self._drops[di].handle_mouse(p.rect, self._screen, event)
                return
            if kind == UI_TABS:
                self.focus_key = p.node.key
                var spans = self._tab_spans(p.node, p.rect)
                for span_index in range(len(spans)):
                    if event.pos.x >= spans[span_index][0] and event.pos.x < spans[span_index][1]:
                        if span_index != p.node.number:
                            out.append(ui_set(p.node.key, String(span_index)))
                return
            return


def tone_color(tone: Int) -> UInt8:
    """A ``TONE_*`` in cells: the theme's palette color for it."""
    if tone == TONE_GOOD:
        return LIGHT_GREEN
    if tone == TONE_WARN:
        return YELLOW
    if tone == TONE_BAD:
        return LIGHT_RED
    if tone == TONE_ATTENTION:
        return LIGHT_YELLOW
    return DARK_GRAY


def _code_columns(text: String) -> Int:
    """Cells ``text`` takes in a list row, tabs drawn as four spaces."""
    return display_columns(text.replace(String("\t"), String("    ")))


def _list_label(cells: List[String], w0: Int, code: Bool) -> String:
    """A list row as plain text: the primary cell (cut to ``w0`` columns)
    and the detail two columns after it; a code line as is."""
    if len(cells) == 0:
        return String("")
    var primary = cells[0].replace(String("\t"), String("    "))
    if code or len(cells) < 2:
        return primary^
    var p = _fit(primary, w0)
    return p + String(" ") * (max(0, w0 - display_columns(p)) + 2) + cells[1]


def _preview_lines() -> List[List[Tuple[String, UInt8]]]:
    """The sample code a preview shows — the same lines as the native one
    (``CodePreview`` in TurboKod.swift), as (text, palette slot) runs."""
    var fg = EDITOR_FG
    return [
        [(String("# A taste of your editor"), SYN_COMMENT)],
        [(String("@"), SYN_DECORATOR), (String("dataclass"), SYN_DECORATOR)],
        [(String("class"), SYN_KEYWORD), (String(" "), fg), (String("Point"), SYN_IDENT),
         (String(":"), SYN_OPERATOR)],
        [(String("    x"), fg), (String(":"), SYN_OPERATOR), (String(" "), fg),
         (String("int"), SYN_KEYWORD), (String(" = "), SYN_OPERATOR), (String("0"), SYN_NUMBER)],
        [(String(""), fg)],
        [(String("def"), SYN_KEYWORD), (String(" "), fg), (String("greet"), SYN_IDENT),
         (String("("), SYN_OPERATOR), (String("name"), fg), (String(")"), SYN_OPERATOR),
         (String(":"), SYN_OPERATOR)],
        [(String("    count"), fg), (String(" = "), SYN_OPERATOR), (String("42"), SYN_NUMBER)],
        [(String("    return"), SYN_KEYWORD), (String(" "), fg),
         (String('f"Hello, {name}!"'), SYN_STRING)],
    ]


def _paint_preview(mut canvas: Canvas, painter: Painter, rect: Rect):
    """Sample code in palette slots, so it retints with the live theme."""
    painter.fill(canvas, rect, String(" "), Attr(EDITOR_FG, EDITOR_BG))
    var lines = _preview_lines()
    for y in range(min(len(lines), rect.height())):
        var x = rect.a.x + 1
        for ref line in lines[y]:
            x += painter.put_text(
                canvas, Point(x, rect.a.y + y), line[0],
                Attr(line[1], EDITOR_BG),
            )


def _paint_dock_preview(
    mut canvas: Canvas, painter: Painter, rect: Rect, order: String,
):
    """The docked edges' cut order in miniature: a box per edge, named,
    in the panes' colors, around the editors' box in theirs."""
    for reg in dock_preview_regions(order, rect):
        var edge = reg[0]
        var box = reg[1]
        if box.width() < 2 or box.height() < 2:
            continue
        var editor = edge == DOCK_PREVIEW_EDITOR
        var attr = Attr(EDITOR_FG, EDITOR_BG) if editor \
            else Attr(PANE_FG, PANE_BG)
        painter.fill(canvas, box, String(" "), attr)
        painter.draw_box(canvas, box, attr, False)
        var name = String("Editor") if editor else edge_title(edge)
        if box.width() - 2 < display_columns(name):
            name = _edge_initial(edge)
        var x = box.a.x + (box.width() - display_columns(name)) // 2
        var y = box.a.y + box.height() // 2
        _ = painter.put_text(canvas, Point(x, y), name, attr)



def _edge_initial(edge: UInt8) -> String:
    if edge == DOCK_PREVIEW_EDITOR:
        return String("E")
    if edge == EDGE_LEFT:
        return String("L")
    if edge == EDGE_RIGHT:
        return String("R")
    if edge == EDGE_TOP:
        return String("T")
    return String("B")


def _sep_cell() -> Cell:
    return Cell(String("─"), Attr(DARK_GRAY, LIGHT_GRAY), 1)

