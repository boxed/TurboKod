"""editorconfig support — see https://editorconfig.org/.

Walks up the filesystem from a file path, reading any ``.editorconfig`` files
along the way. Stops at the first one that declares ``root = true`` (or at
``/``). Closer files override more distant ones; within a single file, later
sections override earlier ones — same precedence rules as the reference
implementation.

Supported properties:

* ``indent_style``               ``tab`` | ``space``
* ``indent_size``                positive int (or ``tab`` → defer to tab_width)
* ``tab_width``                  positive int
* ``end_of_line``                ``lf`` | ``cr`` | ``crlf``
* ``charset``                    informational
* ``trim_trailing_whitespace``   ``true`` | ``false``
* ``insert_final_newline``       ``true`` | ``false``
* ``max_line_length``            positive int (informational)

Supported glob syntax: ``*``, ``**``, ``?``, ``[abc]``/``[!abc]``/``[a-z]``,
``{a,b,c}`` alternation. Numeric ranges (``{1..5}``) are not implemented —
they show up rarely and the spec marks them optional.
"""

from std.collections.list import List

from .case_fold import fold_ascii
from .file_io import basename, join_path, parent_path, read_file, stat_file
from .posix import realpath
from .string_utils import byte_slice, parse_int_all, starts_with


# --- helpers ---------------------------------------------------------------


def _ends_with_byte(text: String, b: UInt8) -> Bool:
    var bytes = text.as_bytes()
    return len(bytes) > 0 and bytes[len(bytes) - 1] == b


def _parse_bool(text: String) -> Int:
    """Returns 1 for ``true``, 0 for ``false``, ``-1`` for anything else."""
    var lower = fold_ascii(text)
    if lower == String("true"):
        return 1
    if lower == String("false"):
        return 0
    return -1


# --- EditorConfig ----------------------------------------------------------


struct EditorConfig(ImplicitlyCopyable, Movable):
    """Resolved editorconfig settings for a single file.

    Numeric / bool fields use ``-1`` as a sentinel for "unset" so the editor
    can distinguish "explicitly false" from "no preference" — important for
    ``insert_final_newline``, where the spec treats absence and ``false``
    differently (false: ensure there is *no* trailing newline; absent: leave
    whatever's already there).
    """
    var indent_style: String
    var indent_size: Int           # -1 = unset
    var tab_width: Int             # -1 = unset
    var end_of_line: String        # "lf" | "cr" | "crlf" | ""
    var charset: String
    var trim_trailing_whitespace: Int   # -1 unset, 0 false, 1 true
    var insert_final_newline: Int       # -1 unset, 0 false, 1 true
    var max_line_length: Int       # -1 = unset

    def __init__(out self):
        self.indent_style = String("")
        self.indent_size = -1
        self.tab_width = -1
        self.end_of_line = String("")
        self.charset = String("")
        self.trim_trailing_whitespace = -1
        self.insert_final_newline = -1
        self.max_line_length = -1

    def effective_indent_size(self) -> Int:
        """Width of one indentation level in spaces.

        Per the spec: if ``indent_size`` is unset and ``indent_style`` is
        ``tab``, fall back to ``tab_width``. If both are unset we default
        to 4, matching the editor's pre-editorconfig behavior.
        """
        if self.indent_size > 0:
            return self.indent_size
        if self.indent_style == String("tab") and self.tab_width > 0:
            return self.tab_width
        return 4

    def formatting_options(self) -> Tuple[Int, Bool]:
        """``(tabSize, insertSpaces)`` for an LSP ``FormattingOptions``:
        how wide this file's indentation is and whether it is spaces. The
        requests were always sent 4 and spaces, so a server formatted a
        2-space or tab-indented file to that."""
        return (self.effective_indent_size(), self.indent_style != String("tab"))

    def indent_string(self) -> String:
        """Bytes to insert when the user presses Tab."""
        if self.indent_style == String("tab"):
            return String("\t")
        var n = self.effective_indent_size()
        var buffer = List[UInt8]()
        for _ in range(n):
            buffer.append(0x20)
        return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=len(buffer))))

    def line_separator(self) -> String:
        """Byte sequence to use between lines on disk. ``\\n`` by default."""
        if self.end_of_line == String("crlf"):
            return String("\r\n")
        if self.end_of_line == String("cr"):
            return String("\r")
        return String("\n")

    def _set(mut self, key: String, value: String):
        """Apply one ``key = value`` pair. Unknown keys are ignored."""
        var k = fold_ascii(String(key.strip()))
        var v = String(value.strip())
        var lower_value = fold_ascii(v)
        if lower_value == String("unset"):
            # Per the spec, takes back whatever a wider section set: e.g.
            # ``[*.md]`` keeping the trailing spaces ``[*]`` would trim.
            self._unset(k)
        elif k == String("indent_style"):
            if lower_value == String("tab") or lower_value == String("space"):
                self.indent_style = lower_value
        elif k == String("indent_size"):
            if lower_value == String("tab"):
                # Special: indent_size=tab means "use tab_width". We leave
                # indent_size unset so effective_indent_size falls back.
                self.indent_size = -1
            else:
                var n = parse_int_all(lower_value)
                if n > 0:
                    self.indent_size = n
        elif k == String("tab_width"):
            var n = parse_int_all(lower_value)
            if n > 0:
                self.tab_width = n
        elif k == String("end_of_line"):
            if lower_value == String("lf") or lower_value == String("cr") \
                    or lower_value == String("crlf"):
                self.end_of_line = lower_value
        elif k == String("charset"):
            self.charset = lower_value
        elif k == String("trim_trailing_whitespace"):
            var b = _parse_bool(lower_value)
            if b >= 0:
                self.trim_trailing_whitespace = b
        elif k == String("insert_final_newline"):
            var b = _parse_bool(lower_value)
            if b >= 0:
                self.insert_final_newline = b
        elif k == String("max_line_length"):
            var n = parse_int_all(lower_value)
            if n > 0:
                self.max_line_length = n


    def _unset(mut self, key: String):
        var default = EditorConfig()
        if key == String("indent_style"):
            self.indent_style = default.indent_style
        elif key == String("indent_size"):
            self.indent_size = default.indent_size
        elif key == String("tab_width"):
            self.tab_width = default.tab_width
        elif key == String("end_of_line"):
            self.end_of_line = default.end_of_line
        elif key == String("charset"):
            self.charset = default.charset
        elif key == String("trim_trailing_whitespace"):
            self.trim_trailing_whitespace = default.trim_trailing_whitespace
        elif key == String("insert_final_newline"):
            self.insert_final_newline = default.insert_final_newline
        elif key == String("max_line_length"):
            self.max_line_length = default.max_line_length


# --- INI-ish parsing -------------------------------------------------------


struct EditorConfigSection(Copyable, Movable):
    """One ``[pattern]`` block from a ``.editorconfig`` file."""
    var pattern: String
    # Parallel lists keep this trivially Movable / Copyable without needing
    # a tuple-with-strings element type.
    var keys: List[String]
    var values: List[String]

    def __init__(out self, var pattern: String):
        self.pattern = pattern^
        self.keys = List[String]()
        self.values = List[String]()


struct EditorConfigFile(Copyable, Movable):
    """A parsed ``.editorconfig`` file with its source directory."""
    var dir: String
    var is_root: Bool
    var sections: List[EditorConfigSection]

    def __init__(out self, var dir: String):
        self.dir = dir^
        self.is_root = False
        self.sections = List[EditorConfigSection]()


def parse_editorconfig(dir: String, contents: String) -> EditorConfigFile:
    """Parse ``contents`` (the bytes of one ``.editorconfig`` file) into a
    structured form. ``dir`` is the directory the file lives in — needed
    later by the matcher to compute paths relative to it.

    The format is INI-ish: ``# / ;`` start comments, ``[pattern]`` opens a
    section, lines outside any section are global properties (only
    ``root = true`` is meaningful in the global block). Unknown keys and
    malformed lines are silently dropped — same behavior as the reference
    implementation, since editors are expected to be lenient about hand-
    edited config files.

    Sections are accumulated in three parallel locals (pattern + key list
    + value list) and committed to ``file.sections`` only at section
    boundaries (and at end of file). Building each section as a complete
    value before pushing avoids in-place mutation of list elements,
    which has fragile semantics in Mojo.
    """
    var file = EditorConfigFile(dir)
    var bytes = contents.as_bytes()
    var length = len(bytes)
    var line_start = 0
    var has_section = False
    var current_pattern = String("")
    var current_keys = List[String]()
    var current_values = List[String]()
    while line_start < length:
        # Find end of line.
        var byte_offset = line_start
        while byte_offset < length and bytes[byte_offset] != 0x0A:
            byte_offset += 1
        var line_end = byte_offset
        # Strip trailing \r.
        if line_end > line_start and bytes[line_end - 1] == 0x0D:
            line_end -= 1
        var raw = byte_slice(contents, line_start, line_end)
        var line = String(raw.strip())
        var line_bytes = line.as_bytes()
        line_start = byte_offset + 1   # advance past the \n
        if len(line_bytes) == 0:
            continue
        if line_bytes[0] == 0x23 or line_bytes[0] == 0x3B:    # '#' or ';'
            continue
        if line_bytes[0] == 0x5B:    # '['
            # Find closing ']'.
            var offset = len(line_bytes) - 1
            while offset > 0 and line_bytes[offset] != 0x5D:
                offset -= 1
            if offset <= 0:
                continue
            # Flush the previous section before starting a new one.
            if has_section:
                var previous = EditorConfigSection(current_pattern^)
                previous.keys = current_keys^
                previous.values = current_values^
                file.sections.append(previous^)
                current_keys = List[String]()
                current_values = List[String]()
            current_pattern = byte_slice(line, 1, offset)
            has_section = True
            continue
        # key = value
        var equals = -1
        for offset in range(len(line_bytes)):
            if line_bytes[offset] == 0x3D:
                equals = offset
                break
        if equals < 0:
            continue
        var key = String(byte_slice(line, 0, equals).strip())
        var value = String(byte_slice(line, equals + 1, len(line_bytes)).strip())
        if not has_section:
            # Global block — only ``root`` is meaningful.
            if fold_ascii(key) == String("root") \
                    and fold_ascii(value) == String("true"):
                file.is_root = True
            continue
        current_keys.append(key^)
        current_values.append(value^)
    # Flush the final section, if any.
    if has_section:
        var last = EditorConfigSection(current_pattern^)
        last.keys = current_keys^
        last.values = current_values^
        file.sections.append(last^)
    return file^


# --- glob matching ---------------------------------------------------------


def _bytes_slice_to_string(
    bytes: Span[UInt8, _], start: Int, end: Int,
) -> String:
    """``bytes[start:end]`` as a ``String``."""
    if start >= end:
        return String("")
    return String(StringSpan(unsafe_from_utf8=bytes[start:end]))


def _split_alts(bytes: Span[UInt8, _], start: Int, end: Int) -> List[String]:
    """Split the body of a ``{a,b,c}`` block on top-level commas."""
    var alts = List[String]()
    var depth = 0
    var seg_start = start
    var offset = start
    while offset < end:
        if bytes[offset] == 0x7B:
            depth += 1
        elif bytes[offset] == 0x7D:
            depth -= 1
        elif bytes[offset] == 0x2C and depth == 0:
            alts.append(_bytes_slice_to_string(bytes, seg_start, offset))
            seg_start = offset + 1
        offset += 1
    alts.append(_bytes_slice_to_string(bytes, seg_start, end))
    return alts^


def _expand_alternations(pattern: String) -> List[String]:
    """Expand ``{a,b,c}`` alternations into one pattern per alternative.

    Recurses so nested alternations like ``{x,{y,z}}`` flatten correctly.
    Output is a list of patterns containing only ``*``, ``**``, ``?`` and
    ``[...]`` — no more ``{}``.
    """
    var bytes = pattern.as_bytes()
    var offset = 0
    while offset < len(bytes):
        if bytes[offset] == 0x7B:    # '{'
            var depth = 1
            var end = offset + 1
            while end < len(bytes) and depth > 0:
                if bytes[end] == 0x7B:
                    depth += 1
                elif bytes[end] == 0x7D:
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            if end >= len(bytes):
                break    # unclosed brace; treat the rest as literal
            var alts = _split_alts(bytes, offset + 1, end)
            var prefix = byte_slice(pattern, 0, offset)
            var suffix = byte_slice(pattern, end + 1, len(bytes))
            var out = List[String]()
            for ref alt in alts:
                var combined = prefix + alt + suffix
                var sub = _expand_alternations(combined)
                for sub_index in range(len(sub)):
                    out.append(sub[sub_index])
            return out^
        offset += 1
    var single = List[String]()
    single.append(pattern)
    return single^


def _gm(
    pattern: Span[UInt8, _], pi: Int, path: Span[UInt8, _], ti: Int,
    mut memo: List[Int],
) -> Bool:
    """Memoized glob matcher (no alternation — that's expanded upstream).

    The result depends only on ``(pi, ti)`` for a fixed ``pattern``/``path``,
    so caching it turns the previously exponential ``*``/``**`` backtracking
    (a pattern like ``a*a*a*…b`` against a long path) into O(len(pat) *
    len(path)). ``memo`` is tri-state per ``(pi, ti)``: 0 unknown, 1 true,
    2 false. The matching logic itself is unchanged."""
    var key = pi * (len(path) + 1) + ti
    var cached = memo[key]
    if cached != 0:
        return cached == 1
    var r = _gm_compute(pattern, pi, path, ti, memo)
    memo[key] = 1 if r else 2
    return r


def _gm_compute(
    pattern: Span[UInt8, _], pi: Int, path: Span[UInt8, _], ti: Int,
    mut memo: List[Int],
) -> Bool:
    var pattern_length = len(pattern)
    var path_length = len(path)
    if pi == pattern_length:
        return ti == path_length
    var c = pattern[pi]
    if c == 0x2A:    # '*'
        if pi + 1 < pattern_length and pattern[pi + 1] == 0x2A:
            # ``**`` matches anything (including ``/``). A following ``/``
            # is allowed to consume zero directories — i.e. ``**/foo``
            # matches ``foo`` at the top.
            var rest = pi + 2
            if rest < pattern_length and pattern[rest] == 0x2F:
                if _gm(pattern, rest + 1, path, ti, memo):
                    return True
            for path_offset in range(ti, path_length + 1):
                if _gm(pattern, rest, path, path_offset, memo):
                    return True
            return False
        else:
            # ``*`` matches anything except ``/``.
            var offset = ti
            while True:
                if _gm(pattern, pi + 1, path, offset, memo):
                    return True
                if offset >= path_length:
                    return False
                if path[offset] == 0x2F:
                    return False
                offset += 1
    elif c == 0x3F:    # '?'
        if ti >= path_length or path[ti] == 0x2F:
            return False
        return _gm(pattern, pi + 1, path, ti + 1, memo)
    elif c == 0x5B:    # '['
        var offset = pi + 1
        var negated = False
        if offset < pattern_length and pattern[offset] == 0x21:    # '!'
            negated = True
            offset += 1
        var cls_start = offset
        while offset < pattern_length and pattern[offset] != 0x5D:    # ']'
            offset += 1
        if offset >= pattern_length:
            # malformed — fall through to literal match of '['
            if ti >= path_length or path[ti] != c:
                return False
            return _gm(pattern, pi + 1, path, ti + 1, memo)
        if ti >= path_length or path[ti] == 0x2F:
            return False
        var ch = path[ti]
        var matched = False
        var m = cls_start
        while m < offset:
            if m + 2 < offset and pattern[m + 1] == 0x2D:    # 'a-z'
                if pattern[m] <= ch and ch <= pattern[m + 2]:
                    matched = True
                m += 3
            else:
                if pattern[m] == ch:
                    matched = True
                m += 1
        if matched == negated:
            return False
        return _gm(pattern, offset + 1, path, ti + 1, memo)
    else:
        if ti >= path_length or path[ti] != c:
            return False
        return _gm(pattern, pi + 1, path, ti + 1, memo)


def _glob_match_one(pattern: String, path: String) -> Bool:
    """Match a single (alternation-expanded) glob against ``path``."""
    var pattern_bytes = pattern.as_bytes()
    var path_bytes = path.as_bytes()
    # Tri-state memo over (pi, ti): the matcher revisits the same state
    # combinatorially on multi-star patterns without it.
    var memo = List[Int]()
    for _ in range((len(pattern_bytes) + 1) * (len(path_bytes) + 1)):
        memo.append(0)
    return _gm(pattern_bytes, 0, path_bytes, 0, memo)


def _pattern_has_internal_slash(pattern: String) -> Bool:
    """A path separator anywhere except a single trailing slash. Trailing
    slashes are stripped by the caller, so this stays simple."""
    var bytes = pattern.as_bytes()
    for ref byte in bytes:
        if byte == 0x2F:
            return True
    return False


def match_section(pattern: String, rel_path: String) -> Bool:
    """Return True iff ``rel_path`` matches ``pattern`` per editorconfig rules.

    ``rel_path`` is the path of the file relative to the ``.editorconfig``
    file's directory, with forward-slash separators and no leading ``/``.

    Patterns without an internal ``/`` match the file's basename at any
    depth (per the spec — ``*.py`` matches ``foo.py`` and ``a/b/foo.py``).
    Patterns with an internal ``/`` are anchored to ``rel_path`` from the
    start. A leading ``/`` on the pattern is consumed as an explicit
    anchor.
    """
    var trimmed = pattern
    # Trailing slash isn't significant for matching files; drop it.
    if _ends_with_byte(trimmed, 0x2F):
        trimmed = byte_slice(trimmed, 0, len(trimmed.as_bytes()) - 1)
    var has_slash: Bool
    if starts_with(trimmed, String("/")):
        trimmed = byte_slice(trimmed, 1, len(trimmed.as_bytes()))
        has_slash = True
    else:
        has_slash = _pattern_has_internal_slash(trimmed)
    if not has_slash:
        var joined = String("**/") + trimmed
        trimmed = joined^
    var alts = _expand_alternations(trimmed)
    for ref alt in alts:
        if _glob_match_one(alt, rel_path):
            return True
    return False


# --- filesystem walk -------------------------------------------------------


def _abs_dir(file_path: String) -> String:
    """Realpath of the directory containing ``file_path`` (or the file
    itself if it's a directory). Falls back to lexical resolution when the
    path doesn't exist on disk yet — supports Save As to a new file."""
    var info = stat_file(file_path)
    var dir: String
    if info.ok and info.is_dir():
        dir = file_path
    else:
        dir = parent_path(file_path)
    var real = realpath(dir)
    if len(real.as_bytes()) > 0:
        return real
    return dir


def _abs_file(file_path: String) -> String:
    """Best-effort absolute path of ``file_path`` even when it doesn't exist."""
    var real = realpath(file_path)
    if len(real.as_bytes()) > 0:
        return real
    var parent = parent_path(file_path)
    var parent_abs = realpath(parent)
    if len(parent_abs.as_bytes()) > 0:
        return join_path(parent_abs, basename(file_path))
    return file_path


def _relative_path(abs_file: String, config_dir: String) -> String:
    var prefix = config_dir
    if not _ends_with_byte(prefix, 0x2F):
        prefix = prefix + String("/")
    if not starts_with(abs_file, prefix):
        return abs_file
    return byte_slice(abs_file, len(prefix.as_bytes()),
                  len(abs_file.as_bytes()))


def load_editorconfig_for_path(file_path: String) -> EditorConfig:
    """Compute the resolved ``EditorConfig`` for ``file_path``.

    Walks up the filesystem from the file's directory, collecting any
    ``.editorconfig`` files; stops at the first one declaring ``root =
    true`` (or at ``/``). Files closer to ``file_path`` win — we apply
    them last so their settings overwrite anything set further up. An
    empty ``EditorConfig`` is returned when no ``.editorconfig`` files
    are found anywhere up the tree (so the caller's defaults apply).
    """
    var resolved = EditorConfig()
    if len(file_path.as_bytes()) == 0:
        return resolved^
    var abs_file = _abs_file(file_path)
    var dir = _abs_dir(file_path)
    var collected = List[EditorConfigFile]()
    while True:
        var config_path = join_path(dir, String(".editorconfig"))
        var info = stat_file(config_path)
        if info.is_file():
            var contents: String
            try:
                contents = read_file(config_path)
            except:
                contents = String("")
            var parsed = parse_editorconfig(dir, contents)
            var stop = parsed.is_root
            collected.append(parsed^)
            if stop:
                break
        var parent = parent_path(dir)
        if parent == dir:
            break
        dir = parent
    # Apply furthest-from-file first, closest last (so closer wins).
    var file_index = len(collected) - 1
    while file_index >= 0:
        var f = collected[file_index].copy()
        var rel = _relative_path(abs_file, f.dir)
        for section_index in range(len(f.sections)):
            var sec = f.sections[section_index].copy()
            if not match_section(sec.pattern, rel):
                continue
            for key_index in range(len(sec.keys)):
                resolved._set(sec.keys[key_index], sec.values[key_index])
        file_index -= 1
    return resolved^
