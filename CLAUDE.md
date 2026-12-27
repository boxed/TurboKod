# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A port of Turbo Vision to Mojo. Two distinct trees:

- **`src/turbokod/`** — the Mojo port. **This is the product.** All new work goes here.
- **`tvision/`** — a vendored snapshot of the upstream C++ reference (`magiblot/tvision`, its own `.git` inside). **Read-only reference.** Do not edit unless explicitly asked. When porting behavior, mirror it in Mojo rather than touching this tree.

`examples/` and `tests/` are Mojo. `pixi.toml` and `run.sh` drive the toolchain. `docs/` holds longer-form notes referenced from here ([docs/README.md](docs/README.md) is the index).

## Two frontends — both must always work

The Mojo core (`src/turbokod/`) is the model; it has **two supported frontends** sitting on top of it, and both are first-class — neither may be broken by changes to the core:

1. **Terminal** — `./run.sh <entry>.mojo` builds a standalone Mojo binary that drives the user's terminal in raw mode via `terminal.mojo` (ANSI output, escape-sequence input). This is the simplest path and what `examples/` and ad-hoc demos use.
2. **Native macOS (Swift)** — `./run_swift.sh [project]` builds the Mojo core as a shared library (`libturbokod.dylib`) exposing the C ABI in `native_api.mojo`, and runs it under a Swift/AppKit host (`app/swift/TurboKod.swift`) that owns the window, menu bar, font rendering (IBM VGA, 8×16pt cells: a bundled 16×32 redraw that embeds the original Px437 8×16 pixels for 1x screens), and input. This is the shipped desktop app (`TurboKod.app`).

Both consume the same `Desktop` / `Canvas` / `Event` machinery. New core features should reach both surfaces — terminal-only or Swift-only changes to anything below the frontend boundary are a smell. Concretely: if you touch `desktop.mojo`, `editor.mojo`, anything in `src/turbokod/` other than `terminal.mojo` or `native_api.mojo`, verify both paths still build and run.

Frontend-specific code lives only in:
- **Terminal**: `src/turbokod/terminal.mojo` (raw mode, ANSI, Python interop for `termios`/`select`) and `src/turbokod/app.mojo` (the loop).
- **Native macOS**: `src/turbokod/native_api.mojo` (`@export`-ed C ABI), `app/swift/TurboKod.swift` (AppKit host), and `app/turbokod-shim/` (Rust shim for pty / onig handle registry / listdir).

Everything else — widgets, Editor, Desktop, syntax highlighting, LSP/DAP, file tree, dialogs — is shared and must stay frontend-agnostic.

### CLI launcher (`tk`) + bundled terminal frontend

`TurboKod.app` ships a **second terminal frontend binary**, `Contents/MacOS/tk-tui`
(source: `app/tui/main.mojo`), and self-installs a `tk` CLI helper to
`~/.local/bin/tk` on first launch (`installCliHelperIfNeeded` in `TurboKod.swift`).
`tk <path>` opens the native app; `tk --tui <path>` or any SSH session
(`$SSH_CONNECTION`/`$SSH_TTY`/`$SSH_CLIENT`) runs `tk-tui` instead.

Unlike the `run.sh` terminal build (which compiles the whole core into a ~4.6 MB
standalone binary), `tk-tui` is the **C-ABI counterpart of the Swift host**: it
reaches the `Desktop` *only* through the `tk_desktop_*` C ABI in `native_api.mojo`
and rpath-loads the same bundled `libturbokod.dylib` — so it stays ~190 KB and the
bundle carries one copy of the core, not two. It reuses `terminal.mojo`'s raw-mode /
`parse_input` / diff-`present` verbatim; the only host code is the frame glue
(layout-buffer → `Canvas` unpack, `Event` → `tk_desktop_key`/`mouse`/`mod_key`/`paste`).
It imports **only** the light frontend modules + `file_dialog` — never `desktop`/
`editor`/`highlight` (that's what keeps it small; check the binary size if you add
imports). The in-grid `FileDialog` is the only frontend-owned UI (the Swift host uses
a native `NSOpenPanel` for the same Open / Quick-Open / Open-Project actions).
`run_swift.sh` builds, bundles, and ad-hoc-signs it alongside the Swift binary.

### Menu surface

`Desktop.menu_bar` holds the menu definitions for both frontends; how it's *displayed* depends on the frontend. The terminal frontend paints it in-grid; the Swift frontend hides the in-grid version and mirrors it as a native `NSMenu` via `Desktop.host_owns_menu` + the snapshot/invoke C ABI. Both surfaces share the menu data, so any change to `build_menus` (in `app_menus.mojo`, called by both `native_api.mojo` and `examples/desktop.mojo`) / project menu / Window menu / Edit-menu-extras logic shows up in both immediately. Don't bypass `menu_bar` by hardcoding NSMenu items in `TurboKod.swift`.

Full details in [docs/native-menu.md](docs/native-menu.md).

### macOS-style UI (native macOS)

View ▸ macOS-style UI (`config.native_ui`) hands dialogs to the Swift host as
real AppKit sheets. The core keeps each dialog's state and submit handler; the
host polls `tk_desktop_native_dialog` (JSON) and answers via
`tk_desktop_native_*_answer`, which runs the same submit path as the in-grid
button. Windows become frameless tabs (`WindowManager.tabbed`) under a
native tab strip fed by `tk_desktop_tabs`. Quick Open / Find Symbol / Find
in Project run as one native picker sheet over the core's own search
machinery (`tk_desktop_picker*`); popups are `NSMenu`s; history, merge
and review are native sheets / overlays driving the core through the same
methods the grid path calls; the git view is a non-modal window of its own
in every native look (below); the file tree and status
bar are native overlays over their cells; Settings and Project Settings are
declarative dialogs (below), Settings in a window of its own; tool panes get native headers
(the debug pane's stack and variables native tables too) and editors a
native overlay scroller.
Swift trap: constants below `app.run()` in `TurboKod.swift` (the main file)
read 0 — use `static let`s in an enum. Full details in [docs/native-ui.md](docs/native-ui.md).

### Declarative dialogs

New dialogs describe themselves once (`ui()` → a `UINode` tree, plus
`ui_set` / `ui_act`) and are drawn by two projectors: `ui_grid.mojo` in cells
(one set of layout rules — margins, right-aligned form labels, centered
buttons) and the Swift `DeclarativeController` natively. Register a dialog in
`Desktop.ui_surfaces` / `ui_tree` / `ui_apply`; don't hand-place grid widgets
or hand-build a Swift twin. Full details in
[docs/declarative-ui.md](docs/declarative-ui.md).

### Mac OS 9 look (native macOS)

View ▸ Mac OS 9-style UI (`config.platinum_ui`) is a third projector:
the host lays out and draws the declarative dialogs, the confirm, prompt
and message-request alerts, the Find / Replace window and the popup menus
itself, in pixels, Platinum-style (`PlatinumDialog` / `PNode` in
`TurboKod.swift`), and the project window's chrome: borderless, in a
`PlatinumMainFrame` with Platinum tabs over the tabbed layout and a
scroll bar in a 2-column `Window.scroll_gutter`, the status bar (redrawn
over its cells from `tk_desktop_status_layout`), and the git view
(`PlatinumGitView`, over the same `tk_desktop_git*` calls as the macOS
`GitController`). The menus stay the system menu bar and everything else the
classic grid. Gate on `host_draws_dialogs()`
(dialogs) or `host_tabs()` (tabbed layout), not `native_ui()`, for
anything those do. Find a window's grid with `NSWindow.cellView`, not
`contentView as? CellView`. Text goes through `Platinum.text`
(no kerning, whole-point advances) — `NSString` drawing smears the bitmap
look. Full details in [docs/platinum-ui.md](docs/platinum-ui.md).

### Turbo Vision look (native macOS)

In the native app the Turbo Vision look is tabbed too (`Desktop.tv_frame()`):
one window per project, the in-grid tab bar, and the window borderless inside
a Turbo Vision frame of cells (`TVMainFrame` in `TurboKod.swift`; the ring
from `Desktop.paint_frame`) whose close box closes the project, zoom box goes
full screen (Option: fills the screen), and title row carries the focused
file's proxy icon. The declarative dialogs (pickers, Find in Project, Project
Settings, …) open in a Turbo Vision-framed window of their own
(`Desktop.dialog_window`, `TVDialogWindow`), as in the other looks; the git view
gets its own cell window (`Desktop.git_window_open`, `TVGitWindow`); the floating
panels' window is borderless too, its frame cells the core paints around the
panel stack (`Desktop.panels_framed`, `pollTVPanelChrome`). The terminal frontends keep overlapping windows — don't
make the overlapping layout depend on anything but `host_owns_menu`. Full
details in [docs/tv-frame.md](docs/tv-frame.md).

### Git view window (native macOS)

In the native app the git view is **not modal**: it opens in a window of its
own in every look (`GitController`, `PlatinumGitView`, `TVGitWindow`) titled
"Local changes — <project>" (`LocalChanges.title()`), while the project window
stays live. By default it's *docked* — a child window over the project window,
frames synced both ways — and a dock box in its title bar floats it and back
(`GitWindowPlacement`). Opening a file from it keeps it open (a docked one
steps aside); Git ▸ Local changes again raises it. The docked choice and the
floating frame are remembered per project and per display configuration next
to the floating panels'. The core gates the modal
on `_git_modal()` (`local_changes.active and not git_windowed()`) — don't test
`local_changes.active` for "blocks input"; the terminal frontends keep the
in-grid modal. Full details in [docs/native-ui.md](docs/native-ui.md).

### Tasks (worktrees)

A task is a git worktree in a `Desktop` of its own (File ▸ New task…,
Cmd+Alt+N; View ▸ Tasks, Cmd+Alt+T). `git worktree list` is the record —
nothing is stored — and worktrees go in `<parent>/<repo>.tasks/<name>`,
made by a script that runs the project's `.turbokod/worktree-setup.sh`.
Desktops publish their task's state into a shared `TaskRegistry` every
frame (hidden windows included) for the Tasks panel; hosts with several
Desktops (native: same-frame windows, one shown; `tk-tui`: one handle per
task) drain its show / close requests, and a Desktop without a host
registry switches in place. A removal is queued for another Desktop of the
repository to run, never the one being closed. Full details in
[docs/tasks.md](docs/tasks.md).

### Projects as tabs (native macOS)

View ▸ Projects as Tabs (`config.project_tabs`) is the tasks machinery
widened from one repository to every project: windows stay one per
`Desktop`, one is on screen, and the others are ordered out in its frame and
keep ticking. The tabs (one per repository, its tasks sharing it) come
from the `TaskRegistry` summaries (`project_tabs.mojo`), and a click is the
registry's `show` request. Turbo Vision paints them on the grid's top row
(`_top_rows()`, never `0 if host_owns_menu else 1`). The other looks' hosts
draw a second tab strip from `tk_desktop_project_tabs`. The rule that one
project window is on screen lives in `pollProjectTabsMode`. Full details in
[docs/project-tabs.md](docs/project-tabs.md).

### Remote access (iOS app)

The native app answers remote clients on a unix socket,
`~/.config/turbokod/remote/remote.sock` (user-only, never a network port).
`tk --remote` relays it over SSH for the iOS app (`app/ios/`): JSON lines
answered by `remote_respond` (`remote_api.mojo`) from every Desktop the host
holds. The socket threads are in the shim (`remote.rs`). Terminals aren't
relayed: the phone attaches to their tmux sessions itself. It's read-only
but for opening a project (`open_project`, which the Swift host carries
out), and the app must be running. The phone app is Swift plus the Mac's own
`Editor` compiled for iOS (`app/ios/core`: `mojo build --target-triple
arm64-apple-ios…`), which highlights, wraps and paints the text `read`
sends, and the Mac's `tk_vt.c` over an iOS build of libghostty-vt. A core
change that calls something new outside libc (the shim, a dylib) breaks
the iOS link until `app/ios/core/ios_shim.c` supplies it. `make ios` builds
it, `make ios-e2e` runs it in the simulator against a scratch sshd +
headless TurboKod. Full details in
[docs/remote.md](docs/remote.md).

### Claude chats

File ▸ New Claude chat is Claude Code without a terminal: a relay
(`app/claude-relay`, shipped as `Contents/MacOS/tk-claude`) owns the process
and its event log, outlives the app, and serves any number of viewers.
`ClaudeSession` (`claude_session.mojo`) is one viewer's model and `ClaudeView`
draws it in cells inside a `TerminalPane` with `is_chat()`. The phone, the
macOS-style look and the Mac OS 9 look draw natively from a Swift twin of the
model, `ChatSession` in `app/chat`, over a line of their own (`tk-claude
join`): change how events are read or prompts answered in both. A viewer shows only
what the log says, the user's own messages included, so screens agree. Test
with `tests/fixtures/fake_claude.py` (`TK_CLAUDE`), never the real Claude. Full
details in [docs/claude-relay.md](docs/claude-relay.md).

### Dock edges and auto-hide

Each tool panel docks to an edge of its own (`PanelDock.edge`:
bottom, top, left, right, or floating) and can auto-hide (rolls up when an
editor gets the focus, back out when the panel does). `Desktop._dock_layout`
cuts the edges off the window in `config.dock_order` (Settings ▸ Panels,
with a preview); the bottom stack keeps its per-pane heights, the other
edges are filling stacks (`_edge_slots`, the floating window's algorithm), and
a rolled-up side column becomes a strip of vertical tabs. Walk `_dock_slots`
for "every docked pane" — never assume a pane is at the bottom — and
`effective_edge` for where a pane is. Full details in
[docs/dock-edges.md](docs/dock-edges.md).

### Floating panels (native macOS)

Floating is a dock edge: panels whose edge is `EDGE_FLOAT` render in a second
native window, leaving the rest in the main window. It's a Swift-only
*presentation* surface like the native menu: the Mojo core keeps one `Desktop`
with a parallel `paint_panels` / `handle_panels_event` surface, and the host
says whether it has that window (`float_allowed`; without one a floating panel
docks on its `home_edge`); the terminal frontend never floats. Window geometry
and whether the window is open are remembered **per display configuration**
(keyed by `CGDisplay` UUIDs + resolutions), so unplugging the external display
the panels lived on docks them automatically.

Full details in [docs/floating-panels.md](docs/floating-panels.md).

### Per-area fonts (native macOS)

The Font is the code's; terminal-like panes, the debugger and (outside the
Turbo Vision look) the UI can each have a face of their own at the one
shared cell size. A cell carries a font slot (`Cell.font`) stamped by
`Canvas` from `canvas.font`. A view switches the slot around its *content*
(not its chrome) and restores it after. Chrome stays UI: the framework's
inputs, scroll bars and dividers draw through `Canvas.begin_chrome`, which
forces the UI slot and counts `Canvas.misplaced_chrome` when they land in
content (tests assert 0). The Turbo Vision look's cell is
always the built-in VGA font at its ideal size, and its UI is drawn in it,
because box drawing only joins up in that font.

The Terminal and Debugger fonts can also have a size of their own, and so
can the code in the Turbo Vision look. Their
content is then a *sub-grid*: a canvas of that font's cells placed over
the pane's rect (`Canvas.place_sub_grid`, `GridFrame`), drawn by the host
after the frame. At the screen's cell size (always, in the terminal
frontends) placing just copies the cells in. A view painting an area's
content goes through a `GridFrame` (or `GridSelection.set_frame`) and maps
mouse events with it before hit-testing. Editor calls take
`Window.editor_view()` (the code grid), never `interior()`, and a popup
anchored at an editor's request maps back with `Desktop._code_anchor`. Full details in
[docs/area-fonts.md](docs/area-fonts.md).

## Running the Mojo code

**Always run `make` after making a change** (build-only, no launch) so the user can test immediately. Don't leave a change unbuilt.

Two entry points: `make` (build-only, no launch) and the `./run.sh` / `./run_swift.sh` wrappers (build + launch).

Build-only (use after editing Mojo source — keeps both frontends compilable *and* refreshes the bundled dylib so a Dock relaunch of `.app` picks up the new code):

```sh
make            # build both frontends, no launch
make app        # build .build/TurboKod.app
make tui        # build examples/desktop.mojo (canonical terminal entry)
make test       # build + run every tests/test_*.mojo suite
```

Terminal path (build + launch):

```sh
./run.sh examples/hello.mojo     # demo: windowed greeting
./run.sh examples/boxes.mojo     # demo: arrow-key navigation
scripts/run_tests.sh             # pure-data test suites, no TTY required
```

Native macOS path (build + launch):

```sh
./run_swift.sh                       # restore previous session
./run_swift.sh /path/to/project      # open a project
./run_swift.sh path/to/file.mojo     # open a single file
TK_CAPTURE=/tmp/shot.png ./run_swift.sh   # headless render then quit
```

`run.sh` does `mojo build -I src` and runs the resulting native binary. We use `mojo build` (not `mojo run`) because `mojo run` is JIT-only and silently ignores `-Xlinker` — the build step is what makes linking C deps (e.g. libonig for TextMate-grammar highlighting) actually work. Built binaries are cached under `.build/` keyed by source path; the script skips the build when no `.mojo` file in `src/` (or the entry point itself) is newer than the cached binary, so repeat runs are essentially free. Pixi tasks (`pixi run hello`, `pixi run test`, `pixi run boxes`) all route through `run.sh`.

`run_swift.sh` does four builds in dependency order, each cached by mtime: the Rust shim (`app/turbokod-shim/`), the Mojo shared library (`.build/libturbokod.dylib` from `native_api.mojo`), the Swift binary (linked against the dylib + AppKit), and the `tk-tui` terminal binary (`app/tui/main.mojo`, also linked against the dylib — see the CLI-launcher section above). It then assembles `.build/TurboKod.app` and `exec`s it. The bundle layout (dylib in `Contents/Frameworks/`, `@rpath` resolution, resource chdir for Mojo's relative paths) is detailed in [docs/app-bundle.md](docs/app-bundle.md) — including the stale-bundle-dylib gotcha that `make app` exists to solve.

Both scripts honor `TURBOKOD_BUILD_ONLY=1` to skip the launch — that's how the make targets reuse them without spawning processes.

First build of a fresh entry point is ~8–12 s; cached re-runs are ~0.5 s.

### The test suites

`tests/` holds one entry point per topic — `tests/test_editor_edit.mojo`, `tests/test_git.mojo`, `tests/test_lsp.mojo` and so on — each run by `std.testing.TestSuite`: `main()` is just `setup_test_env()` plus `TestSuite.discover_tests[__functions_in_module()]().run()`, which runs every `test_*` function in the file (in definition order), keeps going past a failure, and reports PASS/FAIL per test. Shared fixtures (`_key`, `_SCREEN`, `_temp_path`, `_run_git`, …) live in `tests/support.mojo`, which the suites import as a sibling module (no extra `-I` needed). Together they exercise everything that doesn't need a TTY.

```sh
scripts/run_tests.sh              # all suites: build concurrently, run serially
scripts/run_tests.sh git editor   # only suites whose filename matches a filter
```

The runner builds all suites in parallel and then runs them one at a time, which keeps the output readable. Suites are safe to run concurrently, including several copies of the same one (mutation testing does this): each process gets its own scratch `$HOME` under `/tmp/turbokod_test_home/<pid>-<start ms>` (`setup_test_env`; tests that write into it use `_test_home()`), and anything else a test writes goes under `_temp_path(...)` or another per-process path. `_sweep_process_dirs` deletes the dirs of processes that have exited. Keep new tests that way: no fixed scratch paths. The runner fails the run on any compiler warning.

When you add a test, put it in the topic file it belongs to as a top-level `def test_<name>() raises:` — discovery is by name, and that exact signature is required (anything else fails the suite at *run* time with "nonconforming signature", not at build time). Corollary: never name a helper `test_*`; prefix it `_`. Run one test with `./run.sh tests/test_git.mojo --only <test_name>` (`--skip` also works). (The hand-written `main()` lists this replaced let tests be defined but never called — the old monolith had 43, three of which encoded behavior the product had long since changed.)

This was one 23k-line `tests/test_basic.mojo` until it crossed a compile-time cliff in this Mojo version: a full `mojo build` went from ~5 minutes to over two hours, so it stopped being run at all. Same tests, 16 files, ~2m40s cold and seconds warm. Keep the files roughly under ~2.5k lines and this stays true.

None of it exercises the Swift frontend; for that, smoke-test with `TK_CAPTURE=/tmp/shot.png ./run_swift.sh` (renders one frame to PNG and quits).

### Big structs destroy out of line

Mojo turns an error into a return value, so every call that can raise gets
its own cleanup path, and each one destroys every live local. A struct with
no `__deinit__` of its own is destroyed by a generated destructor that is
expanded in place, field by field, nested structs included; a declared one
is a call. A test holding
a `Desktop` (hundreds of fields) across thirty asserts came to 224k LLVM
instructions, and LLVM's single-threaded pass over those copies was most of a
suite's build. So `Desktop`, `Editor`, `Window` and every other struct whose
inline destructor would exceed 40 field destructions has

```mojo
    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass
```

which turned `test_desktop`'s build from 188 s into 42 s, halved its peak
memory, and the whole suite build from 462 s into about 205 s.
`scripts/struct_deinit_check.py` (part of `make check`) fails on a struct
that grows past the limit without one; `--rank` lists them all. To see where
a build's time goes: `mojo build --mlir-timing --mlir-timing-display=list`
with `MODULAR_CACHE_DIR` at an empty directory (the "Rest" line is LLVM), and
`--emit llvm` to find the functions that are huge.

### Keep the build warning-free

**Zero compiler warnings is a hard rule.** A clean build must emit *no* warnings — not "no new warnings." If you touch a file, fix any warning it emits, including pre-existing ones you happen to surface. Don't let warnings accumulate; a noisy build trains everyone to ignore the one warning that actually matters.

Mojo only reports warnings for files in the *current* build's import graph, so no single build sees all of them. **`make check` is the sweep** — it builds every entry point in the repo, runs every suite, and fails on a single warning:

```sh
make check                      # everything: all entry points + suites + warning gate
scripts/check_all.sh --quick    # same minus the test run (build + warning gate only)
```

Use it before committing. The narrower commands are still there for a fast inner loop (`make` / `scripts/run_tests.sh`), but neither is a complete sweep on its own:

- `native_api.mojo` is compiled **only** by the dylib build, so its warnings never appear in the test or TUI builds — that's where `@export` / C-ABI diagnostics live.
- `bench/*.mojo` and most of `examples/*.mojo` are compiled by **no** other target. `make` builds two entry points and `run_tests.sh` builds the suites; everything else went unchecked, which is exactly where warnings rotted unnoticed until the Mojo 1.0 bump surfaced eight of them in `bench/fold_bench.mojo`.

`make check` costs a few minutes cold (each standalone entry point is a full core compile) and is near-instant warm, which is why it's a separate target rather than part of `make`.

## Mojo port architecture

Single-pass dataflow per frame: widgets paint into the back `Canvas` → the frontend presents it. For the terminal frontend, `Terminal.present` diffs against the front canvas and writes only changed cells as ANSI sequences. For the Swift frontend, `tk_desktop_layout` packs the back canvas into a `[codepoint, fg|bg<<8|style<<16, underline]` buffer that Swift rasterizes with Core Text. Either way, the source of truth is the same `Canvas`.

Layer boundaries (lower depends on upper, never the reverse):

```
Terminal frontend                Native macOS frontend
─────────────────                ────────────────────
app.mojo                         TurboKod.swift (AppKit host)
 └─ terminal.mojo                 └─ native_api.mojo (@export C ABI)
                                       │
                ┌──────────────────────┘
                ▼
         desktop.mojo  (Desktop: windows, editors, LSP/DAP, menus)
              │
              ▼
         canvas.mojo  (2D Cell grid + draw primitives, pure Mojo)
              │
              ▼
         cell.mojo, colors.mojo, geometry.mojo, events.mojo
view.mojo   Drawable trait + Label/Frame/Fill widgets — sits beside app/desktop
```

Pure-data modules (everything except `terminal.mojo`, `app.mojo`, `native_api.mojo`, and the Swift host) are TTY-free *and* AppKit-free and unit-testable directly. The frontend boundary is `Canvas` going out and `Event` coming in — nothing below it should know whether it's running under a terminal or under AppKit.

### Bottom-docked tool panes — two transports

The bottom dock hosts three kinds of output pane, split by how the child process is wired:

- **Pipe-backed (`DebugPane`).** The **run/debug pane** (`run_manager.mojo`'s `RunSession` + `DebugPane`, pipe stdin/stdout/stderr) and the DAP "test under debugger" path. Output is a `TextLog` that decodes SGR color only. Because the child sees `isatty()==false`, the run path exports `COLUMNS`/`LINES` (sized to the pane via `Desktop._debug_pane_term_size`) so well-behaved tools wrap to the pane width.
- **pty + `Vt`-backed (`TerminalPane`, `TestPane`).** The **shell terminal** and the **test runner** (`pytest`) run on a real controlling pty (`PtyProcess` → `tk_pty_spawn`), so the child sees `isatty()==true`: it auto-detects color, sizes from the kernel, reflows on a SIGWINCH when the pane is resized, and its `\r`/erase-driven progress line renders correctly (the `Vt` emulator interprets what `TextLog`'s `parse_sgr` would mangle). `Vt` is **libghostty-vt** behind a flat C ABI in the shim (`app/turbokod-shim/src/tk_vt.c`, the only code that sees Ghostty's headers), built at a pinned commit by `scripts/build_ghostty.sh`. It is a *handle*: copies alias, there is no destructor, and the owning pane calls `release()` (removal + `Desktop.shutdown`) — `close()` keeps it so a re-opened pane shows its old screen. With `config.terminal_tmux` a `TerminalPane` in a project is a control-mode client (`tmux -CC`, `tmux_control.mojo`: tmux sends the program's output, the pane's own `Vt` lays it out and reflows it) of a session on the user's default tmux server (`tmux_session.mojo`), tagged with its project: closing the project or quitting only detaches, `_set_project` re-attaches, and only the pane's close button kills the session. Ctrl+R then runs the target in such a pane too (`run_target`) instead of the pipe-backed run pane, and Ctrl+T the tests (`tests`, session `<project>-tests`) instead of `TestPane`, so a long test run survives a restart; debugging stays on DAP. Full details in [docs/terminal-emulation.md](docs/terminal-emulation.md). `TestPane` owns its child + grid (no separate session slot); `Desktop.test_tick` just pumps it and mirrors the exit code to the status bar.

Test runs report live through `TEST_REPORT_URL` — JSON-line events a runner appends to a file or POSTs to an HTTP URL; TurboKod's panes hand it a file (`test_report.mojo` reads it; the bundled `data/pytest_plugin/turbokod_pytest.py` writes it, loaded via `PYTHONPATH` + `PYTEST_ADDOPTS`). Both test panes (`TestPane` and the tmux tests `TerminalPane`) embed a `TestResultsView` (`test_results.mojo`) shown instead of the grid once the runner reports (no toggle: a runner that doesn't report keeps the grid); in the macOS-style and Mac OS 9 looks its header / list / detail are host items the host fills with native views (`TestResultsHost`, fed incrementally by `tk_desktop_test_results`). Full details in [docs/test-reporting.md](docs/test-reporting.md).

The Vt-grid behavior shared by both pty panes — grid paint, scrollback view, selection (cell/word/line drag) + copy, and the key→pty / mouse→pty wire encodings — lives in **`terminal_view.mojo`** (`GridSelection` + `paint_grid` + `forward_key_to_pty`); the wire encodings themselves are Ghostty's (`Vt.encode_key` / `Vt.encode_mouse`), so they follow whatever modes the program enabled, kitty keyboard protocol included. Each pane keeps its own `Vt` + `PtyProcess` and the chrome/title/command-strip concerns specific to it. Clickable `File "...", line N` / `path:N` traceback links are detected by **`output_links.mojo`** (shared by `DebugPane` and `TestPane`); a pane scans its visible rows each paint, underlines the spans, and turns a click into an `open_file_at`. When you add a tool pane, decide pipe vs pty by whether the child wants a TTY, and reuse `terminal_view` / `output_links` rather than reimplementing.

## LSP: byte columns are not `Position.character`

The editor's columns are **byte** offsets. LSP's `character` is an offset in
the *negotiated* encoding, and the spec default is **utf-16** — we ask for
utf-8 in `general.positionEncodings`, but a server that never implemented
3.17 negotiation silently keeps utf-16, and then every column crossing the
transport is wrong on any line with multibyte text (an em dash is 3 bytes /
1 unit; an emoji 4 bytes / **2**). That corrupts rename and formatting edits,
not just navigation.

`lsp_position.mojo` owns the conversion; `_PositionRemapper` applies it as a
blanket JSON walk at the transport boundary — outbound through
`_send_request` / `_send_notification`, inbound at the top of the response
dispatch plus the notification and server-request branches. **Don't convert
at individual position-building or parse sites**; a Position is identifiable
(an object with integer `line` and `character`), one walk covers all ~46 of
them, and the two directions being the same walk is what makes round-tripping
opaque server data (`Command.arguments`, resolved completion items) correct.

If you add a request, it gets conversion for free *provided* it goes through
`_send_request`. Never call `client.send_request` directly from `LspManager`.

Verification is three layers, documented in
[docs/lsp-conformance.md](docs/lsp-conformance.md): `make lsp-coverage` audits
the client against the spec's machine-readable metaModel (76/95 methods, zero
untriaged, gated in `make check`), and `tests/test_lsp_conformance.mojo`
drives a scripted server (`tests/fixtures/mock_lsp.py`, scenarios in
`tests/fixtures/lsp/`) through spec-shape and adversarial fixture families.
Add a scenario JSON rather than Mojo when covering a new payload shape — and
note the scenario path goes on **argv**, because `LspProcess.spawn` forwards
only an allowlist of env vars.

An unimplemented method belongs in `DEFERRED` or `WONT_IMPLEMENT` in
`scripts/lsp_spec_coverage.py`, with a reason. The gate fails on anything in
neither, which is the point: a deferral filed as a decision is how a backlog
disappears.

Two safety rules the fixtures encode, because "parse what you can" is wrong
for both:

- A `WorkspaceEdit` that also creates / renames / deletes files is refused
  **whole** (`_parse_workspace_edit` counts the resource operations and
  returns nothing). A rename plus its reference rewrites is one atomic
  refactor; applying half of it breaks the project in a way that applying
  none of it doesn't. We advertise `documentChanges` but deliberately not
  `resourceOperations`.
- `Desktop`/`LspManager` teardown goes through the LSP `shutdown`/`exit`
  handshake before SIGTERM, and it is a **poll state machine**
  (`begin_shutdown` / `shutdown_poll` / `finish_shutdown`) so a window close
  is instant. The native host calls `tk_desktop_begin_close`, drops the
  window, then drains via `tk_desktop_close_poll` off the runloop
  (`drainClosingDesktop`) and frees when done — the app outlives its windows,
  so there is a runloop to finish the goodbye on. `shutdown()` is the
  blocking wrapper, for callers with no "later": the terminal frontend (the
  process is exiting), a Cmd+Q cascade, and tests.
  **Never block a live-UI path on it** — retiring a server (LSP ▸ Restart, a
  settings change to its argv) goes through `Desktop.retire_lsp_manager`,
  which parks the manager on `_closing_lsp` for `process_external_changes` to
  drain.

A third, from a ty deadlock: **a server can be READY, alive and silent**,
so anything that waits on a reply needs a deadline (Find Symbol's
`_expire_find_symbol_lsps`, the code-action resolves, the library probes)
and falls back to what it has. `LspManager.unresponsive_secs()` is how a
feature — and the status bar, which then says `not responding` rather than
`ready` — tells silence from slowness. A minute of it gets the server
killed and restarted, and a restart that doesn't bring it back stops it
until LSP ▸ Restart (`Desktop._lsp_watchdog`).

### One server for every window

In the native app windows share language servers: `Desktop.lsp_pool` (one
`LspPool` per process, from the host) maps language + argv to a live
`LspChannel` (`lsp_shared.mojo`), and a second window's `LspManager` joins it
as a workspace folder instead of spawning, if the server supports
`workspaceFolders.changeNotifications`. Each manager stays a per-window
*session* reading its own inbox, so **every transport call goes through
`_send_request` / `_send_notification` / `_poll` / `_reply`** — never
`self.client` directly, which is the private transport and inert on a shared
one. A server request every window must apply (`client/registerCapability`,
`*/refresh`) reaches all of them, and only one answers (`_reply_muted`).
Without a pool (terminal frontends, tests) nothing changes. Full details in
[docs/shared-lsp.md](docs/shared-lsp.md).

## Case-insensitive search

Anything that compares bytes ignoring case goes through **`case_fold.mojo`** — branchless ASCII folding (`(c - 0x41) <u 26`, `c | is_upper << 5`) with explicit 32-byte SIMD. Don't hand-inline `if 0x41 <= c and c <= 0x5A: c += 0x20` again; that idiom used to be copy-pasted in half a dozen places and each copy sat *inside* an innermost compare loop.

Find and Replace (in-file and project-wide) go through **`LineSearcher`** in `search_options.mojo`, which decides **per line** whether the SIMD scan is provably equivalent to libonig's `(?i)` (needle and line both pure ASCII) or whether that line needs the regex for Unicode case pairs. Never bypass it by calling `build_search_regex` for a find/replace loop — that's the slow path with none of the gating. Adding a new search site means constructing a `LineSearcher` and looping on `search` / `rsearch` / `search_span`.

Full details, the correctness argument for folding UTF-8 in place, and the benchmarks (`bench/fold_bench.mojo`) in [docs/case-folding.md](docs/case-folding.md).

## Find Symbol is an index, not a search

Find Symbol (Cmd+Option+O) does **not** search the project when you
type. It queries a project-wide identifier index (`symbol_index.mojo`,
owned by `Desktop.symbol_index`) with one SIMD pass over a
NUL-separated blob of identifier names: 0.3–1.15 ms a keystroke on a
12k-file repo, against the 160–490 ms wall / ~2.7 s CPU the old
per-keystroke `rg` cost.

Three things to know before touching it:

1. **`rg` is still the fallback and must stay one.** `is_ready()` gates
   the fast path; while the index is cold or mid-sweep,
   `Desktop._run_find_symbol_query` spawns the old `rg` runner. That's
   what makes a staleness bug cost latency instead of results. Don't
   delete the runner.
2. **The blob is segmented per file on purpose.** A globally-deduped
   table is smaller but can't retire a re-indexed file's names without
   an inverted index, so it leaves ghosts. Re-indexing is a segment
   swap; cross-file dedupe happens at query time.
3. **The unsaved-buffer overlay runs *after* the build/sweep, never
   before.** Both read from disk and retire buffer-derived segments, so
   `_overlay_dirty_buffers` is called when the index reaches ready.
   Putting it in `_prepare_symbol_index` looks right and is silently
   undone.

4. **The row's location is ranked, not first-seen.** A name is
   reported at its best `seed_priority` (`symbol_seed.mojo`: a
   definition in source beats a definition in a test beats a mention
   beats anything in `.rst`/`.md`/dotfiles), whatever order the files
   were indexed in. Both the index and the `rg` fallback rank through
   that one function. Without it, `Column` in iommi opened the
   changelog — the seed is where the user lands when no LSP for the
   language is up, which is the normal state while reading docs.

Adding a search site here means constructing the query through
`SymbolIndex.search`, and any new location seed must go through
`verify_occurrence_in` before it reaches an LSP or `_jump_to` — that
check is the reason a stale entry can't produce a wrong jump.

Related: `stat_file` now reports `mtime_nsec`, because `st_mtime`'s
one-second granularity misses a same-second same-size rewrite (what
`git checkout` produces). Use `FileInfo.same_content_stamp` for any new
"did this change?" comparison rather than `mtime_sec` alone.

Full details, the proof that the old regex was equivalent to a literal
substring search, and the measurements in
[docs/find-symbol-index.md](docs/find-symbol-index.md).

## Settings are global, and the config file has many writers

`~/.config/turbokod/config.json` (`config.mojo`) is one file with N writers: the native app builds **one `Desktop` per window** plus an always-alive chrome Desktop for the menu bar, and every `tk-tui` process adds another. Each holds its own `TurbokodConfig`, loaded when it was created, and each `_persist_config` writes the **whole** file. Saves are frequent and mostly invisible — merely switching files persists the recents list.

So two rules:

1. **Never write the config from a snapshot.** `Desktop._persist_config` goes through `save_config_merged`, which takes an exclusive `flock` on `config.lock`, re-reads the file, three-way merges (`merge_config`: a field differing from `_config_baseline` is one *we* changed and wins; every other field keeps the on-disk value), writes, and hands back the merged config to adopt. The bare `save_config` is the unconditional overwrite — only for a holder with no baseline, i.e. a test-constructed `Desktop` that never called `load_config_from_disk`.
2. **Settings are global, so changes have to propagate.** `Desktop._poll_config_file` (from `process_external_changes`, the one per-frame hook both frontends run) re-stats the file every `_CONFIG_POLL_MS` and adopts a change made by another window or another process. An occluded window doesn't tick, but the tick precedes its next frame, so nothing stale is ever drawn. Skipped while a Settings window is open — the merge on save covers that window.

`merge_config` is driven off the **serialized keys**, not a hand-written field list, and it must stay that way. A field-by-field merge is only correct while everyone remembers to extend it; a field left out reads as "unchanged" on every save, so the setting gets reverted the instant it's written — silently. `test_merge_covers_every_persisted_field` walks the serialization and fails if that ever regresses. Adding a config field therefore means touching `_config_to_json` + `_config_from_json` and nothing else.

## Themes

A color theme (Settings ▸ Theme, default "Turbo C++ 3.0") retints **both**
syntax highlighting and the UI chrome. A `Theme` (`theme.mojo`) is just a
256-entry RGB palette; every widget paints through *palette indices* (the named
constants in `colors.mojo`) and both frontends resolve indices→RGB at the edge —
Swift via `tk_theme_palette`/`tk_theme_version`, the terminal via truecolor
`attr_to_sgr_rgb`. So swapping the palette retints everything with no change to
the ~450 `Attr(...)` paint sites. Reserved indices `16..29` (`EDITOR_BG/FG`, the
7 `SYN_*` token roles, `PANE_BG/FG`, `CARET_FG/BG`, `BORDER_FOCUS`) decouple editor + syntax +
tool-pane + caret + border colors from the ANSI-16 chrome slots. `Desktop.active_theme` owns the palette;
`set_theme` bumps `theme_version` so both frontends refetch. Theme switching is a
pure palette swap — no re-tokenize. Settings itself doesn't cover the workspace
on macOS (so the retint is visible): it gets a window of its own, the grid
projection in a cell window (`tk_desktop_*_settings`) or a native one; in the
terminal it's a dialog with a live code preview. Full details in
[docs/themes.md](docs/themes.md).

## Syntax highlighting

Two tiers, picked by file extension in `highlight_for_extension`:

1. **TextMate grammars** for languages with a JSON file under `src/turbokod/grammars/<lang>.tmLanguage.json` and an entry in `_grammar_path_for_ext` (in `highlight.mojo`). The grammars are parsed by `tm_grammar.mojo` and tokenized by `tm_tokenizer.mojo` against `libonig` via the FFI in `onig.mojo`.
2. **Generic per-language config** (`LangSpec` registry in `highlight.mojo`) is the fallback for languages without a grammar — keyword set + comment markers + string quotes drives a small hand-rolled tokenizer.

Mojo and Python used to have a third "bespoke tokenizer" path (`_highlight_mojo_python`) for docstring-aware triple-quote handling. That's gone — both languages now go through TextMate grammars (`grammars/{python,mojo}.tmLanguage.json`). The Python grammar is hand-rolled rather than vendored MagicPython because MagicPython relies on `\1`-style end-regex backreferences that our runtime doesn't fully resolve, which made the triple-quoted string scope leak across lines.

Adding a new TextMate grammar: drop the `.tmLanguage.json` under `src/turbokod/grammars/`, add the extension → path mapping in `_grammar_path_for_ext`, and tokens with scopes the runtime recognizes (`keyword.*`, `string.*`, `comment.*`, `constant.numeric.*`, etc. — see `_scope_attr` in `tm_tokenizer.mojo`) get colored automatically. Grammars are loaded relative to cwd; `run.sh` cd's to project root before exec, so the relative paths Just Work for the bundled toolchain. The currently-shipped vendored grammars (sourced from `microsoft/vscode/extensions/<lang>/syntaxes/`, all MIT) cover Rust, Go, TypeScript/JavaScript, JSON, C/C++, Shell, SQL, HTML, CSS. Ruby, YAML, and Markdown are *bundled but unmapped* — their vscode grammars rely heavily on `while`-rules and external-grammar includes that the runtime doesn't implement yet, so they fall through to the generic per-language config tokenizer (which has Ruby + YAML specs).

Capture-group → scope mapping is implemented: a pattern with `captures: { "1": { "name": "..." } }` emits an additional Highlight per group (overlaid on the outer match's color, so the more specific scope wins). `beginCaptures` / `endCaptures` on `begin`/`end` patterns are also honored; bare `captures` on a begin/end means "applies to both sides."

Cache layering splits process-wide and per-Editor state:

* **`GrammarRegistry`** lives on `Desktop` as `grammar_registry`. Multi-grammar (parallel `keys`/`grammars` arrays). Loading a grammar happens *once per language per process*: closing one buffer and opening another in the same language reuses the already-compiled grammar instead of re-parsing the JSON and re-allocating ~125 KB-12 MB of libonig handles. The grammars themselves sit in a `GrammarStore`; in the native app every window's registry shares one (`tk_grammar_store_new` / `GrammarRegistry.share`, like the spelling base), so only `overrides` is per window and `release()` on a sharing registry is a no-op.
* **`HighlightCache`** still lives on `Editor` as `_highlight_cache`, now stripped down to per-buffer incremental state — last `highlights` and `post_stack_ids` for the splice-and-early-exit logic. No grammar field. The dirty-row marker (`_highlight_dirty_row`) sits next to it.

Highlights that live as long as a buffer are a `HighlightList` (12 bytes each, against a 40-byte `Highlight`): it's what the tokenizers write, the cache keeps and `Editor.highlights` is. `Highlight` stays the value type — `hls[i]` gives one, `to_list()` is for rendering a short text once. A grammar's regexes compile on first use (`Grammar.regex(index)`, never `grammar.regexes[index]`), a `begin` with its `end`. Sizes, the measuring method and why footprint lies about single structures are in [docs/memory.md](docs/memory.md).

Edit handlers don't tokenize inline anymore — they only update `_highlights_dirty` / `_highlight_dirty_row` via `_mark_highlight_dirty`. The actual tokenization happens in `Editor.flush_highlights(mut registry)`, which `Desktop.paint` calls on every editor before drawing. Tests that need synchronous highlights call `flush_highlights(local_registry)` directly. This keeps the registry parameter from invading every public Editor method (handle_key, paste_text, replace_all, …).

The incremental path:

1. The cache stores the tokenizer's post-stack at the end of each row (`post_stack_ids: List[Int32]`, ids into `HighlightCache.stacks`) plus the previous pass's `highlights`.
2. `_mark_highlight_dirty(row)` (called from edit handlers — `handle_key`, `cut_to_clipboard`, `cut_selection`, `toggle_comment`, `toggle_case`) lowers the dirty-row marker. The marker only ever moves up toward 0 between refreshes; full retokenize is signaled by passing 0.
3. The tokenizer (`tokenize_lines_from`) starts at `dirty_row` using the cached post-stack at row `dirty_row - 1`. After each row, it compares the new post-stack against the cached one — when they match, the rest of the buffer is unchanged and we stop.
4. `highlight_incremental` splices new highlights for `[dirty_row, stable_row)` onto cached highlights for `< dirty_row` and `>= stable_row`.

Edit handlers track pre-edit row state at the top of the function (`pre_dirty_row = min(cursor_row, anchor_row)`) so the dirty marker is correct even after edits move the cursor (e.g. Enter splits a row and lands cursor on the new line below). When the lowest changed row isn't trackable (`replace_all`), we set dirty_row=0 (full retokenize) — correct but not faster than the non-incremental path.

5. **An edit that changes the line count is incremental too.** `TextBuffer`'s structural operations (`replace_range`, `insert_rows`, `delete_rows`, `replace_lines`) record how many rows at the top and at the bottom they left alone (`take_edit_span`); `flush_highlights` hands that to the tokenizer, and `_move_cached_tail` moves the cached rows below the edit to where they are now. So Enter, a joined line, a multi-line paste and undo / redo re-tokenize the edited rows, not the file (Enter in a 19k-line file: 37 ms to 2 ms). An in-place write (`buffer.lines[r] = …`) is invisible to the buffer, so its handler must still pass its last row to `_buffer_edited(row, max_row)`. `tests/test_tokenize_incremental.mojo` checks random edit sequences against a full pass.

Measured perf on a 1380-line Rust file with the vscode rust grammar: cold full tokenize ~180 ms; subsequent token-level edits ~180 μs (1000× faster). Scope-changing edits (e.g. opening a block comment) re-tokenize until state stabilizes; in the worst case (edit at row 0, scope never matches cached) the cost reverts to a full retokenize.

6. **A big buffer is tokenized a screen at a time.** `Desktop.paint` passes `flush_highlights` a `need_row` (the bottom of the window, twice over, plus a margin) for a buffer of 1000 lines or more: the pass stops there once `_TOKENIZE_SLICE_MS` (10 ms) is spent, and the next paint resumes at `HighlightCache.pending_row`. So opening a 13k-line C file colors its first screen in the first frame (15–80 ms, against 1.5 s for the whole file) and the rest fills in behind; so does an edit that changes the scope of everything below it. While rows are waiting, `Editor.highlights_pending()` makes `Desktop.has_background_work()` true, which is what keeps the hosts' frames coming (`tk_desktop_busy`: `busyWake` in the Swift host, a 1 ms poll in the terminal ones). A cached row that can't be trusted — edited, or below where a pass stopped — has `post_stack_ids[row] == -1`, which no real stack id equals, so a pass can neither rejoin on it nor skip it. A call without `need_row` (every caller but paint) always finishes the buffer. Rows past the frontier show their old colors, or none, until their turn — nothing may assume `Editor.highlights` covers rows the window hasn't reached. A window far below the frontier is colored on a guess rather than waited for (next point).

7. **What's on screen comes first.** In the tabbed layouts only the top window is `WindowManager.shown`, and paint tokenizes only shown editors: a tab behind it keeps its dirty flag and is tokenized when it is brought forward (a restored session of twenty tabs otherwise tokenized all twenty before the first colored frame). The same goes for each editor's git baseline — a `git show` each — which `_apply_view_config` fetches for shown windows at once and for the rest one a paint, once nothing on screen is waiting (`_git_heads_pending` keeps the frames coming). And a window far below `pending_row` (a file reopened where it was left, a jump to a definition) gets *speculative* colors in the same frame: `highlight._speculate` tokenizes from the nearest unindented line above it as if that were top-level code, and the real pass replaces those rows when it arrives. Speculative rows keep void post-stacks, so nothing is ever built on them; inside a long string or comment they are briefly wrong.

`test_textmate_incremental_matches_full_retokenize` in `tests/test_highlight.mojo` is the regression test: after a token-level and a scope-changing edit, the incremental output must equal a fresh full pass.

`_try_textmate` falls back to the generic tokenizer in three cases: no grammar bundled for the extension, the loader/runtime raised, or the grammar produced zero highlights for non-empty input. The last is the tripwire for grammars that "load fine" but rely on unimplemented features — better degrade to colored-but-cruder than a blank screen.

The runtime supports: `match`, `begin`/`end`, `begin`/`while` (per-line scope continuation), `include` (repo `#name`, `$self`, and external scope names like `source.css`), repository-group containers, `captures`/`beginCaptures`/`endCaptures`/`whileCaptures` (with optional nested `patterns` for mini-tokenize inside a capture). Defensive regex compile: patterns whose regex libonig rejects degrade to no-ops rather than crashing the load. External grammar references trigger recursive load of the embedded grammar via `_path_for_scope` (mapping scope names like `source.css` to bundled JSON paths); the embedded grammar's patterns merge into the host's flat tables and its roots register in `external_scopes` for the tokenizer to route through.

`\G` anchor handling is wired so `(?!\G)`-gated embeds (HTML's `<style>` / `<script>` blocks) actually fire. The tokenizer tracks `g_pos` per line — initialized to `-1` (sentinel: no match has fired on this line yet) and updated to each successful match's `onig_search`-reported end position. When the next search's `pos != g_pos` we pass `ONIG_OPTION_NOT_BEGIN_POSITION` so libonig's `\G` anchor refuses to match; when `pos == g_pos` we pass no flag and `\G` matches at that position. Pair that with the empty-match guard skipping the byte-bump for begin pushes (so a zero-width `(?!\G)` begin pushes its frame and body-tokenization starts *at* the matched position rather than one byte past), and HTML+CSS embedding produces real CSS highlights inside `<style>`. Embedded grammar repo entries register under `"<scope>#<name>"` with refs rewritten at compile time, so embedded `#name` references resolve to the embedded's own repo entries instead of colliding with the host's.

### Compiled regexes are not garbage — read this before compiling one

`OnigRegex` has no destructor, and it can't have one: copies are bitwise-aliasing (they share the `regex_t*`), so a per-instance free double-frees. Two attempts are on record — plain destructor, then refcounting via `ArcPointer`, retested under Mojo 1.0 with a manual heap refcount — and all of them broke, the later ones as heap corruption in the *next* `onig_new`. Don't re-litigate without a new experiment.

Instead, a handle registry in the Rust shim (`app/turbokod-shim/src/lib.rs`, not the long-gone `onig_shim.c`) owns every `(regex_t*, OnigRegion*)` pair: `OnigRegex.__init__` registers via `tk_onig_track`, and a `__mod_term_func` destructor frees the lot at process exit. So `leaks(1)` stays quiet — but **inside** a session, a compiled regex is retained until you explicitly release it. That makes every compile site a potential leak, and these were:

- `GrammarRegistry.set_overrides` used to drop the grammar cache, so every project open/close reloaded and stranded each language's pattern set (~8 MB with a TypeScript buffer open, per switch). It no longer evicts: cache entries are keyed by `(cache_key, path)`, which already encodes the override resolution, so a changed mapping resolves to a *different* key and misses.
- A `GitOutputMatcher` per git operation stranded ~25 KB per commit / push / pull / checkout / merge / rebase. `GitOutputMatchers` now compiles each kind once per session, and `LocalChanges.release` hands the set back at window teardown.
- `LineSearcher` per Find / F3 / Replace stranded ~1 KB a keystroke (the default search options are case-*insensitive*, so the regex path is the common one). `Editor._search_cache` (a `SearcherCache`) reuses it for a repeated needle **and releases the one it evicts**, so a *changing* needle costs one live regex rather than one per needle ever typed. Caching alone only ever fixed the repeat half.
- `highlight_for_extension` — the uncached convenience entry point — used to load a grammar, tokenize, and drop it, plus build a second throwaway registry for the injection pass: ~500 handles per call on a TypeScript buffer, ~900 with a `# language=html` marker. It's now a thin wrapper over `highlight_incremental` with a private registry it releases. **Anything that highlights the same buffer twice still wants `highlight_incremental` with a registry it keeps** — that's what makes a grammar load once per language per process.
- `find_in_project` / `replace_in_project` build a `LineSearcher` per call and release it at the end.

To hand memory back, call `release()` — explicit, never a destructor, and available on `OnigRegex` / `Grammar` / `GrammarRegistry` / `LineSearcher` / `SearcherCache` / `GitOutputMatcher(s)` / `LocalChanges`. It's safe against the aliasing problem because `tk_onig_free_one` frees only if the pair is still registered, so a second release through a copy is a no-op rather than a double free. The precondition it *can't* check is that nothing tokenizes through the released grammar afterwards, so releases belong at teardown points: `Desktop.shutdown` (see below) releases the closing window's registry, its git matchers and every editor's search cache, and `_tokenize_line` releases the back-reference end regexes it compiled for that line. `onig_tracked_count()` reports how many handles are live — that, not RSS, is what a leak regression should assert on (`test_grammar_registry_release_frees_and_leaves_the_engine_usable`, `test_desktop_shutdown_releases_its_libonig_handles`).

### Closing a window must release what it owns

`Desktop.shutdown()` is the teardown path. `tk_desktop_free` is its only caller — but a native window close reaches the same work through `tk_desktop_begin_close` + `tk_desktop_close_poll` instead, so the window can close before the language servers have finished saying goodbye (see the LSP section above). Both routes end at the same releases; only the waiting differs. It terminates the window's child processes (LSP managers, DAP, pty terminal/test panes, run + install children, the `rg` behind Find in Project / Find Symbol, and any in-flight on-save formatter) and then releases the libonig handles. Both halves are load-bearing: **no type in `src/turbokod/` carries a destructor that does this** — `LspProcess` / `PtyProcess` copies are inert (`__copyinit__` makes a fresh, dead instance, so only the original owns the fds and pid), but ending a language server politely is the poll-driven handshake above, which a destructor can't wait out — and the macOS app deliberately outlives its windows (`applicationShouldTerminateAfterLastWindowClosed` is False). Before it existed, closing a project window left its language servers *running* with their pipes held until the user quit the app.

If you add anything to `Desktop` that owns a child process, an fd, or a compiled regex, give it a `terminate`/`close`/`release` and call it from `shutdown`. The terminal frontend gets this for free at process exit; the native one does not. Watch for the two shapes that hide from a `shutdown` audit: a resource reclaimed *only* by a per-frame tick (a closed window gets no more frames — that's how the on-save formatters leaked), and a second instance of a type `shutdown` already handles (`LocalChanges.git_runner` is an `InstallRunner` too, and terminating `Desktop.install_runner` never touched it).

Window removal is the same story one level down. `WindowManager.close_by_index` / `close_focused` call `Window.release`; `Desktop._close_all_editor_windows` is a *third* removal path (Window ▸ Close All, and `close_project`, so every project switch) that rebuilds the list by assignment, and it has to release each dropped editor itself. `shutdown` can only reach windows that are still open, so anything a close path forgets is stranded for the life of the process.

### Reaping: `waitpid_nohang` right after `kill` never works

A `waitpid_nohang` issued immediately after a `kill` essentially always reports nothing — the signal is *delivered*, but the child hasn't been scheduled to die yet — and a tight retry loop burns its attempts in nanoseconds without giving it that chance. Every site that did this left one zombie per terminated child for the life of the process (`PtyProcess.terminate` was one per terminal-pane close and per test run). Use **`reap_child(pid)`** from `posix.mojo`: it polls with a 1 ms sleep up to a bounded budget and returns `(reaped, status)` — the status is returned because the reap *consumes* it, so a caller wanting the exit code can't go back and ask again. Don't use `waitpid_blocking` on the UI thread; a wedged child would hang the editor.

The libonig dep ships through pixi (`pixi.toml` deps), and `run.sh` plumbs `-Xlinker -lonig` and `DYLD/LD_LIBRARY_PATH` so build + exec resolve it. We use `mojo build` (not `mojo run`) specifically so `-Xlinker` actually fires — `mojo run` is JIT and silently ignores it.

## Key design decisions to preserve

These are deliberate departures from C++ Turbo Vision. Don't "fix" them by reverting:

1. **Composition, not inheritance.** Mojo structs can't inherit. Widgets are concrete structs implementing the `Drawable` trait. The deep `TView → TGroup → TWindow` chain is replaced by trait conformance and ownership.
2. **Tagged-union `Event`** with one `kind: UInt8` discriminant. Don't introduce an `evXxx` bitfield per the C++ original.
3. **`Cell.glyph` is `String`**, not a packed int. This is what makes Unicode/grapheme handling possible later. Don't compress to UInt32 to save memory unless you have a measured need.
4. **256-color `Attr`** by default, with style bits in a separate field. Truecolor goes in by adding an enum tag to `Attr` — don't pack everything into a single int.
5. **Python interop is allowed in `terminal.mojo`** (and only there). `termios`, `select`, `tty`, `os.read`, `os.get_terminal_size` — all via the Python stdlib. Pure-Mojo FFI replacement is a future optimization, not a requirement.
6. **No `Uses_XXXX` macro mechanism.** Each `.mojo` file does normal `from .module import Name` imports.
7. **Snake_case methods, no T-prefix on types.** `put_text`, `next_event`, `Point`, `Frame` — not `putText`, `getEvent`, `TPoint`, `TFrame`.

## Scrolling areas get a scroll bar from the framework

A view that scrolls rows owns a `ScrollBarArea` (`scrollbar.mojo`) per
scrolling area: `paint(canvas, area, total, scroll, attr)` after the
content draws the bar down the area's right edge when the rows overflow —
`canvas.scroll_bar_cells` columns of it (2 in the Mac OS 9 look, where a
Platinum bar is 16 points; reserve that many, never a literal 1) —
and `handle_mouse(event)` before the view's own mouse code returns the new
scroll offset (arrows, track paging, thumb drag) or -1. `ListBox` has one
built in, so a list built on it needs nothing. Don't hand-roll a bar with
`VScrollbar` and drag bookkeeping again.

## Resizable splits come from the framework

A view showing two areas side by side or stacked owns a `SplitArea`
(`split_area.mojo`): `layout(area, side_by_side)` returns the two halves
around a one-cell divider at `fraction`, `paint` draws the divider (palette
slots, so themes retint it), `handle_mouse` before the view's own mouse code
drags it (double click resets), `pointer_shape(pos)` answers
`Desktop.pointer_shape_at` with `ew-resize` / `ns-resize` — which every
frontend already turns into its cursor — and `take_changed()` tells the owner
to remember the new `fraction`. In the macOS-style and Mac OS 9 looks the
divider — like every `VScrollbar` / `HScrollbar`, so every scroll bar —
isn't cells (`Desktop.host_draws_chrome`, set on each host surface's canvas
in `frame_canvas` / `_unscaled_frame_canvas`): `Canvas.host_draws_chrome` is on for the docked panes /
panel window, so `paint` adds a `HostItem` (blank cells under it, which keep
the mouse) that `place_sub_grid` carries out of a sub-grid into screen
cells, and the host draws it in its look from `tk_desktop_host_items`
(`SplitDivider` hairline / `PlatinumSplitDivider` bevel + grip;
`HostScrollBar` overlay knob / `PlatinumHostScrollBar`, the editor's own
Platinum bar, thumb exactly where the core hit-tests it). A bar a clip cuts
into stays cells. Framework
chrome that should look native goes through that path, not a bespoke C ABI
call per widget. The test results view and the git view use it;
the debug pane's older hand-rolled splitter predates it. Don't
hand-roll another.

## Text width is codepoints, not bytes

`Canvas.put_text` paints one cell per UTF-8 codepoint. Layout code that asks "how many cells does this label take?" must do the same. Use `display_columns(s)` from `string_utils.mojo` — never `len(s.as_bytes())` — for any of:

- Dropdown / popup / dialog width that has to fit a label.
- `put_text` start positions computed by subtracting label width from a right edge (status bar right-alignment, shortcut alignment in menus).
- Title-bar offsets, tab widths, anywhere a label is centered or right-aligned.
- Loops that paint a string cell-by-cell to apply per-character styling (hotkey-first coloring, etc.) — walk codepoints, not bytes, advancing by `char_width(cp)` per glyph (see the wide-glyph section below). See `MenuBar._paint_label_hotkey` for the canonical pattern.

`len(s.as_bytes())` is still correct for byte-level work: parsing, slicing into byte buffers, hashing, JSON encoding, `as_bytes()`-keyed comparisons. The distinction is *display column count vs. byte count*. If your `len(...as_bytes())` result is fed into a column index or a width reservation, it's wrong for any multi-byte glyph (an em dash counts as 3, ``ä`` as 2). The bug usually hides on ASCII-only test inputs and only shows up when a non-ASCII label slides in.

### Wide glyphs (emoji, CJK) are two cells

`char_width(cp)` in `string_utils.mojo` is the **single source of truth** for how many cells a codepoint occupies: `2` for wide codepoints — emoji and East-Asian wide / fullwidth text — `1` for everything else. The table is Ghostty's (`ghostty_unicode_codepoint_width`), the one the terminal panes lay out with, so an editor and a terminal agree. Every loop that converts between a byte/codepoint position and a screen column funnels through it — `Canvas.put_text`, `display_columns`, `utf8_byte_cell_map`/`text_cells`, the soft-wrap segmenter and `_row_cell_offset` (`text_view.mojo`), the editor's `_utf8_cell_of_byte`/`_utf8_byte_of_cell`, the `text_field` single-line equivalents, `kwarg_conceal`'s display map, and the debug-pane link offsets. The hosts don't recompute it: `pack_canvas` sends each cell's width in the top byte of word 0, and the Swift renderer and `tk-tui` use that. Because the editor already reasons in cells via those converters, making them width-aware keeps cursor movement, selection, soft-wrap, click hit-testing, and horizontal scroll aligned for free.

A wide glyph occupies two cells: `put_text` writes the glyph cell with `width=2` followed by an **empty `width=0` continuation cell**. The terminal `present` skips continuation cells (the terminal advanced its own cursor across the glyph) and advances by `cell.width`; the Swift host packs the continuation as a space and draws the wide glyph across `2·CELL_W` (two-pass render: all backgrounds, then glyphs, so the next cell's bg fill can't erase the wide glyph's right half). A wide glyph that won't fit before the right edge isn't painted.

When a cell column lands on the **right half** of a wide glyph, the cell→byte converters snap to the glyph's start — you can't park a cursor inside an emoji.

Zero-width combining marks are **still not modeled**: Ghostty calls them width 0, but `char_width` counts them as 1 because the editor gives every codepoint its own cell. Regional-indicator letters (flags) deliberately stay width 1 so a two-codepoint flag reserves two cells total, matching most terminals. The regression test is `test_emoji_double_width` in `tests/test_misc.mojo`.

## Bookmarks ride on `TextBuffer`'s structural edits

Line bookmarks (Edit ▸ Bookmarks, the Find dialog's Mark all / Unmark all)
are a `List[Bool]` on `TextBuffer` (`marks`, empty while nothing is marked),
parallel to `lines`. They follow their line's text because the buffer's own
structural operations — `replace_range` (every insert / delete / replace,
`split` and the joins in `delete_at` / `delete_before` included),
`insert_rows`, `delete_rows`, `replace_lines` — keep them in step.
So **never reshape `buffer.lines` directly** (`lines.pop`, `lines.insert`,
`buffer.lines = …`, `self.buffer = TextBuffer(…)` on a live editor): go through
those methods, or the bookmarks land on the wrong rows. Writing a row's
*content* (`buffer.lines[r] = …`) is fine. Whole-buffer swaps (undo, reload,
merge, revert) use `replace_lines`, which keeps the marks of the unchanged
prefix/suffix and takes the rest from the undo snapshot. Tests:
`tests/test_bookmarks.mojo`.

## Confirmations name their actions — never Yes / No

A confirm button says what it does: `Cancel` / `Install`, `Cancel` /
`Replace`, `Cancel` / `Delete` / `Save`. Never `Yes` / `No`, never a bare
"confirm" — the user should be able to answer without re-reading the
question. `ConfirmDialog.open(message, action, destructive=…)` covers the
two-button case and `open_choices` the rest; each button answers to its
label's first letter (underlined via `ShadowButton.hotkey_col`), and a
destructive one is painted red. Keyboard-only overlays (the git view's)
name the action on the hint row (`Enter: discard   ESC: cancel`) — and
don't make the confirm key the same letter that opened the prompt, or a
double tap destroys work.

## Jump-to commands center at the golden ratio

**Every deliberate "jump to a location" parks the target at the golden-ratio line (~38% down the viewport), not at the top or a screen edge.** Use `Editor.reveal_cursor(view, golden=True)` after a `move_to`. This applies to *all* of them — go-to-definition / references / type-def / implementation / declaration, go-to-line, go-to-symbol, find-symbol, nav-history back/forward, output-pane / `turbokod://` link opens, next/previous git-change (`goto_change_chunk`) including the review-mode changeset reviewer, and clicking a stack frame in the debug pane (`consume_frame_click`). When you add a new navigation command, golden-reveal it too. (Debugger *single-stepping* is the one navigation that deliberately stays edge-scroll — the stop-event jump in `dap_tick` uses `golden=False` so stepping line-by-line doesn't yank the view.)

The deliberate exceptions: **iterative search** (Find Next/Prev, Replace's step-to-next) uses a large symmetric margin (`margin_below=10, margin_above=10`) so stepping through matches doesn't yank the view on every hit; and **non-jumps** (typing, paste, fold toggle — anything that just keeps the existing caret visible) use the plain edge-scroll `_scroll_to_cursor`. The single source of truth for the golden line is the `golden` path in `reveal_cursor` (`editor.mojo`).

## Mojo-version sensitivity

**The code targets nightly Mojo**, pinned exactly (`mojo = "==1.4.0.dev…"`) in
`pixi.toml` from the `max-nightly` channel — check with `pixi run mojo --version`.
It's a nightly because it builds ~37% faster than 1.2.0 (a `test_desktop` edit:
~190 s against ~303 s; the 1.3.0 release, when it came, built exactly as fast
as the nightly before it), and compile time is what this repo spends most on: the
compile cache holds **whole programs**, not functions, so any edit under `src/`
rebuilds every entry point that imports it from scratch, and only an unchanged
(or reverted-to-a-cached-state) program rebuilds in ~15 s.

Upgrade to the newest nightly at the start of a working session —
`scripts/mojo_nightly.py check` says whether there is one (a local SessionStart
hook runs it), and the upgrade is:

```sh
scripts/mojo_nightly.py upgrade   # pin the newest nightly, pixi install
scripts/typecheck.sh              # every entry point, no codegen: ~1 min
make check                        # the real gate
```

then one commit of `pixi.toml` + `pixi.lock` + whatever the port needed.
`scripts/typecheck.sh` runs `mojo doc` over each entry point, which checks
function bodies but stops before codegen; errors that only show when a generic
is instantiated get past it, so `make check` stays the gate. `pixi.lock` is
the toolchain stamp in every build cache (`run.sh`, `run_swift.sh`), so a bump
rebuilds everything — without that, a stale binary from the old compiler would
keep running. The idioms in use:

- `@fieldwise_init` + explicit trait conformance (`Copyable, Movable`) on value-type structs — *not* the old `@value`.
- Every function is `def`. There is no `fn` in this codebase, including `@export def` for the C ABI.
- `var` on every declaration — implicit declarations are deprecated.
- Argument conventions: `mut self` / `out self` / `var` (owned) / `imm` (the old `read`). No `inout`.
- `__deinit__(deinit self)` — *not* `__del__`.
- Optional via `from std.collections.optional import Optional`; truthiness `if maybe_x:`, value `.value()`, move-construct `Optional[T](x^)`.
- `from python import Python, PythonObject` for interop (only in `terminal.mojo`).

Pointers and unsafe operations carry an explicit `unsafe_` marker in 1.0:

| use | spelling |
| --- | --- |
| pointer type | `Pointer` / `MutPointer` (not `UnsafePointer`) |
| untracked origin | `MutUnsafeUntrackedOrigin` (not `MutUntrackedOrigin` / `MutExternalOrigin`) |
| subscript | `p[unsafe_offset=i]` (not `p[i]`) |
| offset | `p.unsafe_offset(i)` (not `p + i`) |
| load / store | `unsafe_load` / `unsafe_store` / `unsafe_bitcast` |
| init / destroy | `p.unsafe_write(v)` / `p.unsafe_deinit_pointee()` |

Strings and spans:

- `StringSpan`, not `StringSlice` (the old name is a deprecated alias).
- `Span` is in the prelude — don't import it (`from std.memory.span import Span` no longer resolves).
- Building a `String` from a raw byte pointer is
  `String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=p, length=n)))`. This
  incantation appears ~100 times; it replaced `StringSlice(ptr=…, length=…)`.
- `len()` on a `String`/`StringSpan` is a hard error (byte/codepoint/grapheme is
  ambiguous). This codebase says `len(s.as_bytes())` for bytes — see
  "Text width is codepoints, not bytes" above for when that's the wrong question.

Three things bite when porting older code, all of which the 1.0 compiler catches:

1. **`@export` needs an explicit `abi("C")` effect**, in the same slot as `raises`:
   `def tk_desktop_new() abi("C") -> Int:`. Without it you get a warning, not an
   error — but every C-ABI entry point in `native_api.mojo` has it.
2. **The borrow checker is stricter about self-assignment through a span.**
   `s = String(StringSpan(unsafe_from_utf8=s.as_bytes()[…]))` is rejected —
   the `as_bytes()` span borrows `s` while the assignment overwrites it. Build
   into a temporary and move: `var t = …; s = t^`. Same for calling
   `Optional.value()` twice when the first result's interior reference is still
   live (see `lsp.mojo`'s trace paths).
3. **Recursive types need an explicit `__deinit__`.** `List[T]`'s conditional
   `Deinitable` conformance can't be proven for `T` while `T`'s own conformance
   is still being computed, so a struct holding a `List[Self]` reports
   `field has non-'Deinitable' type`. Declaring `__deinit__` breaks the cycle;
   fields are still destroyed automatically. `JsonValue` in `json.mojo` is the
   worked example, with the reasoning in a comment.

What the 1.4 nightlies changed:

- `String.split` returns a lazy `SplitIter`: iterating is unchanged, but
  `len()` and indexing need a list — `List(text.split(" "))`.

What 1.3 changed (the nightlies, then the 1.3.0 release):

- **`s = prefix + s` is an aliasing error**: the result is built while `s`
  is borrowed as the right operand. `s = s + suffix` is fine. Build into a
  temporary and move: `var joined = prefix + s` then `s = joined^`.
- `enum` and `union` are keywords: a variable, field or parameter by that
  name has to be renamed.

- `String.find` / `rfind` return `Optional[Int]`. The port appended
  `.or_else(-1)` to keep the `< 0` checks; new code can test the Optional.
  Mind `Dict.find`, which already returned an Optional: an `.or_else(-1)` on
  it still compiles (`if found:` and `.value()` work on an `Int` too) and
  indexes `-1` on a miss.
- `ord()` raises (on a string that isn't one character).
- **Aliasing is checked across a call's result.** `self.x = self.f()` where
  `f` borrows `self` is rejected; take the result into a temporary first
  (`var r = self.f()` then `self.x = r^`).
- **Mutating `self` invalidates interior references.** A `ref x =
  self.field.value()` held across a call that takes `mut self` is an error;
  copy it (`var x = self.field.value().copy()`).
- Origins are per element: `buf.unsafe_ptr()` on a `List` has origin
  `origin_of(buf["element"])`, so `Span[UInt8, origin_of(buf)](unsafe_ptr=…)`
  no longer matches — write `Span(unsafe_ptr=…, length=…)` and let it infer.

The 1.3 language features, as this codebase uses them:

- **A closed set of states is an `enum`**, not `comptime X = 3` integers
  (`LspState`, `DapState`, `GitOp`, `HostKind`, `UIKind`, …). The old
  `X_*` names stay as `comptime` aliases of the cases, so call sites read
  the same. An enum has no integer value and no conversion to one: where
  a host needs a name, give the enum a `name()` that `match`es every case.
  Prefer a `match` with no `case _:` over an `if` chain with a fallback —
  a missing case is then a compiler warning, and so a build failure here.
- **`case X:` with a constant binds a new name `X`; it doesn't compare.**
  Write `case == X:` (or `case _ if k == X:`). Matching enum cases
  (`case .ready:`) is the safe form.
- **The stdlib `sort` is not stable.** Anything whose order users see goes
  through `stable_sort.mojo` (`stable_sort` / `stable_order` /
  `sorted_indices` + `permute`), which takes capturing closures
  (`lambda (a, b) {scores}: …`).
- A closure can't be a struct field; a `def(...) thin -> T` can.
- `s[byte=a:b]` aborts the process on an inverted range or a cut inside a
  codepoint — it is not a drop-in for the clamping byte-slice helpers.

What the 1.2 bump changed:

- `FileDescriptor` is now `RawFileDescriptor` and holds a `c_int`:
  `RawFileDescriptor(c_int(fd))`.
- **A raw `external_call["write", …]` must match the stdlib's signature** —
  `(Int32 fd, ptr, Int len) -> Int`. `RawFileDescriptor.write_bytes` declares
  `write` that way, and a second declaration with other types (we used to pass
  `Int(fd)` / `UInt(len)`) fails at LLVM lowering with "existing function with
  conflicting signature". Same rule for `read`.
- `x^` on an argument the callee only borrows is now a warning ("the transfer
  has no effect"); just drop the `^`.
- **Compiler bug: an all-`pass` `if`/`elif` chain skips its `elif`
  conditions.** `if a(): pass` / `elif b(): pass` (no `else`) never calls
  `b()`, side effects included. A real body in any branch, or an `else`, makes
  it compile correctly. Write `if not a(): _ = b()` instead. This is what
  silently stopped the Find Symbol index from ever becoming ready.
- **Stdlib bug: `+=` on a `String` a copy shares doubles its capacity.**
  A `String` copy shares its bytes; appending to one that does reallocates
  to *twice the capacity* every time, needed or not. Append, copy, append,
  copy grows the buffer exponentially: a window mirroring a shared language
  server's stderr took a 5 KB log to tens of GB in thirty lines and aborted
  the app (`alloc failed`). A string that lives on, is appended to, and may
  have a copy taken in between — a log, a streamed line — goes through
  `append_in_place` (`string_utils.mojo`), never a bare `+=`. Local
  accumulators nobody copies mid-loop are fine.

The context-manager protocol is still deliberately avoided — use explicit
`start()`/`stop()` instead.

**No `std.runtime.asyncrt` (`TaskGroup`, async tasks) in `src/turbokod/`.**
Mojo's async runtime is initialized by a Mojo `main`. The native app and
`tk-tui` load the core as `libturbokod.dylib` from a non-Mojo host, so the
first task segfaults (null deref in `libKGENCompilerRTShared`) — while every
test suite and bench, being a standalone Mojo binary, passes. Project ▸
Spelling shipped a `TaskGroup` scan and crashed the app this way; see
[docs/project-spelling.md](docs/project-spelling.md). Slice work across frames
instead, and verify anything runtime-related by driving the dylib from a
non-Mojo host (Python `ctypes` works).

## C++ reference build (only when comparing to the original)

```sh
cd tvision
cmake . -B ./build -DCMAKE_BUILD_TYPE=Release
cmake --build ./build
# tests are off by default; opt in with -DTV_BUILD_TESTS=ON
./build/tvision-test --gtest_filter=Suite.Case   # single test
```

See `tvision/README.md` for the full set of CMake options. The C++ build has no role in CI for the Mojo port — its only purpose is as a behavioral reference.
