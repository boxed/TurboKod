#!/usr/bin/env bash
# Type-check every Mojo entry point without generating code, and print the
# errors. `mojo doc` parses and checks function bodies but stops before
# codegen, so the whole repo takes about a minute against the half hour a
# cold `make check` costs. It's what to run first after a compiler upgrade
# (scripts/mojo_nightly.py upgrade). Errors that only appear when a generic
# is instantiated slip through; `make check` is still the gate.
#
# Usage: scripts/typecheck.sh          # exits 1 if anything fails to check
set -uo pipefail
cd "$(dirname "$0")/.."
out=.build/typecheck
rm -rf "$out"
mkdir -p "$out"
ls tests/test_*.mojo examples/*.mojo bench/*.mojo app/tui/main.mojo \
  src/turbokod/native_api.mojo \
  | xargs -P "${JOBS:-4}" -I{} sh -c \
    'n=$(echo {} | tr / _); pixi run mojo doc -I src -I tests {} -o "'"$out"'/$n.json" > "'"$out"'/$n.log" 2>&1'
errors="$(rg -N --no-filename 'error:' "$out"/*.log | rg -v 'could not generate documentation' | sort -u)"
if [ -n "$errors" ]; then
  printf '%s\n' "$errors"
  echo "==> $(printf '%s\n' "$errors" | wc -l | tr -d ' ') error(s); full logs in $out/" >&2
  exit 1
fi
echo "==> typecheck: OK"
