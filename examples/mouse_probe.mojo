"""Mouse probe: dump raw stdin bytes while mouse reporting is on.

No alt-screen, no event parsing — every byte the terminal sends is printed
as ``HH`` (hex) plus a visible ASCII rendering. Use this to see whether a
given gesture (cmd+click, alt+click, shift+click, etc.) actually reaches
the application, and what modifier bits the terminal encodes.

Quit with ``q``.

Run with::

    ./run.sh examples/mouse_probe.mojo
"""

from turbokod.posix import (
    STDIN_FD, STDOUT_FD, TCSANOW, TERMIOS_SIZE,
    alloc_zero_buffer, cfmakeraw, poll_readable, read_into,
    tcgetattr, tcsetattr, write_string,
)


comptime SEQ_MOUSE_ON  = String("\x1b[?1002h\x1b[?1006h")
comptime SEQ_MOUSE_OFF = String("\x1b[?1006l\x1b[?1002l")
# Also try focus-in / any-event motion / extended modifiers, for diagnostics.
comptime SEQ_ANY_EVENT_ON  = String("\x1b[?1003h")
comptime SEQ_ANY_EVENT_OFF = String("\x1b[?1003l")


def _hex_nibble(n: Int) -> String:
    if n < 10:
        return String(chr(0x30 + n))
    return String(chr(0x61 + (n - 10)))


def _hex_byte(b: UInt8) -> String:
    var v = Int(b)
    return _hex_nibble(v >> 4) + _hex_nibble(v & 0xF)


def _printable(b: UInt8) -> String:
    var v = Int(b)
    if v == 0x1B: return String("ESC")
    if v == 0x0D: return String("\\r")
    if v == 0x0A: return String("\\n")
    if v == 0x09: return String("\\t")
    if v < 0x20:  return String("^") + String(chr(0x40 + v))
    if v == 0x7F: return String("DEL")
    if v < 0x7F:  return String(chr(v))
    return String(".")


def _decode_sgr_mouse(buffer: List[UInt8], start: Int, end: Int) -> String:
    """If ``buffer[start..end]`` looks like CSI < B ; X ; Y M|m, decode it."""
    if end - start < 6: return String("")
    if buffer[start] != 0x1B or buffer[start + 1] != 0x5B or buffer[start + 2] != 0x3C:
        return String("")
    var nums = List[Int]()
    var current = 0
    var offset = start + 3
    var has = False
    var final: UInt8 = 0
    while offset < end:
        var b = buffer[offset]
        if b >= 0x30 and b <= 0x39:
            current = current * 10 + Int(b) - 0x30
            has = True
        elif b == 0x3B:
            nums.append(current); current = 0; has = False
        elif b == 0x4D or b == 0x6D:
            if has: nums.append(current)
            final = b
            break
        else:
            return String("")
        offset += 1
    if final == 0 or len(nums) < 3: return String("")
    var raw = nums[0]
    var x = nums[1]
    var y = nums[2]
    var pressed = (final == 0x4D)
    var button_text: String
    if (raw & 64) != 0:
        if (raw & 1) != 0: button_text = String("WheelDown")
        else:              button_text = String("WheelUp")
    elif (raw & 32) != 0:
        button_text = String("Motion(")
        var button_bits = raw & 3
        if button_bits == 0:   button_text = button_text + String("Left)")
        elif button_bits == 1: button_text = button_text + String("Middle)")
        elif button_bits == 2: button_text = button_text + String("Right)")
        else:         button_text = button_text + String("None)")
    else:
        var button_bits = raw & 3
        if button_bits == 0:   button_text = String("Left")
        elif button_bits == 1: button_text = String("Middle")
        else:         button_text = String("Right")
    var mods = String("")
    if (raw & 4)  != 0: mods = mods + String("+Shift")
    if (raw & 8)  != 0: mods = mods + String("+Alt")
    if (raw & 16) != 0: mods = mods + String("+Ctrl")
    var press_text: String
    if pressed: press_text = String("press")
    else:       press_text = String("release")
    return (
        String("    -> ") + button_text + mods + String(" ") + press_text
        + String(" at (") + String(x) + String(",") + String(y) + String(")")
        + String(" raw=") + String(raw) + String("\r\n")
    )


def _emit_burst(buffer: List[UInt8], n: Int):
    """Write one human-readable line per read() burst."""
    var hex_part = String("")
    var ascii_part = String("")
    for offset in range(n):
        if offset > 0:
            hex_part = hex_part + String(" ")
            ascii_part = ascii_part + String(" ")
        hex_part = hex_part + _hex_byte(buffer[offset])
        ascii_part = ascii_part + _printable(buffer[offset])
    write_string(STDOUT_FD, String("[") + String(n) + String("B] ") + hex_part
                            + String("  | ") + ascii_part + String("\r\n"))
    # Try to also decode the burst as an SGR mouse report.
    var decoded = _decode_sgr_mouse(buffer, 0, n)
    if len(decoded.as_bytes()) > 0:
        write_string(STDOUT_FD, decoded)


def main() raises:
    write_string(STDOUT_FD, String(
        "Mouse probe — click / drag / scroll in this window. Press 'q' to quit.\r\n"
        "Modifiers reported by the terminal: Shift, Alt(Meta), Ctrl.\r\n"
        "Cmd is *not* part of the SGR mouse protocol; if it shows up at all,\r\n"
        "iTerm2 must be configured to translate it into a key/escape sequence.\r\n"
        "\r\n"
    ))

    var original = alloc_zero_buffer(TERMIOS_SIZE)
    if tcgetattr(STDIN_FD, original) != 0:
        write_string(STDOUT_FD, String("tcgetattr failed; not a TTY?\r\n"))
        return
    var raw = alloc_zero_buffer(TERMIOS_SIZE)
    for offset in range(TERMIOS_SIZE):
        raw[offset] = original[offset]
    cfmakeraw(raw)
    if tcsetattr(STDIN_FD, TCSANOW, raw) != 0:
        write_string(STDOUT_FD, String("tcsetattr failed\r\n"))
        return

    write_string(STDOUT_FD, SEQ_MOUSE_ON)
    write_string(STDOUT_FD, SEQ_ANY_EVENT_ON)

    var buffer = alloc_zero_buffer(256)
    var quit = False
    try:
        while not quit:
            if not poll_readable(STDIN_FD, Int32(200)):
                continue
            var n = read_into(STDIN_FD, buffer, 256)
            if n <= 0:
                continue
            _emit_burst(buffer, n)
            for offset in range(n):
                if buffer[offset] == UInt8(ord("q")):
                    quit = True
                    break
                # Ctrl-C also quits, just in case.
                if buffer[offset] == UInt8(0x03):
                    quit = True
                    break
    finally:
        write_string(STDOUT_FD, SEQ_ANY_EVENT_OFF)
        write_string(STDOUT_FD, SEQ_MOUSE_OFF)
        _ = tcsetattr(STDIN_FD, TCSANOW, original)
        write_string(STDOUT_FD, String("\r\nbye.\r\n"))
