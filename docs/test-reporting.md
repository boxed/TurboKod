# Live test reporting

A test runner can tell the test pane what it's doing while it runs — how many
tests there are, which one is running, how each ended, and why a failure
failed — and the pane shows that as a **results view**: a progress bar, the
test in progress, and below them a list of every test with an icon for its
state (`▸` running, `✓` passed, `✗` failed, `⚠` error, `↷` skipped, `x`
expected failure, `!` unexpected pass) beside the detail of the selected
one — outcome, duration, message, traceback and captured output. A
landscape pane splits side by side (list left), a portrait one stacks (list
on top). The divider drags (a `SplitArea`, with the resize cursor over it in
every look and drawn in each look's own style — see CLAUDE.md's
"Resizable splits"; double click resets it), and each orientation's position is a
setting of its own (`test_split_wide` / `test_split_tall`, thousandths):
`Desktop._sync_test_splits` saves a drag and pushes the config's positions
into every results view each frame, so another pane or window follows. The first failure is selected as it arrives, until the user picks a
test (click, Up / Down, Home / End); Page Up / Down scroll the detail and
Enter opens the selected test.

There's no switch between the two: the pane shows the results view as soon
as the runner reports, and the terminal output until then — so a runner
that doesn't speak the protocol (or the collection phase before the first
event) just shows its output. The run keeps going on its pty either way, and
the title carries the progress (`Tests — running · 45/120 · 3 failed`).

TurboKod ships a pytest plugin that speaks the protocol, and loads it into
every Ctrl+T / gutter-Run pytest. Any other runner can speak it too, and any
other program can receive it: the protocol is a stream of JSON events, and
the variable that names where they go is a URL — a file to append to, or an
HTTP endpoint to POST to.

## The protocol

A run reports to wherever **`TEST_REPORT_URL`** points. The protocol has two
layers: the *events* (what a runner says) and the *transport* (how they get
there). The events are the same over every transport.

### Events

Each event is one JSON object with an `event` field. Every other field is
optional. Unknown events and unknown fields are ignored, and so is anything
that isn't a JSON object, so the protocol can grow without breaking older
runners or older receivers.

| Event | Fields | Meaning |
|---|---|---|
| `collected` | `total` | How many tests the run will report — the progress bar's 100%. May be sent again; the last wins. |
| `start` | `id`, `file`, `line` | A test began. The pane shows it as "in progress" until its `result`. |
| `result` | `id`, `outcome`, `file`, `line`, `duration_ms`, `message`, `output` | A test ended. `outcome` is `passed`, `failed`, `error`, `skipped`, `xfailed` or `xpassed`. For `failed` and `error`, `message` (one line) and `output` (traceback, captured output — anything) are shown. A second `result` for the same `id` replaces the first. |
| `finish` | `exit_code` | The run is over. |

`file` is absolute (or relative to the run's directory), `line` 1-based and 0
for none.

One stream (a file, a URL) can carry several runs one after another (a git
hook that runs pytest twice, or two hooks that each do): an event after a
`finish` starts the next run. In TurboKod its `total` adds to the finished
runs' (a run that never sent one counts the tests it finished), its tests
join the same list, and the first non-zero `exit_code` stands. A `one_run`
report — a terminal's, which lives as long as the shell — starts over with
each run instead (`generation` moves on). Two runners must not share a
stream at the same time: the events don't say which runner sent them.

### Transports

The value of `TEST_REPORT_URL` picks the transport:

- **A plain path, or a `file://` URL** — the runner appends one event per
  line to the file (UTF-8, `\n` terminated). The reader tails it; a line
  counts once its newline is written, so a partial write is harmless.
- **An `http://` or `https://` URL** — the runner POSTs events to the URL as
  JSON lines: `Content-Type: application/x-ndjson`, a body of one or more
  events, each `\n` terminated. A runner sends one request at a time, in
  order, so a receiver can apply each body as it arrives; batching is the
  runner's choice (the pytest plugin sends whatever queued while the last
  request was in flight). The receiver answers 2xx with any body. Credentials
  in the URL (`https://user:token@host/…`) are sent as Basic auth. Reporting
  is best effort: a failed request is dropped, not retried, and a runner
  must never fail or stall a test run because the receiver is gone, slow or
  refusing.

The URL is the stream: a receiver that collects many runs gives each its own
URL (a CI job id in the path, say) rather than telling runners apart by
content.

TurboKod itself receives over the file transport: its panes set a path
under `~/.cache/turbokod/test-reports/`. A file outlives the editor — a test
run in a tmux session keeps reporting while the app is closed, and the
re-attached pane reads it — and appending can neither block nor fail a run.
The HTTP transport is for other receivers: a CI job reporting live to a
dashboard, a run in a container or on another machine reporting to a server
that can reach it.

A runner that doesn't report leaves the file empty, and the pane keeps showing
its terminal output. A failure's header in the results view
opens `file:line`; paths in its `output` (`File "...", line N`, `path:N`) are
links as in the terminal view.

Examples, from a shell:

```sh
# file
echo '{"event": "collected", "total": 1}' >> "$TEST_REPORT_URL"
echo '{"event": "result", "id": "smoke", "outcome": "failed", "output": "boom"}' >> "$TEST_REPORT_URL"

# HTTP
printf '%s\n' '{"event": "collected", "total": 1}' \
    '{"event": "result", "id": "smoke", "outcome": "passed"}' |
  curl -sS --data-binary @- -H 'Content-Type: application/x-ndjson' "$TEST_REPORT_URL"
```

From a GitHub Actions job, with the plugin copied into the repository (it is
one file needing only pytest and the standard library):

```yaml
- run: pytest
  env:
    TEST_REPORT_URL: https://ci:${{ secrets.REPORT_TOKEN }}@tests.example.com/runs/${{ github.run_id }}-${{ github.job }}
    PYTHONPATH: ci/pytest_plugin
    PYTEST_ADDOPTS: -p turbokod_pytest
```

In the macOS-style and Mac OS 9 looks the view is native: the core paints
blank cells and hands the header, list and detail to the host as host items,
which `TestResultsHost` fills with the look's own views (a table with SF
Symbols and a text view with links in the macOS look; Platinum list wells and
a Mac OS 9 progress bar in the Mac OS 9 one). See docs/native-ui.md,
"Framework chrome and the test results".

## Where it lives

- **`src/turbokod/test_report.mojo`** — `TestReport`, the reader: keeps every test
  in the order it appeared (a second `result` for an id replaces the first,
  counts included), and tails the file with `pread` from a remembered offset (a bounded amount per tick),
  splits lines, applies events. Also the environment the pane hands a run
  (`reporting_env`) and the report paths.
- **`src/turbokod/test_results.mojo`** — `TestResultsView`, the view: the
  split (`is_landscape`: a cell is half as wide as tall), the list, and the
  selected test laid out as detail rows (escape sequences stripped, wrapped
  by cells, cached per report version, width and selection), each half with
  its own `ScrollBarArea`; clicks map to a selection or a link. A double
  click on a test opens it, and the detail's text selects (drag, double /
  triple click, Shift+click) and copies (Cmd+C, Edit ▸ Copy through the
  pane). It paints on the screen canvas: the chrome — header, list,
  divider, scroll bars — in the UI's cells and font, and only the detail's
  text in a `GridFrame` of the content font (the terminal font in the
  panes, at its own size if it has one), so the Turbo Vision look's chrome
  stays the VGA font. Its coordinates are the screen's, the detail's text
  excepted (`_detail_frame.map`).
- **`src/turbokod/data/pytest_plugin/turbokod_pytest.py`** — the pytest
  plugin. Bundled with the rest of `data/` into the app's Resources.

Both panes that run tests embed a `TestResultsView`:

- **`TestPane`** (pty-backed): each run gets a fresh file,
  `~/.cache/turbokod/test-reports/<pid>-<ms>.jsonl`, passed through
  `/usr/bin/env` in front of the command so the `$` banner still shows just
  the command. The file is deleted at the next run and at `release`.
- **The tmux tests pane** (`TerminalPane` with `tests`, the default when
  `terminal_tmux` is on): the file is named after the session,
  `test-reports/tmux-<session>.jsonl`, and the variables go in the session's
  environment (`run_env`). Because the name is derived from the session, a
  pane re-attached after a restart reads the report again from the start
  (`TestResultsView.attach`) and picks up where the run is. Re-run starts the
  file over; closing the pane (which kills the session) deletes it, a detach
  doesn't.

## Tests run by git hooks

Every git command the git view runs (commit, amend, push, pull, merge,
rebase, checkout, …) goes through `InstallRunner.start_argv(...,
report_tests=True)`, so it gets the same environment as a test pane run: a
fresh `~/.cache/turbokod/test-reports/run-<pid>-<ms>.jsonl` and the pytest
plugin, through `/usr/bin/env` because `LspProcess.spawn` passes on only an
allowlist. git hands its environment to its hooks, so a pre-commit (or
pre-push, …) hook that runs pytest reports. The runner polls the file each
tick, and its progress (`· 45/120 · 1 failed`) follows the label: in the grid
popup's title, and in the native git windows' note (`busy_label`,
`LocalChanges.native_busy_label`). The file is deleted when the child is
reaped or terminated; `InstallRunner.last_report` keeps its final state
(marked finished, exit 2, if the run never said so). A commit whose hooks run
no tests looks as it always did.

The git view shows those tests itself, because it covers the Tests panel (a
modal in the terminal, a window docked over the project window in the native
app). `LocalChanges._follow_op_tests` copies the runner's report into
`op_tests`, a `TestResultsView`; while the hooks run it replaces the corner
spinner with the results full-screen, in the output overlay's frame
(`_paint_op_tests`), and when the op ends with the output overlay (a hook
that talked, a failure) the results are its first page: Up / Down pick a
test, Enter opens it (`_try_submit_jump`), Tab flips to git's own output and
back. That's the grid git view — the terminal frontends and the Turbo Vision
look's git window. The macOS-style and Mac OS 9 git windows show the same
thing natively: `LocalChanges.native_tests` (in `tk_desktop_git`'s state:
`tests` 1 while the hooks run them, 2 for the output overlay's results page,
with `tests_title`) puts a `GitTestsLayer` over the window's content — a
`TestResultsHost` with results tag `GIT_TESTS_TAG` (-1), the Tests panel's
own views in that look, which `Desktop.native_test_*` route to `op_tests`.
Its Git Output button is Tab (the overlay's other page, the output alert,
which gets a Test Results button back, `ov.tests`), and Close answers the
overlay.

## Tests run in a terminal

Every terminal pane's shell (not a run or tests pane) gets the same
environment when it starts (`TerminalPane._shell_report_env`): a plain shell
through `/usr/bin/env`, a tmux one in its session's environment
(`tmux_attach_argv`'s `env`, now for shells too). So anything that runs
pytest there reports — you, Claude, or a hook of a commit made there. The
report is `one_run`, its progress joins the pane's title, and the file is
`test-reports/term-<pid>-<ms>.jsonl` for a plain shell (deleted with the
pane) or `tmux-<session>.jsonl` for a tmux one (kept across a detach, so a
re-attached pane reads it; deleted with the session). A tmux session
created before this has no such environment until it's restarted.

The catch: the shell's rc files run after the environment is set. An rc
(or a direnv `.envrc`) that *replaces* `PYTHONPATH` rather than prepending
to it leaves `-p turbokod_pytest` in `PYTEST_ADDOPTS` with nothing to
import, and pytest stops with "Error importing plugin". Prepend
(`export PYTHONPATH=src:$PYTHONPATH`), or unset `PYTEST_ADDOPTS` there.

## Outside runs in the Tests panel

`Desktop._mirror_test_runs` shows those runs — a git-view command's hooks
and each terminal shell's — in the Tests panel (`TestPane.mirror`): each
report is copied in when its `version` changes (`_mirror_seen`, by report
file), with its path blanked so the panel never reads or deletes another
run's file. A new run (another source, or the same one starting over) opens
the panel without the focus, titled with where it runs (`Tests — running
(Claude) · 45/120`) and always as results. A finished run the panel never
showed doesn't take it over (a re-attached terminal reading its last run),
and the same run's later results don't reopen a panel the user closed.
A Ctrl+T run of the panel's own has it to itself until it ends.

This is why the transport is a file named by a variable rather than the
runner's stdout: the [pre-commit](https://pre-commit.com) framework captures
a hook's output and prints it only once the hook is done, so nothing in-band
could be live. pre-commit leaves `PYTHONPATH` and `PYTEST_ADDOPTS` alone (it
only unsets `PYTHONHOME` for Python hooks), so the plugin loads into a
pytest in a pre-commit-managed virtualenv too. A hook that runs pytest under
something that scrubs the environment (tox, nox) won't report.

## The pytest plugin

The pane copies the bundled file to `~/.cache/turbokod/pytest_plugin/`
(when it differs) and points `PYTHONPATH` at the copy, so Python's
`__pycache__` lands there and not inside the signed app bundle.

Loaded with `PYTHONPATH=<plugin dir>:$PYTHONPATH` and
`PYTEST_ADDOPTS="$PYTEST_ADDOPTS -p turbokod_pytest"` — environment only,
nothing on the command line. It does nothing unless `TEST_REPORT_URL`
is set, and **removes the variable** from `os.environ` in `pytest_configure`,
so a pytest a test spawns in a subprocess (pytester, say) loads the plugin
through the inherited `PYTEST_ADDOPTS` but doesn't write into this run's
report (nor sees the URL's credentials). A value it can't use (an unwritable
path, a malformed URL) turns reporting off; the run goes on.

- **HTTP**: events are POSTed from a daemon thread over one keep-alive
  connection (5 s timeout), so the run never waits on the network. A
  request that fails is dropped — retried once only when it went over a
  reused connection the server may have closed. At the end of the run the
  plugin waits at most 5 s for the queue to drain; a receiver that hangs
  costs that, nothing more.

- One test produces three reports (setup, call, teardown); the plugin folds
  them into one `result`, sent with the teardown, which always comes last.
  The worst phase wins: a passing test whose teardown fails is an `error`.
- `output` is the failure's `longreprtext` plus its captured sections
  (stdout, stderr, log).
- A collection error is a `result` with outcome `error` and the module as id.
- **pytest-xdist**: only the controller reports. It doesn't collect itself,
  so `total` comes from the first worker's
  `pytest_xdist_node_collection_finished`; results arrive through the usual
  hooks. Workers have `workerinput` and skip registration (they never see the
  variable anyway). xdist's `[gwN] platform -- Python …` header line is
  dropped from the output.

If the plugin directory isn't there (a frontend running away from its
resources), the pane still sets `TEST_REPORT_URL` but doesn't touch
`PYTHONPATH` / `PYTEST_ADDOPTS`, so pytest isn't asked to load a plugin it
can't import.

## Tests

`tests/test_test_report.mojo` covers the reader (partial lines, garbage,
re-attach), the view (progress row, failure rows, link clicks) and the pane's
plumbing end to end with a `/bin/sh` "runner" that writes to the file.
