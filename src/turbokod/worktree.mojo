"""Tasks are git worktrees: listing them, and the commands that make and
remove one.

``git worktree list`` is the record of a repository's tasks, the way tmux
is the record of a project's panes: nothing here is stored by turbokod.
The main checkout is the first worktree; every other one is a task. A new
task's worktree goes in a sibling directory of the main checkout,
``<parent>/<repo>.tasks/<name>``, so the main checkout's file tree, ``rg``
and language servers never see the other tasks' copies.

Making one is a shell script (``new_task_script``) run off the UI thread:
fetch, branch off the remote's default branch, add the worktree, then run
the project's ``.turbokod/worktree-setup.sh`` in it — the hook that makes
a fresh checkout runnable (a venv, ``node_modules``, local settings), given
the main checkout's path. See docs/tasks.md.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .file_io import basename, join_path, parent_path, read_file, stat_file
from .git_changes import git_argv
from .lsp import capture_command
from .posix import realpath_or_self
from .string_utils import (
    shell_single_quote, split_lines, starts_with, string_list,
)


comptime WORKTREE_SETUP_HOOK = String(".turbokod/worktree-setup.sh")
"""The project's setup hook, relative to a checkout's root."""


@fieldwise_init
struct Worktree(Copyable, Movable):
    """One entry of ``git worktree list --porcelain``."""

    var path: String
    var head: String
    """The checked-out commit's sha; empty for a bare entry."""
    var branch: String
    """The branch's short name (``refs/heads/`` dropped); empty when
    detached."""
    var bare: Bool
    var prunable: Bool
    """Its directory is gone (``git worktree prune`` would drop it)."""

    def name(self) -> String:
        """What a task is called: its branch, or its directory when
        detached."""
        if len(self.branch.as_bytes()) > 0:
            return self.branch
        return basename(self.path)


def parse_worktree_list(text: String) -> List[Worktree]:
    """Parse ``git worktree list --porcelain``: blocks of ``key value``
    lines, one block per worktree, separated by a blank line."""
    var out = List[Worktree]()
    var current = Optional[Worktree]()
    for line in split_lines(text):
        if len(line.as_bytes()) == 0:
            if current:
                out.append(current.value().copy())
                current = None
            continue
        if starts_with(line, String("worktree ")):
            if current:
                out.append(current.value().copy())
            current = Worktree(
                _after(line, 9), String(""), String(""), False, False,
            )
            continue
        if not current:
            continue
        if starts_with(line, String("HEAD ")):
            current.value().head = _after(line, 5)
        elif starts_with(line, String("branch ")):
            var name = _after(line, 7)
            if starts_with(name, String("refs/heads/")):
                name = _after(name, 11)
            current.value().branch = name
        elif line == String("bare"):
            current.value().bare = True
        elif starts_with(line, String("prunable")):
            current.value().prunable = True
    if current:
        out.append(current.value().copy())
    return out^


def _after(text: String, n: Int) -> String:
    return String(StringSpan(unsafe_from_utf8=text.as_bytes()[n:]))


def list_worktrees(root: String) -> List[Worktree]:
    """The worktrees of the repository ``root`` belongs to, main checkout
    first; empty when ``root`` isn't in a git repository. Paths are
    resolved, so they compare equal to a Desktop's project root."""
    try:
        var result = capture_command(git_argv(root, string_list(
            String("worktree"), String("list"), String("--porcelain"),
        )))
        if Int(result.status) != 0:
            return List[Worktree]()
        var trees = parse_worktree_list(result.stdout)
        for ref tree in trees:
            if not tree.prunable:
                tree.path = realpath_or_self(tree.path)
        return trees^
    except:
        return List[Worktree]()


def main_worktree_of(root: String) -> String:
    """The main checkout of the repository ``root`` belongs to — what its
    tasks are grouped under. ``root`` itself when git can't say."""
    var trees = list_worktrees(root)
    if len(trees) == 0 or trees[0].bare:
        return root
    return trees[0].path


def task_main_of(path: String) -> Optional[String]:
    """The main checkout of the repository whose task (linked worktree)
    ``path`` is; empty when ``path`` isn't one. Reads ``<path>/.git``
    rather than running git, so menus can ask per entry: a linked
    worktree's is a file, ``gitdir: <main>/.git/worktrees/<name>``. A
    submodule's ``.git`` file points under ``.git/modules`` instead, and
    is no task."""
    var git_link = join_path(path, String(".git"))
    if not stat_file(git_link).is_file():
        return None
    var text: String
    try:
        text = read_file(git_link)
    except:
        return None
    var line = String(text.strip())
    if not starts_with(line, String("gitdir: ")):
        return None
    var git_dir = _after(line, 8)
    var at = git_dir.rfind("/.git/worktrees/").or_else(-1)
    if at <= 0:
        return None
    return String(StringSpan(unsafe_from_utf8=git_dir.as_bytes()[:at]))


def project_of(path: String) -> String:
    """What a project root is listed as: the main checkout for a task,
    ``path`` itself otherwise."""
    return task_main_of(path).or_else(path)


def task_slug(title: String) -> String:
    """A branch / directory name for a task called ``title``: lower case,
    runs of anything but ``[a-z0-9._/-]`` folded to one ``-``, no leading
    or trailing ``-`` / ``.`` / ``/``. Empty when nothing usable is left."""
    var out = List[UInt8]()
    var gap = False
    for byte in title.as_bytes():
        var b = byte
        if 0x41 <= b and b <= 0x5A:
            b += 0x20
        var keep = (0x61 <= b and b <= 0x7A) or (0x30 <= b and b <= 0x39) \
            or b == 0x2E or b == 0x5F or b == 0x2F or b == 0x2D
        if not keep or b == 0x2D:
            gap = True
            continue
        if gap and len(out) > 0:
            out.append(0x2D)
        gap = False
        # No ``..`` and no ``//``: git refuses both in a branch name.
        if len(out) > 0 and (b == 0x2E or b == 0x2F) and out[len(out) - 1] == b:
            continue
        out.append(b)
    while len(out) > 0 and (
        out[len(out) - 1] == 0x2E or out[len(out) - 1] == 0x2F
    ):
        _ = out.pop()
    var start = 0
    while start < len(out) and (out[start] == 0x2E or out[start] == 0x2F):
        start += 1
    return String(StringSpan(unsafe_from_utf8=Span(out)[start:]))


def tasks_dir(main_root: String) -> String:
    """Where the tasks of the checkout ``main_root`` live:
    ``<parent>/<repo>.tasks``."""
    return join_path(
        parent_path(main_root), basename(main_root) + String(".tasks"),
    )


def task_worktree_path(main_root: String, slug: String) -> String:
    """The directory of task ``slug``. A ``/`` in a branch name
    (``fix/login``) becomes ``-`` here, so every task is one level deep
    and its directory name is a unique tmux session prefix."""
    return join_path(tasks_dir(main_root), slug.replace("/", "-"))


def new_task_script(main_root: String, path: String, branch: String) -> String:
    """The ``sh -c`` script that makes task ``branch`` at ``path``.

    The branch starts from a fresh fetch of the remote's default branch
    (``origin/HEAD``, else ``origin/main`` / ``origin/master``), or from
    the main checkout's ``HEAD`` with no ``origin``. A branch that already
    exists is checked out as it is, so an unfinished branch can become a
    task. Then the setup hook runs in the new worktree, with the main
    checkout as ``$1`` — the task's own copy when it has one, otherwise
    the main checkout's (the hook may be untracked)."""
    var m = shell_single_quote(main_root)
    var p = shell_single_quote(path)
    var b = shell_single_quote(branch)
    var hook = shell_single_quote(WORKTREE_SETUP_HOOK)
    var s = String("set -e\n")
    s += String("cd ") + m + String("\n")
    s += String("base=\n")
    s += String("if git remote get-url origin >/dev/null 2>&1; then\n")
    s += String("  echo 'Fetching origin...'\n")
    s += String("  git fetch --quiet origin\n")
    s += String(
        "  base=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD"
        " 2>/dev/null || true)\n"
    )
    s += String("  for c in origin/main origin/master; do\n")
    s += String(
        "    [ -n \"$base\" ] || ! git rev-parse --verify --quiet \"$c\""
        " >/dev/null || base=$c\n"
    )
    s += String("  done\n")
    s += String("fi\n")
    s += String("[ -n \"$base\" ] || base=HEAD\n")
    s += String("mkdir -p ") + shell_single_quote(parent_path(path)) + String("\n")
    s += String("if git show-ref --verify --quiet refs/heads/") + b + String(
        "; then\n"
    )
    s += String("  git worktree add ") + p + String(" ") + b + String("\n")
    s += String("else\n")
    s += String("  git worktree add --no-track -b ") + b + String(" ") + p \
        + String(" \"$base\"\n")
    s += String("fi\n")
    s += String("cd ") + p + String("\n")
    s += String("if [ -f ") + hook + String(" ]; then\n")
    s += String("  echo 'Running ") + WORKTREE_SETUP_HOOK + String("...'\n")
    s += String("  sh ") + hook + String(" ") + m + String("\n")
    s += String("elif [ -f ") + m + String("/") + hook + String(" ]; then\n")
    s += String("  echo 'Running ") + WORKTREE_SETUP_HOOK + String("...'\n")
    s += String("  sh ") + m + String("/") + hook + String(" ") + m \
        + String("\n")
    s += String("fi\n")
    return s^


def remove_task_argv(main_root: String, path: String) -> List[String]:
    """``git worktree remove --force <path>``: forced because the caller
    has already confirmed losing what's uncommitted (``task_losses``).
    The branch stays."""
    return git_argv(main_root, string_list(
        String("worktree"), String("remove"), String("--force"), path,
    ))


@fieldwise_init
struct TaskLosses(Copyable, Movable):
    """What removing a task's worktree would throw away."""

    var changed: Int
    """Uncommitted changes (``git status`` entries, untracked included)."""
    var unpushed: Int
    """Commits on no other branch and no remote one: work that exists
    only in this task."""

    def any(self) -> Bool:
        return self.changed > 0 or self.unpushed > 0

    def describe(self) -> String:
        var parts = List[String]()
        if self.changed > 0:
            parts.append(
                String(self.changed) + String(" uncommitted change")
                + (String("s") if self.changed != 1 else String(""))
            )
        if self.unpushed > 0:
            parts.append(
                String(self.unpushed) + String(" unpushed commit")
                + (String("s") if self.unpushed != 1 else String(""))
            )
        return String(" and ").join(parts)


def task_losses(path: String, branch: String) -> TaskLosses:
    """``TaskLosses`` for the worktree at ``path``, on ``branch`` (empty
    when detached)."""
    var changed = 0
    var unpushed = 0
    try:
        var st = capture_command(git_argv(path, string_list(
            String("status"), String("--porcelain"),
        )))
        if Int(st.status) == 0:
            for line in split_lines(st.stdout):
                if len(line.as_bytes()) > 0:
                    changed += 1
        var args = string_list(
            String("rev-list"), String("--count"), String("HEAD"),
            String("--not"),
        )
        if len(branch.as_bytes()) > 0:
            args.append(String("--exclude=") + branch)
        args.append(String("--branches"))
        args.append(String("--remotes"))
        var listing = capture_command(git_argv(path, args^))
        if Int(listing.status) == 0:
            unpushed = Int(String(listing.stdout.strip()))
    except:
        pass
    return TaskLosses(changed, unpushed)
