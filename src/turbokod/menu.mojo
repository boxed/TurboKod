"""Menu bar with Turbo-Vision-style hotkey rendering and dropdown handling.

A `MenuBar` owns a list of `Menu`s, each holding `MenuItem`s. It paints itself
across the top row (with the system-menu marker, hotkey letters in red, and a
green-highlighted open menu) and exposes a ``handle_mouse`` entry point that
returns the action string of any clicked item (keys go to ``handle_key``).
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas, paint_drop_shadow
from .painter import Painter
from .cell import Cell
from .colors import Attr, BLACK, GREEN, LIGHT_GRAY, RED, WHITE
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_DOWN, KEY_ENTER, KEY_LEFT, KEY_RIGHT,
    KEY_UP, MOUSE_BUTTON_LEFT,
)
from .geometry import Point, Rect
from .string_utils import byte_slice, char_width, codepoint_at, display_columns
from .type_ahead import TypeAhead, is_type_ahead_key, type_ahead_pick
from .stable_sort import stable_sort


# ``MenuItem.mark`` codes. The mark column (see ``MenuItem.checkable``)
# holds at most one glyph; ``checked`` wins over any mark. The core picks
# the *meaning*, each frontend picks the rendering — the in-grid menu
# paints a glyph, the native NSMenu uses a state image.
comptime MENU_MARK_NONE = UInt8(0)
# "This exists, but it isn't the current one" — the Project menu's
# projects that are open in another window. macOS uses a diamond for
# exactly this in its own Window menu (an open window that isn't
# frontmost), so both frontends draw a diamond.
comptime MENU_MARK_OPEN = UInt8(1)


struct MenuItem(ImplicitlyCopyable, Movable):
    var label: String
    var action: String
    var is_separator: Bool
    var shortcut: String     # rendered right-aligned in the dropdown
    # Toggle items: ``checkable=True`` reserves a two-cell prefix on the
    # left of the label so a ``✓`` glyph can render when ``checked`` is
    # True. The host (e.g., ``Desktop``) keeps ``checked`` in sync with
    # the underlying state by calling ``MenuBar.set_item_checked``
    # before paint. Non-checkable items render without the prefix —
    # unless the dropdown reserves the mark column at all (any item
    # checkable or marked), in which case all rows pad by 2 cells so
    # labels stay vertically aligned.
    var checkable: Bool
    var checked: Bool
    # Alternate glyph for the same column — a ``MENU_MARK_*`` code, only
    # consulted when ``checked`` is False. Lets an item say "not the
    # current one, but not nothing either" without a label suffix.
    var mark: UInt8
    # SF Symbol name for the native macOS menu ("" = none). Presentation
    # only: the in-grid menu ignores it (the bitmap font has no glyphs for
    # it). Used sparingly — one landmark per group, not one per item; see
    # docs/native-menu.md.
    var icon: String

    def __init__(
        out self,
        var label: String,
        var action: String,
        is_separator: Bool = False,
        checkable: Bool = False,
        checked: Bool = False,
        mark: UInt8 = MENU_MARK_NONE,
        icon: String = String(""),
    ):
        self.label = label^
        self.action = action^
        self.is_separator = is_separator
        self.shortcut = String("")
        self.checkable = checkable
        self.checked = checked
        self.mark = mark
        self.icon = icon

    @staticmethod
    def separator() -> Self:
        """Build a non-interactive divider for grouping items in a dropdown."""
        return MenuItem(String(""), String(""), True)


struct Menu(Copyable, Movable):
    var label: String
    var items: List[MenuItem]
    var visible: Bool
    var right_aligned: Bool
    # Pinned to the leftmost cells of the bar and rendered as the ``≡``
    # hamburger glyph rather than the menu's textual label. Mutually
    # exclusive with ``right_aligned``.
    var is_system: Bool

    def __init__(
        out self,
        var label: String,
        var items: List[MenuItem],
        right_aligned: Bool = False,
        is_system: Bool = False,
    ):
        self.label = label^
        self.items = items^
        self.visible = True
        self.right_aligned = right_aligned
        self.is_system = is_system


@fieldwise_init
struct MenuResult(Movable):
    """What ``MenuBar.handle_mouse`` returns: the clicked action and whether
    the menu bar consumed the event (so the caller knows not to forward it)."""
    var action: Optional[String]
    var consumed: Bool


def _menu_rank(label: String) -> Int:
    """Display order rank for a left-aligned menu.

    Smaller rank → further left. Pinned slots are spread far apart so future
    custom rules can slot between them without colliding with each other.
    The framework treats all four labels case-sensitively; menus with any
    other label fall into the middle slot in insertion order.
    """
    if label == String("File"):    return 0
    if label == String("Edit"):    return 10
    if label == String("Window"):  return 90
    if label == String("Help"):    return 100
    return 50


struct MenuBar(Movable):
    var menus: List[Menu]
    var open_index: Int
    var selected_item: Int   # row index inside the open dropdown (kbd nav / hover)
    var tracking: Bool       # True between mouse press and release — drag-select gesture
    var _type_ahead: TypeAhead
    """Type-to-jump prefix buffer for the open dropdown. Reset on
    open / close so each fresh dropdown starts with a clean buffer
    and the leading keystroke isn't misrouted by a stale prefix."""

    def __init__(out self):
        self.menus = List[Menu]()
        self.open_index = -1
        self.selected_item = 0
        self.tracking = False
        self._type_ahead = TypeAhead()

    def add(mut self, var menu: Menu):
        self.menus.append(menu^)

    def set_visible_by_label(mut self, label: String, visible: Bool):
        for menu_index in range(len(self.menus)):
            if self.menus[menu_index].label == label:
                self.menus[menu_index].visible = visible
                if not visible and self.open_index == menu_index:
                    self.open_menu(-1)
                return

    def set_item_checked(mut self, action: String, checked: Bool):
        """Flip the ``checked`` flag on the first menu item whose action
        matches. No-op if no such item exists. Used by the host to keep
        the View-menu checkmarks in sync with persisted state."""
        for ref menu in self.menus:
            for ref item in menu.items:
                if item.is_separator:
                    continue
                if item.action == action:
                    item.checked = checked
                    return

    def set_item_label(mut self, action: String, var label: String):
        """Rewrite the label on the first menu item whose action matches.
        No-op if no such item exists. Used for items whose label encodes
        the current state (e.g. the View-menu file-tree cycle:
        hidden → right → left)."""
        for ref menu in self.menus:
            for ref item in menu.items:
                if item.is_separator:
                    continue
                if item.action == action:
                    item.label = label^
                    return

    def is_open(self) -> Bool:
        return self.open_index >= 0

    def close(mut self):
        self.open_menu(-1)

    def open_menu(mut self, index: Int):
        """Open menu ``index`` (or close, if -1) and seat the keyboard
        selection on the first non-separator item. Use this rather than
        writing to ``open_index`` directly so the highlight stays in sync."""
        self.open_index = index
        self._type_ahead.reset()
        if index >= 0:
            self.selected_item = self._first_non_separator(index)
        else:
            self.selected_item = 0
            self.tracking = False

    def _first_non_separator(self, menu_index: Int) -> Int:
        if menu_index < 0 or menu_index >= len(self.menus):
            return 0
        var menu = self.menus[menu_index].copy()
        for item_index in range(len(menu.items)):
            if not menu.items[item_index].is_separator:
                return item_index
        return 0

    # --- layout ------------------------------------------------------------

    def _rank_sort(self, mut indices: List[Int]):
        """Stable sort of menu ``indices`` by ``_menu_rank`` (File → Edit
        → other → Window → Help); rank ties keep insertion order. Shared
        by ``_layout`` and ``_display_order_indices``."""
        ref menus = self.menus

        def before(a: Int, b: Int) {menus} -> Bool:
            return _menu_rank(menus[a].label) < _menu_rank(menus[b].label)

        stable_sort(indices, before)

    def _layout(self, screen_width: Int) -> List[Rect]:
        """Per-menu hit-test rects. Hidden menus get an empty rect at (0,0).

        Left-aligned menus pack from x=3 rightward; right-aligned menus pack
        from x=screen_width leftward. Left-aligned menus are sorted by rank
        (File → Edit → other → Window → Help) at layout time so insertion
        order doesn't matter; rank ties preserve insertion order. The
        ``self.menus`` list is *not* reshuffled, so any external indices
        (e.g., a Desktop's cached project / window menu index) stay valid.
        On a very narrow screen the two groups may visually overlap.
        """
        var rects = List[Rect]()
        for _ in range(len(self.menus)):
            rects.append(Rect(0, 0, 0, 0))
        # System (hamburger) menu always occupies cells 0..3 — the same slot
        # the static ``≡`` glyph used to live in. Pinned outside the rank
        # sort so it can never be displaced by a host's left-aligned menus.
        for menu_index in range(len(self.menus)):
            if self.menus[menu_index].visible and self.menus[menu_index].is_system:
                rects[menu_index] = Rect(0, 0, 3, 1)
        # Collect left-aligned visible indices and insertion-sort by rank.
        var left = List[Int]()
        for menu_index in range(len(self.menus)):
            if self.menus[menu_index].visible \
                    and not self.menus[menu_index].right_aligned \
                    and not self.menus[menu_index].is_system:
                left.append(menu_index)
        self._rank_sort(left)
        var x = 3                                   # past `≡ `
        for ref menu_index in left:
            var width = display_columns(self.menus[menu_index].label) + 2
            rects[menu_index] = Rect(x, 0, x + width, 1)
            x += width + 1
        var right_edge = screen_width
        for menu_index in range(len(self.menus)):
            if not self.menus[menu_index].visible or not self.menus[menu_index].right_aligned:
                continue
            var width = display_columns(self.menus[menu_index].label) + 2
            rects[menu_index] = Rect(right_edge - width, 0, right_edge, 1)
            right_edge -= width + 1
        return rects^

    def _menu_has_marks(self, menu_index: Int) -> Bool:
        """True when *any* item in this dropdown reserves the mark column
        — checkable, or carrying a ``MENU_MARK_*``. Used to decide whether
        every row gets a 2-cell label-indent so labels stay aligned in a
        dropdown that mixes marked and unmarked items."""
        if menu_index < 0 or menu_index >= len(self.menus):
            return False
        var menu = self.menus[menu_index].copy()
        for ref item in menu.items:
            if item.checkable \
                    or item.mark != MENU_MARK_NONE:
                return True
        return False

    def _dropdown_rect(self, screen_width: Int) -> Rect:
        if self.open_index < 0:
            return Rect(0, 0, 0, 0)
        var anchor = self._layout(screen_width)[self.open_index]
        var menu = self.menus[self.open_index].copy()
        var indent = 2 if self._menu_has_marks(self.open_index) else 0
        # Width = max(2 + indent + label + 2, 2 + indent + label + gap + shortcut + 2).
        # The +4 constant covers left padding + right padding; the +6 form adds
        # the 2-cell gap that separates the label from the shortcut.
        var width = 8 + indent
        for ref item in menu.items:
            if item.is_separator:
                continue
            var label_w = display_columns(item.label)
            var shortcut_width = display_columns(item.shortcut)
            var w = indent + label_w + 4
            if shortcut_width > 0:
                w = indent + label_w + shortcut_width + 6
            if w > width:
                width = w
        var height = len(menu.items) + 2
        if menu.right_aligned:
            # Anchor the dropdown's right edge to the label's right edge so
            # it never spills off-screen.
            return Rect(anchor.b.x - width, 1, anchor.b.x, 1 + height)
        return Rect(anchor.a.x, 1, anchor.a.x + width, 1 + height)

    # --- paint -------------------------------------------------------------

    def paint(self, mut canvas: Canvas, container_bounds: Rect):
        var bar      = Attr(BLACK, LIGHT_GRAY)
        var bar_key  = Attr(RED,   LIGHT_GRAY)
        var open_bg  = Attr(BLACK, GREEN)
        var open_key = Attr(WHITE, GREEN)
        # The menu bar owns the top row only — bind a Painter to that
        # one-row strip so a long label can't bleed onto the row below.
        var bar_rect = Rect(0, 0, container_bounds.b.x, 1)
        var bar_p = Painter(bar_rect)
        bar_p.fill(canvas, bar_rect, String(" "), bar)
        var rects = self._layout(container_bounds.b.x)
        # Default-paint the static ``≡`` brand mark; gets overdrawn below if
        # an actual system menu is registered (so the hit zone gains a real
        # hover/open background).
        var have_system = False
        for ref menu in self.menus:
            if menu.visible and menu.is_system:
                have_system = True
                break
        if not have_system:
            bar_p.set(canvas, 1, 0, Cell(String("≡"), bar, 1))
        for menu_index in range(len(self.menus)):
            if not self.menus[menu_index].visible:
                continue
            var bg: Attr
            var key: Attr
            if menu_index == self.open_index:
                bg = open_bg; key = open_key
            else:
                bg = bar; key = bar_key
            var r = rects[menu_index]
            if self.menus[menu_index].is_system:
                # Three-cell slot: bg fill across cells 0..3, ``≡`` glyph
                # at cell 1 carrying the hotkey-color attr so it pops the
                # same way a normal menu's first letter does.
                for x in range(r.a.x, r.b.x):
                    bar_p.set(canvas, x, 0, Cell(String(" "), bg, 1))
                bar_p.set(canvas, r.a.x + 1, 0, Cell(String("≡"), key, 1))
                continue
            bar_p.set(canvas, r.a.x, 0, Cell(String(" "), bg, 1))
            self._paint_label_hotkey(
                canvas, bar_p, r.a.x + 1, 0, self.menus[menu_index].label, key, bg,
            )
            bar_p.set(canvas, r.b.x - 1, 0, Cell(String(" "), bg, 1))
        if self.open_index >= 0:
            self._paint_dropdown(canvas, container_bounds.b.x)

    def _paint_label_hotkey(
        self, mut canvas: Canvas, painter: Painter, x: Int, y: Int,
        label: String, hotkey_attr: Attr, body_attr: Attr,
    ):
        """Paint ``label`` starting at ``(x, y)`` with Turbo-Vision-style
        hotkey coloring: the first codepoint gets ``hotkey_attr``, the
        rest get ``body_attr``. Walks UTF-8 one codepoint at a time and
        advances by ``char_width`` so non-ASCII labels render one cell per
        glyph (not per continuation byte) and a wide emoji occupies two
        cells with an empty continuation cell — matching what ``_layout`` /
        ``_dropdown_rect`` reserve."""
        var length = len(label.as_bytes())
        var offset = 0
        var col = 0
        while offset < length:
            var decoded = codepoint_at(label, offset)
            var seq = decoded[1]
            # A malformed byte (a lone non-ASCII byte) shows as ``?``,
            # matching ``Canvas.put_text``.
            var glyph = String("?") if seq == 1 and decoded[0] >= 0x80 \
                else byte_slice(label, offset, offset + seq)
            var a = hotkey_attr if col == 0 else body_attr
            var width = char_width(decoded[0])
            painter.set(canvas, x + col, y, Cell(glyph, a, width))
            if width == 2:
                painter.set(canvas, x + col + 1, y, Cell(String(""), a, 0))
            offset += seq
            col += width

    def _paint_dropdown(self, mut canvas: Canvas, screen_width: Int):
        var rect = self._dropdown_rect(screen_width)
        var attr     = Attr(BLACK, LIGHT_GRAY)
        var attr_key = Attr(RED,   LIGHT_GRAY)
        var selected_attr = Attr(BLACK, GREEN)
        var selected_key  = Attr(WHITE, GREEN)
        # Drop shadow paints into cells *outside* ``rect`` (one row
        # below + two columns right), so it intentionally bypasses the
        # dropdown's clip; the helper has its own bounds.
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        painter.fill(canvas, rect, String(" "), attr)
        painter.draw_box(canvas, rect, attr, False)
        var menu = self.menus[self.open_index].copy()
        # When the dropdown contains any checkable item, every row reserves
        # a 2-cell prefix between the left padding and the label so the
        # ``✓`` glyph slot lines up across the menu — non-checkable items
        # in the same dropdown just leave that prefix blank.
        var indent = 2 if self._menu_has_marks(self.open_index) else 0
        for item_index in range(len(menu.items)):
            var y = rect.a.y + 1 + item_index
            if menu.items[item_index].is_separator:
                # Horizontal divider across the dropdown's interior.
                for x in range(rect.a.x + 1, rect.b.x - 1):
                    painter.set(canvas, x, y, Cell(String("─"), attr, 1))
                continue
            var is_selected = (item_index == self.selected_item)
            var row_attr = selected_attr if is_selected else attr
            var row_key = selected_key if is_selected else attr_key
            if is_selected:
                # Fill the row so the green background spans label → shortcut.
                painter.fill(
                    canvas, Rect(rect.a.x + 1, y, rect.b.x - 1, y + 1),
                    String(" "), row_attr,
                )
            if menu.items[item_index].checkable and menu.items[item_index].checked:
                painter.set(canvas, rect.a.x + 2, y, Cell(String("✓"), row_attr, 1))
            elif menu.items[item_index].mark == MENU_MARK_OPEN:
                painter.set(canvas, rect.a.x + 2, y, Cell(String("◆"), row_attr, 1))
            var label_x = rect.a.x + 2 + indent
            self._paint_label_hotkey(
                canvas, painter, label_x, y, menu.items[item_index].label,
                row_key, row_attr,
            )
            # Right-aligned shortcut text — last cell sits at rect.b.x - 2
            # (one in from the right border), so the start x is computed
            # backwards from there. ``_dropdown_rect`` already widened the
            # rect to guarantee no overlap with the label.
            var shortcut = menu.items[item_index].shortcut
            var shortcut_width = display_columns(shortcut)
            if shortcut_width > 0:
                var shortcut_x = rect.b.x - 1 - shortcut_width
                _ = painter.put_text(canvas, Point(shortcut_x, y), shortcut, row_attr)

    # --- keyboard navigation ----------------------------------------------

    def _display_order_indices(self) -> List[Int]:
        """Indices of visible menus in painted left-to-right order: the
        system menu (if any) first, then rank-sorted left-aligned menus,
        then right-aligned menus reversed so the leftmost-visible
        (last-inserted) right menu comes first, and finally the Help menu.

        Help is pinned dead last (even after the right-aligned Project
        menu) so the native frontend, which appends menus to the NSMenu
        bar in this order, follows the macOS standard of Help being the
        rightmost menu. In the terminal frontend menu *positions* come
        from ``_layout`` (left/right clusters), so this only governs the
        keyboard-nav sweep there."""
        var system = -1
        var left = List[Int]()
        var right = List[Int]()
        var help = -1
        for menu_index in range(len(self.menus)):
            if not self.menus[menu_index].visible:
                continue
            if self.menus[menu_index].is_system:
                system = menu_index
            elif self.menus[menu_index].label == String("Help") \
                    and not self.menus[menu_index].right_aligned:
                help = menu_index
            elif self.menus[menu_index].right_aligned:
                right.append(menu_index)
            else:
                left.append(menu_index)
        self._rank_sort(left)
        var order = List[Int]()
        if system >= 0:
            order.append(system)
        for ref left_item in left:
            order.append(left_item)
        var right_index = len(right) - 1
        while right_index >= 0:
            order.append(right[right_index])
            right_index -= 1
        if help >= 0:
            order.append(help)
        return order^

    def _step_item(mut self, delta: Int):
        if self.open_index < 0:
            return
        var length = len(self.menus[self.open_index].items)
        if length == 0:
            return
        var item_index = self.selected_item
        for _ in range(length):
            item_index = (item_index + delta + length) % length
            if not self.menus[self.open_index].items[item_index].is_separator:
                self.selected_item = item_index
                return

    def _step_menu(mut self, delta: Int):
        var order = self._display_order_indices()
        if len(order) == 0:
            return
        var pos = -1
        for rank in range(len(order)):
            if order[rank] == self.open_index:
                pos = rank
                break
        if pos < 0:
            self.open_menu(order[0])
            return
        var new_pos = pos + delta
        if new_pos < 0:
            new_pos = len(order) - 1
        elif new_pos >= len(order):
            new_pos = 0
        self.open_menu(order[new_pos])

    def _activate_selected(mut self) -> MenuResult:
        if self.open_index < 0:
            return MenuResult(Optional[String](), False)
        var menu = self.menus[self.open_index].copy()
        if self.selected_item < 0 or self.selected_item >= len(menu.items):
            return MenuResult(Optional[String](), True)
        var item = menu.items[self.selected_item]
        if item.is_separator:
            return MenuResult(Optional[String](), True)
        var action = item.action
        self.open_menu(-1)
        return MenuResult(Optional[String](action), True)

    def handle_key(mut self, event: Event) -> MenuResult:
        """Keyboard navigation while a menu is open. ESC is handled by the
        owning Desktop (so it can also clear ESC-prefix state, etc.); we
        only handle Up/Down/Left/Right/Enter here."""
        if not self.is_open():
            return MenuResult(Optional[String](), False)
        if event.kind != EVENT_KEY:
            return MenuResult(Optional[String](), False)
        var key = event.key
        if key == KEY_UP:
            self._step_item(-1)
            return MenuResult(Optional[String](), True)
        if key == KEY_DOWN:
            self._step_item(1)
            return MenuResult(Optional[String](), True)
        if key == KEY_LEFT:
            self._step_menu(-1)
            return MenuResult(Optional[String](), True)
        if key == KEY_RIGHT:
            self._step_menu(1)
            return MenuResult(Optional[String](), True)
        if key == KEY_ENTER:
            return self._activate_selected()
        # Framework type-to-jump: bare letters jump the highlight to
        # the first item whose label starts with the typed prefix.
        # Mnemonics use Alt+letter (handled in Desktop), so plain
        # letters are free to drive an in-dropdown search.
        # ``is_type_ahead_key`` excludes Ctrl / Alt / Cmd chords but
        # *allows* Shift, which is how the native host spells a capital
        # letter — the old ``mods == 0`` test made an uppercase prefix a
        # dead key here.
        if is_type_ahead_key(event) and self.open_index >= 0:
            var menu = self.menus[self.open_index].copy()
            var labels = List[String]()
            for ref item in menu.items:
                # Separators get an empty label so the helper
                # skips them — matches the dropdown sentinel rule.
                if item.is_separator:
                    labels.append(String(""))
                else:
                    labels.append(item.label)
            var hit = type_ahead_pick(
                self._type_ahead, labels, chr(Int(key)),
            )
            if hit >= 0:
                self.selected_item = hit
            return MenuResult(Optional[String](), True)
        return MenuResult(Optional[String](), False)

    # --- events ------------------------------------------------------------

    def _menu_at(self, pos: Point, screen_width: Int) -> Int:
        """Index of the visible menu-bar entry under ``pos``, or -1."""
        if pos.y != 0:
            return -1
        var rects = self._layout(screen_width)
        for rect_index in range(len(rects)):
            if not self.menus[rect_index].visible:
                continue
            if rects[rect_index].contains(pos):
                return rect_index
        return -1

    def _item_at(self, pos: Point, screen_width: Int) -> Int:
        """Index of the dropdown item under ``pos``, or -1 (also -1 for
        separators and hits on the dropdown border)."""
        if self.open_index < 0:
            return -1
        var dropdown = self._dropdown_rect(screen_width)
        if not dropdown.contains(pos):
            return -1
        var item_index = pos.y - dropdown.a.y - 1
        if item_index < 0 or item_index >= len(self.menus[self.open_index].items):
            return -1
        if self.menus[self.open_index].items[item_index].is_separator:
            return -1
        return item_index

    def handle_mouse(mut self, event: Event, screen_width: Int) -> MenuResult:
        if event.kind != EVENT_MOUSE:
            return MenuResult(Optional[String](), False)

        # --- motion / hover --------------------------------------------------
        # Mouse-mode 1003 delivers motion both with a button held (drag) and
        # without (hover). When a menu is open we treat both the same: hover
        # over a different menu in the bar switches to it, hover over a
        # dropdown row repaints the highlight there.
        if event.motion:
            if self.open_index < 0:
                return MenuResult(Optional[String](), False)
            var bar_hit = self._menu_at(event.pos, screen_width)
            if bar_hit >= 0:
                if bar_hit != self.open_index:
                    self.open_menu(bar_hit)
                return MenuResult(Optional[String](), True)
            var item_hit = self._item_at(event.pos, screen_width)
            if item_hit >= 0:
                self.selected_item = item_hit
                return MenuResult(Optional[String](), True)
            # Motion outside the bar and dropdown: don't consume so other
            # widgets (e.g., the focused editor's drag-select) still see it.
            return MenuResult(Optional[String](), False)

        # --- press / release of the left button -----------------------------
        if event.button != MOUSE_BUTTON_LEFT:
            return MenuResult(Optional[String](), False)

        if event.pressed:
            # PRESS: starts a possible drag-select gesture.
            var bar_hit = self._menu_at(event.pos, screen_width)
            if bar_hit >= 0:
                if bar_hit == self.open_index:
                    self.open_menu(-1)
                else:
                    self.open_menu(bar_hit)
                    self.tracking = True
                return MenuResult(Optional[String](), True)
            if self.open_index >= 0:
                # Press on a dropdown item: highlight + start tracking,
                # but DON'T fire — like a button, actions only run on
                # release. A press-release that starts and ends on the
                # same item still fires (the release branch handles it).
                var item_hit = self._item_at(event.pos, screen_width)
                if item_hit >= 0:
                    self.selected_item = item_hit
                    self.tracking = True
                    return MenuResult(Optional[String](), True)
                # Press on a dropdown separator or border: eat it, stay open.
                var dropdown = self._dropdown_rect(screen_width)
                if dropdown.contains(event.pos):
                    return MenuResult(Optional[String](), True)
                # Press anywhere else: close (clicked off the menu).
                self.open_menu(-1)
                return MenuResult(Optional[String](), True)
            return MenuResult(Optional[String](), False)

        # RELEASE: only meaningful while we're tracking a drag-select.
        if not self.tracking:
            return MenuResult(Optional[String](), False)
        var item_hit = self._item_at(event.pos, screen_width)
        if item_hit >= 0:
            var action = self.menus[self.open_index].items[item_hit].action
            self.open_menu(-1)
            return MenuResult(Optional[String](action), True)
        # Release on the open menu's bar label or anywhere inside its dropdown
        # (separator / border): drop tracking and stay open in sticky mode.
        # Release outside both: close — drag-select that ends off-menu is a
        # cancellation gesture.
        var dropdown = self._dropdown_rect(screen_width)
        var bar_rect = self._layout(screen_width)[self.open_index]
        if dropdown.contains(event.pos) or bar_rect.contains(event.pos):
            self.tracking = False
            return MenuResult(Optional[String](), True)
        self.open_menu(-1)
        return MenuResult(Optional[String](), True)
