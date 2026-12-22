# Terminal emulation (libghostty-vt)

The shell terminal and the test runner run their child on a real pty and
render it through a terminal emulator. That emulator is
[libghostty-vt](https://github.com/ghostty-org/ghostty), the VT core of the
Ghostty terminal, built as a C library. It replaced a ~1,700-line hand-rolled
`Vt` that implemented the subset of xterm that `claude`, `vim` and `less`
happened to need.

What it gets us over the old emulator: complete xterm parsing (tab stops,
character sets, origin mode, DCS, every SGR form), reflow of soft-wrapped
lines on resize, grapheme clustering, East-Asian wide characters, the kitty
keyboard protocol, focus / bracketed-paste / mouse modes as Ghostty's own
renderer implements them, and replies to every query it understands
(DA1/2/3, DSR, DECRQM, XTVERSION, XTWINOPS size, OSC color queries).

## Selecting more than the view

A selection's rows are absolute (counted from the top of the scrollback),
so it can be longer than the pane. Three ways to make one, the same as in
the editor, all in `GridSelection` and so in every pty pane:

- **Wheel mid-drag.** With the button held the wheel scrolls the view and
  `redrag` moves the selection's end to what is under the still pointer.
  A drag in flight takes the wheel even in a program that tracks the mouse.
- **Drag past the top or bottom edge.** `edge_scroll` returns the rows to
  scroll — one per row the pointer is past the edge, at most 6, a step every
  50 ms whatever the frame rate — and the pane's tick scrolls and re-drags.
  It is tick-driven because a pointer held still sends no events. The drag
  has to keep reaching its pane for that, so `Desktop.handle_event` and
  `handle_panels_event` give a pane with `selection_dragging` first dibs on motion
  and release, like a resize in flight.
- **Click, scroll, Shift+click.** A press leaves an anchor (`_anchored`);
  `click(extend=True)` runs the selection from it to the Shift+click. In a
  program that tracks the mouse Shift is what makes a click the pane's at
  all, so there it stays a plain click. Typing drops the anchor.

## Layers

```
terminal_pane.mojo / test_pane.mojo     pane chrome, pty pumping
        │
terminal_view.mojo                       paint_grid, selection, key/mouse forward
        │
vt.mojo  (Vt, VtGrid)                    Mojo handle; colors → Attr, cells → Cell
        │  external_call, integers + pointers only
app/turbokod-shim/src/tk_vt.c            flat C ABI; the ONLY code that sees Ghostty
        │
libghostty-vt.a                          pinned Ghostty commit
```

`tk_vt.c` exists because Ghostty's API is sized structs, tagged unions,
callbacks and enums — and is explicitly unstable ("definitely going to
change", per its header). Mirroring that in Mojo would turn a Ghostty bump
into silent memory corruption; behind a C file it is a compile error. The
glue also translates *our* input vocabulary (`KEY_*`, `MOD_*`,
`MOUSE_BUTTON_*` from `events.mojo`, mirrored at the top of the encoder
section) into Ghostty's, so no Ghostty enum value appears in Mojo.
`tests/test_vt.mojo` pins the encodings, so a drift fails a test.

## Output wakes the native host

The native app polls the core on a 20 Hz timer that backs off to 4 Hz
when nothing changes, and a pty is only read inside a tick. So a child's
output used to wait for the next one: up to 50 ms at full rate, 250 ms
from idle. An echoed keystroke paid that once; a full-screen program
scrolled with the wheel (Claude Code's fullscreen mode, `less`, vim) paid
it on every step, because each wheel event is a round trip through the
child — 20 frames a second at best, each late.

Now the pty says when it has something:

- The shim keeps a `kqueue` and a thread parked in `kevent`
  (`pty_wake` in `lib.rs`). `tk_pty_spawn` adds each master,
  edge-triggered (`EV_CLEAR`), so nothing is re-armed after a read and
  closing the fd is all it takes to stop watching it. Only once a host
  has installed a callback (`tk_pty_wake_install`): the terminal
  frontends and the tests get no thread and no kqueue.
- The callback (on the shim's thread) hops to the main queue,
  `AppController.ptyWake`. That ticks + lays out the windows whose
  Desktop reports `tk_desktop_pty_pending` — a zero-timeout `poll` per
  pane (`PtyProcess.output_pending`), so one window's output doesn't
  tick the others — at most once per 1/60 s.
- One callback per `tk_pty_wake_ack`, which the host makes *before* it
  ticks: output arriving mid-tick raises the next wake, output arriving
  before the ack is read by that tick.

The timer still does everything else, and is the backstop. Two cases
stay on its cadence on purpose:

- **A buried or hidden window.** Nothing to show, and that cadence is the
  idle-CPU budget; its bare tick still drains the pty for attention
  events.
- **A flood.** A tick reads at most 64 KB, and an edge-triggered wake
  doesn't repeat for bytes left behind, so the host re-polls itself while
  `tk_desktop_pty_pending` stays set after a tick. Twelve such ticks in a
  row (`ptyFloodTicks`, ~200 ms of the child outpacing us) drop the pace
  to the timer's 50 ms until a tick comes up empty — `cat big.log` costs
  what it did, not three times as many frames. A streak, not a single
  left-behind read: a redraw that arrives in two pieces is not a flood.

`tk_desktop_pty_pending` must only be true for output a tick will
actually read. A pane that stops ticking its pty while the master stays
open (a master past EOF polls readable forever) would have the host
re-polling at the flood pace for good; `output_pending` is gated on
`PtyProcess.alive` for that reason
(`test_pty_output_pending_tracks_what_is_unread`).

The terminal frontends (`run.sh`, `tk-tui`) still wait on stdin alone
with a 50 ms timeout, so they have the old latency.

## Building

`scripts/build_ghostty.sh` clones Ghostty at `GHOSTTY_COMMIT` into
`.build/ghostty-src` and builds `.build/ghostty/lib/libghostty-vt.a` with the
pixi env's Zig (`zig` in `pixi.toml`). Its caches go under `.build/zig-cache`.
A cold build is ~1.5 minutes and runs once per pin.

The shim's `build.rs` compiles `tk_vt.c` with the `cc` crate and links
`libghostty-vt.a` as a `static=` native library. A Rust staticlib bundles
those into `libturbokod_shim.a`, so every Mojo link line that already takes
the shim — tests, `run.sh` entry points, the dylib — gets the emulator with
no change. `tk-tui` links the dylib, which exports the symbols it needs.

`ensure_shim` (`scripts/lib.sh`) runs `build_ghostty.sh` first and treats a
newer `libghostty-vt.a` as a reason to rebuild the shim. `run_tests.sh` and
`check_all.sh` call it once, serially, before their parallel builds.

**Bumping Ghostty:** change `GHOSTTY_COMMIT`, run any build, fix what
`tk_vt.c` no longer compiles against, run `scripts/run_tests.sh vt panes dap
pty`. Read the diff of `include/ghostty/vt/` between the two commits —
semantic changes (a default that flipped, a callback that now has to answer)
don't show up as compile errors. Two examples already handled:
`ghostty_key_encoder_setopt_from_terminal` resets `macos_option_as_alt`, so
the glue re-applies it after every sync; and with no `DEVICE_ATTRIBUTES`
callback Ghostty silently ignores DA queries, which stalls fish and starship.

## Ownership

`Vt` is a handle (`_h`, the `TkVt*`). Copies alias it — like `PtyProcess`
copies alias one fd — and there is no destructor, for the same reasons as
`OnigRegex` (see CLAUDE.md). The owner calls `release()`:

- `TerminalPane.release()` when its close button removes it
  (`Desktop.terminal_tick`), and from `Desktop._shutdown_non_lsp`.
- `TestPane.release()` from `Desktop._shutdown_non_lsp`.

`close()` deliberately does *not* release: a closed pane keeps its screen
so re-opening shows it. Clear / Re-run / Restart use `Vt.reset()` (RIS)
rather than building a new `Vt`, so no copy is ever left holding a replaced
handle.

`tk_vt_free` frees only a handle still in the shim's registry, so a second
release through a copy is a no-op; a released copy has `_h == 0` and every
method on it is a no-op. The real hazard is a *different* copy using the
handle after release. `vt_live_count()` is the leak gauge.

All emulator state lives on the C side. Nothing is cached in Mojo fields, so
two copies can't disagree about the cursor or the size.

## Reading cells

`Vt.grid(view=True)` returns a `VtGrid`, a view of a snapshot the glue builds
through Ghostty's render state (its fast whole-screen path) and caches until
the next `feed` / `resize` / scroll / reset. A snapshot cell is six `u32`
words — glyph offset and length into a byte arena, fg, bg, flags (style bits,
underline kind, Ghostty's wide flag) and underline color; the layout is
documented above `enc_color` in `tk_vt.c`. Paint takes one grid per frame.

`grid(view=False)` is the live screen regardless of scrolling, used by
`tail_rows` (the Claude-state detector) and `cell_at`. While the view is at
the live tail it is the same snapshot; while scrolled back the glue builds it
cell by cell through grid refs, which is slower but only happens then.

Wide characters arrive in the canvas's own shape — a `width=2` glyph cell and
an empty `width=0` continuation — so the painter needs no special case.

## Colors

Program palette colors 0..15 stay palette indices, so ANSI colors follow the
active theme like the rest of the UI. **16..255 are resolved to their xterm
RGB** (`xterm_256_rgb`) and carried as truecolor `Attr`s: our palette reserves
16..33 for editor / syntax / chrome roles (`colors.mojo`), and an index there
would paint the theme's keyword color where a program asked for the cube's
dark blue. The old emulator passed those indices through, which was a bug.
24-bit colors pass through unchanged. Default fg/bg stay `Attr()`'s.

## Character width

`char_width` (`string_utils.mojo`) uses `ghostty_unicode_codepoint_width`, the
table the terminal itself lays out with, so editors and terminal panes agree
on where a glyph lands — CJK is two cells now, not just emoji. Two departures,
both because the editor gives every codepoint a cell of its own: Ghostty's
zero-width codepoints count as 1, and regional indicators stay 1 so a flag is
two cells.

The packed layout (`host_abi.pack_canvas`) carries each cell's width in the
top byte of word 0, so the Swift renderer and `tk-tui` never recompute it.
The Swift copy of the emoji table (`charWidth`) is gone.

## Program status (OSC 7501)

A program can tell its terminal what it's doing with the Rex program
status protocol
([spec](https://www.superlogical.com/rex/docs/build/program-status)):
`ESC ] 7501 ; state=blocked:kind=permission:app=claude-code:msg=<base64> ST`,
states `idle` / `working` / `done` / `blocked` / `error` and `clear`.
Ghostty parses and validates the reports; the shim installs
`GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS` (which also makes Ghostty answer the
`OSC 7501 ; ?` probe) and keeps the **root record only** (`TkStatus` in
`tk_vt.c`) — a report with an `id` is a program's sub-task, and a pane
shows one status. A new shell prompt (OSC 133 `A`, through
`GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT`) drops a `working` / `blocked` /
`idle` record, and a full reset drops any.

`Vt.program_status()` reads it as a `ProgramStatus`
(`program_status.mojo`), `Vt.status_gen()` says whether it changed. While a
pane has a record, `TerminalPane._poll_status` makes it the authority: the
header reads `ProgramStatus.headline` (`Claude · needs permission: Bash:
rm -rf build`), a report that stops or needs the user pings at once (no
debounce — the program knows), a `done` the user has seen (the pane has
the focus) reads as waiting, and the Claude screen scrape
(`claude_detect.mojo`) stands aside; it takes over again when the record
is cleared. An `app=claude-code` record also feeds `claude_state()`, so the
Tasks panel and `send_to_claude` follow it, and `blocked` / `error` reach
the Tasks panel as `needs you` / `failed`.

Claude Code doesn't emit it on its own; a user-level hook script does
(`~/.claude/program-status.sh`, outside this repo): hooks have no
controlling terminal, so it walks up the process tree to Claude's tty and
writes there, wrapped in tmux's DCS passthrough when `$TMUX` is set — which
is why `_session_options` turns `allow-passthrough` on.

## Panes in tmux (surviving a restart)

With Settings ▸ General ▸ Terminal panes ("Keep running in tmux across
restarts", `config.terminal_tmux`, on by default) a terminal or Claude pane
opened *in a project* runs a tmux client on its pty instead of `$SHELL`
(`tmux_session.mojo`). The shell lives in the tmux server, so quitting or
rebuilding the app only detaches: `PtyProcess.terminate` SIGTERMs the client,
which tmux treats as a detach. Without tmux on `$PATH`, or without a project,
the pane is a plain shell as before.

- **The default server** — the one a bare `tmux` (or an SSH app like
  ShellFish) talks to, so `tmux attach -t turbokod-claude` works from
  anywhere. The socket is still passed with `-S`, resolved as tmux does
  (`${TMUX_TMPDIR:-/tmp}/tmux-<uid>/default`, directory made `0700`), because
  `capture_command` hands children an allowlisted environment. Sharing the
  server splits the options (`tmux_session.mojo`):
  - *per turbokod session*, re-applied on every attach: no status line, no
    prefix key, mouse on (for someone attaching from elsewhere),
    `allow-passthrough`, `window-size latest`. The user's own sessions keep theirs.
  - *server-wide*, because tmux has no other scope for them, and harmless to
    other sessions: `escape-time 0` (ESC reaches Claude at once),
    `focus-events`, `extended-keys`, `set-clipboard`, and truecolor/CSI-u in
    `terminal-features[247]` — a fixed slot, so re-applying replaces rather
    than appends.
  - nothing `-g`, no `-f`: `~/.tmux.conf` loads as usual if turbokod is what
    starts the server. `COLORTERM=truecolor` goes in the session's own
    environment (`new-session -e`).

  Every tmux command gets `-u` (UTF-8 whatever the locale): an app launched
  from the Dock has no `LANG`, and tmux then prints the tabs in
  `list-sessions -F` output as `_` (so no session was ever found to
  re-attach) and draws non-ASCII as `_` in the pane. Sessions created without
  a locale get `LANG=en_US.UTF-8` for their shells.
  The client runs under `env -u TMUX`, so `tk-tui` inside the user's tmux
  doesn't trip the nesting guard.
- **The client is in control mode** (`tmux -CC`, `tmux_control.mojo`). It
  doesn't draw: tmux sends the bytes the program writes (`%output`, octal
  escaped) and the pane's own `Vt` lays them out, exactly as for a plain
  shell. That is what makes a tmux pane resize like one: Ghostty reflows the
  primary screen in the same frame, where a drawing client showed tmux's old
  screen cut off at the new width until tmux redrew it a few frames later
  (measured with a drag-speed resize: 60 of 86 steps showed a wrong frame,
  settling after 34 ms p50; none now). It also means the `Vt` has a real
  scrollback, sees the program's mouse and keyboard modes, and scrolling,
  selection and the scroll bar work as in any pane, with tmux's copy mode
  never involved.

  `PtyProcess` carries the protocol (`PtyProcess.tmux`): `write_all`
  becomes `set-buffer` + `paste-buffer -r` on the session's own buffer
  (`tk-<session>`), which reaches the program byte for byte. `send-keys`
  would re-encode its arguments as keys for the program's keyboard mode,
  turning an arrow key's `ESC` into a key of its own under the kitty
  protocol. A paste is `paste-buffer -p`, bracketed by tmux, which saw the
  program ask even when a re-attached `Vt` didn't. `set_winsize` is
  `refresh-client -C <w>x<h>`. `drain_pty` runs the stream through
  `TmuxControl.feed`, with a bigger read budget for the escaping.

  On attach the first commands the client sends set its size, ask for the
  cursor and modes (`display-message`) and capture the screen with its
  history (`capture-pane -e -J -S -`, and `-a` for the normal screen while a
  full-screen program has the alternate one up). Replies to the client's
  own commands carry flag 1 (the command line's carry 0), so they are
  counted exactly. `%output` arriving before the captures is already in
  them and is dropped; everything after is new. tmux has no format for
  bracketed-paste or kitty keyboard mode, so a re-attached `Vt` doesn't
  know those until the program sets them again (pastes don't care: tmux
  brackets them).

  tmux answers the program's queries (DA, DSR, colors) itself, so the
  `Vt`'s replies are dropped, all but the `OSC 7501` probe tmux doesn't
  know. And a passthrough sequence (`ESC P tmux; …`, how a Claude hook
  reports its status from inside tmux) arrives as the program wrote it:
  `TmuxControl` takes the wrapper off before the `Vt` sees it.
- **tmux is the record of which pane belongs to which project.** A session is
  tagged with `@tk_project` (canonical root) and `@tk_cmd` (startup command —
  `claude` for a Claude pane, which Restart reuses). `Desktop._set_project` →
  `_attach_tmux_panes` lists the project's sessions and re-attaches a pane to
  each, unfocused, in creation order; `close_project` → `_detach_tmux_panes`
  detaches them. No file to drift: a session that died is simply not found,
  and one whose window crashed is.
- **Names are for people** (`new_tmux_session_name`): `<project dir>-<kind>`,
  numbered from `-2` on a clash — `turbokod-claude`, `turbokod-shell`,
  `turbokod-claude-2`. The kind is `shell` or the startup command's first
  word; anything outside `[A-Za-z0-9_-]` becomes `-`. Matching never goes by
  name (that's `@tk_project`), so same-named project directories can't swap
  panes. Over SSH it's just `tmux attach -t turbokod-claude`; with no prefix
  key in these sessions, detach by closing the connection. With
  `window-size latest` the session takes the size of whichever client typed
  last.
- **Only the pane's close button (or Cmd+W on it) ends a session**
  (`TerminalPane.kill_session`). Restart kills and recreates it under the same
  name. Typing `exit` ends it the usual way.
- The test suites never touch the user's server: `setup_test_env` points
  `TMUX_TMPDIR` at the scratch `$HOME`, and `tmux_project_sessions` spawns
  nothing unless that socket exists. `test_tmux_panes_reattach`
  and the rest of `tests/test_tmux.mojo` drive a real server end to end.

### Run panes

With tmux, Ctrl+R doesn't use the pipe-backed `RunSession` / `DebugPane`: it
runs the target in a `TerminalPane` with `run_target` set
(`Desktop._target_run_in_tmux`), in a session named `<project>-run-<target>`
and tagged `@tk_run`. A dev server keeps serving through an app restart, and
the pane re-attaches with the others. Debugging (Ctrl+D) still goes through
DAP and the debug pane — the adapter launches the debuggee.

- The session's process is `/bin/sh -c` around the target's command line
  (`_run_wrapper`; program and args shell-quoted, env as `new-session -e`).
  It prints `[<target> exited with N]` when the command ends and then idles,
  so the output stays. Not `remain-on-exit`: tmux paints its dead-pane line
  after a linefeed on the bottom row, scrolling the top row of the output
  away — all of it, for a one-line run.
- The pane reads that line off its grid (`_scan_run_exit`, on new output) for
  the header (`Run - <target> (exited: N)`), the status bar message and the
  status-bar tab's running flag. A re-attached pane reads it back the same
  way. For `_RUN_EXIT_GRACE_MS` after a (re)start the old line doesn't count.
- **Stop** (the pane's button, Shift+F5) is a Ctrl-C (`send-keys C-c`); the
  wrapper's `trap : INT` lets it print the exit line (130). **Restart** is
  `respawn-pane -k` — same command and env, even after a re-attach. **Ctrl+R**
  replaces the session, so an edited `targets.json` applies, and stops any
  other target's run (one at a time, as without tmux). Closing the pane kills
  the session.

### Test runs

Ctrl+T (and a gutter Run) works the same way with tmux: pytest runs as the
process of a session named `<project>-tests` in a run pane, so a long test
run keeps going through an app restart and the pane comes back with the
others (`Desktop._target_test_in_tmux`). Without tmux, or without a project,
the pty-backed `TestPane` runs them as before; debugging tests stays on DAP.

- The session is tagged `@tk_tests` and the pane's `tests` flag set. Its
  `run_target` is `tests` (`TESTS_RUN_TARGET`) for the title, the exit line
  and the session name, but which pane runs tests goes by the flag: a target
  named `tests` stays a target.
- Tests run *alongside* a target's run, as with the test pane: Ctrl+R doesn't
  stop them, and Stop (Shift+F5) is the target's. Their own pane's Stop
  button is.
- The header reads as the test pane's: `Tests — running`, `Tests — passed`,
  `Tests — failed (N)`.
- A new run replaces the session, so a single test from the gutter gets its
  own command line; the pane's Restart re-runs the same one.
- Run panes underline `File "...", line N`, `path:N` and URLs like the test
  and debug panes (`output_links.mojo`), and a click opens them.
