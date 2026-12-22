"""What the ``rg`` searches share: Find in Project and the Find Symbol
fallback run the same command line and read the same rows, so a flag one
of them needs (``--hidden`` once went missing from one) is the other's
too."""

from std.collections.list import List
from std.collections.optional import Optional

from .string_utils import parse_uint_range


def rg_base_argv() -> List[String]:
    """``rg`` with the flags every search here wants; the caller adds its
    own (case, globs, ``-e`` / ``--``, the pattern and the root)."""
    var argv = List[String]()
    argv.append(String("rg"))
    argv.append(String("--no-heading"))
    argv.append(String("--line-number"))
    argv.append(String("--column"))
    argv.append(String("--color=never"))
    # The path ends in a NUL rather than a ``:``, which a file name can
    # hold (``meeting: notes.md``).
    argv.append(String("--null"))
    # Search dot-prefixed files and directories. rg skips them by
    # default, which silently hid every hit under ``.github/``,
    # ``.gitlab-ci.yml``, ``.env``, ``.claude/`` and the rest of a
    # project's dot tree. ``walk_project_files`` (the non-rg walker, the
    # file picker and the symbol index built on it) has always included
    # dotfiles, so without this the surfaces disagreed about what "the
    # project" is.
    #
    # ``.git`` itself is the one exclusion: ``--hidden`` does descend
    # into it, and its packfiles, refs and COMMIT_EDITMSG are never what
    # a search is after. Negated globs beat include globs in rg's
    # override matcher regardless of order, so a caller's ``-g``
    # patterns can't accidentally re-admit it.
    argv.append(String("--hidden"))
    argv.append(String("-g"))
    argv.append(String("!.git/"))
    # Cap how much rg emits per matched line. Without this, a hit in a
    # minified JS / CSS bundle would push a multi-MB line into our pipe,
    # buffered whole before its ``\n`` turns up. The preview keeps the
    # matched substring visible, just truncated.
    argv.append(String("--max-columns"))
    argv.append(String("1024"))
    argv.append(String("--max-columns-preview"))
    return argv^


def parse_rg_row(line: String) -> Optional[Tuple[String, Int, Int, String]]:
    """Decode one ``rg_base_argv`` output row (``path\\0line:col:text``)
    into ``(path, line, column, text)``. ``None`` for any row that isn't a
    path, a NUL and ``digits:digits:`` (rg sometimes emits other
    informational lines)."""
    var bytes = line.as_bytes()
    if len(bytes) == 0:
        return None
    var offset = 0
    while offset < len(bytes) and bytes[offset] != 0x00:
        offset += 1
    var scan_offset = offset + 1
    while scan_offset < len(bytes) and Int(bytes[scan_offset]) >= 0x30 and Int(bytes[scan_offset]) <= 0x39:
        scan_offset += 1
    if scan_offset == offset + 1 or scan_offset >= len(bytes) or bytes[scan_offset] != 0x3A:
        return None
    var byte_offset = scan_offset + 1
    while byte_offset < len(bytes) and Int(bytes[byte_offset]) >= 0x30 and Int(bytes[byte_offset]) <= 0x39:
        byte_offset += 1
    if byte_offset == scan_offset + 1 or byte_offset >= len(bytes) or bytes[byte_offset] != 0x3A:
        return None
    var line_no = parse_uint_range(bytes, offset + 1, scan_offset)
    var col_no = parse_uint_range(bytes, scan_offset + 1, byte_offset)
    if line_no <= 0 or col_no <= 0:
        return None
    var path = String(StringSpan(unsafe_from_utf8=bytes[0:offset]))
    var text = String(StringSpan(unsafe_from_utf8=bytes[byte_offset + 1:len(bytes)]))
    return (path^, line_no, col_no, text^)
