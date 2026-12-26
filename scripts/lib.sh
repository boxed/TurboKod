# Shared helpers for the build scripts (run.sh, run_swift.sh, scripts/*.sh).
# Source it from the repo root: ``. scripts/lib.sh``.

# Print the pixi env prefix. ``pixi info`` is the supported way to ask for
# it; fall back to the conventional location so this still works in CI /
# headless setups that pre-populate ``.pixi``.
resolve_env_prefix() {
  local prefix
  prefix="$(pixi info --json 2>/dev/null \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["environments_info"][0]["prefix"])' \
    2>/dev/null)"
  if [ -z "${prefix:-}" ]; then
    prefix="$(pwd)/.pixi/envs/default"
  fi
  printf '%s\n' "$prefix"
}

# The Rust shim staticlib every Mojo build links (pty spawn / non-blocking
# I/O / child registry / listdir / debug-log open / libonig handle registry,
# plus libghostty-vt and its C glue — see app/turbokod-shim/build.rs).
SHIM_CRATE="app/turbokod-shim"
SHIM_LIB="$SHIM_CRATE/target/release/libturbokod_shim.a"

# System libraries the shim needs at final link. A Rust staticlib doesn't carry
# its ``#[link]`` directives into the consumer's link, so every Mojo link line
# that takes ``$SHIM_LIB`` also expands this: ``"${SHIM_SYS_LINK[@]}"``.
# CoreFoundation backs the locale-aware Sort Lines collator.
SHIM_SYS_LINK=()
if [ "$(uname -s)" = "Darwin" ]; then
  SHIM_SYS_LINK=(-Xlinker -framework -Xlinker CoreFoundation)
fi

# libghostty-vt, built by scripts/build_ghostty.sh and bundled into the shim
# by its build.rs (the terminal emulator behind the shell / test panes).
GHOSTTY_LIB=".build/ghostty/lib/libghostty-vt.a"

# Rebuild the shim when any of its sources (or libghostty-vt) is newer than
# the staticlib. Cargo would detect this on its own; the explicit check keeps
# a no-op run free of cargo's startup cost and lets us say what's being built.
# ``$1`` is the log tag (``run.sh`` / ``run_swift``). Returns non-zero on
# failure.
ensure_shim() {
  if ! scripts/build_ghostty.sh; then
    echo "[$1] libghostty-vt build failed" >&2
    return 1
  fi
  if [ -f "$SHIM_LIB" ] && [ ! "$GHOSTTY_LIB" -nt "$SHIM_LIB" ] \
      && ! find "$SHIM_CRATE/src" "$SHIM_CRATE/Cargo.toml" "$SHIM_CRATE/build.rs" \
      -newer "$SHIM_LIB" -print -quit 2>/dev/null | grep -q .; then
    return 0
  fi
  echo "[$1] building rust shim -> $SHIM_LIB" >&2
  if ! ( cd "$SHIM_CRATE" && cargo build --release ); then
    echo "[$1] rust shim build failed" >&2
    return 1
  fi
}

# The relay that runs Claude for the chat panes (docs/claude-relay.md): a
# program of its own, started by the app, so nothing links it.
RELAY_CRATE="app/claude-relay"
RELAY_BIN="$RELAY_CRATE/target/release/tk-claude"
ensure_relay() {
  if [ -f "$RELAY_BIN" ] \
      && ! find "$RELAY_CRATE/src" "$RELAY_CRATE/Cargo.toml" "$RELAY_CRATE/Cargo.lock" \
      -newer "$RELAY_BIN" -print -quit 2>/dev/null | grep -q .; then
    return 0
  fi
  echo "[$1] building the Claude relay -> $RELAY_BIN" >&2
  if ! ( cd "$RELAY_CRATE" && cargo build --release ); then
    echo "[$1] Claude relay build failed" >&2
    return 1
  fi
  # cargo leaves an up-to-date binary's date alone.
  touch "$RELAY_BIN"
}

# The cached binary ``run.sh`` builds for entry point ``$1`` (an absolute
# path): basename + short hash of the path, so two files with the same
# basename in different dirs don't clobber each other's binary.
entry_bin() {
  local hash
  hash="$(printf '%s' "$1" | shasum -a 256 | cut -c1-8)"
  printf '.build/%s_%s\n' "$(basename -- "$1" .mojo)" "$hash"
}

# Build one Mojo entry point with ``run.sh``, logging to ``$2/<name>$3``;
# on failure print the log tail and return non-zero. Used by the parallel
# builders in check_all.sh and run_tests.sh.
build_entry_logged() {
  local f="$1" logdir="$2" suffix="$3"
  local log
  log="$logdir/$(basename "$f" .mojo)$suffix"
  mkdir -p "$logdir"
  local start=$SECONDS
  # macOS ``time -l`` reports the compiler's peak RSS, which is what decides
  # how many builds fit in memory at once (see ``schedule_builds.py``).
  local timer=()
  if [ "$(uname -s)" = "Darwin" ]; then
    timer=(/usr/bin/time -l -o "$log.time")
  fi
  if ! TURBOKOD_BUILD_ONLY=1 ${timer[@]+"${timer[@]}"} ./run.sh "$f" > "$log" 2>&1; then
    echo "BUILD FAILED: $f" >&2
    tail -30 "$log" >&2
    return 1
  fi
  # Wall seconds, for spotting the entry points that dominate a build.
  echo "$(( SECONDS - start ))" > "$log.secs"
  # Peak MB, kept from the last run that compiled (a cached no-op says
  # nothing about what the next real build will need).
  if grep -q '^\[run.sh\] building' "$log" && [ -f "$log.time" ]; then
    awk '/maximum resident set size/ {print int($1 / 1048576)}' "$log.time" \
      > "$log.mb"
  fi
  rm -f "$log.time"
}
