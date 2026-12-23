"""Popup that opens when the user clicks the per-line bar in the
git-changes gutter, or jumps to a change chunk with Ctrl+Shift+Up/Down.

It does two things at once:

* paints the block's **old code** (the lines at HEAD) directly below the
  changed lines (above them when there's no room below), column-aligned
  with them, so the user can eyeball the
  before/after without leaving the editor; and
* offers a **Revert this chunk** action (Enter, Cmd+Alt+Z, or click) that
  restores the block to HEAD.

While open it also forwards Ctrl+Shift+Up/Down back to the host as
``GUTTER_ACTION_PREVIOUS`` / ``GUTTER_ACTION_NEXT`` so the user can walk
through every change chunk, re-anchoring the preview at each one.

The host (Desktop) owns opening it from ``Editor.consume_git_revert_request``
and routing keyboard / mouse events to it before any other widget.
"""

from std.collections.list import List

from .canvas import Canvas, paint_drop_shadow
from .painter import Painter
from .cell import Cell
from .colors import Attr, BLACK, GREEN, RED, WHITE
from .events import (
    Event, EVENT_KEY,
    KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_UP,
    MENU_HIT_NONE,
    MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT,
)
from .geometry import Point, Rect
from .git_changes import GitRevertRequest
from .string_utils import display_columns
from .anchored_menu import anchored_menu_mouse


# Action codes returned to the host on resolve.
comptime GUTTER_ACTION_NONE   = 0
comptime GUTTER_ACTION_REVERT = 1
comptime GUTTER_ACTION_PREVIOUS   = 2
comptime GUTTER_ACTION_NEXT   = 3


comptime _LABEL_REVERT = String("Revert this chunk")


@fieldwise_init
struct _GutterLayout(Copyable, Movable):
    """Resolved on-screen placement of the popup, shared by paint and
    hit-testing. ``rect`` is the whole popup (header + old-code rows);
    ``header_row`` is the screen row of the actionable Revert bar;
    ``old_start`` is the screen row of the first old-code line."""
    var rect: Rect
    var header_row: Int
    var old_start: Int


struct GitGutterMenu(Movable):
    """Modal popup anchored to a git-change block — shows the old code and
    a Revert action."""

    var active: Bool
    var submitted: Bool
    var action: Int
    var req: GitRevertRequest
    """What it was opened for. The host's submit handler reads ``row`` to
    recompute the revert block at submission time (the buffer can't shift
    while the modal is up, but recomputing keeps the cached baseline the
    single source of truth), and ``is_deletion`` to pick
    ``compute_deletion_revert_block`` over ``compute_revert_block``."""
    var selected: Int
    var tracking: Bool
    """True between a captured left-press on the Revert bar and its matching
    release — the action only fires on release, like a button."""

    def __init__(out self):
        self.active = False
        self.submitted = False
        self.action = GUTTER_ACTION_NONE
        self.req = GitRevertRequest(-1, 0, 0, 0, -1, 1, List[String](), False)
        self.selected = 0
        self.tracking = False

    def open(mut self, request: GitRevertRequest):
        self = GitGutterMenu()
        self.req = request.copy()
        self.req.new_count = max(self.req.new_count, 1)
        self.active = True

    def close(mut self):
        self = GitGutterMenu()

    def _resolve(mut self, action: Int):
        self.action = action
        self.submitted = True

    def _body_width(self) -> Int:
        """Display columns of the widest thing the popup must fit — the
        Revert label or any old-code line."""
        var width = display_columns(_LABEL_REVERT)
        for ref head_line in self.req.head_lines:
            var line_width = display_columns(head_line)
            if line_width > width:
                width = line_width
        return width

    def _layout(self, container: Rect) -> _GutterLayout:
        """Place the popup. Preferred: old code stacked directly *below* the
        changed block (first old line on the row just under the last changed
        line, header at the bottom) so columns line up with the new code
        above — and the drop shadow falls on the code below, never over the
        chunk itself. Flips *above* the block when there isn't room below;
        falls back to the click anchor when the block isn't on screen."""
        var length = len(self.req.head_lines)
        var rows_total = length + 1   # old-code lines + header
        # Left edge sits one column left of the text so a ``-`` marker can
        # share the gutter column while the code itself stays at ``text_x``,
        # exactly under the new code.
        var left = self.req.text_x - 1
        if left < container.a.x:
            left = container.a.x
        var width = self._body_width() + 2   # marker column + 1 trailing pad
        var right = left + width
        if right > container.b.x:
            right = container.b.x

        var header_row: Int
        var old_start: Int
        var top: Int
        if self.req.block_top_y >= 0:
            var top_below = self.req.block_top_y + self.req.new_count
            if top_below + rows_total <= container.b.y:
                # Below: [old…][header], first old line abuts the change.
                top = top_below
                old_start = top
                header_row = top + length
            else:
                # Above: [header][old…], last old line abuts the change.
                top = self.req.block_top_y - rows_total
                if top < container.a.y:
                    top = container.a.y
                header_row = top
                old_start = top + 1
        else:
            top = self.req.anchor_y + 1
            old_start = top
            header_row = top + length
            if top + rows_total > container.b.y:
                top = container.b.y - rows_total
                if top < container.a.y:
                    top = container.a.y
                old_start = top
                header_row = top + length
        return _GutterLayout(
            Rect(left, top, right, top + rows_total), header_row, old_start,
        )

    def paint(self, mut canvas: Canvas, container: Rect):
        if not self.active:
            return
        var lay = self._layout(container)
        var rect = lay.rect
        paint_drop_shadow(canvas, rect)
        var painter = Painter(rect)
        # Old code reads as "removed": white-on-red, with a ``-`` marker in
        # the gutter column, matching the diff convention used elsewhere.
        var removed_attr = Attr(WHITE, RED)
        var length = len(self.req.head_lines)
        for head_line_index in range(length):
            var removed_y = lay.old_start + head_line_index
            painter.fill(
                canvas, Rect(rect.a.x, removed_y, rect.b.x, removed_y + 1),
                String(" "), removed_attr,
            )
            painter.set(canvas, rect.a.x, removed_y, Cell(String("-"), removed_attr, 1))
            _ = painter.put_text(
                canvas, Point(self.req.text_x, removed_y), self.req.head_lines[head_line_index], removed_attr,
            )
        # Header / Revert bar — a green button so it reads as the action.
        var header_attr = Attr(BLACK, GREEN)
        painter.fill(
            canvas, Rect(rect.a.x, lay.header_row, rect.b.x, lay.header_row + 1),
            String(" "), header_attr,
        )
        _ = painter.put_text(
            canvas, Point(self.req.text_x, lay.header_row), _LABEL_REVERT, header_attr,
        )

    def handle_key(mut self, event: Event) -> Bool:
        if not self.active:
            return False
        if event.kind != EVENT_KEY:
            return True
        var key = event.key
        var mods = event.mods
        if key == KEY_ESC:
            self._resolve(GUTTER_ACTION_NONE)
            return True
        # Ctrl+Shift+Up/Down walks to the previous / next chunk — the host
        # re-navigates the editor and re-opens the popup there.
        if (mods & MOD_CTRL) != 0 and (mods & MOD_SHIFT) != 0 \
                and (mods & MOD_ALT) == 0 and (mods & MOD_META) == 0:
            if key == KEY_UP:
                self._resolve(GUTTER_ACTION_PREVIOUS)
                return True
            if key == KEY_DOWN:
                self._resolve(GUTTER_ACTION_NEXT)
                return True
        # Cmd+Alt+Z is the same revert the action bar performs.
        if (mods & MOD_META) != 0 and (mods & MOD_ALT) != 0 \
                and key == UInt32(ord("z")):
            self._resolve(GUTTER_ACTION_REVERT)
            return True
        if key == KEY_ENTER:
            self._resolve(GUTTER_ACTION_REVERT)
            return True
        # Modal — swallow everything else so it doesn't reach the editor.
        return True

    def handle_mouse(mut self, event: Event, container: Rect) -> Int:
        """Button-like press / release on the Revert bar (see
        ``anchored_menu_mouse``): press inside arms tracking, release on the
        bar fires the revert. Clicks elsewhere (including the old-code rows)
        are swallowed; a press/release outside dismisses."""
        if not self.active:
            return MENU_HIT_NONE
        var lay = self._layout(container)
        var r = anchored_menu_mouse(
            event, lay.rect, lay.header_row, 1,
            self.selected, self.tracking,
        )
        if r.cancel:
            self._resolve(GUTTER_ACTION_NONE)
        elif r.fired_row == 0:
            self._resolve(GUTTER_ACTION_REVERT)
        return r.hit
