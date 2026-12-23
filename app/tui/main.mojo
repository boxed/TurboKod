"""Terminal frontend (``tk-tui``), driven over the dylib's C ABI.

This is the terminal counterpart to the Swift host (``app/swift/TurboKod.swift``).
Both are thin frontends over the same Mojo core compiled into
``libturbokod.dylib``; neither compiles the core in. Where the Swift host
rasterizes the cell grid with Core Text and feeds AppKit events, this host
renders the grid as ANSI (reusing ``Terminal``'s diff-``present``) and feeds
terminal escape-sequence input — but it reaches the ``Desktop`` *only* through
the C ABI in ``native_api.mojo`` (the ``tk_desktop_*`` functions), exactly like
Swift does.

Why over the C ABI instead of importing ``Desktop`` directly: a binary that
imported the core would statically compile ~4.6 MB of it, and the .app bundle
would then carry the core twice (once here, once in the dylib the Swift host
loads). By linking the single bundled ``libturbokod.dylib`` and calling its C
ABI, this binary stays tiny and shares one copy of the core.

Imports are kept to the light, frontend-side modules only (``app``,
``colors``, ``events``, ``file_dialog``, ``file_io``, ``geometry``,
``host_abi``, ``posix``, ``string_utils`` — none of which pull in
``desktop``/``editor``/``highlight``). The heavy core is behind the dylib;
``host_abi`` holds the wire format (action codes, cell packing) both sides
share.

The per-frame contract mirrors the Swift host: ``tk_desktop_tick`` (which does
external-file reload, menu-visibility, file-tree opens, and LSP/DAP/autosave
ticks *inside* the core), then ``tk_desktop_layout`` to pull the packed cell
grid, then feed input via ``tk_desktop_key`` / ``tk_desktop_mouse`` /
``tk_desktop_mod_key`` / ``tk_desktop_paste_clipboard_text``.
The only frontend-side UI is the in-grid ``FileDialog`` for Open / Quick Open /
Open Project (the Swift host uses a native ``NSOpenPanel`` for the same).
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.sys import argv

from turbokod.app import Application
from turbokod.colors import Attr, BLACK, LIGHT_GRAY
from turbokod.events import (
    EVENT_FOCUS_IN, EVENT_FOCUS_OUT, EVENT_KEY, EVENT_MOUSE, EVENT_MOD_KEY,
    EVENT_OPEN_PATH, EVENT_PASTE, EVENT_RESIZE,
)
from turbokod.file_dialog import FileDialog
from turbokod.host_abi import (
    ACT_OPEN_FILE, ACT_OPEN_PROJECT, ACT_QUICK_OPEN, ACT_QUIT, CELL_WORDS,
    shape_name, unpack_into,
)
from turbokod.file_io import parent_path, stat_file
from turbokod.geometry import Point, Rect
from turbokod.string_utils import display_columns, split_open_arg
from turbokod.posix import (
    chdir_path, getcwd_path, monotonic_ms, realpath, sleep_ms,
)




# Teardown pacing (see ``_shutdown_with_notice``). Servers almost always
# answer ``shutdown`` well inside the quiet window, so quitting stays
# instant and silent; the notice only appears when the wait is long enough
# that the user would otherwise wonder what happened.
comptime _QUIET_CLOSE_MS = 150
comptime _CLOSE_GIVE_UP_MS = 2000


# ---------------------------------------------------------------------------
# C ABI wrappers. These resolve against the bundled ``libturbokod.dylib`` at
# link time (``-L .build -lturbokod``); the symbols are the C-named ``@export``
# functions in ``native_api.mojo``. Strings cross the boundary as (ptr, len).
# ---------------------------------------------------------------------------
def _tk_new() -> Int:
    return external_call["tk_desktop_new", Int]()


def _tk_free(handle: Int):
    external_call["tk_desktop_free", NoneType](handle)


def _tk_begin_close(handle: Int):
    external_call["tk_desktop_begin_close", NoneType](handle)


def _tk_close_poll(handle: Int) -> Int:
    return external_call["tk_desktop_close_poll", Int](handle)


def _tk_recover_user_shell_path():
    external_call["tk_recover_user_shell_path", NoneType]()


def _tk_busy(handle: Int) -> Bool:
    return external_call["tk_desktop_busy", Int32](handle) != 0


def _tk_tick(handle: Int, cols: Int, rows: Int):
    external_call["tk_desktop_tick", NoneType](handle, cols, rows)


def _tk_layout(handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int) -> Int:
    return external_call["tk_desktop_layout", Int](handle, cols, rows, out_ptr, cap)


def _tk_theme_version(handle: Int) -> Int:
    return external_call["tk_theme_version", Int](handle)


def _tk_theme_palette(handle: Int, out_ptr: Int, cap: Int) -> Int:
    return external_call["tk_theme_palette", Int](handle, out_ptr, cap)


def _tk_key(handle: Int, key: UInt32, mods: UInt8, cols: Int, rows: Int) -> Int32:
    return external_call["tk_desktop_key", Int32](handle, key, mods, cols, rows)


def _tk_mod_key(handle: Int, mod_id: UInt32, pressed: UInt8) -> Int32:
    return external_call["tk_desktop_mod_key", Int32](handle, mod_id, pressed)


def _tk_mouse(
    handle: Int, x: Int, y: Int, button: UInt8, pressed: UInt8, motion: UInt8,
    mods: UInt8, cols: Int, rows: Int, click_count: UInt8,
) -> Int32:
    return external_call["tk_desktop_mouse", Int32](
        handle, x, y, button, pressed, motion, mods, cols, rows, click_count,
    )


def _tk_focus(handle: Int, on: Bool, cols: Int, rows: Int):
    external_call["tk_desktop_focus", NoneType](
        handle, 1 if on else 0, cols, rows,
    )


def _tk_take_attention(handle: Int) -> Int:
    return Int(external_call["tk_desktop_take_attention", Int32](handle))


def _tk_attention_seen(handle: Int, flash: Bool):
    external_call["tk_desktop_attention_seen", NoneType](handle, 1 if flash else 0)


def _tk_paste(handle: Int, ptr: Int, n: Int) -> Int32:
    return external_call["tk_desktop_paste_clipboard_text", Int32](handle, ptr, n)


def _tk_open_file(handle: Int, ptr: Int, n: Int, cols: Int, rows: Int):
    external_call["tk_desktop_open_file", NoneType](handle, ptr, n, cols, rows)


def _tk_open_project(handle: Int, ptr: Int, n: Int):
    external_call["tk_desktop_open_project", NoneType](handle, ptr, n)


def _tk_open_file_at(
    handle: Int, ptr: Int, n: Int, line: Int, character: Int, cols: Int, rows: Int,
):
    external_call["tk_desktop_open_file_at", NoneType](
        handle, ptr, n, line, character, cols, rows,
    )


def _tk_pointer_shape(handle: Int, x: Int, y: Int, cols: Int, rows: Int) -> Int32:
    return external_call["tk_desktop_pointer_shape", Int32](handle, x, y, cols, rows)


def _tk_task_registry_new() -> Int:
    return external_call["tk_task_registry_new", Int]()


def _tk_set_task_registry(handle: Int, reg: Int):
    external_call["tk_desktop_set_task_registry", NoneType](handle, reg)


def _read_text(fn_name: StaticString, a: Int) -> String:
    """Call a ``(handle, out_ptr, cap) -> bytes`` text getter."""
    var buffer = List[UInt8]()
    for _ in range(4096):
        buffer.append(0)
    var n: Int
    if fn_name == "tk_task_registry_take":
        n = external_call["tk_task_registry_take", Int](
            a, Int(buffer.unsafe_ptr()), len(buffer),
        )
    else:
        n = external_call["tk_desktop_project", Int](
            a, Int(buffer.unsafe_ptr()), len(buffer),
        )
    if n <= 0 or n > len(buffer):
        return String("")
    return String(StringSpan(unsafe_from_utf8=buffer[:n]))


@fieldwise_init
struct _Desks(Movable):
    """The Desktops this terminal holds: one per task (docs/tasks.md), of
    which ``shown_index`` is on screen. The others keep ticking, so their Claude
    sessions keep pinging, and go on the bell. ``closing`` are winding
    their language servers down (``tk_desktop_close_poll``)."""

    var handles: List[Int]
    var shown_index: Int
    var registry: Int
    var closing: List[Int]

    def shown_handle(self) -> Int:
        return self.handles[self.shown_index]

    def find(self, path: String) -> Int:
        for handle_index in range(len(self.handles)):
            if _read_text("tk_desktop_project", self.handles[handle_index]) == path:
                return handle_index
        return -1


def _drain_task_requests(mut desks: _Desks, focused: Bool, cols: Int, rows: Int):
    """Act on what the Desktops asked of the host: show a task (its own
    Desktop, made if need be) or close one being removed."""
    while True:
        var request = _read_text("tk_task_registry_take", desks.registry)
        if request.byte_length() == 0:
            return
        var nl = request.find("\n").or_else(-1)
        if nl < 0:
            continue
        var op = String(StringSpan(unsafe_from_utf8=request.as_bytes()[:nl]))
        var path = String(StringSpan(unsafe_from_utf8=request.as_bytes()[nl + 1:]))
        var desk_index = desks.find(path)
        if op == String("show"):
            if desk_index < 0:
                var h = _tk_new()
                if h == 0:
                    continue
                _tk_set_task_registry(h, desks.registry)
                _tk_open_project(h, Int(path.unsafe_ptr()), len(path.as_bytes()))
                desks.handles.append(h)
                desk_index = len(desks.handles) - 1
            if desk_index != desks.shown_index:
                _tk_focus(desks.shown_handle(), False, cols, rows)
                desks.shown_index = desk_index
                _tk_focus(desks.shown_handle(), focused, cols, rows)
                if focused:
                    _tk_attention_seen(desks.shown_handle(), True)
        elif op == String("close") and desk_index >= 0 and desk_index != desks.shown_index:
            var h = desks.handles.pop(desk_index)
            if desk_index < desks.shown_index:
                desks.shown_index -= 1
            _tk_begin_close(h)
            desks.closing.append(h)


def _abspath(path: String) -> String:
    """Resolve ``path`` to an absolute path. Uses ``realpath`` when it exists;
    for a not-yet-created file (``realpath`` fails) fall back to joining the
    process cwd so a relative new-file arg survives the later chdir to the
    bundle's Resources dir."""
    var real = realpath(path)
    if real.byte_length() > 0:
        return real
    if path.byte_length() > 0 and path.as_bytes()[0] == 0x2F:  # already '/'
        return path
    var cwd = getcwd_path()
    if cwd.byte_length() == 0:
        return path
    return cwd + String("/") + path


def _exe_path() -> String:
    """This binary's own path via ``_NSGetExecutablePath`` (macOS)."""
    var buffer = List[UInt8]()
    for _ in range(4096):
        buffer.append(0)
    var size_buffer = List[UInt32]()
    size_buffer.append(UInt32(4096))
    var rc = external_call["_NSGetExecutablePath", Int32](
        buffer.unsafe_ptr(), size_buffer.unsafe_ptr(),
    )
    if Int(rc) != 0:
        return String("")
    var n = 0
    while n < len(buffer) and buffer[n] != 0:
        n += 1
    return String(StringSpan(unsafe_from_utf8=buffer[:n]))


def _chdir_to_resources_if_bundled():
    """When launched from inside ``TurboKod.app`` (binary at
    ``Contents/MacOS/tk-tui``), chdir to ``Contents/Resources`` so the core's
    cwd-relative grammar/data paths resolve — same as the Swift host's
    ``chdirToResourceRoot``. When launched from a dev checkout (no sibling
    Resources tree), leave cwd alone so repo-relative grammars resolve."""
    var executable = _exe_path()
    if executable.byte_length() == 0:
        return
    var real = realpath(executable)
    if real.byte_length() == 0:
        real = executable
    var macos_dir = parent_path(real)  # .../Contents/MacOS
    var resources = realpath(macos_dir + String("/../Resources"))
    if resources.byte_length() == 0:
        return
    # Only adopt the bundle cwd when it actually carries the grammar tree —
    # otherwise a dev run would chdir into a stray ``Resources`` and lose the
    # repo's grammars.
    var probe = stat_file(resources + String("/src/turbokod/grammars"))
    if not (probe.ok and probe.is_dir()):
        return
    _ = chdir_path(resources)


def _push_palette(handle: Int, mut app: Application):
    """Fetch the active theme's 256-entry RGB palette and hand it to the
    terminal so its truecolor renderer paints the theme (not the user's
    terminal scheme), matching the native app pixel-for-pixel."""
    var pal = List[UInt32]()
    for _ in range(256):
        pal.append(UInt32(0))
    _ = _tk_theme_palette(handle, Int(pal.unsafe_ptr()), 256)
    app.set_palette(pal)


def main() raises:
    # Absolutize file args against the launch cwd *before* we chdir into the
    # bundle's Resources dir; keep the optional jump-to line.
    var open_paths = List[String]()
    var open_lines = List[Int]()
    var all_args = argv()
    for argument_index in range(1, len(all_args)):
        var parsed = split_open_arg(String(all_args[argument_index]))
        open_paths.append(_abspath(parsed[0]))
        open_lines.append(parsed[1])

    _chdir_to_resources_if_bundled()

    var app = Application()
    app.start()
    var h = _tk_new()
    if h == 0:
        app.stop()
        print("tk-tui: failed to create desktop (tk_desktop_new returned 0)")
        return
    var desks = _Desks([h], 0, _tk_task_registry_new(), List[Int]())
    _tk_set_task_registry(h, desks.registry)

    # Best-effort: recover the user's login-shell PATH so spawned LSP/DAP tools
    # resolve even when launched from a minimal environment.
    _tk_recover_user_shell_path()
    # The terminal closing (SIGHUP) or a SIGTERM quits as Quit does,
    # instead of ending the process before anything is saved.
    external_call["tk_defer_quit_signals", NoneType]()

    var file_dialog = FileDialog()
    var last_project = Optional[String]()
    var last_theme_version = _tk_theme_version(h)
    _push_palette(h, app)

    # Open any startup args (dir -> project, file -> editor, ...#line -> jump).
    for open_path_index in range(len(open_paths)):
        _open_path(
            h, open_paths[open_path_index], open_lines[open_path_index], app.back.width, app.back.height,
            last_project,
        )

    var layout_buf = List[UInt32]()
    var buf_cells = -1
    # The terminal's focus, from its focus reports; a terminal that sends
    # none counts as always focused.
    var focused = True

    while app.running:
        if external_call["tk_quit_signal", Int32]() != 0:
            break
        var cols = app.back.width
        var rows = app.back.height
        var n = cols * rows

        # Core housekeeping: external reload, menu visibility, file-tree opens,
        # LSP/DAP/autosave ticks — all inside the dylib, like the Swift host.
        # Every task's Desktop, not just the one on screen.
        for handle_index in range(len(desks.handles)):
            _tk_tick(desks.handles[handle_index], cols, rows)
            if handle_index != desks.shown_index and _tk_take_attention(desks.handles[handle_index]) > 0:
                app.terminal.bell()
        _drain_task_requests(desks, focused, cols, rows)
        var closing_index = 0
        while closing_index < len(desks.closing):
            if _tk_close_poll(desks.closing[closing_index]) != 0:
                _tk_free(desks.closing.pop(closing_index))
            else:
                closing_index += 1
        if desks.shown_handle() != h:
            h = desks.shown_handle()
            _push_palette(h, app)
            last_theme_version = _tk_theme_version(h)

        # A ping (a Claude turn finishing, a debugger stop) the user is
        # looking at is seen at once; one that lands while the terminal
        # is in the background rings the bell and stays unseen until the
        # focus-in, which outlines where it came from.
        if _tk_take_attention(h) > 0:
            if focused:
                _tk_attention_seen(h, False)
            else:
                app.terminal.bell()

        var tv = _tk_theme_version(h)
        if tv != last_theme_version:
            _push_palette(h, app)
            last_theme_version = tv

        # (Re)allocate the layout buffer when the grid size changes.
        if n != buf_cells:
            layout_buf = List[UInt32]()
            for _ in range(n * CELL_WORDS):
                layout_buf.append(UInt32(0))
            buf_cells = n

        var written = _tk_layout(h, cols, rows, Int(layout_buf.unsafe_ptr()), n)
        unpack_into(layout_buf, written, app.back)

        if file_dialog.active:
            file_dialog.paint(app.back, app.screen())

        app.present()

        # A frame-sliced job (Project ▸ Spelling's scan) advances once a
        # frame; don't sit out a 50 ms input wait between its frames.
        var maybe_event = app.next_event(1 if _tk_busy(h) else 50)
        if not maybe_event:
            continue
        var event = maybe_event.value()

        # next_event already resized app.back; relayout next frame.
        if event.kind == EVENT_RESIZE:
            continue

        if event.kind == EVENT_FOCUS_IN or event.kind == EVENT_FOCUS_OUT:
            focused = event.kind == EVENT_FOCUS_IN
            _tk_focus(h, focused, cols, rows)
            continue

        # Pointer-shape hint. ``set_pointer_shape`` is a no-op unless
        # ``TURBOKOD_HOST=1`` (which nothing sets now); harmless otherwise.
        if event.kind == EVENT_MOUSE and not file_dialog.active:
            try:
                app.terminal.set_pointer_shape(
                    shape_name(_tk_pointer_shape(h, event.pos.x, event.pos.y, cols, rows))
                )
            except:
                pass

        # A path forwarded from a second invocation (same treatment as argv).
        if event.kind == EVENT_OPEN_PATH:
            if event.text.byte_length() > 0:
                _open_path(h, event.text, event.pos.y, cols, rows, last_project)
            continue

        # Modal: the file dialog eats every event while open.
        if file_dialog.active:
            if event.kind == EVENT_KEY:
                _ = file_dialog.handle_key(event)
            else:
                _ = file_dialog.handle_mouse(event, app.screen())
            if file_dialog.submitted:
                var path = file_dialog.selected_path
                file_dialog.close()
                _open_path(h, path, 0, cols, rows, last_project)
            continue

        # Feed the event to the core; act on the returned host-action code.
        var action = Int32(0)
        if event.kind == EVENT_KEY:
            action = _tk_key(h, event.key, event.mods, cols, rows)
        elif event.kind == EVENT_MOUSE:
            action = _tk_mouse(
                h, event.pos.x, event.pos.y, event.button,
                UInt8(1) if event.pressed else UInt8(0),
                UInt8(1) if event.motion else UInt8(0),
                event.mods, cols, rows, event.click_count,
            )
        elif event.kind == EVENT_MOD_KEY:
            action = _tk_mod_key(h, event.key, UInt8(1) if event.pressed else UInt8(0))
        elif event.kind == EVENT_PASTE:
            action = _tk_paste(h, Int(event.text.unsafe_ptr()), len(event.text.as_bytes()))

        if action == ACT_QUIT:
            app.quit()
        elif action == ACT_OPEN_FILE or action == ACT_QUICK_OPEN:
            file_dialog.open(_dialog_start(last_project))
            file_dialog.set_project(last_project)
        elif action == ACT_OPEN_PROJECT:
            file_dialog.open_directory(_dialog_start(last_project))
            file_dialog.set_project(last_project)

    for ref handle in desks.handles:
        _shutdown_with_notice(handle, app)
    for ref closing_handle in desks.closing:
        _tk_free(closing_handle)
    app.stop()
    external_call["tk_reraise_quit_signal", NoneType]()


def _paint_shutdown_notice(mut app: Application) raises:
    """Centered "Shutting down…" box over whatever is on screen.

    Deliberately painted *over* the last frame rather than clearing it: the
    editor is what the user was looking at, and blanking the screen to say
    "wait" reads as a crash."""
    var screen = app.screen()
    var text = String(" Shutting down language servers… ")
    # ``display_columns``, not byte length: the ellipsis is 3 bytes and 1
    # cell, so a byte count would over-reserve and mis-center the box.
    var width = display_columns(text) + 2
    if width > screen.width():
        width = screen.width()
    var box_h = 3
    var x = screen.a.x + (screen.width() - width) // 2
    var y = screen.a.y + (screen.height() - box_h) // 2
    var attr = Attr(BLACK, LIGHT_GRAY)
    var box = Rect.sized(Point(x, y), width, box_h)
    app.back.fill(box, String(" "), attr)
    app.back.draw_box(box, attr)
    _ = app.back.put_text(Point(x + 1, y + 1), text, attr)
    app.present()


def _shutdown_with_notice(handle: Int, mut app: Application) raises:
    """Close the core, showing a notice only if the servers are slow.

    The terminal frontend has no "later" to drain the LSP handshake in — the
    process is about to exit — so unlike the native host it does have to
    wait. What it can avoid is waiting *silently*: ``app.stop`` restores the
    terminal first, so before this existed a slow server showed up as the
    shell prompt hanging for half a second with nothing to explain it.

    The notice is withheld for ``_QUIET_CLOSE_MS`` because the common case
    is a server answering in single-digit milliseconds, and flashing a box
    on every quit would be worse than the silence it replaces.
    """
    _tk_begin_close(handle)
    var started = monotonic_ms()
    var shown = False
    while _tk_close_poll(handle) == 0:
        var elapsed = monotonic_ms() - started
        if elapsed >= _CLOSE_GIVE_UP_MS:
            break
        if not shown and elapsed >= _QUIET_CLOSE_MS:
            _paint_shutdown_notice(app)
            shown = True
        sleep_ms(10)
    # Frees the handle whether or not the handshake finished; a server that
    # never answered gets its SIGTERM in here.
    _tk_free(handle)


def _dialog_start(project: Optional[String]) -> String:
    if project:
        return project.value()
    return String(".")


def _open_path(
    handle: Int, path: String, line: Int, cols: Int, rows: Int,
    mut last_project: Optional[String],
):
    """Open ``path``: a directory as the project, a file at 1-based
    ``line`` (0: wherever it opens)."""
    var info = stat_file(path)
    if info.ok and info.is_dir():
        _tk_open_project(handle, Int(path.unsafe_ptr()), len(path.as_bytes()))
        last_project = Optional[String](path)
        return
    var path_ptr = Int(path.unsafe_ptr())
    var path_length = len(path.as_bytes())
    if line > 0:
        _tk_open_file_at(handle, path_ptr, path_length, line - 1, 0, cols, rows)
    else:
        _tk_open_file(handle, path_ptr, path_length, cols, rows)
