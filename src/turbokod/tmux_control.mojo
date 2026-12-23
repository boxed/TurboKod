"""tmux control mode: the protocol between a terminal pane and its session.

A tmux pane's client runs in control mode (``tmux -CC``, see
``tmux_attach_argv``). The client doesn't draw the pane: tmux sends the
bytes the program writes (``%output``) and the pane feeds them to its own
emulator, which then lays them out, reflows them on a resize and keeps the
scrollback the way it does for a plain shell. That is what makes a tmux
pane resize like any other terminal: a drawing client would show its old
screen cut off at the new width until tmux had redrawn it.

The stream (one line each, ``\\r\\n``-ended, after a ``ESC P 1000 p``
opener):

* ``%begin <time> <n> <flags>`` … ``%end`` / ``%error`` with the same
  arguments: a command's reply. ``flags`` is 1 for the commands this client
  sent and 0 for the command list on its command line, which is how
  ``TmuxControl`` finds its own replies among them.
* ``%output %<pane> <bytes>``: what the program wrote, with bytes below a
  space and ``\\`` as three-digit octal escapes.
* ``%exit``: the client is leaving (the session ended).
* anything else (layout, sessions, paste buffers): not ours to act on.

Attaching, the emulator learns what is already on the screen from tmux
itself, and in order: the first commands the client sends set its size,
ask for the cursor and the modes, and capture the screen and its history.
Output that arrives before those replies is already in the capture, so it
is dropped, and everything after it is new.

Input goes in as a paste buffer (``set-buffer`` + ``paste-buffer -r``),
which tmux writes to the program as it is. ``send-keys`` would not do:
it reads its arguments as keys and encodes them again for the program's
keyboard mode, which turns the ``ESC`` of an arrow key into a key of its
own once the program asked for the kitty protocol.
"""

from std.collections.list import List


comptime _OPENER = "\x1bP1000p"
comptime _PASSTHROUGH = "\x1bPtmux;"
comptime _INPUT_CHUNK = 1024
"""Raw input bytes per command: the command line is four times longer."""

comptime _SYNC_REPLIES = 4
"""Replies to the commands sent on attach: size, info, two captures."""

comptime _INFO_MARK = "__tk_pane__"
comptime _INFO_FORMAT = (
    "#{pane_id},#{cursor_x},#{cursor_y},#{alternate_on},#{pane_height},"
    "#{mouse_any_flag},#{mouse_button_flag},#{mouse_standard_flag},"
    "#{mouse_sgr_flag},#{mouse_utf8_flag},#{keypad_cursor_flag},"
    "#{keypad_flag},#{cursor_flag},#{insert_flag},#{wrap_flag},"
    "#{origin_flag}"
)


struct TmuxControl(Copyable, Movable):
    """A control-mode client's side of the protocol: what to feed the
    emulator, and the commands to write to the client."""
    var on: Bool
    var target: String
    """``-t`` for the pane: the session's (``=<name>:``)."""
    var buffer: String
    """The paste buffer input goes through, the session's own."""
    var cols: Int
    var rows: Int
    var started: Bool
    """The client is reading commands (the opener has arrived)."""
    var live: Bool
    """The screen is restored; ``%output`` goes to the emulator."""
    var exited: Bool
    var _line: List[UInt8]
    var _in_block: Bool
    var _block_ours: Bool
    var _block_tag: String
    var _block_lines: List[String]
    var _replies: Int
    """Replies to this client's own commands so far."""
    var _info: List[String]
    var _capture: List[String]
    var _pane: String
    var _commands: List[UInt8]
    """Command lines for the client, taken by ``take_commands``."""
    var _held: List[UInt8]
    """Input from before the client reads commands."""
    var _held_paste: List[String]
    var _passthrough_state: Int
    """Unwrapping tmux passthrough (``ESC P tmux; … ESC \\``): 0 outside,
    1 matching the prefix (``_passthrough_hold``), 2 inside, 3 inside after ESC."""
    var _passthrough_hold: List[UInt8]

    def __init__(out self):
        self.on = False
        self.target = String("")
        self.buffer = String("")
        self.cols = 80
        self.rows = 24
        self.started = False
        self.live = False
        self.exited = False
        self._line = List[UInt8]()
        self._in_block = False
        self._block_ours = False
        self._block_tag = String("")
        self._block_lines = List[String]()
        self._replies = 0
        self._info = List[String]()
        self._capture = List[String]()
        self._pane = String("")
        self._commands = List[UInt8]()
        self._held = List[UInt8]()
        self._held_paste = List[String]()
        self._passthrough_state = 0
        self._passthrough_hold = List[UInt8]()

    @staticmethod
    def attach(session: String, cols: Int, rows: Int) -> Self:
        """The protocol for a client attached to ``session``, whose pane is
        ``cols`` x ``rows``."""
        var c = TmuxControl()
        c.on = True
        c.target = String("=") + session + String(":")
        c.buffer = String("tk-") + session
        c.cols = max(cols, 1)
        c.rows = max(rows, 1)
        return c^

    # --- what the pane sends ---------------------------------------------

    def input(mut self, data: Span[UInt8, _]):
        """Bytes for the program, as typed."""
        if not self.started:
            self._held.extend(data)
            return
        self._send_input(data, False)

    def paste(mut self, text: String):
        """Pasted text, bracketed if the program asked for it — which tmux
        knows even when this pane's emulator doesn't (a re-attached pane
        missed the program turning it on)."""
        if not self.started:
            self._held_paste.append(text)
            return
        self._send_input(text.as_bytes(), True)

    def resize(mut self, cols: Int, rows: Int):
        if cols <= 0 or rows <= 0 or (cols == self.cols and rows == self.rows):
            return
        self.cols = cols
        self.rows = rows
        if self.started:
            self._command(self._size_command())

    def take_commands(mut self) -> List[UInt8]:
        var out = List[UInt8]()
        swap(out, self._commands)
        return out^

    def _size_command(self) -> String:
        return String("refresh-client -C ") + String(self.cols) + String("x") \
            + String(self.rows)

    def _command(mut self, line: String):
        self._commands.extend(line.as_bytes())
        self._commands.append(0x0A)

    def _send_input(mut self, data: Span[UInt8, _], paste: Bool):
        var offset = 0
        while offset < len(data):
            var end = min(offset + _INPUT_CHUNK, len(data))
            var line = String("set-buffer -b ") + self.buffer + String(" \"") \
                + quote_bytes(data[offset:end]) + String("\" ; paste-buffer -d -r ")
            if paste:
                line += String("-p ")
            line += String("-b ") + self.buffer + String(" -t ") + self.target
            self._command(line)
            offset = end

    def _on_started(mut self):
        self.started = True
        # Size first: the captures are then laid out at the pane's width.
        self._command(self._size_command())
        self._command(
            String("display-message -p -t ") + self.target + String(" '")
            + String(_INFO_MARK) + String(_INFO_FORMAT) + String("'")
        )
        self._command(
            String("capture-pane -p -e -J -S - -t ") + self.target,
        )
        # The saved screen: the normal one while the program has the
        # alternate screen up (and nothing, quietly, otherwise).
        self._command(
            String("capture-pane -p -e -J -a -q -t ") + self.target,
        )
        var held = List[UInt8]()
        swap(held, self._held)
        if len(held) > 0:
            self._send_input(Span(held), False)
        var pastes = List[String]()
        swap(pastes, self._held_paste)
        for ref paste in pastes:
            self._send_input(paste.as_bytes(), True)

    # --- what tmux sends -------------------------------------------------

    def feed(mut self, data: Span[UInt8, _], mut out: List[UInt8]):
        """Read the client's output; the program's bytes go to ``out``."""
        for ref b in data:
            if b == 0x0A:
                var line = List[UInt8]()
                swap(line, self._line)
                self._on_line(line, out)
            else:
                self._line.append(b)

    def _on_line(mut self, raw: List[UInt8], mut out: List[UInt8]):
        var length = len(raw)
        if length > 0 and raw[length - 1] == 0x0D:
            length -= 1
        var start = 0
        var opener = String(_OPENER).as_bytes()
        if _has_prefix(raw, 0, opener):
            start = len(opener)
            if not self.started:
                self._on_started()
        var line = String(StringSpan(unsafe_from_utf8=Span(raw)[start:length]))
        if self._in_block:
            if (line.startswith("%end ") or line.startswith("%error ")) \
                    and _after_space(line) == self._block_tag:
                self._in_block = False
                if self._block_ours:
                    self._on_reply(line.startswith("%error "), out)
                return
            if self._block_ours:
                self._block_lines.append(line^)
            return
        if line.startswith("%output "):
            if self.live:
                self._on_output(Span(raw)[start:length], out)
            return
        if line.startswith("%begin "):
            self._in_block = True
            self._block_tag = _after_space(line)
            self._block_ours = self._block_tag.endswith(" 1")
            self._block_lines = List[String]()
            return
        if line.startswith("%exit"):
            self.exited = True

    def _on_reply(mut self, error: Bool, mut out: List[UInt8]):
        self._replies += 1
        if self.live or self._replies > _SYNC_REPLIES:
            return
        var lines = List[String]()
        swap(lines, self._block_lines)
        if self._replies == 2 and not error and len(lines) > 0 \
                and lines[0].startswith(_INFO_MARK):
            var rest = String(lines[0][byte=len(String(_INFO_MARK).as_bytes()):])
            for f in rest.split(","):
                self._info.append(String(f))
            if len(self._info) > 0:
                self._pane = self._info[0]
        elif self._replies == 3 and not error:
            self._capture = lines^
        elif self._replies == _SYNC_REPLIES:
            if error:
                lines = List[String]()
            self._restore(lines, out)
            self.live = True

    def _flag(self, index: Int) -> Bool:
        return index < len(self._info) and self._info[index] == String("1")

    def _number(self, index: Int) -> Int:
        if index >= len(self._info):
            return 0
        try:
            return Int(self._info[index])
        except:
            return 0

    def _restore(mut self, saved: List[String], mut out: List[UInt8]):
        """Put the captured screen (and its history) into the emulator,
        then the cursor and the modes the program had set."""
        var alt = self._flag(3)
        var height = self._number(4)
        var s = String("\x1b[0m")
        if alt:
            # The capture is the history and then the alternate screen;
            # the normal screen is the saved one.
            var history = max(len(self._capture) - height, 0)
            var normal = List[String]()
            for captured_row in range(history):
                normal.append(self._capture[captured_row])
            for ref saved_item in saved:
                normal.append(saved_item)
            s += _rows(normal)
            s += String("\x1b[?1049h\x1b[H\x1b[2J")
            var screen = List[String]()
            for captured_row in range(history, len(self._capture)):
                screen.append(self._capture[captured_row])
            s += _rows(screen)
        else:
            s += _rows(self._capture)
        s += String("\x1b[") + String(self._number(2) + 1) + String(";") \
            + String(self._number(1) + 1) + String("H")
        if self._flag(5):
            s += String("\x1b[?1003h")
        elif self._flag(6):
            s += String("\x1b[?1002h")
        elif self._flag(7):
            s += String("\x1b[?1000h")
        if self._flag(8):
            s += String("\x1b[?1006h")
        if self._flag(9):
            s += String("\x1b[?1005h")
        if self._flag(10):
            s += String("\x1b[?1h")
        if self._flag(11):
            s += String("\x1b=")
        if len(self._info) > 12 and not self._flag(12):
            s += String("\x1b[?25l")
        if self._flag(13):
            s += String("\x1b[4h")
        if len(self._info) > 14 and not self._flag(14):
            s += String("\x1b[?7l")
        if self._flag(15):
            s += String("\x1b[?6h")
        out.extend(s.as_bytes())
        self._capture = List[String]()

    def _on_output(mut self, line: Span[UInt8, _], mut out: List[UInt8]):
        # ``%output %<pane> <data>``
        var offset = len(String("%output ").as_bytes())
        var pane_start = offset
        while offset < len(line) and line[offset] != 0x20:
            offset += 1
        if len(self._pane.as_bytes()) > 0:
            var pane = String(StringSpan(unsafe_from_utf8=line[pane_start:offset]))
            if pane != self._pane:
                return
        offset += 1
        var decoded = List[UInt8]()
        while offset < len(line):
            var b = line[offset]
            if b == 0x5C and offset + 3 < len(line) and _is_octal(line[offset + 1]) \
                    and _is_octal(line[offset + 2]) and _is_octal(line[offset + 3]):
                decoded.append(
                    (line[offset + 1] - 0x30) * 64 + (line[offset + 2] - 0x30) * 8
                    + (line[offset + 3] - 0x30)
                )
                offset += 4
                continue
            decoded.append(b)
            offset += 1
        self._unwrap(Span(decoded), out)

    def _unwrap(mut self, data: Span[UInt8, _], mut out: List[UInt8]):
        """Take tmux's passthrough wrapper off what the program meant for
        the outer terminal (a Claude hook's status report): the sequence
        inside, its ``ESC``s undoubled. tmux unwraps it for a client that
        draws; in control mode the wrapper arrives as the program wrote
        it."""
        var prefix = String(_PASSTHROUGH).as_bytes()
        var offset = 0
        while offset < len(data):
            var b = data[offset]
            if self._passthrough_state == 0:
                if b == 0x1B:
                    self._passthrough_hold.append(b)
                    self._passthrough_state = 1
                else:
                    out.append(b)
                offset += 1
            elif self._passthrough_state == 1:
                var k = len(self._passthrough_hold)
                if b == prefix[k]:
                    self._passthrough_hold.append(b)
                    offset += 1
                    if len(self._passthrough_hold) == len(prefix):
                        self._passthrough_hold.clear()
                        self._passthrough_state = 2
                else:
                    # Not passthrough: what was held is output, and this
                    # byte is looked at afresh (it may be an ESC).
                    out.extend(Span(self._passthrough_hold))
                    self._passthrough_hold.clear()
                    self._passthrough_state = 0
            elif self._passthrough_state == 2:
                if b == 0x1B:
                    self._passthrough_state = 3
                else:
                    out.append(b)
                offset += 1
            else:
                if b == 0x1B:
                    out.append(0x1B)
                    self._passthrough_state = 2
                elif b == 0x5C:
                    self._passthrough_state = 0
                else:
                    out.append(0x1B)
                    out.append(b)
                    self._passthrough_state = 2
                offset += 1


def quote_bytes(data: Span[UInt8, _]) -> String:
    """``data`` for the inside of a double-quoted tmux argument: printable
    ASCII as is, everything else — and what tmux's parser would read
    (``\\ " $ ~ #`` and the like) — as a three-digit octal escape."""
    var out = List[UInt8]()
    for ref b in data:
        var plain = b > 0x20 and b < 0x7F and b != 0x5C and b != 0x22 \
            and b != 0x24 and b != 0x27 and b != 0x23 and b != 0x3B \
            and b != 0x7E and b != 0x7B and b != 0x7D
        if plain:
            out.append(b)
        else:
            out.append(0x5C)
            out.append(0x30 + (b >> 6))
            out.append(0x30 + ((b >> 3) & 7))
            out.append(0x30 + (b & 7))
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def _rows(lines: List[String]) -> String:
    """Captured rows as output: each from the default attributes, joined by
    CR LF (no newline after the last, so a full screen doesn't scroll)."""
    var text = String("")
    for line_index in range(len(lines)):
        if line_index > 0:
            text += String("\r\n")
        text += String("\x1b[0m")
        text += lines[line_index]
    text += String("\x1b[0m")
    return text^


def _after_space(line: String) -> String:
    var at = line.find(" ")
    if not at:
        return String("")
    return String(line[byte=at.value() + 1:])


def _has_prefix(b: List[UInt8], at: Int, prefix: Span[UInt8, _]) -> Bool:
    if len(b) - at < len(prefix):
        return False
    for offset in range(len(prefix)):
        if b[at + offset] != prefix[offset]:
            return False
    return True


def _is_octal(b: UInt8) -> Bool:
    return b >= 0x30 and b <= 0x37
