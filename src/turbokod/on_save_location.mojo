"""Where in the saved file an on-save action says it failed.

A formatter that can't parse a file says so with a file name and a line
number, in one of a handful of conventions:

* ``path:LINE:COL: message`` — ruff, gofmt, gcc/clang, mypy, rustc's
  ``--> path:LINE:COL``; the path may sit mid-line (ruff's
  ``error: Failed to parse path:LINE:COL: message``).
* ``path(LINE,COL): message`` — tsc, MSVC.
* ``File "path", line LINE`` — a Python traceback; the message is the
  traceback's last line.
* ``path ... LINE:COL ...`` — black (``cannot format path: Cannot parse:
  LINE:COL: text``) and prettier (``path: SyntaxError: ... (LINE:COL)``).

Only a location in the file that was saved counts: a path token matches
when it is the saved path, or a relative path the saved path ends with
(the action's cwd needn't be the project root). ``locate_on_save_error``
is pure, so the conventions are tested without spawning anything.
"""


from .string_utils import is_ascii_digit, scan_decimal


@fieldwise_init
struct OnSaveLocation(ImplicitlyCopyable, Movable):
    """``line`` / ``col`` are 1-based as the tool printed them; ``col``
    is 0 when it gave none. ``line`` is 0 when nothing was found."""
    var line: Int
    var col: Int
    var message: String


def _is_path_byte(b: UInt8) -> Bool:
    # Letters, digits, non-ASCII, and the path punctuation that isn't a
    # delimiter in any of the conventions above.
    if b >= 0x80 or is_ascii_digit(b):
        return True
    if (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A):
        return True
    return b == 0x2E or b == 0x5F or b == 0x2D or b == 0x2F \
        or b == 0x7E or b == 0x2B or b == 0x40


def _matches_saved(token: String, saved_path: String) -> Bool:
    var t = token
    if t.startswith("./"):
        var stripped = String(t[byte=2:])
        t = stripped^
    if len(t.as_bytes()) == 0:
        return False
    if t == saved_path:
        return True
    # A relative path naming the saved file from wherever the tool ran.
    return not t.startswith("/") and saved_path.endswith(String("/") + t)


def _rest(line: String, p: Int) -> String:
    """``line[p:]`` without the ``:`` / whitespace that separates a
    location from its message."""
    var bytes = line.as_bytes()
    var offset = p
    while offset < len(bytes) and (bytes[offset] == 0x3A or bytes[offset] == 0x20
                              or bytes[offset] == 0x09):
        offset += 1
    var byte_offset = len(bytes)
    while byte_offset > offset and (bytes[byte_offset - 1] == 0x20 or bytes[byte_offset - 1] == 0x0D):
        byte_offset -= 1
    return String(line[byte=offset:byte_offset])


def _line_col_after(bytes: Span[UInt8, _], start: Int) -> Tuple[Int, Int, Int]:
    """The first ``LINE:COL`` at or after ``start`` that follows a space
    or ``(``, as ``(line, col, end)``; line is -1 when there's none."""
    var offset = start
    while offset < len(bytes):
        if is_ascii_digit(bytes[offset]) and offset > 0 \
                and (bytes[offset - 1] == 0x20 or bytes[offset - 1] == 0x28):
            var p = offset
            var line_number = scan_decimal(bytes, p)
            if p < len(bytes) and bytes[p] == 0x3A:
                p += 1
                var col = scan_decimal(bytes, p)
                if col >= 0:
                    return (line_number, col, p)
            offset = p
            continue
        offset += 1
    return (-1, 0, 0)


def _locate_in_line(line: String, saved_path: String) -> OnSaveLocation:
    var bytes = line.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        if not _is_path_byte(bytes[offset]):
            offset += 1
            continue
        var token_start = offset
        while offset < length and _is_path_byte(bytes[offset]):
            offset += 1
        var token = String(line[byte=token_start:offset])
        if not _matches_saved(token, saved_path):
            continue
        var p = offset
        # path:LINE[:COL]
        if p < length and bytes[p] == 0x3A:
            p += 1
            var line_number = scan_decimal(bytes, p)
            if line_number > 0:
                var col = 0
                if p + 1 < length and bytes[p] == 0x3A and is_ascii_digit(bytes[p + 1]):
                    p += 1
                    col = scan_decimal(bytes, p)
                return OnSaveLocation(line_number, col, _rest(line, p))
        p = offset
        # path(LINE[,COL])
        if p < length and bytes[p] == 0x28:
            p += 1
            var line_number = scan_decimal(bytes, p)
            if line_number > 0:
                var col = 0
                if p < length and bytes[p] == 0x2C:
                    p += 1
                    col = max(scan_decimal(bytes, p), 0)
                if p < length and bytes[p] == 0x29:
                    p += 1
                return OnSaveLocation(line_number, col, _rest(line, p))
        # File "path", line LINE — a traceback frame; what follows is
        # the function name, so the message is left to the caller.
        p = offset
        if p < length and (bytes[p] == 0x22 or bytes[p] == 0x27):
            p += 1
        if line[byte=p:].startswith(", line "):
            p += 7
            var line_number = scan_decimal(bytes, p)
            if line_number > 0:
                return OnSaveLocation(line_number, 0, String(""))
        # path ... LINE:COL (black, prettier)
        var position = _line_col_after(bytes, offset)
        if position[0] > 0:
            return OnSaveLocation(position[0], position[1], _rest(line, position[2]))
    return OnSaveLocation(0, 0, String(""))


def locate_on_save_error(output: String, saved_path: String) -> OnSaveLocation:
    """The first location in ``output`` that names ``saved_path``, with
    the message the tool gave for it. A location without a message on
    its own line (a Python traceback) takes the output's last non-empty
    line, which is where a traceback says what went wrong."""
    var lines = output.split("\n")
    var last = String("")
    for ref line in lines:
        var s = String(line.strip())
        if len(s.as_bytes()) > 0:
            last = s^
    for ref line in lines:
        var loc = _locate_in_line(String(line), saved_path)
        if loc.line > 0:
            if len(loc.message.as_bytes()) == 0:
                loc.message = last
            return loc^
    return OnSaveLocation(0, 0, String(""))
