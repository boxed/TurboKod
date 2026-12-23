"""FindResultsPane: a persistent, bottom-dockable + floatable list of
Find-in-Project results.

The Cmd+Shift+F modal (``ProjectFind``) is the live-search entry point;
when the user clicks its Send to Panel button the host
hands the current result set to this pane so they can keep it open and
triage it while working — the modal closes, the hits live on.

Unlike the modal (single-shot: Enter opens one hit and dismisses), the
pane supports multi-select: Cmd-click toggles a row, Shift-click selects a
contiguous range from the anchor, Space toggles the cursor row. Enter or a
double-click opens every selected hit (falling back to the cursor row when
nothing is marked) — the host drains ``pending_opens`` each frame and opens
each in its own editor window.

It wraps a ``PanelDock`` for chrome (title row, min/max/close,
resize) exactly like the debug / test panes, so the docking + floating
layout machinery treats it as just another tool pane. Rows are painted by
``project_find.paint_match_row``.

In the macOS-style and Mac OS 9 looks the body is the host's own list
instead (``HOST_UI``): ``ui`` describes it as the Find in Project picker's
list (each hit's line, the hit marked, ``path:line`` as detail), and the
selection — marks included — comes back through ``ui_set`` (see "Tool pane
bodies" in docs/declarative-ui.md).
"""

from std.collections.list import List

from .canvas import Canvas, HOST_UI, HostItem, SCALE_ONE
from .clipboard import clipboard_copy
from .colors import (
    Attr, BLACK, CYAN, EDITOR_BG, EDITOR_FG, RED, WHITE, YELLOW,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, KEY_ENTER, KEY_SPACE,
    MOD_META, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE,
)
from .geometry import Point, Rect
from .scrollbar import ScrollBarArea
from .highlight import GrammarRegistry, Highlight
from .painter import Painter
from .picker_input import picker_nav_key, picker_wheel_scroll, scroll_to_reveal
from .posix import monotonic_ms
from .project import ProjectMatch
from .project_find import find_hit, paint_match_row
from .ui_tree import (
    ListWindow, UIDialog, UINode, UISpan, UI_MULTI, UI_SECONDARY, ui_dialog,
    ui_int, ui_label, ui_list, ui_list_anchor, ui_list_row, ui_list_selected,
    ui_list_selection,
)
from .text_select import PaneTextSelect
from .window import (
    PanelDock, handle_dock_chrome_mouse,
    paint_dock_chrome,
)


# Per-paint-frame budget for *fresh* row tokenization: cached rows are
# free; cache misses are gated so a result set that lands on a minified
# bundle can't freeze arrow navigation.
comptime _ROW_HIGHLIGHT_BUDGET_MS: Int = 20
# Fallback visible-row count for scroll-reveal before the first paint
# stamps the real list height.
comptime _DEFAULT_LIST_H: Int = 8

comptime PANE_UI_FIND_RESULTS = 2
"""The Find Results pane's ``HOST_UI`` tag (``Desktop.pane_ui_tree``)."""

comptime _LIST_KEY = "results"
comptime _OPEN = "open"


struct FindResultsPane(Movable, UIDialog):
    var visible: Bool
    var focused: Bool
    var dock: PanelDock
    var matches: List[ProjectMatch]
    var query: String                  # the search term (for hit highlight)
    var whole_word: Bool               # hit highlight skips mid-word hits
    var root: String
    var selected: Int                  # cursor row (keyboard nav + range end)
    var anchor: Int                    # Shift-range origin
    var scroll: Int
    var _bar: ScrollBarArea
    var marked: List[Bool]             # multi-select set, parallel to matches
    # Output queue: matches the user asked to open this frame. The host
    # drains it via ``take_pending_opens`` and opens each in its own editor.
    var pending_opens: List[ProjectMatch]
    # Per-row syntax-highlight cache (aligned 1:1 with ``matches``), the
    # shape ``paint_match_row`` takes.
    var _row_highlight_cache: List[List[Highlight]]
    var _row_highlight_cached: List[Bool]
    # Stamped each paint so ``handle_mouse`` maps clicks back to rows.
    var _list_top: Int
    var _list_height: Int
    # Mouse-drag text selection over the match line text — lets the user
    # highlight + Cmd+C an arbitrary span instead of only whole rows.
    var text_selection: PaneTextSelect
    # Which rows the host's list is sent (``ui``): it follows the list's
    # view (``results@top``) and the selection.
    var _window: ListWindow

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.visible = False
        self.focused = False
        self.dock = PanelDock(preferred_height=12)
        self.matches = List[ProjectMatch]()
        self.query = String("")
        self.whole_word = False
        self.root = String("")
        self.selected = 0
        self.anchor = 0
        self.scroll = 0
        self._bar = ScrollBarArea()
        self.marked = List[Bool]()
        self.pending_opens = List[ProjectMatch]()
        self._row_highlight_cache = List[List[Highlight]]()
        self._row_highlight_cached = List[Bool]()
        self._list_top = 0
        self._list_height = 0
        self.text_selection = PaneTextSelect()
        self._window = ListWindow()

    def load(
        mut self, var matches: List[ProjectMatch], var query: String,
        var root: String, whole_word: Bool = False,
    ):
        """Replace the displayed result set and show the pane. Resets
        selection / scroll / marks; the dock's size + min/max state is left
        as the user last set it so re-running a search keeps the layout."""
        self.matches = matches^
        self.query = query^
        self.whole_word = whole_word
        self.root = root^
        self.selected = 0
        self.anchor = 0
        self.scroll = 0
        self.marked = List[Bool]()
        for _i in range(len(self.matches)):
            self.marked.append(False)
        self.pending_opens = List[ProjectMatch]()
        self._row_highlight_cache = List[List[Highlight]]()
        self._row_highlight_cached = List[Bool]()
        self.text_selection.clear()
        self._window.reset()
        self.visible = True

    def close(mut self):
        self.visible = False
        self.focused = False

    def clear(mut self):
        """Close and forget the results (the project they belong to has
        closed). The dock keeps its height."""
        self.close()
        self.matches = List[ProjectMatch]()
        self.marked = List[Bool]()
        self.pending_opens = List[ProjectMatch]()
        self._row_highlight_cache = List[List[Highlight]]()
        self._row_highlight_cached = List[Bool]()
        self.query = String("")
        self.root = String("")
        self.selected = 0
        self.anchor = 0
        self.scroll = 0

    def consume_command_id(mut self) -> String:
        """Title-strip / ``[■]`` close command the user clicked, or empty.
        Polled by the host each frame — same channel the other panes use."""
        return self.dock.consume_command_id()

    def take_pending_opens(mut self) -> List[ProjectMatch]:
        """Move out the hits the user asked to open since the last call."""
        var out = self.pending_opens^
        self.pending_opens = List[ProjectMatch]()
        return out^

    # --- selection helpers ------------------------------------------------

    def _marked_count(self) -> Int:
        var n = 0
        for ref is_marked in self.marked:
            if is_marked:
                n += 1
        return n

    def _select_only(mut self, index: Int):
        """Plain click / nav: ``index`` becomes the cursor + anchor and the
        multi-select set is cleared."""
        self.selected = index
        self.anchor = index
        for marked_row in range(len(self.marked)):
            self.marked[marked_row] = False

    def _toggle_mark(mut self, index: Int):
        if 0 <= index and index < len(self.marked):
            self.marked[index] = not self.marked[index]
            self.selected = index
            self.anchor = index

    def _range_to(mut self, index: Int):
        """Shift-select: mark the contiguous range between ``anchor`` and
        ``index`` (replacing any prior marks), leaving the cursor on ``index``."""
        var lo = self.anchor
        var hi = index
        if lo > hi:
            lo = index
            hi = self.anchor
        for marked_row in range(len(self.marked)):
            self.marked[marked_row] = (marked_row >= lo and marked_row <= hi)
        self.selected = index

    def _queue_opens(mut self):
        """Push the hits to open: every marked row, or the cursor row when
        nothing is marked."""
        if self._marked_count() > 0:
            for found_index in range(len(self.matches)):
                if found_index < len(self.marked) and self.marked[found_index]:
                    self.pending_opens.append(self.matches[found_index])
        elif 0 <= self.selected and self.selected < len(self.matches):
            self.pending_opens.append(self.matches[self.selected])

    # --- selection / copy -------------------------------------------------
    # Mirrors the pane-level API the docked panes expose so the host's
    # EDITOR_COPY dispatch can copy from here when it's focused. The copied
    # rows are the marked set, or the cursor row when nothing is marked —
    # same fallback as ``_queue_opens`` — formatted grep-style.

    def has_selection(self) -> Bool:
        if self.text_selection.has_selection():
            return True
        return self.visible and len(self.matches) > 0

    def selected_text(self) -> String:
        # A live mouse-drag selection wins: copy exactly the highlighted
        # span. Otherwise fall back to the marked rows / cursor row,
        # formatted grep-style.
        if self.text_selection.has_selection():
            return self.text_selection.text()
        var out = String("")
        var first = True
        for found_index in range(len(self.matches)):
            var take = self.marked[found_index] if found_index < len(self.marked) else False
            if self._marked_count() == 0:
                take = found_index == self.selected
            if not take:
                continue
            var m = self.matches[found_index]
            if not first:
                out += String("\n")
            first = False
            out += m.rel + String(":") + String(m.line_no) \
                + String(": ") + m.line_text
        return out

    def copy_selection_to_clipboard(self) -> Bool:
        var text = self.selected_text()
        if len(text.as_bytes()) == 0:
            return False
        clipboard_copy(text)
        return True

    def _reveal_selection(mut self):
        var window = self._list_height if self._list_height > 0 \
            else _DEFAULT_LIST_H
        self.scroll = scroll_to_reveal(self.scroll, self.selected, window)

    # --- the body, declaratively (the native looks) -----------------------

    def _selection_value(self) -> String:
        """The selection as a ``UI_MULTI`` list's value: the marked rows,
        else the cursor row."""
        var rows = List[Int]()
        for row in range(len(self.marked)):
            if self.marked[row]:
                rows.append(row)
        if len(rows) == 0:
            return String(self.selected)
        return ui_list_selection(self.anchor, self.selected, rows)

    def ui(self) -> UINode:
        """The hits as Find in Project's picker lists them: the line
        (leading whitespace dropped) with the hit marked, ``path:line`` as
        the detail. Several can be selected; Return or a double click
        opens them."""
        if len(self.matches) == 0:
            return ui_dialog(String(""), String(""), ui_label(
                String("No results."), UI_SECONDARY,
            ))
        var count = len(self.matches)
        var w = self._window.copy()
        var span = w.range(count, self.selected)
        var rows = List[List[String]]()
        var spans = List[UISpan]()
        var query_length = len(self.query.as_bytes())
        for found_index in range(span[0], span[1]):
            ref m = self.matches[found_index]
            var text = String(m.line_text.lstrip(" \t"))
            if query_length > 0:
                var hit = find_hit(
                    text.as_bytes(), self.query.as_bytes(), self.whole_word,
                )
                if hit >= 0:
                    spans.append(UISpan(found_index, 0, hit, hit + query_length, Int(WHITE), Int(RED)))
            var cells = List[String]()
            cells.append(text^)
            cells.append(m.rel + String(":") + String(m.line_no))
            rows.append(cells^)
        return ui_dialog(String(""), String(""), ui_list(
            String(_LIST_KEY), count, span[0], rows^, self._selection_value(),
            String(_OPEN), height=max(count, 1), flags=UI_MULTI, spans=spans^,
        ))

    def ui_set(mut self, key: String, value: String):
        if key == String(_LIST_KEY) + String("@top"):
            self._window.view_at(ui_int(value))
            return
        if key != String(_LIST_KEY):
            return
        var row = ui_list_row(value)
        if row < 0 or row >= len(self.matches):
            return
        var picked = ui_list_selected(value)
        var anchor = ui_list_anchor(value)
        self.selected = row
        self.anchor = anchor if anchor >= 0 else row
        for marked_row in range(len(self.marked)):
            self.marked[marked_row] = False
        if len(picked) > 1:
            for ref picked_row in picked:
                if 0 <= picked_row and picked_row < len(self.marked):
                    self.marked[picked_row] = True
        _ = self._window.range(len(self.matches), row)

    def ui_act(mut self, id: String):
        if id == String(_OPEN):
            self._queue_opens()

    # --- paint ------------------------------------------------------------

    def header_title(self) -> String:
        """``Find: <query> (N hits, M selected)``."""
        var title = String("Find Results")
        if len(self.query.as_bytes()) > 0:
            title = String("Find: ") + self.query
        var info = String(" (") + String(len(self.matches)) + String(" hits")
        var selection_n = self._marked_count()
        if selection_n > 0:
            info += String(", ") + String(selection_n) + String(" selected")
        info += String(")")
        return title + info

    def paint(
        mut self, mut canvas: Canvas, panel: Rect, mut registry: GrammarRegistry,
    ):
        # Shown again below when the rows overflow.
        self._bar.hide()
        if not self.visible or panel.is_empty():
            return
        # Body uses the editor/document background so the pane matches the
        # Find-in-Project modal it was sent from (the title row stays the
        # standard tool-pane chrome painted by ``paint_dock_chrome``).
        var bg          = Attr(YELLOW, EDITOR_BG)
        var line_attr   = Attr(YELLOW, EDITOR_BG)
        var selected_line    = Attr(BLACK,  YELLOW)
        var mark_line   = Attr(BLACK,  CYAN)
        var hit_attr     = Attr(WHITE,  RED)
        var path_attr   = Attr(EDITOR_FG, EDITOR_BG)
        var selected_path    = Attr(BLACK,  YELLOW)
        var mark_path   = Attr(BLACK,  CYAN)
        var dim         = Attr(EDITOR_FG, EDITOR_BG)
        var painter = Painter(panel)
        painter.fill(canvas, panel, String(" "), bg)
        # Title row: ``Find: <query> (N hits, M selected)``.
        var body = paint_dock_chrome(
            canvas, painter, panel, self.header_title(), self.focused,
            self.dock,
            hotkey_label=String(""),
        )
        # MINIMIZED → only the title row painted; nothing more to do, but
        # keep a clean list-geometry record so a stray click can't hit a
        # stale row mapping.
        if body.is_empty():
            self._list_top = panel.a.y + self.dock.header_rows()
            self._list_height = 0
            return
        self._list_top = body.a.y
        self._list_height = body.b.y - body.a.y
        if canvas.host_draws_chrome:
            # The host draws the body in its look (``HOST_UI``).
            canvas.add_host_item(HostItem(
                HOST_UI, (body.a.x - canvas.origin.x) * SCALE_ONE,
                (body.a.y - canvas.origin.y) * SCALE_ONE,
                body.width() * SCALE_ONE, body.height() * SCALE_ONE,
                False, self.focused, 0, 0, bg, PANE_UI_FIND_RESULTS, String(""),
            ))
            return
        if len(self.matches) == 0:
            _ = painter.put_text(
                canvas, Point(panel.a.x + 2, body.a.y), String("No results."), dim,
            )
            return
        # Clamp scroll to the current list (a min/max toggle or resize can
        # shrink the viewport out from under a deep scroll position).
        var max_scroll = len(self.matches) - self._list_height
        if max_scroll < 0:
            max_scroll = 0
        if self.scroll > max_scroll:
            self.scroll = max_scroll
        if self.scroll < 0:
            self.scroll = 0
        # Keep the row-highlight cache aligned 1:1 with ``matches``.
        while len(self._row_highlight_cache) < len(self.matches):
            self._row_highlight_cache.append(List[Highlight]())
            self._row_highlight_cached.append(False)
        var highlight_deadline = monotonic_ms() + _ROW_HIGHLIGHT_BUDGET_MS
        # Re-stamp the selectable-row geometry for this frame.
        self.text_selection.begin_frame()
        for visible_row in range(self._list_height):
            var index = self.scroll + visible_row
            if index >= len(self.matches):
                break
            var m = self.matches[index]
            var is_selected = index == self.selected
            var is_marked = index < len(self.marked) and self.marked[index]
            # Cursor row → yellow (no overlay). Marked-but-not-cursor →
            # cyan tint + ✓, overlay forced off so the tint stays clean.
            # Plain row → normal text + syntax overlay.
            var row_line = line_attr
            var row_path = path_attr
            var force_plain = False
            if not is_selected and is_marked:
                row_line = mark_line
                row_path = mark_path
                force_plain = True
            var mark = String("✓") if is_marked else String("")
            var geom = paint_match_row(
                canvas, panel, painter, body.a.y + visible_row, m, is_selected, self.query,
                row_line, selected_line, hit_attr, hit_attr, row_path, selected_path,
                registry, index, highlight_deadline,
                self._row_highlight_cache, self._row_highlight_cached,
                mark, force_plain, self.whole_word,
            )
            self.text_selection.add_row(
                index, geom.text, body.a.y + visible_row, geom.text_x,
                geom.byte_start, geom.byte_end, geom.clip_x,
            )
        self._bar.paint(
            canvas, Rect(body.a.x, body.a.y, body.b.x, body.a.y + self._list_height),
            len(self.matches), self.scroll, bg,
        )
        # Drag-selection overlay on top of the rows (cyan block, the same
        # read-only-selection color ``TextLog`` uses).
        self.text_selection.paint_overlay(canvas, panel, Attr(BLACK, CYAN))

    # --- events -----------------------------------------------------------

    def handle_key(mut self, event: Event) -> Bool:
        """Consume nav / Space / Enter when focused; return False for
        anything else so the host's global dispatch still runs."""
        if not self.focused or not self.visible:
            return False
        if event.kind != EVENT_KEY:
            return False
        var key = event.key
        if picker_nav_key(key, len(self.matches), self.selected):
            self.anchor = self.selected
            self._reveal_selection()
            return True
        if key == KEY_ENTER:
            self._queue_opens()
            return True
        if key == KEY_SPACE:
            self._toggle_mark(self.selected)
            return True
        return False

    def handle_mouse(
        mut self, event: Event, panel: Rect, allow_resize: Bool = True,
    ) -> Bool:
        if event.kind != EVENT_MOUSE:
            return False
        # A text drag in flight swallows the motion + the terminating
        # release (even off the pane — mirrors ``TextLog``); a fresh press
        # always starts a new gesture, so it falls through to normal routing.
        if self.text_selection.dragging and event.button == MOUSE_BUTTON_LEFT \
                and (event.motion or not event.pressed):
            _ = self.text_selection.handle_mouse(event)
            self.focused = True
            return True
        # Chrome (top border + min/max/close + resize) gets first dibs.
        var chrome_result = handle_dock_chrome_mouse(
            event, panel, self.dock, allow_resize,
        )
        if chrome_result.consumed:
            if chrome_result.focus_request:
                self.focused = True
            return True
        var bar_scroll = self._bar.handle_mouse(event)
        if bar_scroll >= 0:
            self.scroll = bar_scroll
            self.focused = True
            return True
        if not panel.contains(event.pos):
            # A bare press outside the pane drops focus (mouse-mode 1003
            # delivers hover with no button — don't steal focus on those).
            if event.button != MOUSE_BUTTON_NONE and event.pressed \
                    and not event.motion:
                self.focused = False
            return False
        # Wheel scrolls the list.
        if event.pressed and not event.motion:
            if picker_wheel_scroll(
                event.button, self.scroll, len(self.matches), self._list_height,
            ):
                self.focused = True
                return True
        if event.button != MOUSE_BUTTON_LEFT:
            return True
        if not event.pressed or event.motion:
            return True
        self.focused = True
        # Below the title row but inside the pane: a row click.
        if self._list_height <= 0 \
                or event.pos.y < self._list_top \
                or event.pos.y >= self._list_top + self._list_height:
            return True
        var index = self.scroll + (event.pos.y - self._list_top)
        if index < 0 or index >= len(self.matches):
            return True
        if (event.mods & MOD_META) != 0:
            self.text_selection.clear()
            self._toggle_mark(index)
            return True
        if (event.mods & MOD_SHIFT) != 0:
            self.text_selection.clear()
            self._range_to(index)
            return True
        # Plain press: arm a potential text drag (a bare click still selects
        # this row below; a press-and-drag becomes a text selection, driven
        # by the in-flight branch at the top on the following motion events).
        _ = self.text_selection.handle_mouse(event)
        # Plain click selects only this row; a double-click opens.
        self._select_only(index)
        if event.click_count >= 2:
            self._queue_opens()
        return True
