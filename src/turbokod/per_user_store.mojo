"""Shared plumbing for the files under ``<project>/.turbokod``.

``session_store``, ``view_state_store``, ``breakpoint_store``,
``drafts_store`` and ``library_words`` persist into
``<project>/.turbokod/per_user/<username>/<file>`` — the
``per_user/<username>`` segment keeps an accidental ``git add .turbokod``
from clobbering a teammate's state. This module owns the username lookup,
the path computation, and the nested ``mkdir`` so the stores don't each
carry their own copy. The project's own, checked-in settings
(``targets.json``, ``on_save.json``, ``grammars.json``) sit one level up,
in ``project_config_dir``; their paths and writes are here too.
"""


from .file_io import join_path, make_dir, stat_file, write_file
from .json import JsonValue, encode_json
from .posix import getenv_value


comptime _DIR_PROJECT = String(".turbokod")
comptime _DIR_PER_USER = String("per_user")


def current_username() -> String:
    """Best-effort username for the per-user directory. Tries ``$USER``
    then ``$LOGNAME`` — both POSIX-standard. Falls back to ``"default"``
    so we still produce a valid path on a machine with an empty
    environment."""
    var user = getenv_value(String("USER"))
    if len(user.as_bytes()) > 0:
        return user^
    var logname = getenv_value(String("LOGNAME"))
    if len(logname.as_bytes()) > 0:
        return logname^
    return String("default")


def per_user_dir(project_root: String) -> String:
    """``<project_root>/.turbokod/per_user/<username>``, or ``""`` for an
    empty root."""
    if len(project_root.as_bytes()) == 0:
        return String("")
    var d = join_path(project_root, _DIR_PROJECT)
    d = join_path(d, _DIR_PER_USER)
    return join_path(d, current_username())


def project_config_dir(project_root: String) -> String:
    """``<project_root>/.turbokod`` — where the project's own (checked-in)
    settings files live — or ``""`` for an empty root."""
    if len(project_root.as_bytes()) == 0:
        return String("")
    return join_path(project_root, _DIR_PROJECT)


def project_config_path(project_root: String, file_name: String) -> String:
    """Full path to ``file_name`` in ``project_config_dir``, or ``""`` for
    an empty root."""
    var dir = project_config_dir(project_root)
    if len(dir.as_bytes()) == 0:
        return String("")
    return join_path(dir, file_name)


def per_user_path(project_root: String, file_name: String) -> String:
    """Full path to ``file_name`` inside the per-user dir, or ``""`` for an
    empty root."""
    var dir = per_user_dir(project_root)
    if len(dir.as_bytes()) == 0:
        return String("")
    return join_path(dir, file_name)


def ensure_per_user_dir(project_root: String):
    """``mkdir`` only creates one level, so walk the parents top-down to
    create the ``per_user/<username>`` nesting on first use."""
    if len(project_root.as_bytes()) == 0:
        return
    var top = join_path(project_root, _DIR_PROJECT)
    make_dir(top)
    var per_user = join_path(top, _DIR_PER_USER)
    make_dir(per_user)
    make_dir(join_path(per_user, current_username()))
    # Keep it out of git, or every project opened shows an untracked
    # ``.turbokod``. Only when missing, so an edited one stays as it is.
    var ignore = join_path(per_user, String(".gitignore"))
    if not stat_file(ignore).ok:
        _ = write_file(ignore, String("*\n"))


def write_project_config_json(
    project_root: String, file_name: String, root: JsonValue,
) -> Bool:
    """Write ``root`` as ``file_name`` in ``project_config_dir``, creating
    the directory first. False for an empty project root or a failed
    write."""
    var path = project_config_path(project_root, file_name)
    if len(path.as_bytes()) == 0:
        return False
    make_dir(project_config_dir(project_root))
    return write_file(path, encode_json(root) + String("\n"))


def write_per_user_file(
    project_root: String, file_name: String, content: String,
) -> Bool:
    """Write ``content`` to ``file_name`` in the per-user dir, creating the
    directory chain first. False for an empty root or a failed write —
    the stores' callers retry on their next save."""
    var path = per_user_path(project_root, file_name)
    if len(path.as_bytes()) == 0:
        return False
    ensure_per_user_dir(project_root)
    return write_file(path, content)
