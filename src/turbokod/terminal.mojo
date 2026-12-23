"""Terminal driver: raw mode, ANSI output, escape-sequence input parsing.

Pure Mojo: no Python interop, no ncurses. The OS-level work (termios, ioctl,
poll, read) is delegated to ``posix.mojo`` which wraps libc through
``external_call``. Stdout writes go through ``std.io.file_descriptor``.

Cell diffing and the escape-sequence → Event parser are pure Mojo and don't
touch the OS at all, so they're easy to unit-test (see ``tests/test_core.mojo``).
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.io.file_descriptor import RawFileDescriptor
from std.ffi import c_int

from .canvas import Canvas
from .cell import Cell
from .colors import (
    attr_to_sgr, attr_to_sgr_rgb, attr_to_sgr_indexed, default_attr,
)
from .events import (
    DOUBLE_CLICK_MS, Event, EVENT_MOUSE, EVENT_NONE, EVENT_OPEN_PATH,
    EVENT_RESIZE, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_HOME, KEY_END,
    KEY_PAGEUP, KEY_PAGEDOWN, KEY_INSERT, KEY_DELETE, KEY_F1, KEY_F2, KEY_F3,
    KEY_F4, KEY_F5, KEY_F6, KEY_F7, KEY_F8, KEY_F9, KEY_F10, KEY_F11, KEY_F12,
    KEY_ENTER, KEY_TAB, KEY_BACKSPACE, KEY_ESC, MOD_NONE, MOD_SHIFT, MOD_ALT,
    MOD_CTRL, MOD_META, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_MIDDLE,
    MOUSE_BUTTON_NONE, MOUSE_BUTTON_RIGHT, MOUSE_WHEEL_UP, MOUSE_WHEEL_DOWN,
)
from .geometry import Point
from .posix import (
    STDIN_FD, STDOUT_FD, TCSANOW, TERMIOS_SIZE, alloc_zero_buffer,
    append_string_bytes, cfmakeraw, get_window_size, getenv_value,
    monotonic_ms, poll_readable, query_size_via_cursor, read_into, tcflush,
    tcgetattr, tciflush_value, tcsetattr, write_buffer, write_string,
)


# --- ANSI sequences ---------------------------------------------------------

comptime ESC = String("\x1b")
comptime CSI = String("\x1b[")

comptime SEQ_ALT_SCREEN_ON  = String("\x1b[?1049h")
comptime SEQ_ALT_SCREEN_OFF = String("\x1b[?1049l")
comptime SEQ_CURSOR_HIDE    = String("\x1b[?25l")
comptime SEQ_CURSOR_SHOW    = String("\x1b[?25h")
comptime SEQ_RESET          = String("\x1b[0m")
comptime SEQ_CLEAR_SCREEN   = String("\x1b[2J")
comptime SEQ_CURSOR_HOME    = String("\x1b[H")
# Mouse:
#   1002 = button-event tracking — motion while a button is held (drag).
#   1003 = any-event tracking    — motion with no button held (hover).
# The native host treats these as independent flags, so we enable both:
# 1002 alone misses hover-to-switch in the menu bar, 1003 alone drops drag
# events while click-and-holding. 1006 selects SGR-encoded reports.
comptime SEQ_MOUSE_ON  = String("\x1b[?1002h\x1b[?1003h\x1b[?1006h")
comptime SEQ_MOUSE_OFF = String("\x1b[?1006l\x1b[?1003l\x1b[?1002l")
# xterm focus reporting (DECSET 1004): the terminal emits ``ESC[I``
# when its window gains focus and ``ESC[O`` when it loses focus.
# Honored by xterm, iTerm2, Alacritty, Kitty, WezTerm, Windows
# Terminal, and Apple Terminal.app. tmux passes them through with
# ``set -g focus-events on``. Terminals that don't support 1004
# silently ignore the enable, so leaving it on by default is safe.
comptime SEQ_FOCUS_ON  = String("\x1b[?1004h")
comptime SEQ_FOCUS_OFF = String("\x1b[?1004l")
# Force xterm-style modifier reporting on cursor & function keys, so shift /
# ctrl with the arrows arrive as `ESC[1;<mod><letter>` even in terminals
# (iTerm2!) that otherwise strip the modifiers.
comptime SEQ_MODIFY_KEYS_ON  = String("\x1b[>1;2m\x1b[>2;2m\x1b[>4;2m")
comptime SEQ_MODIFY_KEYS_OFF = String("\x1b[>1m\x1b[>2m\x1b[>4m")
# Mouse-pointer shape is signalled by piggy-backing on OSC 2 (window
# title). The native turbokod host recognizes titles starting with
# ``__mvc_cursor:`` as a private cursor-shape command and routes them
# to the platform cursor instead of the title bar; generic terminals
# either ignore the prefix or briefly flash it as a title — the trade-
# off is worth not having to fork ``alacritty_terminal`` to dispatch a
# new OSC. The shape names map to ``winit::CursorIcon`` variants.
comptime POINTER_SHAPE_PREFIX = String("\x1b]2;__mvc_cursor:")
comptime POINTER_SHAPE_SUFFIX = String("\x07")
# C0 BEL: ``beep`` sends it for an unhandled chord (Ctrl+/Cmd+letter
# that isn't bound to anything), ``Terminal.bell`` for a ping that lands
# while the user is elsewhere. Real terminals honor their user's bell
# preference (audible / visible / off).
comptime SEQ_BELL = String("\x07")


def move_cursor(x: Int, y: Int) -> String:
    """1-based row;col cursor positioning."""
    return CSI + String(y + 1) + String(";") + String(x + 1) + String("H")


def beep():
    """Emit the terminal bell.

    Used as audible / visible feedback when the user presses a chord
    (Ctrl+letter, Cmd+letter, …) that isn't bound to anything. The
    alternative — silently dropping the keystroke — leaves the user
    wondering whether the app saw it.
    """
    write_string(STDOUT_FD, SEQ_BELL)


def terminal_supports_extended_underline() -> Bool:
    """``True`` when the host terminal is known to handle the
    colon-separated ``SGR 4:3`` (curly underline) and ``SGR 58:5:N``
    (separately-colored underline) extensions.

    Detection is conservative: if we can't positively identify a
    supporting terminal we say ``False`` and the caller falls back to
    plain ``SGR 4`` (which uses the foreground color for the line).

    Sniffs (in order of preference):

    * ``TURBOKOD_HOST``    — ``1`` was set by the Rust/alacritty
                             wrapper the native app used to be;
                             nothing sets it now.
    * ``WT_SESSION``       — Windows Terminal sets this on every
                             session; full support.
    * ``KITTY_WINDOW_ID``  — kitty.
    * ``TERM_PROGRAM``     — iTerm.app, WezTerm, vscode (xterm.js
                             ≥ 5.x), ghostty.
    * ``TERM``             — ``xterm-kitty``, ``alacritty``,
                             ``foot``, ``wezterm``.
    * ``VTE_VERSION``      — gnome-terminal / xfce4-terminal /
                             tilix on vte ≥ 0.52.
    * ``COLORTERM=truecolor`` is *not* sufficient (many terminals
      advertise truecolor without ``58`` support — Apple
      Terminal.app being the prominent example).
    """
    if getenv_value(String("TURBOKOD_HOST")) == String("1"):
        return True
    if len(getenv_value(String("WT_SESSION")).as_bytes()) > 0:
        return True
    if len(getenv_value(String("KITTY_WINDOW_ID")).as_bytes()) > 0:
        return True
    var term_program = getenv_value(String("TERM_PROGRAM"))
    if term_program == String("iTerm.app"):
        return True
    if term_program == String("WezTerm"):
        return True
    if term_program == String("ghostty"):
        return True
    if term_program == String("vscode"):
        return True
    var term = getenv_value(String("TERM"))
    if String("kitty") in term:
        return True
    if String("alacritty") in term:
        return True
    if String("wezterm") in term:
        return True
    if String("foot") in term:
        return True
    var vte_version = getenv_value(String("VTE_VERSION"))
    if len(vte_version.as_bytes()) > 0:
        # VTE ≥ 0.52 (5200) ships colored underline. Older builds
        # don't, but we don't bother parsing the version — anyone on
        # a vte from before 2018 gets plain underline, no harm done.
        return True
    return False


def terminal_supports_truecolor() -> Bool:
    """``True`` when the host terminal handles 24-bit ``SGR 38;2;r;g;b``.

    The authoritative signal is ``COLORTERM`` (``truecolor`` / ``24bit``),
    which nearly every modern terminal exports. Apple Terminal.app — the
    notable holdout — sets neither and is 256-color only, so it correctly
    falls through to the indexed ``38;5;N`` path. Any terminal we already
    trust for the colored-underline extension also does truecolor, so that
    set serves as a positive fallback when ``COLORTERM`` is absent.

    When ``False`` the renderer emits palette *indices* and the user's own
    terminal color scheme decides the RGB — a bundled theme then only fully
    applies in the native macOS app.
    """
    var colorterm = getenv_value(String("COLORTERM"))
    if colorterm == String("truecolor") or colorterm == String("24bit"):
        return True
    return terminal_supports_extended_underline()


# --- Terminal driver --------------------------------------------------------


struct Terminal:
    """Owns the OS-level terminal state.

    Call ``start()`` before using and ``stop()`` (in a ``finally`` block) when
    done. Mojo's context-manager protocol details have shifted across versions
    enough that an explicit start/stop pair is the most portable shape.
    """

    var _original_termios: List[UInt8]
    var _started: Bool
    var _front: Canvas
    var _queue: List[Event]
    var _queue_head: Int            # avoid List.pop(0)'s O(n) shift + churn
    var _pending: List[UInt8]       # trailing bytes of a partial escape sequence
    var _read_buf: List[UInt8]      # persistent read buffer for poll_event
    var width: Int
    var height: Int
    # Optional trace fd shared with ``LspProcess.trace_fd`` — host wires
    # them up so terminal-side events appear in the same log as
    # protocol-side events. ``-1`` disables.
    var trace_fd: Int32
    # Last mouse-pointer shape we asked the host to display. Used to
    # dedupe ``set_pointer_shape`` so we don't spam the OSC sequence
    # on every mouse-motion event.
    var _last_pointer_shape: String
    # Double-click counter. Tracks the most recent left/middle/right
    # mouse press's timestamp + cell so subsequent presses at the same
    # spot within ``DOUBLE_CLICK_MS`` increment ``Event.click_count``
    # to 2 (double), 3 (triple), then reset to 1.
    var _last_press_ms: Int
    var _last_press_x: Int
    var _last_press_y: Int
    var _last_press_button: UInt8
    var _consecutive_press_count: UInt8
    # Active theme's 256-entry RGB palette, pushed by the app loop from
    # ``Desktop.active_theme``. When ``_truecolor`` and this is populated,
    # ``present`` emits 24-bit SGR resolved through it so the theme renders
    # identically to the native app; otherwise it falls back to indexed
    # ``38;5;N`` and the user's terminal scheme decides the RGB.
    var _palette: List[UInt32]
    var _truecolor: Bool

    def __init__(out self) raises:
        self._original_termios = alloc_zero_buffer(TERMIOS_SIZE)
        self._started = False
        self._queue = List[Event]()
        self._queue_head = 0
        self._pending = List[UInt8]()
        self._read_buf = alloc_zero_buffer(1024)
        var size = get_window_size()
        self.width = size[0]
        self.height = size[1]
        self._front = Canvas(self.width, self.height)
        self.trace_fd = -1
        self._last_pointer_shape = String("")
        self._last_press_ms = 0
        self._last_press_x = 0
        self._last_press_y = 0
        self._last_press_button = UInt8(0)
        self._consecutive_press_count = UInt8(0)
        self._palette = List[UInt32]()
        self._truecolor = terminal_supports_truecolor()

    def set_palette(mut self, palette: List[UInt32]):
        """Push the active theme's 256-entry RGB palette. The app loop calls
        this at startup and whenever ``Desktop.theme_version`` changes.

        Forces a full repaint: ``present``'s diff runs in palette-*index*
        space, but what's on the glass was resolved to RGB at write time —
        after a swap, every cell whose indices didn't change would otherwise
        keep its old theme's colors indefinitely."""
        self._palette = palette.copy()
        # Shrink the front canvas so the next ``present`` takes its
        # size-mismatch path: clear screen + rewrite every cell.
        self._front.resize(1, 1)

    def _trace(self, var line: String):
        """Write ``line`` to ``trace_fd`` if open. No newline added —
        callers include their own. Same shape as
        ``LspProcess.trace`` so a single log file makes sense."""
        if self.trace_fd < 0:
            return
        var bytes = line.as_bytes()
        if len(bytes) == 0:
            return
        var f = RawFileDescriptor(c_int(self.trace_fd))
        f.write_bytes(bytes)


    def start(mut self) raises:
        if self._started:
            return
        # Save current termios so stop() can restore it, then enter raw mode.
        if tcgetattr(STDIN_FD, self._original_termios) != 0:
            raise Error("tcgetattr failed — stdin is not a TTY")
        var raw = alloc_zero_buffer(TERMIOS_SIZE)
        for offset in range(TERMIOS_SIZE):
            raw[offset] = self._original_termios[offset]
        cfmakeraw(raw)
        if tcsetattr(STDIN_FD, TCSANOW, raw) != 0:
            raise Error("tcsetattr failed")
        write_string(STDOUT_FD, SEQ_ALT_SCREEN_ON)
        write_string(STDOUT_FD, SEQ_CURSOR_HIDE)
        # Ask the terminal directly for its size *before* turning on mouse
        # reporting — the response (CSI <row>;<col> R) is easier to parse
        # when no other input can interleave.
        var measured = self._query_size_via_cursor()
        if measured[0] > 0 and measured[1] > 0:
            self.width = measured[0]
            self.height = measured[1]
            self._front.resize(self.width, self.height)
        write_string(STDOUT_FD, SEQ_MOUSE_ON)
        write_string(STDOUT_FD, SEQ_MODIFY_KEYS_ON)
        write_string(STDOUT_FD, SEQ_FOCUS_ON)
        write_string(STDOUT_FD, SEQ_CLEAR_SCREEN)
        write_string(STDOUT_FD, SEQ_CURSOR_HOME)
        self._started = True

    def _query_size_via_cursor(mut self) -> Tuple[Int, Int]:
        return query_size_via_cursor(STDIN_FD, STDOUT_FD)

    def bell(mut self):
        """Ring the terminal bell (BEL). Terminals turn it into whatever
        "something wants you" signal they have — a Dock bounce or badge,
        a tab marker — so it's how a ping reaches a user who has
        switched away from the terminal."""
        if self._started:
            write_string(STDOUT_FD, SEQ_BELL)

    def set_pointer_shape(mut self, shape: String) raises:
        """Ask the host to display ``shape`` as the mouse-pointer icon.

        Only emitted under ``TURBOKOD_HOST=1``, which only the removed
        Rust/alacritty wrapper set: a no-op in every current frontend.
        Generic terminals would
        otherwise interpret the OSC as a window-title set and briefly
        flash ``__mvc_cursor:...`` in their title bar, which is worse
        UX than just leaving the cursor alone. Supported shapes are
        ``Desktop.pointer_shape_at``'s: ``"default"``, ``"text"``,
        ``"pointer"``, ``"ns-resize"``, ``"ew-resize"``. Repeat calls with
        the same shape are no-ops."""
        if not self._started:
            return
        if shape == self._last_pointer_shape:
            return
        if getenv_value(String("TURBOKOD_HOST")) != String("1"):
            return
        self._last_pointer_shape = shape
        write_string(
            STDOUT_FD,
            POINTER_SHAPE_PREFIX + shape + POINTER_SHAPE_SUFFIX,
        )

    def stop(mut self) raises:
        if not self._started:
            return
        write_string(STDOUT_FD, SEQ_FOCUS_OFF)
        write_string(STDOUT_FD, SEQ_MODIFY_KEYS_OFF)
        write_string(STDOUT_FD, SEQ_MOUSE_OFF)
        write_string(STDOUT_FD, SEQ_RESET)
        write_string(STDOUT_FD, SEQ_CURSOR_SHOW)
        write_string(STDOUT_FD, SEQ_ALT_SCREEN_OFF)
        # Drain any in-flight bytes the terminal emitted while it was still
        # processing SEQ_MOUSE_OFF — without this, fast scroll-wheel events
        # mid-shutdown get echoed verbatim once tcsetattr re-enables ECHO.
        # Cap iterations so a user holding the mouse wheel can't stall exit.
        var scratch = alloc_zero_buffer(256)
        var iterations = 0
        while iterations < 50 and poll_readable(STDIN_FD, Int32(10)):
            var n = read_into(STDIN_FD, scratch, 256)
            if n <= 0:
                break
            iterations += 1
        _ = tcflush(STDIN_FD, tciflush_value())
        _ = tcsetattr(STDIN_FD, TCSANOW, self._original_termios)
        self._started = False

    def refresh_size(mut self) raises -> Bool:
        """Re-query terminal dimensions; return True if they changed.

        Two paths land us here:

        1. The native wrapper pushes ``CSI 8 ; rows ; cols t`` after each
           window resize — that goes through ``poll_event``'s parser, not
           this method, but it's instant.
        2. On real terminals (Terminal.app, iTerm2) there's no push, so
           we fall back to polling the cursor position. ``ioctl(TIOCGWINSZ)``
           doesn't work via Mojo's ``external_call`` on macOS arm64
           (variadic ABI mismatch — the third arg lands in a register but
           ``ioctl`` reads varargs from the stack), hence the cursor-query
           dance instead of a cheap syscall.

        We poll every call (no throttle) but skip whenever there are
        already events queued or bytes ready on stdin — a previous ~1 Hz
        throttle was protecting against a race that the input-pending
        guard already covers, so removing the counter just makes drag
        resize feel instant in real terminals.
        """
        if self._queue_head < len(self._queue):
            return False
        if poll_readable(STDIN_FD, Int32(0)):
            return False
        var size = query_size_via_cursor(STDIN_FD, STDOUT_FD)
        if size[0] <= 0 or size[1] <= 0:
            return False
        if size[0] == self.width and size[1] == self.height:
            return False
        self.width = size[0]
        self.height = size[1]
        return True

    def present(mut self, back: Canvas) raises:
        """Diff the back canvas against our front, write only what changed.

        Output is accumulated into a ``List[UInt8]`` and flushed in a single
        ``write()`` syscall. Building one big ``String`` via ``+=`` would be
        catastrophic on a full-screen canvas (12000+ cells of incremental
        concatenation), and on real terminals dragged to ~200×60 it crashed
        the allocator within seconds.
        """
        if back.width != self._front.width or back.height != self._front.height:
            self._front.resize(back.width, back.height)
            write_string(STDOUT_FD, SEQ_CLEAR_SCREEN)
        var buffer = List[UInt8]()
        var last_attr = default_attr()
        var last_attr_valid = False
        var cursor_known_x = -1
        var cursor_known_y = -1
        for y in range(back.height):
            for x in range(back.width):
                var back_cell = back.get(x, y)
                var front_cell = self._front.get(x, y)
                if back_cell == front_cell:
                    continue
                if back_cell.width == 0:
                    # Right half of a wide (emoji) glyph painted in the
                    # previous column — the terminal already advanced its
                    # cursor across it when we wrote the glyph, so emit
                    # nothing and just sync the front buffer.
                    self._front.set(x, y, back_cell)
                    continue
                if cursor_known_x != x or cursor_known_y != y:
                    append_string_bytes(buffer, move_cursor(x, y))
                if (not last_attr_valid) or last_attr != back_cell.attr:
                    append_string_bytes(buffer, CSI)
                    if len(self._palette) == 256:
                        if self._truecolor:
                            append_string_bytes(
                                buffer, attr_to_sgr_rgb(back_cell.attr, self._palette)
                            )
                        else:
                            # 256-color terminal (e.g. Apple Terminal.app):
                            # resolve theme indices through the palette and fold
                            # to nearest-256 — emitting the raw index would paint
                            # the theme's reserved slots (EDITOR_BG = 16) as the
                            # cube's black instead of the theme color.
                            append_string_bytes(
                                buffer, attr_to_sgr_indexed(back_cell.attr, self._palette)
                            )
                    else:
                        append_string_bytes(buffer, attr_to_sgr(back_cell.attr))
                    buffer.append(0x6D)  # 'm'
                    last_attr = back_cell.attr
                    last_attr_valid = True
                append_string_bytes(buffer, back_cell.glyph)
                # A wide glyph advances the terminal cursor by two columns;
                # ``width`` is 1 for normal cells, 2 for emoji.
                cursor_known_x = x + back_cell.width
                cursor_known_y = y
                self._front.set(x, y, back_cell)
        write_buffer(STDOUT_FD, buffer)

    def poll_event(mut self, timeout_ms: Int = 50) raises -> Optional[Event]:
        """Return the next buffered event, or block up to ``timeout_ms`` reading more.

        Each ``read()`` burst (e.g. several SGR mouse reports during a drag) is
        parsed into individual events and queued; subsequent calls drain the
        queue without blocking.

        Partial escape sequences split across reads are saved in ``_pending``
        and prepended to the next read, so a wheel-event burst chopped at a
        read boundary doesn't get misread as a KEY_ESC keypress. If pending
        bytes survive a follow-up read with no progress (the user actually
        pressed Escape), the leading ESC is flushed as KEY_ESC.
        """
        # The trace lines below are built only while tracing: this runs on
        # every input read, and a drag or wheel burst used to build a byte
        # dump and two strings per event for a closed fd.
        var tracing = self.trace_fd >= 0
        self._trace(String("    poll_event:enter\n"))
        if self._queue_head < len(self._queue):
            self._trace(String("    poll_event:queue-hit\n"))
            return self._pop_queue()
        self._trace(String("    poll_event:before-poll_readable\n"))
        var has_input = poll_readable(STDIN_FD, Int32(timeout_ms))
        if tracing:
            self._trace(
                String("    poll_event:after-poll_readable has=")
                + (String("True") if has_input else String("False"))
                + String("\n"),
            )
        if not has_input:
            if len(self._pending) > 0:
                self._flush_pending_as_esc()
                if self._queue_head < len(self._queue):
                    return self._pop_queue()
            return None
        self._trace(String("    poll_event:before-read_into\n"))
        var n = read_into(STDIN_FD, self._read_buf, 1024)
        if tracing:
            self._trace(
                String("    poll_event:after-read_into n=") + String(n)
                + String("\n"),
            )
        if n <= 0:
            if len(self._pending) > 0:
                self._flush_pending_as_esc()
                if self._queue_head < len(self._queue):
                    return self._pop_queue()
            return None
        # Snapshot the freshly-read bytes before any further work, as
        # space-separated decimal byte values (ESC=27, '[' = 91, etc.).
        if tracing:
            var dump = String("    poll_event:read_bytes ")
            for offset in range(n):
                dump += String(Int(self._read_buf[offset]))
                dump += String(" ")
            dump += String("\n")
            self._trace(dump)
        var combined = List[UInt8]()
        for ref pending_item in self._pending:
            combined.append(pending_item)
        for offset in range(n):
            combined.append(self._read_buf[offset])
        self._pending = List[UInt8]()
        var total = len(combined)
        if tracing:
            self._trace(
                String("    poll_event:combined ") + String(total)
                + String("B\n"),
            )
        var bytes = StringSpan(unsafe_from_utf8=Span(unsafe_ptr=combined.unsafe_ptr(), length=total)).as_bytes()
        var pos = 0
        var iters = 0
        while pos < total:
            iters += 1
            if tracing:
                self._trace(
                    String("    poll_event:parse iter=") + String(iters)
                    + String(" pos=") + String(pos) + String("\n"),
                )
            var slice = String(StringSpan(unsafe_from_utf8=bytes[pos:]))
            var parsed = parse_input(slice)
            var consumed = parsed[1]
            if tracing:
                self._trace(
                    String("    poll_event:parsed consumed=")
                    + String(consumed)
                    + String(" kind=") + String(Int(parsed[0].kind))
                    + String("\n"),
                )
            if consumed <= 0:
                for offset in range(pos, total):
                    self._pending.append(combined[offset])
                break
            if parsed[0].kind != EVENT_NONE:
                var ev = parsed[0]
                if ev.kind == EVENT_RESIZE:
                    # The resize sequence the wrapper pushes carries the new
                    # ``(cols, rows)`` in ``pos``; fold it into our cached
                    # dimensions so callers reading ``self.width/height``
                    # immediately after see the new size, and the front
                    # canvas is re-sized in ``present()`` next paint.
                    self.width = ev.pos.x
                    self.height = ev.pos.y
                elif ev.kind == EVENT_MOUSE:
                    ev.click_count = self._update_click_count(ev)
                self._queue.append(ev)
            pos += consumed
        # Drop a never-completing partial sequence so a lone ESC keypress
        # can't grow ``_pending`` without bound. The cap must clear the
        # longest legitimate inbound escape — the wrapper's
        # ``OSC 2;__mvc_open:<path> BEL`` carries a full filesystem path
        # (up to PATH_MAX), so 64 bytes truncated those across a read
        # boundary and lost the open-file event. A few KB is safely past
        # any real path while still bounding a stray ESC.
        if len(self._pending) > 8192:
            self._pending = List[UInt8]()
        if self._queue_head >= len(self._queue):
            self._trace(String("    poll_event:exit None\n"))
            return None
        self._trace(String("    poll_event:exit pop_queue\n"))
        return self._pop_queue()

    def _pop_queue(mut self) -> Event:
        var ev = self._queue[self._queue_head]
        self._queue_head += 1
        if self._queue_head >= len(self._queue):
            # Drained — reset rather than letting the list grow forever.
            self._queue = List[Event]()
            self._queue_head = 0
        return ev

    def _update_click_count(mut self, event: Event) -> UInt8:
        """Compute the consecutive-press count for a mouse event.

        Only initial presses (``pressed=True``, ``motion=False``) of
        a real button (left / middle / right) advance the counter.
        Wheel events, motion, and releases get ``0``. A press at the
        same screen cell with the same button within
        ``DOUBLE_CLICK_MS`` of the prior press increments the counter
        (1 → 2 → 3 → reset to 1); any other press resets to 1.
        """
        if not event.pressed or event.motion:
            return UInt8(0)
        var button = event.button
        if button != MOUSE_BUTTON_LEFT \
                and button != MOUSE_BUTTON_MIDDLE \
                and button != MOUSE_BUTTON_RIGHT:
            return UInt8(0)
        var now = monotonic_ms()
        var same = (
            now - self._last_press_ms <= DOUBLE_CLICK_MS
            and event.pos.x == self._last_press_x
            and event.pos.y == self._last_press_y
            and button == self._last_press_button
        )
        var count: UInt8
        if same:
            count = self._consecutive_press_count + UInt8(1)
            if count > UInt8(3):
                count = UInt8(1)
        else:
            count = UInt8(1)
        self._consecutive_press_count = count
        self._last_press_ms = now
        self._last_press_x = event.pos.x
        self._last_press_y = event.pos.y
        self._last_press_button = button
        return count

    def _flush_pending_as_esc(mut self):
        """Emit a KEY_ESC for the pending leading byte (must be ESC) and clear.

        Pending only ever holds the start of a partial escape sequence, which
        always begins with 0x1B. After the follow-up read times out, that ESC
        is the user's real Escape keypress; any trailing bytes are discarded
        (in practice there are none — real ESC keypresses are a single byte).
        """
        if len(self._pending) > 0 and self._pending[0] == 0x1B:
            self._queue.append(Event.key_event(KEY_ESC))
        self._pending = List[UInt8]()


# --- Input parser -----------------------------------------------------------


def parse_input(data: String) -> Tuple[Event, Int]:
    """Parse one Event from the start of ``data``.

    Returns ``(event, bytes_consumed)``. When multiple events are buffered in a
    single read (common during drag, where SGR mouse reports arrive in bursts),
    the caller advances ``data`` by ``bytes_consumed`` and parses again.

    Partial-sequence convention: returning ``(EVENT_NONE, 0)`` signals the
    caller that the buffer ends mid-sequence and the trailing bytes should
    be saved and prepended to the next read. This is what keeps a scroll-
    wheel burst that gets split at a read boundary from being misread as a
    KEY_ESC keypress (and quitting any quit-on-Esc app). Real ESC keypress
    detection is a Terminal.poll_event responsibility — it disambiguates
    via a short follow-up timeout.
    """
    if data.byte_length() == 0:
        return (Event(), 0)
    var bytes = data.as_bytes()
    var b0 = bytes[0]

    # Bare ESC, or ESC + something — could be Alt-modified key or a CSI/SS3.
    if b0 == 0x1B:
        if data.byte_length() == 1:
            # Could be a real ESC keypress, or the first byte of an escape
            # sequence whose tail hasn't arrived yet. Defer to caller.
            return (Event(), 0)
        var b1 = bytes[1]
        if b1 == 0x5B:  # '['
            return _parse_csi(data)
        if b1 == 0x5D:  # ']' — OSC
            return _parse_osc(data)
        if b1 == 0x4F:  # 'O' — SS3, used by some terminals for F1..F4
            if data.byte_length() < 3:
                # Partial SS3: tail not yet read.
                return (Event(), 0)
            var b2 = bytes[2]
            if b2 == 0x50: return (Event.key_event(KEY_F1), 3)
            if b2 == 0x51: return (Event.key_event(KEY_F2), 3)
            if b2 == 0x52: return (Event.key_event(KEY_F3), 3)
            if b2 == 0x53: return (Event.key_event(KEY_F4), 3)
            # Unknown SS3 final byte — drop the prefix without emitting ESC.
            return (Event(), 3)
        # ESC + printable → Alt-modified literal key. Macros that the
        # readline conventions (``ESC f`` forward-word, ``ESC b``
        # backward-word) used to consume here are now passed through as
        # plain ``Alt+f`` / ``Alt+b`` events so the menu-bar mnemonic
        # routing in Desktop can see them. Word-jump still works via
        # ``Ctrl+arrow`` and (on terminals that report modifiers for
        # arrows) ``Alt+arrow``.
        #
        # The bare-key shortcuts that have their own ``KEY_*`` constants
        # also need the same translation when delivered with Alt — e.g.
        # ``Alt+Enter`` arrives as ``ESC CR`` and must surface as
        # ``KEY_ENTER + MOD_ALT`` so handlers checking ``k == KEY_ENTER``
        # see it. Without this, the editor's spell-action popup (and any
        # other Alt+Enter binding) would never fire.
        var named = _named_key_for_cp(Int(b1))
        if named != UInt32(0):
            return (Event.key_event(named, MOD_ALT), 2)
        return (Event.key_event(UInt32(Int(b1)), MOD_ALT), 2)

    if b0 == 0x0D or b0 == 0x0A:
        return (Event.key_event(KEY_ENTER), 1)
    if b0 == 0x09:
        return (Event.key_event(KEY_TAB), 1)
    if b0 == 0x7F or b0 == 0x08:
        return (Event.key_event(KEY_BACKSPACE), 1)

    # Bare C0 control bytes (0x01..0x1A excluding the named keys above)
    # are how almost every terminal delivers ``Ctrl+letter``. Promote
    # to the canonical ``(lowercase letter, MOD_CTRL)`` form so hotkey
    # tables and downstream handlers see one shape regardless of
    # whether the terminal also supports modifyOtherKeys=2 (which
    # already delivers letter+MOD_CTRL directly).
    if Int(b0) >= 0x01 and Int(b0) <= 0x1A:
        return (Event.key_event(UInt32(Int(b0) + 0x60), MOD_CTRL), 1)

    # Printable ASCII or start of a UTF-8 sequence — return the codepoint.
    var cp_len = _utf8_seq_len(b0)
    if cp_len > len(bytes):
        cp_len = len(bytes)
    return (Event.key_event(_decode_first_codepoint(data)), cp_len)


def _csi_mods_from(mod_number: Int) -> UInt8:
    """Decode the xterm modifier-parameter (1 + shift|alt<<1|ctrl<<2|meta<<3).

    Bit 8 (meta) is the macOS Cmd key. xterm's standard mod values stop at
    ctrl (bit 4 → up to 8), so the host wrapper for the native window has
    to opt in to emitting the meta bit; terminals that don't won't reach
    this branch and behave exactly as before.
    """
    var raw = mod_number - 1
    if raw < 0:
        raw = 0
    var mods: UInt8 = MOD_NONE
    if (raw & 1) != 0: mods = mods | MOD_SHIFT
    if (raw & 2) != 0: mods = mods | MOD_ALT
    if (raw & 4) != 0: mods = mods | MOD_CTRL
    if (raw & 8) != 0: mods = mods | MOD_META
    return mods


def _tilde_key(number: Int) -> UInt32:
    """The key a ``CSI <number> ~`` sequence names, or 0 for none we know."""
    if number == 1:  return KEY_HOME
    if number == 2:  return KEY_INSERT
    if number == 3:  return KEY_DELETE
    if number == 4:  return KEY_END
    if number == 5:  return KEY_PAGEUP
    if number == 6:  return KEY_PAGEDOWN
    if number == 11: return KEY_F1
    if number == 12: return KEY_F2
    if number == 13: return KEY_F3
    if number == 14: return KEY_F4
    if number == 15: return KEY_F5
    if number == 17: return KEY_F6
    if number == 18: return KEY_F7
    if number == 19: return KEY_F8
    if number == 20: return KEY_F9
    if number == 21: return KEY_F10
    if number == 23: return KEY_F11
    if number == 24: return KEY_F12
    return UInt32(0)


def _named_key_for_cp(cp: Int) -> UInt32:
    """If ``cp`` is one of the C0 control bytes that has its own
    ``KEY_*`` constant — CR/LF for Enter, TAB for Tab, BS/DEL for
    Backspace — return that constant. Returns ``0`` for everything
    else.

    Used by every terminal path that emits ``(codepoint, mods)`` pairs
    (ESC+printable, kitty ``CSI <cp>;<mod>u``, xterm modifyOtherKeys=2
    ``CSI 27;<mod>;<cp>~``) so that a modified Enter / Tab / Backspace
    surfaces with the right ``KEY_*`` constant. Without this,
    handlers checking ``k == KEY_ENTER`` miss ``Alt+Enter`` etc.
    """
    if cp == 0x0D or cp == 0x0A:
        return KEY_ENTER
    if cp == 0x09:
        return KEY_TAB
    if cp == 0x7F or cp == 0x08:
        return KEY_BACKSPACE
    return UInt32(0)


def _normalize_ctrl_letter(cp: Int, mods: UInt8) -> Tuple[UInt32, UInt8]:
    """Canonicalize ``Ctrl+letter`` to ``(lowercase letter, MOD_CTRL)``.

    Terminals deliver ``Ctrl+letter`` in two shapes:
      * **Bare control byte** (``Ctrl+S`` → ``0x13``, no modifier) —
        the historical default. Promoted to the canonical form by the
        bare-byte path in ``parse_input`` before this function runs.
      * **modifyOtherKeys=2 / Kitty** form (``(ord('s'), MOD_CTRL)``).
        Already canonical — passed through, with case lowercased so a
        terminal that uppercased the letter (rare) still matches a
        binding registered with ``ord("s")``.

    Cmd / Alt / Shift events are passed through unchanged.
    """
    if mods != MOD_CTRL:
        return (UInt32(cp), mods)
    var c = cp
    if 0x41 <= c and c <= 0x5A:
        c = c + 0x20  # uppercase A-Z → lowercase a-z
    return (UInt32(c), MOD_CTRL)


def _parse_csi(data: String) -> Tuple[Event, Int]:
    """Parse a complete CSI sequence and return whatever event it represents.

    The parser scans to the CSI **final byte** (any byte in ``0x40..0x7E``)
    before deciding what the sequence means, then consumes the entire span
    from ``ESC`` to the final byte. This is what keeps unrecognized
    sequences from leaking trailing bytes into the focused editor — even
    sequences we don't care about are fully eaten.

    Recognized forms:

    * ``CSI A/B/C/D/H/F``                   — bare arrow / Home / End
    * ``CSI <number>~``                        — F-keys, PageUp/Down, Insert/Delete
    * ``CSI <number> ; <mod> <letter>``        — arrows / nav with modifiers
    * ``CSI 27 ; <mod> ; <cp> ~``           — xterm modifyOtherKeys=2
    * ``CSI <cp> ; <mod> u``                — kitty kbd protocol

    For the last two, ``Ctrl+letter (no shift)`` is normalized to
    ``(lowercase letter, MOD_CTRL)`` (``_normalize_ctrl_letter``), the form
    ``parse_input`` also promotes a bare control byte to, so consumers
    (hotkey table, editor clipboard handlers) see one shape.
    """
    var bytes = data.as_bytes()
    if len(bytes) < 3:
        # Just ``ESC [`` so far — tail not yet read. Defer to caller.
        return (Event(), 0)

    # SGR mouse: CSI < B ; X ; Y M|m — keep the dedicated parser; its tight
    # buffering rules are exactly what high-rate scroll bursts need.
    if bytes[2] == 0x3C:  # '<'
        return _parse_sgr_mouse(data)

    # Find the final byte. ECMA-48 says it's a single byte in 0x40..0x7E
    # following any number of parameter (0x30..0x3F) and intermediate
    # (0x20..0x2F) bytes.
    var end = 2
    while end < len(bytes):
        var b = bytes[end]
        if b >= 0x40 and b <= 0x7E:
            break
        end += 1
    if end >= len(bytes):
        # Final byte hasn't arrived yet — partial read. Defer.
        return (Event(), 0)

    var final = bytes[end]
    var consumed = end + 1

    # No-parameter finals: bare cursor / nav keys.
    if end == 2:
        if final == 0x41: return (Event.key_event(KEY_UP), consumed)
        if final == 0x42: return (Event.key_event(KEY_DOWN), consumed)
        if final == 0x43: return (Event.key_event(KEY_RIGHT), consumed)
        if final == 0x44: return (Event.key_event(KEY_LEFT), consumed)
        if final == 0x48: return (Event.key_event(KEY_HOME), consumed)
        if final == 0x46: return (Event.key_event(KEY_END), consumed)
        # CSI Z = backtab (Shift+Tab). Surface as KEY_TAB + MOD_SHIFT
        # so consumers can treat it as the inverse of plain Tab.
        if final == 0x5A: return (Event.key_event(KEY_TAB, MOD_SHIFT), consumed)
        # CSI I / CSI O — xterm focus reporting (DECSET 1004). 'I' is
        # focus-in, 'O' is focus-out. Both are bare CSI finals with no
        # parameters, hence this branch.
        if final == 0x49: return (Event.focus_event(True), consumed)
        if final == 0x4F: return (Event.focus_event(False), consumed)
        return (Event(), consumed)

    # Parse parameters as ``;``-separated decimal numbers. Anything else in
    # the parameter span (intermediates, private markers we don't speak)
    # means we drop the sequence — but we drop it whole, never piecemeal.
    var params = List[Int]()
    var offset = 2
    var current = 0
    var has_digit = False
    while offset < end:
        var b = bytes[offset]
        if b >= 0x30 and b <= 0x39:
            current = current * 10 + Int(b) - 0x30
            has_digit = True
        elif b == 0x3B:  # ';'
            params.append(current)
            current = 0
            has_digit = False
        else:
            return (Event(), consumed)
        offset += 1
    if has_digit:
        params.append(current)

    if final == 0x7E:
        if len(params) == 1 or len(params) == 2:
            # ``CSI <n> ~``, or ``CSI <n> ; <mod> ~`` for the modified key
            # (Ctrl+F2 is ``CSI 12 ; 5 ~``).
            var mods = _csi_mods_from(params[1]) if len(params) == 2 \
                else MOD_NONE
            var key = _tilde_key(params[0])
            if key == UInt32(0):
                return (Event(), consumed)
            return (Event.key_event(key, mods), consumed)
        if len(params) == 3 and params[0] == 27:
            # modifyOtherKeys=2: CSI 27 ; <mod> ; <codepoint> ~
            var mods = _csi_mods_from(params[1])
            # Special-key codepoints (CR/LF/TAB/BS) need to surface
            # with their ``KEY_*`` constants so modified-Enter etc.
            # match downstream ``k == KEY_ENTER`` checks.
            var named = _named_key_for_cp(params[2])
            if named != UInt32(0):
                return (Event.key_event(named, mods), consumed)
            var normalized = _normalize_ctrl_letter(params[2], mods)
            return (Event.key_event(normalized[0], normalized[1]), consumed)
        return (Event(), consumed)

    if len(params) == 2:
        var num1 = params[0]
        var mods = _csi_mods_from(params[1])
        if final == 0x41: return (Event.key_event(KEY_UP, mods), consumed)
        if final == 0x42: return (Event.key_event(KEY_DOWN, mods), consumed)
        if final == 0x43: return (Event.key_event(KEY_RIGHT, mods), consumed)
        if final == 0x44: return (Event.key_event(KEY_LEFT, mods), consumed)
        if final == 0x48: return (Event.key_event(KEY_HOME, mods), consumed)
        if final == 0x46: return (Event.key_event(KEY_END, mods), consumed)
        # CSI 1 ; <mod> Z — Shift+Tab on terminals that report modifiers.
        if final == 0x5A: return (Event.key_event(KEY_TAB, mods), consumed)
        # CSI 1 ; <mod> P..S — modified F1..F4 (the SS3 forms carry no
        # modifier, so xterm switches to these).
        if final == 0x50: return (Event.key_event(KEY_F1, mods), consumed)
        if final == 0x51: return (Event.key_event(KEY_F2, mods), consumed)
        if final == 0x52: return (Event.key_event(KEY_F3, mods), consumed)
        if final == 0x53: return (Event.key_event(KEY_F4, mods), consumed)
        if final == 0x75:  # 'u' — kitty kbd protocol
            var named = _named_key_for_cp(num1)
            if named != UInt32(0):
                return (Event.key_event(named, mods), consumed)
            var normalized = _normalize_ctrl_letter(num1, mods)
            return (Event.key_event(normalized[0], normalized[1]), consumed)
        if final == 0x7A:
            # ``CSI <mod-id> ; <state> z`` — turbokod-private bare-modifier
            # transition. Emitted by the native wrapper on every press /
            # release of a lone modifier key. Real terminals never emit
            # this so the parser silently degrades when running under
            # one. ``params[1]`` is interpreted as the raw state byte
            # (1 = press, 0 = release) — not mod-aware like the other
            # two-param finals, so we use the unparsed ``params[1]``
            # rather than the ``mods`` derived at the top of the block.
            return (
                Event.mod_key_event(UInt32(num1), params[1] != 0),
                consumed,
            )
        return (Event(), consumed)

    if len(params) == 1 and final == 0x75:
        # Kitty kbd protocol with no explicit modifier (single param).
        var named = _named_key_for_cp(params[0])
        if named != UInt32(0):
            return (Event.key_event(named, MOD_NONE), consumed)
        var normalized = _normalize_ctrl_letter(params[0], MOD_NONE)
        return (Event.key_event(normalized[0], normalized[1]), consumed)

    if len(params) == 3 and final == 0x74 and params[0] == 8:
        # ``CSI 8 ; <rows> ; <cols> t`` — xterm window-size report. The
        # standard says the *terminal emulator* sends this in response to
        # ``CSI 18 t``; the native wrapper pushes it unsolicited on every
        # window resize so we get a synchronous size-change notification
        # instead of waiting for the cursor-query polling loop. Either
        # source is fine to consume.
        return (Event.resize_event(params[2], params[1]), consumed)

    return (Event(), consumed)


def _parse_sgr_mouse(data: String) -> Tuple[Event, Int]:
    """Parse `CSI < B ; X ; Y (M|m)`. Press/drag = M, release = m.

    If the buffer ends mid-sequence (read split a mouse report in two) we
    return ``(EVENT_NONE, 0)`` so the caller saves the trailing bytes as
    pending and prepends them to the next read. Returning KEY_ESC instead
    would make every quit-on-Esc app randomly exit during fast scrolling.
    """
    var bytes = data.as_bytes()
    var offset = 3  # past `ESC [ <`
    var nums = List[Int]()
    var current = 0
    var has_digit = False
    while offset < len(bytes):
        var b = bytes[offset]
        if b >= 0x30 and b <= 0x39:
            current = current * 10 + Int(b) - 0x30
            has_digit = True
            offset += 1
        elif b == 0x3B:  # ';'
            nums.append(current)
            current = 0
            has_digit = False
            offset += 1
        elif b == 0x4D or b == 0x6D:  # 'M' (press/drag) or 'm' (release)
            if has_digit:
                nums.append(current)
            if len(nums) < 3:
                # Malformed (terminator before three numbers) — drop silently.
                return (Event(), offset + 1)
            var raw = nums[0]
            var x = nums[1] - 1
            var y = nums[2] - 1
            var pressed = (b == 0x4D)
            var motion = (raw & 32) != 0
            var mods: UInt8 = MOD_NONE
            if (raw & 4) != 0:   mods = mods | MOD_SHIFT
            if (raw & 8) != 0:   mods = mods | MOD_ALT
            if (raw & 16) != 0:  mods = mods | MOD_CTRL
            # Bit 128 is a turbokod-wrapper extension carrying the macOS
            # Cmd (super) state. xterm SGR mouse has no meta bit; the
            # wrapper sets this so we can route Cmd+click separately
            # from Alt+click. Real terminals never set bit 128.
            if (raw & 128) != 0: mods = mods | MOD_META
            var button: UInt8
            if (raw & 64) != 0:
                if (raw & 1) != 0:
                    button = MOUSE_WHEEL_DOWN
                else:
                    button = MOUSE_WHEEL_UP
            else:
                var button_bits = raw & 3
                if button_bits == 0:   button = MOUSE_BUTTON_LEFT
                elif button_bits == 1: button = MOUSE_BUTTON_MIDDLE
                elif button_bits == 2: button = MOUSE_BUTTON_RIGHT
                else:         button = MOUSE_BUTTON_NONE  # 1003 hover
            return (
                Event.mouse_event(Point(x, y), button, pressed, motion, mods),
                offset + 1,
            )
        else:
            # Unrecognized byte mid-sequence — drop silently.
            return (Event(), offset + 1)
    # Ran off the end — partial sequence (split read). Defer to caller.
    return (Event(), 0)


def _parse_osc(data: String) -> Tuple[Event, Int]:
    """Parse a complete OSC sequence: ``ESC ] Ps ; Pt ST``.

    The terminator ST is either ``BEL`` (0x07) or ``ESC \\`` (0x1b 0x5c).
    Most OSC sequences (window title, palette query, …) are sent terminal
    → host; we don't normally see them inbound. The native turbokod
    wrapper, however, uses a private ``OSC 2 ; __mvc_open:<path> BEL``
    channel to forward command-line args from a second invocation, so the
    inbound parser has to recognize it and emit an ``EVENT_OPEN_PATH``.
    Any other OSC is consumed silently — without this branch the bytes
    would leak as an ``Alt+]`` keypress through the generic ESC handler.

    Partial-sequence convention matches ``_parse_csi``: returning
    ``(EVENT_NONE, 0)`` defers to the caller for buffer reassembly.
    """
    var bytes = data.as_bytes()
    var n = len(bytes)
    if n < 2:
        return (Event(), 0)
    # Scan from index 2 for BEL or ESC \\ (the two ECMA-48 string
    # terminators OSC accepts).
    var offset = 2
    var term_len = 0
    while offset < n:
        var b = bytes[offset]
        if b == 0x07:                        # BEL
            term_len = 1
            break
        if b == 0x1B and offset + 1 < n and bytes[offset + 1] == 0x5C:  # ESC \\
            term_len = 2
            break
        offset += 1
    if term_len == 0:
        # Either we hit a bare ESC at the end (could be the start of ST,
        # tail not yet read) or no terminator yet — defer.
        return (Event(), 0)
    var consumed = offset + term_len
    var body_start = 2
    var body_end = offset
    # Recognize ``Ps;__mvc_open:<path>``. ``Ps`` is decimal digits ended
    # by ``;``; we don't actually care which OSC code the host picked
    # (we tolerate 2 / 0 / 9 / private codes equally), only that the
    # text after the first ``;`` starts with the magic prefix.
    var sep = body_start
    while sep < body_end and bytes[sep] != 0x3B:  # ';'
        sep += 1
    if sep >= body_end:
        return (Event(), consumed)
    var text_start = sep + 1
    # Quick prefix match against ``__mvc_open:`` without allocating a
    # String for the whole body.
    var prefix = String("__mvc_open:").as_bytes()
    if body_end - text_start < len(prefix):
        return (Event(), consumed)
    var byte_offset = 0
    while byte_offset < len(prefix):
        if bytes[text_start + byte_offset] != prefix[byte_offset]:
            return (Event(), consumed)
        byte_offset += 1
    var path_start = text_start + len(prefix)
    # The native wrapper carries an optional ``\x1f<line>`` suffix to
    # request a jump-to-line on open (translation target for the
    # ``turbokod://open?...&line=N`` URL scheme). Split on the first
    # 0x1F (Unit Separator, never present in a real path); a missing
    # suffix means "open at the file's first line".
    var us = path_start
    while us < body_end and bytes[us] != 0x1F:
        us += 1
    var path = String(StringSpan(unsafe_from_utf8=bytes[path_start:us]))
    var line: Int = 0
    if us < body_end:
        var p = us + 1
        var n = 0
        var saw = False
        while p < body_end:
            var c = Int(bytes[p])
            if c < 0x30 or c > 0x39:
                break
            n = n * 10 + (c - 0x30)
            saw = True
            p += 1
        if saw:
            line = n
    return (Event.open_path_event(path^, line), consumed)


def _utf8_seq_len(b: UInt8) -> Int:
    var byte = Int(b)
    if byte < 0x80:        return 1
    if (byte & 0xF8) == 0xF0: return 4
    if (byte & 0xF0) == 0xE0: return 3
    if (byte & 0xE0) == 0xC0: return 2
    return 1


def _decode_first_codepoint(data: String) -> UInt32:
    """Decode one UTF-8 codepoint from the start of ``data``."""
    var bytes = data.as_bytes()
    if len(bytes) == 0:
        return UInt32(0)
    var b0 = Int(bytes[0])
    if b0 < 0x80:
        return UInt32(b0)
    if (b0 & 0xE0) == 0xC0 and len(bytes) >= 2:
        return UInt32(((b0 & 0x1F) << 6) | (Int(bytes[1]) & 0x3F))
    if (b0 & 0xF0) == 0xE0 and len(bytes) >= 3:
        return UInt32(((b0 & 0x0F) << 12) | ((Int(bytes[1]) & 0x3F) << 6) | (Int(bytes[2]) & 0x3F))
    if (b0 & 0xF8) == 0xF0 and len(bytes) >= 4:
        return UInt32(((b0 & 0x07) << 18) | ((Int(bytes[1]) & 0x3F) << 12)
                      | ((Int(bytes[2]) & 0x3F) << 6) | (Int(bytes[3]) & 0x3F))
    return UInt32(b0)
