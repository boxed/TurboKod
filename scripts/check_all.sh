#!/usr/bin/env bash
# Full pre-commit sweep: build EVERY entry point in the repo, run every test
# suite, and fail on a single compiler warning.
#
# Why this exists: Mojo only reports warnings for files in the *current*
# build's import graph, so no single build sees all of them. `make` builds two
# entry points (the dylib and examples/desktop.mojo) and `scripts/run_tests.sh`
# builds the test suites — which between them still leave `bench/*.mojo` and
# most of `examples/*.mojo` compiled by nothing at all. Warnings rotted there
# unnoticed until a toolchain bump surfaced them.
#
# Usage:
#   scripts/check_all.sh          # everything
#   scripts/check_all.sh --quick  # skip running the test suites (build only)
set -uo pipefail

self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")/.."

# Internal: build one entry point; scripts/schedule_builds.py runs
# ``$self --build-one <entry>`` per entry point (as in run_tests.sh).
. scripts/lib.sh
if [ "${1:-}" = "--build-one" ]; then
  build_entry_logged "$2" .build/entry-logs .log
  exit $?
fi

quick=0
[ "${1:-}" = "--quick" ] && quick=1

JOBS="${JOBS:-4}"
log_dir=".build/entry-logs"
# Fresh logs for the warning gate, but keep the ``.secs`` / ``.mb`` records
# the build scheduler learns from.
mkdir -p "$log_dir"
rm -f "$log_dir"/*.log
fail=0

# --- 1. every standalone entry point -------------------------------------
# examples/ and bench/ are the ones no other target compiles.
entries=(examples/*.mojo bench/*.mojo)
# The shim (and libghostty-vt under it) once, serially: every parallel
# ``run.sh`` below would otherwise race to build it from a cold checkout.
ensure_shim "$(basename "$0")" || exit 1
ensure_relay "$(basename "$0")" || exit 1
echo "==> building ${#entries[@]} entry point(s) with -j$JOBS"
printf '%s\n' "${entries[@]}" \
  | python3 scripts/schedule_builds.py "$log_dir" .log "$JOBS" \
      "${BUILD_MEM_MB:-0}" -- "$self" --build-one \
  || fail=1

# --- 2. native macOS path (dylib + Swift + tk-tui) -----------------------
# native_api.mojo is compiled ONLY here, so its warnings appear nowhere else.
echo "==> building native macOS frontend"
if ! TURBOKOD_BUILD_ONLY=1 ./run_swift.sh > "$log_dir/_swift.log" 2>&1; then
  echo "BUILD FAILED: native macOS frontend" >&2
  tail -30 "$log_dir/_swift.log" >&2
  fail=1
fi

# --- 3. test suites ------------------------------------------------------
# run_tests.sh gates warnings for its own build logs and runs the tests.
if [ "$quick" -eq 0 ]; then
  echo "==> building + running test suites"
  scripts/run_tests.sh || fail=1
fi

# --- 4. LSP spec-coverage gate -------------------------------------------
# Pure Python + a vendored metaModel, so it costs milliseconds. Fails when a
# method stops being implemented, loses its scenario fixture, or the spec
# gains one the baseline hasn't triaged. See docs/lsp-conformance.md.
echo "==> auditing LSP spec coverage"
python3 scripts/lsp_spec_coverage.py --check || fail=1

# --- 4a. the Claude relay ------------------------------------------------
echo "==> testing the Claude relay"
( cd app/claude-relay && cargo test --release --quiet ) > "$log_dir/_relay.log" 2>&1 \
  && scripts/claude_relay_check.py >> "$log_dir/_relay.log" 2>&1 \
  || { tail -30 "$log_dir/_relay.log" >&2; fail=1; }

echo "==> checking the native chat box's keys"
scripts/chat_keys_check.sh > "$log_dir/_chat_keys.log" 2>&1 || { tail -30 "$log_dir/_chat_keys.log" >&2; fail=1; }

# --- 4b. big structs destroy out of line ---------------------------------
# An inlined destructor is copied into every cleanup path of every function
# holding the struct; for the big ones that was most of the build time.
echo "==> checking big structs have an out-of-line destructor"
python3 scripts/struct_deinit_check.py || fail=1

# --- 5. the warning gate -------------------------------------------------
# Hard rule (see CLAUDE.md "Keep the build warning-free"): zero, not "no new".
warnings="$(grep -h "warning:" "$log_dir"/*.log .build/test-logs/*.build.log \
  2>/dev/null | sort -u)"
if [ -n "$warnings" ]; then
  echo
  echo "==> compiler warnings (must be zero):" >&2
  printf '%s\n' "$warnings" >&2
  echo "==> $(printf '%s\n' "$warnings" | wc -l | tr -d ' ') unique warning(s)" >&2
  fail=1
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "==> check_all: OK (every entry point builds, zero warnings)"
else
  echo "==> check_all: FAILED" >&2
fi
exit "$fail"
