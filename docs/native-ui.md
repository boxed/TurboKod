# macOS-style UI

**View ▸ macOS-style UI** (native app only; global, persisted as
`config.native_ui`) replaces the Turbo Vision chrome with real AppKit UI. The
editor text itself stays on the cell grid.

It is being built in phases:

1. **Dialogs as sheets** — done for the confirm dialog (`NSAlert`), the
   single-field prompts (go to line, rename symbol / file, duplicate file,
   breakpoint condition, add watch — an `NSAlert` with a text field) and
   Save As (`NSSavePanel`).
2. **Tabs** — done: editors fill the workspace under a native tab strip
   instead of overlapping in-grid windows (see below).
3. **Pickers** — done for Quick Open, Find Symbol, Find / Replace in
   Project, document symbols, references and DevDocs: one native sheet (see
   below). LSP message requests are a native alert (`choice`).
4. **Popup menus** as `NSMenu`, a **first-launch** look chooser, and the
   **git view** as a native window: all done (see below).
5. **In-file Find / Replace** is a find bar under the tabs (see below).
6. **The color picker** is a sheet with the system color well; **the file
   tree** is a native source list (see below).
7. **The status bar** is re-typeset natively by the host (see below).
8. **Fill, Breakpoint and the failed-condition dialog** are native form
   sheets (`kind: form`): the core lists the fields (text / check / choice /
   info) and buttons, and the answer sets the struct's fields before its
   own resolve, so validation (an unparsable Fill number) still keeps the
   dialog open and the sheet comes back.
9. **Settings** opens as a native window (see below).
10. **Git history, the on-disk-change merge and review mode** are native
    too (see "Full-screen tools"). Spelling is a declarative dialog, so it
    comes as one of those sheets.
11. Deliberately still the grid: the editor body and the panels' contents
    (a terminal emulator). Both are built on the cell grid, and native
    chrome goes around them instead.

## How a dialog becomes native

The core keeps owning the dialog. Openers (`confirm_dialog.open`,
`prompt.open`, `_open_save_as_dialog`) and submit handlers
(`_on_confirm_submit`, `_on_prompt_submit`, …) are unchanged. Only
*display* and *input* move to the host:

- `Desktop.native_ui()` is `host_owns_menu and config.native_ui`, so the
  terminal frontends (`run.sh`, `tk-tui`) always stay in-grid.
- `native_dialog_active()` covers the dialogs that have a native form. While
  it's true, `paint` skips them and `handle_event` swallows input before the
  modal chain. A replayed menu chord can't answer a dialog behind its sheet.
- The host polls `tk_desktop_native_dialog` every tick. It returns JSON
  `{"kind": "confirm" | "prompt" | "save_as", …}`, built by
  `_native_dialog_json` in `native_api.mojo`. When a new dialog appears, the
  host shows it as a sheet.
- The sheet's answer goes back through `tk_desktop_native_confirm_answer` /
  `_prompt_answer` / `_save_as_answer`. Those call `Desktop.native_*_answer`,
  which runs the same submit handler as the in-grid button and returns the
  usual host action code.
- If the core drops the dialog itself while the sheet is up, the poll sees
  "none" and ends the sheet with `.abort`, which is never answered.
- A submit handler that opens the next dialog (close-unsaved ▸ Save ▸ Save As)
  just works: the next tick shows the new sheet.

Button naming follows the project rule (confirmations name their action):

- Confirm buttons keep the core's labels.
- A prompt's button comes from `Desktop.native_prompt_action` ("Go",
  "Rename", …), never a bare OK.
- The in-grid first-letter hotkeys become ⌘-letter equivalents. `Cancel`
  answers Esc and the default button answers Return.
- Find and Replace aren't prompts here. They stay open across matches and
  carry option toggles, so they're the non-modal find bar (below), not an
  alert.

While a native text field is first responder, the Edit menu's key equivalents
(⌘V, ⌘C, …) are sent to it (`textFieldEditActions` in `menuActionFired`)
instead of to the editor behind the sheet.

## Tabs

`WindowManager.tabbed` (set by `Desktop._fit_windows`, the one path to
`fit_into`, in every look of the native app: this one, the Mac OS 9 look and
the Turbo Vision look, see [tv-frame.md](tv-frame.md)) turns every window into
a **frameless** one:

- `Window.frameless` makes `interior()` the whole rect.
- Paint skips the border, title, shadow and scroll bars.
- Every border hit zone (close, maximize, title drag, resize edges, scroll
  bars) reports a miss, so the top and right rows are plain editor text.
- `fit_into` pins each window to the workspace, and only the top of the
  z-order paints.
- Entering the mode maximizes the windows that weren't already, and marks
  them `_tab_maximized`. Leaving it restores exactly those, so the framed
  layout comes back.
- The session snapshot saves a `_tab_maximized` window as its framed
  `_restore_rect`, so turning the mode off after a restart doesn't leave
  every window maximized.
- The in-grid `TabBar` row is dropped (`tab_bar_rect` is empty).

The Swift host draws the strip as a titlebar accessory (`TabStripView`, at
the bottom of `TurboKod.swift`):

- `pollTabStrip` reads `tk_desktop_tabs`, which returns
  `{"focused", "tabs": [{"title", "path", "dirty"}]}` in window-index order,
  and only redraws when the bytes change.
- The strip is shown only while `tk_desktop_native_ui` is 1 and at least one
  window is open.
- A click calls `tk_desktop_tab_select` (= `window:focus:<i>`).
- Every tab is as wide as its whole file name, never truncated; when they
  don't all fit the strip scrolls (`TabStripScroll`, shared with
  `PlatinumTabStrip`): the wheel on either axis scrolls it, and the focused
  tab is scrolled into view when focus moves, a tab opens or closes, or the
  strip is resized. The selected tab is raised out of a shaded band (white
  in light mode, a light gray in dark).
- The close button (on the left, where an unsaved tab shows a dot) and a
  middle-click call `tk_desktop_tab_close`. That goes through the same path
  as Cmd+W, so unsaved work raises the Cancel / Delete / Save sheet.
- Right-click offers Close Tab, Copy Path and Reveal in Finder.

## Pickers

Quick Open, Find Symbol, Find in Project and the other pickers are a
declarative dialog now (`picker`, see [declarative-ui.md](declarative-ui.md)):
`DeclarativeController` draws them like any other, with `DeclarativeList`
for the long lists — a table over the window of rows the core sends, the
primary text and its detail in two columns (`ListColumns`), Find in Project's code view in
the editor colors. The search machinery stays in the core.

- **Never call `clickCount` on `NSApp.currentEvent` without checking it's a
  mouse event.** It raises on the key event Return produces, which once
  made Return do nothing.
- A focused text field is never overwritten from the core, so a query set
  from outside (`TK_CAPTURE_PICKER_QUERY`) filters the list but doesn't
  show in the field.

Tab titles size to their text; only when they don't all fit do the widest
shrink, down to a shared cap. A squeezed title drops its extension first,
then the end of its stem (`project_api.py` → `project_api` → `project_…`).

## Full-screen tools

All three follow the same rule: the core keeps the state and the logic, and
the host shows a sheet or an overlay and calls the same methods the grid
path calls.

- **Git history** (`tk_desktop_history*`). A sheet with commits on the left
  and the selected commit's patch on the right, colored by line prefix on
  the theme's editor background. Everything was fetched when it opened.
- **Merge** (`tk_desktop_merge*`), for a file that changed on disk under
  unsaved edits:
  - One card per conflict (yours / on disk, with context), offering Keep
    Mine / Use Disk / Keep Both / Edit.
  - `MergeView.native_choose` sets the choice directly. Going through
    `_set_choice(EDIT)` would open the grid's line editor.
  - Apply goes through `_on_merge_done` and is refused while a change has
    no choice. Postpone goes through `_on_merge_cancel`.
- **Review** (`tk_desktop_review*`):
  - The picker is a sheet. It steps aside while the core's own "check out
    the branch?" question is up, because a window shows one sheet.
  - While reviewing, the body stays the core's grid editor, since it *is*
    the review surface (phantom diff rows, git gutter).
  - `ReviewBar` is overlaid on the two bottom rows: the toolbar row plus
    the row `_review_body_rect` keeps free in native mode so real controls
    fit. It has previous / next change, the line-weighted progress, file /
    change counters, a file menu and Done.
  - The review's file list rides the same native tree overlay (the tree
    ABI routes to `review_tree` while reviewing).
  - The tab strip hides while a review is up, because the transient review
    window mustn't be a tab: focusing another tab suspends the review.
- `native_tree_shown()` is false under history, merge and review, so the
  project tree's overlay never floats over them.

## Project Settings

Project ▸ Settings is a declarative dialog (see
[declarative-ui.md](declarative-ui.md)): natively a sheet with On save /
Targets / Grammars tabs, and the action editor a sheet on top of it.

## Tool-pane headers

The docked panes (terminal, run / debug, tests, find results) keep their
content on the grid. A terminal emulator and the run log *are* cell grids.
Each pane's header is native, and two rows tall
(`PanelDock.header_rows()`): one 16pt cell is too short for buttons
you can hit with a mouse.

- `PanelDock.host_chrome`, synced every frame from
  `host_docked_pane_headers()`, makes `paint_dock_chrome` paint the rows
  blank and arm no button or command hit zones. The whole header is then
  just the core's resize handle and focus target; `resize_grab` keeps a
  drag from the second row from jumping. A rolled-up pane's header is the
  same handle: dragging it up opens the pane, dragging a pane down past
  its minimum rolls it up, and a maximized pane drags smaller
  (`PanelDock.drag_height`, see
  [floating-panels.md](floating-panels.md)).
- `tk_desktop_panes` lists each visible pane's header: rect, `header_title()`
  (factored out of each pane's paint), state, and commands (the grid's
  `[Label]`s, minus the brackets).
- `PaneHeader` overlays the rows. Commands with a known id are toolbar
  icon buttons (`PaneHeader.command`: SF Symbol plus a spelled-out tooltip);
  any other keeps its label. Its `hitTest` claims only its buttons, so
  dragging anywhere else on the header still resizes the pane.
- Each control is `tk_desktop_pane_act`, which makes the same state change
  the grid buttons do. Close is `request_close` and a command latches
  `pending_command_id`; the tick drains both.
- The floating-panels window gets them too (`host_floating_pane_headers()`), from
  `tk_desktop_panels_panes` at the panes' rows in that window. No modal
  or full-screen tool in the main window covers it.

## Debug pane

The run / debug pane's output log and `>>>` console stay on the grid, like
the terminal. The Stack and Locals / Watches columns above them, the status
row, and the Output divider are native:

- `DebugPane.host_inspect` is synced with `host_chrome`, docked or
  floating. While it's on and an
  inspect section shows, paint leaves those rows blank and stamps
  `native_rect` over them. The output log starts under it.
- `tk_desktop_debug_inspect` sends the rows: frames as name and location,
  variables and watches as name, value and type, plus depth and expansion.
  A frame's `type_name` carries its whole name, because the grid text is
  padded or cut to a column.
- `DebugInspectOverlay` is a split view with a Call Stack table and a
  Name / Value / Type table, with section titles as group rows.
- Selecting a frame, a disclosure click and the watch menu (Copy Value,
  Watch, Remove Watch, Add Watch…) go through `tk_desktop_debug_inspect_act`
  → `Desktop.native_debug_act`. That stages the same `pending_*` fields a
  grid click does, so the tick's DAP round trips are unchanged.

## Editor scroller

Frameless tabbed editors have no grid scroll bar. `EditorScroller` is a
macOS-style overlay scroller down the focused editor's right edge:

- It's fed by `tk_desktop_editor_scroller`: the interior rect plus
  `smooth_begin`'s wrap-aware position and maximum in visual rows.
- Its knob color contrasts with the theme's editor background.
- Dragging it, or clicking the track, scrolls through
  `tk_editor_minimap_to`, the minimap's proportional path.

## Framework chrome and the test results

In this look and the Mac OS 9 one (`Desktop.host_draws_chrome`) every
surface's canvas has `host_draws_chrome` on, and framework chrome becomes a
`HostItem` instead of cells (see CLAUDE.md, "Resizable splits"): every
`VScrollbar` / `HScrollbar` (`HostScrollBar`, an overlay knob where the
core's thumb is) and `SplitArea` divider (`SplitDivider`, a separator
hairline). They only draw; the blank cells under them keep the mouse. All
of a surface's items come from one `tk_desktop_host_items(h, surface)` and
are laid out by `pollHostItems`.

An item sits *in* the frame, not on top of it: whatever the core paints
over its cells after adding it (a popup, a dialog, a menu in cells, a
shadow) hides that part of it, as it would hide cells. `add_host_item`
tags the cells under the item (`Cell.host`); any write clears a cell's
tag, as for a sub-grid's `Cell.sub`; and `Canvas.settle_host_items`, once
the frame is painted, keeps of each item the parts still tagged
(`HostItem.visible`, sent as `visible` only when something covers it) and
drops one covered entirely. `HostItemBase` draws only there, and never
outside its bounds, which macOS 14 stopped clipping a view's drawing to.
So an item must be added *after* the cells under it are written (every
producer blanks or fills first). The native panes the host lays over a
pane's body (`HOST_UI`, `HOST_CHAT`, the test results) aren't clipped.

The test results view goes further: its header, list and detail are
`HOST_TEST_*` regions tagged with their pane, and `TestResultsHost` fills
them with native views — `MacTestHeader` (progress bar, SF Symbol counts,
status), `MacTestList` (an `NSTableView`), `MacTestDetail` (an `NSTextView`
whose file / line references are links). Content comes from
`tk_desktop_test_results` (only the tests whose `stamp` is newer than the
version the host has, so a 12k-test run stays cheap) and
`tk_desktop_test_detail`; clicks go back through
`tk_desktop_test_results_act`. The selection is the core's; the divider is
still `SplitArea`'s drag.

A pane whose body is declarative (the Tasks panel) marks it with one
`HOST_UI` item, and `PaneUIHost` builds the tree there with the look's
declarative projector, embedded — an `NSTableView` here, a Platinum list in
the Mac OS 9 look. See "Tool pane bodies" in
[declarative-ui.md](declarative-ui.md).

A Claude chat's body is a host item too (`HOST_CHAT`), and `ChatHost` lays the
SwiftUI `ChatView` over it, the one the phone has
([claude-relay.md](claude-relay.md)). Unlike the draw-only chrome it takes the
mouse and the keyboard.

## Settings window

Settings is a declarative dialog (see [declarative-ui.md](declarative-ui.md)).
With the macOS-style UI on, `APP_SETTINGS` sets `settings_native`:
`tk_desktop_settings_active` then reports false, so the grid cell window stays
shut, and `tk_desktop_ui` sends Settings (and the language editor it opens)
as its `window` stack. The host shows level 0 as a window of its own, not a
sheet, so the workspace stays usable, and puts anything above it on it as a
sheet. The window's close button runs the dialog's Close.

It never writes config itself: each edit sets the same working copy and
marks the struct dirty, and `Desktop._sync_settings` applies it, side effects
included (stale inlay hints cleared, cursors re-revealed on a wrap change,
the window cap enforced, LSP re-configured). Close syncs before it resets.

The preview node is the `CodePreview` shared with the welcome window. Its
tree carries the palette version, so it repaints once the core has applied a
new theme.

## File tree

The file tree stays the core's: the model, the flat visible-entry list,
expansion and selection. The host lays `FileTreeOverlay`, a sidebar-material
`NSTableView` with Finder file icons, over its cells. It's a subview of the
cell view, framed from `FileTree.content_rect` (the panel minus its
separator column).

- The separator column is still painted by the core, so dragging it resizes
  the tree exactly as before.
- Row actions go through `tk_desktop_tree_act`: select, toggle, open, or
  menu.
- Opening only stages `opened_path` / `submitted`, as a click does. The tick
  drains it.
- The context menu arms the core's own Rename / Delete popup, which then
  shows as an `NSMenu` through the popup path.
- The overlay is lifted whenever `native_tree_shown()` is false: the tree is
  hidden, or a full-screen modal covers it.

## Status bar

The status row is presentation-only. `CellView.drawNativeStatusBar` redraws
the bottom row's cells, already in the layout buffer, as a window-colored
bar in system type:

- Every part is drawn inside its own cell columns, so every click target the
  core hit-tests stays where it is. `tk_desktop_status_layout` reports where
  the last paint put the parts (`{git, message, targets: [[a, b, active]]}`,
  read straight off `StatusBar`'s hit spans); there's no other core change.
- The run targets become a row of rounded buttons, the chosen one in the
  accent color. The message is set flush right in its span.
- Any other run in a non-default color keeps its color (the green
  uncommitted dot, a red LSP error).
- The cell pass turns anti-aliasing off for the pixel font, so this pass
  turns it back on.

The Mac OS 9 look draws the same parts Platinum-style
(`drawPlatinumStatusBar`): see [platinum-ui.md](platinum-ui.md).

## Find bar

With the macOS-style UI on, Find and Replace don't open the modal prompt.
`_open_find_prompt` / `_open_replace_prompt` leave a one-shot
`native_find_request` (mode + seed), which the host takes with
`tk_desktop_take_find_request` to show `FindBar`, a titlebar accessory
under the tabs.

- The editor stays live while the bar is open, which is the point.
- Each button is one `tk_desktop_find` op through `Desktop.native_find`:
  `next` / `prev` / `replace` / `replace_all` / `mark` / `unmark`. It reuses
  `_find_step`, the Replace dialog's replace-under-caret and
  `_mark_matching_lines`.
- It stores `_last_search`, so F3 keeps repeating the needle.

## Git view

`LocalChanges` (the lazygit-style view) keeps every git operation. The
native window, `GitController`, has the grid view's layout, in native
controls:

- Modified files (as a directory tree), Branches and Commits stacked on the
  left, the focused one's title in bold.
- The selected file's Unstaged and Staged diffs stacked on the right —
  themed and syntax-colored — or, for a branch or a commit, its log /
  details in one pane.
- The focused pane's operations along the bottom. They are the grid's hint
  bar: `LocalChanges.hints()` is one list, painted as text in the grid and
  sent as `hints` for the sheet's buttons, so both offer the same commands
  per pane.

It never re-implements an operation:

- **Selection and focus** go in with `tk_desktop_git_select` and
  `tk_desktop_git_cursor`. The cursor is the diff line clicked.
- **An operation is the view's own key** (`tk_desktop_git_key`): Space
  stages / unstages / checks out, `d` discards / deletes, `M` / `r` merge /
  rebase, `o` compare, `e` reword, `A` amend, `p` / `P` / Ctrl+P pull, push,
  push to.
- **Commit** is the `c` key: the core opens its commit prompt, which comes
  back as an alert like every other overlay.
- **Overlays become alerts on the sheet.** Every in-grid overlay (confirm,
  merge-or-rebase, reword editor, remote chooser, typed remote delete,
  status, output) is answered through `tk_desktop_git_answer` →
  `LocalChanges.native_answer`, which calls the method its Enter calls.
- **State** is `tk_desktop_git`. The right side is `tk_desktop_git_panels`,
  which builds the panels itself (in-grid, `paint` does it) and sends rows
  as `[kind, text]` with `LocalChanges`' `_LINE_*` kinds plus syntax spans.
- **Opening a file** (double-click, Return) runs `_after_local_changes`,
  the same post-input step the in-grid path takes.

The Mac OS 9 look shows the same view as a Platinum window
(`PlatinumGitView`, see [platinum-ui.md](platinum-ui.md)) and the Turbo
Vision look as a cell window the core paints (`TVGitWindow`, see
[tv-frame.md](tv-frame.md)); all three implement `GitSurface`.

**It isn't modal.** In the native app (`Desktop.git_windowed()`, i.e.
`host_owns_menu`) the git view is a window of its own beside the project
window, which keeps its input: `_git_modal()` — the view as the terminal
frontends' in-grid modal — is what the modal checks ask, not
`local_changes.active`. The view notices edits saved meanwhile through its
external-change poll. Opening a file from it leaves it open and brings the
project window forward (`main_focus_request`); Git ▸ Local changes while
it's up raises its window (`tk_desktop_take_window_requests`, bit 8); closing
the project closes it. Its title is `Local changes — <project>`
(`LocalChanges.title`, sent as `title`).

**Docked by default.** `GitWindowPlacement` opens it *docked*: a child
window covering the project window exactly, the two frames synced both
ways (move or resize either and the other follows). A dock box in its
title bar floats it into a window of its own and back — a title-bar
accessory button in the macOS look, the zoom box in the Mac OS 9 look, a
`[▼]`/`[▲]` box where the zoom box sits in the Turbo Vision look (the core
paints the glyph from `git_window_docked`, set by
`tk_desktop_set_git_docked`; the host hit-tests it). View ▸ Floating git
window does the same from the menu (`ACT_TOGGLE_FLOATING_GIT`), and with
the view closed it flips the remembered choice; the host sets
`git_window_docked` from that choice when it applies a project's geometry,
so the checkmark is right before the window first opens. Syncing a move
of the docked window to the project window detaches it while the parent
moves: a parent carries its children along, so the git window would move
twice and every drag event doubled the offset. Opening a file from a
docked view steps it aside (hidden, since a child can't go behind its
parent) until Git ▸ Local changes brings it back. The choice (`gitDocked`)
and the floating frame (`git`) are remembered per project and per display
configuration next to the floating panels' in the project's geometry
file; a floating frame is fitted to its display when shown. While it is
key, `tk_desktop_set_git_window_key` makes a chord the menu replays (⌘C)
land in it rather than the editor behind, `keyView` maps it to its
project window for menu actions, and ⌘W closes it.

**Swift gotcha found here:** `TurboKod.swift` is the app's main file, and
in a main file a top-level `let` is initialized only when execution reaches
its declaration. Constants declared below `app.run()` read 0 forever. Put
them in an `enum` as `static let`s (lazily initialized), as `GitPane` /
`GitLine` do.

## Popup menus

The anchored popups become a real `NSMenu` at their anchor cell: the
editor and tab context menus, spelling, the test gutter, diagnostics and
LSP status. Each menu struct has `native_items()`, the same rows its
`paint` draws, as `NativeMenuItem(label, code, enabled)`, and `choose(code)`.

- `tk_desktop_popup` exports the open popup.
- `tk_desktop_popup_choose` answers it: the picked code, or 0 when it was
  dismissed. Either way it goes through the menu's own `_on_*_submit`
  handler, exactly like an in-grid pick or Esc.
- Diagnostic quick fixes answer `DIAGNOSTIC_MENU_ACTION_FIX_BASE + i`. They can arrive
  while the menu is open, and the host rebuilds the open `NSMenu` in place
  when the export changes.
- The git gutter's hunk peek stays in-grid: it's an inline diff with a
  Revert bar, not a menu.

## First-launch welcome window

On the native app's first launch (`config.welcome_done` false), the host
shows `WelcomeController` after the first frame. It offers three look
cards, Modern macOS (`native_ui`), Retro and Mac OS 9 (`platinum_ui`, see
[platinum-ui.md](platinum-ui.md)), plus theme, font and size popups.

- Each choice applies live to the window behind it through
  `tk_desktop_welcome_apply` → `Desktop.apply_welcome`, which persists, so
  every other window follows via the config poll.
- Picking a look also picks its natural theme, font and size: One Dark /
  GitHub Light (by system appearance) with SF Mono 13, Turbo C++ 3.0 with
  the VGA font, or GitHub Light with Chicago. The popups stay editable afterwards.
- Closing the window, by Get Started or the close button, sends the final
  apply with `done`, which sets `welcome_done`.
- The options come from `tk_desktop_welcome_options`: the theme names and
  the built-in font labels. The host appends the system's monospace
  families.
- Scripted captures skip the window unless `TK_WELCOME=1`, which also makes
  `TK_CAPTURE` grab it.
- TurboKod ▸ Welcome to TurboKod… reopens it at any time.
- A preview pane under the popups paints a code sample through the theme's
  actual editor and syntax slots (re-read from the core after every apply),
  in the chosen font and size.

## Scripted captures

`TK_CAPTURE_WINDOW=1` renders the whole window offscreen (titlebar, tab
strip, an attached sheet), so it works with the display asleep, unlike
`screencapture`. `TK_OPEN` takes a comma-separated list of files, and
`TK_CAPTURE_PICKER_QUERY` types a query into a picker the actions opened,
and `TK_CAPTURE_PICKER_ACT` runs one of its actions a second later (Find in
Project's `send_to_panel` fills the Find Results pane).

## Adding a dialog

1. Add its `active` condition to `native_dialog_active`.
2. Skip its `paint` under `native_ui()`.
3. Describe it in `_native_dialog_json`.
4. Add a `native_<x>_answer` that feeds the result into its existing submit
   handler, and export it.
5. Add a `show…` case to `pollNativeDialog` in `TurboKod.swift`.

Tests live in `tests/test_native_ui.mojo`.
