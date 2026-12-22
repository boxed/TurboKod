"""Input events: keys, mouse, resize, quit.

The Borland design splits "what kind of event" between four orthogonal `evXxx`
flags and a union — workable in C++, awkward in Mojo. We use a single tagged
discriminant (`kind`) on a plain struct, with the per-kind payload fields zeroed
when not in use. This is a few bytes wasted per event for a much friendlier API.
"""

from .geometry import Point


# --- Event kinds -------------------------------------------------------------

comptime EVENT_NONE      = UInt8(0)
comptime EVENT_KEY       = UInt8(1)
comptime EVENT_MOUSE     = UInt8(2)
comptime EVENT_RESIZE    = UInt8(3)
comptime EVENT_QUIT      = UInt8(4)
comptime EVENT_PASTE     = UInt8(5)
# A path the host wants the desktop to open. Arrives via the private
# ``__mvc_open:`` OSC injected by the native wrapper when a second
# command-line invocation forwards its argv to the running primary.
# The path is carried in ``text``; the desktop stat()s it and dispatches
# to ``open_project`` (dirs) or ``open_file`` (everything else).
#
# When the host supplies a target line (``turbokod://open?...&line=N``
# URLs are translated this way), the 1-based line number is carried in
# ``pos.y`` and ``pos.x`` is unused. ``pos.y == 0`` means "no line".
comptime EVENT_OPEN_PATH = UInt8(6)
# Window-level focus changes from the host terminal. Emitted by
# ``terminal.mojo``'s parser when xterm focus reporting (``CSI ?1004h``,
# enabled in ``Terminal.start``) delivers ``ESC[I`` / ``ESC[O``. Hosts
# typically hook ``EVENT_FOCUS_OUT`` to flush autosave; ``EVENT_FOCUS_IN``
# is emitted for completeness so consumers can refresh externally
# modified state if they want to.
comptime EVENT_FOCUS_IN  = UInt8(7)
comptime EVENT_FOCUS_OUT = UInt8(8)
# Bare modifier-key transition. Emitted by the native wrapper (via the
# private ``ESC [ <mod-id> ; <state> z`` CSI sequence) whenever a single
# modifier key is pressed or released with no other key. Used by the
# editor to detect Alt taps (which convert a multi-line selection into
# one caret per line) and tap-then-hold gestures (column mode). The
# ``key`` field carries the modifier id (1=Shift, 2=Alt, 3=Ctrl,
# 4=Meta/Super) and ``pressed`` carries the new state. Real terminals
# don't emit this — feature degrades to "no Alt-tap detection" gracefully.
comptime EVENT_MOD_KEY   = UInt8(9)

# Modifier IDs carried in ``EVENT_MOD_KEY`` events' ``key`` field.
comptime MOD_KEY_SHIFT = UInt32(1)
comptime MOD_KEY_ALT   = UInt32(2)
comptime MOD_KEY_CTRL  = UInt32(3)
comptime MOD_KEY_META  = UInt32(4)


# --- Modifiers (bitmask) -----------------------------------------------------

comptime MOD_NONE  = UInt8(0)
comptime MOD_SHIFT = UInt8(1 << 0)
comptime MOD_ALT   = UInt8(1 << 1)
comptime MOD_CTRL  = UInt8(1 << 2)
# macOS ⌘ / Windows ❖ / Linux Super. A distinct modifier — Cmd+S and
# Ctrl+S deliver different events, so hotkey tables can bind them to
# different actions.
comptime MOD_META  = UInt8(1 << 3)


# --- Special key codes -------------------------------------------------------
#
# Printable keys are represented by their Unicode codepoint (UInt32).
# Special keys use values in the Unicode private-use area (0xE000..0xE0FF) so
# they cannot collide with valid characters.

comptime KEY_NONE      = UInt32(0)
comptime KEY_ENTER     = UInt32(0xE001)
comptime KEY_TAB       = UInt32(0xE002)
comptime KEY_BACKSPACE = UInt32(0xE003)
comptime KEY_ESC       = UInt32(0xE004)
comptime KEY_SPACE     = UInt32(0x0020)

comptime KEY_UP        = UInt32(0xE010)
comptime KEY_DOWN      = UInt32(0xE011)
comptime KEY_LEFT      = UInt32(0xE012)
comptime KEY_RIGHT     = UInt32(0xE013)
comptime KEY_HOME      = UInt32(0xE014)
comptime KEY_END       = UInt32(0xE015)
comptime KEY_PAGEUP    = UInt32(0xE016)
comptime KEY_PAGEDOWN  = UInt32(0xE017)
comptime KEY_INSERT    = UInt32(0xE018)
comptime KEY_DELETE    = UInt32(0xE019)

comptime KEY_F1        = UInt32(0xE020)
comptime KEY_F2        = UInt32(0xE021)
comptime KEY_F3        = UInt32(0xE022)
comptime KEY_F4        = UInt32(0xE023)
comptime KEY_F5        = UInt32(0xE024)
comptime KEY_F6        = UInt32(0xE025)
comptime KEY_F7        = UInt32(0xE026)
comptime KEY_F8        = UInt32(0xE027)
comptime KEY_F9        = UInt32(0xE028)
comptime KEY_F10       = UInt32(0xE029)
comptime KEY_F11       = UInt32(0xE02A)
comptime KEY_F12       = UInt32(0xE02B)


# --- Mouse buttons -----------------------------------------------------------

comptime MOUSE_BUTTON_NONE   = UInt8(0)
comptime MOUSE_BUTTON_LEFT   = UInt8(1)
comptime MOUSE_BUTTON_MIDDLE = UInt8(2)
comptime MOUSE_BUTTON_RIGHT  = UInt8(3)
comptime MOUSE_WHEEL_UP      = UInt8(4)
comptime MOUSE_WHEEL_DOWN    = UInt8(5)

# Maximum gap (ms) between two presses at the same screen cell that
# are still treated as a double-click. The terminal's input parser
# stamps each press's ``Event.click_count`` from this window so every
# downstream consumer (editor, dialogs, diff viewer, …) shares one
# definition rather than rolling its own.
comptime DOUBLE_CLICK_MS:    Int = 500


struct ClickCycle(ImplicitlyCopyable, Movable):
    """Counts a widget's consecutive left presses on the same spot within
    ``DOUBLE_CLICK_MS``: 1 → 2 → 3 (single, word, line), and the press after
    a triple starts over at 1. For a widget that resolves a press to its
    own position (a buffer row / column, a byte) rather than a screen
    cell."""
    var _last_ms: Int
    var _last_a: Int
    var _last_b: Int
    var _count: Int

    def __init__(out self):
        self._last_ms = 0
        self._last_a = -1
        self._last_b = -1
        self._count = 0

    def press(mut self, a: Int, b: Int, now_ms: Int) -> Int:
        """Count a press at ``(a, b)``; how many in a row it makes."""
        if now_ms - self._last_ms <= DOUBLE_CLICK_MS \
                and a == self._last_a and b == self._last_b:
            self._count += 1
        else:
            self._count = 1
        self._last_ms = now_ms
        self._last_a = a
        self._last_b = b
        var n = self._count
        if n >= 3:
            self = ClickCycle()
        return n


# --- Popup / menu mouse hit-status -------------------------------------------
#
# The shared return vocabulary for the small modal popup menus
# (diagnostic / spell / git-gutter / test-gutter / LSP-status). Each
# used to define its own identical ``<NAME>_HIT_NONE/INSIDE/OUTSIDE``
# triple — the docstrings literally chained the copy lineage ("SPELL_HIT_*
# shape", "GUTTER_HIT_* shape", …). One definition now, so a host that
# routes events through several of these menus can compare every return
# against the same constants.
#
# ``NONE`` is ``-1`` (event not ours — keep dispatching), ``INSIDE`` is a
# consumed click within the popup, ``OUTSIDE`` is a click beyond it (the
# popup self-dismisses and the host should treat the event as consumed).
comptime MENU_HIT_NONE    = -1
comptime MENU_HIT_INSIDE  = 1
comptime MENU_HIT_OUTSIDE = 2


@fieldwise_init
struct Event(ImplicitlyCopyable, Movable):
    var kind: UInt8

    # Key payload
    var key: UInt32
    var mods: UInt8

    # Mouse payload
    var pos: Point
    var button: UInt8
    var pressed: Bool   # True for press / drag-motion, False for release
    var motion: Bool    # True if this event came from drag motion (not initial press)
    # Consecutive-press counter for left/middle/right presses at the
    # same screen cell within the system double-click window. ``1``
    # for an initial press, ``2`` for a double-click, ``3`` for triple,
    # then resets. ``0`` for non-press / motion / release / non-mouse
    # events. Stamped by ``Terminal.poll_event`` at parse time so the
    # gap measured is the user's, not the consumer's processing rate.
    var click_count: UInt8
    # The pointer in thousandths of a cell, where the host knows it more
    # finely than ``pos`` (the native app: points). A pane drawn on a
    # sub-grid of another cell size maps it onto its own cells
    # (``GridSelection.grid_event``). ``mouse_event`` sets the middle of
    # ``pos``'s cell; ``fine_pos`` falls back to that when something
    # moved ``pos`` without it.
    var fine: Point

    # Resize payload (also stored in pos: width=x, height=y)

    # Paste payload
    var text: String

    def __init__(out self):
        self.kind = EVENT_NONE
        self.key = KEY_NONE
        self.mods = MOD_NONE
        self.pos = Point(0, 0)
        self.button = MOUSE_BUTTON_NONE
        self.pressed = False
        self.motion = False
        self.click_count = 0
        self.fine = Point(500, 500)
        self.text = String("")

    @staticmethod
    def key_event(key: UInt32, mods: UInt8 = MOD_NONE) -> Event:
        var event = Event()
        event.kind = EVENT_KEY
        event.key = key
        event.mods = mods
        return event

    @staticmethod
    def mouse_event(
        pos: Point,
        button: UInt8,
        pressed: Bool = True,
        motion: Bool = False,
        mods: UInt8 = MOD_NONE,
        click_count: UInt8 = 0,
    ) -> Event:
        var event = Event()
        event.kind = EVENT_MOUSE
        event.pos = pos
        event.button = button
        event.pressed = pressed
        event.motion = motion
        event.mods = mods
        event.click_count = click_count
        event.fine = Point(pos.x * 1000 + 500, pos.y * 1000 + 500)
        return event

    def fine_pos(self) -> Point:
        """``fine``, or the middle of ``pos``'s cell when the two disagree
        (an event whose ``pos`` was rewritten)."""
        if self.fine.x // 1000 == self.pos.x and self.fine.y // 1000 == self.pos.y:
            return self.fine
        return Point(self.pos.x * 1000 + 500, self.pos.y * 1000 + 500)

    @staticmethod
    def resize_event(width: Int, height: Int) -> Event:
        var event = Event()
        event.kind = EVENT_RESIZE
        event.pos = Point(width, height)
        return event

    @staticmethod
    def quit_event() -> Event:
        var event = Event()
        event.kind = EVENT_QUIT
        return event

    @staticmethod
    def paste_event(var text: String) -> Event:
        var event = Event()
        event.kind = EVENT_PASTE
        event.text = text^
        return event

    @staticmethod
    def focus_event(focused: Bool) -> Event:
        var event = Event()
        event.kind = EVENT_FOCUS_IN if focused else EVENT_FOCUS_OUT
        return event

    @staticmethod
    def mod_key_event(mod_id: UInt32, pressed: Bool) -> Event:
        """A bare modifier key transition. ``mod_id`` is one of the
        ``MOD_KEY_*`` constants; ``pressed`` is True for press, False
        for release."""
        var event = Event()
        event.kind = EVENT_MOD_KEY
        event.key = mod_id
        event.pressed = pressed
        return event

    @staticmethod
    def open_path_event(var path: String, line: Int = 0) -> Event:
        var event = Event()
        event.kind = EVENT_OPEN_PATH
        event.text = path^
        # ``line`` is 1-based; 0 means "no jump". Stored in ``pos.y`` so
        # the existing ``pos`` slot does double duty without bloating the
        # struct.
        event.pos = Point(0, line)
        return event

    def is_key(self, key: UInt32) -> Bool:
        return self.kind == EVENT_KEY and self.key == key

    def is_char(self, c: UInt32) -> Bool:
        return self.kind == EVENT_KEY and self.key == c
