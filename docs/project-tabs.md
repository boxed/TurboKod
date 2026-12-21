# Projects as tabs (native macOS)

View ▸ Projects as Tabs (`config.project_tabs`) puts every open project in
one window: a row of project tabs at the top, one project on screen at a
time. It's off by default; without it each project has a window of its own.

It is built on the same machinery as [tasks](tasks.md), which already
share one window frame per repository. Each project is still a window
with a `Desktop` of its own. The mode keeps one of them on screen and
orders the others out **in its frame**, where they keep ticking (their
Claude sessions still ping and the tabs still show it). Switching tabs is a
task switch with a wider group: every window, not just a repository's.

## The tabs

`project_tabs.mojo` computes them from the `TaskRegistry` summaries every
Desktop publishes each frame (a Desktop with no project publishes too, with
an empty root):

- **One tab per repository.** A repository's tasks (its worktrees) share
  its tab, and the Tasks panel switches between them as before. A tab
  shows the member that was last the key window (`TaskSummary.focus_seq`,
  stamped from `TaskRegistry.next_seq` while `host_focused`), and its title
  names the task when that isn't the main checkout: `turbokod · fix-login`.
- A project outside a repository, or a **folder inside one** that isn't a
  worktree root, is a tab of its own (`Desktop.project_tab_group`). Folded
  into the repository's tab, it couldn't be reached while the repository
  itself was open.
- A window with **no project** is a tab of its own, keyed and shown as
  `#<owner>` (the registry's owner id) and titled after its focused file.
- Tabs come in the order their first member was opened. Two folders with
  the same name get their parent folder's name added: `app (work)`.
- A tab is marked (`attention`) when a member has an unseen ping or its
  Claude is blocked or failed: green in cells, the unsaved dot in the
  native strips.

A click calls `Desktop.select_project_tab`, which queues the registry's
`show` request for the tab's `show_path`. The host carries it out through
`showTask`, as for a task.

## Per look

- **Turbo Vision:** cells on the grid's top row, inside the frame
  (`_project_tab_row`, painted by `_paint_project_tab_bar` with a `TabBar`).
  `_top_rows()` reserves that row everywhere that used to compute
  `0 if host_owns_menu else 1`.
- **macOS-style:** a second `TabStripView`, as a titlebar accessory inserted
  above the file tabs (`pollProjectStrip`).
- **Mac OS 9:** a second `PlatinumTabStrip` in `PlatinumMainFrame`, over the
  file tabs (`projectTabs`, `showProjectTabs`).

The native strips read `tk_desktop_project_tabs`, the same JSON shape as
`tk_desktop_tabs` plus a `key`. It returns nothing while the mode is off or in
the Turbo Vision look. A strip's close button closes every window on that
tab (`closeProjectTab`): the hidden ones first, then the one on screen.

## Host rules (`TurboKod.swift`)

- `pollProjectTabsMode` runs each tick. While the mode is on, the frontmost
  project window stays on screen and every other visible one is ordered out
  in its frame. That one rule covers a newly opened project (it opens in
  front, in the shared frame: `newWindow` adopts it), a window brought back
  from the Dock, and the mode being switched on.
- Switching the mode off brings one window per repository back, cascaded
  from the one on screen, most recently used first. A repository's tasks
  still share a window.
- When the window on screen closes, the next window shown is one on the same
  tab if there is one, otherwise the one most recently key (`lastKeyTick`).
- `showTask` orders out every other project window, not just the
  repository's.
- The session file's `hidden` column already records which windows are
  ordered out, so a restore comes back the same way.

## Limits

- Native app only. `project_tabs_on()` needs `host_owns_menu` and a host
  registry, so the terminal frontends (`run.sh`, `tk-tui`) ignore the
  setting. `tk-tui` already holds one Desktop per task and could follow.
- Full screen: a window switched in comes up out of full screen, as with
  tasks. Sharing one full-screen space between windows would mean one
  window swapping Desktops, which this design avoids.

## Tests

`tests/test_tasks.mojo`: `project_tabs` grouping, titles and the shown
member; two Desktops on one registry, covering the Turbo Vision row, the
click's `show` request, and the no-project tab. The host side was checked
with `TK_CAPTURE_PROJECTS` (opens extra projects in a capture run) in all
three looks.
