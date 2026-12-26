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
```

So far every look draws it in cells. Native panes on the Mac and a phone view
(which would run `tk-claude attach` over SSH) are meant to be more viewers of
the same relay.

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

To a viewer, each line is `<n>\t<json>`: `n` is the event's place in the log,
`-` for one that isn't kept (streamed text, status). On attach it gets the log
from `--from`, then `{"type":"relay","event":"live"}`: what follows is
happening now. `events.rs` says what's kept, dropped and shortened. From a
viewer, one JSON object a line: `say`, `answer`, `interrupt`, `model`, `mode`,
`stop`.

- **The user's messages come back as `said` events**, and a viewer shows only
  what the log says. That's what keeps screens the same.
- **The first answer to a prompt wins.** `answered` clears it everywhere.
- `mode` and `model` are logged once Claude has accepted them; otherwise the
  viewers get `refused`.
- Claude runs through the user's login shell, for the PATH and environment a
  terminal would give it. `TK_CLAUDE` names another program (the tests').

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

## Checks

- `scripts/claude_relay_check.py`: the relay with `tests/fixtures/fake_claude.py`
  behind it: several viewers, races, deaths, restarts.
- `tests/test_claude_chat.mojo`: the view from scripted events, and Desktops on
  a real relay with the fake Claude.
- `tests/test_markdown.mojo`: the renderer and the text area.
