"""What the running app tells a remote client (docs/remote.md).

The iOS app reaches a Mac over SSH and runs ``tk --remote`` there, which
relays its stdin / stdout to a unix socket the host listens on (the shim's
``tk_rsock_*``). Each line it sends is a request, a JSON object with an
``id`` and an ``op``; each line back is the answer, ``{"id", "ok",
"result"}`` or ``{"id", "ok": false, "error"}``. The host hands the
request to ``remote_respond`` together with every Desktop it holds (one
per window, hidden task windows included), because the answers are about
all of them: which projects are open, what their Claude sessions are
doing, which tmux sessions their terminals are, what an open buffer
holds right now.

Terminals aren't relayed: tmux is already where they live, so the client
attaches to the session itself over a second SSH channel. This only says
which sessions are the project's.

Read-only but for ten things: ``open_project`` asks the host to open a
project window, as ``tk <path>`` does, ``close_project`` to close one (or
every window of a repository), as its close box does, ``new_project`` makes a folder and
opens it so, ``new_task`` makes a task, as File ▸ New task… does,
``new_terminal`` opens a terminal or Claude pane, as File ▸ New terminal
pane and File ▸ New Claude pane do, ``unlock_keychain`` unlocks the login
keychain, ``register_push`` keeps a phone's push tokens in
``remote/push.json``, ``new_chat`` opens a Claude chat, as File ▸ New Claude
chat does, and ``terminal_seen`` / ``chat_seen`` clear the pings of a terminal
the user looked at on the phone. Nothing else changes a Desktop, the disk or the Mac. A
file goes out as text; the phone highlights, wraps and paints it with its
own build of the editor.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call

from .claude_session import claude_sessions_dir
from .claude_view import tool_summary
from .colors import (
    EDITOR_BG, EDITOR_FG, PANE_BG, PANE_FG,
)
from .desktop import Desktop
from .editor import Editor
from .open_url import opens_in_viewer
from .file_io import (
    basename, make_dir, join_path, list_directory_typed, make_parent_dirs, parent_path,
    read_file, stat_file, write_file,
)
from .file_tree import list_project_dir
from .git_changes import git_argv
from .lsp import capture_command
from .json import (
    JsonObjectWriter, JsonValue, encode_json, json_array, json_bool,
    json_get_bool, json_get_int, json_get_string, json_int, json_null, json_object,
    json_str,
    parse_json,
)
from .posix import (
    getenv_value, monotonic_ms, realpath_or_self, user_config_path, which,
)
from .project import load_project_gitignore
from .stable_sort import stable_sort
from .string_utils import shell_single_quote, starts_with, string_list
from .task_registry import TaskClaude
from .tmux_session import (
    tmux_available, tmux_binary, tmux_kind, tmux_project_sessions, tmux_socket_path,
)
from .worktree import list_worktrees


comptime REMOTE_PROTOCOL = 2
"""Bumped when an answer changes shape in a way an older client would
misread. Additions don't bump it: clients ignore keys they don't know."""

comptime _SYMBOL_SLICE_MS = 40
"""How long one ``symbols`` request may spend building the project's
identifier index. The Mac builds it frame by frame while its own picker is
open; for the phone the requests are the frames, and the phone asks again
until the index is ready."""

comptime _SYMBOL_CAP = 60

comptime _MAX_READ_BYTES = 8_000_000
"""A file bigger than this isn't sent: a phone has no use for it, and the
host builds the answer on its main thread."""


def remote_socket_path() -> String:
    """``~/.config/turbokod/remote/remote.sock``; empty without ``$HOME``.
    The directory is the user's alone (the shim makes it 0700), which is
    what keeps anyone else off the socket. ``tk --remote`` finds it the
    same way."""
    var dir = user_config_path(String("remote"))
    if len(dir.as_bytes()) == 0:
        return String("")
    return dir + String("/remote.sock")


def push_registry_path() -> String:
    """``~/.config/turbokod/remote/push.json``: the phones' push tokens
    (``register_push``), which the native app sends Claude's "needs you"
    to; empty without ``$HOME``."""
    var dir = user_config_path(String("remote"))
    if len(dir.as_bytes()) == 0:
        return String("")
    return dir + String("/push.json")


def _register_push(req: JsonValue) raises -> JsonValue:
    """Keep a phone's push tokens, replacing what it registered before:
    ``device`` (alerts), ``start`` (starts its Live Activity),
    ``activity`` (updates the one running; empty when none), with the
    APNs ``env`` (``sandbox`` / ``production``) and ``topic`` (its bundle
    id). ``{"phones": n}``, how many are registered."""
    var phone = json_get_string(req, String("phone"), String(""))
    if len(phone.as_bytes()) == 0:
        raise Error("register_push: no phone")
    var path = push_registry_path()
    if len(path.as_bytes()) == 0:
        raise Error("register_push: no home directory")
    var phones = json_array()
    try:
        var old = parse_json(read_file(path))
        var list = old.object_get(String("phones"))
        if list and list.value().is_array():
            for ref p in list.value().arr_v:
                if json_get_string(p, String("phone"), String("")) != phone:
                    phones.append(p)
    except:
        pass
    var entry = json_object()
    entry.put(String("phone"), json_str(phone))
    for key in [String("device"), String("start"), String("activity"), String("env"), String("topic")]:
        entry.put(key, json_str(json_get_string(req, key, String(""))))
    phones.append(entry)
    var n = phones.array_len()
    var object = json_object()
    object.put_owned(String("phones"), phones^)
    make_parent_dirs(path)
    if not write_file(path, encode_json(object)):
        raise Error("register_push: can't write " + path)
    var r = json_object()
    r.put(String("phones"), json_int(n))
    return r^


def _desk(handle: Int) -> Pointer[Desktop, MutUnsafeUntrackedOrigin]:
    return Pointer[Desktop, MutUnsafeUntrackedOrigin](unsafe_from_address=handle)


def _rgb(palette: List[UInt32], index: UInt8) -> Int:
    return Int(palette[Int(index)])


def _desktop_for_root(desks: List[Int], root: String) -> Int:
    """The Desktop that has ``root`` open; 0 when none has."""
    for ref desk in desks:
        ref desktop = _desk(desk)[]
        if desktop.project and desktop.project.value() == root:
            return desk
    return 0


def _summary(mut desktop: Desktop) -> JsonValue:
    var root = desktop.project.value()
    var object = json_object()
    object.put(String("root"), json_str(root))
    object.put(String("name"), json_str(basename(root)))
    object.put(String("group"), json_str(desktop.task_group()))
    object.put(String("claude"), json_str(desktop.task_claude().name()))
    object.put(String("unseen"), json_int(desktop.attention_unseen()))
    object.put(String("dirty"), json_bool(desktop._project_dirty))
    object.put(String("unpushed"), json_int(desktop._project_unpushed))
    var editors = 0
    for ref window in desktop.windows.windows:
        if window.is_editor:
            editors += 1
    object.put(String("editors"), json_int(editors))
    return object^


def _projects(desks: List[Int]) -> JsonValue:
    """Every open project, in the host's window order."""
    var out = json_array()
    for ref desk in desks:
        ref desktop = _desk(desk)[]
        if not desktop.project:
            continue
        out.append_owned(_summary(desktop))
    return out^


def _tasks(desks: List[Int], group: String) raises -> JsonValue:
    """The worktrees of the repository whose main checkout is ``group``,
    with what their Desktops publish when one has them open."""
    var out = json_array()
    var trees = list_worktrees(group)
    for tree_index in range(len(trees)):
        ref t = trees[tree_index]
        if t.bare or t.prunable:
            continue
        var object = json_object()
        object.put(String("path"), json_str(t.path))
        object.put(String("name"), json_str(t.name()))
        object.put(String("main"), json_bool(tree_index == 0))
        var h = _desktop_for_root(desks, t.path)
        object.put(String("live"), json_bool(h != 0))
        if h != 0:
            ref desktop = _desk(h)[]
            object.put(String("claude"), json_str(desktop.task_claude().name()))
            object.put(String("unseen"), json_int(desktop.attention_unseen()))
            object.put(String("dirty"), json_bool(desktop._project_dirty))
            object.put(String("unpushed"), json_int(desktop._project_unpushed))
        out.append_owned(object^)
    return out^


def _terminals(mut desktop: Desktop) -> JsonValue:
    """The project's tmux sessions — what a client can attach to — with
    what the pane showing each is doing, when one is."""
    var root = desktop.project.value()
    var out = json_array()
    var sessions = tmux_project_sessions(root)
    for ref session in sessions:
        var object = json_object()
        object.put(String("session"), json_str(session.name))
        object.put(String("kind"), json_str(
            tmux_kind(session.startup_command, session.run_target, session.tests),
        ))
        object.put(String("command"), json_str(session.startup_command))
        object.put(String("run_target"), json_str(session.run_target))
        object.put(String("tests"), json_bool(session.tests))
        var claude = TaskClaude.none
        var shown = False
        var unseen = 0
        for ref pane in desktop.terminal_panes:
            if pane.tmux_session == session.name:
                shown = pane.visible
                claude = pane.task_claude()
                unseen = pane.dock.attention_unseen
                break
        object.put(String("shown"), json_bool(shown))
        object.put(String("claude"), json_str(claude.name()))
        object.put(String("unseen"), json_int(unseen))
        out.append_owned(object^)
    return out^


def _terminal_seen(desks: List[Int], session: String) raises -> JsonValue:
    """The user is looking at the terminal on tmux session ``session`` on
    the phone, so its pings are seen, as ``Desktop.mark_attention_seen``
    says of the Mac's window. Only that pane's: the phone shows one
    terminal, not the window. A session no pane shows has no pings."""
    if len(session.as_bytes()) == 0:
        raise Error("no session")
    for desk in desks:
        for ref pane in _desk(desk)[].terminal_panes:
            if pane.tmux_session == session:
                pane.dock.attention_unseen = 0
    return json_object()


def _claude_sessions(desks: List[Int]) -> JsonValue:
    """Every Claude pane in every window, wherever it is in the project:
    the phone's "Needs you" list. Only tmux-backed panes, which are the
    ones a client can answer through (``tmux send-keys``). ``unseen`` is
    the pane's pings nobody has looked at: a Claude that went back to
    waiting is news until then, and only then."""
    var out = json_array()
    for ref desk in desks:
        ref desktop = _desk(desk)[]
        if not desktop.project:
            continue
        var root = desktop.project.value()
        for ref pane in desktop.terminal_panes:
            if len(pane.tmux_session.as_bytes()) == 0:
                continue
            var claude = pane.task_claude()
            if claude == TaskClaude.none:
                continue
            var object = json_object()
            object.put(String("root"), json_str(root))
            object.put(String("name"), json_str(basename(root)))
            object.put(String("group"), json_str(desktop.task_group()))
            object.put(String("session"), json_str(pane.tmux_session))
            object.put(String("claude"), json_str(claude.name()))
            object.put(String("unseen"), json_int(pane.dock.attention_unseen))
            out.append_owned(object^)
    return out^


def _chat_json(mut desktop: Desktop, at: Int) -> JsonValue:
    ref pane = desktop.terminal_panes[at]
    ref session = pane.chat.session
    var root = desktop.project.value()
    var detail = session.latest()
    if len(session.prompts) > 0:
        ref prompt = session.prompts[0]
        detail = tool_summary(prompt.tool, prompt.input, root)
        if prompt.tool == "ExitPlanMode":
            detail = String("Go ahead with this plan?")
        elif prompt.tool != "AskUserQuestion":
            detail = prompt.tool + ": " + detail
    var object = json_object()
    object.put(String("dir"), json_str(session.dir))
    object.put(String("root"), json_str(root))
    object.put(String("name"), json_str(basename(root)))
    object.put(String("title"), json_str(session.title()))
    object.put(String("detail"), json_str(detail))
    object.put(String("claude"), json_str(pane.task_claude().name()))
    object.put(String("unseen"), json_int(pane.dock.attention_unseen))
    object.put(String("group"), json_str(desktop.task_group()))
    return object^


def _chats(desks: List[Int], project: String) -> JsonValue:
    """The Claude chats of ``project``, of every open project when it's
    empty. A client talks to one through its relay (``tk --claude join
    <dir>``, docs/claude-relay.md), not through here."""
    var out = json_array()
    for ref desk in desks:
        ref desktop = _desk(desk)[]
        if not desktop.project or (
            len(project.as_bytes()) > 0 and desktop.project.value() != project
        ):
            continue
        for at in range(len(desktop.terminal_panes)):
            if desktop.terminal_panes[at].is_chat() \
                    and not desktop.terminal_panes[at].chat.session.gone:
                out.append_owned(_chat_json(desktop, at))
    return out^


def _new_chat(mut desktop: Desktop, prompt: String) -> JsonValue:
    desktop._open_claude_chat()
    var at = len(desktop.terminal_panes) - 1
    if len(prompt.strip().as_bytes()) > 0:
        desktop.terminal_panes[at].chat.session.say(prompt)
    return _chat_json(desktop, at)


def _chat_seen(desks: List[Int], dir: String) raises -> JsonValue:
    """``terminal_seen`` for a chat."""
    if len(dir.as_bytes()) == 0:
        raise Error("no chat")
    for desk in desks:
        ref desktop = _desk(desk)[]
        var at = desktop.chat_pane(dir)
        if at >= 0:
            desktop.terminal_panes[at].dock.attention_unseen = 0
    return json_object()


def _editors(mut desktop: Desktop) -> JsonValue:
    """The open files, in window order, the focused one marked."""
    var out = json_array()
    for window_index in range(len(desktop.windows.windows)):
        ref window = desktop.windows.windows[window_index]
        if not window.is_editor:
            continue
        var object = json_object()
        object.put(String("path"), json_str(window.editor.file_path))
        object.put(String("dirty"), json_bool(window.editor.dirty))
        object.put(String("row"), json_int(window.editor.selections[0].row))
        object.put(String("col"), json_int(window.editor.selections[0].col))
        object.put(String("focused"), json_bool(window_index == desktop.windows.focused))
        out.append_owned(object^)
    return out^


def _resolve(root: String, path: String) -> String:
    """``path`` made absolute against the project root."""
    if len(path.as_bytes()) == 0:
        return root
    if starts_with(path, String("/")):
        return path
    return join_path(root, path)


def _ls(root: String, dir: String) raises -> JsonValue:
    """A directory of the project, as the file tree lists it."""
    var path = _resolve(root, dir)
    if not stat_file(path).is_dir():
        raise Error("not a directory: " + path)
    var names = List[String]()
    var is_dirs = List[Bool]()
    list_project_dir(root, load_project_gitignore(root), path, names, is_dirs)
    var out = json_array()
    for name_index in range(len(names)):
        var object = json_object()
        object.put(String("name"), json_str(names[name_index]))
        object.put(String("dir"), json_bool(is_dirs[name_index]))
        out.append_owned(object^)
    return out^


def _recent_projects(desks: List[Int]) -> JsonValue:
    """What the Project menu lists (``Desktop._project_menu_paths``):
    recent projects that still exist and every open one, each with
    whether a window has it."""
    var out = json_array()
    if len(desks) == 0:
        return out^
    var paths = _desk(desks[0])[]._project_menu_paths()
    for ref path in paths:
        var object = json_object()
        object.put(String("root"), json_str(path))
        object.put(String("name"), json_str(basename(path)))
        object.put(String("open"), json_bool(_desktop_for_root(desks, path) != 0))
        out.append_owned(object^)
    return out^


def _browse(dir_arg: String) raises -> JsonValue:
    """The folders in ``dir`` (``$HOME`` when empty), anywhere on the Mac,
    for picking a project to open: ``{dir, parent, entries: [{name,
    git}]}``, dotfolders left out, ``git`` when the folder is a checkout."""
    var dir = dir_arg
    if len(dir.as_bytes()) == 0:
        dir = getenv_value(String("HOME"))
    dir = realpath_or_self(dir)
    if not stat_file(dir).is_dir():
        raise Error("not a directory: " + dir)
    var names = List[String]()
    for entry in list_directory_typed(dir):
        if entry[1] and not starts_with(entry[0], String(".")):
            names.append(entry[0])
    stable_sort(names, lambda (a, b): a.lower() < b.lower())
    var entries = json_array()
    for ref name in names:
        var object = json_object()
        object.put(String("name"), json_str(name))
        object.put(String("git"), json_bool(
            stat_file(join_path(join_path(dir, name), String(".git"))).ok
        ))
        entries.append_owned(object^)
    var listing = json_object()
    listing.put(String("dir"), json_str(dir))
    listing.put(String("parent"), json_str(parent_path(dir)))
    listing.put_owned(String("entries"), entries^)
    return listing^


def _open_project(path_arg: String) raises -> JsonValue:
    """Ask the host to open ``path`` as a project: a window of its own, or
    the one that has it, brought forward. The host does it after this
    answer (``tk_rsock_request_open``), so the answer only says it's
    asked; the client sees the project in ``projects`` once it's open."""
    var path = realpath_or_self(path_arg)
    if not stat_file(path).is_dir():
        raise Error("not a directory: " + path)
    var rc = external_call["tk_rsock_request_open", Int32](
        path.unsafe_ptr(), len(path.as_bytes()),
    )
    if rc != 0:
        raise Error("can't open: " + path)
    var object = json_object()
    object.put(String("root"), json_str(path))
    return object^


def _close_project(desks: List[Int], root: String, repo: Bool) raises -> JsonValue:
    """Ask the host to close the window that has ``root`` open, as its
    close box does, or with ``repo`` every window of the repository whose
    main checkout is ``root``, its tasks' too. Unsaved edits are kept as
    drafts, as on any close. The host does it after this answer
    (``tk_rsock_request_close``); the answer is the roots asked to close."""
    var roots = List[String]()
    for ref desk in desks:
        ref desktop = _desk(desk)[]
        if not desktop.project:
            continue
        var project = desktop.project.value()
        if project == root or (repo and desktop.task_group() == root):
            roots.append(project)
    if len(roots) == 0:
        raise Error("project not open: " + root)
    var closing = json_array()
    for ref project in roots:
        var rc = external_call["tk_rsock_request_close", Int32](
            project.unsafe_ptr(), len(project.as_bytes()),
        )
        if rc != 0:
            raise Error("can't close: " + project)
        closing.append_owned(json_str(project))
    var object = json_object()
    object.put_owned(String("closing"), closing^)
    return object^


def _new_task(desks: List[Int], req: JsonValue) raises -> JsonValue:
    """Make a task in the repository whose main checkout is ``group``, as
    the New Task dialog does (``Desktop.start_task``), in a Desktop of that
    repository: the main checkout's if it's open, else any of its tasks'.
    The worktree is made off the UI thread; the task's window opens when
    it's done, with Claude started on ``prompt``. The answer is its path,
    which ``tasks`` lists once the worktree exists."""
    var group = json_get_string(req, String("group"), String(""))
    var h = _desktop_for_root(desks, group)
    if h == 0:
        for ref desk in desks:
            ref desktop = _desk(desk)[]
            if desktop.project and desktop.task_group() == group:
                h = desk
                break
    if h == 0:
        raise Error("no window of the repository is open: " + group)
    var path = _desk(h)[].start_task(
        group,
        json_get_string(req, String("name"), String("")),
        json_get_string(req, String("prompt"), String("")),
    )
    var object = json_object()
    object.put(String("path"), json_str(path))
    object.put(String("name"), json_str(basename(path)))
    return object^


def _new_terminal(mut desktop: Desktop, claude: Bool, prompt: String) raises -> JsonValue:
    """Open a terminal pane in the project, as File ▸ New terminal pane does,
    or a Claude pane (File ▸ New Claude pane), started on ``prompt``
    when one is given. Only in tmux, since a client reaches a pane through
    its session: without tmux the pane would open on the Mac where the
    phone can't get at it, so that's refused. The answer is the session's
    name, which ``terminals`` lists once the pane has started it."""
    if not desktop.config.terminal_tmux or not tmux_available():
        raise Error(
            "terminals aren't in tmux on the Mac (Settings ▸ Terminal ▸ tmux)"
        )
    var command = String("")
    if claude:
        command = String("claude")
        if len(prompt.strip().as_bytes()) > 0:
            command += String(" ") + shell_single_quote(prompt)
    desktop._open_terminal_pane(command)
    ref pane = desktop.terminal_panes[len(desktop.terminal_panes) - 1]
    var object = json_object()
    object.put(String("session"), json_str(pane.tmux_session))
    object.put(String("kind"), json_str(tmux_kind(command, String(""))))
    return object^


def _new_project(dir_arg: String, name: String, git: Bool) raises -> JsonValue:
    """Make the folder ``name`` in ``dir`` (``$HOME`` when empty), with
    ``git``, a repository of its own, and open it as ``open_project`` does.
    The repository is what makes it its own project: opening a folder
    walks up to the nearest ``.git``, so a plain folder made inside a
    checkout would open as that checkout. An existing ``name`` is refused,
    so nothing that's there is touched."""
    var dir = dir_arg
    if len(dir.as_bytes()) == 0:
        dir = getenv_value(String("HOME"))
    dir = realpath_or_self(dir)
    if not stat_file(dir).is_dir():
        raise Error("not a directory: " + dir)
    var n = String(name.strip())
    if len(n.as_bytes()) == 0 or "/" in n or starts_with(n, String(".")):
        raise Error("not a folder name: " + n)
    var path = join_path(dir, n)
    if stat_file(path).ok:
        raise Error(path + " already exists")
    make_dir(path)
    if not stat_file(path).is_dir():
        raise Error("can't make " + path)
    if git:
        var result = capture_command(git_argv(path, string_list(String("init"), String("-q"))))
        if result.status != 0:
            raise Error("git init failed: " + String(result.stderr.strip()))
    return _open_project(path)


comptime _ERR_SEC_AUTH_FAILED = -25293


def _keychain() -> JsonValue:
    """Whether the Mac's keys are locked away, asked in the app's own
    security session: ``{locked, known, login_locked}``. ``locked`` is
    either of the two locks: the login keychain's (``login_locked``, the
    shim's ``tk_keychain_locked``) or the keybag's (``tk_keybag_locked``),
    which locks with the screen and holds ssh's key passphrases. ``known``
    is false when macOS wouldn't say about the login keychain."""
    var rc = Int(external_call["tk_keychain_locked", Int32](Int(0), Int(0)))
    var object = json_object()
    object.put(String("locked"), json_bool(rc == 1 or _keybag_locked()))
    object.put(String("known"), json_bool(rc == 0 or rc == 1))
    object.put(String("login_locked"), json_bool(rc == 1))
    return object^


def _keybag_locked() -> Bool:
    return Int(external_call["tk_keybag_locked", Int32]()) == 1


def _unlock_keychain(password: String) raises -> JsonValue:
    """Unlock the login keychain with ``password``, in the app's process:
    that's the GUI login's security session, which the app's tmux server,
    Claude and the user's ssh-agent are in, where the phone's SSH session
    isn't. The password goes no further than this call: it isn't kept,
    logged or echoed back."""
    if len(password.as_bytes()) == 0:
        raise Error("no password")
    var rc = Int(external_call["tk_keychain_unlock", Int32](
        Int(0), Int(0), password.unsafe_ptr(), len(password.as_bytes()),
    ))
    if rc == _ERR_SEC_AUTH_FAILED:
        raise Error("wrong password")
    if rc != 0:
        raise Error("can't unlock the keychain (OSStatus " + String(rc) + ")")
    # The same call unlocks the keybag. Give it a moment, and don't claim
    # an unlock that left ssh's keys out of reach.
    for _ in range(10):
        if not _keybag_locked():
            break
        _ = external_call["usleep", Int32](UInt32(20_000))
    if _keybag_locked():
        raise Error("the password is right, but the keys that lock with the screen are still locked")
    return _keychain()


def _stats() raises -> JsonValue:
    """How busy the Mac is: the shim's sampler (``tk_stats_json``, a thread
    of its own, so this never waits on ``ps`` or a disk) gives ``{ready,
    cpu, cores, load, top, disks}``, and ``claude`` is the plan's usage
    limits as a chat's Claude last reported them (``limits.json``, kept
    by the relay; null before any has). ``ready`` stays false for the
    first request after a while without: the sampler starts then, and the
    phone asks again."""
    var buffer = List[UInt8](length=16384, fill=0)
    var n = external_call["tk_stats_json", Int](buffer.unsafe_ptr(), len(buffer))
    if n < 0:
        buffer = List[UInt8](length=-n, fill=0)
        n = external_call["tk_stats_json", Int](buffer.unsafe_ptr(), len(buffer))
        if n < 0:
            raise Error("stats: no room for the sample")
    var object = parse_json(String(StringSpan(
        unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n),
    )))
    var claude = json_null()
    try:
        claude = parse_json(read_file(claude_sessions_dir() + "/limits.json"))
    except:
        pass
    object.put_owned(String("claude"), claude^)
    return object^


def _text_json(
    editor: Editor, desktop: Desktop, path: String, open: Bool,
) -> JsonValue:
    """An editor's text, where its cursor is, and the view settings the
    phone's own copy of the editor (``app/ios/core``) lays it out with:
    the phone highlights, wraps and paints it itself."""
    var object = json_object()
    object.put(String("path"), json_str(path))
    object.put(String("open"), json_bool(open))
    object.put(String("dirty"), json_bool(editor.dirty))
    var text = String("")
    for line_index in range(editor.buffer.line_count()):
        if line_index > 0:
            text += "\n"
        text += editor.buffer.lines[line_index]
    object.put(String("text"), json_str(text))
    object.put(String("row"), json_int(editor.selections[0].row if open else 0))
    object.put(String("col"), json_int(editor.selections[0].col if open else 0))
    var view = json_object()
    view.put(String("wrap_mode"), json_int(desktop.config.wrap_mode))
    view.put(String("line_numbers"), json_bool(desktop.config.line_numbers))
    view.put(
        String("smart_wrap_comma_threshold"),
        json_int(desktop.config.smart_wrap_comma_threshold),
    )
    view.put(String("compress_kwargs"), json_bool(desktop.config.compress_kwargs))
    view.put(
        String("indent_size"),
        json_int(editor.editorconfig.effective_indent_size()),
    )
    object.put_owned(String("view"), view^)
    return object^


def _follow(mut desktop: Desktop, have_path: String, have_change: Int) -> JsonValue:
    """Where the project's focused editor is, for the phone to follow: its
    file, the buffer's ``change`` count (bumped by every edit), the cursor
    and the selection's anchor, and the line at the top of the Mac's view.
    ``file`` (``read``'s answer) only when the phone's copy, ``have_path``
    at ``have_change``, is out of date; else null. ``path`` is empty while
    no editor has the focus."""
    var object = json_object()
    var focused = desktop.windows.focused
    if focused < 0 or focused >= len(desktop.windows.windows) or not desktop.windows.windows[focused].is_editor:
        object.put(String("path"), json_str(String("")))
        return object^
    ref editor = desktop.windows.windows[focused].editor
    var path = editor.file_path
    object.put(String("path"), json_str(path))
    object.put(String("change"), json_int(editor.change_count))
    object.put(String("dirty"), json_bool(editor.dirty))
    object.put(String("row"), json_int(editor.selections[0].row))
    object.put(String("col"), json_int(editor.selections[0].col))
    object.put(String("anchor_row"), json_int(editor.selections[0].anchor_row))
    object.put(String("anchor_col"), json_int(editor.selections[0].anchor_col))
    object.put(String("top"), json_int(editor.scroll_y))
    if path != have_path or editor.change_count != have_change:
        object.put_owned(String("file"), _text_json(editor, desktop, path, True))
    return object^


def _read(mut desktop: Desktop, path_arg: String) raises -> JsonValue:
    """A file's text: the open buffer when an editor has it (unsaved
    changes included), else the file on disk."""
    var path = _resolve(desktop.project.value(), path_arg)
    for ref window in desktop.windows.windows:
        if window.is_editor and window.editor.file_path == path:
            return _text_json(window.editor, desktop, path, True)
    var info = stat_file(path)
    if not info.ok or not info.is_file():
        raise Error("no such file: " + path)
    if Int(info.size) > _MAX_READ_BYTES:
        raise Error("too big to send: " + path)
    if opens_in_viewer(path):
        # Its bytes aren't UTF-8: as JSON text the phone can't decode the
        # reply. The phone shows an image itself (``ImageScreen``).
        raise Error("not a text file: " + path)
    var editor = Editor.from_file(path)
    return _text_json(editor, desktop, path, False)


def _hello() -> JsonValue:
    var object = json_object()
    object.put(String("app"), json_str(String("turbokod")))
    object.put(String("protocol"), json_int(REMOTE_PROTOCOL))
    object.put(String("tmux"), json_str(tmux_binary()))
    object.put(String("tmux_socket"), json_str(tmux_socket_path()))
    # For the phone's text search, which runs it over SSH itself; empty
    # when the app found none.
    object.put(String("rg"), json_str(which(String("rg"))))
    # The Mac's name, to know it by in a Handoff from it.
    object.put(String("hostname"), json_str(_hostname()))
    return object^


def _hostname() -> String:
    """``gethostname``: what the native app puts in its Handoff activity."""
    var buffer = List[UInt8](length=256, fill=0)
    if external_call["gethostname", Int32](buffer.unsafe_ptr(), Int(len(buffer))) != 0:
        return String("")
    var n = 0
    while n < len(buffer) and buffer[n] != 0:
        n += 1
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=n)))


def _symbols(mut desktop: Desktop, query: String, fresh: Bool) -> JsonValue:
    """Identifiers in the project containing ``query``, from the same index
    as Find Symbol (``symbol_index.mojo``), each at its best-ranked
    occurrence. ``fresh`` (a new search on the phone) refreshes the index's
    file list and starts its staleness sweep, as opening the picker does.
    While the index is building, each request builds a slice of it and
    answers ``ready: false``: the phone asks again."""
    var object = json_object()
    if not desktop.project:
        object.put_owned(String("ready"), json_bool(True))
        object.put_owned(String("hits"), json_array())
        return object^
    if fresh or desktop._symbol_index_root != desktop.project.value():
        desktop._prepare_symbol_index()
    var was_ready = desktop.symbol_index.is_ready()
    var deadline = monotonic_ms() + _SYMBOL_SLICE_MS
    while not desktop.symbol_index.is_ready() and monotonic_ms() < deadline:
        if not desktop.symbol_index.build_step(256 * 1024):
            _ = desktop.symbol_index.revalidate_step(256)
    var ready = desktop.symbol_index.is_ready()
    if ready and not was_ready:
        # After the build and sweep, never before: both read from disk.
        desktop._overlay_dirty_buffers()
    var hits = json_array()
    if ready and len(query.as_bytes()) > 0:
        var found = desktop.symbol_index.search(query, _SYMBOL_CAP)
        for ref found_item in found:
            var h = json_object()
            h.put(String("name"), json_str(found_item.name))
            h.put(String("path"), json_str(found_item.path))
            h.put(String("line"), json_int(found_item.line))
            h.put(String("column"), json_int(found_item.column))
            hits.append_owned(h^)
    object.put_owned(String("ready"), json_bool(ready))
    object.put_owned(String("hits"), hits^)
    return object^


def _theme(desks: List[Int]) -> JsonValue:
    """The theme's colors a client draws with, as ``0xRRGGBB``: the 16
    ANSI colors and the panes' default fg / bg for terminals (above 15 a
    terminal uses the xterm cube, as ``vt.mojo`` does), the editor's for
    code. Settings are global, so any window's theme is the theme."""
    var object = json_object()
    if len(desks) == 0:
        return object^
    ref t = _desk(desks[0])[].active_theme
    object.put(String("name"), json_str(t.name))
    var ansi = json_array()
    for slot in range(16):
        ansi.append_owned(json_int(Int(t.palette[slot])))
    object.put_owned(String("ansi"), ansi^)
    object.put(String("pane_fg"), json_int(_rgb(t.palette, PANE_FG)))
    object.put(String("pane_bg"), json_int(_rgb(t.palette, PANE_BG)))
    object.put(String("editor_fg"), json_int(_rgb(t.palette, EDITOR_FG)))
    object.put(String("editor_bg"), json_int(_rgb(t.palette, EDITOR_BG)))
    # All of it, for the phone's editor, which paints in palette indices.
    var palette = json_array()
    for ref color in t.palette:
        palette.append_owned(json_int(Int(color)))
    object.put_owned(String("palette"), palette^)
    return object^


def _project_desk(desks: List[Int], req: JsonValue) raises -> Int:
    var root = json_get_string(req, String("project"), String(""))
    var h = _desktop_for_root(desks, root)
    if h == 0:
        raise Error("project not open: " + root)
    return h


def _answer(desks: List[Int], req: JsonValue) raises -> JsonValue:
    var op = json_get_string(req, String("op"), String(""))
    if op == String("hello"):
        return _hello()
    if op == String("projects"):
        return _projects(desks)
    if op == String("theme"):
        return _theme(desks)
    if op == String("recent_projects"):
        return _recent_projects(desks)
    if op == String("browse"):
        return _browse(json_get_string(req, String("dir"), String("")))
    if op == String("open_project"):
        return _open_project(json_get_string(req, String("path"), String("")))
    if op == String("close_project"):
        return _close_project(
            desks,
            json_get_string(req, String("path"), String("")),
            json_get_bool(req, String("repo"), False),
        )
    if op == String("new_project"):
        return _new_project(
            json_get_string(req, String("dir"), String("")),
            json_get_string(req, String("name"), String("")),
            json_get_bool(req, String("git"), True),
        )
    if op == String("keychain"):
        return _keychain()
    if op == String("stats"):
        return _stats()
    if op == String("unlock_keychain"):
        return _unlock_keychain(json_get_string(req, String("password"), String("")))
    if op == String("claude_sessions"):
        return _claude_sessions(desks)
    if op == String("terminal_seen"):
        return _terminal_seen(desks, json_get_string(req, String("session"), String("")))
    if op == String("chats"):
        return _chats(desks, json_get_string(req, String("project"), String("")))
    if op == String("chat_seen"):
        return _chat_seen(desks, json_get_string(req, String("dir"), String("")))
    if op == String("new_chat"):
        return _new_chat(
            _desk(_project_desk(desks, req))[],
            json_get_string(req, String("prompt"), String("")),
        )
    if op == String("new_task"):
        return _new_task(desks, req)
    if op == String("new_terminal"):
        return _new_terminal(
            _desk(_project_desk(desks, req))[],
            json_get_bool(req, String("claude"), False),
            json_get_string(req, String("prompt"), String("")),
        )
    if op == String("tasks"):
        return _tasks(desks, json_get_string(req, String("group"), String("")))
    if op == String("terminals"):
        return _terminals(_desk(_project_desk(desks, req))[])
    if op == String("editors"):
        return _editors(_desk(_project_desk(desks, req))[])
    if op == String("ls"):
        var h = _project_desk(desks, req)
        return _ls(
            _desk(h)[].project.value(),
            json_get_string(req, String("dir"), String("")),
        )
    if op == String("register_push"):
        return _register_push(req)
    if op == String("follow"):
        return _follow(
            _desk(_project_desk(desks, req))[],
            json_get_string(req, String("path"), String("")),
            json_get_int(req, String("change"), -1),
        )
    if op == String("symbols"):
        return _symbols(
            _desk(_project_desk(desks, req))[],
            json_get_string(req, String("query"), String("")),
            json_get_bool(req, String("fresh"), False),
        )
    if op == String("read"):
        return _read(
            _desk(_project_desk(desks, req))[],
            json_get_string(req, String("path"), String("")),
        )
    raise Error("unknown op: " + op)


def remote_respond(desks: List[Int], line: String) -> String:
    """The answer line to the request ``line``, given the addresses of
    every Desktop the host holds. Never raises: a bad request is answered
    with an error."""
    var id = -1
    var writer = JsonObjectWriter()
    try:
        var request = parse_json(line)
        id = json_get_int(request, String("id"), -1)
        var result = _answer(desks, request)
        writer.put_int("id", id)
        writer.put_bool("ok", True)
        writer.put_value("result", result)
    except e:
        writer = JsonObjectWriter()
        writer.put_int("id", id)
        writer.put_bool("ok", False)
        writer.put_str("error", String(e))
    var bytes = writer^.finish()
    return String(StringSpan(
        unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr(), length=len(bytes)),
    ))


def remote_poll(desks: List[Int]) -> Int:
    """Answer every request the socket has queued; how many there were.
    The host calls this when the shim wakes it (and may on a timer)."""
    _ = external_call["tk_rsock_ack_wake", Int32]()
    var done = 0
    while True:
        var n = external_call["tk_rsock_peek", Int]()
        if n < 0:
            return done
        var buffer = List[UInt8](length=n + 1, fill=0)
        var connection = List[UInt64](length=1, fill=0)
        var got = external_call["tk_rsock_take", Int](
            connection.unsafe_ptr(), buffer.unsafe_ptr(), n,
        )
        if got < 0:
            return done
        var line = String(StringSpan(
            unsafe_from_utf8=Span(unsafe_ptr=buffer.unsafe_ptr(), length=got),
        ))
        var answer = remote_respond(desks, line)
        _ = external_call["tk_rsock_reply", Int32](
            connection[0], answer.unsafe_ptr(), len(answer.as_bytes()),
        )
        done += 1


def remote_listen(callback: Int) -> Int:
    """Listen on ``remote_socket_path``, calling ``callback`` (from a
    thread of the shim's) when a request arrives — see ``tk_rsock_listen``
    for the result. 0 for ``callback`` means the host polls."""
    var path = remote_socket_path()
    if len(path.as_bytes()) == 0:
        return -1
    _ = external_call["tk_rsock_set_wake", Int32](callback)
    var c = path + String("\0")
    return Int(external_call["tk_rsock_listen", Int32](c.unsafe_ptr()))


def remote_close():
    """The host is quitting: remove the socket."""
    _ = external_call["tk_rsock_close", Int32]()
