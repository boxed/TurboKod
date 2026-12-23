"""Per-project run/debug target definitions, persisted in
``<project>/.turbokod/targets.json``.

A target is a named action the user can run (Ctrl+R) or debug (Ctrl+D).
Run and debug share the same shape — they're the same program,
launched two different ways:

* ``name`` — the short label that shows up as a tab in the status bar.
* ``program`` — the executable / script to launch. Resolved relative
  to the working directory: ``"app.py"`` with ``cwd: "src"`` becomes
  ``<project>/src/app.py``. Absolute paths are used as-is.
* ``args`` — argv passed to the program. List of strings.
* ``cwd`` — working directory. Empty means the project root.
  Relative paths are joined onto the project root so a config can
  read ``"cwd": "src"`` without spelling out the absolute path.
* ``env`` — extra environment variables for the program, each a
  ``"KEY=VALUE"`` string. Layered on top of the editor's own
  environment for both the run and the debug launch. The dialog
  edits them as one semicolon-separated line
  (``DEBUG=1; PORT=8000``) — see ``split_env_field``.
* ``debug_language`` — language id (matches ``DebuggerSpec.language_id``)
  used to pick the DAP adapter for the debug action. Empty disables
  Ctrl+D for that target.

Format on disk::

    {
      "active": "tests",
      "targets": [
        { "name":     "tests",
          "program":  "tests/run.py",
          "args":     ["--verbose"],
          "cwd":      "",
          "env":      ["DEBUG=1", "PORT=8000"],
          "language": "python" }
      ]
    }

Anything missing falls back to defaults. A malformed file silently
yields an empty list — the editor still works without a config.

For backwards compatibility the loader still accepts the old
``"run"`` / ``"debug": {"program", "args", "language"}`` shape;
those fields are merged into the unified ``program`` / ``args`` /
``debug_language`` slots so old configs keep working until the user
re-saves through the dialog.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .per_user_store import (
    project_config_dir, project_config_path, write_project_config_json,
)
from .file_io import (
    join_path, list_directory, load_json_object, make_dir, read_existing_file, read_file,
    stat_file, write_file,
)
from .json import (
    JsonValue, encode_json, json_array, json_object, json_str,
    json_get_string, json_get_string_array, json_string_array, parse_json,
)
from .posix import getenv_value
from .string_utils import leading_indent_bytes, split_args, split_whitespace


comptime TARGETS_FILE    = String("targets.json")


struct RunTarget(Copyable, Movable):
    """One named build/run/debug target.

    ``name`` doubles as the identity key — list lookups and the
    ``active`` field both compare on it. Two targets with the same
    name in one config is undefined behavior; we don't validate.

    ``program`` + ``args`` are shared between Ctrl+R (run) and Ctrl+D
    (debug). The same binary is invoked both ways; only the
    surrounding plumbing (subprocess capture vs. DAP adapter) differs.
    """
    var name: String
    var program: String
    var args: List[String]
    var cwd: String
    var env: List[String]
    var debug_language: String

    def __init__(out self):
        self.name = String("")
        self.program = String("")
        self.args = List[String]()
        self.cwd = String("")
        self.env = List[String]()
        self.debug_language = String("")


struct ProjectTargets(Movable):
    """Loaded targets list + the user's currently selected one.

    ``active`` is an index into ``targets``, or -1 when the list is
    empty. Persisted as a name (so reordering the list doesn't shift
    the user's selection out from under them).
    """
    var targets: List[RunTarget]
    var active: Int

    def __init__(out self):
        self.targets = List[RunTarget]()
        self.active = -1

    def has_active(self) -> Bool:
        return self.active >= 0 and self.active < len(self.targets)

    def current(self) -> Optional[RunTarget]:
        if not self.has_active():
            return Optional[RunTarget]()
        return Optional[RunTarget](self.targets[self.active].copy())

    def set_active_by_name(mut self, name: String) -> Bool:
        for target_index in range(len(self.targets)):
            if self.targets[target_index].name == name:
                self.active = target_index
                return True
        return False

    def set_active_index(mut self, index: Int) -> Bool:
        if index < 0 or index >= len(self.targets):
            return False
        self.active = index
        return True


def _targets_path(project_root: String) -> String:
    return project_config_path(project_root, TARGETS_FILE)


def _parse_target(node: JsonValue) -> RunTarget:
    """Parse one target node. Accepts both the new flat shape
    (``program`` / ``args`` / ``language``) and the legacy nested
    shape (``run`` / ``debug.{program, args, language}``); fields
    from either form land in the same in-memory slots, so old
    configs keep loading until the user re-saves.

    When both shapes are present we prefer the new flat keys —
    they're what the dialog writes, so a config that has *both* set
    is mid-migration and the flat values are the authoritative ones.
    """
    var target = RunTarget()
    if not node.is_object():
        return target^
    target.name = json_get_string(node, String("name"))
    target.cwd = json_get_string(node, String("cwd"))
    # New shape — flat keys.
    target.program = json_get_string(node, String("program"))
    target.args = json_get_string_array(node, String("args"))
    target.env = json_get_string_array(node, String("env"))
    target.debug_language = json_get_string(node, String("language"))
    # Legacy fallback. ``run`` was a shell command string, split into
    # ``program`` and ``args`` the way a shell would (quotes and all, but
    # nothing expanded): ``"run": "python -m foo --verbose"``.
    if len(target.program.as_bytes()) == 0:
        var run_v = node.object_get(String("run"))
        if run_v and run_v.value().is_string():
            var parts = split_args(run_v.value().as_str())
            if len(parts) > 0:
                target.program = parts[0]
                if len(target.args) == 0:
                    var rest = List[String]()
                    for part_index in range(1, len(parts)):
                        rest.append(parts[part_index])
                    target.args = rest^
    var debug_v = node.object_get(String("debug"))
    if debug_v and debug_v.value().is_object():
        if len(target.debug_language.as_bytes()) == 0:
            target.debug_language = json_get_string(
                debug_v.value(), String("language"),
            )
        if len(target.program.as_bytes()) == 0:
            target.program = json_get_string(debug_v.value(), String("program"))
        if len(target.args) == 0:
            target.args = json_get_string_array(debug_v.value(), String("args"))
    return target^


def split_env_field(text: String) -> List[String]:
    """Turn the dialog's one-line ``KEY=VALUE; KEY2=VALUE2`` field into
    the ``env`` list. Entries are separated by ``;``; whitespace around
    an entry is dropped, and empty entries (a trailing ``;``, ``;;``)
    are skipped. The entries themselves are kept verbatim — no quoting
    or ``=`` validation — so a value can contain spaces or ``=``."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var length = len(bytes)
    var start = 0
    var offset = 0
    while offset <= length:
        if offset == length or bytes[offset] == 0x3B:    # ';'
            var entry = String(StringSpan(unsafe_from_utf8=bytes[start:offset]).strip())
            if len(entry.as_bytes()) > 0:
                out.append(entry^)
            start = offset + 1
        offset += 1
    return out^


def join_env_field(env: List[String]) -> String:
    """Inverse of ``split_env_field``: ``["A=1", "B=2"]`` → ``"A=1; B=2"``."""
    var out = String("; ").join(env)
    return out^


def split_env_entry(entry: String) -> Tuple[String, String]:
    """``"KEY=VALUE"`` → ``(KEY, VALUE)``, splitting on the first ``=``.
    An entry with no ``=`` yields an empty value. Used where the
    transport wants a key/value object (DAP ``launch.env``) rather than
    the ``KEY=VALUE`` strings the shell spawn path exports directly."""
    var bytes = entry.as_bytes()
    for offset in range(len(bytes)):
        if bytes[offset] == 0x3D:    # '='
            return (
                String(StringSpan(unsafe_from_utf8=bytes[0:offset])),
                String(StringSpan(unsafe_from_utf8=bytes[offset + 1:len(bytes)])),
            )
    return (entry, String(""))


def load_project_targets(project_root: String) -> ProjectTargets:
    """Load ``<project>/.turbokod/targets.json``. Returns an empty list
    on any failure (missing dir, malformed JSON, missing keys)."""
    var out = ProjectTargets()
    var path = _targets_path(project_root)
    if len(path.as_bytes()) == 0:
        return out^
    var loaded = load_json_object(path)
    guard case .some(root) = loaded else:
        return out^
    var arr_v = root.object_get(String("targets"))
    if not arr_v or not arr_v.value().is_array():
        return out^
    var arr = arr_v.value().copy()
    for ref element in arr.arr_v:
        var t = _parse_target(element)
        if len(t.name.as_bytes()) == 0:
            continue
        out.targets.append(t^)
    if len(out.targets) == 0:
        return out^
    out.active = 0
    var active_v = root.object_get(String("active"))
    if active_v and active_v.value().is_string():
        _ = out.set_active_by_name(active_v.value().as_str())
    return out^


def _encode_target(target: RunTarget) -> JsonValue:
    """Encode one target as a JSON object using the new flat shape.

    Only populated fields are emitted; empty ``cwd`` /
    ``debug_language`` / empty ``args`` are dropped so a minimal
    target stays a small ``{name, program}`` pair on disk.
    """
    var obj = json_object()
    obj.put(String("name"), json_str(target.name))
    obj.put(String("program"), json_str(target.program))
    if len(target.args) > 0:
        obj.put(String("args"), json_string_array(target.args))
    if len(target.cwd.as_bytes()) > 0:
        obj.put(String("cwd"), json_str(target.cwd))
    if len(target.env) > 0:
        obj.put(String("env"), json_string_array(target.env))
    if len(target.debug_language.as_bytes()) > 0:
        obj.put(String("language"), json_str(target.debug_language))
    return obj^


def write_all_targets(
    project_root: String, targets: ProjectTargets,
) -> Bool:
    """Rewrite ``<project>/.turbokod/targets.json`` from scratch with
    the full in-memory ``targets`` list. Used by the targets dialog
    after the user adds / removes / edits any field — anything less
    than a full rewrite would let stale entries linger on disk.

    Always writes the new flat shape — legacy ``run`` / ``debug``
    keys won't survive a save, which is the migration path.
    """
    var active_name = String("")
    if targets.has_active():
        active_name = targets.targets[targets.active].name
    var root = json_object()
    root.put(String("active"), json_str(active_name))
    var array = json_array()
    for ref target in targets.targets:
        array.append(_encode_target(target))
    root.put(String("targets"), array)
    return write_project_config_json(project_root, TARGETS_FILE, root)


def save_active_target(
    project_root: String, targets: ProjectTargets,
) -> Bool:
    """Persist the currently active selection to disk. Creates the
    ``.turbokod`` directory if needed. Targets list contents themselves
    aren't rewritten — we only update the ``active`` pointer; every other
    key, legacy ones included, survives in its order. The formatting
    doesn't: the file comes back as one line of JSON.

    The simpler-than-it-looks approach: re-parse the existing file,
    swap its ``active`` field, re-encode. If the file doesn't exist
    yet (rare; the user has to have authored some target list to
    have something to switch *between*), we write a minimal stub.
    """
    var path = _targets_path(project_root)
    if len(path.as_bytes()) == 0:
        return False
    make_dir(project_config_dir(project_root))
    var active_name = String("")
    if targets.has_active():
        active_name = targets.targets[targets.active].name
    var info = stat_file(path)
    if info.ok:
        var text: String
        try:
            text = read_existing_file(path)
        except:
            # Reading the existing file failed transiently. Abort rather
            # than overwrite a file we couldn't read with an empty target
            # list — that would silently destroy every user-authored target.
            return False
        var root: JsonValue
        try:
            root = parse_json(text)
        except:
            # Present but unparseable: don't clobber the user's targets with
            # an empty array; leave the file for them to repair.
            return False
        if not root.is_object():
            return False
        root.put(String("active"), json_str(active_name))
        # Preserve the existing ``targets`` array; if absent, write an
        # empty one rather than dropping the key.
        var existing_arr = root.object_get(String("targets"))
        if not existing_arr:
            root.put(String("targets"), json_array())
        return write_file(path, encode_json(root) + String("\n"))
    return write_all_targets(project_root, targets)


def resolved_cwd(project_root: String, target_cwd: String) -> String:
    """Pick the cwd for a target invocation: the target's ``cwd`` if
    set, otherwise the project root. A ``cwd`` that doesn't start with
    ``/`` is joined onto the project root so users can write
    ``"cwd": "subdir"`` without spelling out the absolute path."""
    if len(target_cwd.as_bytes()) == 0:
        return project_root
    var bytes = target_cwd.as_bytes()
    if len(bytes) > 0 and bytes[0] == 0x2F:
        return target_cwd
    return join_path(project_root, target_cwd)


def resolved_program(
    project_root: String, target_cwd: String, program: String,
) -> String:
    """Resolve ``program`` for ``posix_spawnp``.

    Mirrors shell semantics: a name with no ``/`` (e.g. ``python``,
    ``cargo``, ``make``) is left alone so the kernel does a ``$PATH``
    lookup; anything that contains a slash is treated as a path and
    anchored on the working directory. Absolute paths pass through
    unchanged.

    Examples::

        program="python"        → "python"            (PATH lookup)
        program="./app"         → "<cwd>/./app"       (anchored)
        program="bin/app"       → "<cwd>/bin/app"     (anchored)
        program="/usr/bin/app"  → "/usr/bin/app"      (absolute)

    Users who actually want a bare name in the cwd to win should write
    ``./name`` — same convention every shell uses.
    """
    if len(program.as_bytes()) == 0:
        return program
    var bytes = program.as_bytes()
    if bytes[0] == 0x2F:
        return program
    if "/" not in program:
        return program
    var cwd = resolved_cwd(project_root, target_cwd)
    return join_path(cwd, program)


def detect_project_language(project_root: String) -> String:
    """Best-effort guess at the project's primary language. Returns a
    value matching ``RunTarget.debug_language`` (e.g. ``"python"``) or
    the empty string when no marker matches.

    Used by ``Ctrl+T`` (run tests) when there's no active target — the
    test command is language-keyed, so we need *something* to key off.
    The guess is deliberately shallow: a few well-known marker files
    cover ~all real Python projects, and a wrong guess just produces
    a "no test runner" status message rather than running the wrong
    command. Heavier detection (parsing build configs, scanning the
    whole tree) isn't worth the complexity for this one keystroke.

    Heuristic order — first match wins:

      1. ``pyproject.toml``       (modern Python: setuptools, poetry, hatch, uv, pdm)
      2. ``setup.py`` / ``setup.config``  (legacy Python)
      3. any ``*.py`` file at the project root
    """
    if len(project_root.as_bytes()) == 0:
        return String("")
    var py_markers = List[String]()
    py_markers.append(String("pyproject.toml"))
    py_markers.append(String("setup.py"))
    py_markers.append(String("setup.cfg"))
    for ref py_marker in py_markers:
        var info = stat_file(join_path(project_root, py_marker))
        if info.is_file():
            return String("python")
    # Fall back to a top-level ``*.py`` scan. Skip into subdirs would
    # let a single vendored Python tool flip a non-Python project to
    # "python", so we look only at the root.
    var entries = list_directory(project_root)
    for ref name in entries:
        if name == String(".") or name == String(".."):
            continue
        if name.endswith(String(".py")):
            return String("python")
    return String("")


def _split_lines(text: String) -> List[String]:
    """Split on ``\\n`` (trailing ``\\r`` trimmed); no trailing empty."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var out = List[String]()
    var start = 0
    for offset in range(length):
        if Int(bytes[offset]) == 0x0A:
            var end = offset
            if end > start and Int(bytes[end - 1]) == 0x0D:
                end -= 1
            out.append(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(start), length=end - start))))
            start = offset + 1
    if start < length:
        out.append(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(start), length=length - start))))
    return out^


def _is_section_header(stripped: String) -> Bool:
    var bytes = stripped.as_bytes()
    return len(bytes) >= 2 and Int(bytes[0]) == 0x5B \
        and Int(bytes[len(bytes) - 1]) == 0x5D  # [ ... ]


def _key_before_sep(line: String) -> Tuple[String, Int]:
    """Find the first ``=`` or ``:`` in ``line``. Returns the stripped key
    before it and the separator's byte index, or ``("", -1)`` if none."""
    var bytes = line.as_bytes()
    for offset in range(len(bytes)):
        if Int(bytes[offset]) == 0x3D or Int(bytes[offset]) == 0x3A:  # '=' or ':'
            return (String(StringSpan(unsafe_from_utf8=bytes[0:offset]).strip()), offset)
    return (String(""), -1)


def _ini_python_files(text: String, section: String) -> List[String]:
    """Pull the ``python_files`` value out of an INI-style ``[section]``,
    supporting configparser's indented multi-line continuation (each glob
    on its own line, as myapp's setup.cfg writes it)."""
    var lines = _split_lines(text)
    var out = List[String]()
    var in_section = False
    var collecting = False
    var key_indent = 0
    for li in range(len(lines)):
        var line = lines[li]
        var stripped = String(line.strip())
        var indent = leading_indent_bytes(line)
        if _is_section_header(stripped):
            if stripped == section:
                in_section = True
                collecting = False
            elif in_section:
                break  # left our section
            continue
        if not in_section:
            continue
        if collecting:
            # Continuation: indented past the key, non-blank, not a comment.
            if indent > key_indent and len(stripped.as_bytes()) > 0 \
                    and Int(stripped.as_bytes()[0]) != 0x23 \
                    and Int(stripped.as_bytes()[0]) != 0x3B:
                for t in split_whitespace(stripped):
                    out.append(t)
                continue
            collecting = False  # fall through — this line may be a new key
        if len(stripped.as_bytes()) == 0:
            continue
        if Int(stripped.as_bytes()[0]) == 0x23 \
                or Int(stripped.as_bytes()[0]) == 0x3B:  # '#' / ';' comment
            continue
        var pair = _key_before_sep(line)
        if pair[1] >= 0 and pair[0] == String("python_files"):
            var bytes = line.as_bytes()
            var value = String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(pair[1]).unsafe_offset(1), length=len(bytes) - pair[1] - 1)))
            for t in split_whitespace(value):
                out.append(t)
            key_indent = indent
            collecting = True
    return out^


def _toml_quoted_tokens(text: String) -> List[String]:
    """Extract the contents of every ``'...'`` / ``"..."`` in ``text`` — the
    glob entries of a TOML ``python_files = ["test_*.py", ...]`` array."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var out = List[String]()
    var offset = 0
    while offset < length:
        var c = Int(bytes[offset])
        if c == 0x22 or c == 0x27:  # opening quote
            var byte_offset = offset + 1
            while byte_offset < length and Int(bytes[byte_offset]) != c:
                byte_offset += 1
            if byte_offset < length:
                out.append(String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=bytes.unsafe_ptr().unsafe_offset(offset).unsafe_offset(1), length=byte_offset - offset - 1))))
                offset = byte_offset + 1
                continue
        offset += 1
    return out^


def _toml_array_closed(text: String) -> Bool:
    """True if ``text`` contains a ``]`` that isn't inside a quoted string —
    i.e. the TOML array opened on ``python_files =`` closes here. Quote-aware
    so a glob like ``'test_[ab].py'`` doesn't read as a premature close."""
    var bytes = text.as_bytes()
    var length = len(bytes)
    var offset = 0
    while offset < length:
        var c = Int(bytes[offset])
        if c == 0x22 or c == 0x27:  # skip over a quoted string
            var byte_offset = offset + 1
            while byte_offset < length and Int(bytes[byte_offset]) != c:
                byte_offset += 1
            offset = byte_offset + 1
            continue
        if c == 0x5D:  # ']'
            return True
        offset += 1
    return False


def _toml_python_files(text: String) -> List[String]:
    """Pull ``python_files`` out of ``[tool.pytest.ini_options]`` in a
    pyproject.toml. Handles the single-line array
    (``python_files = ["test_*.py", ...]``) and the multi-line array form
    where entries spill onto indented lines until the closing ``]`` — the
    shape iommi and other projects use."""
    var lines = _split_lines(text)
    var out = List[String]()
    var in_section = False
    for li in range(len(lines)):
        var stripped = String(lines[li].strip())
        if _is_section_header(stripped):
            in_section = stripped == String("[tool.pytest.ini_options]")
            continue
        if not in_section:
            continue
        var pair = _key_before_sep(lines[li])
        if pair[1] >= 0 and pair[0] == String("python_files"):
            var bytes = lines[li].as_bytes()
            var value = String(StringSpan(unsafe_from_utf8=bytes[pair[1] + 1:len(bytes)]).strip())
            for t in _toml_quoted_tokens(value):
                out.append(t)
            # Multi-line array: the opening line had no closing ``]``, so
            # keep gathering quoted entries from following lines until it
            # closes (or the file ends).
            if not _toml_array_closed(value):
                var next_line = li + 1
                while next_line < len(lines):
                    for t in _toml_quoted_tokens(lines[next_line]):
                        out.append(t)
                    if _toml_array_closed(lines[next_line]):
                        break
                    next_line += 1
            return out^
    return out^


def _read_or_empty(path: String) -> String:
    """Read ``path``, returning empty on any error — keeps the config probe
    non-raising and treats a missing/unreadable file as "no config here"."""
    try:
        return read_file(path)
    except:
        return String("")


def pytest_python_files(project_root: String) -> List[String]:
    """The project's pytest ``python_files`` globs (which files pytest
    collects), or empty when unconfigured — then callers use pytest's
    built-in defaults. Reads, in pytest's config precedence: ``pytest.ini``
    ``[pytest]`` → ``pyproject.toml`` ``[tool.pytest.ini_options]`` →
    ``tox.ini`` ``[pytest]`` → ``setup.config`` ``[tool:pytest]``.

    This is why the gutter run-icons show up for projects like myapp that
    set ``python_files = ... *__tests.py`` instead of the default."""
    var out = List[String]()
    if len(project_root.as_bytes()) == 0:
        return out^
    var r = _ini_python_files(
        _read_or_empty(join_path(project_root, String("pytest.ini"))),
        String("[pytest]"),
    )
    if len(r) > 0:
        return r^
    var r2 = _toml_python_files(
        _read_or_empty(join_path(project_root, String("pyproject.toml"))),
    )
    if len(r2) > 0:
        return r2^
    var r3 = _ini_python_files(
        _read_or_empty(join_path(project_root, String("tox.ini"))),
        String("[pytest]"),
    )
    if len(r3) > 0:
        return r3^
    var r4 = _ini_python_files(
        _read_or_empty(join_path(project_root, String("setup.cfg"))),
        String("[tool:pytest]"),
    )
    if len(r4) > 0:
        return r4^
    return out^


def resolve_python_interpreter(
    project_root: String, program: String,
) -> String:
    """If ``program`` is a bare ``python`` / ``python3`` and a project
    virtual environment exists, swap it for the venv's interpreter
    path. Otherwise return ``program`` unchanged so the caller's
    normal PATH-resolution logic takes over.

    Detection order, mirroring what every modern Python tool defaults
    to (uv, poetry, hatch, pdm, vscode):

      1. ``<project>/.venv/bin/python``
      2. ``<project>/venv/bin/python``
      3. ``$VIRTUAL_ENV/bin/python``    (user-activated venv)
      4. ``$CONDA_PREFIX/bin/python``   (conda environment)

    Stops at the first hit, so a project-local ``.venv`` wins over an
    ambient ``VIRTUAL_ENV`` — matches the principle of least surprise
    when the user opens a checkout that has its own venv but happens
    to be running inside a different shell-activated env.
    """
    if program != String("python") and program != String("python3"):
        return program
    var dir = python_venv_dir(project_root)
    if len(dir.as_bytes()) > 0:
        return join_path(dir, String("bin/python"))
    return program


def python_venv_dir(project_root: String) -> String:
    """Return the absolute path to the project's Python virtualenv root,
    or empty when none was found. Same lookup order as
    ``resolve_python_interpreter`` — project-local ``.venv`` / ``venv``
    win over a shell-activated ``$VIRTUAL_ENV``, which wins over
    ``$CONDA_PREFIX``. Each candidate has to actually contain a
    ``bin/python`` to count: a stale empty directory called ``venv``
    sitting in the project root shouldn't fool us.
    """
    var dirs = List[String]()
    if len(project_root.as_bytes()) > 0:
        dirs.append(join_path(project_root, String(".venv")))
        dirs.append(join_path(project_root, String("venv")))
    var venv_env = getenv_value(String("VIRTUAL_ENV"))
    if len(venv_env.as_bytes()) > 0:
        dirs.append(venv_env)
    var conda_env = getenv_value(String("CONDA_PREFIX"))
    if len(conda_env.as_bytes()) > 0:
        dirs.append(conda_env)
    for ref dir in dirs:
        var python_path = join_path(dir, String("bin/python"))
        var info = stat_file(python_path)
        if info.is_file():
            return dir
    return String("")
