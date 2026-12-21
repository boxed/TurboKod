#!/usr/bin/env bash
#
# Build the README / docs screenshots of the native macOS app:
#
#   docs/screenshots/theme-<slug>.png   one per built-in theme
#   screenshot.png                      hero: the Turbo Vision look's window,
#                                       debug session paused at a breakpoint
#                                       in a small Python project
#                                       (boxed/scientist), file tree docked
#                                       right (default theme)
#   docs/screenshots/look-<look>.png    the same hero scene in the macOS-style
#                                       and Mac OS 9 looks
#   docs/screenshots/look-<look>-*.png  a dialog or two in each look, for the
#                                       homepage tabs
#
# Everything is driven through env knobs the app honors when TK_CAPTURE is
# set (see "scripted screenshot capture" in app/swift/TurboKod.swift):
#
#   TK_CAPTURE=<png>            render one frame to <png>, then quit
#   TK_THEME=<name>             theme for this process only (not persisted)
#   TK_OPEN=<abs-path>:<line>   open a file at a 1-based line
#   TK_CAPTURE_ACTIONS=a,b      menu actions to invoke before the grab
#   TK_CAPTURE_WHEN=debug-stopped   wait until the debugger is paused
#   TK_CAPTURE_DELAY=<secs>     extra settle before the grab
#
# The debugger shot debugs a small *Python* project (boxed/scientist) under
# debugpy rather than the repo's own Mojo test binary: lldb has no Mojo
# language plugin, so debugging a Mojo binary floods the Output pane with
# 'no plugin for the language "mojo"' and shows "(error) no variable
# information" for locals. debugpy gives a clean log and a fully populated
# Locals pane. The project is cloned + a venv (pytest + debugpy) built under
# .build/ on first run, then a .turbokod/ target + breakpoint + session are
# staged inside the clone and the suite is F5'd. Nothing of yours is touched.
#
# Needs a real display (Core Text + a window) — run it locally on macOS, not
# headless / over SSH / in CI, or the capture comes out blank. Needs network
# the first time (git clone + pip install); cached thereafter.
#
# Usage:
#   scripts/screenshots.sh [out-dir]      # default: docs/screenshots
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

out="${1:-docs/screenshots}"
mkdir -p "$out"
# The app chdir's to its bundle Resources dir on launch, so TK_CAPTURE
# must be absolute or the PNG lands inside (or fails to write into) the
# bundle.
case "$out" in /*) ;; *) out="$root/$out" ;; esac

# Give the app a moment to open the project / settle layout / finish the
# first highlight pass before the grab.
export TK_CAPTURE_DELAY="${TK_CAPTURE_DELAY:-1.5}"

# Build the app up front so the per-shot launches hit a warm cache.
TURBOKOD_BUILD_ONLY=1 ./run_swift.sh

# Stage the user's targets/breakpoints/session out of the way for the whole
# run and put them back no matter how we exit — the theme shots and the
# debugger shot each drop in their own deterministic session.json, so we must
# never restore the user's *real* last session (which may have, say, a
# markdown buffer open and would then pop "Install marksman LSP?" right into
# the frame). A missing original means "remove the staged file on exit".
targets="$root/.turbokod/targets.json"
breakpoints="$root/.turbokod/per_user/$(id -un)/breakpoints.json"
session="$root/.turbokod/per_user/$(id -un)/session.json"
# The repo's remembered window frame too: the theme shots open this repo, and
# would otherwise come out at whatever size your own window happens to be.
geometry="$root/.turbokod/per_user/$(id -un)/native_window.json"
mkdir -p "$(dirname "$breakpoints")"
restore() {
  for f in "$targets" "$breakpoints" "$session" "$geometry"; do
    if [ -f "$f.screenshots-bak" ]; then mv "$f.screenshots-bak" "$f"
    else rm -f "$f"; fi
  done
}
trap restore EXIT
if [ -f "$targets" ]; then cp "$targets" "$targets.screenshots-bak"; fi
if [ -f "$breakpoints" ];     then cp "$breakpoints"     "$breakpoints.screenshots-bak"; fi
if [ -f "$session" ]; then cp "$session" "$session.screenshots-bak"; fi
if [ -f "$geometry" ]; then cp "$geometry" "$geometry.screenshots-bak"; fi
printf '{"last":[0,84,1712,928]}' > "$geometry"

# ---------------------------------------------------------------- themes --
# Same scene for every theme: the project open with the editor on a meaty
# function, so the shots differ only in palette. Anchored by grep, not a
# hard-coded line, so the scene survives edits to editor.mojo.
scene_file="$root/src/turbokod/editor.mojo"
scene_line="$(grep -n -m1 'def handle_key' "$scene_file" | cut -d: -f1)"

# Stage a deterministic, all-Mojo session for the theme shots instead of
# letting ``openProject`` restore whatever the user happened to leave open.
# Every buffer here is a .mojo file from this repo, so the only language
# server involved is mojo-lsp-server (ships with the toolchain, already on
# $PATH for this pixi run — status bar reads ``LSP(mojo)::ready``) and no
# "Install <lang> LSP?" prompt can fire into the grab. editor.mojo is focused,
# maximized, and scrolled to ``scene_line``; the rest just populate the
# window-tab strip so the shot still looks like a real working session. Paths
# are session-relative to the project root.
scene_scroll=$((scene_line > 6 ? scene_line - 6 : 0))
cat > "$session" <<EOF
{
  "focused": 6,
  "z_order": [0, 1, 2, 3, 4, 5, 6],
  "windows": [
    { "path": "src/turbokod/colors.mojo",          "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "src/turbokod/cell.mojo",             "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "src/turbokod/app.mojo",              "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "src/turbokod/lsp_status_menu.mojo",  "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "examples/desktop.mojo",              "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "src/turbokod/desktop.mojo",          "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "src/turbokod/editor.mojo",           "maximized": true, "rect": [0, 0, 0, 0], "restore_rect": [3, 1, 90, 30], "cursor": [$((scene_line - 1)), 0], "scroll": [0, $scene_scroll] }
  ]
}
EOF

capture_theme() {  # <out-slug> <theme-name>
  local slug="$1" theme="$2"
  echo "[screenshots] theme '$theme' -> $out/theme-$slug.png"
  TK_THEME="$theme" \
  TK_OPEN="${scene_file}:${scene_line}" \
  TK_CAPTURE="$out/theme-$slug.png" \
    ./run_swift.sh "$root"
}

# One dark + one light example is enough for the docs — the hero shot
# already shows the default Turbo C++ 3.0. Names must match
# theme.mojo's built_in_themes().
capture_theme dracula          "Dracula"
capture_theme solarized-light  "Solarized Light"

# -------------------------------------------------------- debugger (hero) --
# Debug a small Python project under debugpy. Clone + venv are cached under
# .build/ (gitignored); both steps are keyed by existence so repeat runs are
# instant and offline.
project="$root/.build/screenshot-scientist"
venv="$project/.venv"
if [ ! -d "$project/.git" ]; then
  echo "[screenshots] cloning boxed/scientist -> $project"
  rm -rf "$project"
  git clone --depth 1 https://github.com/boxed/scientist "$project"
  # Keep the file tree clean: hide the venv + our staged config. (scientist's
  # own .gitignore already covers .pytest_cache and *.pyc.)
  printf '\n.venv\n.turbokod\n' >> "$project/.gitignore"
fi
if [ ! -x "$venv/bin/debugpy-adapter" ]; then
  echo "[screenshots] building venv (pytest + debugpy + ty) -> $venv"
  python3 -m venv "$venv"
  "$venv/bin/python" -m pip install -q --upgrade pip
  # debugpy: the adapter. pytest: the suite we debug. ty: pre-seed the Python
  # LSP so the app's debug-start "install ty into the venv" one-shot finds it
  # already present and stays silent instead of flashing into the grab.
  "$venv/bin/python" -m pip install -q pytest debugpy ty
fi

# scientist ships no setup.py/pyproject, so ``from scientist import …`` needs
# the project root on the path. debugpy inherits our env, so export it here.
export PYTHONPATH="$project"

# Stage the target + an empty breakpoint store inside the clone's .turbokod/.
# ``python`` is swapped for the venv interpreter by the app's venv detection;
# ``-m pytest`` is debugged as a module.
project_turbokod_dir="$project/.turbokod"
project_breakpoints="$project_turbokod_dir/per_user/$(id -un)/breakpoints.json"
project_session="$project_turbokod_dir/per_user/$(id -un)/session.json"
mkdir -p "$(dirname "$project_breakpoints")"
cat > "$project_turbokod_dir/targets.json" <<EOF
{
  "active": "tests (debug)",
  "targets": [
    { "name":     "tests (debug)",
      "program":  "python",
      "args":     ["-m", "pytest", "tests/test_scientist.py"],
      "cwd":      "",
      "language": "python" }
  ]
}
EOF
printf '{"breakpoints":[]}' > "$project_breakpoints"

# Breakpoint inside check_candidate, after every local is assigned: the first
# test (test_golden_path) hits it within moments of launch, so the paused
# stack + a fully populated Locals pane (a, candidate, args, kwargs,
# control_result, …) show off the debugger. Anchored by grep so the shot
# survives edits upstream.
src_file="scientist/__init__.py"
test_file="tests/test_scientist.py"
breakpoint_line="$(grep -n -m1 'if reason is not None:' "$project/$src_file" | cut -d: -f1)"

# Two cascaded, non-maximized windows so the shot shows window chrome + drop
# shadows + the desktop behind them — the test file behind, the library
# function in front with the cursor parked on the breakpoint line
# (debug:toggle_bp toggles at the cursor). Rects are cell coords; restore
# clips them to the actual workspace. Session cursor/scroll are 0-based.
cat > "$project_session" <<EOF
{
  "focused": 1,
  "z_order": [0, 1],
  "windows": [
    { "path": "$test_file",
      "rect": [3, 1, 128, 62], "maximized": false,
      "restore_rect": [3, 1, 128, 62],
      "cursor": [0, 0], "scroll": [0, 0] },
    { "path": "$src_file",
      "rect": [12, 6, 137, 68], "maximized": false,
      "restore_rect": [12, 6, 137, 68],
      "cursor": [$((breakpoint_line - 1)), 0],
      "scroll": [0, $((breakpoint_line > 6 ? breakpoint_line - 6 : 0))] }
  ]
}
EOF

# Kept for the other looks' runs: quitting saves over the session.
cp "$project_session" "$project_session.scene"

echo "[screenshots] debugger paused at $src_file:$breakpoint_line"
# The hero (screenshot.png) is the Turbo Vision look's run below. In every
# look's debugger run the tree toggle fires first (one step of the
# hidden→right→left cycle docks it on the right) so the workspace refits
# before the breakpoint + launch actions run.

# ------------------------------------------------------------- the looks --
# The look, its font and its theme are global settings, so each look gets a
# scratch HOME with a fresh config holding just those (and the welcome
# window dismissed). Fresh, not a copy of yours: Project Settings shows the
# global on-save actions, and your paths don't belong in a public shot.
# (The per-project session, targets and window frame live in the scientist
# clone, so every look shows the same scene at the same size as the hero.)
look_home() {  # <dir> <native_ui> <platinum_ui> <theme> <font> <font_size>
  local home="$1"
  rm -rf "$home"; mkdir -p "$home/.config/turbokod"
  python3 - "$home/.config/turbokod/config.json" "$2" "$3" "$4" "$5" "$6" <<'PY'
import json, sys
dst, native, platinum, theme, font, size = sys.argv[1:]
cfg = dict(native_ui=native == "1", platinum_ui=platinum == "1", theme=theme,
           font=font, font_size=int(size), welcome_done=True)
json.dump(cfg, open(dst, "w"))
PY
}

capture_look() {  # <home> <out-png> [extra env...]
  local home="$1" png="$2"; shift 2
  echo "[screenshots] $(basename "$home") -> $png"
  # Each run re-stages the scientist session: the previous run saved over it.
  cat > "$project_session" < "$project_session.scene"
  env HOME="$home" TK_CAPTURE_WINDOW=1 TK_CAPTURE="$png" "$@" \
    ./run_swift.sh "$project"
}
macos_home="$root/.build/screenshot-home-macos"
look_home "$macos_home" 1 0 "One Dark" "SF Mono" 13
printf '{"breakpoints":[]}' > "$project_breakpoints"
capture_look "$macos_home" "$out/look-macos.png" \
  TK_CAPTURE_ACTIONS="project:tree:toggle,debug:toggle_bp,debug:start_or_continue" \
  TK_CAPTURE_WHEN="debug-stopped"
capture_look "$macos_home" "$out/look-macos-settings.png" \
  TK_CAPTURE_ACTIONS="app:settings" TK_CAPTURE_TITLE="Settings"
look_home "$macos_home" 1 0 "GitHub Light" "SF Mono" 13
capture_look "$macos_home" "$out/look-macos-light.png" \
  TK_CAPTURE_ACTIONS="project:tree:toggle"

macos9_home="$root/.build/screenshot-home-macos9"
look_home "$macos9_home" 0 1 "GitHub Light" "Chicago" 0
printf '{"breakpoints":[]}' > "$project_breakpoints"
capture_look "$macos9_home" "$out/look-macos9.png" \
  TK_CAPTURE_ACTIONS="project:tree:toggle,debug:toggle_bp,debug:start_or_continue" \
  TK_CAPTURE_WHEN="debug-stopped"
capture_look "$macos9_home" "$out/look-macos9-settings.png" \
  TK_CAPTURE_ACTIONS="app:settings" TK_CAPTURE_TITLE="Settings"
capture_look "$macos9_home" "$out/look-macos9-project.png" \
  TK_CAPTURE_ACTIONS="project:settings"

# The Turbo Vision look in the app: the whole window, so the Turbo Vision
# frame shows, and dialogs in Turbo Vision-framed windows of their own.
tv_home="$root/.build/screenshot-home-tv"
look_home "$tv_home" 0 0 "Turbo C++ 3.0" "" 0
printf '{"breakpoints":[]}' > "$project_breakpoints"
capture_look "$tv_home" "$root/screenshot.png" \
  TK_CAPTURE_ACTIONS="project:tree:toggle,debug:toggle_bp,debug:start_or_continue" \
  TK_CAPTURE_WHEN="debug-stopped"
capture_look "$tv_home" "$out/look-tv-git.png" \
  TK_CAPTURE_ACTIONS="git:local_changes"
capture_look "$tv_home" "$out/look-tv-project.png" \
  TK_CAPTURE_ACTIONS="project:settings"
rm -f "$project_session.scene"

echo "[screenshots] done -> $out/ + screenshot.png"
