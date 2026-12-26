"""Thin libc bindings for the syscalls the terminal driver needs.

Pure Mojo via ``external_call`` — no Python interop, no ncurses. We bind only
what the rest of the package uses: termios (raw mode), ioctl (window size),
poll (timeout-aware input wait), read (stdin bytes). Stdout writes go through
``std.io.file_descriptor.RawFileDescriptor`` because Mojo reserves the bare
``write`` external_call symbol for its own use.

Where C functions take an opaque struct pointer (termios, winsize, pollfd) we
allocate a ``List[UInt8]`` of conservative size and pass its raw pointer at the
call site, never through a wrapper-function arg type. Mojo's ``Pointer``
needs an explicit origin parameter when used in a function signature; inlining
the ``external_call`` avoids that whole song and dance.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.io.file_descriptor import RawFileDescriptor
from std.ffi import c_int
from std.sys.info import CompilationTarget


# --- Constants --------------------------------------------------------------

comptime STDIN_FD: Int32 = 0
comptime STDOUT_FD: Int32 = 1
comptime STDERR_FD: Int32 = 2

comptime TCSANOW: Int32 = 0
comptime TCSADRAIN: Int32 = 1

comptime O_RDWR: Int32 = 2

# Signals — POSIX defines SIGTERM=15 and SIGKILL=9 across platforms.
comptime SIGTERM: Int32 = 15
comptime SIGKILL: Int32 = 9
# ``waitpid`` flag: don't block.
comptime WNOHANG: Int32 = 1

# Sizes for opaque ``posix_spawn`` data — Darwin uses ~72B, Linux glibc
# slightly more. 256B is a comfortable upper bound for both.
comptime POSIX_SPAWN_FILE_ACTIONS_SIZE: Int = 256
comptime POSIX_SPAWN_ATTR_SIZE: Int = 256


def tciflush_value() -> Int32:
    """Platform-specific value for ``TCIFLUSH`` (discard input queue).

    Linux defines TCIFLUSH=0; the BSDs (incl. Darwin) define TCIFLUSH=1.
    """
    comptime if CompilationTarget.is_macos():
        return 1
    else:
        return 0

# `struct termios` is at most ~72 bytes on the platforms we target; round up.
comptime TERMIOS_SIZE: Int = 128

# `struct winsize` = { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; } = 8B.
comptime WINSIZE_SIZE: Int = 8

# ``struct timespec { time_t tv_sec; long tv_nsec; }`` — 16 bytes on every
# 64-bit platform we target.
comptime TIMESPEC_SIZE: Int = 16


def clock_monotonic_id() -> Int32:
    """``CLOCK_MONOTONIC`` differs across platforms — Linux defines it
    as 1, Darwin as 6. Hardcoding the Linux value made every call to
    ``clock_gettime`` fail on macOS (returning 0 here, which broke
    every UI debounce that depended on the clock)."""
    comptime if CompilationTarget.is_macos():
        return 6
    else:
        return 1

# `struct pollfd` = { int fd; short events; short revents; } = 8B.
comptime POLLFD_SIZE: Int = 8
comptime POLLIN: Int16 = 0x0001


def tiocgwinsz() -> UInt:
    """Platform-specific ioctl request number for getting window size."""
    comptime if CompilationTarget.is_macos():
        return 0x40087468
    else:
        return 0x5413


def alloc_zero_buffer(n: Int) -> List[UInt8]:
    return List[UInt8](length=n, fill=0)


comptime DRAIN_OPEN = 0   # nothing more ready, or the cap was reached
comptime DRAIN_EOF = 1    # ``read`` returned 0: the other end closed
comptime DRAIN_ERROR = -1  # ``read`` failed


def drain_fd(
    fd: Int32, mut out: List[UInt8], cap: Int, chunk: Int = 4096,
) -> Tuple[Int, Int]:
    """Append what ``fd`` has ready to ``out`` without blocking, stopping
    once ``cap`` bytes have been read. Returns ``(bytes appended, how it
    ended)`` — a ``DRAIN_*`` code.

    The one non-blocking pipe drain: every per-frame reader used to carry
    its own copy of this loop, each allocating (and zeroing) its scratch
    buffer on every tick whether or not the fd had anything to read. This
    polls first, so an idle tick allocates nothing."""
    if fd < 0 or not poll_readable(fd, Int32(0)):
        return (0, DRAIN_OPEN)
    var total = 0
    while total < cap:
        var n = read_append(fd, out, chunk)
        if n == 0:
            return (total, DRAIN_EOF)
        if n < 0:
            return (total, DRAIN_ERROR)
        total += n
        if not poll_readable(fd, Int32(0)):
            break
    return (total, DRAIN_OPEN)


def drain_fd_string(fd: Int32, cap: Int = 65536) -> String:
    """``drain_fd`` into a fresh ``String`` — what a pipe pane / stderr
    reader wants per tick. Empty when nothing was ready."""
    var buffer = List[UInt8]()
    _ = drain_fd(fd, buffer, cap)
    return String(StringSpan(unsafe_from_utf8=Span(buffer)))


# --- Termios ----------------------------------------------------------------


def tcgetattr(fd: Int32, mut termios_buf: List[UInt8]) -> Int32:
    return external_call["tcgetattr", Int32](fd, termios_buf.unsafe_ptr())


def tcsetattr(fd: Int32, action: Int32, mut termios_buf: List[UInt8]) -> Int32:
    return external_call["tcsetattr", Int32](fd, action, termios_buf.unsafe_ptr())


def cfmakeraw(mut termios_buf: List[UInt8]):
    _ = external_call["cfmakeraw", Int32](termios_buf.unsafe_ptr())


def tcflush(fd: Int32, queue_selector: Int32) -> Int32:
    """Discard the queued input/output bytes on ``fd``.

    Use ``tciflush_value()`` for input-queue flush. Used at shutdown to
    drop in-flight mouse reports that arrived after we disabled mouse
    tracking but before we restore canonical mode + ECHO — without this
    they get echoed verbatim by the line discipline as ``^[[<…M``.
    """
    return external_call["tcflush", Int32](fd, queue_selector)


# --- Monotonic clock --------------------------------------------------------


def _clock_ms(clock_id: Int32) -> Int:
    """``clock_gettime(clock_id)`` in milliseconds, or 0 on failure."""
    var ts = alloc_zero_buffer(TIMESPEC_SIZE)
    var rc = external_call["clock_gettime", Int32](clock_id, ts.unsafe_ptr())
    if Int(rc) != 0:
        return 0
    var sec = Int(ts.unsafe_ptr().unsafe_bitcast[Int64]().unsafe_offset(0)[])
    var nsec = Int(ts.unsafe_ptr().unsafe_bitcast[Int64]().unsafe_offset(1)[])
    return sec * 1000 + nsec // 1_000_000


def monotonic_ms() -> Int:
    """Milliseconds from a monotonic source (``CLOCK_MONOTONIC``).

    The absolute value is unspecified — it's only meaningful as a
    difference between two readings — but the reading never goes
    backwards, which is what UI debouncing relies on. Returns ``0`` if
    the syscall fails (a clean fallback: callers comparing two readings
    just see "no time has passed" and behave as if firing immediately).
    """
    return _clock_ms(clock_monotonic_id())


def wall_clock_ms() -> Int:
    """Milliseconds since the Unix epoch (``CLOCK_REALTIME``).

    Unlike ``monotonic_ms``, the absolute value *is* meaningful and is
    comparable across process launches — that's what makes it usable as
    a persisted "last focused" timestamp for least-recently-used window
    eviction. ``CLOCK_REALTIME`` is ``0`` on both Linux and Darwin, so
    no per-platform id is needed. Returns ``0`` if the syscall fails;
    callers treat that as "epoch", i.e. the least-recently-used value.
    """
    return _clock_ms(Int32(0))


# --- I/O multiplexing -------------------------------------------------------


def poll_readable(fd: Int32, timeout_ms: Int32) -> Bool:
    """Return True if ``fd`` has data ready within ``timeout_ms``.

    We poll exactly one fd asking for POLLIN, so ``n > 0`` from poll already
    means "POLLIN is set on our fd" — we don't need to re-read revents (which
    would risk a use-after-free if Mojo drops ``poll_buffer`` between the syscall and
    the read).
    """
    var poll_buffer = alloc_zero_buffer(POLLFD_SIZE)
    # Layout: int fd (4B), short events (2B), short revents (2B).
    poll_buffer.unsafe_ptr().unsafe_bitcast[Int32]().unsafe_offset(0)[] = fd
    poll_buffer.unsafe_ptr().unsafe_bitcast[Int16]().unsafe_offset(2)[] = POLLIN
    poll_buffer.unsafe_ptr().unsafe_bitcast[Int16]().unsafe_offset(3)[] = Int16(0)
    var n = external_call["poll", Int32](poll_buffer.unsafe_ptr(), UInt(1), timeout_ms)
    return Int(n) > 0


def sleep_ms(ms: Int):
    """Sleep for ``ms`` milliseconds.

    Implemented as a ``poll`` over zero descriptors, which is the
    portable "just wait" syscall — ``nanosleep`` takes a ``struct
    timespec`` by pointer and would need another opaque-buffer dance,
    while ``poll`` is already fixed-arity and bound here.

    ``nfds = 0`` means the array is never dereferenced, but Mojo's
    ``Pointer`` is non-nullable, so we hand it a throwaway buffer rather
    than NULL.
    """
    if ms <= 0:
        return
    var unused = alloc_zero_buffer(POLLFD_SIZE)
    _ = external_call["poll", Int32](
        unused.unsafe_ptr(), UInt(0), Int32(ms),
    )


def reap_child(pid: Int32, budget_ms: Int = 50) -> Tuple[Bool, Int32]:
    """Reap ``pid`` without blocking indefinitely.

    Returns ``(reaped, status)``. The status is the raw ``waitpid(2)``
    status word — feed it to ``exit_code_from_status`` — and is only
    meaningful when ``reaped`` is True. It's returned rather than
    discarded because the reap *consumes* it: a caller that wants the
    exit code can't go back and ask again with a second ``waitpid``.

    A ``waitpid_nohang`` issued immediately after a ``kill`` essentially
    always reports nothing — the signal has been *delivered* but the
    child hasn't been scheduled to die yet — and a tight retry loop
    spins through its attempts in nanoseconds without ever giving it
    that chance. Every caller that got this wrong left one zombie per
    terminated child for the life of the process.

    So we poll with a short sleep between attempts, capped at
    ``budget_ms``. This runs on the UI thread, hence the cap: a wedged
    child costs a bounded stall and is then left to the shim's exit
    reaper rather than hanging the editor the way ``waitpid_blocking``
    would.
    """
    if pid <= 0:
        return (False, Int32(0))
    var waited = 0
    while True:
        var pair = waitpid_nohang(pid)
        if Int(pair[0]) != 0:
            return (True, pair[1])
        if waited >= budget_ms:
            return (False, Int32(0))
        sleep_ms(1)
        waited += 1


# --- Reading raw bytes ------------------------------------------------------


def read_into(fd: Int32, mut buffer: List[UInt8], count: Int) -> Int:
    """Read up to ``count`` bytes from ``fd`` into ``buffer``. Returns
    the byte count actually read, or -1 on error / 0 on EOF.

    Direct ``external_call["read", Int]`` — the libc ``read(2)``
    symbol. Earlier we routed this through ``RawFileDescriptor.read_bytes``
    on a hunch that the symbol collided with a Mojo stdlib
    registration (the way ``write`` does), but ``RawFileDescriptor.read_bytes``
    turns out to segfault on raw-mode TTY fds in this Mojo build,
    so we go straight to the syscall instead. The LSP / DAP message
    framers have used this path for thousands of pipe reads without
    issue.
    """
    return external_call["read", Int](fd, buffer.unsafe_ptr(), count)


def read_append(fd: Int32, mut buffer: List[UInt8], count: Int) -> Int:
    """Read up to ``count`` bytes from ``fd`` straight onto the end of
    ``buffer`` — into its spare capacity, no scratch buffer to zero and copy
    out of. Same return as ``read_into``; ``buffer`` grows only by what was
    read."""
    var old = len(buffer)
    buffer.resize(unsafe_uninit_length=old + count)
    var n = external_call["read", Int](
        fd, buffer.unsafe_ptr().unsafe_offset(old), count,
    )
    buffer.shrink(old + max(n, 0))
    return n


# --- Window size ------------------------------------------------------------


def query_winsize(fd: Int32) -> Tuple[Int, Int]:
    """``(cols, rows)`` for ``fd``, or ``(0, 0)`` if not a TTY.

    Note: ``ioctl(2)`` is variadic in C and Mojo's ``external_call`` doesn't
    model variadic ABI. On most Unixes this still works because the libc
    ``ioctl`` shim normalizes the calling convention before tail-calling the
    syscall stub, but if you see this returning ``(0, 0)`` for a real TTY
    that's the suspect.
    """
    if fd < 0:
        return (0, 0)
    var ws = alloc_zero_buffer(WINSIZE_SIZE)
    var rc = external_call["ioctl", Int32](fd, tiocgwinsz(), ws.unsafe_ptr())
    if Int(rc) != 0:
        return (0, 0)
    var p = ws.unsafe_ptr().unsafe_bitcast[UInt16]()
    var rows = Int(p.unsafe_offset(0)[])
    var cols = Int(p.unsafe_offset(1)[])
    return (cols, rows)


def get_window_size() -> Tuple[Int, Int]:
    """Find ``(cols, rows)`` by querying any TTY-attached file descriptor.

    Tries stdout, stderr, stdin, then opens ``/dev/tty`` directly. This matters
    because launchers like ``pixi run`` may pipe stdin even when stdout is the
    real terminal — falling back silently to (80, 24) would prevent us from
    ever noticing the real size or a subsequent resize.
    """
    var size = query_winsize(STDOUT_FD)
    if size[0] > 0 and size[1] > 0:
        return size
    size = query_winsize(STDERR_FD)
    if size[0] > 0 and size[1] > 0:
        return size
    size = query_winsize(STDIN_FD)
    if size[0] > 0 and size[1] > 0:
        return size
    var tty_path = String("/dev/tty\0")
    var tty_fd = external_call["open", Int32](tty_path.unsafe_ptr(), O_RDWR)
    if tty_fd >= 0:
        size = query_winsize(tty_fd)
        _ = external_call["close", Int32](tty_fd)
        if size[0] > 0 and size[1] > 0:
            return size
    return (80, 24)


def append_string_bytes(mut buffer: List[UInt8], text: StringSpan):
    """Copy the raw UTF-8 bytes of ``text`` onto the end of ``buffer``."""
    buffer.extend(text.as_bytes())


def write_buffer(fd: Int32, mut buffer: List[UInt8]):
    """Write ``buffer`` (a byte accumulator) to ``fd`` in one syscall."""
    if len(buffer) == 0:
        return
    var f = RawFileDescriptor(c_int(fd))
    f.write_bytes(Span(buffer))


def debug_log_path(name: String) -> String:
    """Where the debug and trace logs called ``name`` go: the user's own
    temp folder (``$TMPDIR``, private to the user on macOS), ``/tmp``
    without one. At a fixed name in the shared ``/tmp`` another user
    could put a link there first, and the log would write over whatever
    file of ours it pointed at."""
    var tmp = getenv_value(String("TMPDIR"))
    var n = tmp.byte_length()
    while n > 0 and tmp.as_bytes()[n - 1] == 0x2F:
        n -= 1
    if n == 0:
        return String("/tmp/") + name
    return String(tmp[byte = 0 : n]) + String("/") + name


def debug_log(msg: String):
    """Append ``msg`` plus a newline to ``turbokod_debug.log`` in
    ``debug_log_path``.

    Diagnostics-only and OFF by default: gated behind ``TURBOKOD_DEBUG``
    so the per-frame ``debug_log`` calls in the paint path don't fire an
    open/write/close syscall burst (and grow a multi-MB log) on every
    frame, which idles the CPU at several percent. Set ``TURBOKOD_DEBUG``
    to any non-empty value to enable. The unset path is a cheap ``getenv``
    that returns before any allocation or I/O.

    Diagnostics-only: opens fresh in O_APPEND mode each call so a
    ``tail -F`` of the log shows progress in real time even if the
    next Mojo line never runs (the file is closed before the call
    returns, so the kernel has already flushed the write).

    Open is wrapped via ``tk_debug_log_open`` (in the Rust shim)
    because Mojo's FFI rejects a second ``open`` binding with a
    different arity, and the rest of the codebase already declares
    the two-arg form."""
    if len(getenv_value(String("TURBOKOD_DEBUG")).as_bytes()) == 0:
        return
    var path = debug_log_path(String("turbokod_debug.log")) + String("\0")
    var fd = external_call["tk_debug_log_open", Int32](
        path.unsafe_ptr(),
    )
    if fd < 0:
        return
    var line = msg + String("\n")
    var bytes = line.as_bytes()
    _ = external_call["write", Int](
        fd, bytes.unsafe_ptr(), len(bytes),
    )
    _ = external_call["close", Int32](fd)


# --- Output -----------------------------------------------------------------


def write_string(fd: Int32, text: String):
    """Write ``text`` to ``fd`` via ``RawFileDescriptor.write_string``."""
    var f = RawFileDescriptor(c_int(fd))
    f.write_string(StringSpan(text))


# --- Path resolution --------------------------------------------------------


# --- Subprocess plumbing ---------------------------------------------------
# Used by ``lsp.mojo`` to spawn an LSP server with three pipes hooked onto
# its stdin/stdout/stderr. Everything here is non-variadic and reachable
# through ``external_call``; we deliberately avoid ``fork()`` because Mojo
# runtime state in the child between fork and execve is undefined.


def pipe_pair() raises -> Tuple[Int32, Int32]:
    """``pipe(int[2])`` → ``(read_fd, write_fd)``. Raises on failure."""
    var descriptors = alloc_zero_buffer(8)   # int[2] = 8 bytes
    var rc = external_call["pipe", Int32](descriptors.unsafe_ptr())
    if Int(rc) != 0:
        raise Error("pipe() failed")
    var p = descriptors.unsafe_ptr().unsafe_bitcast[Int32]()
    var r = p.unsafe_offset(0)[]
    var w = p.unsafe_offset(1)[]
    # Neither end may leak into children other than the one ``dup2`` hands
    # it to (``set_cloexec``).
    _ = set_cloexec(r)
    _ = set_cloexec(w)
    return (r, w)


def close_fd(fd: Int32) -> Int32:
    """Wrap ``close(2)`` so callers don't have to write external_call inline."""
    return external_call["close", Int32](fd)


def stdio_pipes() raises -> Tuple[
    Int32, Int32, Int32, Int32, Int32, Int32,
]:
    """Three pipe pairs for a child's stdin/stdout/stderr, all-or-nothing.

    Returns ``(stdin_r, stdin_w, stdout_r, stdout_w, stderr_r, stderr_w)``.
    If any of the three ``pipe`` calls fails, the ones already opened are
    closed before the error propagates — so a failure leaks nothing.

    That matters more than it looks: ``pipe`` fails on ``EMFILE``, i.e.
    precisely when the process is already out of descriptors, so the
    naive version leaked hardest exactly when descriptors were scarcest.
    """
    var a = pipe_pair()
    var b: Tuple[Int32, Int32]
    try:
        b = pipe_pair()
    except e:
        _ = close_fd(a[0]); _ = close_fd(a[1])
        raise e
    var c: Tuple[Int32, Int32]
    try:
        c = pipe_pair()
    except e:
        _ = close_fd(a[0]); _ = close_fd(a[1])
        _ = close_fd(b[0]); _ = close_fd(b[1])
        raise e
    return (a[0], a[1], b[0], b[1], c[0], c[1])


def set_nonblocking(fd: Int32) -> Bool:
    """Make ``fd`` non-blocking, preserving any other status flags.

    Routes through ``tk_set_nonblock`` in the Rust shim rather than
    calling ``fcntl`` directly. ``fcntl``'s third argument is variadic
    in C, and on Apple's ARM64 ABI variadic args go on the stack —
    Mojo's ``external_call`` declares a fixed-arity call and puts the
    third arg in a register, so the kernel reads garbage and silently
    leaves the fd in blocking mode. The fault surfaces later as a hang
    of the UI thread inside ``write(2)`` once the peer stops draining
    (LSP server overload was the original symptom). Calling from C
    side-steps the issue by emitting the correct vararg convention.

    Returns True on success.
    """
    var rc = external_call["tk_set_nonblock", Int32](fd)
    return Int(rc) == 1


def set_cloexec(fd: Int32) -> Bool:
    """Mark ``fd`` close-on-exec, so no spawned child inherits it.

    Every descriptor the parent keeps open needs it. Without it each child
    (language servers, shells, git) inherits the parent's ends of its
    siblings' pipes and other panes' pty masters, and a child can't see
    EOF on a pipe the parent closed while a later sibling still holds it.
    A child's own stdio survives: ``dup2`` onto 0/1/2 clears the flag.
    Routes through the shim for the same variadic-``fcntl`` reason as
    ``set_nonblocking``. Returns True on success.
    """
    return Int(external_call["tk_set_cloexec", Int32](fd)) == 1


def waitpid_blocking(pid: Int32) -> Int32:
    """Wait for ``pid`` and return the raw status int. Blocks. Use
    ``waitpid_nohang`` for a non-blocking poll."""
    var status = alloc_zero_buffer(4)
    _ = external_call["waitpid", Int32](pid, status.unsafe_ptr(), Int32(0))
    return status.unsafe_ptr().unsafe_bitcast[Int32]().unsafe_offset(0)[]


# --- TCP sockets ----------------------------------------------------------
# Used by debugpy's subprocess-attach flow: when the debuggee forks, debugpy
# emits a ``debugpyAttach`` event with a TCP host/port for the IDE to connect
# to so it can debug the child process. We don't run a server ourselves —
# we're always the connecting side — so the surface here is just enough to
# open one socket and feed its fd to the existing ``LspProcess`` framer.

comptime _AF_INET: Int32 = 2
comptime _SOCK_STREAM: Int32 = 1


def _parse_dotted_ipv4(host: String) -> Tuple[UInt32, Bool]:
    """Parse ``"127.0.0.1"`` into the network-byte-order ``in_addr`` value.

    Returns ``(addr_be, ok)``. We only ever target ``127.0.0.1`` from the
    debugpyAttach handler, so a hand-rolled parser is enough — pulling
    ``inet_pton`` in would mean another opaque-buffer ABI dance for one
    call site.
    """
    var bytes = host.as_bytes()
    var parts = List[Int]()
    var current = 0
    var have_digit = False
    for ref byte in bytes:
        if byte == 0x2E:    # '.'
            if not have_digit:
                return (UInt32(0), False)
            parts.append(current)
            current = 0
            have_digit = False
        elif byte >= 0x30 and byte <= 0x39:
            current = current * 10 + Int(byte - 0x30)
            if current > 255:
                return (UInt32(0), False)
            have_digit = True
        else:
            return (UInt32(0), False)
    if not have_digit:
        return (UInt32(0), False)
    parts.append(current)
    if len(parts) != 4:
        return (UInt32(0), False)
    # Network byte order is big-endian, and the bytes go in the order the
    # user wrote them: 127.0.0.1 → 0x7F 0x00 0x00 0x01 in memory.
    var be = (UInt32(parts[0]) << 24) | (UInt32(parts[1]) << 16) \
           | (UInt32(parts[2]) << 8) | UInt32(parts[3])
    # The kernel reads ``sin_addr`` as a big-endian 32-bit; on a
    # little-endian host, putting the dotted bytes in left-to-right order
    # in memory means storing the *byte-swapped* word.
    var swapped = ((be & 0xFF) << 24) | ((be & 0xFF00) << 8) \
                | ((be & 0xFF0000) >> 8) | ((be & 0xFF000000) >> 24)
    return (swapped, True)


def tcp_connect(host: String, port: Int) -> Int32:
    """Open a blocking TCP socket to ``host:port`` and return its fd, or
    ``-1`` on failure (any of: bad host literal, ``socket`` failed,
    ``connect`` failed). Caller is responsible for ``close``.

    The ``sockaddr_in`` layout differs subtly between Darwin and Linux:
    Darwin's prefixes the struct with a ``sin_len: u8`` byte, Linux drops
    it (uses 2 bytes for ``sin_family``). Both totals are 16 bytes; we
    pick the right layout at compile time.
    """
    var addr_pair = _parse_dotted_ipv4(host)
    if not addr_pair[1]:
        return Int32(-1)
    var fd = external_call["socket", Int32](_AF_INET, _SOCK_STREAM, Int32(0))
    if fd < 0:
        return Int32(-1)
    var sa = alloc_zero_buffer(16)
    # Port in network byte order (big-endian) regardless of host.
    var port_be = ((Int(port) & 0xFF) << 8) | ((Int(port) >> 8) & 0xFF)
    var address = sa.unsafe_ptr()
    comptime if CompilationTarget.is_macos():
        # sin_len, sin_family, sin_port (BE), sin_addr (BE), sin_zero[8]
        address.unsafe_offset(0)[] = UInt8(16)
        address.unsafe_offset(1)[] = UInt8(_AF_INET)
        address.unsafe_bitcast[UInt16]().unsafe_offset(1)[] = UInt16(port_be)
        address.unsafe_bitcast[UInt32]().unsafe_offset(1)[] = addr_pair[0]
    else:
        # sin_family (16-bit), sin_port (BE), sin_addr (BE), sin_zero[8]
        address.unsafe_bitcast[UInt16]().unsafe_offset(0)[] = UInt16(_AF_INET)
        address.unsafe_bitcast[UInt16]().unsafe_offset(1)[] = UInt16(port_be)
        address.unsafe_bitcast[UInt32]().unsafe_offset(1)[] = addr_pair[0]
    var rc = external_call["connect", Int32](fd, address, UInt32(16))
    if Int(rc) != 0:
        _ = close_fd(fd)
        return Int32(-1)
    return fd


def waitpid_nohang(pid: Int32) -> Tuple[Int32, Int32]:
    """``waitpid(pid, &status, WNOHANG)``. Returns ``(rc, status)`` —
    rc is 0 if the child hasn't exited, ``pid`` if it has, ``-1`` on error.
    """
    var status = alloc_zero_buffer(4)
    var rc = external_call["waitpid", Int32](pid, status.unsafe_ptr(), WNOHANG)
    return (rc, status.unsafe_ptr().unsafe_bitcast[Int32]().unsafe_offset(0)[])


def poll_exit(pid: Int32) -> Optional[Int32]:
    """``pid``'s raw ``waitpid(2)`` status once it has exited — reaped and
    dropped from the kill-on-parent-death registry — or empty while it still
    runs. Non-blocking, for a per-frame tick: polling across ticks gives the
    child time to die, unlike a retry right after ``kill`` (``reap_child``)."""
    if pid <= 0:
        return None
    var pair = waitpid_nohang(pid)
    if Int(pair[0]) != Int(pid):
        return None
    untrack_child(pid)
    return pair[1]


def exit_code_from_status(status: Int) -> Int:
    """Decode a ``waitpid(2)`` status into a presentable exit code.

    Returns the normal ``WEXITSTATUS`` (``(status >> 8) & 0xFF``) for a child
    that exited, but ``128 + signal`` for one killed by a signal — otherwise a
    crashed / SIGTERM'd child computes 0 and is misreported as a clean exit."""
    var sig = status & 0x7F
    if sig != 0:
        return 128 + sig
    return (status >> 8) & 0xFF


def kill_pid(pid: Int32, sig: Int32) -> Int32:
    """``kill(pid, sig)`` — signal-delivery only, doesn't reap. Caller is
    responsible for the subsequent ``waitpid``."""
    return external_call["kill", Int32](pid, sig)


def track_child(pid: Int32):
    """Register ``pid`` with the process-shim child registry so it
    receives SIGTERM if the parent dies on SIGHUP / SIGTERM / clean
    exit. Idempotent and safe to call with any PID — no-ops on
    ``pid <= 0``. Pair with ``untrack_child`` after a successful reap.
    Implementation lives in the Rust shim (``app/turbokod-shim``)."""
    if Int(pid) <= 0:
        return
    _ = external_call["tk_track_child_add", Int32](pid)


def untrack_child(pid: Int32):
    """Drop ``pid`` from the kill-on-parent-death registry. Call
    after a successful ``waitpid`` so the PID isn't re-signaled at
    shutdown (potentially hitting an unrelated process that recycled
    the same number). Idempotent."""
    if Int(pid) <= 0:
        return
    _ = external_call["tk_track_child_remove", Int32](pid)


# ``posix_spawn`` family. The opaque ``file_actions`` and ``attr`` buffers
# are sized via the ``*_SIZE`` constants above; the actual struct layouts
# are platform-private. We never inspect them — only pass pointers to the
# libc helpers.


def posix_spawn_file_actions_init(mut buffer: List[UInt8]) -> Int32:
    return external_call["posix_spawn_file_actions_init", Int32](
        buffer.unsafe_ptr(),
    )


def posix_spawn_file_actions_destroy(mut buffer: List[UInt8]) -> Int32:
    return external_call["posix_spawn_file_actions_destroy", Int32](
        buffer.unsafe_ptr(),
    )


def posix_spawn_file_actions_addclose(mut buffer: List[UInt8], fd: Int32) -> Int32:
    return external_call["posix_spawn_file_actions_addclose", Int32](
        buffer.unsafe_ptr(), fd,
    )


def posix_spawn_file_actions_adddup2(
    mut buffer: List[UInt8], old_fd: Int32, new_fd: Int32,
) -> Int32:
    return external_call["posix_spawn_file_actions_adddup2", Int32](
        buffer.unsafe_ptr(), old_fd, new_fd,
    )


def posix_spawnattr_init(mut buffer: List[UInt8]) -> Int32:
    return external_call["posix_spawnattr_init", Int32](buffer.unsafe_ptr())


def posix_spawnattr_destroy(mut buffer: List[UInt8]) -> Int32:
    return external_call["posix_spawnattr_destroy", Int32](buffer.unsafe_ptr())


def posix_spawnattr_setflags(mut buffer: List[UInt8], flags: Int16) -> Int32:
    """``int posix_spawnattr_setflags(posix_spawnattr_t *, short)``.

    The flags argument is a ``short`` in the C ABI, so we pass it as
    Int16; the calling convention promotes it to register width.
    """
    return external_call["posix_spawnattr_setflags", Int32](
        buffer.unsafe_ptr(), flags,
    )


def posix_spawn_setsid_flag() -> Int16:
    """``POSIX_SPAWN_SETSID`` value: macOS = 0x0400, Linux glibc = 0x80.

    When this flag is set in the spawn attributes, the new process
    starts in its own session (equivalent to ``setsid()`` between
    fork and exec). It loses the parent's controlling terminal,
    so it cannot call ``tcsetpgrp()`` on ``/dev/tty`` to steal
    foreground status — which would cause the parent to receive
    SIGTTIN on the next read of stdin and silently suspend.
    Required on macOS 12+ / glibc 2.26+.
    """
    comptime if CompilationTarget.is_macos():
        return 0x0400
    else:
        return 0x80


def posix_spawnp_call(
    mut argv_buf: List[UInt8],
    mut environment_pointers: List[UInt8],
    mut file_actions: List[UInt8],
    program: String,
) raises -> Int32:
    """Wraps ``posix_spawnp(&pid, file, file_actions, &attr, argv, envp)``.

    ``argv_buf`` / ``environment_pointers`` already hold the contiguous NULL-terminated
    pointer arrays. We always pass a properly-initialized (default) attr
    buffer rather than NULL — Mojo's external_call doesn't have a clean
    way to pass NULL for the 4th argument, and a default-init attr has
    the same effect on every platform we target.
    Returns the child PID. Raises on spawn failure.
    """
    var pid_buf = alloc_zero_buffer(4)
    var c_program = program + String("\0")
    var attr = alloc_zero_buffer(POSIX_SPAWN_ATTR_SIZE)
    if Int(posix_spawnattr_init(attr)) != 0:
        raise Error("posix_spawnattr_init failed")
    # Run the child in its own session so it can't manipulate the
    # parent's controlling TTY. Without this, debugpy (or the
    # Python program it's debugging) can call ``tcsetpgrp()`` on
    # ``/dev/tty``, claim foreground status, and trigger SIGTTIN
    # on the parent's next stdin read — which appears to the user
    # as a silent crash on the first keypress after a breakpoint.
    _ = posix_spawnattr_setflags(attr, posix_spawn_setsid_flag())
    var rc = external_call["posix_spawnp", Int32](
        pid_buf.unsafe_ptr(),
        c_program.unsafe_ptr(),
        file_actions.unsafe_ptr(),
        attr.unsafe_ptr(),
        argv_buf.unsafe_ptr(),
        environment_pointers.unsafe_ptr(),
    )
    _ = posix_spawnattr_destroy(attr)
    if Int(rc) != 0:
        raise Error("posix_spawnp failed")
    return pid_buf.unsafe_ptr().unsafe_bitcast[Int32]().unsafe_offset(0)[]


def getenv_value(name: String) -> String:
    """Read ``name`` from the parent's environment, or "" when unset.

    Mojo's ``external_call`` can't easily return a typed C pointer, so we
    receive ``getenv`` 's char* as a raw address (``Int``), measure its
    length with ``strlen``, and copy the bytes through ``memcpy`` into a
    Mojo-owned buffer.
    """
    var c_name = name + String("\0")
    var addr = external_call["getenv", Int](c_name.unsafe_ptr())
    if addr == 0:
        return String("")
    var n = external_call["strlen", Int](addr)
    if n <= 0:
        return String("")
    var out = alloc_zero_buffer(n)
    _ = external_call["memcpy", Int](out.unsafe_ptr(), addr, n)
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=n)))


def which(name: String) -> String:
    """Locate ``name`` on ``$PATH`` and return its absolute path, or "".

    Walks ``PATH`` left-to-right, joins each entry with ``name``, and
    checks that it exists via ``access(F_OK)`` (existence only: no
    executable bit is tested, ``posix_spawnp`` fails later if it isn't
    one). We
    don't shell out to ``which``: that would be a circular dependency
    when we're trying to discover whether a binary exists at all.
    """
    if len(name.as_bytes()) == 0:
        return String("")
    # If the name already contains a slash, it's a path — accept verbatim.
    var name_bytes = name.as_bytes()
    for ref byte in name_bytes:
        if byte == 0x2F:
            return name
    var path_var = getenv_value(String("PATH"))
    var path_var_bytes = path_var.as_bytes()
    var start = 0
    var offset = 0
    while offset <= len(path_var_bytes):
        if offset == len(path_var_bytes) or path_var_bytes[offset] == 0x3A:
            if offset > start:
                var entry = String(StringSpan(unsafe_from_utf8=path_var_bytes[start:offset]))
                var candidate = entry + String("/") + name
                var c_path = candidate + String("\0")
                # F_OK = 0 — just check existence; let posix_spawnp fail
                # later if it's not actually executable. Most binaries
                # users care about (rg, pyright, pylsp) are flagged +x.
                var rc = external_call["access", Int32](
                    c_path.unsafe_ptr(), Int32(0),
                )
                if Int(rc) == 0:
                    return candidate
            start = offset + 1
        offset += 1
    return String("")


def setenv_value(name: String, value: String) -> Int32:
    """Set ``name`` to ``value`` in our own process environment, overwriting
    any existing value. Wraps ``setenv(3)`` with overwrite=1 so the caller
    doesn't have to spell out the flag at every call site. Returns 0 on
    success, non-zero on failure (typically ENOMEM)."""
    var c_name = name + String("\0")
    var c_value = value + String("\0")
    return external_call["setenv", Int32](
        c_name.unsafe_ptr(), c_value.unsafe_ptr(), Int32(1),
    )


def _path_has_entry(path: String, entry: String) -> Bool:
    """Is ``entry`` already a colon-separated component of ``path``?"""
    var path_bytes = path.as_bytes()
    var entry_bytes = entry.as_bytes()
    if len(entry_bytes) == 0 or len(path_bytes) == 0:
        return False
    var start = 0
    var offset = 0
    while offset <= len(path_bytes):
        if offset == len(path_bytes) or path_bytes[offset] == 0x3A:
            if offset - start == len(entry_bytes):
                var matched = True
                for byte_offset in range(len(entry_bytes)):
                    if path_bytes[start + byte_offset] != entry_bytes[byte_offset]:
                        matched = False
                        break
                if matched:
                    return True
            start = offset + 1
        offset += 1
    return False


def _path_exists(path: String) -> Bool:
    """``access(path, F_OK)`` — true when the entry exists. Cheap pre-check
    so we don't add nonexistent dirs to ``$PATH`` (every later ``which``
    call would then stat a path it'll never find)."""
    var c = path + String("\0")
    return Int(external_call["access", Int32](c.unsafe_ptr(), Int32(0))) == 0


def prepend_user_bin_dirs_to_path() -> Int:
    """Prepend the well-known per-user bin directories to ``$PATH``.

    Each entry is included only when it exists on disk and isn't
    already on ``PATH`` — so this is idempotent and safe to call from
    any launch context. Returns the number of dirs added.

    The covered set is the union of what a typical macOS dev shell
    sources via ``.zshenv`` / ``.zprofile`` / ``.zshrc``: pip-user /
    uv-tool (``~/.local/bin``), rustup (``~/.cargo/bin``), pixi
    (``~/.pixi/bin``), pyenv (``~/.pyenv/shims``, ``~/.pyenv/bin``),
    and Homebrew on Apple Silicon (``/opt/homebrew/{bin,sbin}``). This
    is the fast, no-subprocess half of the GUI-launch recovery: see
    ``recover_user_path_for_gui_launch`` for the login-shell override
    that catches anything custom the user added in their rc files.
    """
    var home = getenv_value(String("HOME"))
    if len(home.as_bytes()) == 0:
        return 0
    var dirs = List[String]()
    dirs.append(home + String("/.local/bin"))
    dirs.append(home + String("/.cargo/bin"))
    dirs.append(home + String("/.pixi/bin"))
    dirs.append(home + String("/.pyenv/shims"))
    dirs.append(home + String("/.pyenv/bin"))
    dirs.append(String("/opt/homebrew/bin"))
    dirs.append(String("/opt/homebrew/sbin"))
    dirs.append(String("/usr/local/bin"))

    var path = getenv_value(String("PATH"))
    var prefix = String("")
    var added = 0
    for ref dir in dirs:
        if not _path_exists(dir):
            continue
        if _path_has_entry(path, dir):
            continue
        if len(prefix.as_bytes()) > 0:
            prefix += String(":")
        prefix += dir
        added += 1
    if added == 0:
        return 0
    var new_path: String
    if len(path.as_bytes()) > 0:
        new_path = prefix + String(":") + path
    else:
        new_path = prefix
    _ = setenv_value(String("PATH"), new_path)
    return added


def recover_login_shell_path() -> Bool:
    """Replace ``$PATH`` with the user's interactive login-shell ``PATH``.

    Runs ``$SHELL -l -i -c /usr/bin/env`` via the Rust shim (which uses
    raw ``fork``/``exec`` + a 3-second timeout to stay safe from rc
    files that block on stdin), parses the ``PATH=`` line, and ``setenv``s
    it. Returns True on success, False if the shim returned an error
    (no SHELL, timeout, no ``PATH=`` line, or output too long).

    This is the slow but-accurate half of GUI-launch recovery — paired
    with ``prepend_user_bin_dirs_to_path`` to make sure the well-known
    dirs end up on ``PATH`` even when the shell recovery comes back empty.
    """
    var cap = 8192
    var buffer = alloc_zero_buffer(cap)
    var n = Int(external_call["tk_login_shell_path", Int32](
        buffer.unsafe_ptr(), Int32(cap),
    ))
    if n <= 0:
        return False
    var path = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n)))
    _ = setenv_value(String("PATH"), path)
    return True


def recover_user_path_for_gui_launch():
    """Repair ``$PATH`` after a macOS Dock / launchd launch.

    Order is deliberate: shell recovery first (gives us the user's full
    interactive PATH if it succeeds), then the hardcoded prepend
    (idempotently fills in any well-known dirs the shell didn't print
    — and acts as a fallback when shell recovery times out / fails).
    Both steps are safe to run from a terminal launch too: shell
    recovery just re-derives the same PATH the terminal already gave
    us, and the prepend is a no-op when every dir is already present.
    """
    _ = recover_login_shell_path()
    _ = prepend_user_bin_dirs_to_path()


# Process-local "did we already run the slow login-shell recovery?" marker.
# Mojo has no module-level mutable globals, so we stash it in our own
# environment via setenv — cheap, persists across calls in the same process,
# and the leading underscore keeps it out of the LSP allowlisted-envp builder
# so children never see this bookkeeping. The name is duplicated nowhere else:
# this module owns the recovery, so it owns the guard.
comptime _PATH_RECOVERY_MARKER = String("__TURBOKOD_PATH_RECOVERED")


def recover_path_deferred_once():
    """Run the *slow* login-shell PATH recovery at most once per process.

    Split out from startup so the ~100 ms ``$SHELL -l -i`` subprocess
    never blocks the first frame: the native frontend prepends the
    well-known bin dirs synchronously (cheap, covers LSP servers in
    standard locations), then schedules this off the first runloop turn
    to catch any custom PATH entries the user's rc files add. Idempotent
    via the setenv marker, so repeated callers don't re-spawn the shell.
    """
    var marker = getenv_value(_PATH_RECOVERY_MARKER)
    if len(marker.as_bytes()) > 0:
        return
    recover_user_path_for_gui_launch()
    _ = setenv_value(_PATH_RECOVERY_MARKER, String("1"))


def getcwd_path() -> String:
    """Return the process's current working directory, or "" on error.

    Uses ``getcwd(3)`` with a 4096-byte buffer (Linux PATH_MAX). Returns
    the empty string if libc reports failure rather than raising — the
    typical caller wants a no-op fallback, not an exception.
    """
    var buffer = alloc_zero_buffer(4096)
    var rc = external_call["getcwd", Int](buffer.unsafe_ptr(), 4096)
    if rc == 0:
        return String("")
    var n = 0
    while n < 4096 and buffer[n] != 0:
        n += 1
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n)))


def chdir_path(path: String) -> Int32:
    """Wrap ``chdir(2)``. Returns 0 on success, non-zero on failure.

    Caller is responsible for restoring the previous directory if it
    matters (we keep this layered so the spawn site can do
    save → chdir → spawn → restore atomically on the main thread)."""
    var c_path = path + String("\0")
    return external_call["chdir", Int32](c_path.unsafe_ptr())


def realpath_or_self(path: String) -> String:
    """``realpath(path)``, or ``path`` itself when it can't be resolved (it
    doesn't exist yet, or a component is unreadable)."""
    var resolved = realpath(path)
    return resolved if len(resolved.as_bytes()) > 0 else path


def realpath(path: String) -> String:
    """Return the canonical absolute form of ``path``, or empty on error.

    Uses ``realpath(3)`` with a 4096-byte resolved-path buffer (PATH_MAX is
    1024 on Darwin and 4096 on Linux; we pick the larger to be safe). The
    libc function returns NULL when the path doesn't exist or can't be
    resolved; we return ``""`` so the caller can fall back to the input.
    """
    var c_path = path + String("\0")
    var resolved = alloc_zero_buffer(4096)
    # Return type as Int: 0 means NULL, anything else means the buffer was
    # filled with a NUL-terminated absolute path.
    var rc = external_call["realpath", Int](
        c_path.unsafe_ptr(), resolved.unsafe_ptr()
    )
    if rc == 0:
        return String("")
    var n = 0
    while n < 4096 and resolved[n] != 0:
        n += 1
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=resolved.unsafe_ptr(), length=n)))


# --- Cursor-position size query ---------------------------------------------


def query_size_via_cursor(fd_in: Int32, fd_out: Int32, timeout_ms: Int32 = 500) -> Tuple[Int, Int]:
    """Send ``DECSC`` ``CSI 9999;9999 H`` ``CSI 6 n`` ``DECRC`` and parse the reply.

    The DEC Save/Restore Cursor pair (``ESC 7`` / ``ESC 8``) brackets the
    movement so the caller's cursor position is preserved — without that,
    the first call from a non-alt-screen context would overwrite whatever
    text the terminal already had at row 1.

    Caller must already have ``fd_in`` in raw, no-echo mode (otherwise the
    response will be processed by the line discipline and we won't see it).
    Returns ``(0, 0)`` if the terminal doesn't reply within ``timeout_ms``.
    """
    write_string(fd_out, String("\x1b7\x1b[9999;9999H\x1b[6n"))
    if not poll_readable(fd_in, timeout_ms):
        write_string(fd_out, String("\x1b8"))
        return (0, 0)
    var buffer = alloc_zero_buffer(64)
    var n = read_into(fd_in, buffer, 64)
    write_string(fd_out, String("\x1b8"))
    if n <= 0:
        return (0, 0)
    # Find the `R` terminator and walk back through `<digits>;<digits>`.
    var end = -1
    for offset in range(n):
        if buffer[offset] == 0x52:  # 'R'
            end = offset
            break
    if end < 4:
        return (0, 0)
    var offset = end - 1
    var col = 0
    var place = 1
    while offset >= 0 and buffer[offset] >= 0x30 and buffer[offset] <= 0x39:
        col += (Int(buffer[offset]) - 0x30) * place
        place *= 10
        offset -= 1
    if offset < 0 or buffer[offset] != 0x3B:  # ';'
        return (0, 0)
    offset -= 1
    var row = 0
    place = 1
    while offset >= 0 and buffer[offset] >= 0x30 and buffer[offset] <= 0x39:
        row += (Int(buffer[offset]) - 0x30) * place
        place *= 10
        offset -= 1
    if col <= 0 or row <= 0:
        return (0, 0)
    return (col, row)


def strip_macos_malloc_debug_env():
    """Remove the macOS malloc-debug env vars from our environment.

    Defensive: if our process was started with ``MallocScribble=1`` (or
    its siblings) set in the environment, ``popen`` would fork
    ``/bin/sh -c …`` and the shell's *own* libsystem_malloc would read
    the var at process init and print "MallocScribble: enabling
    scribbling to detect mods to free blocks" on stderr — landing on
    the TTY behind our raw-mode UI and corrupting the visible display.

    Doing this in the parent right before ``popen`` works because our
    own libmalloc initialized at our dyld load time and won't re-check
    the var — anything that depended on scribbling for *us* stays
    active. The Rust pty shim does the equivalent for pty-spawned
    shells; this is the same fix for the popen path.
    """
    var s = String("MallocScribble\0")
    var ps = String("MallocPreScribble\0")
    var ge = String("MallocGuardEdges\0")
    _ = external_call["unsetenv", Int32](s.unsafe_ptr())
    _ = external_call["unsetenv", Int32](ps.unsafe_ptr())
    _ = external_call["unsetenv", Int32](ge.unsafe_ptr())


def user_config_path(sub: String = String("")) -> String:
    """``~/.config/turbokod`` (or ``~/.config/turbokod/<sub>``); empty when
    ``$HOME`` is unset — sandboxed processes — which callers read as "no
    per-user files available"."""
    var home = getenv_value(String("HOME"))
    if len(home.as_bytes()) == 0:
        return String("")
    var dir = home + String("/.config/turbokod")
    if len(sub.as_bytes()) == 0:
        return dir
    return dir + String("/") + sub
