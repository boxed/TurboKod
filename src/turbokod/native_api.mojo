"""C-ABI surface for the Swift front-end.

The Swift app owns the macOS run loop, windows, menus, and rendering. Each
window holds an opaque handle to a Mojo ``Desktop`` created here; Swift calls
these ``@export``-ed functions to feed events, pull a cell grid to draw, and
run per-frame housekeeping (LSP/DAP/autosave ticks).

The handle is a heap ``Desktop`` pointer: we ``malloc`` storage, construct in
place, and hand the address back as an ``Int``. On later calls we rebuild a
usable pointer with ``Pointer[Desktop, MutUnsafeUntrackedOrigin](
unsafe_from_address=h)`` — this is how persistent Mojo state survives across
C-ABI calls (Mojo has no module-level mutable globals).

Strings cross as ``(ptr: Int, len: Int)`` UTF-8 byte buffers; the cell grid
crosses as a caller-provided ``UInt32`` buffer, ``host_abi.CELL_WORDS`` (5)
words per cell (``host_abi`` documents each field):
``[codepoint | font<<21 | width<<24 | sub<<26, fg | bg<<8 | style<<16 | color_mode<<24,
   underline_color (0xFFFFFFFF = use fg), fg_rgb, bg_rgb]``.
``color_mode`` bit0/bit1 mark fg/bg as 24-bit truecolor — when set the host
reads ``fg_rgb`` / ``bg_rgb`` (``0xRRGGBB``) instead of the palette index.
"""

from std.ffi import external_call
from std.memory import unsafe_memcpy
from std.sys import size_of

from turbokod.canvas import (
    Canvas, HOST_CHAT, HOST_DOCK_TAB, HOST_IMAGE, HOST_SURFACE_DIALOG, HOST_SURFACE_GIT,
    HOST_SURFACE_MAIN, HOST_SURFACE_PANELS, HOST_SURFACE_SETTINGS,
    HOST_SURFACES, SubGrid,
)
from turbokod.events import Event, EVENT_MOUSE, MOD_CTRL, MOD_META
from turbokod.geometry import Point, Rect
from turbokod.local_changes import RightPanel
from turbokod.lsp_shared import new_pool
from turbokod.task_registry import new_task_registry, registry_at
from turbokod.highlight import new_grammar_store
from turbokod.spell import new_spell_base
from turbokod.json import (
    json_string_array, JsonValue, encode_json, json_array, json_bool, json_int,
    json_object, json_str,
)
from turbokod.posix import (
    getenv_value, prepend_user_bin_dirs_to_path, recover_path_deferred_once,
)
from turbokod.string_utils import escape_drop_paths, split_lines_no_trailing
from turbokod.theme import theme_by_name
from turbokod.desktop import (
    Desktop, APP_QUIT_ACTION, EDITOR_OPEN, EDITOR_PASTE, EDITOR_QUICK_OPEN,
    PROJECT_OPEN, WINDOW_FOCUS_PREFIX, DOCK_DEBUG_PANE, DOCK_FIND_RESULTS_PANE,
    DOCK_TERMINAL, DOCK_TEST_PANE, PANEL_KIND_DEBUG, PANEL_KIND_FIND_RESULTS,
    DOCK_TASKS_PANE, PANEL_KIND_TASKS,
    PANEL_KIND_TERMINAL, PanelSlot,
)
from turbokod.window import PanelDock, compute_display_titles
from turbokod.debug_pane import (
    PANE_ROW_BLANK, PANE_ROW_FRAME, PANE_ROW_HEADER, PANE_ROW_VARIABLE,
)
from turbokod.file_tree import FileTree
from turbokod.remote_api import remote_close, remote_listen, remote_poll, remote_respond
from turbokod.colors import (
    Attr, BG_TRUECOLOR, EDITOR_BG, EDITOR_FG, FG_TRUECOLOR,
)
from turbokod.string_utils import (
    byte_slice, fnv_int, fnv_start, string_from_address,
)
from turbokod.config import (
    chicago_font_label, default_font_label,
)
from turbokod.json import json_get_bool, json_get_int, json_get_string, parse_json
from turbokod.theme import theme_names
from turbokod.ui_grid import UIEvent
from turbokod.ui_tree import ui_to_json
from turbokod.search_options import SearchOptions
from turbokod.git_changes import format_age
from turbokod.posix import wall_clock_ms

from turbokod.host_abi import (
    ACT_CLOSE_WINDOW, ACT_NEW_WINDOW, ACT_NONE, ACT_OPEN_FILE,
    ACT_OPEN_PROJECT, ACT_QUICK_OPEN, ACT_QUIT, ACT_TOGGLE_FLOATING_GIT,
    pack_canvas, pack_cells, shape_code,
)
from turbokod.app_menus import (
    build_menus, NEW_WINDOW, refresh_menu_visibility, TOGGLE_FLOATING_GIT,
)


# Host action: close the current window. Returned by "Close project" when
# the host owns the menu (one-project-per-window on macOS). Mirrors
# ``desktop._HOST_CLOSE_WINDOW_ACTION``.
comptime CLOSE_WINDOW = String("app.close_window")

def _desk(handle: Int) -> Pointer[Desktop, MutUnsafeUntrackedOrigin]:
    return Pointer[Desktop, MutUnsafeUntrackedOrigin](unsafe_from_address=handle)


def _mouse_event(
    x: Int, y: Int, button: UInt8, pressed: UInt8, motion: UInt8,
    mods: UInt8, click_count: UInt8,
) -> Event:
    """The ``Event`` for a host mouse callback (C booleans as ``UInt8``)."""
    return Event.mouse_event(
        Point(x, y), button, pressed != 0, motion != 0, mods, click_count,
    )


def _frame_canvas(handle: Int, surface: Int, cols: Int, rows: Int) -> Canvas:
    """The blank canvas for one frame of ``surface``, a surface that can
    hold panes with a cell size of their own: the surface's canvas from
    the last frame, cleared (``Desktop.take_frame_canvas``). Hand it back
    with ``_pack_surface``."""
    return _desk(handle)[].take_frame_canvas(surface, cols, rows, True)


def _unscaled_frame_canvas(handle: Int, surface: Int, cols: Int, rows: Int) -> Canvas:
    """``_frame_canvas`` for a surface of its own (Settings, dialog and git
    windows): one without per-area font sizes. The host may still draw
    its framework chrome in its look."""
    return _desk(handle)[].take_frame_canvas(surface, cols, rows, False)


def _pack_surface(
    handle: Int, surface: Int, var canvas: Canvas, cols: Int, rows: Int,
    out_ptr: Int, cap: Int,
) -> Int:
    """Pack ``canvas``, keep its host items for ``tk_desktop_host_items``
    and the canvas itself for the surface's next frame."""
    var n = pack_canvas(canvas, cols, rows, out_ptr, cap)
    canvas.settle_host_items()
    swap(_desk(handle)[].host_items[surface], canvas.host_items)
    _desk(handle)[].return_frame_canvas(surface, canvas^)
    return n


def _action_code(action: Optional[String]) -> Int32:
    guard case .some(a) = action else:
        return ACT_NONE
    if a == APP_QUIT_ACTION:   return ACT_QUIT
    if a == EDITOR_OPEN:       return ACT_OPEN_FILE
    if a == EDITOR_QUICK_OPEN: return ACT_QUICK_OPEN
    if a == PROJECT_OPEN:      return ACT_OPEN_PROJECT
    if a == NEW_WINDOW:        return ACT_NEW_WINDOW
    if a == CLOSE_WINDOW:      return ACT_CLOSE_WINDOW
    if a == TOGGLE_FLOATING_GIT: return ACT_TOGGLE_FLOATING_GIT
    return ACT_NONE


def _canon_ctrl_key(key: UInt32, mods: UInt8) -> UInt32:
    """Fold an uppercase ASCII letter to lowercase when Ctrl or Cmd is
    held, so the Mojo core sees a canonical ``Ctrl+<lower>`` chord
    regardless of the host's shift state. Shared by every C-ABI key entry
    point (main desktop, panels, settings, project settings)."""
    if (mods & MOD_CTRL) != 0 or (mods & MOD_META) != 0:
        if key >= UInt32(0x41) and key <= UInt32(0x5A):
            return key + UInt32(0x20)
    return key


# --- C ABI ------------------------------------------------------------------


@export
def tk_recover_user_shell_path() abi("C"):
    """Recover the user's full interactive shell ``$PATH``.

    macOS Dock/launchd launches hand us a stripped ``PATH`` that lacks the
    per-user dirs the user's login shell would add (``~/.cargo/bin``,
    ``~/.pyenv/shims``, custom rc-file entries, …) — the spawn path
    forwards our ``PATH`` verbatim to children, so without this a Dock
    launch can't find ``ty-semantic`` / ``pyright`` / ``rg`` even though
    they're on the user's interactive PATH.

    The slow half of recovery is a ``$SHELL -l -i`` subprocess (~100 ms),
    so the host schedules this *off the first runloop turn* rather than
    inside ``tk_desktop_new`` — the first frame paints immediately and
    this catches up before the user can open a project and trigger a
    spawn. ``tk_desktop_new`` still does the cheap synchronous prepend of
    well-known bin dirs, so an LSP server in a standard location works
    even if a spawn somehow races this. Idempotent (once-guarded), so the
    shell is spawned at most once no matter how often the host calls it."""
    recover_path_deferred_once()


@export
def tk_desktop_new() abi("C") -> Int:
    """Create a Desktop on the heap, load config + standard menus, return the
    opaque handle."""
    # Cheap, synchronous half of GUI-launch PATH recovery: prepend the
    # well-known per-user bin dirs (just ``access(2)`` checks, sub-ms) so
    # LSP servers in standard locations resolve immediately. The slow
    # login-shell half is deferred — the host calls
    # ``tk_recover_user_shell_path`` off the first runloop turn so the
    # ~100 ms ``$SHELL -l -i`` subprocess never blocks the first frame.
    # Idempotent, so multi-window callers re-running it is harmless.
    _ = prepend_user_bin_dirs_to_path()
    var addr = external_call["malloc", Int](size_of[Desktop]())
    if addr == 0:
        return 0
    var p = Pointer[Desktop, MutUnsafeUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_write(Desktop())
    p[].load_config_from_disk()
    # ``TK_THEME`` overrides the saved theme for this process only (not
    # persisted) — used to capture doc screenshots in a specific theme, e.g.
    # ``TK_THEME=Dracula TK_CAPTURE=/tmp/x.png ./run_swift.sh``.
    var tk_theme = getenv_value(String("TK_THEME"))
    if len(tk_theme.as_bytes()) > 0:
        p[].active_theme = theme_by_name(tk_theme)
        p[].theme_version += 1
    build_menus(p[], native=True)
    return addr


@export
def tk_lsp_pool_new() abi("C") -> Int:
    """Create the process-wide language-server pool (``LspPool``). The host
    makes one and hands it to every window with ``tk_desktop_set_lsp_pool``,
    so windows share a server that supports multi-root rather than each
    spawning its own. Lives for the process; 0 on allocation failure."""
    return new_pool()


@export
def tk_desktop_set_lsp_pool(handle: Int, pool: Int) abi("C"):
    """Give a window the shared pool. Call before its first file opens:
    servers already running stay private."""
    if handle == 0:
        return
    _desk(handle)[].lsp_pool = pool


@export
def tk_task_registry_new() abi("C") -> Int:
    """Create the process-wide task registry (``TaskRegistry``). The host
    makes one and hands it to every window with
    ``tk_desktop_set_task_registry``; it then shows and closes tasks'
    windows on the requests ``tk_task_registry_take`` hands it (see
    docs/tasks.md). Lives for the process; 0 on allocation failure."""
    return new_task_registry()


@export
def tk_desktop_set_task_registry(handle: Int, reg: Int) abi("C"):
    """Give a window the shared task registry. Call right after
    ``tk_desktop_new``."""
    if handle == 0:
        return
    _desk(handle)[].set_task_registry(reg)


@export
def tk_task_registry_take(reg: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The oldest task request as ``<op>\n<path>`` — ``op`` is ``show`` or
    ``close`` — written to ``out_ptr`` (at most ``cap`` bytes), removed
    from the queue; 0 when there is none. Plain text so ``tk-tui`` needs
    no JSON. ``show``: bring the window whose project
    is ``path`` forward — open one in the frame of the current one if no
    window has it — and hide the other windows of the same repository
    (``tk_desktop_task_group``). ``close``: close the window that has
    ``path`` open, if any."""
    if reg == 0:
        return 0
    var r = registry_at(reg)[].take_request()
    if not r:
        return 0
    return _write_out(
        r.value().op.name() + String("\n") + r.value().path, out_ptr, cap,
    )


@export
def tk_desktop_project(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The window's project root; 0 bytes with none."""
    if handle == 0 or not _desk(handle)[].project:
        return 0
    return _write_out(_desk(handle)[].project.value(), out_ptr, cap)


@export
def tk_desktop_task_group(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The main checkout of the window's repository — its windows of one
    repository are its tasks, shown one at a time. 0 bytes with no
    project."""
    if handle == 0:
        return 0
    var g = _desk(handle)[].task_group()
    if len(g.as_bytes()) == 0:
        return 0
    return _write_out(g, out_ptr, cap)


@export
def tk_desktop_project_tabs_on(handle: Int) abi("C") -> Int32:
    """1 while View ▸ Projects as Tabs is on: the host keeps one project
    window on screen, every other one ordered out in its frame
    (docs/project-tabs.md)."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].project_tabs_on() else 0


@export
def tk_desktop_project_tabs(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The project tabs for the host's own tab strip, shaped like
    ``tk_desktop_tabs``: ``{"focused": i, "tabs": [{"title", "path",
    "dirty", "key"}, …]}`` — ``path`` is the ``show`` request's path a
    click makes, ``dirty`` that a member wants the user, ``key`` what
    ``tk_desktop_project_tab_key`` gives its windows. 0 while the mode is
    off, and in the Turbo Vision look, whose row is cells on the grid."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.project_tabs_on() or desktop.tv_frame():
        return 0
    var list = desktop.project_tab_list()
    var tabs = json_array()
    var focused = -1
    for element_index in range(len(list)):
        var t = json_object()
        t.put(String("title"), json_str(list[element_index].title))
        t.put(String("path"), json_str(list[element_index].show_path))
        t.put(String("dirty"), json_bool(list[element_index].attention))
        t.put(String("key"), json_str(list[element_index].key))
        tabs.append(t)
        if list[element_index].current:
            focused = element_index
    var object = json_object()
    object.put(String("focused"), json_int(focused))
    object.put(String("tabs"), tabs)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_project_tab_select(handle: Int, index: Int) abi("C"):
    """A click on project tab ``index``: queues the registry's ``show``
    request for the Desktop it stands for."""
    if handle == 0:
        return
    _desk(handle)[].select_project_tab(index)


@export
def tk_desktop_project_tab_key(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The project tab the window is on (``ProjectTab.key``): its
    repository's main checkout, its project, or ``#<owner>`` with no
    project — which is also the ``show`` path naming it."""
    if handle == 0:
        return 0
    return _write_out(_desk(handle)[].project_tab_key(), out_ptr, cap)


@export
def tk_spell_base_new() abi("C") -> Int:
    """Create the process-wide main spelling word set (``SpellBase``). The
    host makes one and hands it to every window with
    ``tk_desktop_set_spell_base``, so the dictionary is loaded once rather
    than once per window. Lives for the process; 0 on allocation failure."""
    return new_spell_base()


@export
def tk_desktop_set_spell_base(handle: Int, base: Int) abi("C"):
    """Give a window the shared word set. Call before its first file
    opens: the speller loads its dictionary on first use."""
    if handle == 0:
        return
    _desk(handle)[].speller.shared = base


@export
def tk_grammar_store_new() abi("C") -> Int:
    """Create the process-wide compiled-grammar store (``GrammarStore``).
    The host makes one and hands it to every window with
    ``tk_desktop_set_grammar_store``, so a language's grammar is compiled
    once rather than once per window. Lives for the process."""
    return new_grammar_store()


@export
def tk_desktop_set_grammar_store(handle: Int, store: Int) abi("C"):
    """Give a window the shared grammar store. Call before its first
    file opens."""
    if handle == 0:
        return
    _desk(handle)[].grammar_registry.share(store)


@export
def tk_desktop_begin_close(handle: Int) abi("C"):
    """Start releasing the window's resources without waiting.

    Everything except the LSP close handshake happens now: child processes
    terminated, libonig handles released. The language servers are sent
    ``shutdown`` and left to answer.

    The host calls this the instant the window closes, then polls
    ``tk_desktop_close_poll`` off the runloop and calls ``tk_desktop_free``
    when it reports done. That is what keeps window close instant: the app
    outlives its windows anyway
    (``applicationShouldTerminateAfterLastWindowClosed`` is False), so there
    is a runloop to finish the goodbye on.

    Same precondition as ``tk_desktop_free``: the host must have zeroed its
    view handle first, because no tick or layout may follow.
    """
    if handle == 0:
        return
    _desk(handle)[].begin_shutdown()


@export
def tk_desktop_close_poll(handle: Int) abi("C") -> Int:
    """Advance a close started by ``tk_desktop_begin_close``. Returns 1 once
    every language server has finished its handshake (or run out its grace
    budget), at which point the host calls ``tk_desktop_free``.

    Non-blocking, and safe to call at any rate: the grace budgets are
    wall-clock deadlines, so polling more often doesn't shorten them."""
    if handle == 0:
        return 1
    return 1 if _desk(handle)[].shutdown_poll() else 0


@export
def tk_desktop_free(handle: Int) abi("C"):
    """Release the window's resources and free the handle.

    Safe to call without ``tk_desktop_begin_close`` — it runs the blocking
    teardown, which is what the Cmd+Q cascade and the headless
    ``TK_CAPTURE`` path want (there is no runloop left to drain on). After a
    ``begin_close`` + polls it is the cheap finisher, since the handshakes
    are already done.
    """
    if handle == 0:
        return
    var p = _desk(handle)
    # Hand back everything this window owns that Mojo's destructor can't:
    # the child processes it spawned (language servers, debug adapter, pty
    # shells, run/install children) with their pipes, and the libonig
    # handles behind its grammars and search regexes — all owned by the
    # Rust shim's registries rather than by Mojo. Without this a closed
    # window left its language servers *running* until app quit, and
    # stranded ~125 KB to 12 MB of compiled pattern set.
    #
    # Safe here because the host zeroes its view handle before calling us
    # — no tick or layout can follow, which is this call's precondition
    # anyway and exactly what ``shutdown``'s grammar release requires.
    p[].shutdown()
    p.unsafe_deinit_pointee()
    _ = external_call["free", Int](handle)


@export
def tk_desktop_open_project(handle: Int, path_ptr: Int, path_len: Int) abi("C"):
    if handle == 0:
        return
    var path = string_from_address(path_ptr, path_len)
    if len(path.as_bytes()) == 0:
        return
    _desk(handle)[].open_project(path)


@export
def tk_desktop_open_file(handle: Int, path_ptr: Int, path_len: Int, cols: Int, rows: Int) abi("C"):
    if handle == 0:
        return
    var path = string_from_address(path_ptr, path_len)
    if len(path.as_bytes()) == 0:
        return
    try:
        _desk(handle)[].open_file(path, Rect(0, 0, cols, rows))
    except e:
        print("turbokod: tk_desktop_open_file:", String(e))


@export
def tk_desktop_open_file_at(
    handle: Int, path_ptr: Int, path_len: Int, line: Int, character: Int,
    cols: Int, rows: Int,
) abi("C"):
    """Open ``path`` and place the cursor at ``(line, character)`` — both
    0-based. Backs the ``turbokod://open?file=X&line=N`` URL scheme; the
    Swift host converts the URL's 1-based line to 0-based before calling."""
    if handle == 0:
        return
    var path = string_from_address(path_ptr, path_len)
    if len(path.as_bytes()) == 0:
        return
    try:
        _desk(handle)[].open_file_at(path, line, character, Rect(0, 0, cols, rows))
    except e:
        print("turbokod: tk_desktop_open_file_at:", String(e))


@export
def tk_pty_wake_install(callback: Int) abi("C"):
    """Have the shim call ``callback`` (a ``void (*)(void)``, on a thread
    of the shim's own) when a pty pane's child writes — so a host with a
    run loop shows the output when it arrives rather than on its next
    timer tick. One call per ``tk_pty_wake_ack``. Before the first
    Desktop: only ptys spawned afterwards are watched."""
    _ = external_call["tk_pty_set_wake", Int32](callback)


@export
def tk_pty_wake_ack() abi("C"):
    """The host is about to tick: the next output wakes it again."""
    _ = external_call["tk_pty_ack_wake", Int32]()


@export
def tk_remote_listen(callback: Int) abi("C") -> Int32:
    """Start answering remote clients (``tk --remote``, the iOS app; see
    docs/remote.md) on ``~/.config/turbokod/remote/remote.sock``. The
    shim calls ``callback`` (a ``void (*)(void)``, on a thread of its own)
    when a request arrives; the host then calls ``tk_remote_poll`` on its
    own thread. 0 when listening, -2 when another TurboKod already
    answers there, -1 on failure."""
    return Int32(remote_listen(callback))


@export
def tk_remote_poll(handles_ptr: Int, n: Int) abi("C") -> Int:
    """Answer every queued remote request. ``handles_ptr`` points at the
    ``n`` Desktop handles the host holds — every window, hidden task
    windows included — since the answers are about all of them. Returns
    how many requests were answered."""
    var desks = List[Int]()
    var out = Pointer[Int, MutUnsafeUntrackedOrigin](unsafe_from_address=handles_ptr)
    for handle_index in range(n):
        var handle = out.unsafe_offset(handle_index)[]
        if handle != 0:
            desks.append(handle)
    return remote_poll(desks)


@export
def tk_remote_ask(
    handles_ptr: Int, n: Int, req_ptr: Int, req_len: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Answer one remote request in-process, as a client on the socket
    would be: the host asks ``claude_sessions`` itself, to push Claude's
    "needs you" to the phones. The answer line into ``out_ptr`` (the
    buffer contract of every JSON call)."""
    var desks = List[Int]()
    var out = Pointer[Int, MutUnsafeUntrackedOrigin](unsafe_from_address=handles_ptr)
    for handle_index in range(n):
        var handle = out.unsafe_offset(handle_index)[]
        if handle != 0:
            desks.append(handle)
    var answer = remote_respond(desks, string_from_address(req_ptr, req_len))
    return _write_out(answer, out_ptr, cap)


@export
def tk_remote_close() abi("C"):
    """The host is quitting: remove the socket, so ``tk --remote`` says
    TurboKod isn't running instead of hanging on a dead listener."""
    remote_close()


@export
def tk_remote_take_open(buf: Int, cap: Int) abi("C") -> Int:
    """The next path a remote client asked to open (``open_project``) into
    ``buf``: its length, or -1 when there is none. The host calls it after
    ``tk_remote_poll`` and opens each one as it opens ``tk <path>``."""
    return external_call["tk_rsock_take_open", Int](buf, cap)


@export
def tk_remote_take_close(buf: Int, cap: Int) abi("C") -> Int:
    """The next project root a remote client asked to close
    (``close_project``) into ``buf``: its length, or -1 when there is none.
    The host calls it after ``tk_remote_poll`` and closes each one's window
    as its close box does."""
    return external_call["tk_rsock_take_close", Int](buf, cap)


@export
def tk_desktop_pty_pending(handle: Int) abi("C") -> Int32:
    """1 while one of the Desktop's pty panes has output its next tick
    would read (``Desktop.pty_output_pending``) — which window a pty wake
    is for, and after a tick whether the child is outpacing it."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].pty_output_pending() else 0


@export
def tk_desktop_busy(handle: Int) abi("C") -> Int32:
    """1 while the Desktop has frame-sliced work the user is waiting on
    (``Desktop.has_background_work``): a terminal host should then poll
    for input without blocking so the work runs every frame."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].has_background_work() else 0


@export
def tk_desktop_tick(handle: Int, cols: Int, rows: Int) abi("C"):
    """Per-frame housekeeping Swift runs before laying out: external-change
    reload, menu visibility, file-tree opens, and the LSP/DAP/autosave
    ticks."""
    if handle == 0:
        return
    var screen = Rect(0, 0, cols, rows)
    ref desktop = _desk(handle)[]
    try:
        desktop.process_external_changes(screen)
    except e:
        print("turbokod: tk_desktop_tick.process_external_changes:", String(e))
    refresh_menu_visibility(desktop)
    # Stamp the right-aligned shortcut text on each menu item so the
    # host's menu snapshot has it. ``paint`` already does this for
    # per-window Desktops, but the always-on chrome Desktop never
    # paints — without this call its snapshot ships items with empty
    # shortcut fields and the macOS menu shows no Cmd+Q text.
    desktop._refresh_shortcuts()
    var tree_open = desktop.file_tree.consume_open()
    if tree_open:
        try:
            desktop.open_file(tree_open.value(), screen)
        except e:
            print("turbokod: tk_desktop_tick.open_file:", String(e))
    desktop.lsp_tick(screen)
    desktop.dap_tick(screen)
    desktop.terminal_tick()
    desktop.save_actions_tick()


@export
def tk_desktop_layout(handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Paint the Desktop into a ``cols``x``rows`` grid and pack it into the
    caller's buffer (5 u32 per cell). Returns the number of cells written."""
    if handle == 0 or out_ptr == 0 or cols <= 0 or rows <= 0:
        return 0
    var canvas = _frame_canvas(handle, HOST_SURFACE_MAIN, cols, rows)
    _desk(handle)[].paint(canvas, Rect(0, 0, cols, rows))
    swap(_desk(handle)[].sub_grids, canvas.sub_grids)
    return _pack_surface(
        handle, HOST_SURFACE_MAIN, canvas^, cols, rows, out_ptr, cap,
    )


@export
def tk_editor_scroll_regions(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int
) abi("C") -> Int:
    """Report the editor windows the host may smooth-scroll this frame.
    Writes N records of 9 Int32 words each into the caller's buffer
    (``cap`` = max records): ``[window_index, x, y, w, h, sub, frac_milli,
    n_sticky, right_gutter]`` — the window index (passed back to
    ``tk_editor_region_layout`` / ``tk_editor_smooth_*``), the editor interior
    rect in cells, the number of the top buffer line's wrapped segments
    scrolled off the top (``sub``; 0 when not wrapping), the sub-row pixel
    fraction × 1000 (signed), the count of pinned sticky-scroll header rows
    the host leaves fixed at the interior top, and the right-edge minimap
    gutter width the host leaves fixed at the interior right. The host shifts
    the overdraw render up by ``(sub + frac)`` rows, clipped between those
    fixed regions. Returns N (0 when nothing is eligible — focused window
    isn't an editor, an overlay is up, or the completion popup is open)."""
    if handle == 0 or out_ptr == 0 or cols <= 0 or rows <= 0 or cap <= 0:
        return 0
    var regions = _desk(handle)[].scroll_regions(Rect(0, 0, cols, rows))
    var op = Pointer[Int32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    var length = len(regions)
    if length > cap:
        length = cap
    for region_index in range(length):
        var r = regions[region_index]
        op.unsafe_offset(region_index * 9)[] = Int32(r.window_index)
        op.unsafe_offset(region_index * 9 + 1)[] = Int32(r.interior.a.x)
        op.unsafe_offset(region_index * 9 + 2)[] = Int32(r.interior.a.y)
        op.unsafe_offset(region_index * 9 + 3)[] = Int32(r.interior.width())
        op.unsafe_offset(region_index * 9 + 4)[] = Int32(r.interior.height())
        op.unsafe_offset(region_index * 9 + 5)[] = Int32(r.sub)
        op.unsafe_offset(region_index * 9 + 6)[] = Int32(Int(r.frac * 1000.0))
        op.unsafe_offset(region_index * 9 + 7)[] = Int32(r.n_sticky)
        op.unsafe_offset(region_index * 9 + 8)[] = Int32(r.right_gutter)
    return length


@export
def tk_editor_region_layout(
    handle: Int, window_index: Int, region_cols: Int, region_rows: Int,
    out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Render editor ``window_index``'s body at its current ``scroll_y`` into a
    0-origin grid, ``region_rows`` visual rows tall, and pack it (same
    5-u32-per-cell format as ``tk_desktop_layout``). ``region_rows`` should
    be ``sub + interior_height + 2`` so the rows shifted off the top, the
    partially-visible bottom line, and a rubber-band edge all have content.
    The host composites this clipped to the editor interior, translated up
    by ``(sub + frac) × CELL_H``. Returns the number of cells written."""
    if handle == 0 or out_ptr == 0 or region_cols <= 0 or region_rows <= 0:
        return 0
    var canvas = Canvas(region_cols, region_rows)
    _desk(handle)[].paint_editor_region(
        window_index, canvas, region_cols, region_rows, True,
    )
    return pack_canvas(canvas, region_cols, region_rows, out_ptr, cap)


@export
def tk_editor_overlay_bounds(
    handle: Int, cols: Int, rows: Int, out_ptr: Int
) abi("C") -> Int:
    """Screen-cell bounds of the focused editor's active screen-anchored
    overlay — the minimap/diagnostic/spell tooltip or the LSP hover popup.
    Writes ``[x, y, w, h]`` (Int32) to ``out_ptr`` and returns 1 when one is up,
    0 otherwise. The host re-blits this rect from the main frame on top of the
    smooth-scroll body overdraw (which suppresses overlays and would otherwise
    erase the popup). Under ``host_owns_shadows`` this is the popup **box only**
    — the host paints the drop shadow as a translucent layer over the body (see
    ``tk_desktop_set_host_owns_shadows``); otherwise it includes the baked cell
    shadow (box + 2 cols right / 1 row below)."""
    if handle == 0 or out_ptr == 0 or cols <= 0 or rows <= 0:
        return 0
    var b = _desk(handle)[].focused_overlay_bounds(Rect(0, 0, cols, rows))
    guard case .some(r) = b else:
        return 0
    var op = Pointer[Int32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    op.unsafe_offset(0)[] = Int32(r.a.x)
    op.unsafe_offset(1)[] = Int32(r.a.y)
    op.unsafe_offset(2)[] = Int32(r.width())
    op.unsafe_offset(3)[] = Int32(r.height())
    return 1


@export
def tk_editor_smooth_begin(
    handle: Int, window_index: Int, cols: Int, rows: Int, out_ptr: Int
) abi("C") -> Int:
    """Seed a smooth-scroll gesture on editor ``window_index``. Writes two Int32
    words to ``out_ptr``: ``[cur_vis_milli, max_vis_milli]`` — the current
    vertical position and the maximum, as continuous *visual-row*
    coordinates × 1000. The host seeds its gesture from ``current`` and clamps
    its rubber-band against ``max``. Returns 1 on success, 0 on bad args."""
    if handle == 0 or out_ptr == 0:
        return 0
    var m = _desk(handle)[].smooth_begin(window_index)
    var op = Pointer[Int32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    op.unsafe_offset(0)[] = Int32(Int(m[0] * 1000.0))
    op.unsafe_offset(1)[] = Int32(Int(m[1] * 1000.0))
    return 1


@export
def tk_editor_smooth_set(
    handle: Int, window_index: Int, cols: Int, rows: Int, vis_milli: Int
) abi("C"):
    """Apply a host-driven smooth-scroll position to editor ``window_index``: a
    global visual-row coordinate × 1000 (``vis_milli``). The core clamps the
    integer part to ``[0, max]`` and maps it to a (buffer line, sub-row)
    anchor; the fractional remainder (possibly slightly out of range during
    rubber-band) becomes the sub-row pixel fraction."""
    if handle == 0:
        return
    _desk(handle)[].smooth_set(window_index, Float64(vis_milli) / 1000.0)


@export
def tk_editor_minimap_to(handle: Int, window_index: Int, frac_micro: Int) abi("C"):
    """Scroll editor ``window_index`` proportionally from a minimap / scrollbar
    drag: ``frac_micro`` is the pointer's fractional position down the
    minimap × 1,000,000 (0 = top, 1e6 = bottom of the scrollable range). The
    host computes it from the raw sub-cell pointer Y. The unit is micro, not
    milli, so the fraction itself isn't the bottleneck: on a 10k-row file a
    milli fraction (1000 steps) would quantize to ~10-row stops, which read
    as uneven 2-row jumps when the pixel count doesn't divide evenly."""
    if handle == 0:
        return
    _desk(handle)[].minimap_to(window_index, Float64(frac_micro) / 1000000.0)


@export
def tk_desktop_hscroll_by(handle: Int, cols: Int, screen_cols: Int, screen_rows: Int) abi("C") -> Int:
    """Scroll the focused editor horizontally by ``cols`` columns (negative =
    left). Used by the host for a trackpad horizontal swipe / Shift+wheel.
    Returns 1 if an editor actually scrolled (so the host repaints), else 0."""
    if handle == 0:
        return 0
    var moved = _desk(handle)[].hscroll_focused(
        cols, Rect(0, 0, screen_cols, screen_rows),
    )
    return 1 if moved else 0


@export
def tk_desktop_tab_bar_hscroll(
    handle: Int, cols: Int, x: Int, y: Int, screen_cols: Int, screen_rows: Int,
) abi("C") -> Int:
    """A horizontal scroll (trackpad swipe / Shift+wheel) with the pointer at
    cell ``(x, y)``: 1 when that's over the in-grid tab bar, which then
    scrolled by ``cols`` columns — the host repaints and doesn't scroll the
    focused editor. 0 when the pointer is elsewhere."""
    if handle == 0:
        return 0
    var moved = _desk(handle)[].tab_bar_hscroll(
        cols, Point(x, y), Rect(0, 0, screen_cols, screen_rows),
    )
    return 1 if moved else 0


@export
def tk_desktop_vscroll_active(handle: Int) abi("C") -> Int:
    """1 while a window-border vertical-scrollbar thumb drag is in progress
    (the press landed on the thumb). The host polls this right after a
    mouse-down to decide whether to route subsequent motion through the
    sub-cell ``tk_desktop_vscroll_drag`` path instead of normal mouse
    events."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].vscroll_dragging() else 0


@export
def tk_desktop_vscroll_drag(handle: Int, mouse_y_milli: Int) abi("C") -> Int:
    """Continue the in-progress v-scrollbar thumb drag at a sub-cell pointer
    Y: ``mouse_y_milli`` is the pointer's fractional *cell row* × 1000 (raw
    pointer Y / cell height). Maps every line on a long file instead of the
    integer path's one-thumb-cell (~150-line) minimum. Returns 1 if a drag
    was active and consumed it, 0 otherwise."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].vscroll_drag(Float64(mouse_y_milli) / 1000.0) else 0


@export
def tk_theme_version(handle: Int) abi("C") -> Int:
    """Monotonic counter that bumps whenever the active color theme changes.
    The Swift host polls this each frame and refetches the palette only when
    it moves — copying 256 ints every frame would be pointless churn."""
    if handle == 0:
        return 0
    return _desk(handle)[].theme_version


@export
def tk_theme_palette(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Write the active theme's 256-entry RGB palette (packed ``0xRRGGBB``)
    into the caller's UInt32 buffer. Returns the number of entries written
    (256, clamped to ``cap``). Swift resolves cell color indices through this
    table, so this is how a theme retints the whole native UI."""
    if handle == 0 or out_ptr == 0 or cap <= 0:
        return 0
    var out = Pointer[UInt32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    var length = len(_desk(handle)[].active_theme.palette)
    if length > cap:
        length = cap
    for slot in range(length):
        out.unsafe_offset(slot)[] = _desk(handle)[].active_theme.palette[slot]
    return length


@export
def tk_desktop_set_font_options(handle: Int, ptr: Int, n: Int) abi("C"):
    """Register the monospace font families the host can render cells
    with — newline-separated UTF-8 family names. Their presence is what
    makes the Settings Font section appear; the terminal frontend never
    calls this. The built-in bitmap-font default row is added by the
    Mojo side, so the host passes only real system families."""
    if handle == 0:
        return
    var text = string_from_address(ptr, n)
    var names = List[String]()
    var lines = split_lines_no_trailing(text)
    for ref line in lines:
        if len(line.as_bytes()) > 0:
            names.append(line)
    _desk(handle)[].host_font_names = names^


@export
def tk_desktop_set_open_projects(handle: Int, ptr: Int, n: Int) abi("C"):
    """Tell this Desktop which project roots are open across the whole
    app — newline-separated, canonical (realpath'd) UTF-8 paths, one per
    host window, including this window's own.

    A Desktop is one window and can't see its siblings, so without this
    the Project menu couldn't tell "already open in another window" from
    "just a recent". The host pushes the list every frame; the Mojo side
    early-outs on an unchanged list. The terminal frontend never calls
    it (one project per process), which leaves the marker off there.
    """
    if handle == 0:
        return
    var text = string_from_address(ptr, n)
    var paths = List[String]()
    var lines = split_lines_no_trailing(text)
    for ref line in lines:
        if len(line.as_bytes()) > 0:
            paths.append(line)
    _desk(handle)[].set_open_projects(paths^)


@export
def tk_font_version(handle: Int) abi("C") -> Int:
    """Monotonic counter that bumps whenever ``config.font`` changes.
    The Swift host polls this each frame (like ``tk_theme_version``) and
    refetches the font name + rebuilds its cell font only when it moves."""
    if handle == 0:
        return 0
    return _desk(handle)[].font_version


@export
def tk_font_name(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Write the cell font's family name (UTF-8; ``Desktop.cell_font``)
    into the caller's buffer and return the byte count. 0 means "use the
    built-in bitmap font" — the config's empty-string default, and always
    the Turbo Vision look's."""
    if handle == 0 or out_ptr == 0 or cap <= 0:
        return 0
    return _write_clamped(_desk(handle)[].cell_font(), out_ptr, cap)


@export
def tk_font_area_name(handle: Int, slot: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """``tk_font_name`` for the font of area ``slot`` (``FONT_*`` in
    ``cell``, the slot ``pack_canvas`` puts in each cell), resolved by
    ``Desktop.area_font``. Polled with ``tk_font_name``."""
    if handle == 0 or out_ptr == 0 or cap <= 0:
        return 0
    return _write_clamped(_desk(handle)[].area_font(slot), out_ptr, cap)


@export
def tk_font_area_size(handle: Int, slot: Int) abi("C") -> Int:
    """Area ``slot``'s own font size in points (``Desktop.area_font_size``),
    0 when it uses the cell's. Polled with ``tk_font_name``."""
    if handle == 0:
        return 0
    return _desk(handle)[].area_font_size(slot)


@export
def tk_desktop_set_area_scale(handle: Int, slot: Int, width_milli: Int, height_milli: Int) abi("C"):
    """Area ``slot``'s cell in thousandths of the screen's cell, measured by
    the host from the area's font at ``tk_font_area_size`` (1000 x 1000
    when it has no size of its own). Panes in that area lay out a grid of
    those cells (``Canvas.place_sub_grid``)."""
    if handle == 0:
        return
    _desk(handle)[].set_area_scale(slot, width_milli, height_milli)


@export
def tk_desktop_set_mouse_fine(handle: Int, x_milli: Int, y_milli: Int) abi("C"):
    """The pointer for the next mouse call, in thousandths of a cell, so a
    pane on a grid of another cell size can tell which of its cells it's
    over (``Event.fine``)."""
    if handle == 0:
        return
    _desk(handle)[].set_mouse_fine(x_milli, y_milli)


@export
def tk_desktop_sub_grid_count(handle: Int, surface: Int) abi("C") -> Int:
    """How many sub-grids the last frame of ``surface`` (0 the main
    window, 1 the floating panels) placed. Cells of that frame whose word
    0 carries ``sub`` (bits 26..31) = k + 1 show sub-grid k."""
    if handle == 0:
        return 0
    if surface == HOST_SURFACE_PANELS:
        return len(_desk(handle)[].panel_sub_grids)
    return len(_desk(handle)[].sub_grids)


@export
def tk_desktop_sub_grid_info(handle: Int, surface: Int, index: Int, out_ptr: Int) abi("C") -> Int:
    """Sub-grid ``index``'s ``[slot, x, y, w, h, cols, rows]`` (Int32 words):
    its font slot, the rect it shows through in screen cells, and its own
    size in the area's cells, drawn from the rect's top-left. 1 on
    success."""
    if handle == 0 or out_ptr == 0:
        return 0
    if surface == HOST_SURFACE_PANELS:
        return _sub_grid_info(_desk(handle)[].panel_sub_grids, index, out_ptr)
    return _sub_grid_info(_desk(handle)[].sub_grids, index, out_ptr)


def _sub_grid_info(imm grids: List[SubGrid], index: Int, out_ptr: Int) -> Int:
    if index < 0 or index >= len(grids):
        return 0
    ref g = grids[index]
    var op = Pointer[Int32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    op.unsafe_offset(0)[] = Int32(Int(g.slot))
    op.unsafe_offset(1)[] = Int32(g.rect.a.x)
    op.unsafe_offset(2)[] = Int32(g.rect.a.y)
    op.unsafe_offset(3)[] = Int32(g.rect.width())
    op.unsafe_offset(4)[] = Int32(g.rect.height())
    op.unsafe_offset(5)[] = Int32(g.cols)
    op.unsafe_offset(6)[] = Int32(g.rows)
    return 1


@export
def tk_desktop_sub_grid_layout(
    handle: Int, surface: Int, index: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Pack sub-grid ``index``'s cells like ``tk_desktop_layout`` does a
    frame's. Returns the number of cells written."""
    if handle == 0 or out_ptr == 0:
        return 0
    if surface == HOST_SURFACE_PANELS:
        return _pack_sub_grid(_desk(handle)[].panel_sub_grids, index, out_ptr, cap)
    return _pack_sub_grid(_desk(handle)[].sub_grids, index, out_ptr, cap)


def _pack_sub_grid(imm grids: List[SubGrid], index: Int, out_ptr: Int, cap: Int) -> Int:
    if index < 0 or index >= len(grids):
        return 0
    ref g = grids[index]
    return pack_cells(g.cells, g.cols * g.rows, out_ptr, cap)


@export
def tk_font_size(handle: Int) abi("C") -> Int:
    """The cell font's point size (``Desktop.cell_font_size``). 0 means
    "the font's default size" — the host picks 16 for the bundled bitmap
    font, 13 for other families. Polled together with ``tk_font_name``
    whenever ``tk_font_version`` moves."""
    if handle == 0:
        return 0
    return _desk(handle)[].cell_font_size()


@export
def tk_desktop_set_font_size_info(handle: Int, effective: Int, ideal: Int) abi("C"):
    """Host reports the active font's live size info after every font
    apply: ``effective`` is the point size actually rendering (resolves
    the 0-means-default config value), ``ideal`` is the font's design
    size — 16 for the bundled bitmap font, the embedded bitmap-strike
    ppem for true bitmap fonts, 0 when unknown. Settings displays the
    effective size in its stepper and gates the "Restore ideal" button
    on the ideal."""
    if handle == 0:
        return
    _desk(handle)[].host_font_effective_size = effective
    _desk(handle)[].host_font_ideal_size = ideal


@export
def tk_desktop_set_float_allowed(handle: Int, on: Int) abi("C"):
    """Tell the Desktop whether the host has a floating panels' window for
    it (the native app, in a display configuration that has one).

    While ``on`` is non-zero, panels whose edge is Floating render on that
    window, which the host drives via ``tk_desktop_surface_*``
    (``HOST_SURFACE_PANELS``); while it's zero they dock to their home
    edges. See docs/dock-edges.md and docs/floating-panels.md."""
    if handle == 0:
        return
    _desk(handle)[].float_allowed = on != 0


@export
def tk_desktop_close_floating_panels(handle: Int) abi("C"):
    """The floating panels' window was closed: every panel in it closes.
    Their kinds keep floating."""
    if handle == 0:
        return
    _desk(handle)[].close_floating_panels()


@export
def tk_desktop_panels_visible_count(handle: Int) abi("C") -> Int:
    """Number of tool panels currently open in the floating panels' window.

    The host polls this to auto-hide the floating panel window when the last
    panel closes and re-show it when one reopens. See docs/floating-panels.md."""
    if handle == 0:
        return 0
    return _desk(handle)[].panels_visible_count()


@export
def tk_desktop_surface_layout(
    handle: Int, surface: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Paint one of the host's other windows — ``surface`` a
    ``HOST_SURFACE_*``: the floating panels, Settings, the dialog window or
    the git window — and pack it into the caller's buffer like
    ``tk_desktop_layout``. Returns the number of cells written. None of
    them ticks: the main window's ``tk_desktop_tick`` drives the whole
    Desktop's per-frame work."""
    if handle == 0 or out_ptr == 0 or cols <= 0 or rows <= 0:
        return 0
    var screen = Rect(0, 0, cols, rows)
    if surface == HOST_SURFACE_PANELS:
        var canvas = _frame_canvas(handle, HOST_SURFACE_PANELS, cols, rows)
        _desk(handle)[].paint_panels(canvas, screen)
        swap(_desk(handle)[].panel_sub_grids, canvas.sub_grids)
        return _pack_surface(
            handle, HOST_SURFACE_PANELS, canvas^, cols, rows, out_ptr, cap,
        )
    if surface != HOST_SURFACE_SETTINGS and surface != HOST_SURFACE_DIALOG \
            and surface != HOST_SURFACE_GIT:
        return 0
    var canvas = _unscaled_frame_canvas(handle, surface, cols, rows)
    if surface == HOST_SURFACE_SETTINGS:
        _desk(handle)[].paint_settings(canvas, screen)
    elif surface == HOST_SURFACE_DIALOG:
        _desk(handle)[].paint_dialog_window(canvas, screen)
    else:
        _desk(handle)[].paint_git_window(canvas, screen)
    return _pack_surface(handle, surface, canvas^, cols, rows, out_ptr, cap)


def _surface_event(handle: Int, surface: Int, var event: Event, cols: Int, rows: Int) -> Int32:
    """Route ``event`` to the window ``surface``; the host action it makes
    (only the main, panels and dialog windows make one)."""
    var screen = Rect(0, 0, cols, rows)
    var action = Optional[String]()
    try:
        if surface == HOST_SURFACE_MAIN:
            if event.kind == EVENT_MOUSE:
                _desk(handle)[].take_mouse_fine(event)
            action = _desk(handle)[].handle_event(event, screen)
        elif surface == HOST_SURFACE_PANELS:
            _desk(handle)[].take_mouse_fine(event)
            action = _desk(handle)[].handle_panels_event(event, screen)
        elif surface == HOST_SURFACE_SETTINGS:
            _desk(handle)[].handle_settings_event(event, screen)
        elif surface == HOST_SURFACE_DIALOG:
            action = _desk(handle)[].handle_dialog_window_event(event, screen)
        elif surface == HOST_SURFACE_GIT:
            _desk(handle)[].handle_git_window_event(event, screen)
    except e:
        print("turbokod: surface", surface, "event:", String(e))
    return _action_code(action)


@export
def tk_desktop_surface_key(
    handle: Int, surface: Int, key: UInt32, mods: UInt8, cols: Int, rows: Int,
) abi("C") -> Int32:
    """A keystroke in the window ``surface`` (see
    ``tk_desktop_surface_layout``), with ``tk_desktop_key``'s Ctrl/Cmd
    canonicalization."""
    if handle == 0:
        return ACT_NONE
    return _surface_event(
        handle, surface, Event.key_event(_canon_ctrl_key(key, mods), mods),
        cols, rows,
    )


@export
def tk_desktop_surface_mouse(
    handle: Int, surface: Int, x: Int, y: Int, button: UInt8, pressed: UInt8,
    motion: UInt8, mods: UInt8, cols: Int, rows: Int, click_count: UInt8,
) abi("C") -> Int32:
    """A mouse event in the window ``surface``."""
    if handle == 0:
        return ACT_NONE
    return _surface_event(
        handle, surface, _mouse_event(x, y, button, pressed, motion, mods, click_count),
        cols, rows,
    )








# --- Settings window surface -------------------------------------------------
#
# The macOS host renders Settings in its own native window (like the floating
# panels): the main surface skips the in-grid overlay and stays interactive —
# which is what makes the live theme preview useful — while the host drives
# this surface. The host polls ``tk_desktop_settings_active`` each tick and
# opens/closes the NSWindow on transitions.


@export
def tk_desktop_set_settings_detached(handle: Int, on: Int) abi("C"):
    """Tell the Desktop the Settings view is rendered on a separate host
    window. The terminal frontend never sets this — there Settings is a
    movable/resizable in-grid dialog."""
    if handle == 0:
        return
    _desk(handle)[].set_settings_detached(on != 0)


@export
def tk_desktop_settings_active(handle: Int) abi("C") -> Int32:
    """1 while the Settings view is open. The host polls this per tick and
    shows/hides its settings window on transitions (the Mojo side opens via
    the menu action and closes via Esc / the Close button, so the host can't
    know without asking)."""
    if handle == 0:
        return Int32(0)
    # The native Settings window (macOS-style UI) stands in for this one.
    if _desk(handle)[].settings.active and not _desk(handle)[].settings_native():
        return Int32(1)
    return Int32(0)


@export
def tk_desktop_take_attention(handle: Int) abi("C") -> Int32:
    """Drain and return the count of attention events (a Claude session
    in a terminal pane finishing its turn, the debugger hitting a stop)
    since the last call. The host polls this every tick and, when the
    app isn't frontmost, bounces the Dock icon (``tk-tui`` rings the
    bell). Each event also stays unseen on the pane it came from, and so
    on the Dock badge (``tk_desktop_attention_unseen``), until the host
    calls ``tk_desktop_attention_seen``."""
    if handle == 0:
        return Int32(0)
    return Int32(_desk(handle)[].take_attention_events())


@export
def tk_desktop_attention_unseen(handle: Int) abi("C") -> Int32:
    """Pings this Desktop raised that the user hasn't seen yet — summed
    over the project windows, the Dock badge. A ping stays unseen until
    the host calls ``tk_desktop_attention_seen``."""
    if handle == 0:
        return Int32(0)
    return Int32(_desk(handle)[].attention_unseen())


@export
def tk_desktop_attention_seen(handle: Int, flash: Int) abi("C"):
    """The user is looking at this Desktop's window (its main or floating-
    panels window is key in the active app). ``flash=1`` when they just
    switched to it: each pane a ping came from gets an outline that fades
    out over a second (``tk_desktop_attention_flashes``)."""
    if handle == 0:
        return
    _desk(handle)[].mark_attention_seen(flash != 0)


@export
def tk_desktop_attention_flashes(
    handle: Int, panels: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The attention outlines the host draws (macOS and Mac OS 9 looks; the
    core paints them in cells otherwise) on the main window (``panels=0``)
    or the floating-panels window: an array of ``{kind, index, x, y, w, h,
    age}`` in cells, ``age`` ms into the ``ATTENTION_FLASH_MS`` fade (an
    age lower than last time is a fresh flash of the same pane). 0 when
    none is showing."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.host_pane_headers():
        return 0
    var flashes = desktop.attention_flashes(Rect(0, 0, cols, rows), panels != 0)
    if len(flashes) == 0:
        return 0
    var array = json_array()
    for ref flash in flashes:
        var object = json_object()
        object.put(String("kind"), json_int(flash.kind))
        object.put(String("index"), json_int(flash.index))
        _put_rect(object, flash.rect)
        object.put(String("age"), json_int(flash.age_ms))
        array.append(object)
    return _write_out(encode_json(array), out_ptr, cap)


@export
def tk_desktop_focus(handle: Int, on: Int, cols: Int, rows: Int) abi("C"):
    """The terminal's focus-in / focus-out report (``CSI I`` / ``CSI O``),
    from ``tk-tui``: the same ``EVENT_FOCUS_*`` the standalone terminal
    build feeds ``handle_event`` (autosave on focus-out, forwarding to
    the terminal panes, seeing pings on focus-in)."""
    if handle == 0:
        return
    try:
        _ = _desk(handle)[].handle_event(
            Event.focus_event(on != 0), Rect(0, 0, cols, rows),
        )
    except e:
        print("turbokod: tk_desktop_focus:", String(e))


comptime _REQ_PANEL_FOCUS = 1
comptime _REQ_PANEL_FRONT = 2
comptime _REQ_MAIN_FOCUS = 4
comptime _REQ_GIT_FRONT = 8
comptime _REQ_PANELS_FLOAT = 16


@export
def tk_desktop_take_window_requests(handle: Int, mask: Int) abi("C") -> Int32:
    """Drain the one-shot window requests in ``mask``.

    Returns the bits that were set. Each fires once and clears whether
    or not the host acts on it (docked panels have no window to raise),
    so it can't fire stale later. The bits:

    - 1: make the floating panel window key — the user opened a terminal
      pane, and the shell should be typeable without a click.
    - 2: ``orderFront`` the floating panel window, *without* ``makeKey``
      — a target run / test / debug (re)started, and its output should
      surface even when buried while keyboard focus stays in the editor.
    - 4: ``makeKeyAndOrderFront`` the main window — a deliberate
      open-at-line jump (an output-pane link click or a ``turbokod://``
      open) mustn't leave the code behind the panels.
    - 8: bring the git window forward (Git ▸ Local changes while it's up).
    - 16: open a floating panels' window — a panel was just floated while
      there's none — and allow floating (``tk_desktop_set_float_allowed``).
    """
    if handle == 0:
        return Int32(0)
    ref desktop = _desk(handle)[]
    var out = 0
    if (mask & _REQ_PANEL_FOCUS) != 0 and desktop.consume_panel_focus_request():
        out |= _REQ_PANEL_FOCUS
    if (mask & _REQ_PANEL_FRONT) != 0 and desktop.consume_panel_front_request():
        out |= _REQ_PANEL_FRONT
    if (mask & _REQ_MAIN_FOCUS) != 0 and desktop.consume_main_focus_request():
        out |= _REQ_MAIN_FOCUS
    if (mask & _REQ_GIT_FRONT) != 0 and desktop.consume_git_front_request():
        out |= _REQ_GIT_FRONT
    if (mask & _REQ_PANELS_FLOAT) != 0 and desktop.take_panels_float_request():
        out |= _REQ_PANELS_FLOAT
    return Int32(out)


@export
def tk_desktop_debug_stopped(handle: Int) abi("C") -> Int32:
    """1 while a DAP session is active and paused (stopped event received,
    not yet resumed). Backs ``TK_CAPTURE_WHEN=debug-stopped`` — the host's
    scripted-screenshot path polls this to know the debugger has actually
    hit its breakpoint before grabbing the frame (see scripts/screenshots.sh)."""
    if handle == 0:
        return Int32(0)
    if _desk(handle)[].dap.is_stopped():
        return Int32(1)
    return Int32(0)


@export
def tk_desktop_settings_close(handle: Int) abi("C"):
    """Close the Settings view — the host calls this when the user closes
    the settings window via its native close button (the reverse direction
    of ``tk_desktop_settings_active``)."""
    if handle == 0:
        return
    _desk(handle)[].close_settings()


@export
def tk_desktop_key(handle: Int, key: UInt32, mods: UInt8, cols: Int, rows: Int) abi("C") -> Int32:
    """``tk_desktop_surface_key`` on the main surface (tk-tui's entry)."""
    return tk_desktop_surface_key(handle, HOST_SURFACE_MAIN, key, mods, cols, rows)


@export
def tk_desktop_mod_key(handle: Int, mod_id: UInt32, pressed: UInt8) abi("C") -> Int32:
    """Bare modifier-key transition (press/release of a lone modifier,
    e.g. Option/Alt) from the AppKit host's ``flagsChanged``. The
    terminal frontend synthesizes these from ``CSI ... z`` sequences;
    the native host has to report them explicitly. Drives the editor's
    Alt-tap (selection⇄column toggle) and tap-then-hold (column-draw)
    gestures. ``mod_id`` is one of the ``MOD_KEY_*`` constants. The
    Desktop routes this straight to the focused editor and ignores the
    screen rect, so we pass an empty one."""
    if handle == 0:
        return ACT_NONE
    return _surface_event(
        handle, HOST_SURFACE_MAIN, Event.mod_key_event(mod_id, pressed != 0), 0, 0,
    )


@export
def tk_desktop_mouse(
    handle: Int, x: Int, y: Int, button: UInt8, pressed: UInt8, motion: UInt8,
    mods: UInt8, cols: Int, rows: Int, click_count: UInt8,
) abi("C") -> Int32:
    """``tk_desktop_surface_mouse`` on the main surface."""
    return tk_desktop_surface_mouse(
        handle, HOST_SURFACE_MAIN, x, y, button, pressed, motion, mods, cols, rows,
        click_count,
    )


@export
def tk_desktop_pointer_shape(handle: Int, x: Int, y: Int, cols: Int, rows: Int) abi("C") -> Int32:
    """``tk_desktop_surface_pointer_shape`` on the main surface (tk-tui's
    entry)."""
    return tk_desktop_surface_pointer_shape(handle, HOST_SURFACE_MAIN, x, y, cols, rows)


@export
def tk_desktop_surface_pointer_shape(
    handle: Int, surface: Int, x: Int, y: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """A ``host_abi.SHAPE_*`` code for the pointer at ``(x, y)`` on the main
    surface, the floating panels or the git window; the default arrow
    elsewhere."""
    if handle == 0:
        return Int32(0)
    var pos = Point(x, y)
    var screen = Rect(0, 0, cols, rows)
    if surface == HOST_SURFACE_MAIN:
        return shape_code(_desk(handle)[].pointer_shape_at(pos, screen))
    if surface == HOST_SURFACE_PANELS:
        return shape_code(_desk(handle)[].pointer_shape_panels(pos, screen))
    if surface == HOST_SURFACE_GIT and _desk(handle)[].local_changes.active:
        return shape_code(_desk(handle)[].local_changes.pointer_shape(pos))
    return Int32(0)


@export
def tk_desktop_surface_drop_paths(
    handle: Int, surface: Int, x: Int, y: Int, paths_ptr: Int, paths_len: Int,
    cols: Int, rows: Int,
) abi("C") -> Int32:
    """Host drag-and-drop of files onto the main surface or the floating
    panels. ``paths`` is a newline-separated list of absolute paths. If a
    terminal pane sits under cell ``(x, y)``, they're shell-escaped,
    space-joined (``escape_drop_paths``) and injected as a bracketed paste —
    so a shell or Claude session there receives them exactly as a terminal
    emulator's drag-to-insert would. 1 when a pane consumed the drop, else 0
    (the host then leaves the OS drag unhandled)."""
    if handle == 0 or (surface != HOST_SURFACE_MAIN and surface != HOST_SURFACE_PANELS):
        return Int32(0)
    var text = escape_drop_paths(string_from_address(paths_ptr, paths_len))
    if len(text.as_bytes()) == 0:
        return Int32(0)
    var pos = Point(x, y)
    var screen = Rect(0, 0, cols, rows)
    var done = _desk(handle)[].drop_text_on_pane(text, pos, screen) \
        if surface == HOST_SURFACE_MAIN \
        else _desk(handle)[].drop_text_on_floating_pane(text, pos, screen)
    return Int32(1) if done else Int32(0)


@export
def tk_desktop_surface_drop_target(
    handle: Int, surface: Int, x: Int, y: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Classify a drag-and-drop landing at cell ``(x, y)``: 1 = terminal
    pane, 2 = editor body (main surface only), 0 = nothing droppable. The
    host polls it during the drag (the copy / no-drop cursor) and on drop
    (terminal paste vs the editor's format-choice menu)."""
    if handle == 0:
        return Int32(0)
    var pos = Point(x, y)
    var screen = Rect(0, 0, cols, rows)
    if surface == HOST_SURFACE_MAIN:
        return Int32(_desk(handle)[].drop_target_at(pos, screen))
    if surface == HOST_SURFACE_PANELS:
        return Int32(_desk(handle)[].drop_target_panel_at(pos, screen))
    return Int32(0)






@export
def tk_desktop_insert_text(
    handle: Int, x: Int, y: Int, text_ptr: Int, text_len: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Insert ``text`` verbatim into the editor window under cell ``(x, y)``,
    placing the caret at the drop point first. Backs the editor branch of
    drag-and-drop: the host has already formatted the dropped path (full path /
    filename / project-relative) per the menu choice, so no escaping happens
    here. Returns 1 when an editor consumed it, else 0."""
    if handle == 0:
        return Int32(0)
    var text = string_from_address(text_ptr, text_len)
    if len(text.as_bytes()) == 0:
        return Int32(0)
    try:
        if _desk(handle)[].drop_text_on_editor(text, Point(x, y), Rect(0, 0, cols, rows)):
            return Int32(1)
    except e:
        print("turbokod: tk_desktop_insert_text:", String(e))
    return Int32(0)


@export
def tk_desktop_paste_target_is_editor(handle: Int) abi("C") -> Int32:
    """1 when a paste should go to an editor (an editor window is focused and
    no terminal pane / file tree has keyboard focus). The host checks this
    before offering the file-path paste menu — see ``tk_desktop_paste_text``."""
    if handle == 0:
        return Int32(0)
    return Int32(1) if _desk(handle)[].paste_target_is_editor() else Int32(0)


@export
def tk_desktop_paste_text(handle: Int, text_ptr: Int, text_len: Int) abi("C") -> Int32:
    """Insert ``text`` verbatim at the focused editor's caret. Backs the
    file-path paste menu (Cmd+V of a file copied in Finder): the host has
    formatted the path per the menu choice, like the editor drop branch but at
    the current cursor rather than a drop point. Returns 1 when handled."""
    if handle == 0:
        return Int32(0)
    var text = string_from_address(text_ptr, text_len)
    if len(text.as_bytes()) == 0:
        return Int32(0)
    try:
        if _desk(handle)[].insert_text_focused_editor(text):
            return Int32(1)
    except e:
        print("turbokod: tk_desktop_paste_text:", String(e))
    return Int32(0)


@export
def tk_desktop_paste_clipboard_text(handle: Int, text_ptr: Int, text_len: Int) abi("C") -> Int32:
    """Paste ``text`` into whatever owns keyboard focus — the host-driven
    counterpart to the in-core ``Cmd+V`` (``EDITOR_PASTE``) path. The Swift host
    reads the system pasteboard and Unicode-normalizes it to NFC before calling
    this, because macOS routinely hands out decomposed text (e.g. ``a`` + U+030A
    combining ring for ``å``); the bitmap font has no glyph for a lone combining
    mark, so an unnormalized paste renders as ``?``. Routes through the same
    focus logic as ``EDITOR_PASTE`` (terminal pane first, then editor, with
    line-clipboard handling). Returns 1 when something consumed the paste."""
    if handle == 0:
        return Int32(0)
    var text = string_from_address(text_ptr, text_len)
    return Int32(1) if _desk(handle)[].paste_text_into_focus(text) else Int32(0)


@export
def tk_desktop_set_host_owns_menu(handle: Int, on: Int) abi("C"):
    """Tell the Desktop a host frontend owns the menu surface.

    When ``on`` is non-zero, Desktop stops painting the in-grid menu bar
    and stops routing top-row mouse / Alt-letter mnemonic / Esc-prefix
    key events to it. The host is expected to mirror ``menu_bar`` into a
    native menu (via ``tk_desktop_menu_snapshot``) and dispatch picks
    via ``tk_desktop_menu_invoke``. Idempotent; call once after
    ``tk_desktop_new``.
    """
    if handle == 0:
        return
    _desk(handle)[].host_owns_menu = on != 0


@export
def tk_desktop_set_host_owns_shadows(handle: Int, on: Int) abi("C"):
    """Tell the Desktop a host frontend draws the editor body popups' drop
    shadows itself, as a real translucent layer over the live (smooth-scrolled)
    text. When ``on`` is non-zero the core stops baking the cell-darkening
    shadow under the minimap tooltip / LSP hover popup, and
    ``tk_editor_overlay_bounds`` reports the popup *box only* (no shadow strips)
    so the host can re-blit the box and paint the shadow over the body beneath
    it. Without it the baked shadow tears away from the body during a sub-cell
    smooth-scroll gesture. Idempotent; call once after ``tk_desktop_new``.
    """
    if handle == 0:
        return
    _desk(handle)[].host_owns_shadows = on != 0


@export
def tk_desktop_set_panels_focused(handle: Int, on: Int) abi("C"):
    """Tell the Desktop whether its floating panels' window is the key
    window, per frame like ``tk_desktop_set_host_focused``: the window's
    Turbo Vision frame is drawn with double lines while it is, and the
    keyboard is its panes' from when it becomes key
    (``Desktop.set_panels_focused``)."""
    if handle == 0:
        return
    _desk(handle)[].set_panels_focused(on != 0)


@export
def tk_desktop_set_host_focused(handle: Int, on: Int) abi("C"):
    """Tell the Desktop whether its host window currently owns the OS
    keyboard focus (is the key window).

    Each open project runs its own Desktop in its own native window; the
    caret should only blink in the key window. The host calls this
    per-frame for every view with ``on=1`` for the key window and ``0``
    for the rest, so background projects show a steady (non-blinking)
    caret. Defaults to focused, so the terminal frontend (single window)
    need not call it.
    """
    if handle == 0:
        return
    _desk(handle)[].set_host_focused(on != 0)


@export
def tk_desktop_refresh_git(handle: Int) abi("C"):
    """Force a git-state refresh: invalidate every editor's cached HEAD
    baseline so the change gutter re-diffs on the next paint, regardless of
    the cheap 1 Hz mtime poll. The host calls this on focus-gain (Cmd+Tab
    back) — the user may have run git operations or edited files in another
    app while we were backgrounded, and a worktree-only change doesn't move
    the ``.git/HEAD``/``.git/index`` mtimes the poll watches."""
    if handle == 0:
        return
    _desk(handle)[].force_git_refresh()


def _snap_field(mut buffer: List[UInt8], text: String):
    """One TAB-led field of a ``tk_desktop_menu_snapshot`` record."""
    buffer.append(UInt8(0x09))
    buffer.extend(text.as_bytes())


def _snap_flag(mut buffer: List[UInt8], v: Bool):
    """A boolean field, ``0`` / ``1``."""
    buffer.append(UInt8(0x09))
    buffer.append(UInt8(0x31) if v else UInt8(0x30))


@export
def tk_desktop_menu_snapshot(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Serialize the current ``menu_bar`` into a flat TSV-shaped buffer.

    The host re-reads this every tick and rebuilds its native menu when
    the content changes (the cheap detection is a hash over the buffer).
    Format is one record per line, fields TAB-separated, all ASCII-safe:

      ``M\\t<label>\\t<visible>\\t<is_system>\\t<right_aligned>\\n``
      ``I\\t<label>\\t<action>\\t<is_separator>\\t<checkable>\\t<checked>\\t<shortcut>\\t<mark>\\t<icon>\\n``

    Booleans render as ``0``/``1``; ``mark`` is the decimal
    ``MENU_MARK_*`` code (0 = none) for the alternate glyph in the check
    column; ``icon`` is an SF Symbol name or empty; missing strings render
    as empty fields. Items belong to the
    most-recently-emitted M record. Returns
    the length; one larger than ``cap`` means nothing was written and
    the host should grow its buffer and retry (``_write_bytes``).
    """
    if handle == 0:
        return 0
    ref bar = _desk(handle)[].menu_bar
    # Bytes, appended once: the host polls this every tick, and
    # ``text = text + …`` recopied the whole snapshot per field, on top of
    # a deep copy of each menu.
    var buffer = List[UInt8]()
    # Emit visible menus in painted left-to-right order — same rank-sorted
    # sequence the terminal frontend's MenuBar uses (system first, then
    # rank-ordered left-aligned, then right-aligned at the end). The host
    # appends them to NSMenu in this order, which puts e.g. Window second-
    # to-last (rank 90) and the project menu rightmost (right_aligned).
    var order = bar._display_order_indices()
    for ref ordered in order:
        ref m = bar.menus[ordered]
        buffer.append(UInt8(0x4D))  # 'M'
        _snap_field(buffer, m.label)
        _snap_flag(buffer, m.visible)
        _snap_flag(buffer, m.is_system)
        _snap_flag(buffer, m.right_aligned)
        buffer.append(UInt8(0x0A))
        for item_index in range(len(m.items)):
            ref it = m.items[item_index]
            buffer.append(UInt8(0x49))  # 'I'
            _snap_field(buffer, it.label)
            _snap_field(buffer, it.action)
            _snap_flag(buffer, it.is_separator)
            _snap_flag(buffer, it.checkable)
            _snap_flag(buffer, it.checked)
            _snap_field(buffer, it.shortcut)
            _snap_field(buffer, String(Int(it.mark)))
            _snap_field(buffer, it.icon)
            buffer.append(UInt8(0x0A))
    return _write_bytes(Span(buffer), out_ptr, cap)


@export
def tk_desktop_menu_invoke(
    handle: Int, action_ptr: Int, action_len: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Run the menu action identified by its action string.

    Mirrors what ``MenuBar.handle_mouse`` would have produced when the
    user clicked the item in the in-grid menu: routes through
    ``Desktop.dispatch_action`` and returns the host action code that
    ``handle_event``'s Swift caller already understands (see
    ``_action_code``). 0 means the action ran entirely inside the
    Desktop (no host follow-up needed).
    """
    if handle == 0:
        return ACT_NONE
    var action = string_from_address(action_ptr, action_len)
    if len(action.as_bytes()) == 0:
        return ACT_NONE
    var result = _desk(handle)[].dispatch_action(action, Rect(0, 0, cols, rows))
    # ``dispatch_action`` returns the *unhandled* action string back to
    # the host (so it can route framework-level actions like Quit / Open
    # via its own UI). Map that the same way handle_event does.
    return _action_code(result)


# --- macOS-style UI: native dialogs ---------------------------------------


def _native_dialog_json(ref desktop: Desktop) -> String:
    """The dialog the host should be showing natively, as JSON, or empty."""
    if not desktop.native_dialog_active():
        return String("")
    var object = json_object()
    if desktop.confirm_dialog.active:
        object.put(String("kind"), json_str(String("confirm")))
        object.put(String("message"), json_str(desktop.confirm_dialog.message))
        object.put(String("buttons"), json_string_array(desktop.confirm_dialog.labels))
        object.put(String("default"), json_int(desktop.confirm_dialog.default_index))
        object.put(
            String("destructive"),
            json_int(desktop.confirm_dialog.destructive_index()),
        )
    elif desktop.color_picker.active:
        object.put(String("kind"), json_str(String("color")))
        object.put(String("rgb"), json_int(desktop.color_picker.current_rgb_packed()))
        object.put(String("mode"), json_int(desktop.color_picker.mode))
    elif desktop.message_request_dialog.active:
        object.put(String("kind"), json_str(String("choice")))
        object.put(String("message"), json_str(desktop.message_request_dialog.message))
        object.put(
            String("actions"),
            json_string_array(desktop.message_request_dialog.actions),
        )
    elif desktop.native_prompt_active():
        object.put(String("kind"), json_str(String("prompt")))
        object.put(String("label"), json_str(desktop.prompt.label))
        object.put(String("text"), json_str(desktop.prompt.input.text))
        object.put(String("action"), json_str(desktop.native_prompt_action()))
    else:
        object.put(String("kind"), json_str(String("save_as")))
        object.put(String("dir"), json_str(desktop.save_as_dialog.browser.dir))
        object.put(String("name"), json_str(desktop.save_as_dialog.filename.text))
    return encode_json(object)


@export
def tk_desktop_native_dialog(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Describe the dialog the host should show as a native sheet (the
    macOS-style UI), as UTF-8 JSON with a ``kind`` of ``confirm`` /
    ``color`` / ``choice`` / ``prompt`` / ``save_as``. Returns the byte
    length: 0 when no such
    dialog is up, and a length larger than ``cap`` (nothing written) when
    the buffer is too small, so the host can grow it and retry."""
    if handle == 0:
        return 0
    return _write_out(_native_dialog_json(_desk(handle)[]), out_ptr, cap)


@export
def tk_desktop_native_dialog_up(handle: Int) abi("C") -> Int32:
    """1 when ``tk_desktop_native_dialog`` has a dialog to describe — the
    question without building its JSON."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].native_dialog_active() else 0


def _copy_out(bytes: Span[UInt8, _], n: Int, out_ptr: Int):
    """The first ``n`` of ``bytes`` into the host's buffer at ``out_ptr``."""
    if n <= 0 or out_ptr == 0:
        return
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr),
        src=bytes.unsafe_ptr(),
        count=n,
    )


def _write_clamped(text: String, out_ptr: Int, cap: Int) -> Int:
    """Copy as much of ``text`` as fits into the host's ``cap``-byte buffer
    and return how many bytes that was — for short values (a font name)
    the host reads into a fixed buffer without a retry."""
    var bytes = text.as_bytes()
    var n = min(len(bytes), cap)
    _copy_out(bytes, n, out_ptr)
    return max(n, 0)


def _write_bytes(bytes: Span[UInt8, _], out_ptr: Int, cap: Int) -> Int:
    """Copy ``bytes`` into the host's buffer. Returns their length; a
    length larger than ``cap`` means nothing was written and the host
    should grow the buffer and retry (Swift's ``readCoreData``)."""
    var length = len(bytes)
    if length == 0 or length > cap or out_ptr == 0:
        return length
    _copy_out(bytes, length, out_ptr)
    return length


def _write_out(text: String, out_ptr: Int, cap: Int) -> Int:
    """``_write_bytes`` for a string: the buffer contract every
    JSON-returning call shares."""
    return _write_bytes(text.as_bytes(), out_ptr, cap)


def _json_span(a: Int, b: Int) -> JsonValue:
    """``[a, b]``: a span of cells as the host reads it."""
    var array = json_array()
    array.append(json_int(a))
    array.append(json_int(b))
    return array^


@export
def tk_desktop_native_ui(handle: Int) abi("C") -> Int32:
    """1 while the macOS-style UI is on for this window's Desktop — the
    host shows its native tab strip only then."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].native_ui() else 0


@export
def tk_desktop_focused_file(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The focused editor's file and cursor line (0-based), for the host's
    Handoff activity: ``{"path": …, "row": n}``; 0 while no editor with a
    file has the focus."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var f = desktop.windows.focused
    if f < 0 or f >= len(desktop.windows.windows) or not desktop.windows.windows[f].is_editor:
        return 0
    ref editor = desktop.windows.windows[f].editor
    if len(editor.file_path.as_bytes()) == 0:
        return 0
    var object = json_object()
    object.put(String("path"), json_str(editor.file_path))
    object.put(String("row"), json_int(editor.selections[0].row))
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_platinum_ui(handle: Int) abi("C") -> Int32:
    """1 while the Mac OS 9 look is on for this window's Desktop — the host
    then draws the declarative dialogs, the confirms, the window chrome,
    the tab strip and the editor's scroll bar Platinum-style."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].platinum_ui() else 0


@export
def tk_desktop_tv_frame(handle: Int) abi("C") -> Int32:
    """1 while this window's Desktop wants the Turbo Vision project frame
    (``Desktop.tv_frame``): the host makes the window borderless and lays
    the grid inside a ``tk_desktop_layout_frame`` ring."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].tv_frame() else 0


@export
def tk_desktop_dialog_window(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The Turbo Vision look's dialog window (``Desktop.dialog_window``):
    the git view or a declarative dialog in a borderless window of its own,
    as JSON ``{"kind", "title", "cols", "rows", "resizable"}`` — its size
    in cells for a ``cols`` × ``rows`` project window. Nothing (0) while
    there's none. Same buffer contract as ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var kind = desktop.dialog_window()
    if len(kind.as_bytes()) == 0:
        return 0
    var size = desktop.dialog_window_size(Rect(0, 0, cols, rows))
    var object = json_object()
    object.put(String("kind"), json_str(kind))
    object.put(String("title"), json_str(desktop.dialog_window_title()))
    object.put(String("cols"), json_int(size[0]))
    object.put(String("rows"), json_int(size[1]))
    object.put(String("resizable"), json_bool(size[2]))
    return _write_out(encode_json(object), out_ptr, cap)


# --- the git view's window -----------------------------------------------------
#
# In the native app the git view is a non-modal window of its own. The macOS
# and Mac OS 9 looks draw it from ``tk_desktop_git``; the Turbo Vision look's
# is a borderless cell window the core paints, frame and all.


@export
def tk_desktop_git_window(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The Turbo Vision look's git window (``Desktop.git_window_open``) as JSON
    ``{"title"}``; nothing (0) while it isn't up. Same buffer contract as
    ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.git_window_open():
        return 0
    var object = json_object()
    object.put(String("title"), json_str(desktop.git_window_title()))
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_set_key_surface(handle: Int, surface: Int) abi("C"):
    """Which of the project's surfaces has the key window:
    ``HOST_SURFACE_MAIN``, ``HOST_SURFACE_PANELS``, or -1 for anything
    else (one of its dialog windows). The host reports it before
    dispatching an Edit-menu action, so a dialog open in a window of its
    own (Find / Replace, Settings) only takes Paste / Undo / … typed
    there, and a menu-bar chord replayed into the core reaches the
    focused tool pane in the floating panels."""
    if handle == 0:
        return
    _desk(handle)[].project_window_key = surface == HOST_SURFACE_MAIN \
        or surface == HOST_SURFACE_PANELS
    _desk(handle)[].panels_window_key = surface == HOST_SURFACE_PANELS


@export
def tk_desktop_set_git_window_key(handle: Int, on: Int) abi("C"):
    """Whether the git window (any look) is the key window."""
    if handle == 0:
        return
    _desk(handle)[].set_git_window_key(on != 0)


@export
def tk_desktop_set_git_docked(handle: Int, on: Int) abi("C"):
    """Whether the git window is docked over the project window rather
    than floating: the Turbo Vision look's dock box shows it."""
    if handle == 0:
        return
    _desk(handle)[].git_window_docked = on != 0


@export
def tk_desktop_layout_frame(
    handle: Int, cols: Int, rows: Int, zoomed: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Paint the project frame on the window's whole ``cols``x``rows`` grid
    (``Desktop.paint_frame``) and pack it like ``tk_desktop_layout``. Only
    the ring is meant to show; the Desktop's grid covers the rest."""
    if handle == 0 or out_ptr == 0 or cols <= 0 or rows <= 0:
        return 0
    var canvas = Canvas(cols, rows)
    _desk(handle)[].paint_frame(canvas, Rect(0, 0, cols, rows), zoomed != 0)
    return pack_canvas(canvas, cols, rows, out_ptr, cap)


@export
def tk_desktop_frame_info(handle: Int, cols: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The project frame's title row for a ``cols``-wide window, as JSON:
    ``{"path", "icon", "title": [a, b]}`` — the proxy icon's file (empty:
    none), the first of its two cells (-1: not painted) and the title's
    cell span. Same buffer contract as ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var span = desktop.frame_title_span(cols)
    var object = json_object()
    object.put(String("path"), json_str(desktop.frame_path()))
    object.put(String("icon"), json_int(span[0]))
    object.put(String("title"), _json_span(span[1], span[2]))
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_tabs(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The windows as tabs for the host's native tab strip, as JSON:
    ``{"focused": i, "tabs": [{"title", "path", "dirty"}, …]}`` in window
    index order (the index ``tk_desktop_tab_select`` / ``_close`` take).
    ``dirty`` means unsaved. Same buffer contract as
    ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    # Review hosts its changeset in a transient window that mustn't be a
    # tab (focusing another tab would suspend the review): no strip.
    if desktop.review.active:
        return 0
    var titles = compute_display_titles(desktop.windows.windows)
    var tabs = json_array()
    for window_index in range(len(desktop.windows.windows)):
        ref window = desktop.windows.windows[window_index]
        var t = json_object()
        t.put(String("title"), json_str(titles[window_index]))
        t.put(
            String("path"),
            json_str(window.editor.file_path if window.is_editor else String("")),
        )
        t.put(String("dirty"), json_bool(window.is_editor and window.editor.dirty))
        tabs.append(t)
    var object = json_object()
    object.put(String("focused"), json_int(desktop.windows.focused))
    object.put(String("tabs"), tabs)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_status_layout(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Where the last paint put the status bar's parts, in cell columns
    on the bottom row, so the host can redraw them as controls without
    moving a click target: ``{"git": [a, b], "message": [a, b],
    "targets": [[a, b, active], …]}``, each span ``[a, b)``, empty when
    nothing was painted. 0 while a full-screen modal covers the bar."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if desktop._fullscreen_modal_active():
        return 0
    ref status_bar = desktop.status_bar
    var targets = json_array()
    for ref tab_hit in status_bar._tab_hits:
        var array = json_array()
        array.append(json_int(tab_hit.start_x))
        array.append(json_int(tab_hit.end_x))
        array.append(json_bool(tab_hit.index == status_bar.active_tab))
        targets.append(array)
    var git = _json_span(status_bar._git_start_x, status_bar._git_end_x)
    var msg = _json_span(status_bar._message_start_x, status_bar._message_end_x)
    var object = json_object()
    object.put(String("git"), git)
    object.put(String("message"), msg)
    object.put(String("targets"), targets)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_tab_select(
    handle: Int, index: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Focus window ``index`` (a click on its tab)."""
    if handle == 0:
        return ACT_NONE
    return _action_code(_desk(handle)[].dispatch_action(
        WINDOW_FOCUS_PREFIX + String(index), Rect(0, 0, cols, rows),
    ))


@export
def tk_desktop_tab_close(handle: Int, index: Int) abi("C"):
    """Close window ``index`` (its tab's close button); unsaved work raises
    the usual Cancel / Delete / Save question first."""
    if handle == 0:
        return
    _desk(handle)[].close_tab(index)


# --- macOS-style UI: merge (file changed on disk under unsaved edits) --------


@export
def tk_desktop_merge(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The merge view for the native sheet: ``{file, current, conflicts:
    [{ours, theirs, before, after, choice, edited}]}`` — line lists, with
    up to three agreed lines of context either side. 0 when it isn't up
    natively."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.native_merge_active():
        return 0
    ref m = desktop.merge_view
    var object = json_object()
    object.put(String("file"), json_str(m.file_path))
    object.put(String("current"), json_int(m.current))
    var cs = json_array()
    var conflict_index = 0
    for region_index in range(len(m.regions)):
        guard case .conflict(ref ours, ref theirs, _) = m.regions[region_index] else:
            continue
        var c = json_object()
        c.put(String("ours"), json_string_array(ours))
        c.put(String("theirs"), json_string_array(theirs))
        var before = json_array()
        if region_index > 0:
            if case .stable(ref ls) = m.regions[region_index - 1]:
                before = json_string_array(ls[max(0, len(ls) - 3):])
        var after = json_array()
        if region_index + 1 < len(m.regions):
            if case .stable(ref ls) = m.regions[region_index + 1]:
                after = json_string_array(ls[:min(3, len(ls))])
        c.put(String("before"), before)
        c.put(String("after"), after)
        c.put(String("choice"), json_int(m.states[conflict_index].choice))
        c.put(String("edited"), json_string_array(m.states[conflict_index].edited_lines))
        cs.append(c)
        conflict_index += 1
    object.put(String("conflicts"), cs)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_merge_choose(
    handle: Int, conflict_index: Int, choice: Int, ptr: Int, n: Int,
) abi("C"):
    """Resolve conflict ``conflict_index``: 1 yours, 2 on disk, 3 both, 4 edited (the
    JSON string array carries the edited lines)."""
    if handle == 0:
        return
    var edited = List[String]()
    if choice == 4:
        try:
            var a = parse_json(string_from_address(ptr, n))
            for ref element in a.arr_v:
                edited.append(element.as_str())
        except:
            return
    _desk(handle)[].merge_view.native_choose(conflict_index, choice, edited^)


@export
def tk_desktop_merge_finish(
    handle: Int, apply: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Apply (1) or postpone (0). Returns 0 when Apply was refused because
    a conflict has no choice yet."""
    if handle == 0:
        return 0
    try:
        return 1 if _desk(handle)[].native_merge_finish(
            apply != 0, Rect(0, 0, cols, rows),
        ) else 0
    except:
        return 0


# --- macOS-style UI: Git history ----------------------------------------------


@export
def tk_desktop_history(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Git ▸ History (of a file or a selection) for the native sheet:
    ``{title, selected, entries: [[sha, author, date, subject, pushed]]}``
    — patches come one at a time from ``tk_desktop_history_patch``. 0 when
    it isn't up natively."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.native_history_active():
        return 0
    ref hs = desktop.history
    var object = json_object()
    object.put(String("title"), json_str(hs.title))
    object.put(String("selected"), json_int(hs.list.selected))
    var es = json_array()
    for ref entry in hs.entries:
        var array = json_array()
        array.append(json_str(entry.short_sha))
        array.append(json_str(entry.author))
        array.append(json_str(entry.date))
        array.append(json_str(entry.subject))
        array.append(json_bool(entry.is_pushed))
        es.append(array)
    object.put(String("entries"), es)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_history_patch(
    handle: Int, index: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Entry ``index``'s patch text (raw ``git log -p`` output)."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.native_history_active() or index < 0 \
            or index >= len(desktop.history.entries):
        return 0
    return _write_out(desktop.history.entries[index].patch, out_ptr, cap)


@export
def tk_desktop_history_act(handle: Int, op: Int, index: Int) abi("C"):
    """``op`` 0 selects entry ``index``, 1 closes the history."""
    if handle == 0:
        return
    ref desktop = _desk(handle)[]
    if op == 0:
        desktop.native_history_select(index)
    elif op == 1:
        desktop.history.close()


# --- macOS-style UI: file tree ------------------------------------------------


def _tree_json(ref tree: FileTree, screen: Rect) -> String:
    var r = tree.content_rect(screen)
    var object = json_object()
    _put_rect(object, r)
    object.put(String("root"), json_str(tree.root))
    object.put(String("selected"), json_int(tree.selected))
    object.put(String("focused"), json_bool(tree.focused))
    var es = json_array()
    for ref entry in tree.entries:
        var row = json_array()
        row.append(json_str(entry.name))
        row.append(json_int(entry.depth))
        row.append(json_bool(entry.is_dir))
        row.append(json_bool(entry.is_expanded))
        row.append(json_bool(tree.is_modified(entry.path)))
        row.append(json_str(entry.path))
        es.append(row)
    object.put(String("entries"), es)
    return encode_json(object)


def _review_tree_shown(ref desktop: Desktop) -> Bool:
    return desktop.native_review_reviewing() and desktop.review_tree.visible


def _tree_stamp(ref tree: FileTree, screen: Rect, which: Int) -> Int:
    """Folds everything ``_tree_json`` reads into one Int (FNV-1a over
    the fields): the listing's version, selection, focus and rect."""
    var r = tree.content_rect(screen)
    var hash = fnv_int(fnv_start(), which)
    hash = fnv_int(hash, tree.entries_version)
    hash = fnv_int(hash, tree.selected)
    hash = fnv_int(hash, 1 if tree.focused else 0)
    hash = fnv_int(hash, r.a.x)
    hash = fnv_int(hash, r.a.y)
    hash = fnv_int(hash, r.width())
    hash = fnv_int(hash, r.height())
    # Never 0: that's "no tree".
    return Int(hash | 1)


@export
def tk_desktop_tree_stamp(handle: Int, cols: Int, rows: Int) abi("C") -> Int:
    """A stamp of the tree ``tk_desktop_tree`` would return: equal stamps
    mean an equal payload, so the host skips the fetch. 0 when no tree is
    shown natively."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var screen = Rect(0, 0, cols, rows)
    if _review_tree_shown(desktop):
        return _tree_stamp(desktop.review_tree, screen, 2)
    if not desktop.native_tree_shown():
        return 0
    return _tree_stamp(desktop.file_tree, screen, 1)


@export
def tk_desktop_tree(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The file tree for the native source list laid over its cells —
    the project tree, or while reviewing the changeset's file list:
    ``{x, y, w, h}`` (the listing's cell rect, separator excluded),
    ``root``, ``selected``, ``focused`` and ``entries: [[name, depth,
    is_dir, expanded, modified, path]]``. 0 when no tree is shown
    natively. Same buffer contract as ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var screen = Rect(0, 0, cols, rows)
    if _review_tree_shown(desktop):
        return _write_out(_tree_json(desktop.review_tree, screen), out_ptr, cap)
    if not desktop.native_tree_shown():
        return 0
    return _write_out(_tree_json(desktop.file_tree, screen), out_ptr, cap)


@export
def tk_desktop_tree_act(handle: Int, op: Int, index: Int, x: Int, y: Int) abi("C"):
    """A native tree row was acted on: ``op`` 0 select, 1 expand / collapse,
    2 open (file) or toggle (directory), 3 context menu anchored at cell
    ``x``, ``y``. While reviewing it acts on the changeset's file list
    (opening a file reviews it; there is no context menu)."""
    if handle == 0:
        return
    ref desktop = _desk(handle)[]
    if _review_tree_shown(desktop):
        if op == 0:
            desktop.review_tree.native_select(index)
        elif op == 1:
            desktop.review_tree.native_toggle(index)
        elif op == 2:
            desktop.review_tree.native_open(index)
            desktop._review_tree_drain()
        return
    if op == 0:
        desktop.file_tree.native_select(index)
        desktop.native_tree_focus()
    elif op == 1:
        desktop.file_tree.native_toggle(index)
    elif op == 2:
        desktop.file_tree.native_open(index)
    elif op == 3:
        desktop.native_tree_menu(index, Point(x, y))


# --- macOS-style / Mac OS 9 UI: host-drawn framework chrome ---------------------


@export
def tk_desktop_chat_focus(handle: Int, dir_ptr: Int, dir_len: Int) abi("C"):
    """The user clicked in the host's view of the Claude chat on the session
    in ``dir``: its pane gets the keyboard, as a click on its cells gives
    it."""
    if handle == 0:
        return
    _desk(handle)[].focus_chat(string_from_address(dir_ptr, dir_len))


@export
def tk_desktop_host_items(
    handle: Int, surface: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The last frame's framework chrome on ``surface`` (``HOST_SURFACE_*``:
    0 project window, 1 floating panels, 2 Settings, 3 dialog, 4 git) for
    the host to draw in its look (``canvas.HostItem``): an array of
    ``{kind, x, y, w, h, side, active, ka, kb, fg, bg, tag}`` — ``kind``
    (``HostKind.name``) ``"split"`` / ``"vscroll"`` / ``"hscroll"`` /
    ``"test_header"`` / ``"test_list"`` / ``"test_detail"`` / ``"ui"`` /
    ``"chat"`` (``label`` its session's directory, ``active`` focused) /
    ``"image"`` (``label`` the image file; ``ka`` .. ``kb`` the whole
    picture's top and bottom, the rect the part on screen) /
    ``"dock_tab"`` (with its ``label``, a side strip's tab: ``side`` is the
    left edge, ``active`` the panel focused); ``tag`` the instance the host
    asks the core about (a test results view, a ``"ui"`` pane, a dock
    tab's panel), 0 otherwise; the rect in thousandths of
    a cell; ``visible``, when something was painted over part of it, the
    ``[x, y, w, h]`` parts it shows in (same units: draw only there), an
    item painted over entirely being left out; a split's orientation (``side``: halves left / right) and
    whether it's dragged; a scroll bar's thumb span along it (``ka`` ..
    ``kb``, same units); the colors the core would have used (0xRRGGBB).
    Draw-only: the cells under an item take the mouse. 0 when none."""
    if handle == 0 or surface < 0 or surface >= HOST_SURFACES:
        return 0
    ref desktop = _desk(handle)[]
    var array = json_array()
    for ref it in desktop.host_items[surface]:
        var object = json_object()
        object.put(String("kind"), json_str(it.kind.name()))
        if it.kind == HOST_DOCK_TAB or it.kind == HOST_CHAT or it.kind == HOST_IMAGE:
            object.put(String("label"), json_str(it.label))
        object.put(String("x"), json_int(it.x))
        object.put(String("y"), json_int(it.y))
        object.put(String("w"), json_int(it.w))
        object.put(String("h"), json_int(it.h))
        object.put(String("side"), json_bool(it.side_by_side))
        object.put(String("active"), json_bool(it.active))
        object.put(String("ka"), json_int(it.knob_a))
        object.put(String("kb"), json_int(it.knob_b))
        object.put(String("fg"), json_int(_attr_rgb(desktop, it.attr, True)))
        object.put(String("bg"), json_int(_attr_rgb(desktop, it.attr, False)))
        object.put(String("tag"), json_int(it.tag))
        if len(it.visible) > 0:
            var parts = json_array()
            for ref part in it.visible:
                var rect = json_array()
                rect.append(json_int(part.a.x))
                rect.append(json_int(part.a.y))
                rect.append(json_int(part.width()))
                rect.append(json_int(part.height()))
                parts.append(rect)
            object.put(String("visible"), parts)
        array.append(object)
    if array.array_len() == 0:
        return 0
    return _write_out(encode_json(array), out_ptr, cap)


def _put_rect(mut object: JsonValue, rect: Rect):
    """``rect`` as cell ``x`` / ``y`` / ``w`` / ``h`` fields of ``object``."""
    object.put(String("x"), json_int(rect.a.x))
    object.put(String("y"), json_int(rect.a.y))
    object.put(String("w"), json_int(rect.width()))
    object.put(String("h"), json_int(rect.height()))


def _attr_rgb(ref desktop: Desktop, attr: Attr, fg: Bool) -> Int:
    """``attr``'s foreground or background as 0xRRGGBB, through the theme."""
    if fg:
        if (attr.color_mode & FG_TRUECOLOR) != 0:
            return Int(attr.fg_rgb)
        return Int(desktop.active_theme.palette[Int(attr.fg)])
    if (attr.color_mode & BG_TRUECOLOR) != 0:
        return Int(attr.bg_rgb)
    return Int(desktop.active_theme.palette[Int(attr.bg)])


# --- macOS-style / Mac OS 9 UI: the test results view -------------------------


@export
def tk_desktop_test_results(
    handle: Int, tag: Int, generation: Int, version: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The test results view ``tag`` (from its host items) for the native
    header and list: ``TestResultsView.native_state`` — the tests changed
    since ``version`` of run ``generation`` the host already has (pass -1
    for everything), with the progress and selection. 0 when there's no
    such view."""
    if handle == 0:
        return 0
    var o = _desk(handle)[].native_test_state(tag, generation, version)
    if o.is_null():
        return 0
    return _write_out(encode_json(o), out_ptr, cap)


@export
def tk_desktop_test_detail(handle: Int, tag: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The selected test of results view ``tag`` for the native detail
    (``TestResultsView.native_detail``). 0 when there's no such view."""
    if handle == 0:
        return 0
    var o = _desk(handle)[].native_test_detail(tag)
    if o.is_null():
        return 0
    return _write_out(encode_json(o), out_ptr, cap)


@export
def tk_desktop_test_results_act(
    handle: Int, tag: Int, op: Int, index: Int, ptr: Int, n: Int,
) abi("C"):
    """A native results view's action: ``op`` 0 select test ``index``, 1
    open test ``index``, 2 open the file (string) at line ``index``, 3 open
    the URL (string). The pane takes the keyboard either way."""
    if handle == 0:
        return
    _desk(handle)[].native_test_act(tag, op, index, string_from_address(ptr, n))


# --- macOS-style UI: editor scroller --------------------------------------------


@export
def tk_desktop_editor_scroller(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The focused editor's vertical scroll for a native overlay scroller
    (frameless tabbed editors have no grid scroll bar): ``{win, x, y, w, h,
    cur, max}`` — the editor's interior cells and its position / maximum
    in visual rows × 1000 (wrap-aware). Drive it with
    ``tk_editor_minimap_to``. 0 when there's nothing to show."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.host_tabs() or not desktop.windows.tabbed \
            or not desktop.windows.focused_is_editor() \
            or desktop._fullscreen_modal_active() or desktop.history.active \
            or desktop.merge_view.active or desktop.review.active:
        return 0
    var window = desktop.windows.focused
    var r = desktop.windows.windows[window].interior()
    var m = desktop.smooth_begin(window)
    var object = json_object()
    object.put(String("win"), json_int(window))
    _put_rect(object, r)
    object.put(String("cur"), json_int(Int(m[0] * 1000.0)))
    object.put(String("max"), json_int(Int(m[1] * 1000.0)))
    # The editor background, so the knob can contrast with it.
    object.put(String("bg"), json_int(Int(desktop.active_theme.palette[Int(EDITOR_BG)])))
    return _write_out(encode_json(object), out_ptr, cap)


# --- macOS-style UI: tool-pane headers -----------------------------------------


def _pane_json(
    kind: Int, index: Int, rect: Rect, title: String, focused: Bool,
    ref dock: PanelDock, hint: String,
) -> JsonValue:
    var object = json_object()
    object.put(String("kind"), json_int(kind))
    object.put(String("index"), json_int(index))
    object.put(String("x"), json_int(rect.a.x))
    object.put(String("y"), json_int(rect.a.y))
    object.put(String("w"), json_int(rect.width()))
    object.put(String("h"), json_int(min(dock.header_rows(), rect.height())))
    object.put(String("title"), json_str(title))
    object.put(String("focused"), json_bool(focused))
    object.put(String("state"), json_int(Int(dock.state)))
    object.put(String("hint"), json_str(hint))
    object.put(String("close"), json_bool(len(dock.close_button_id.as_bytes()) > 0))
    var cmds = json_array()
    for ref command in dock.commands:
        # The grid draws ``[Label]``; a native button wants just the label.
        var label = command.label
        var bytes = label.as_bytes()
        if len(bytes) >= 2 and bytes[0] == 0x5B and bytes[len(bytes) - 1] == 0x5D:
            label = byte_slice(label, 1, len(bytes) - 1)
        var c = json_array()
        c.append(json_str(label))
        c.append(json_str(command.id))
        cmds.append(c)
    object.put(String("commands"), cmds)
    return object^


def _pane_slot_json(ref desktop: Desktop, slot: PanelSlot) -> JsonValue:
    if slot.kind == PANEL_KIND_TERMINAL:
        ref t = desktop.terminal_panes[slot.index]
        return _pane_json(
            Int(DOCK_TERMINAL), slot.index, slot.rect, t.header_title(), t.focused,
            t.dock, String("T"),
        )
    if slot.kind == PANEL_KIND_DEBUG:
        return _pane_json(
            Int(DOCK_DEBUG_PANE), 0, slot.rect, desktop.debug_pane.header_title(),
            desktop.debug_pane.focused, desktop.debug_pane.dock, String("9"),
        )
    if slot.kind == PANEL_KIND_FIND_RESULTS:
        return _pane_json(
            Int(DOCK_FIND_RESULTS_PANE), 0, slot.rect,
            desktop.find_results_pane.header_title(), desktop.find_results_pane.focused,
            desktop.find_results_pane.dock, String(""),
        )
    if slot.kind == PANEL_KIND_TASKS:
        return _pane_json(
            Int(DOCK_TASKS_PANE), 0, slot.rect, desktop.tasks_pane.header_title(),
            desktop.tasks_pane.focused, desktop.tasks_pane.dock, String(""),
        )
    return _pane_json(
        Int(DOCK_TEST_PANE), 0, slot.rect, desktop.test_pane.header_title(),
        desktop.test_pane.focused, desktop.test_pane.dock, String(""),
    )


def _write_panes(
    ref desktop: Desktop, slots: List[PanelSlot], out_ptr: Int, cap: Int,
) -> Int:
    var array = json_array()
    for ref slot in slots:
        if not slot.rect.is_empty():
            array.append(_pane_slot_json(desktop, slot))
    if array.array_len() == 0:
        return 0
    return _write_out(encode_json(array), out_ptr, cap)


@export
def tk_desktop_panes(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The docked tool panes' headers for the native overlay: an array of
    ``{kind, index, x, y, w, h, title, focused, state, hint, close, commands:
    [[label, id]]}`` (the header is the ``handle`` rows from ``y``). 0 when panes
    don't get native headers."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.host_docked_pane_headers():
        return 0
    return _write_panes(desktop, desktop._dock_slots(Rect(0, 0, cols, rows)), out_ptr, cap)


@export
def tk_desktop_panels_panes(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """``tk_desktop_panes`` for the floating-panels window: the same
    headers, at the panes' rows in that window's ``cols`` × ``rows``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.host_floating_pane_headers():
        return 0
    return _write_panes(
        desktop, desktop._panel_window_slots(Rect(0, 0, cols, rows)), out_ptr, cap,
    )


@export
def tk_desktop_pane_act(
    handle: Int, kind: Int, index: Int, op: Int, ptr: Int, n: Int,
) abi("C"):
    """A native pane header control: ``op`` 0 focus, 1 close, 2 minimize /
    restore, 3 maximize / restore, 4 run the command whose id is the
    string."""
    if handle == 0:
        return
    _desk(handle)[].native_pane_act(UInt8(kind), index, op, string_from_address(ptr, n))


# --- macOS-style UI: debug pane inspect tables ---------------------------------


def _split_at(text: String, sep: String) -> Tuple[String, String]:
    """``text`` cut at the first ``sep``: (before, after), or (text, "")."""
    var at = text.find(sep).or_else(-1)
    if at < 0:
        return (text, String(""))
    var length = len(text.as_bytes())
    return (
        byte_slice(text, 0, at),
        byte_slice(text, at + len(sep.as_bytes()), length),
    )


@export
def tk_desktop_debug_inspect(
    handle: Int, panels: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The debug pane's Stack / Locals / Watches for native tables laid
    over their cells: ``{x, y, w, h, output, focused, status, frames: [[row, name,
    location, subtle, current]], vars: [[row, kind, name, value, type,
    depth, expandable, expanded]]}``. ``row`` indexes the pane's rows (for
    ``tk_desktop_debug_inspect_act``); ``kind`` is 0 a section title, 2 a
    variable, 3 a watch; ``output`` says the rect's last row is the
    Output divider; the first row is the status caption when ``status``
    isn't empty. ``panels`` 1 asks for the floating-panels window, 0 for
    the main one; ``cols`` × ``rows`` is that surface. 0 when the grid
    draws them, or the pane is on the other surface."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    ref p = desktop.debug_pane
    var r = p.native_rect
    if not p.visible or not p.host_inspect or r.is_empty() \
            or desktop._is_floating(desktop.debug_pane.dock) != (panels != 0):
        return 0
    var pane_bottom = desktop.debug_pane_rect(Rect(0, 0, cols, rows)).b.y
    if panels != 0:
        var slots = desktop._panel_window_slots(Rect(0, 0, cols, rows))
        for ref slot in slots:
            if slot.kind == PANEL_KIND_DEBUG:
                pane_bottom = slot.rect.b.y
    var object = json_object()
    _put_rect(object, r)
    object.put(String("output"), json_bool(r.b.y < pane_bottom))
    object.put(String("focused"), json_bool(p.focused))
    object.put(String("status"), json_str(p.status_text))
    var frames = json_array()
    var vars = json_array()
    var stack_section = True
    var seen_header = False
    for row_index in range(len(p.rows)):
        ref row = p.rows[row_index]
        if row.kind == PANE_ROW_BLANK:
            continue
        if row.kind == PANE_ROW_HEADER:
            if not seen_header:
                seen_header = True     # "Stack" — the table's own header
                continue
            stack_section = False
        if row.kind == PANE_ROW_FRAME and stack_section:
            # ``text`` is the padded name, two spaces, then the location.
            var loc = String("")
            var at = row.text.rfind(String("  ")).or_else(-1)
            if at >= 0:
                loc = String(byte_slice(
                    row.text, at + 2, len(row.text.as_bytes()),
                ).strip())
            var f = json_array()
            f.append(json_int(row_index))
            f.append(json_str(row.type_name))
            f.append(json_str(loc))
            f.append(json_bool(row.expanded))
            f.append(json_bool(row.depth == p.current_frame_index))
            frames.append(f)
            continue
        stack_section = False
        var v = json_array()
        v.append(json_int(row_index))
        v.append(json_int(row.kind.wire()))
        if row.kind == PANE_ROW_HEADER:
            v.append(json_str(row.text))
            v.append(json_str(String("")))
        else:
            var parts = _split_at(row.text, String(" = "))
            v.append(json_str(parts[0]))
            v.append(json_str(parts[1]))
        v.append(json_str(row.type_name))
        v.append(json_int(row.depth))
        v.append(json_bool(row.kind == PANE_ROW_VARIABLE and row.ref_id != 0))
        v.append(json_bool(row.expanded))
        vars.append(v)
    object.put(String("frames"), frames)
    object.put(String("vars"), vars)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_debug_inspect_act(
    handle: Int, op: Int, row: Int, ptr: Int, n: Int,
) abi("C"):
    """A native inspect table's action: ``op`` 0 select the frame at
    ``row``, 1 expand / collapse the variable at ``row``, 2 remove the
    watch at ``row``, 3 add the string as a watch, 4 just focus the
    pane."""
    if handle == 0:
        return
    _desk(handle)[].native_debug_act(op, row, string_from_address(ptr, n))


# --- macOS-style UI: review mode ----------------------------------------------


@export
def tk_desktop_review(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Review mode for the native host. Picking: ``{mode: "picker", tab,
    labels, pushed, cursor}`` (``pushed[i]`` false for a commit that isn't
    on a remote). Reviewing: ``{mode: "reviewing", title, files:
    [[path, added, deleted]], current_file, change_index, change_total, num,
    den, editable, bar: {x, y, w, h}}`` with ``bar`` the toolbar row's
    cells to overlay. 0 when review isn't up natively."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    ref review = desktop.review
    var object = json_object()
    if desktop.native_review_picker():
        object.put(String("mode"), json_str(String("picker")))
        object.put(String("tab"), json_int(review.picker_tab))
        object.put(String("labels"), json_string_array(review.picker_labels))
        var pushed = json_array()
        for ref pushed_row in review.picker_pushed:
            pushed.append(json_bool(pushed_row))
        object.put(String("pushed"), pushed)
        object.put(String("cursor"), json_int(max(review.picker_list.selected, 0)))
        return _write_out(encode_json(object), out_ptr, cap)
    if not desktop.native_review_reviewing():
        return 0
    object.put(String("mode"), json_str(String("reviewing")))
    object.put(String("title"), json_str(review.title))
    var files = json_array()
    for file_index in range(review.file_count()):
        var f = json_array()
        f.append(json_str(review.files[file_index].path))
        f.append(json_bool(review.files[file_index].added))
        f.append(json_bool(review.files[file_index].deleted))
        files.append(f)
    object.put(String("files"), files)
    object.put(String("cur_file"), json_int(review.current_file))
    object.put(String("change_index"), json_int(review.change_index))
    object.put(String("change_total"), json_int(review.change_total))
    var p = desktop.native_review_progress()
    object.put(String("num"), json_int(p[0]))
    object.put(String("den"), json_int(p[1]))
    object.put(String("editable"), json_bool(review.is_editable()))
    var bar = json_object()
    bar.put(String("x"), json_int(0))
    # Two rows: the toolbar row plus the one ``_review_body_rect`` keeps
    # free above it for the native bar's controls.
    bar.put(String("y"), json_int(rows - 2))
    bar.put(String("w"), json_int(cols))
    bar.put(String("h"), json_int(2))
    object.put(String("bar"), bar)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_review_act(handle: Int, op: Int, arg: Int) abi("C"):
    """Review actions: ``op`` 0 show picker tab ``arg``, 1 review picker
    row ``arg``, 2 cancel / end the review, 3 next change, 4 previous
    change, 5 review changeset file ``arg``."""
    if handle == 0:
        return
    ref desktop = _desk(handle)[]
    if op == 0:
        desktop.native_review_tab(arg)
    elif op == 1:
        desktop.native_review_pick(arg)
    elif op == 2:
        desktop.native_review_close()
    elif op == 3:
        desktop.native_review_nav(1)
    elif op == 4:
        desktop.native_review_nav(-1)
    elif op == 5:
        desktop.native_review_file(arg)


# --- macOS-style UI: find bar -----------------------------------------------


@export
def tk_desktop_take_find_request(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """One-shot: Find / Replace was asked for, so show the find bar —
    ``{mode: find|replace, seed, case, word, regex}``. 0 when nothing is
    pending; the request is kept until it fits the buffer."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if len(desktop.native_find_request.as_bytes()) == 0:
        return 0
    var object = json_object()
    object.put(String("mode"), json_str(desktop.native_find_request))
    object.put(String("seed"), json_str(desktop.native_find_seed))
    object.put(String("case"), json_bool(desktop._last_search_opts.case_sensitive))
    object.put(String("word"), json_bool(desktop._last_search_opts.whole_word))
    object.put(String("regex"), json_bool(desktop._last_search_opts.regex))
    var n = _write_out(encode_json(object), out_ptr, cap)
    if n > 0 and n <= cap:
        desktop.native_find_request = String("")
    return n


@export
def tk_desktop_find(handle: Int, ptr: Int, n: Int) abi("C"):
    """Run a find bar button: ``{op, find, replace, case, word, regex}``."""
    if handle == 0:
        return
    try:
        var o = parse_json(string_from_address(ptr, n))
        var opts = SearchOptions(
            json_get_bool(o, String("case"), False),
            json_get_bool(o, String("word"), False),
            json_get_bool(o, String("regex"), False),
        )
        _desk(handle)[].native_find(
            json_get_string(o, String("op")),
            json_get_string(o, String("find")),
            json_get_string(o, String("replace")),
            opts,
        )
    except e:
        print("turbokod: tk_desktop_find:", String(e))


# --- macOS-style UI: popup menus --------------------------------------------


@export
def tk_desktop_popup(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The anchored popup (editor / tab context menu, spelling, test
    gutter, diagnostic, LSP status) the host shows as an ``NSMenu``:
    ``{kind, x, y, surface?, items: [{label, code, enabled, separator?}]}``
    with ``x`` / ``y`` the anchor cell — in the floating panels' window
    when ``surface`` is ``"panels"``, else the main window. 0 when none is
    up. Same buffer contract as
    ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var kind = desktop.native_popup_kind()
    if len(kind.as_bytes()) == 0:
        return 0
    var object = json_object()
    object.put(String("kind"), json_str(kind))
    var at = desktop.native_popup_anchor()
    object.put(String("x"), json_int(at.x))
    object.put(String("y"), json_int(at.y))
    if desktop.popup_on_panels():
        # The anchor is in the floating panels' window's cells.
        object.put(String("surface"), json_str(String("panels")))
    var items = json_array()
    var rows = desktop.native_popup_items()
    for ref row in rows:
        var it = json_object()
        it.put(String("label"), json_str(row.label))
        it.put(String("code"), json_int(row.code))
        it.put(String("enabled"), json_bool(row.enabled))
        if len(row.icon.as_bytes()) > 0:
            it.put(String("icon"), json_str(row.icon))
        if row.is_separator():
            it.put(String("separator"), json_bool(True))
        items.append(it)
    object.put(String("items"), items)
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_popup_choose(handle: Int, code: Int) abi("C") -> Int32:
    """The native popup closed with item ``code`` picked (0 = dismissed).
    Returns a host action code."""
    if handle == 0:
        return ACT_NONE
    try:
        return _action_code(_desk(handle)[].native_popup_choose(code))
    except:
        return ACT_NONE


# --- macOS-style UI: the git view ---------------------------------------------


def _git_state_json(mut desktop: Desktop) -> String:
    if not desktop.native_git_active():
        return String("")
    ref g = desktop.local_changes
    var object = json_object()
    object.put(String("look"), json_str(
        String("platinum") if desktop.platinum_ui() else String("macos"),
    ))
    object.put(String("root"), json_str(g.root))
    object.put(String("title"), json_str(desktop.git_window_title()))
    var files = json_array()
    for ref file in g.files:
        var f = json_object()
        f.put(String("path"), json_str(file.path))
        f.put(String("x"), json_str(String(chr(Int(file.staged)))))
        f.put(String("y"), json_str(String(chr(Int(file.worktree)))))
        files.append(f)
    object.put(String("files"), files)
    var now = wall_clock_ms() // 1000
    var current = String("")
    var branches = json_array()
    for ref branch in g.branches:
        if branch.is_current:
            current = branch.name
        var r = json_object()
        r.put(String("name"), json_str(branch.name))
        r.put(String("current"), json_bool(branch.is_current))
        r.put(String("remote"), json_bool(branch.is_remote()))
        r.put(String("subject"), json_str(branch.subject))
        r.put(String("age"), json_str(
            format_age(now - branch.committer_unix) if now > 0 else String("")
        ))
        branches.append(r)
    object.put(String("branches"), branches)
    object.put(String("branch"), json_str(current))
    var commits = json_array()
    for ref commit in g.commits:
        var r = json_object()
        r.put(String("sha"), json_str(commit.short_sha))
        r.put(String("subject"), json_str(commit.subject))
        r.put(String("author"), json_str(commit.author))
        r.put(String("date"), json_str(commit.date))
        r.put(String("pushed"), json_bool(commit.is_pushed))
        r.put(String("tags"), json_str(commit.tags))
        commits.append(r)
    object.put(String("commits"), commits)
    object.put(String("sel_file"), json_int(g.selected_file))
    object.put(String("sel_branch"), json_int(g.selected_branch))
    object.put(String("sel_commit"), json_int(g.selected_commit))
    object.put(String("focus"), json_int(g.focus))
    object.put(String("busy"), json_bool(g.native_busy()))
    object.put(String("busy_label"), json_str(g.native_busy_label()))
    object.put(String("tests"), json_int(g.native_tests()))
    object.put(String("tests_title"), json_str(g.native_tests_title()))
    object.put(String("flash"), json_str(g.flash_message))
    var hints = json_array()
    var hint_lines = g.hints()
    for ref hint in hint_lines:
        var array = json_array()
        array.append(json_str(hint.keys))
        array.append(json_str(hint.label))
        array.append(json_int(Int(hint.key)))
        array.append(json_int(Int(hint.mods)))
        array.append(json_bool(hint.button))
        hints.append(array)
    object.put(String("hints"), hints)
    object.put(String("status"), json_str(g.status_message))
    var override = json_object()
    override.put(String("kind"), json_str(g.native_overlay_kind()))
    override.put(String("message"), json_str(g.overlay_message))
    override.put(String("action"), json_str(g.overlay_action))
    override.put(String("text"), json_str(g.native_overlay_text()))
    override.put(String("output"), json_str(g.overlay_output))
    # The output overlay has the hooks' test results to flip back to.
    override.put(String("tests"), json_bool(g.native_tests_available()))
    override.put(String("remotes"), json_string_array(g._remotes))
    override.put(String("remote_sel"), json_int(g._remote_selection))
    override.put(String("prefix"), json_str(g.native_typed_prefix()))
    override.put(String("into_main"), json_bool(g.native_merge_branch_is_main()))
    object.put(String("overlay"), override)
    return encode_json(object)


def _panel_json(ref desktop: Desktop, ref panel: RightPanel, pane: Int) -> JsonValue:
    var object = json_object()
    object.put(String("pane"), json_int(pane))
    object.put(String("cursor"), json_int(panel.cursor))
    var rows = json_array()
    for line_index in range(len(panel.lines)):
        var array = json_array()
        array.append(json_int(panel.kind[line_index]))
        array.append(json_str(panel.lines[line_index]))
        rows.append(array)
    object.put(String("rows"), rows)
    var spans = json_array()
    for ref highlight in panel.highlights:
        var span_json = json_array()
        span_json.append(json_int(highlight.row))
        span_json.append(json_int(highlight.col_start))
        span_json.append(json_int(highlight.col_end))
        span_json.append(json_int(_attr_rgb(desktop, highlight.attr, True)))
        spans.append(span_json)
    object.put(String("spans"), spans)
    return object^


@export
def tk_desktop_git(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The git view as JSON for the host (``look``: the macOS window or the
    Platinum one): files (``x`` / ``y`` porcelain columns), branches, commits, selections, focus, busy /
    flash / status lines and the open overlay. 0 when the view isn't up
    natively. Same buffer contract as ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    return _write_out(_git_state_json(_desk(handle)[]), out_ptr, cap)


@export
def tk_desktop_git_panels(
    handle: Int, cols: Int, rows: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """The right side for the current selection: ``{panels: [{pane,
    cursor, rows: [[kind, text]], spans: [[row, byte_start, byte_end,
    rgb]]}], bg, fg}`` — Unstaged + Staged for a file, one info panel for
    a branch or commit. Row kinds are ``LocalChanges``' ``_LINE_*``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop.native_git_active():
        return 0
    desktop.local_changes.native_panels(desktop.grammar_registry, Rect(0, 0, cols, rows))
    var panels = json_array()
    if desktop.local_changes.native_shows_file():
        panels.append(_panel_json(desktop, desktop.local_changes.unstaged, 3))
        panels.append(_panel_json(desktop, desktop.local_changes.staged, 4))
    else:
        panels.append(_panel_json(desktop, desktop.local_changes.info, 5))
    var object = json_object()
    object.put(String("panels"), panels)
    object.put(String("bg"), json_int(Int(desktop.active_theme.palette[Int(EDITOR_BG)])))
    object.put(String("fg"), json_int(Int(desktop.active_theme.palette[Int(EDITOR_FG)])))
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_git_select(
    handle: Int, pane: Int, index: Int, cols: Int, rows: Int,
) abi("C"):
    """Select row ``index`` of a sidebar list (0 files, 1 branches, 2
    commits)."""
    if handle == 0:
        return
    _desk(handle)[].native_git_select(pane, index, Rect(0, 0, cols, rows))


@export
def tk_desktop_git_cursor(handle: Int, pane: Int, row: Int) abi("C"):
    """Put a right-panel cursor (3 unstaged, 4 staged, 5 info) on ``row``."""
    if handle == 0:
        return
    _desk(handle)[].native_git_cursor(pane, row)


@export
def tk_desktop_git_key(
    handle: Int, pane: Int, key: Int, mods: Int, cols: Int, rows: Int,
) abi("C") -> Int32:
    """Run the git view's operation for ``key`` with ``pane`` focused (-1
    keeps it): Space stage / unstage / checkout, ``d`` discard / delete,
    ``M`` merge, ``r`` rebase, ``o`` compare, ``e`` reword, ``A`` amend,
    ``p`` pull, ``P`` push, Ctrl+P push to a remote. Returns a host action
    code."""
    if handle == 0:
        return ACT_NONE
    try:
        _desk(handle)[].native_git_key(
            pane, UInt32(key), UInt8(mods), Rect(0, 0, cols, rows),
        )
    except e:
        print("turbokod: tk_desktop_git_key:", String(e))
    return ACT_NONE


@export
def tk_desktop_git_open(
    handle: Int, pane: Int, row: Int, cols: Int, rows: Int,
) abi("C"):
    """Open a file row (pane 0) or a diff / info row's jump target."""
    if handle == 0:
        return
    try:
        _desk(handle)[].native_git_open(pane, row, Rect(0, 0, cols, rows))
    except e:
        print("turbokod: tk_desktop_git_open:", String(e))


@export
def tk_desktop_git_answer(
    handle: Int, command_ptr: Int, command_len: Int, text_ptr: Int, text_len: Int,
) abi("C"):
    """Answer the git view's overlay: ``ok`` / ``cancel`` / ``merge`` /
    ``rebase``, with the message, remote index or typed prefix as text."""
    if handle == 0:
        return
    _desk(handle)[].native_git_answer(
        string_from_address(command_ptr, command_len), string_from_address(text_ptr, text_len),
    )


@export
def tk_desktop_git_close(handle: Int) abi("C") -> Int32:
    """Close the git view; 0 when refused because a git op is running."""
    if handle == 0:
        return 0
    return 1 if _desk(handle)[].native_git_close() else 0


# --- first-launch welcome window ---------------------------------------------


@export
def tk_desktop_welcome_needed(handle: Int) abi("C") -> Int32:
    """1 until the welcome window (look / theme / font) has been answered
    once; the host shows it after the first frame."""
    if handle == 0:
        return 0
    return 0 if _desk(handle)[].config.welcome_done else 1


@export
def tk_desktop_welcome_options(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """What the welcome window offers, and what's set now:
    ``{themes, builtin_fonts: [bitmap, chicago], native_ui, platinum_ui,
    theme, font, font_size}``. The host adds the system's monospace families to the
    built-in fonts. Same buffer contract as ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var object = json_object()
    object.put(String("themes"), json_string_array(theme_names()))
    var fonts = json_array()
    fonts.append(json_str(default_font_label()))
    fonts.append(json_str(chicago_font_label()))
    object.put(String("builtin_fonts"), fonts)
    object.put(String("native_ui"), json_bool(desktop.config.native_ui))
    object.put(String("platinum_ui"), json_bool(desktop.config.platinum_ui))
    object.put(String("theme"), json_str(desktop.config.theme))
    object.put(String("font"), json_str(desktop.font_label()))
    object.put(String("font_size"), json_int(desktop.config.font_size))
    return _write_out(encode_json(object), out_ptr, cap)


@export
def tk_desktop_welcome_apply(handle: Int, ptr: Int, n: Int, done: Int) abi("C"):
    """Apply the welcome window's ``{native_ui, platinum_ui, theme, font,
    font_size}`` (live while it's open; ``done`` = 1 when it's closed for
    good)."""
    if handle == 0:
        return
    try:
        var o = parse_json(string_from_address(ptr, n))
        _desk(handle)[].apply_welcome(
            json_get_bool(o, String("native_ui"), False),
            json_get_bool(o, String("platinum_ui"), False),
            json_get_string(o, String("theme")),
            json_get_string(o, String("font")),
            json_get_int(o, String("font_size"), 0),
            done != 0,
        )
    except e:
        print("turbokod: tk_desktop_welcome_apply:", String(e))


# --- macOS-style UI: sheet answers and declarative dialogs -----------------


@export
def tk_desktop_native_confirm_answer(handle: Int, choice: Int) abi("C") -> Int32:
    """Answer the native confirm sheet: the pressed button's index, or -1
    when it was dismissed. Returns a host action code, like a menu invoke."""
    if handle == 0:
        return ACT_NONE
    return _action_code(_desk(handle)[].native_confirm_answer(choice))


@export
def tk_desktop_native_color_answer(
    handle: Int, rgb: Int, mode: Int, ok: Int,
) abi("C"):
    """Answer the ``color`` sheet: ``0xRRGGBB``, the notation (0 OkLab, 1
    RGB, 2 HSL), and ``ok`` = 0 when cancelled."""
    if handle == 0:
        return
    _desk(handle)[].native_color_answer(rgb, mode, ok != 0)


@export
def tk_desktop_ui(handle: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The open declarative dialogs for the native projector, bottom first:
    ``{stack: [{name, tree}], window: [{name, tree}], look}`` with ``tree`` the
    ``ui_to_json`` of each one's ``ui()``. ``stack`` holds the modal
    dialogs (sheets on the window), ``window`` Settings and what it opened
    (its own window, the workspace staying usable). ``look`` is
    ``"macos"`` (AppKit views) or ``"platinum"`` (the Mac OS 9 projector).
    0 when neither is up natively. Same buffer contract as
    ``tk_desktop_native_dialog``."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var modal = desktop.ui_surfaces() if desktop.native_ui_surface_active() else List[String]()
    var window = desktop.settings_surfaces() if desktop.settings_native() else List[String]()
    if len(modal) == 0 and len(window) == 0:
        return 0
    var out = json_object()
    out.put(String("stack"), _ui_stack_json(desktop, modal))
    out.put(String("window"), _ui_stack_json(desktop, window))
    out.put(String("look"), json_str(
        String("platinum") if desktop.platinum_ui() else String("macos"),
    ))
    return _write_out(encode_json(out), out_ptr, cap)


def _ui_stack_json(mut desktop: Desktop, names: List[String]) -> JsonValue:
    var stack = json_array()
    for ref name in names:
        var object = json_object()
        object.put(String("name"), json_str(name))
        object.put(String("tree"), ui_to_json(desktop.ui_tree(name)))
        stack.append(object)
    return stack^


@export
def tk_desktop_ui_event(handle: Int, ptr: Int, n: Int) abi("C") -> Int32:
    """What the user did in the native projection of dialog ``name`` (or,
    for scripted screenshots, what to do in either projection):
    ``{name, events: [[is_action, key, value]]}`` — applied exactly as the
    grid projector's events are (``Desktop.ui_apply``). Returns a host
    action code (a picker opening a project in a new window)."""
    if handle == 0:
        return ACT_NONE
    ref desktop = _desk(handle)[]
    try:
        var o = parse_json(string_from_address(ptr, n))
        var name = json_get_string(o, String("name"))
        var window = desktop.settings_surfaces()
        if name != desktop.ui_surface() and not (
            len(window) > 0 and name == window[len(window) - 1]
        ):
            return ACT_NONE   # it closed (or another took over) meanwhile
        var evs = List[UIEvent]()
        var a = o.object_get(String("events"))
        if a:
            var arr = a.value().copy()
            for ref element in arr.arr_v:
                evs.append(UIEvent(
                    element.array_at(0).as_bool(), element.array_at(1).as_str(),
                    element.array_at(2).as_str(),
                ))
        return _action_code(desktop.ui_apply(name, evs))
    except:
        return ACT_NONE


@export
def tk_desktop_pane_ui(handle: Int, tag: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The declarative body of the tool pane ``tag`` (from its ``"ui"``
    host item) for the host to build natively: ``{look, tree}``, ``tree``
    the ``ui_to_json`` of a ``ui_dialog`` whose one child is the body. 0
    when there's no such pane."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    var tree = desktop.pane_ui_tree(tag)
    if not tree:
        return 0
    var out = json_object()
    out.put(String("tree"), ui_to_json(tree.value()))
    out.put(String("look"), json_str(
        String("platinum") if desktop.platinum_ui() else String("macos"),
    ))
    return _write_out(encode_json(out), out_ptr, cap)


@export
def tk_desktop_pane_ui_event(handle: Int, tag: Int, ptr: Int, n: Int) abi("C"):
    """What the user did in the native body of pane ``tag``:
    ``[[is_action, key, value]]``, applied as the grid's events are
    (``Desktop.pane_ui_apply``)."""
    if handle == 0:
        return
    try:
        var a = parse_json(string_from_address(ptr, n))
        var evs = List[UIEvent]()
        for ref element in a.arr_v:
            evs.append(UIEvent(
                element.array_at(0).as_bool(), element.array_at(1).as_str(),
                element.array_at(2).as_str(),
            ))
        _desk(handle)[].pane_ui_apply(tag, evs)
    except:
        pass


@export
def tk_desktop_native_choice_answer(handle: Int, index: Int) abi("C"):
    """Answer a ``choice`` dialog (an LSP message request, or a color
    presentation): the picked action's index, -1 when dismissed."""
    if handle == 0:
        return
    _desk(handle)[].native_choice_answer(index)


@export
def tk_desktop_native_prompt_answer(
    handle: Int, ptr: Int, n: Int, ok: Int,
) abi("C") -> Int32:
    """Answer the native prompt sheet with the entered text (``ok`` = 0
    when cancelled). Returns a host action code."""
    if handle == 0:
        return ACT_NONE
    return _action_code(
        _desk(handle)[].native_prompt_answer(string_from_address(ptr, n), ok != 0)
    )


@export
def tk_desktop_native_save_as_answer(handle: Int, ptr: Int, n: Int) abi("C"):
    """Answer the native save panel with the chosen absolute path, or an
    empty one (``n`` = 0) when cancelled."""
    if handle == 0:
        return
    _desk(handle)[].native_save_as_answer(string_from_address(ptr, n))


@export
def tk_desktop_take_pending_new_window_project(
    handle: Int, out_ptr: Int, cap: Int,
) abi("C") -> Int:
    """Drain the "open this project in a new window" path queued by the
    Project menu's inline recent-project picks. The ``_write_out``
    contract: 0 when nothing is queued, and the path stays queued until
    it fits the buffer.

    The host calls this right after receiving ``ACT_NEW_WINDOW`` from
    ``tk_desktop_menu_invoke`` to discover whether the new-window
    request was a plain "File ▸ New window" pick (returns 0) or a
    recent-project pick that should land in a project-loaded window
    (returns the path)."""
    if handle == 0:
        return 0
    ref desktop = _desk(handle)[]
    if not desktop._pending_new_window_project:
        return 0
    var n = _write_out(desktop._pending_new_window_project.value(), out_ptr, cap)
    if n > 0 and n <= cap:
        desktop._pending_new_window_project = Optional[String]()
    return n
