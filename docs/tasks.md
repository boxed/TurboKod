# Tasks: a worktree, a Desktop and a Claude session each

A **task** is a git worktree of the project's repository, open in a
`Desktop` of its own. Making one (File ▸ New task…, Cmd+Alt+N, or the Tasks
panel's `[New]`) branches off a fresh `origin/<default>`, adds the worktree,
runs the project's setup hook in it and opens it with its first terminal
running `claude` (with the task's prompt, when given). The phone app makes one
the same way, through the remote API's `new_task` ([remote.md](remote.md)). Switching tasks
switches everything a project carries — git, the open files, the language
servers, the terminal / Claude / run / debug panes — because each task *is*
a project. The Tasks panel (View ▸ Tasks, Cmd+Alt+T) lists the repository's
tasks with what each is doing, so a Claude session finishing in a task
you're not looking at shows up there.

## Where things live

- **`git worktree list` is the record.** Nothing about tasks is stored by
  turbokod: the main checkout is the first worktree and every other one is
  a task, named after its branch (`worktree.mojo`). A task's terminals are
  tmux sessions filed under its worktree, like any project's
  ([terminal-emulation.md](terminal-emulation.md)), so they survive a
  restart and re-attach when the task opens.
- **Worktrees go beside the repository:** `<parent>/<repo>.tasks/<name>`
  (`task_worktree_path`; a `/` in the branch becomes `-` in the
  directory). Outside the main checkout, so its file tree, `rg` and language
  servers never see the other tasks' copies.
- **The setup hook** is `.turbokod/worktree-setup.sh`, run with `sh` in the
  new worktree with the main checkout's path as `$1` — the task's copy when
  the branch has one, otherwise the main checkout's (it may be untracked).
  It makes a fresh checkout runnable: symlink or copy the venv,
  `node_modules`, local settings, a database. Its output shows if it fails.
- **The first terminal** runs `config.task_command` (default `claude`), with
  the prompt as one shell-quoted argument so Claude starts on it at once.
  It's a startup command, so the pane's Restart runs it again.

## One Desktop per task

Each Desktop publishes a `TaskSummary` of its project every frame —
whether Claude is working, waiting, needs the user or failed
(`Desktop.task_claude`, from the terminal panes' program status reports
when Claude sends them — see [terminal-emulation.md](terminal-emulation.md)
— else their `ClaudeState`), unseen attention pings
([attention.md](attention.md)), uncommitted work and commits ahead of the
upstream — into a `TaskRegistry` (`task_registry.mojo`). The Tasks panel
reads every summary for its rows; a worktree no Desktop has open is listed
grayed out. Its body is a declarative list (a pane body, see
[declarative-ui.md](declarative-ui.md)): cells in the Turbo Vision look and
the terminal, a native table in the macOS-style look, a Platinum list in
the Mac OS 9 look. A single click on a task switches to it. The publishing happens in `process_external_changes`, which the
hosts run for hidden windows too (`tickOnly`), so a background task's
Claude keeps pinging.

The registry is shared the way the LSP pool is: the hosts that hold several
Desktops make one per process (`tk_task_registry_new`) and give it to every
Desktop (`tk_desktop_set_task_registry`). They also drain its requests
(`tk_task_registry_take`, `<op>\n<path>`):

- **show** `path`: bring forward the Desktop whose project is `path`, making
  one if none has it.
- **close** `path`: close the Desktop that has `path` open (it is being
  removed).

The same summaries feed View ▸ Projects as Tabs
([project-tabs.md](project-tabs.md)), which is why a Desktop with no project
publishes one too (empty root, not a task), with its repository
(`group`) and when it was last in front (`focus_seq`).

A Desktop with no host registry keeps a private one and switches in place
(`_switch_task_in_place`: `close_project` + `open_project`, as picking a
recent project does in the terminal) — that's the `run.sh` terminal build
and the test suites. Its other tasks then have no live Desktop, so the
panel can't say what they're doing.

### The hosts

- **Native app.** A task is a window, and a repository's task windows share
  one frame: `showTask` opens a window in the frame of the one on screen
  (or reuses the task's), and orders the repository's other task windows
  out (`tk_desktop_task_group` names the repository by its main checkout),
  their floating panels with them. An ordered-out window keeps ticking.
  Closing the task window on screen brings up another of its repository's,
  so none is stranded out of sight. The session file marks the ordered-out
  ones (a sixth `hidden` column) and restores them ordered out.
- **`tk-tui`.** Holds one Desktop handle per task and draws one; the others
  tick every frame and ring the bell on a ping. Closing is the
  `begin_close` / `close_poll` drain, per frame.

## Removing a task

The panel's `[Remove]` / Delete asks first (naming the uncommitted changes
and unpushed commits it would lose — `task_losses`, which counts commits on
no other branch or remote), then kills the task's tmux sessions and runs
`git worktree remove --force`. The branch stays. The main checkout can't be
removed.

The removing can't run in the task's own Desktop when that's the one going
away — the host closes it, and its runner with it. So a removal is queued
in the registry (`queue_removal`) and run by whichever Desktop of the
repository that *doesn't* have the task open gets to it first
(`take_removal`): the asking Desktop itself when it's removing another
task, otherwise the main checkout's, which the removal shows first.

## Settings

`config.tasks_panel` is whether the Tasks panel is open, in every window at
once — so switching tasks keeps it in view. Its dock edge and auto-hide are
Settings ▸ Panels' like every panel's (`dock_tasks`, default left).
`config.task_command` is the first terminal's command.

## Tests

`tests/test_tasks.mojo`: the porcelain parser, slugs and paths, the
registry, the script making a worktree (hook included) and removing it, and
a Desktop making, switching to, listing and removing a task in place. The
native path (shared registry, one Desktop per task, show / close requests)
was verified by driving the dylib from a `ctypes` host.
