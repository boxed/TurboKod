# Remote access: the iOS app's way into a running TurboKod

The iOS app (`app/ios/`) is a remote for a TurboKod running on a Mac. It
reaches the Mac over **SSH**, and from there talks to the running app: which
projects are open, what each task's Claude is doing, which terminals there
are and what the files say. The Mac answers the questions; a file comes over
as text, and the phone shows it with its own copy of the Mac's `Editor`
(Mojo compiled for iOS, below), so highlighting, wrapping and scrolling
happen on the phone.

```
iPhone                         Mac
──────                         ───
SSH exec channel ─────────────▶ ~/.local/bin/tk --remote
  (JSON lines)                    └─ nc -U ~/.config/turbokod/remote/remote.sock
                                        └─ TurboKod.app: shim thread queues the line,
                                           wakes the host, remote_respond answers
SSH exec channel + pty ───────▶ tmux attach -t <session>   (terminals)
```

## No port of its own

The app listens on a **unix socket**, never on the network:
`~/.config/turbokod/remote/remote.sock`. Its directory is mode 0700 and the
socket 0600, so only processes running as the user can connect. SSH has
already authenticated whoever gets that far, so the protocol does no
authentication of its own. What a remote client can do is a subset of what an
SSH login could already do.

`tk --remote` (in the CLI helper the app installs, `installCliHelperIfNeeded`)
relays stdin / stdout to the socket with `nc -U`. When the app isn't running,
or a dead app's socket file is all that's left, it prints one error line,
`{"id":-1,"ok":false,"error":"TurboKod is not running"}`, and exits 3. The app
has to be running: there is deliberately no fallback that answers from disk.

Apple's `nc` quits as soon as its stdin ends, without waiting for the answers.
An SSH channel's stdin stays open for the session, so this only matters when
scripting it: keep stdin open until the answers are in.

The helper rewrites itself whenever the app generates a different script, not
only when the bundle moves, so an existing install learns `--remote` on the
next launch.

## Layers

| where | what |
|---|---|
| `app/turbokod-shim/src/remote.rs` | The socket: an accept thread, a reader + writer thread per connection, a queue of `(connection, line)`. The wake callback is one call per `tk_rsock_ack_wake`, as for the pty wake. Request lines are capped at 1 MB. The sockets set `SO_NOSIGPIPE`, so a client that vanishes mid-answer can't kill the app. |
| `src/turbokod/remote_api.mojo` | `remote_respond(desks, line)`: the answers, from the Desktops' state. `remote_poll` drains the queue and replies. |
| `src/turbokod/native_api.mojo` | `tk_remote_listen(callback)`, `tk_remote_poll(handles, n)`, `tk_remote_close()`. |
| `app/swift/TurboKod.swift` | Listens at launch, hops the wake to the main queue (`remoteWake`), passes every view's Desktop handle (ordered-out task windows included), closes the socket in `applicationWillTerminate`. |

A second TurboKod that finds someone already answering on the socket leaves
it alone (`tk_remote_listen` returns -2). A socket file nobody answers on is
replaced.

`tk-tui` doesn't serve the socket: the user wanted the native app as the one
host the phone talks to. Its Desktops answer the same way, so serving from it
would only take wiring `remote_listen` / `remote_poll` into its loop.

## Protocol

One JSON object per line each way. A request has an `id` (echoed back) and an
`op`; the answer is `{"id", "ok": true, "result"}` or
`{"id", "ok": false, "error": "<message>"}`. A request that can't be parsed is
answered with `id` -1. Answers come back in request order on a connection.
`REMOTE_PROTOCOL` (now 2: `read` sends text, not highlights) goes up only when an answer changes shape in a way
an older client would misread; new keys don't bump it, and clients ignore keys
they don't know.

| op | arguments | result |
|---|---|---|
| `hello` | | `{app: "turbokod", protocol, tmux, tmux_socket, rg, hostname}`: the tmux binary and socket the terminals live on; `rg`, the app's `rg` (empty without one), for the phone's text search; `hostname`, the Mac's `gethostname`, which its Handoff activity carries |
| `theme` | | `{name, ansi, pane_fg, pane_bg, editor_fg, editor_bg, palette}`: the colors to draw with, `0xRRGGBB`; terminals use `ansi` for 0–15 and the xterm cube above, as `vt.mojo` does; the phone's editor paints in palette indices and resolves them through `palette` (all 256). A theme picked on the phone wins over it: the phone has every built-in theme in its copy of the core (`tk_ios_theme_*`), and takes the terminal colors from that palette the same way (`Connection.applyTheme`) |
| `projects` | | `[{root, name, group, claude, unseen, dirty, unpushed, editors}]`, one per open project; `group` is the repository's main checkout (its tasks), `claude` one of `none idle working blocked failed` (`TaskClaude.name`) |
| `tasks` | `group` | `[{path, name, main, live, claude?, unseen?, dirty?, unpushed?}]`: the repository's worktrees; the state is there when `live` (a window has it open) |
| `terminals` | `project` | `[{session, kind, command, run_target, tests, shown, claude, unseen}]`: the project's tmux sessions (`tmux_project_sessions`), with the pane showing each, if any; `unseen` counts that pane's pings, so the phone's bell is on the terminal it came from (pings of the project's that no terminal here raised, such as the debugger's, get a row of their own) |
| `editors` | `project` | `[{path, dirty, row, col, focused}]`: the open files in window order |
| `ls` | `project`, `dir` (optional, relative or absolute) | `[{name, dir}]`, listed the way the file tree lists (`list_project_dir`): `.git` and `.gitignore`d entries dropped, directories first |
| `read` | `project`, `path` | `{path, open, dirty, text, row, col, view}`; an error for an image or a PDF (`opens_in_viewer`), whose bytes aren't text: the phone fetches an image over SSH itself (`ImageScreen`) |
| `symbols` | `project`, `query`, `fresh` | `{ready, hits: [{name, path, line, column}]}`: identifiers containing `query` from Find Symbol's index (`symbol_index.mojo`), each at its best-ranked occurrence. While the index builds, each request builds 40 ms of it and answers `ready: false`; `fresh` refreshes its file list, as opening the picker does |
| `register_push` | `phone`, `device`, `start`, `activity`, `env`, `topic` | `{phones}`: keeps a phone's APNs tokens (the device's, the one that starts its Live Activity, the running activity's; empty for none) in `~/.config/turbokod/remote/push.json`, replacing what that phone registered before |
| `follow` | `project`, `path`, `change` | `{path, change, dirty, row, col, anchor_row, anchor_col, top, file?}`: the focused editor (`path` empty when none), its buffer's change count, selection and top line; `file` (as `read` answers) only when `path` at `change` isn't its current state |
| `claude_sessions` | | `[{root, name, group, session, claude, unseen}]`: every tmux-backed Claude pane in every window, with what it's doing (`idle`, `working`, `blocked`, `failed`) and its unseen pings, as `terminals` has them |
| `terminal_seen` | `session` | `{}`: the user looked at the terminal on that tmux session, so its pings are seen: it leaves `unseen` (the phone's bell) and the Mac's Dock badge. The phone sends it when it attaches to a terminal and when it leaves it |
| `recent_projects` | | `[{root, name, open}]`: what the Project menu lists (`Desktop._project_menu_paths`) |
| `browse` | `dir` (optional: `$HOME`) | `{dir, parent, entries: [{name, git}]}`: the folders anywhere on the Mac, dotfolders left out, `git` for a checkout |
| `open_project` | `path` | `{root}`: asks the app to open it, as `tk <path>` does |
| `close_project` | `path`, `repo` (default false) | `{closing}`: asks the app to close the window on `path`, as its close box does (unsaved edits stay drafts, tmux terminals keep running), or with `repo` every window of the repository whose main checkout is `path`, its tasks' too; the roots asked to close. A `path` no window has is refused. The phone offers it on an open project's row (swipe left or long press: the repository's windows) and on an open task's |
| `stats` | | `{ready, cpu, cores, load, top: [{pid, cpu, user, name}], disks: [{path, name, total, free}], claude}`: how busy the Mac is ([below](#how-busy-the-mac-is)); `ready` false and the rest absent until the sampler's first sample, `cpu` null until its second |
| `keychain` | | `{locked, known, login_locked}`: whether the Mac's keys are locked away, as the app sees it: the login keychain (`login_locked`) or the keybag that locks with the screen (`known` false when macOS wouldn't say) |
| `unlock_keychain` | `password` | the same: unlocks both with the Mac password; `wrong password` when it isn't, another error if the keybag stays locked |
| `new_project` | `dir` (optional: `$HOME`), `name`, `git` (default true) | `{root}`: makes the folder `name` in `dir`, runs `git init` in it unless `git` is false, and opens it as `open_project` does; an existing `name` is refused. The repository is what makes it a project of its own: opening a folder walks up to the nearest `.git` |
| `new_terminal` | `project`, `claude`, `prompt` | `{session, kind}`: opens a terminal pane in the project, or with `claude` a Claude pane started on `prompt`, as the Terminal menu does (`Desktop._open_terminal_pane`); refused unless the Mac's terminals are in tmux, since that's how the phone reaches a pane. `terminals` lists the session once the pane has started it |
| `chats` | `project` (optional: every open one) | `[{dir, root, name, group, title, detail, claude, unseen}]`: the Claude chats ([claude-relay.md](claude-relay.md)). `dir` is what `tk --claude join` takes; `title` the first thing said, `detail` what Claude asks for or said last |
| `new_chat` | `project`, `prompt` (optional) | the same for one just opened, as File ▸ New Claude chat does |
| `chat_seen` | `dir` | clears the chat's pings, as `terminal_seen` does a terminal's |
| `new_task` | `group`, `name`, `prompt` | `{path, name}`: makes a task of the repository whose main checkout is `group`, as File ▸ New task… does (`Desktop.start_task`); its window opens once the worktree is made, Claude started on `prompt` |

`read` sends the open buffer, unsaved changes included, when an editor has the
file open (with its cursor, `row` / `col`, the column in bytes); otherwise the
file on disk. `view` is what the phone's editor needs to lay the text out the
way the Mac does: `{wrap_mode, line_numbers, smart_wrap_comma_threshold,
compress_kwargs, indent_size}`, the settings plus the file's `.editorconfig`
indent. A file over 8 MB is refused, since the answer is built on the host's
main thread.

`open_project`, `close_project`, `new_project`, `new_task`, `new_terminal`, `new_chat`, `terminal_seen`, `chat_seen` and `unlock_keychain` are the requests that change anything. A window can only
be made by the host, so the answer just queues the path in the shim
(`tk_rsock_request_open`); the Swift host takes the queue right after
`tk_remote_poll` (`tk_remote_take_open`) and opens each path through
`openDroppedPath`, the `tk <path>` entry: the project's window comes
forward if it's open, else a new one opens at its remembered frame. The
client sees it in `projects` once it's there. `close_project` queues roots the same
way (`tk_rsock_request_close` / `tk_remote_take_close`), and the host closes
each one's window through `windowShouldClose`, the ones out of sight first,
as a project tab's close button does. The host also passes the menu
bar's Desktop to `tk_remote_poll`, after the windows', so the Project menu
answers with no window open.

`new_task` runs what the New Task dialog's Create runs: `Desktop.start_task`
in the repository's main-checkout window (or, with that one closed, any of
its task windows), which checks the name and that no task is being made,
then makes the worktree off the main thread. When it's made, that Desktop
asks the task registry to show it, and the host opens the task's window as
it does for the Tasks panel ([tasks.md](tasks.md)). The phone's New Task
sheet (`NewTaskView.swift`) polls `tasks` until the task is `live` and goes
to it. A worktree or setup hook that fails reports it on the Mac.

## The keychain

macOS can lock the login keychain with the screen, and then Claude and
`git push` (through ssh-agent) in the Mac's terminals can't reach their
keys. While it's locked, the phone's project screens show it with an
Unlock Keychain… button (`KeychainView.swift`), which asks for the Mac
password and sends `unlock_keychain`.

There are two locks, and `locked` is either. The login keychain's is a file's
and usually stays open. The other is the user's keybag, which encrypts the
data protection keychain, where Apple's ssh keeps key passphrases
(`UseKeychain yes`): it locks with the screen, every time, and then `git
push` fails with "Permission denied (publickey)" while
`SecKeychainGetStatus` says unlocked. The shim asks MobileKeyBag, a private
framework, about it (`tk_keybag_locked`, `dlopen`ed). Unlocking the login
keychain with the password opens both.

The phone can keep that password (Remember with Face ID, on by default
where there's Face ID or Touch ID): `MacPasswords` stores it in the iOS
keychain, one item per Mac (by host id), only once the Mac has taken it.
The item is `WhenPasscodeSetThisDeviceOnly` (never synced or backed up)
with `biometryCurrentSet` access control, so reading it takes Face ID of
the faces enrolled now, and re-enrolling makes it unreadable. With one
kept, the banner's button is Unlock with Face ID; a kept password the Mac
turns down (changed since) is forgotten and the sheet asks again.
`MacPasswordsTests` checks the store without the biometric requirement,
since the simulator has no passcode.

The phone doesn't have to be looking: the Mac app's push loop
(`ClaudePush`, below) asks `keychain` every second too, and when the
login keychain locks (`login_locked`: the keybag alone would mean an alert
at every screen lock; or is locked when the app starts) it pushes an alert
("Keychain locked on <Mac>", thread `keychain`) with `kind: "keychain"` and
`host`, the Mac's `gethostname`. Tapping it opens `KeychainUnlockScreen`
over wherever the app was: it connects to that Mac (`Handoff.connect`,
matched as a Handoff is) and unlocks with Face ID when a password is kept,
else asks for it. An unlock clears the delivered keychain alerts.
`scripts/claude_push_check.sh` checks the Mac's side: once per lock, none
while macOS won't say.

The unlocking is done by the app, in its own process
(`app/turbokod-shim/src/keychain.rs`: `SecKeychainGetStatus` /
`SecKeychainUnlock` on `~/Library/Keychains/login.keychain-db`, the home
from the password database, not `$HOME`), not by `security
unlock-keychain` over the phone's SSH session: the app is in the GUI
login's security session with its tmux server, Claude and the user's
ssh-agent, and SSH is in a session of its own. Security.framework is
`dlopen`ed on first use, so nothing linking the shim needs it. The
password reaches the app over SSH and the user-only socket, is passed to
the call and dropped: it's not kept or logged, on either side. A wrong
one is `errSecAuthFailed` and never shows a dialog on the Mac.
`scripts/keychain_check.py` checks the calls on a scratch keychain under
`tmp/` (locked, a wrong password refused, the right one unlocking), leaving
the keychain search list as it was; tests never unlock the user's own.

## How busy the Mac is

`stats` is for the row at the top of a Mac's project list (`MacStatsSection`
in `MacStatsView.swift`) and the screen it opens: the CPU, the busiest
processes, the disks' free space and Claude's plan limits.

The first three come from a sampler in the shim (`app/turbokod-shim/src/stats.rs`),
a thread of its own, so answering never waits on `ps` or a disk on the
host's main thread. The first `stats` request starts it and gets
`ready: false`; it samples a second later and then every 2 s, and stops a
minute after the last request, so a Mac nobody looks at from a phone does
nothing for it. The phone asks again sooner while `cpu` is null.

- `cpu` is the whole machine's busy share, 0–100, from the host's tick
  counts (`HOST_CPU_LOAD_INFO`) between two samples; `load` is
  `getloadavg`.
- `top` comes from `ps`: setuid root on macOS, so it sees everyone's
  processes, where the app can't read the times of root's. Its `%cpu` is a
  share of one core and a decaying average, as in Activity Monitor; `name`
  is the program's file name.
- `disks` are the volumes Finder shows: `/` and whatever isn't `nobrowse`.
  `name` is the volume's (`getattrlist`), `free` what `statfs` says can be
  written, without the purgeable space Finder adds. A network volume's
  figures are as last known, since asking may hang.
- `claude` is `limits.json` beside the chat sessions as the chat relay
  wrote it, `{at, limits: [{kind, utilization, resets_at, status}]}`, or
  null. Claude Code reports the limits with every response
  (`rate_limit_event`), but only to the program that runs it, so only
  TurboKod's Claude chats update them, not Claude in a terminal
  ([claude-relay.md](claude-relay.md)). `kind` is the window (`five_hour`,
  `seven_day`, …) or `model` for a limit some models have to themselves.
  The phone shows a window whose `resets_at` has passed as 0%.

`scripts/remote_stats_check.py` drives the built dylib from Python, as the
Swift host does, through the socket.

## Terminals go to tmux directly

Terminal panes already live in tmux sessions tagged with their project
(`@tk_project`, see [terminal-emulation.md](terminal-emulation.md)), with the
session options that make tmux invisible: no status line, no prefix key,
mouse on. So the phone doesn't relay terminal bytes through the app. It asks
`terminals` for the session names and opens a second SSH channel with a pty
running `tmux -S <tmux_socket> attach -t <session>`. The phone's emulator is
the same libghostty-vt as the Mac's, cross-compiled for iOS. The sessions use
`window-size latest`, so typing on the phone resizes the Mac's pane to the
phone's size until the Mac is used again.

## The iOS app

`app/ios/` is a SwiftUI app plus, for code, the Mac's editor compiled for
iOS. Its pieces:

| file | what |
|---|---|
| `SSH.swift` | SSH on Apple's swift-nio-ssh: a connection per Mac, a session channel per command (`exec`, optionally with a pty, resize by window-change). The host key is trusted on first use (`KnownHosts`, compared without the `.pub` comment) and a changed one is refused. |
| `Identity.swift` | The phone's key: P-256 in the Secure Enclave (a keychain software key on the simulator). The Keys screen shows the `authorized_keys` line. |
| `Remote.swift` | `RemoteClient`: `tk --remote` on an exec channel, requests matched to answers by id, the models. `tk --remote`'s own error line (id -1) fails every request with its message. |
| `Vt.swift` + `Bridging.h` | The Mac's emulator: `app/turbokod-shim/src/tk_vt.c` compiled into the app, over libghostty-vt cross-compiled for iOS (`scripts/build_ghostty_ios.sh`, the same pinned commit, as an xcframework). |
| `TerminalView.swift` | `TerminalCanvas` draws the Vt's cells (wide glyphs over two cells, the theme's ANSI colors from `theme`). The software keyboard goes through `insertText` / `deleteBackward`, a hardware one through `pressesBegan`, and both are encoded by Ghostty. The key bar (`KeyBar`, two rows) adds esc, tab and a few symbols; Ctrl and Alt are a `Latch` (a tap: on for the next key, a second: locked, a third: off), applied in `TerminalCanvas.type` to every key; the arrows are `ArrowPad`, a strip that sends an arrow for every 14 points dragged. The second row holds paste, then commands sent often (`Snippets`, per Mac by host id in `UserDefaults`): a tap sends one with Return, a long press types it without, edits or deletes it, + adds one. A tap near the cursor (or a long press on a blank) opens an edit menu with Paste, bringing the keyboard up if it was down; a tap elsewhere shows or hides the keyboard. A long press on text selects its word and dragging on extends that (`TerminalSelection.swift`); the ends have knobs to drag, and the menu has Copy and Select All. The selection is of the screen's cells, so it ends when the program changes them, the terminal is resized or it scrolls; a line that wrapped at the screen's edge is copied whole. `KeyBarTests` covers the latches, the strip, the commands, the taps and selecting, and renders the bar. Drag scrolls: the program's wheel when it tracks the mouse (tmux does), else the history. Pinch sets the font size, in half points. |
| `core/ios_core.mojo` + `EditorCore.swift` | The Mac's `Editor`, compiled for iOS: a doc per file, highlighted by the bundled grammars, laid out at the screen's width in cells (`tk_ios_doc_layout`: the wrap rules, gutters, folds), and painted a window of rows at a time by `Editor.paint` (`tk_ios_doc_paint`, cells with resolved colors). The core isn't reentrant: every call holds one lock. |
| `CellFont.swift` | The terminal is drawn in the system's monospaced font (`CellFace(points:)`), smoothed, in a cell of whole device pixels no bigger than its line: 10 pt by default, 62 columns on an iPhone 12 mini where the VGA font's default gives 46; it has the rounded corners itself. The code is drawn in the Mac's VGA cell font (`app/assets/TurboKodVGA16x32.ttf`, bundled): its `CellFace` sizes are cell heights in device pixels, all sharp. A multiple of 32 draws the 16×32 outlines unsmoothed, as on a Retina Mac; an odd multiple of 16 draws the font's original 8×16 bitmap strike at 16 px and scales it up by a whole number with no interpolation. Wide glyphs, which the font lacks, are drawn at full resolution. `CellPainter` paints a grid of cells any of these ways. `CellPainter` puts every glyph at its own cell (`CTFontDrawGlyphs` with a position each), never lays a run out as a string: tmux moves the cursor over cells that are blank already instead of writing spaces, so a typed space is an empty cell, and a glyph from another font has its own width; either moved the rest of the row (typing "foo bar" showed "foobar"). What the VGA font hasn't got is drawn at full resolution in its text form (not an emoji), centered and shrunk to fit its cell, and Claude's rounded corners, ⎿ and ⏺ as the VGA font's square corners, └ and ● (`shown`), so its boxes join up. `CellPainterTests` checks both against renders of the same text written plainly. Those are the defaults: each grid can be drawn in any `CellFamily` (the VGA font, SF Mono, Menlo, Courier New: the monospaced fonts every iPhone has), chosen in Settings (`PhoneSettings.codeFont` / `terminalFont`); a pinch stays in the family (`CellFace.scaled`), and each area remembers one size for the VGA font and one in points for the rest (`CellArea`). The iPhone 12 mini (and the other "mini"s) draws at 3× and scales every frame to 96%, which no drawing can make pixel-exact: the bitmap font is a little soft there. |
| `CodeView.swift` | `CodeGridView` scrolls a doc: the content is as tall as the layout, and a screen-sized `CodeCanvas` follows the offset and paints the rows under it. Pinch sets the font size, which re-lays the file out at the new width with the top line kept. An open file's cursor line is put at the golden-ratio line. The toolbar's view menu (`textformat`) has the phone's choices (`PhoneSettings`, in `Settings.swift`, kept in `UserDefaults` and also in Settings with a live preview): wrap (none, soft or smart, or as on the Mac, its mode named), line numbers, the font and the theme; each can be left to the Mac, whose settings come with `read` (`view`), and `PhoneSettings.view` puts the choices over them. A long press on a line number offers to copy `path:line`, relative to the project and absolute (`tk_ios_doc_gutter` says where the numbers end). Over it, `CodeScreen` shows the files open on the Mac as tabs in its window order (`editors`, polled every 3 s; a file the Mac hasn't open comes first, in italics); a tab or a sideways swipe goes to another, from a cache of the ones already read. The swipe only counts while nothing scrolls sideways. For a file the Mac has open, a button puts the Mac's cursor at the golden-ratio line again. |
| `App.swift` + `LinkBanner.swift` | `RootView`: with only one saved Mac the app starts on its screen, the list of Macs a step back. `Connection`: the first connect (host-key trust, version check), then the link. A drop — the `tk --remote` channel closing, or a `hello` heartbeat (every 10 s, and on coming back to the foreground) not answered in 5 s — is retried at 0, 1, 4 and 10 s, then given up on until the user presses Reconnect; a changed host key gives up at once. Coming back to the foreground or a change of network (`NetworkWatch`, an `NWPathMonitor`: back online, another Wi-Fi, a VPN such as Tailscale coming up) *kicks* the link (`Connection.kick`): one that's up is checked, one waiting to retry tries now with the schedule started over, and one that gave up, or a first connect that failed, tries again — never past a changed host key. No attempt is made while the app is in the background (a silent push wakes it there, without a usable network), so the schedule isn't used up before the user is back. `LinkBanner` shows the countdown or the reason on top of every screen under the Mac (`.linkBanner(conn)`), and lists keep what they last showed meanwhile. Each connect bumps `generation`, on which an open terminal attaches again. |
| (follow) | The code view's radio button (and its green "Following the Mac" capsule, which stops it) follows the Mac's focused editor: `follow` every 400 ms with the path and `change` count of the phone's copy; the Mac sends the text only when that copy is stale (another file, or an edit: `Editor.change_count`), else just the selection (`tk_ios_doc_follow` draws it and the caret) and `top`, the Mac's `scroll_y`, which the phone puts at the top of its view. Opening another tab stops following. While following, the phone doesn't auto-lock (`isIdleTimerDisabled`). |
| `GitView.swift` | Local changes, read-only, from a project: unstaged and staged files with their line counts (`git status --porcelain=v1` and both `--numstat`s in one SSH command, `GitChanges.parse`, git's octal-quoted paths unquoted), the last 60 commits, and a file's diff or a commit's `git show` in `DiffScreen`: the phone's editor in the diff grammar, as the Mac colors one, with the spelling overlay off (`tk_ios_doc_no_spelling`). Polls every 5 s. |
| `ChatScreen.swift` + `../chat` | A Claude chat, natively: `ChatLink` runs `tk --claude join <dir> --from <n>` on a channel of its own, so the conversation doesn't pass through `tk --remote`, and joins again when the channel ends, the connection comes back or the app does. The model and the views are shared with the Mac ([claude-relay.md](claude-relay.md)). Listed in the project and the inbox; a bell in the widget leads to it. A long press on the title lists every chat (`ChatSwitcher`), ordered as the widget orders them (blocked, unseen bell, working, the rest), and a tap goes straight to one. |
| `Inbox.swift` | "Needs you": the Claude sessions (and chats) waiting for the user — blocked, or failed / idle with an unseen ping (`needsYou`: a turn that ended since anyone looked; one already seen isn't news) — blocked first, on the Mac's project list and, for every connected Mac, on the hosts screen, with the ones still working below. A card shows the pane's last lines (`tmux capture-pane` over SSH, one command for all of a Mac's sessions), a prompt's numbered choices as buttons (`ClaudeCard.options`), Esc, and a reply field; answers go in with `tmux send-keys` (targets `=session:`; a bare `=session` isn't a pane). `Connections` keeps one `Connection` per Mac for the app's life, so the screens and the inbox share it, and connects every Mac whose host key is already trusted when the hosts screen shows. |
| `GoToView.swift` | Go to file, symbol or text, from a project. Files: `git ls-files -co --exclude-standard` run over SSH once, matched on the phone by Quick Open's rule (`PathMatch`: parts in order, case ignored), a hit in the file name first. Symbols: `symbols`, asked again every 100 ms until the index is ready. Text: the Mac's `rg` (from `hello`) over SSH, smart case, fixed strings, capped. Files and text never touch the app's main thread. A hit opens `CodeScreen` at its line (`row`, which wins over the Mac's cursor). `SSHConnection.output` runs a command and collects its output, hanging up when the task is cancelled, and runs it under `/bin/sh` whatever the user's login shell is (sshd runs commands with that shell, and fish has no `{ …; }` or `for …; do`): `underSh` sends it base64 in an environment variable for sh to decode, so no shell's quoting touches it. The scratch Mac runs commands with the real login shell too, so the tests see what the phone does. |
| `MacStatsView.swift` | How busy the Mac is (`stats`): a row atop its project list (CPU, the startup disk's free space, the session and week limits) and the screen it opens, polling every 2 s: the CPU and load, the busiest processes, every volume, Claude's limits with when they reset. |
| `ProjectsView.swift` | The open projects by repository, with Claude badges, then the Mac's Project menu (Recent: a tap opens it on the Mac and goes to it once its window is up) and Open Project…, a browser of the Mac's folders from its home (a checkout opens from its row), and New Project… (`NewProjectSheet`: a name, where — by default beside the most recent project — and git init, on by default; it goes to the project once the Mac's window is up). Per repository its tasks and New Task… (`NewTaskView.swift`: a name and what to ask Claude; the Mac makes it); per project the terminals (with New terminal and New Claude…, which open a pane on the Mac and attach to it once its session is up), open files, a file browser and the same task list. Polls every 3 s while on screen. |

Setting it up: turn on Remote Login on the Mac (System Settings ▸ General ▸
Sharing), add the phone's key line to `~/.ssh/authorized_keys`, and launch
TurboKod once with this version so it listens and rewrites `tk`.

### Mojo on iOS

`scripts/build_ios_core.sh` compiles `app/ios/core/ios_core.mojo` with
`mojo build --target-triple arm64-apple-ios17.0[-simulator] --emit object`
and archives it with libonig (built from source with CMake for each
platform) and `app/ios/core/ios_shim.c` into `TurboKodCore.xcframework`.
The object leaves undefined only libc, libonig, Ghostty's
`ghostty_unicode_codepoint_width` (already in the iOS libghostty-vt) and a
few functions `ios_shim.c` supplies:
- the Mojo runtime's `KGEN_CompilerRT_*` (aligned allocation, `fprintf`, a
  stack trace that's empty),
- what the Mac gets from the Rust shim: `tk_listdir*`, the libonig handle
  registry (nothing is tracked: the phone keeps its grammars) and
  `tk_onig_encoding_utf8` / `tk_onig_syntax_ruby`.

That last pair replaced a `dlsym` of libonig's two globals. Statically
linked, libonig keeps only the globals something references, so `dlsym`
found nothing and every grammar regex failed to compile.

The grammars are loaded by relative path (`src/turbokod/grammars/…`), so
the app bundles that tree and `EditorCore` makes the resources directory
the working directory. Nothing async may be used, as in the dylib (no
`TaskGroup`). Anything the core
newly calls outside libc shows up as an undefined symbol at the app's link.

Building: `make ios` builds both xcframeworks, generates the Xcode project
from `app/ios/project.yml` (XcodeGen; the `.xcodeproj` isn't checked in) and
does a simulator build. For a device, put `DEVELOPMENT_TEAM = <team id>` in
`app/ios/Local.xcconfig` (not checked in) and install from Xcode. It builds
for arm64 only, as libghostty-vt is built for arm64 only. Regenerating the
project (any `make ios`) changes the `.xcodeproj` under an open Xcode: let it
revert to the version on disk.

Handoff goes both ways with one activity type, `net.kodare.turbokod.file`
(`NSUserActivityTypes` in both Info.plists; the phone's is
`app/ios/Info.plist`, merged into the generated one), carrying `file`
(absolute, on the Mac), `line` (1-based) and `host` (`gethostname`). The
Mac app offers its key window's focused file and cursor line
(`tk_desktop_focused_file`, looked at once a second: `updateHandoff`), and
opens one the phone offers as a `turbokod://open` link, if the file is on
that Mac. The phone's code view offers its file and the line at its
golden-ratio line as it scrolls (`HandoffOffer`), and a file from a Mac
opens in a sheet (`HandoffScreen`) on the Mac whose `hello` gave that
hostname (else the saved Mac by that name, else the only one), in the
innermost open project holding it. Handoff only passes between apps
signed by the same team: the phone app and a release (Developer ID) build
of the Mac app, not the ad-hoc signed one `run_swift.sh` makes.

Claude's "needs you" reaches a phone that isn't looking: when a Claude
session in any window starts waiting, the Mac app pushes an alert ("Claude
needs you", the session) and starts, updates and ends a Live Activity
listing what waits. The phone registers its tokens with every Mac it
connects to (`PushRegistry`, `Push.swift`: the device token from
`registerForRemoteNotifications`, ActivityKit's push-to-start token, and
the running activity's update token, sent again whenever one changes or a
connection comes up). The Mac app (`ClaudePush` in `TurboKod.swift`) asks
its own Desktops `claude_sessions` once a second through `tk_remote_ask`
(a remote request answered in-process) and talks to APNs itself (HTTP/2,
an ES256 provider token signed with CryptoKit). Sessions already waiting
when the app starts aren't alerted. The activity is drawn by the widget
extension (`app/ios/TurboKodWidget`, compiling the app's
`ClaudeActivity.swift`, whose `ContentState` is what the Mac sends). It
needs an APNs auth key, which only its owner can make (developer account ▸
Keys, with Apple Push Notifications service), given to the Mac app as
`~/.config/turbokod/apns.json`: `{"team_id": …, "key_id": …, "key": "<path
to AuthKey_….p8>"}`; without it nothing is sent. A debug build of the phone
app registers for the sandbox APNs, a release one for production.

The home-screen widget (`ProjectsWidget.swift`, compiled by the app and the
widget extension) lists the open projects, one row per repository: first the
ones where Claude needs the user (`blocked`), then the ones with an unseen ping
(their bell), then the ones where Claude is working (`working`); a row can have
several, and a tap goes by the first. A tap on a
bell goes to the terminal that pinged: the app asks the Mac which one when it
opens (`RemoteClient.pinged`, a question before a failure before a finished
turn), and stops at the project if it's been seen since or came from the
debugger. One where Claude is working or needs the
user goes to its terminal (`RemoteClient.claude`), or to the bell if it has stopped since. The app waits at the
project for the answer, up to 15 s on a bad link, and stays put if the user opens
anything meanwhile (`EndsWait`). Any other goes to the only checkout open, else to the repository's
tasks (`ProjectLink`, a URL only the widget opens; `RootView.openProject`). The small size is one
tap target: the first project, when it has any of these. The wider two get a second
column when the projects don't fit in one. The widget doesn't connect to
anything itself. It draws what `WidgetStore` keeps in the app group
(`group.net.kodare.turbokod`), and says from when that is. It's written by:
- the app, while it's open: on connecting, with the heartbeat, on the
  projects screen, and as it's left, so a bell just looked at goes;
- the Mac, while it isn't: `ClaudePush` asks `projects` every second, and
  when the projects or their bells have changed and stayed so for five
  looks, sends a silent (`background`) push with them. A change only in
  where Claude is working has to stay for thirty, since that changes with
  every turn and pushes are few. "Claude needs you"
  alerts carry them as well. A push is matched to its Mac by `gethostname`,
  and one from a Mac the app has never connected to is ignored.

iOS wakes an app for only a few silent pushes an hour, and for none after
the user has swiped it away, so with the app closed a bell or `working`
can be late.
(WidgetKit's own pushes need iOS 26.) Without `apns.json` the widget
only follows the app.

The home-screen icon is one of ten, picked in the app's Settings (the gear
on the Macs list; `setAlternateIconName`). They're drawn in the cell font by
`app/ios/icons/make_icons.py` (Pillow), which writes `AppIcon` (the default),
the `AppIcon-*` alternates and an `IconPreview-*` image of each into the asset
catalog; `ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS` puts the
alternates in the Info.plist. Its list and `AppIcon.all` (`Settings.swift`)
must match, which `AppIconTests` checks.

## Testing

`tests/test_remote.mojo` drives `remote_respond` over heap Desktops, the way
the hosts hold them: errors, theme, projects and tasks, `ls` filtering, `read`
from disk and from an open, edited buffer, and `stats`.

`EditorCoreTests` (no Mac needed) checks the core on iOS: a keyword's color,
wrapping with a hanging indent, line numbers, no-wrap width and wide
glyphs.

`make ios-e2e` runs the phone's stack against a scratch Mac on this one
(`scripts/ios_e2e.sh`). `app/ios/e2e/host.py` starts:
- a user-level `sshd` on `127.0.0.1:2222` with scratch keys and a
  `ForceCommand` that puts sessions in a scratch HOME,
- the real `tk` script, cut out of `TurboKod.swift`,
- a headless TurboKod (the dylib through `ctypes`) answering the socket,
- a tmux session tagged as the project's.

Everything lives under `tmp/ios_e2e/`, with RSS and time capped. The XCTest
then runs in the simulator:
- an unknown host key is refused, by name
- a known one connects
- `hello`, `projects`, `ls` and `read` (concurrently), the text laid out
  by the phone's editor in the Mac's theme
- a missing project's error
- the Live Activity's content as the Mac sends it, rendered
  (`live-activity.png`), and `register_push` keeping one entry per phone;
  the Mac's side, `ClaudePush`, is checked by `scripts/claude_push_check.sh`,
  which cuts it out of `TurboKod.swift`, feeds it Claude sessions and
  catches its APNs requests (a `URLProtocol`; none leave the machine):
  the provider token verifies, and start, alert, update and end go to the
  right tokens
- the first screen: the only Mac's, or the list (`testStartsOnTheOnlyMac`)
- the widget: the bell reaches `WidgetStore`, and a tap goes to the
  project both on a Mac not connected yet and on one that is
  (`testATapOnTheWidget`), one on a bell to its terminal
  (`testATapOnABell`), one where Claude is working to that one
  (`testATapWhereClaudeIsWorking`), and not once the user has opened
  something else (`testALateBellDoesNotTakeTheUserAway`). `ProjectsWidgetTests` (no Mac needed) checks
  the store, the rows and the links, and renders every size
  (`widget-*.png`); `claude_push_check.sh` checks the Mac's pushes
- Handoff: matching a Mac and a project (`testHandoffFindsTheMacAndTheProject`),
  and a handed-off file opened from the scratch Mac by its `hello`
  hostname; the host script checks `tk_desktop_focused_file`
- `follow`: the focused editor and its text, then no text while the
  phone's copy is current
- local changes: a modified, a staged and an untracked file, made over
  SSH, listed and diffed (and put back)
- `claude_sessions`, and answering through tmux: text sent to the shell
  pane with `send-keys` comes back in `capture-pane`
- `recent_projects`, `browse` from the home folder, and `open_project` of
  another checkout, which the scratch Mac opens as the app would
- `new_project`: a folder made in the scratch home, a repository, opened;
  the same name again is refused
- `new_task`: the scratch Mac makes the worktree and, on its task
  registry's `show`, a Desktop for it, which `tasks` then lists as live;
  the same name again is refused
- `keychain`'s state (read, never unlocked), `unlock_keychain` without a
  password refused, and the locked banner and its sheet rendered
- `terminals`, and `new_terminal` opening a shell pane whose session
  then shows up (not a Claude pane: that would start a real Claude)
- `ChatTests`: a chat opened on the scratch Mac with the fake Claude behind
  its relay: a table, a permission and a question answered, stopping, leaving
  and coming back, the bell, ending it; the screens as `chat*.png`
- (a second test) reconnecting: a dropped connection comes back on the
  first attempt, a refused key spends all four and gives up with the
  reason, Reconnect works, a changed host key gives up at once. The
  scratch sshd has `PerSourcePenalties no`, since OpenSSH 9.8+ otherwise
  shuts out 127.0.0.1 after the deliberately failed logins.
- a tmux attach over a pty through `TerminalCanvas`: typed input, its output,
  a resize

It writes renders of the terminal and the code view to `tmp/ios_e2e/shots/`, and `testScreens` the app's real screens: each hosted in a phone-sized window on the test host's scene, fed by the scratch Mac (which has `util.py` and `notes.md` open), saved after a few seconds. Look at them after a UI change.
The test skips without `TK_E2E_*`, so a plain `xcodebuild test` passes
anywhere.
