"""File-system helpers used by the editor: read text, stat for change detection.

Pure-Mojo via libc ``open``/``read``/``close`` and ``stat``. The ``stat`` struct
layout differs by platform; we only need the mtime + size, both at fixed
byte offsets within Darwin / Linux ``struct stat``. We allocate a generous
opaque buffer and read the right offsets.

If you find yourself needing more fields, look at ``man 2 stat`` for the
target platform — the offsets *will* differ.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.sys.info import CompilationTarget

from .case_fold import fold_byte
from .posix import alloc_zero_buffer, realpath, realpath_or_self
from .string_utils import byte_slice
from .json import JsonValue, json_array, parse_json
from .stable_sort import permute, sorted_indices


comptime O_RDONLY: Int32 = 0
comptime O_WRONLY: Int32 = 1            # same value on Linux and macOS
comptime STAT_BUF_SIZE: Int = 256       # generous upper bound for any platform
# Platform-specific byte offsets into ``struct stat`` for the fields we read.
# Determined from /usr/include/sys/_types/_s_*.h on Darwin and from
# bits/struct_stat.h on glibc.


def _stat_size_offset() -> Int:
    comptime if CompilationTarget.is_macos():
        return 96    # off_t st_size on Darwin
    else:
        return 48    # off_t st_size on Linux/x86-64 + arm64


def _stat_mtime_offset() -> Int:
    """Byte offset of st_mtim.tv_sec (Linux) / st_mtimespec.tv_sec (Darwin)."""
    comptime if CompilationTarget.is_macos():
        return 48    # st_mtimespec.tv_sec (time_t = 8 bytes)
    else:
        return 88    # st_mtim.tv_sec on Linux 64-bit


def _stat_mtime_nsec_offset() -> Int:
    """Byte offset of the ``tv_nsec`` half of the mtime timespec.

    Always ``tv_sec + 8``: ``struct timespec`` is two 64-bit fields on
    both platforms we build for. Kept as its own function so the two
    halves stay visibly paired with the layout comments above.
    """
    return _stat_mtime_offset() + 8


comptime _S_IFMT  = UInt32(0o170000)
comptime _S_IFDIR = UInt32(0o040000)
comptime _S_IFLNK = UInt32(0o120000)


@fieldwise_init
struct FileInfo(ImplicitlyCopyable, Movable):
    """Subset of ``struct stat`` we care about for change detection.

    ``mtime_sec`` alone is a *lossy* change detector: it has one-second
    granularity, so a write that lands in the same second as the last
    stat and happens to leave the size unchanged is invisible. That is
    not hypothetical for generated files and for ``git checkout``.
    ``mtime_nsec`` closes it — pair the two (plus ``size``) whenever you
    are deciding "did this file change since I last looked?".
    """
    var size: Int64
    var mtime_sec: Int64
    var mtime_nsec: Int64
    var mode: UInt32
    var ok: Bool

    def is_dir(self) -> Bool:
        return (self.mode & _S_IFMT) == _S_IFDIR

    def is_file(self) -> Bool:
        """The stat succeeded on something that isn't a directory."""
        return self.ok and not self.is_dir()

    @staticmethod
    def unknown() -> Self:
        """"Not looked yet": ``ok`` False, so never the same stamp as
        anything."""
        return Self(Int64(0), Int64(0), Int64(0), UInt32(0), False)

    def same_content_stamp(self, other: Self) -> Bool:
        """True when both stats succeeded and agree on size + mtime to
        nanosecond precision — i.e. the file almost certainly has not
        been rewritten between the two calls."""
        if not self.ok or not other.ok:
            return False
        return self.size == other.size \
            and self.mtime_sec == other.mtime_sec \
            and self.mtime_nsec == other.mtime_nsec


def _stat_mode(buffer: List[UInt8]) -> UInt32:
    """``st_mode`` is uint16 at offset 4 on Darwin, uint32 at offset 24 on Linux."""
    comptime if CompilationTarget.is_macos():
        return UInt32(buffer.unsafe_ptr().unsafe_bitcast[UInt16]().unsafe_offset(2)[])
    else:
        return buffer.unsafe_ptr().unsafe_bitcast[UInt32]().unsafe_offset(6)[]


def stat_file(path: String) -> FileInfo:
    """Best-effort stat. Returns ``ok=False`` on any error (missing file, etc.)."""
    var c_path = path + String("\0")
    var buffer = alloc_zero_buffer(STAT_BUF_SIZE)
    var rc = external_call["stat", Int32](c_path.unsafe_ptr(), buffer.unsafe_ptr())
    if Int(rc) != 0:
        return FileInfo(Int64(0), Int64(0), Int64(0), UInt32(0), False)
    var p64 = buffer.unsafe_ptr().unsafe_bitcast[Int64]()
    var size = p64.unsafe_offset(_stat_size_offset() // 8)[]
    var mtime = p64.unsafe_offset(_stat_mtime_offset() // 8)[]
    var mtime_ns = p64.unsafe_offset(_stat_mtime_nsec_offset() // 8)[]
    var mode = _stat_mode(buffer)
    return FileInfo(size, mtime, mtime_ns, mode, True)


def is_symlink(path: String) -> Bool:
    """Whether ``path`` itself is a symbolic link (``lstat``, which doesn't
    follow it the way ``stat_file`` does)."""
    var c_path = path + String("\0")
    var buffer = alloc_zero_buffer(STAT_BUF_SIZE)
    if Int(external_call["lstat", Int32](c_path.unsafe_ptr(), buffer.unsafe_ptr())) != 0:
        return False
    return (_stat_mode(buffer) & _S_IFMT) == _S_IFLNK


def read_file(path: String) raises -> String:
    """Read the entire file as a UTF-8 string. Empty string on error: use
    ``read_existing_file`` where that must not look like an empty file."""
    try:
        return read_existing_file(path)
    except:
        return String("")


def read_existing_file(path: String) raises -> String:
    """Read the entire file as a UTF-8 string, raising when it can't be
    opened or read. The editor needs the difference: a file it couldn't
    read, taken as empty, would be saved over with what was typed into it.
    """
    var c_path = path + String("\0")
    var info = stat_file(path)
    var fd = external_call["open", Int32](c_path.unsafe_ptr(), O_RDONLY)
    if fd < 0:
        raise Error(String("can't open ") + path)
    var size = Int(info.size)
    if size <= 0:
        _ = external_call["close", Int32](fd)
        return String("")
    var buffer = alloc_zero_buffer(size + 1)
    # ``read(2)`` may return fewer than ``size`` bytes for a regular file
    # (signal interruption, certain filesystems). A single read would
    # silently truncate the buffer — which then becomes the editor content
    # and the save baseline — so loop until the whole file is read or we
    # hit EOF.
    var total = 0
    var retries = 0
    while total < size:
        var got = external_call["read", Int](
            fd, buffer.unsafe_ptr().unsafe_offset(total), size - total,
        )
        if got == 0:
            break  # true EOF — file shrank since stat; return what we have
        if got < 0:
            # Read error, most likely a transient EINTR (signal mid-read).
            # Retry a bounded number of times; a persistent error raises
            # rather than returning a partial buffer that would masquerade
            # as the whole file and become the save baseline.
            retries += 1
            if retries > 8:
                _ = external_call["close", Int32](fd)
                raise Error(String("can't read ") + path)
            continue
        retries = 0
        total += got
    _ = external_call["close", Int32](fd)
    if total <= 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=total)))


def read_file_range(path: String, offset: Int, length: Int) -> String:
    """``length`` bytes of ``path`` from byte ``offset`` — one piece of a
    large file without reading the rest. Empty on any error or a short
    read: a piece that isn't all there is not what was asked for."""
    if offset < 0 or length <= 0:
        return String("")
    var c_path = path + String("\0")
    var fd = external_call["open", Int32](c_path.unsafe_ptr(), O_RDONLY)
    if fd < 0:
        return String("")
    var buffer = List[UInt8](capacity=length)
    buffer.resize(unsafe_uninit_length=length)
    var total = 0
    var retries = 0
    while total < length:
        var got = external_call["pread", Int](
            fd, buffer.unsafe_ptr().unsafe_offset(total), length - total,
            offset + total,
        )
        if got == 0:
            break
        if got < 0:
            retries += 1
            if retries > 8:
                break
            continue
        retries = 0
        total += got
    _ = external_call["close", Int32](fd)
    if total != length:
        return String("")
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=length)))


def move_aside(path: String) -> Bool:
    """Rename an unreadable file to ``<path>.corrupt[.N]`` so it's
    preserved for recovery and the next save can start clean. Returns True
    if the file was moved out of the way."""
    var base = path + String(".corrupt")
    var target = base
    var n = 1
    while stat_file(target).ok:
        target = base + String(".") + String(n)
        n += 1
        if n > 100:
            return False
    return rename_path(path, target)


def load_json_object(path: String) -> Optional[JsonValue]:
    """Read and parse ``path`` as a JSON object. Empty when the file is
    missing or unreadable, isn't valid JSON, or holds a non-object — the
    stores all treat those the same way ("nothing saved yet").

    A file that's there but can't be read is moved aside (``move_aside``):
    the stores save over what they loaded, so it would otherwise be
    overwritten with nothing — every unsaved draft, a hand-edited project
    setting with a typo in it."""
    if not stat_file(path).ok:
        return None
    try:
        var root = parse_json(read_file(path))
        if root.is_object():
            return root^
    except:
        pass
    _ = move_aside(path)
    return None


def load_json_array(path: String, key: String) -> JsonValue:
    """The array at ``key`` of the JSON object in ``path``, or an empty
    array when there is none (see ``load_json_object`` for what counts as
    "no file"). The stores that keep one list per file all start here; the
    array is moved out of the parsed document, not copied."""
    var loaded = load_json_object(path)
    if loaded:
        var root = loaded.take()
        for ref member in root.obj_v:
            if member.key == key:
                if member.value.is_array():
                    var array = json_array()
                    swap(array, member.value)
                    return array^
                break
    return json_array()


def write_file(path: String, content: String) -> Bool:
    """Write ``content`` to ``path`` atomically. Returns True on success.
    See ``write_file_stamped`` for the details."""
    return write_file_stamped(path, content).ok


def write_file_stamped(path: String, content: String) -> FileInfo:
    """Write ``content`` to ``path`` atomically and return the stat of the
    file *we* wrote (``ok=False`` on failure).

    The stamp is taken from the temp file before it's renamed into place
    (rename keeps the inode, so size + mtime carry over). Stat'ing the
    path afterwards instead would race: a write by another process
    landing between our rename and that stat would be recorded as our
    own, and the editor would never notice it.

    Writes to a sibling temp file, fsyncs, then ``rename(2)`` over the
    target — so a crash, full disk, or partial write can never leave the
    original truncated or empty (the old content stays intact until the
    rename succeeds). The write itself loops to handle short writes and
    reports failure: previously the ``write_bytes`` result was discarded, so
    an ``ENOSPC``/short write returned success and let ``Editor.save`` clear
    the dirty flag over an incomplete file.

    ``creat(2)`` is used (not ``open``) for the temp file because it's
    non-variadic and so works through Mojo's ``external_call``. If the
    directory isn't writable but the file itself is, the temp create fails
    and we fall back to an in-place (non-atomic) overwrite so saving still
    works in that rare case. That fallback deliberately does **not** use
    ``creat`` on the real path: ``creat`` implies ``O_TRUNC``, which would
    empty the file *before* the write, so a mid-write ``ENOSPC`` would
    destroy the original. Instead it opens ``O_WRONLY`` (no truncate),
    writes the full content, and only ``ftruncate``s down to the new length
    on success — a short write then leaves a corrupt-but-non-empty file
    (which the config/session loaders move aside) rather than a blank one.
    """
    var bytes = content.as_bytes()
    var total = len(bytes)
    var ptr = bytes.unsafe_ptr()
    # Through a symlink, the file it points to gets the new content:
    # renaming over the link would replace it with a plain file, and the
    # file it pointed to would keep the old content.
    var target = path
    if is_symlink(path):
        var resolved = realpath(path)
        if len(resolved.as_bytes()) > 0:
            target = resolved
    var c_path = target + String("\0")
    # The new file replaces the old one, so it takes its permissions: an
    # executable stays executable, a private file stays private.
    var before = stat_file(target)

    var failed = FileInfo(Int64(0), Int64(0), Int64(0), UInt32(0), False)
    var temporary = target + String(".tk-tmp")
    var c_temporary = temporary + String("\0")
    var fd = external_call["creat", Int32](c_temporary.unsafe_ptr(), Int32(0o644))
    var atomic = fd >= 0
    if atomic and before.ok:
        _ = external_call["fchmod", Int32](fd, before.mode & UInt32(0o7777))
    if not atomic:
        # No sibling temp possible (read-only dir). Overwrite in place
        # without truncating up front — see the docstring.
        fd = external_call["open", Int32](c_path.unsafe_ptr(), O_WRONLY)
        if fd < 0:
            return failed

    var written = 0
    var ok = True
    while written < total:
        var n = external_call["write", Int](
            fd, ptr.unsafe_offset(written), total - written,
        )
        if n <= 0:
            ok = False
            break
        written += n

    if not atomic:
        # Drop any stale tail (old file longer than the new content) only
        # after a complete write; on a short write we leave the file as-is
        # and report failure rather than shrinking to a truncated prefix.
        if ok:
            _ = external_call["ftruncate", Int32](Int(fd), Int(total))
        _ = external_call["fsync", Int32](fd)
        _ = external_call["close", Int32](fd)
        # No temp file to stamp; this fallback keeps the stat-after race.
        return stat_file(target) if ok else failed

    _ = external_call["fsync", Int32](fd)
    _ = external_call["close", Int32](fd)
    var stamp = stat_file(temporary) if ok else failed
    if stamp.ok and external_call["rename", Int32](
        c_temporary.unsafe_ptr(), c_path.unsafe_ptr()
    ) == Int32(0):
        return stamp
    _ = external_call["unlink", Int32](c_temporary.unsafe_ptr())
    return failed


def make_dir(path: String):
    """Best-effort ``mkdir(path, 0755)``; an existing directory (or any
    other failure) is ignored. Creates one level only — see
    ``make_parent_dirs`` for the recursive form."""
    if len(path.as_bytes()) == 0:
        return
    var c_path = path + String("\0")
    _ = external_call["mkdir", Int32](c_path.unsafe_ptr(), Int32(0o755))


def make_parent_dirs(path: String):
    """Best-effort ``make_dir`` of every prefix of ``path`` up to (but not
    including) its last component, so a fresh ``~/.config/turbokod`` or
    ``<project>/.turbokod`` exists before the first write."""
    var bytes = path.as_bytes()
    for offset in range(1, len(bytes)):
        if bytes[offset] == 0x2F:  # '/'
            make_dir(byte_slice(path, 0, offset))


def rename_path(src: String, dst: String) -> Bool:
    """``rename(2)`` ``src`` onto ``dst``. Returns True on success.

    A plain rename within the same filesystem — used by the tab/title
    context-menu "Rename" action. The caller is responsible for refusing
    to clobber an existing target (``rename(2)`` would silently replace
    it); see ``Desktop._do_rename_file``."""
    var c_src = src + String("\0")
    var c_dst = dst + String("\0")
    return external_call["rename", Int32](
        c_src.unsafe_ptr(), c_dst.unsafe_ptr(),
    ) == Int32(0)


def delete_path(path: String) -> Bool:
    """``unlink(2)`` ``path``. Returns True on success — used by the
    tab/title context-menu "Delete" action."""
    var c_path = path + String("\0")
    return external_call["unlink", Int32](c_path.unsafe_ptr()) == Int32(0)


def delete_tree(path: String, is_dir: Bool) -> Bool:
    """Delete ``path``. A plain file is ``unlink``ed; a directory is
    emptied recursively (children first) and then ``rmdir``ed. Returns
    True only when everything was removed. Used by the file-tree
    context-menu "Delete" action, which can target directories."""
    # A symlink goes, never what it points to: the listing calls a link to
    # a directory a directory, and following it would empty that directory,
    # wherever it is.
    if not is_dir or is_symlink(path):
        return delete_path(path)
    var children = list_directory_typed(path)
    var ok = True
    for ref child in children:
        var name = child[0]
        if name == String(".") or name == String(".."):
            continue
        if not delete_tree(join_path(path, name), child[1]):
            ok = False
    if not ok:
        return False
    var c_path = path + String("\0")
    return external_call["rmdir", Int32](c_path.unsafe_ptr()) == Int32(0)


# --- Directory listing -----------------------------------------------------


def list_directory(path: String) -> List[String]:
    """Names in ``path``. Returns an empty list on error.

    The names of ``list_directory_typed``."""
    var out = List[String]()
    for entry in list_directory_typed(path):
        out.append(entry[0])
    return out^


def list_directory_typed(path: String) -> List[Tuple[String, Bool]]:
    """Names in ``path`` paired with ``is_dir``. Empty list on error.

    Goes through the Rust shim's ``opendir``/``readdir`` wrapper
    (``tk_listdir_*``) — ``std.os.listdir`` has been observed to segfault
    in launch-from-bundle environments where Python interop init differs.
    Each entry's raw dirent ``d_type`` comes via ``tk_listdir_get_type``
    so we avoid a per-entry
    ``stat`` syscall. ``DT_DIR`` answers ``is_dir`` directly;
    ``DT_UNKNOWN`` / ``DT_LNK`` (and anything else ambiguous) fall back
    to ``stat_file`` so a symlink-to-dir still counts as a dir."""
    var out = List[Tuple[String, Bool]]()
    var c_path = path + String("\0")
    var n_entries = Int(external_call["tk_listdir", Int32](
        c_path.unsafe_ptr(),
    ))
    if n_entries < 0:
        return out^
    # 4096 bytes covers the longest filename on every filesystem we care
    # about (HFS+/APFS: 255 codepoints, ext4: 255 bytes, NTFS: 255 chars).
    var name_buf = alloc_zero_buffer(4096)
    for entry_index in range(n_entries):
        var got = Int(external_call["tk_listdir_get_name", Int32](
            Int32(entry_index),
            name_buf.unsafe_ptr(),
            Int32(4096),
        ))
        if got > 0:
            var name = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=name_buf.unsafe_ptr(), length=got)))
            var entry_type = Int(external_call["tk_listdir_get_type", Int32](
                Int32(entry_index),
            ))
            var is_dir: Bool
            if entry_type == 4:                    # DT_DIR
                is_dir = True
            elif entry_type == 0 or entry_type == 10:   # DT_UNKNOWN / DT_LNK
                var info = stat_file(join_path(path, name))
                is_dir = info.is_dir() if info.ok else False
            else:
                is_dir = False
            out.append((name^, is_dir))
    _ = external_call["tk_listdir_done", NoneType]()
    return out^


def join_path(dir: String, name: String) -> String:
    """Join ``dir`` and ``name`` with a single ``/`` separator."""
    var d = dir
    var dir_bytes = d.as_bytes()
    if len(dir_bytes) == 0:
        return name
    if dir_bytes[len(dir_bytes) - 1] == 0x2F:    # already ends in '/'
        return d + name
    return d + String("/") + name


def project_relative(
    root: String,
    full: String,
    canonicalize: Bool = False,
    empty_on_exact: Bool = False,
) -> String:
    """Strip a leading ``<root>/`` from ``full`` to get a project-relative
    path. Returns ``full`` unchanged when it lies outside ``root`` (or
    ``root`` is empty). When ``full`` equals ``root`` exactly, returns
    ``""`` if ``empty_on_exact`` else ``full``.

    With ``empty_on_exact=False`` a path that is merely ``root`` plus one
    trailing byte (e.g. ``root + "/"``) is treated as non-strippable and
    echoed back — matching the historic session/project/view-state guard.

    With ``canonicalize=True`` both sides are ``realpath``-resolved before
    the byte compare (needed when ``root`` is canonical but ``full`` may not
    be, e.g. on case-insensitive APFS or a symlinked root); the original
    ``full`` is still what's returned on a non-match.

    Single source for what used to be ``_session_relative`` /
    ``_project_relative`` / ``_vs_relative`` / ``_strip_root`` /
    ``_strip_root_prefix`` / ``_relative_to_root``."""
    var compared_root = root
    var compared_full = full
    if canonicalize:
        var real_root = realpath(root)
        if len(real_root.as_bytes()) > 0:
            compared_root = real_root
        var real_path = realpath(full)
        if len(real_path.as_bytes()) > 0:
            compared_full = real_path
    var root_bytes = compared_root.as_bytes()
    var full_bytes = compared_full.as_bytes()
    if len(root_bytes) == 0 or len(full_bytes) < len(root_bytes):
        return full
    for offset in range(len(root_bytes)):
        if full_bytes[offset] != root_bytes[offset]:
            return full
    if len(full_bytes) == len(root_bytes):
        return String("") if empty_on_exact else full
    if not empty_on_exact and len(full_bytes) == len(root_bytes) + 1:
        return full
    if full_bytes[len(root_bytes)] != 0x2F:
        return full
    return String(StringSpan(unsafe_from_utf8=full_bytes[len(root_bytes) + 1:]))


def project_absolute(project_root: String, stored: String) -> String:
    """Inverse of ``project_relative``: anchor a stored relative path onto
    the project root. Absolute paths, empty paths and empty roots pass
    through unchanged."""
    var bytes = stored.as_bytes()
    if len(bytes) == 0 or bytes[0] == 0x2F or len(project_root.as_bytes()) == 0:
        return stored
    return join_path(project_root, stored)


def parent_path(path: String) -> String:
    """Return the parent directory of ``path`` (or ``"/"`` at the root)."""
    var bytes = path.as_bytes()
    var length = len(bytes)
    if length == 0:
        return String("/")
    # Strip trailing slashes (but leave at least one byte).
    while length > 1 and bytes[length - 1] == 0x2F:
        length -= 1
    var offset = length - 1
    while offset >= 0 and bytes[offset] != 0x2F:
        offset -= 1
    if offset < 0:
        return String(".")
    if offset == 0:
        return String("/")
    return String(StringSpan(unsafe_from_utf8=bytes[:offset]))


def ci_less(a: String, b: String) -> Bool:
    """``True`` iff ``a < b`` lexicographically, ignoring ASCII case.

    Non-ASCII bytes compare via raw byte value (no Unicode case folding) —
    fine for the typical mix of English filenames; if the user has Cyrillic
    / CJK names they'll cluster but stay grouped. Shared by every UI that
    lists directory contents so the file dialog and the project file tree
    agree on order.
    """
    var a_bytes = a.as_bytes()
    var b_bytes = b.as_bytes()
    var length = len(a_bytes) if len(a_bytes) < len(b_bytes) else len(b_bytes)
    for offset in range(length):
        var ca = fold_byte(a_bytes[offset])
        var b_byte = fold_byte(b_bytes[offset])
        if ca != b_byte:
            return ca < b_byte
    return len(a_bytes) < len(b_bytes)


def sort_directory_listing(
    mut names: List[String], mut is_dirs: List[Bool],
):
    """Reorder the parallel ``names`` / ``is_dirs`` lists so directories
    come first, then files, each group sorted case-insensitively by name.

    Both lists are reordered in lockstep, stably, and must be the same
    length on entry. Used by both the project file tree and the
    open-file dialog so the two views show identical ordering.
    """

    def before(a: Int, b: Int) {names, is_dirs} -> Bool:
        if is_dirs[a] != is_dirs[b]:
            return is_dirs[a]
        return ci_less(names[a], names[b])

    var order = sorted_indices(len(names), before)
    permute(names, order)
    permute(is_dirs, order)


def looks_binary(bytes: Span[UInt8, _], sniff: Int) -> Bool:
    """A NUL byte in the first ``sniff`` bytes: binary, as far as text
    tools here are concerned."""
    for offset in range(min(len(bytes), sniff)):
        if bytes[offset] == 0:
            return True
    return False


def basename(path: String) -> String:
    """Return the last path component of ``path`` (no trailing slash).

    ``"/foo/bar"`` → ``"bar"``; ``"foo"`` → ``"foo"``; ``"/"`` → ``"/"``.
    """
    var bytes = path.as_bytes()
    var length = len(bytes)
    if length == 0:
        return path
    while length > 1 and bytes[length - 1] == 0x2F:
        length -= 1
    var offset = length - 1
    while offset >= 0 and bytes[offset] != 0x2F:
        offset -= 1
    if offset < 0:
        return String(StringSpan(unsafe_from_utf8=bytes[:length]))
    if offset == 0 and length == 1:
        return String("/")
    return String(StringSpan(unsafe_from_utf8=bytes[offset + 1:length]))


def find_git_project(start_path: String) -> Optional[String]:
    """Walk up from ``start_path`` looking for a ``.git`` entry.

    Returns the directory that contains ``.git`` (the project root) on
    success, or empty if none is found before reaching ``/``. The result
    is always an absolute path (we resolve via ``realpath`` first), so the
    caller can take ``basename`` of it to get a project name. ``.git`` may
    be a directory or a file (submodule pointer).
    """
    # Resolve to an absolute path so a relative input like "examples/foo.txt"
    # walks up past the current working directory rather than getting stuck
    # at "." (whose parent is itself).
    var path = realpath_or_self(start_path)
    var info = stat_file(path)
    if info.is_file():
        path = parent_path(path)
    while True:
        var git_path = join_path(path, String(".git"))
        if stat_file(git_path).ok:
            return Optional[String](path)
        var parent = parent_path(path)
        if parent == path:
            return Optional[String]()
        path = parent
