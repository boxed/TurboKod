# Claude chats: a relay and its viewers

File ▸ New Claude chat opens a Claude session that isn't a terminal: the
conversation arrives as data and each screen draws it its own way. File ▸ New
Claude pane still opens Claude Code's own interface in a terminal.

```
claude -p --input-format stream-json …      one process per session
        │ JSON lines
   tk-claude serve <dir>                    owns it, keeps the log (Rust, app/claude-relay)
        │ <dir>/sock
   tk-claude attach <dir>                   one per viewer: stdin/stdout ↔ socket
        │
   ClaudeSession (claude_session.mojo)      events → items, prompts, state
        │
   ClaudeView (claude_view.mojo)            drawn in cells, inside a TerminalPane

   tk-claude join <dir>                     a native view's own line to it
        │
   ChatSession (app/chat, Swift)            the same model
        │
   ChatView (SwiftUI): the phone, macOS look    PlatinumChat: Mac OS 9 look
```

The Turbo Vision look and the terminal frontends draw cells; the rest is
native, each view one more viewer of the same relay.

## The relay

A session is a directory, `~/.config/turbokod/claude/<n>/` (0700): `meta.json`
(`project`, `cwd`, Claude's `session` id, `prompt`, `created`), `log.jsonl`,
`sock`, `lock`, `claude.log` (Claude's stderr), `daemon.log`, and `dock`, where
its pane was. The name is short because a socket path is limited to 104 bytes.

`attach` makes the directory if there's a `--cwd`, starts the daemon if none
answers (one a session, by `flock`), and bridges. The daemon outlives the app.
It ends on `stop`, or some seconds after its directory is deleted. After a
reboot the next `attach` starts one again; Claude itself starts (`--resume`)
only when it's next spoken to, so opening a project full of old chats starts
no Claude processes.

`join` is `attach` to a daemon that's running already; it starts nothing and
says `not running` or `no such session` otherwise. The native views use it.
The phone has to: Claude's login is in the Mac's keychain, which a process
started over SSH can't read, so only the app may start one.

To a viewer, each line is `<n>\t<json>`: `n` is the event's place in the log,
`-` for one that isn't kept (streamed text, status). On attach it gets the log
from `--from`, then `{"type":"relay","event":"live"}`: what follows is
happening now. `events.rs` says what's kept, dropped and shortened. From a
viewer, one JSON object a line: `say`, `answer`, `interrupt`, `model`, `mode`,
`rename`, `stop`.

- **The user's messages come back as `said` events**, and a viewer shows only
  what the log says. That's what keeps screens the same.
- **The first answer to a prompt wins.** `answered` clears it everywhere.
- **A daemon follows an update of the app.** It outlives the app, so a chat
  open across an update would keep the old relay, which ignores what it
  doesn't know (a `rename`, say) for as long as the chat lives. So it
  notes its program file (inode and mtime) at start, and when that has
  been replaced and nothing is going on (no turn, nothing asked) it ends
  its Claude and `exec`s the new program in place. The viewers are cut off
  and reconnect; the next message resumes Claude.
- **An interrupt Claude doesn't answer in 5 seconds ends it**, and the next
  message starts another.
- `mode` and `model` are logged once Claude has accepted them; otherwise the
  viewers get `refused`.
- **The models come from Claude**, never a list of ours: the relay's
  `initialize` (sent as Claude starts) is answered with what it offers,
  and the relay keeps each one's alias, display name, description, the full
  name it stands for (`resolved`) and whether it's an older one (`more`)
  in `models.json` beside the sessions. That file is shared by every
  session and rewritten whenever any of them starts Claude, so a chat whose
  Claude hasn't started (an old one, reopened) has the list too: each
  attach gets it as a `models` event before `live`, and a change goes to
  everyone. The pickers offer the newer ones (`ChatSession.offeredModels`,
  `ClaudeView.pick_model`) and fall back to "Default" until a list is known.
- **The plan's limits go to a file, not the log.** Claude sends a
  `rate_limit_event` with each response; the relay keeps its usage
  windows (`events::limits`) in `limits.json` beside the sessions,
  `{at, limits}`, for the phone's `stats` ([remote.md](remote.md#how-busy-the-mac-is)).
- Claude runs with `--prompt-suggestions`: after a turn it sends a
  `prompt_suggestion`, a guess at the user's next message, which the log
  keeps. Each model holds the latest (`suggestion`) until the next turn
  starts, and each box shows it dimmed while empty, Tab (or the phone's
  button) putting it in the box.
- Claude runs through the user's login shell, for the PATH and environment a
  terminal would give it (fish needs `--` before the arguments, or takes them
  for its own). `TK_CLAUDE` names another program (the tests').

## Names

A chat is called by its first message until it's renamed: `[Rename]` on the
pane (a name prompt, `Desktop.ask_chat_name`), Rename… in the phone's menu,
or `/rename <name>` typed in any of them, which the relay answers itself
like `/resume`. Viewers send `rename` with a `title`; the relay keeps it in
`meta.json` and logs `renamed`, so every screen, and one that comes later,
has it. An empty name goes back to the first message. Claude never hears of
it.

## `/resume`

Claude Code's picker is part of its terminal interface and refuses to run
here, so the relay answers `/resume [words]` itself (`resume.rs`): an
`AskUserQuestion` prompt of its own with the latest conversations of the
session's folder, which every viewer can show already. Words typed as the
answer search. Those open in a terminal or another chat are left out, since two
processes can't share one. Picking one ends the Claude there is, logs a
`resumed` event, on which a viewer clears the conversation, then the other's
transcript. `took` says a message was handled without being said.

## The pane

A chat is a `TerminalPane` with `is_chat()`: docking, pings, the Tasks panel's
state and closing are the terminal's. Its `pty` and `vt` are unused. Closing
the pane ends the session (Claude keeps its transcript); closing the project or
quitting detaches, and `Desktop._attach_claude_chats` brings the panes back. A
chat opened without a project ends with its window.

`[Open in terminal]` on a chat, and `[Chat]` on a tmux terminal where Claude is
idle, carry the session over with `claude --resume`. Two processes can't share
a session, so the old one ends first. Which session a terminal's Claude is in
comes from `~/.claude/sessions/<pid>.json`, matched on its tmux session.

The view lays out only what changed: `ClaudeSession.changed_from` is the first
changed item, and `TextLog.truncate` + `push_rich` rewrite from there. The last
300 items are laid out at first. A prompt ignores Enter and numbers for its
first half second, since it can appear under a message being sent. Code is
highlighted through the Desktop's `GrammarRegistry`. `_paint` draws in the
sub-grid's coordinates, anchored at the pane's corner (`grid_frame.mojo`), not
from (0, 0).

`markdown.mojo` turns text into styled lines (`RichLine`) and `text_area.mojo`
is a wrapped multi-line `TextField`. Neither knows about Claude.

## The native views (`app/chat`)

`app/chat` is compiled into the iOS app and, as the module `TurboKodChat`, into
the Mac app (`run_swift.sh`; `TurboKod.swift` has top-level code, so nothing
else can be compiled in one module with it).

- `ChatSession` is `claude_session.mojo` plus the prompt logic of
  `claude_view.mojo`, in Swift. It owns no connection: `connected`, `received`
  and `disconnected` are called by whoever does (`ChatLink`, one in each app).
  **A change to how events are read or prompts answered has to be made in both
  models.** A message sent as the connection drops comes back as the draft
  unless the log has it.
- `ChatText` is the words (labels, summaries, diffs) and `ChatMarkdown` the
  markdown, parsed by Foundation, as blocks. Tables are native grids that
  scroll sideways.
- `ChatView` is the SwiftUI view, laid out like Claude Code's desktop app (tool
  calls as bare lines, an outlined box with the mode and model under it), `ChatTextView` the Mac's box and its keys.
  The transcript is a plain `VStack` of the last 80 items: a lazy one guesses
  heights, and then the end isn't where it says.

On the Mac a chat pane's body is a `HOST_CHAT` host item naming the session's
directory (`TerminalPane.paint`, when `canvas.host_draws_chrome`), and
`ChatHost` in `TurboKod.swift` lays `ChatView` or `PlatinumChat` over it. The
core keeps its own viewer, for the pane's state, pings and title. Focus is the
core's: while the item is `active` the box has the keyboard, and a click in the
view calls `tk_desktop_chat_focus`. The draft outlives the view (a hidden
pane, a change of look), but isn't shared with the cells or the phone.

Pictures — what a `Read` of an image read (`ChatText.image`), and image files
Claude's text links to (`ChatMarkdown.images`, relative ones in the project) —
show as thumbnails everywhere, and a click shows the file: `ChatThumbnail` in
`ChatView` (the phone gets the bytes over SSH), picture rows in `PlatinumChat`
(each 16-point row draws its slice, `PlatinumRows.Row.picture`), and in the
cells a `HOST_IMAGE` host item `ClaudeView` reserves rows for, which only the
Swift host draws (`Canvas.host_draws_images`).

The phone's side (`ChatScreen.swift`) is in [remote.md](remote.md).

## Checks

- `scripts/chat_keys_check.sh`: the Mac box's keys.
- `ChatTests.swift` (`make ios-e2e`): `ChatSession` and the markdown from
  scripted events, and the phone on a real relay.

- `scripts/claude_relay_check.py`: the relay with `tests/fixtures/fake_claude.py`
  behind it: several viewers, races, deaths, restarts, the models and limits
  files.
- `tests/test_claude_chat.mojo`: the view from scripted events, and Desktops on
  a real relay with the fake Claude.
- `tests/test_markdown.mojo`: the renderer and the text area.
