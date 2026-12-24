#!/usr/bin/env bash
# The iOS app against a scratch Mac on this one (`make ios-e2e`): start
# app/ios/e2e/host.py (sshd on 127.0.0.1:2222, `tk --remote`, a headless
# TurboKod, tmux — all under tmp/ios_e2e), run the XCTest in the simulator
# named by $1, stop both. Renders of the terminal and code views land in
# tmp/ios_e2e/shots/. ONLY=<Class>/<testName> runs just that test.
set -euo pipefail
cd "$(dirname "$0")/.."
sim="${1:-iPhone 17 Pro}"
state="$(pwd)/tmp/ios_e2e"
mkdir -p "$state/shots"
rm -f "$state/env.sh" "$state/stop"
E2E_SECONDS=300 python3 app/ios/e2e/host.py > "$state/host.log" 2>&1 &
host=$!
stop() {
  touch "$state/stop"
  wait "$host" 2>/dev/null || true
  xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
}
trap stop EXIT
for _ in $(seq 1 60); do
  [ -f "$state/env.sh" ] && break
  kill -0 "$host" 2>/dev/null || { cat "$state/host.log"; exit 1; }
  sleep 0.5
done
# shellcheck disable=SC1091
source "$state/env.sh"
cd app/ios
status=0
only=()
[ -n "${ONLY:-}" ] && only=("-only-testing:TurboKodRemoteTests/$ONLY")
xcodebuild test -project TurboKodRemote.xcodeproj -scheme TurboKodRemote \
  -destination "platform=iOS Simulator,name=$sim" \
  -derivedDataPath build -clonedSourcePackagesDirPath build/packages \
  ${only[@]+"${only[@]}"} > "$state/test.log" 2>&1 || status=$?
grep -E "error:|Test Case|never saw|Fatal" "$state/test.log" || true
for f in $(sed -n 's/^SNAPSHOT //p' "$state/test.log"); do cp "$f" "$state/shots/"; done
if [ "$status" -ne 0 ]; then
  echo "==> ios-e2e: FAILED (xcodebuild exit $status); full log in $state/test.log" >&2
  exit 1
fi
# Without the scratch Mac its tests skip, which xcodebuild calls a success.
if [ -z "${ONLY:-}" ] && ! grep -q "Test Case.*testAgainstScratchMac.*passed" "$state/test.log"; then
  echo "==> ios-e2e: FAILED (the scratch Mac's tests didn't run); full log in $state/test.log" >&2
  exit 1
fi
echo "==> ios-e2e: OK"
