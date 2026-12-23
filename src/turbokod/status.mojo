"""Status bar with classic F-key shortcut display, plus a row of
tabs for the project's run/debug targets.

Layout (left to right): F-key shortcuts, then target tabs, then the
right-aligned diagnostic message. Tabs sit in the middle so they
remain visible on every project — even with a long LSP indicator on
the right and several shortcuts on the left, only the message gets
clipped first."""

from std.collections.list import List

from .canvas import Canvas, popup_size_for_text
from .painter import Painter, paint_tooltip_popup
from .colors import Attr, BLACK, BLUE, GREEN, LIGHT_GRAY, RED, WHITE
from .events import (
    Event, EVENT_MOUSE, MOUSE_BUTTON_LEFT,
)
from .geometry import Point, Rect
from .posix import monotonic_ms
from .string_utils import display_columns
from .anchored_menu import anchored_menu_rect


def status_error_attr() -> Attr:
    """The status bar's color for a failure message."""
    return Attr(RED, LIGHT_GRAY)


comptime _MESSAGE_HOLD_MS = 5000


# Braille spinner frames. ~80 ms per frame ⇒ one full rotation per 800 ms,
# fast enough to read as "working" without flicker. The status bar paints
# once per app frame (≈20 fps), so each cycle through this list takes
# 10 paints — well above the user-perceptible threshold.
def _spinner_glyph_now() -> String:
    var index = (monotonic_ms() // 80) % 10
    if index == 0:
        return String("⠋")
    if index == 1:
        return String("⠙")
    if index == 2:
        return String("⠹")
    if index == 3:
        return String("⠸")
    if index == 4:
        return String("⠼")
    if index == 5:
        return String("⠴")
    if index == 6:
        return String("⠦")
    if index == 7:
        return String("⠧")
    if index == 8:
        return String("⠇")
    return String("⠏")


@fieldwise_init
struct StatusItem(ImplicitlyCopyable, Movable):
    var key: String
    var description: String


@fieldwise_init
struct StatusTab(ImplicitlyCopyable, Movable):
    """One target tab. ``running`` and ``debugging`` flag the tab so
    the user gets a visible indicator that something is in flight for
    *this* target — different from "this is the active tab"."""
    var label: String
    var running: Bool
    var debugging: Bool


@fieldwise_init
struct _TabHit(ImplicitlyCopyable, Movable):
    """Cached hit-rect for one painted tab, captured during ``paint``
    so a subsequent click can route to the right tab without us
    re-deriving the layout. ``start_x`` / ``end_x`` are the inclusive /
    exclusive column bounds of the tab's painted glyphs."""
    var start_x: Int
    var end_x: Int
    var index: Int


comptime _TOOLTIP_HOVER_MS = 400
"""Cursor must rest on the message for this many milliseconds before
the tooltip pops. Long enough that a user briefly crossing the right
side of the bar doesn't trigger a flash, short enough that hovering
deliberately feels responsive."""


comptime _TOOLTIP_MAX_WIDTH = 56
"""Hard cap on the tooltip popup width. Wider tooltips wrap; this
keeps the box from spanning the whole screen on a wide terminal."""


struct StatusBar(Movable):
    var items: List[StatusItem]
    var tabs: List[StatusTab]
    # When True, paint an at-a-glance "uncommitted changes" indicator in
    # the git cluster after the F-key shortcuts, just after the branch.
    # Set every frame by the host from its project-level git poll; the
    # bar itself never computes it.
    var git_dirty: Bool
    # Branch HEAD is on, painted at the far left of the git cluster.
    # Set every frame by the host alongside ``git_dirty``; empty (not a
    # repo, no project) paints nothing.
    var git_branch: String
    # Count of locally committed but unpushed commits (ahead of upstream).
    # Set every frame by the host alongside ``git_dirty``; painted as an
    # "↑N unpushed" indicator next to the dirty dot. 0 ⇒ nothing to push.
    var git_unpushed: Int
    var active_tab: Int          # index into ``tabs``, or -1
    var message: String          # right-aligned diagnostic / status text
    var message_attr: Attr       # color for the diagnostic; default = subtle
    var message_clickable: Bool  # True when caller marked the message as click-receiving
    # Tag identifying which subsystem owns the current message
    # (``"lsp"``, ``"dap"``, …). Empty for messages set without an
    # owner. The host's click handler reads this to route a click on
    # the message rect to the right info dialog — the message slot is
    # shared between LSP and DAP status, so we can't infer ownership
    # from state alone (e.g. an LSP message can sit there while DAP is
    # also active).
    var message_owner: String
    var message_spinner: Bool    # True ⇒ animated braille spinner prefixed to the message
    # When ``message`` was set (``monotonic_ms``), for ``holds_message``.
    var message_set_ms: Int
    # Hover tooltip: longer-form description shown when the cursor
    # rests on the message rect for ``_TOOLTIP_HOVER_MS``. Set
    # alongside ``message`` via ``set_message(tooltip=...)``; empty
    # disables the popup. Use this for state the short message can
    # only hint at — e.g. *why* the LSP is "analyzing edits…".
    var message_tooltip: String
    # Wallclock at which the cursor first entered the message rect.
    # ``-1`` when the cursor isn't on the message; once the dwell
    # exceeds ``_TOOLTIP_HOVER_MS`` the popup paints. ``_hover_y`` is the
    # pointer's row, which the popup sits just above.
    var _hover_since_ms: Int
    var _hover_y: Int
    var _tab_hits: List[_TabHit] # captured by ``paint`` for ``hit_test``
    # Painted bounds of the right-aligned message — captured by ``paint``
    # so a subsequent click can hit-test it without recomputing layout.
    # Inclusive ``start_x`` / exclusive ``end_x`` column bounds.
    var _message_start_x: Int
    var _message_end_x: Int
    # Painted bounds of the git uncommitted/unpushed indicator cluster —
    # captured by ``paint`` so a click on it can open the git view.
    # ``start_x >= end_x`` ⇒ nothing painted (clean repo), so no hit target.
    var _git_start_x: Int
    var _git_end_x: Int

    def __init__(out self):
        self.items = List[StatusItem]()
        self.tabs = List[StatusTab]()
        self.git_dirty = False
        self.git_branch = String("")
        self.git_unpushed = 0
        self.active_tab = -1
        self.message = String("")
        self.message_attr = Attr(BLACK, LIGHT_GRAY)
        self.message_clickable = False
        self.message_owner = String("")
        self.message_spinner = False
        self.message_set_ms = 0
        self.message_tooltip = String("")
        self._hover_since_ms = -1
        self._hover_y = 0
        self._tab_hits = List[_TabHit]()
        self._message_start_x = 0
        self._message_end_x = 0
        self._git_start_x = 0
        self._git_end_x = 0

    def add(mut self, var key: String, var description: String):
        self.items.append(StatusItem(key^, description^))

    def set_message(
        mut self, var text: String, attr: Attr, clickable: Bool = False,
        spinner: Bool = False, var tooltip: String = String(""),
        var owner: String = String(""),
    ):
        """Set the right-aligned status text (LSP state, errors, etc.).

        ``clickable`` flags the message as a click target — clicks on
        the painted message rect are reported via ``hit_test_message``.
        Defaults to False so casual status updates (find/replace counts,
        DAP state, etc.) don't accidentally pick up a click handler when
        the LSP indicator was the previous tenant of this slot.

        ``spinner`` opts the message into a one-glyph braille spinner
        rendered just to the left of the text. Used for "we're waiting
        on the LSP" states (starting up, looking up a symbol).

        ``tooltip`` is a longer description shown after the cursor
        dwells on the message for ``_TOOLTIP_HOVER_MS``. Use it for
        explanation that doesn't fit in the short message — e.g. why
        the spinner is spinning. Empty disables the tooltip.

        ``owner`` tags which subsystem put this message in the slot
        (``"lsp"``, ``"dap"``, …). The host's click handler reads it
        to route the click to the matching info dialog — without this,
        a click on a DAP message would land in the LSP dialog because
        the message slot is shared between subsystems."""
        self.message = text^
        self.message_attr = attr
        self.message_clickable = clickable
        self.message_spinner = spinner
        self.message_tooltip = tooltip^
        self.message_owner = owner^
        self.message_set_ms = monotonic_ms()

    def holds_message(self, now_ms: Int) -> Bool:
        """Whether a one-off message (set without an ``owner``: an
        on-save result, a find count) is still young enough to keep the
        slot. The LSP and DAP indicators rewrite it every frame, so
        without this they'd replace such a message before it was ever
        seen; they wait ``_MESSAGE_HOLD_MS`` instead."""
        return len(self.message_owner.as_bytes()) == 0 \
            and len(self.message.as_bytes()) > 0 \
            and now_ms - self.message_set_ms < _MESSAGE_HOLD_MS

    def set_tabs(
        mut self, var tabs: List[StatusTab], active_tab: Int,
    ):
        """Replace the target-tab strip. ``active_tab`` is the index
        of the user's currently selected target, or -1 when there is
        none. Out-of-range values are silently clamped to -1 so a
        caller can pass through an unvalidated index."""
        self.tabs = tabs^
        if active_tab < 0 or active_tab >= len(self.tabs):
            self.active_tab = -1
        else:
            self.active_tab = active_tab

    def paint(mut self, mut canvas: Canvas, container_bounds: Rect):
        # Same palette as the menu bar: dark text on light gray, hot keys in red.
        var bg = Attr(BLACK, LIGHT_GRAY)
        var key_attr = Attr(RED, LIGHT_GRAY)
        var description_attr = Attr(BLACK, LIGHT_GRAY)
        var y = container_bounds.b.y - 1
        # Status bar owns the bottom row only — bind a Painter to that
        # one-row strip so an over-long label can't bleed up into the
        # editor stack above.
        var bar_rect = Rect(0, y, container_bounds.b.x, container_bounds.b.y)
        var painter = Painter(bar_rect)
        painter.fill(canvas, bar_rect, String(" "), bg)
        var x = 1
        for ref item in self.items:
            var k = item.key
            var d = item.description
            _ = painter.put_text(canvas, Point(x, y), k, key_attr)
            x += display_columns(k) + 1
            _ = painter.put_text(canvas, Point(x, y), d, description_attr)
            x += display_columns(d) + 2
        # Project-level git cluster, first thing after the shortcuts:
        # the current branch, then a green dot plus "uncommitted" to tell
        # the user at a glance that the working tree has changes to
        # commit — no need to open the git/review features. The dot is
        # painted only when dirty; a clean tree shows just the branch.
        # Capture the cluster's left edge so a click anywhere on the
        # indicator(s) can open the git view; ``_git_end_x`` advances with
        # each painted indicator. Nothing painted ⇒ start_x == end_x ⇒ no hit
        # target (no project, or not a repo).
        self._git_start_x = x
        # Branch name leads the cluster: "which branch am I on" is the
        # question that frames the other two indicators, so it reads
        # left-to-right as "on <branch>, dirty, N to push". Blue to set
        # it apart from the F-key descriptions sharing this palette.
        if len(self.git_branch.as_bytes()) > 0:
            _ = painter.put_text(
                canvas, Point(x, y), self.git_branch, Attr(BLUE, LIGHT_GRAY),
            )
            x += display_columns(self.git_branch) + 2
        if self.git_dirty:
            _ = painter.put_text(canvas, Point(x, y), String("●"), Attr(GREEN, LIGHT_GRAY))
            x += 2
            var uncommitted_label = String("uncommitted")
            _ = painter.put_text(canvas, Point(x, y), uncommitted_label, description_attr)
            x += display_columns(uncommitted_label) + 2
        # Unpushed-commits indicator, just after the dirty dot: an up-arrow
        # plus "N unpushed" flags commits that are committed locally but not
        # yet on the upstream. Independent of ``git_dirty`` — a clean tree
        # can still have commits to push. Painted only when there's at least
        # one; nothing shows when up to date.
        if self.git_unpushed > 0:
            _ = painter.put_text(canvas, Point(x, y), String("↑"), Attr(GREEN, LIGHT_GRAY))
            x += 2
            var unpushed_label = String(self.git_unpushed) + String(" unpushed")
            _ = painter.put_text(canvas, Point(x, y), unpushed_label, description_attr)
            x += display_columns(unpushed_label) + 2
        # End of the cluster (exclusive). The trailing ``+ 2`` gap above is
        # included so the whole painted span — not just the last glyph — is
        # clickable; harmless when empty since start_x == end_x then.
        self._git_end_x = x
        # Target tabs: painted in the gap between F-key shortcuts and
        # the right-aligned status message. The active tab is
        # reverse-video so the user can see at a glance which target
        # Ctrl+R will run. We capture per-tab bounds in ``_tab_hits`` so
        # the click handler can route hits without recomputing the
        # layout.
        self._tab_hits = List[_TabHit]()
        if len(self.tabs) > 0:
            x += 1
            for tab_index in range(len(self.tabs)):
                if x >= container_bounds.b.x - 1:
                    break
                var tab = self.tabs[tab_index]
                var label = tab.label
                if tab.running:
                    var joined = String("● ") + label
                    label = joined^
                elif tab.debugging:
                    var joined = String("◆ ") + label
                    label = joined^
                var rendered = String(" ") + label + String(" ")
                var width = display_columns(rendered)
                var attr: Attr
                if tab_index == self.active_tab:
                    # Reverse: white-on-blue tells the eye "this is selected"
                    # at a glance, while non-active tabs sit in the same
                    # palette as everything else on the bar.
                    attr = Attr(WHITE, BLUE)
                else:
                    attr = Attr(BLACK, LIGHT_GRAY)
                _ = painter.put_text(canvas, Point(x, y), rendered, attr)
                # Clip the recorded hit rect to the bar width — a tab whose
                # end overruns is painted clipped, but a full-width hit rect
                # would claim cells it never painted (and steal clicks from
                # the right-aligned message). Mirrors tab_bar's cap.
                var end = x + width
                if end > container_bounds.b.x:
                    end = container_bounds.b.x
                self._tab_hits.append(_TabHit(x, end, tab_index))
                x += width + 1
        # Right-aligned status message — clamped so it never collides with
        # the F-key list on narrow terminals (left side wins). When the
        # caller flagged ``message_spinner``, prepend an animated braille
        # glyph (and a separating space) inside the same painted rect so
        # the click target naturally covers the spinner too.
        self._message_start_x = 0
        self._message_end_x = 0
        if len(self.message.as_bytes()) > 0:
            var rendered = self.message
            if self.message_spinner:
                rendered = _spinner_glyph_now() + String(" ") + self.message
            var msg_w = display_columns(rendered)
            var message_x = container_bounds.b.x - msg_w - 1
            if message_x < x + 1:
                return
            _ = painter.put_text(canvas, Point(message_x, y), rendered, self.message_attr)
            self._message_start_x = message_x
            self._message_end_x = message_x + msg_w

    def update_hover(mut self, pos: Point, container_bounds: Rect):
        """Track whether the cursor is currently resting on the
        message rect so ``paint_tooltip`` can decide when the dwell
        has exceeded ``_TOOLTIP_HOVER_MS``. Call this once per frame
        from the host's mouse-move dispatcher (or with an
        out-of-bounds ``pos`` when the pointer leaves the screen).

        The hover only counts if the message has a non-empty
        ``message_tooltip`` — set_message callers explicitly opt in
        per state, so we don't pop a tooltip on simple confirmations
        like "Saved foo.py" that have nothing extra to say.
        """
        if pos.y != container_bounds.b.y - 1 \
                or self._message_start_x >= self._message_end_x \
                or pos.x < self._message_start_x \
                or pos.x >= self._message_end_x \
                or len(self.message_tooltip.as_bytes()) == 0:
            self._hover_since_ms = -1
            return
        if self._hover_since_ms < 0:
            self._hover_since_ms = monotonic_ms()
        # Re-anchor on every refresh so the popup follows the pointer
        # if the user slides along the message instead of resting
        # exactly on one cell.
        self._hover_y = pos.y


    def paint_tooltip(self, mut canvas: Canvas, container_bounds: Rect):
        """Overlay the message-tooltip popup if the dwell has exceeded
        the hover threshold. Called by the host after every other
        widget so the popup z-orders above the windows / menu bar /
        prompts that share the same screen.
        """
        if self._hover_since_ms < 0:
            return
        if len(self.message_tooltip.as_bytes()) == 0:
            return
        if monotonic_ms() - self._hover_since_ms < _TOOLTIP_HOVER_MS:
            return
        var max_box_w = container_bounds.b.x - 2
        if max_box_w > _TOOLTIP_MAX_WIDTH:
            max_box_w = _TOOLTIP_MAX_WIDTH
        if max_box_w < 5:
            return
        var size = popup_size_for_text(
            self.message_tooltip, max_box_w, container_bounds.b.y,
        )
        var w = size[0]
        var height = size[1]
        if w == 0 or height == 0:
            return
        # Anchor just above the cursor so the popup floats over the
        # hovered message instead of off-screen below the bottom row.
        # Right-align the box to the message rect when possible so it
        # visually points at the spinner rather than dangling left.
        # Right-aligned with the message, just above the hovered cell.
        var r = anchored_menu_rect(
            self._message_end_x - w, self._hover_y, w, height, container_bounds, True,
        )
        paint_tooltip_popup(canvas, r, self.message_tooltip)

    def hit_test_message(self, pos: Point, container_bounds: Rect) -> Bool:
        """True if ``pos`` lands on a click-marked message. Returns False
        for non-clickable messages even when the geometry matches, so
        non-LSP messages can sit in the same slot without claiming
        clicks meant for whatever's underneath."""
        if not self.message_clickable:
            return False
        if pos.y != container_bounds.b.y - 1:
            return False
        if self._message_start_x >= self._message_end_x:
            return False
        return self._message_start_x <= pos.x and pos.x < self._message_end_x

    def hit_test_git(self, pos: Point, container_bounds: Rect) -> Bool:
        """True if ``pos`` lands on the branch / uncommitted / unpushed
        indicator cluster — the host opens the git view on such a click.
        False when nothing was painted (no project, or not a repo ⇒
        ``_git_start_x == _git_end_x``)."""
        if pos.y != container_bounds.b.y - 1:
            return False
        if self._git_start_x >= self._git_end_x:
            return False
        return self._git_start_x <= pos.x and pos.x < self._git_end_x

    def hit_test_tab(self, pos: Point, container_bounds: Rect) -> Int:
        """Return the index of the tab clicked at ``pos``, or -1 if no
        tab was hit. Hit rects are populated by ``paint`` and the bar
        only occupies the bottom row, so callers don't need to gate
        on row before calling — we do."""
        if pos.y != container_bounds.b.y - 1:
            return -1
        for ref tab_hit in self._tab_hits:
            if tab_hit.start_x <= pos.x and pos.x < tab_hit.end_x:
                return tab_hit.index
        return -1

    def handle_mouse(mut self, event: Event, container_bounds: Rect) -> Int:
        """Route a mouse event onto the tab strip. Returns the index of
        the clicked tab on a left-button press, or -1 if the event
        didn't land on a tab.

        Match-on-press (rather than release) so the click feels
        responsive — the active tab updates the moment the button goes
        down, like every other widget in this codebase."""
        if event.kind != EVENT_MOUSE:
            return -1
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed:
            return -1
        if event.motion:
            return -1
        return self.hit_test_tab(event.pos, container_bounds)
