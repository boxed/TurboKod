"""Declarative UI: one description of a dialog, two projections.

A dialog describes itself as a tree of ``UINode``s — stacks, form rows,
labels, text fields, checkboxes, choices, tables, buttons — built fresh
from its state each frame (``ui()``). Two projectors turn the same tree
into a UI:

* the grid projector (``ui_grid.GridForm``) lays it out in cells and runs
  focus, keys and mouse with the existing widgets — the terminal and the
  classic look;
* the native projector (``TurboKod.swift``, ``DeclarativeController``)
  builds AppKit views from ``ui_to_json`` — the macOS-style UI.

Both report what the user did the same way: ``set(key, value)`` for an
edit and ``act(id)`` for a button, which the dialog applies through its
``ui_set`` / ``ui_act`` — the only code that touches its state. Values
cross as strings: a checkbox is ``"1"`` / ``"0"``, a choice or a table
selection its index.

Kept free of widgets and the canvas, so a dialog module can build its tree
without pulling in either projector.
"""

from std.collections.list import List

from .json import (
    JsonValue, json_array, json_int, json_object, json_str,
)


# --- node kinds ---------------------------------------------------------------


enum UIKind(ImplicitlyCopyable, Equatable, Writable):
    """What a ``UINode`` is. Its own type: the ``UI_*`` flags below are
    ``Int`` bits, and a kind used to share their values."""

    case dialog
    case vstack
    case hstack
    case form
    case row
    case tabs
    case label
    case text
    case check
    case choice
    case table
    case button
    case separator
    case spacer
    case preview
    case dock_preview
    case list

    def name(self) -> String:
        """The kind as the native projector's JSON spells it."""
        match self:
            case .dialog:
                return String("dialog")
            case .vstack:
                return String("vstack")
            case .hstack:
                return String("hstack")
            case .form:
                return String("form")
            case .row:
                return String("row")
            case .tabs:
                return String("tabs")
            case .label:
                return String("label")
            case .text:
                return String("text")
            case .check:
                return String("check")
            case .choice:
                return String("choice")
            case .table:
                return String("table")
            case .button:
                return String("button")
            case .separator:
                return String("separator")
            case .spacer:
                return String("spacer")
            case .preview:
                return String("preview")
            case .dock_preview:
                return String("dock_preview")
            case .list:
                return String("list")


comptime UI_DIALOG = UIKind.dialog
"""Root: ``text`` is the title, ``key`` the action Esc / the close box run;
one child, the body."""
comptime UI_VSTACK = UIKind.vstack
comptime UI_HSTACK = UIKind.hstack
comptime UI_FORM = UIKind.form
"""Rows of ``UI_ROW``: labels right-aligned in one column, controls in the
next; ``number`` blank rows between rows (where there's room)."""
comptime UI_ROW = UIKind.row
"""One form row: ``text`` is the label, the one child the control."""
comptime UI_TABS = UIKind.tabs
"""``key`` binds the selected page index (``number``); each child is a
page whose ``text`` is its tab label."""
comptime UI_LABEL = UIKind.label
comptime UI_TEXT = UIKind.text
"""Single-line text field bound to ``key``; ``value`` is its text;
``number``, when set, the characters it's sized for (it doesn't stretch)."""
comptime UI_CHECK = UIKind.check
comptime UI_CHOICE = UIKind.choice
"""Pop-up choice bound to ``key``: ``options``, selected ``number``."""
comptime UI_TABLE = UIKind.table
"""Rows of cells (``rows``) under ``options`` as column titles; ``key``
binds the selected row (``number``); ``value`` is the action a double-click
/ Return runs (may be empty); ``height`` the rows it wants to show."""
comptime UI_BUTTON = UIKind.button
"""``key`` is the action it runs; ``text`` its label."""
comptime UI_SEPARATOR = UIKind.separator
comptime UI_SPACER = UIKind.spacer
"""Takes the spare height of a ``UI_VSTACK``."""
comptime UI_PREVIEW = UIKind.preview
"""A few lines of sample code in the live theme's editor colors: ``text``
is the font label, ``number`` the font size (0 = its default), ``options``
the built-in font labels, ``value`` a token that changes whenever the
palette does (so a projector knows to repaint)."""
comptime UI_DOCK_PREVIEW = UIKind.dock_preview
"""A miniature of the docked edges cutting the window in the order
``value`` (``config.dock_order``): every edge holding a panel, and the
editors in what's left (``dock_preview_regions``)."""
comptime UI_LIST = UIKind.list
"""A list too long to send whole (Quick Open's files, a file's lines):
``count`` rows in all, of which ``rows`` holds the ones from ``first`` on —
the window around what's on screen. Each projector reports where its view
is with ``set("<key>@top", row)``, and the dialog sends the rows around it
next frame (``ListWindow``). Row cells are a primary text and an optional
detail (drawn de-emphasized); ``spans`` color byte ranges of a cell. ``key``
binds the selected row (``number``; with ``UI_MULTI`` ``"<anchor>:<row>"``
for a range, and ``"<anchor>:<row>:<r>,<r>,…"`` listing the rows when the
selection isn't one range — a Cmd-click; see ``ui_list_selection``);
``value`` is the action double-click / Return runs.
With ``UI_CODE`` it's a code view: monospace on the editor colors, no
selection, ``number`` the line to mark and reveal."""


# --- flags --------------------------------------------------------------------

comptime UI_DISABLED    = 1 << 0
comptime UI_DEFAULT     = 1 << 1
"""Button: what Return runs when focus is on a text field (and it's drawn
as the default)."""
comptime UI_CANCEL      = 1 << 2
"""Button: answers Esc (the dialog's cancel action is the same id)."""
comptime UI_DESTRUCTIVE = 1 << 3
comptime UI_CENTER      = 1 << 4
"""Stack: center its children (a button row)."""
comptime UI_SECONDARY   = 1 << 5
"""Label: de-emphasized (hints, notes)."""
comptime UI_HEADING     = 1 << 6
"""Label: a section heading."""
comptime UI_HOTKEY      = 1 << 7
"""Button: its label's first letter presses it while focus isn't in a text
field (the confirm dialogs' one-key answers)."""
comptime UI_CHECKABLE   = 1 << 8
"""Table: the first cell of each row is "1" / "0" and shows as a checkbox;
Space or a click on it runs ``toggle:<row>``."""
comptime UI_BROWSE      = 1 << 9
"""Text: a file path, with a Browse button beside it that picks one (the
grid's file dialog, natively an open panel) and sets the field."""
comptime UI_NAV         = 1 << 10
"""Text: the search field of the dialog's list — Up / Down / Page Up /
Page Down move the list's selection and Return runs its action, while the
typing stays in the field (a picker)."""
comptime UI_MULTI       = 1 << 11
"""List: the selection can be several rows — a Shift range, or rows picked
one by one with Cmd-click (``ui_list_selection``)."""
comptime UI_CODE        = 1 << 12
"""List: a code view (see ``UI_LIST``)."""
comptime UI_LARGE       = 1 << 13
"""Dialog: takes most of the window instead of its natural size (a
picker, whose list should show as many rows as fit)."""
comptime UI_CLICK       = 1 << 14
"""List: a single click on a row runs its action too, not only a double
click or Return — a switcher, such as the Tasks panel."""


trait UIDialog:
    """What a declarative dialog answers its projectors with: an edit to
    one of its fields, and a button or command. ``apply_ui_events``
    (``ui_grid.mojo``) feeds a dialog its events through these."""

    def ui_set(mut self, key: String, value: String): ...

    def ui_act(mut self, id: String): ...


@fieldwise_init
struct UISpan(ImplicitlyCopyable, Movable):
    """A colored byte range ``[start, end)`` of cell ``col`` of list row
    ``row`` (absolute). ``fg`` / ``bg``: -1 for none, a palette index
    (0..255, so it follows the theme), ``UI_RGB | 0xRRGGBB``, or (``fg``
    only) ``UI_TONE | TONE_*``."""
    var row: Int
    var col: Int
    var start: Int
    var end: Int
    var fg: Int
    var bg: Int


comptime UI_RGB = 1 << 24
"""``UISpan`` color tag: the low 24 bits are an RGB value."""
comptime UI_TONE = 1 << 25
"""``UISpan`` color tag: the low bits are a ``TONE_*`` — what the color
means rather than which one, so each look picks its own (the theme's bright
green in cells, the system green on macOS, a dark green on Platinum's white
list well)."""
comptime TONE_GOOD = 1
comptime TONE_WARN = 2
comptime TONE_BAD = 3
comptime TONE_DIM = 4
comptime TONE_ATTENTION = 5


struct UINode(Copyable, Movable, Deinitable):
    var kind: UIKind
    var key: String
    var text: String
    var value: String
    var placeholder: String
    var options: List[String]
    var rows: List[List[String]]
    var number: Int
    var height: Int
    var flags: Int
    var children: List[UINode]
    var count: Int
    var first: Int
    var spans: List[UISpan]

    def __init__(out self, kind: UIKind):
        self.kind = kind
        self.key = String("")
        self.text = String("")
        self.value = String("")
        self.placeholder = String("")
        self.options = List[String]()
        self.rows = List[List[String]]()
        self.number = 0
        self.height = 0
        self.flags = 0
        self.children = List[UINode]()
        self.count = 0
        self.first = 0
        self.spans = List[UISpan]()

    def __deinit__(deinit self):
        # Deliberately empty — the recursive ``List[UINode]`` field needs an
        # explicit ``__deinit__`` to break the conformance cycle (see the same
        # note on ``JsonValue``). Fields are still destroyed afterwards.
        pass

    def has(self, flag: Int) -> Bool:
        return (self.flags & flag) != 0

    def enabled(self) -> Bool:
        return not self.has(UI_DISABLED)


# --- builders -----------------------------------------------------------------


def ui_dialog(var title: String, var cancel: String, var body: UINode) -> UINode:
    var node = UINode(UI_DIALOG)
    node.text = title^
    node.key = cancel^
    node.children.append(body^)
    return node^


def ui_vstack(var children: List[UINode], spacing: Int = 1) -> UINode:
    var node = UINode(UI_VSTACK)
    node.children = children^
    node.number = spacing
    return node^


def ui_hstack(
    var children: List[UINode], spacing: Int = 2, center: Bool = False,
) -> UINode:
    var node = UINode(UI_HSTACK)
    node.children = children^
    node.number = spacing
    if center:
        node.flags |= UI_CENTER
    return node^


def ui_buttons(var children: List[UINode]) -> UINode:
    """The dialog's button row: centered, the usual gap."""
    return ui_hstack(children^, 2, True)


def ui_form(var rows: List[UINode], spacing: Int = 1) -> UINode:
    var node = UINode(UI_FORM)
    node.children = rows^
    node.number = spacing
    return node^


def ui_row(var label: String, var control: UINode) -> UINode:
    var node = UINode(UI_ROW)
    node.text = label^
    node.children.append(control^)
    return node^


def ui_tabs(var key: String, selected: Int, var pages: List[UINode]) -> UINode:
    var node = UINode(UI_TABS)
    node.key = key^
    node.number = selected
    node.children = pages^
    return node^


def ui_page(var label: String, var body: UINode) -> UINode:
    var node = UINode(UI_VSTACK)
    node.text = label^
    node.children.append(body^)
    node.number = 0
    return node^


def ui_label(var text: String, flags: Int = 0) -> UINode:
    var node = UINode(UI_LABEL)
    node.text = text^
    node.flags = flags
    return node^


def ui_text(
    var key: String, var value: String,
    var placeholder: String = String(""), enabled: Bool = True,
    width: Int = 0,
) -> UINode:
    var node = UINode(UI_TEXT)
    node.key = key^
    node.value = value^
    node.placeholder = placeholder^
    node.number = width
    if not enabled:
        node.flags |= UI_DISABLED
    return node^


def ui_path(
    var key: String, var value: String,
    var placeholder: String = String(""), enabled: Bool = True,
) -> UINode:
    """A text field for a file path, with a Browse button."""
    var n = ui_text(key^, value^, placeholder^, enabled)
    n.flags |= UI_BROWSE
    return n^


def ui_check(
    var key: String, var label: String, on: Bool, enabled: Bool = True,
) -> UINode:
    var node = UINode(UI_CHECK)
    node.key = key^
    node.text = label^
    node.number = 1 if on else 0
    if not enabled:
        node.flags |= UI_DISABLED
    return node^


def ui_choice(
    var key: String, var options: List[String], selected: Int,
    enabled: Bool = True,
) -> UINode:
    var node = UINode(UI_CHOICE)
    node.key = key^
    node.options = options^
    node.number = selected
    if not enabled:
        node.flags |= UI_DISABLED
    return node^


def ui_table(
    var key: String, var columns: List[String], var rows: List[List[String]],
    selected: Int, var activate: String = String(""), height: Int = 8,
    checkable: Bool = False,
) -> UINode:
    var node = UINode(UI_TABLE)
    node.key = key^
    node.options = columns^
    node.rows = rows^
    node.number = selected
    node.value = activate^
    node.height = height
    if checkable:
        node.flags |= UI_CHECKABLE
    return node^


def ui_list(
    var key: String, count: Int, first: Int, var rows: List[List[String]],
    var selected: String, var activate: String = String(""), height: Int = 8,
    flags: Int = 0, var spans: List[UISpan] = List[UISpan](),
) -> UINode:
    """See ``UI_LIST``. ``selected`` is the row index as text, or
    ``"<anchor>:<row>"`` for a ``UI_MULTI`` range."""
    var node = UINode(UI_LIST)
    node.key = key^
    node.count = count
    node.first = first
    node.rows = rows^
    node.text = selected^
    node.number = ui_list_row(node.text)
    node.value = activate^
    node.height = height
    node.flags = flags
    node.spans = spans^
    return node^


def _selection_parts(selected: String) -> List[String]:
    var out = List[String]()
    var parts = selected.split(":")
    for ref part in parts:
        out.append(String(part))
    return out^


def ui_list_row(selected: String) -> Int:
    """The row a list's selection value names (its moving end)."""
    var parts = _selection_parts(selected)
    return ui_int(parts[1] if len(parts) > 1 else parts[0])


def ui_list_anchor(selected: String) -> Int:
    """The fixed end of a list's selection range (its row when single)."""
    return ui_int(_selection_parts(selected)[0])


def ui_list_selected(selected: String) -> List[Int]:
    """Every selected row, ascending: the listed ones, else the range."""
    var out = List[Int]()
    var parts = _selection_parts(selected)
    if len(parts) > 2:
        var rows = parts[2].split(",")
        for ref row in rows:
            var r = ui_int(String(row))
            if r >= 0:
                out.append(r)
        sort(out)
        return out^
    var row = ui_list_row(selected)
    var anchor = ui_list_anchor(selected)
    if row < 0:
        return out^
    if anchor < 0:
        anchor = row
    for r in range(min(anchor, row), max(anchor, row) + 1):
        out.append(r)
    return out^


def ui_list_selection(anchor: Int, row: Int, rows: List[Int]) -> String:
    """A ``UI_MULTI`` list's selection value: ``row`` alone, the range
    ``anchor:row``, or — when ``rows`` isn't that range — the rows listed
    after it. Every projector reports a selection this way."""
    var lo = min(anchor, row) if anchor >= 0 else row
    var hi = max(anchor, row) if anchor >= 0 else row
    var is_range = len(rows) == hi - lo + 1 and row >= 0
    if is_range:
        var sorted_rows = rows.copy()
        sort(sorted_rows)
        for sorted_row_index in range(len(sorted_rows)):
            if sorted_rows[sorted_row_index] != lo + sorted_row_index:
                is_range = False
                break
    if is_range:
        if anchor < 0 or anchor == row:
            return String(row)
        return String(anchor) + String(":") + String(row)
    var out = String(anchor) + String(":") + String(row) + String(":")
    for row_index in range(len(rows)):
        if row_index > 0:
            out += String(",")
        out += String(rows[row_index])
    return out^


struct ListWindow(Copyable, Movable):
    """The dialog's half of a ``UI_LIST``: which rows to send. It follows
    the projector's view (``<key>@top``) and the selection, keeping
    ``size`` rows around them so a scroll within that needs no round
    trip."""
    var top: Int
    var size: Int
    # The selection the last ``range`` saw: only a *moved* selection pulls
    # the window to it. A wheel or scroll-bar scroll leaves the selection
    # behind, out of view, and the window has to follow the view then.
    var selection: Int

    def __init__(out self, size: Int = 200):
        self.top = 0
        self.size = size
        self.selection = -1

    def reset(mut self):
        self.top = 0
        self.selection = -1

    def view_at(mut self, row: Int):
        """The projector's view now starts at ``row``."""
        self.top = max(row, 0)

    def range(mut self, count: Int, selected: Int) -> Tuple[Int, Int]:
        """``[first, end)`` to send: centered on the view, moved to cover
        the selection when it moved out of it (the view is about to
        follow)."""
        if selected != self.selection:
            self.selection = selected
            if selected >= 0 and (
                selected < self.top or selected >= self.top + self.size // 2
            ):
                self.top = selected
        var first = max(0, min(self.top - self.size // 4, count - self.size))
        return (first, min(count, first + self.size))


def ui_button(var key: String, var label: String, flags: Int = 0) -> UINode:
    var node = UINode(UI_BUTTON)
    node.key = key^
    node.text = label^
    node.flags = flags
    return node^


def ui_separator() -> UINode:
    return UINode(UI_SEPARATOR)


def ui_spacer() -> UINode:
    return UINode(UI_SPACER)


def ui_preview(
    var font: String, size: Int, var builtins: List[String], var version: String,
) -> UINode:
    var node = UINode(UI_PREVIEW)
    node.text = font^
    node.number = size
    node.options = builtins^
    node.value = version^
    return node^


def ui_dock_preview(var order: String) -> UINode:
    var node = UINode(UI_DOCK_PREVIEW)
    node.value = order^
    return node^


def ui_bool(value: String) -> Bool:
    """A checkbox's ``set`` value."""
    return value == String("1")


def ui_int(value: String, default: Int = -1) -> Int:
    """A choice / table / tabs ``set`` value."""
    try:
        return Int(value)
    except:
        return default


# --- JSON (the native projector's input) ---------------------------------------


def ui_to_json(node: UINode) -> JsonValue:
    """``{k, key, text, value, ph, opts, rows, n, h, f, kids}`` (a list
    adds ``count``, ``first`` and ``spans``) — empty
    fields are left out to keep the per-frame payload small."""
    var object = json_object()
    object.put(String("k"), json_str(node.kind.name()))
    if len(node.key.as_bytes()) > 0:
        object.put(String("key"), json_str(node.key))
    if len(node.text.as_bytes()) > 0:
        object.put(String("text"), json_str(node.text))
    if len(node.value.as_bytes()) > 0:
        object.put(String("value"), json_str(node.value))
    if len(node.placeholder.as_bytes()) > 0:
        object.put(String("ph"), json_str(node.placeholder))
    if len(node.options) > 0:
        var array = json_array()
        for ref option in node.options:
            array.append(json_str(option))
        object.put(String("opts"), array)
    if len(node.rows) > 0:
        var rs = json_array()
        for ref row in node.rows:
            var array = json_array()
            for ref cell_text in row:
                array.append(json_str(cell_text))
            rs.append(array)
        object.put(String("rows"), rs)
    if node.number != 0:
        object.put(String("n"), json_int(node.number))
    if node.height != 0:
        object.put(String("h"), json_int(node.height))
    if node.flags != 0:
        object.put(String("f"), json_int(node.flags))
    if node.kind == UI_LIST:
        object.put(String("count"), json_int(node.count))
        object.put(String("first"), json_int(node.first))
        if len(node.spans) > 0:
            var spans = json_array()
            for ref span in node.spans:
                var fields = json_array()
                fields.append(json_int(span.row))
                fields.append(json_int(span.col))
                fields.append(json_int(span.start))
                fields.append(json_int(span.end))
                fields.append(json_int(span.fg))
                fields.append(json_int(span.bg))
                spans.append(fields)
            object.put(String("spans"), spans)
    if len(node.children) > 0:
        var kids = json_array()
        for ref child in node.children:
            kids.append(ui_to_json(child))
        object.put(String("kids"), kids)
    return object^
