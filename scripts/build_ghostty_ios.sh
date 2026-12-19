#!/usr/bin/env bash
# Build libghostty-vt for the iOS app (app/ios, docs/remote.md): the same
# pinned Ghostty commit as scripts/build_ghostty.sh, cross-compiled by zig for
# the device and the simulator and wrapped in an xcframework the Xcode project
# links. The phone's terminal then runs the Mac's emulator, through the same
# flat C ABI (app/turbokod-shim/src/tk_vt.c, compiled into the app).
#
#   scripts/build_ghostty_ios.sh      # no-op when the pinned build is present
#
# Output: .build/ghostty-ios/GhosttyVt.xcframework (+ include/ for the
# headers). A cold build is ~3 minutes; it reruns only when the pin changes.
set -euo pipefail

cd "$(dirname "$0")/.."
root="$(pwd)"
commit="$(sed -n 's/^GHOSTTY_COMMIT="\(.*\)"$/\1/p' scripts/build_ghostty.sh)"
src="$root/.build/ghostty-src"
out="$root/.build/ghostty-ios"
stamp="$out/.commit"

if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$commit" ] \
    && [ -d "$out/GhosttyVt.xcframework" ]; then
  exit 0
fi

echo "[ghostty-ios] building libghostty-vt @ ${commit:0:12} for iOS" >&2
if [ ! -d "$src/.git" ]; then
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/ghostty-org/ghostty
fi
if [ "$(git -C "$src" rev-parse -q --verify HEAD 2>/dev/null || true)" != "$commit" ]; then
  git -C "$src" fetch -q --depth 1 origin "$commit"
  git -C "$src" checkout -q --detach FETCH_HEAD
fi

rm -rf "$out"
export ZIG_GLOBAL_CACHE_DIR="$root/.build/zig-cache/global"
export ZIG_LOCAL_CACHE_DIR="$root/.build/zig-cache/local"
for target in aarch64-ios aarch64-ios-simulator; do
  ( cd "$src" && pixi run --manifest-path "$root/pixi.toml" zig build \
      -Demit-lib-vt=true -Doptimize=ReleaseFast -Dtarget="$target" \
      -p "$out/$target" )
done
cp -R "$out/aarch64-ios/include" "$out/include"
xcodebuild -create-xcframework \
  -library "$out/aarch64-ios/lib/libghostty-vt.a" \
  -library "$out/aarch64-ios-simulator/lib/libghostty-vt.a" \
  -output "$out/GhosttyVt.xcframework" >/dev/null
echo "$commit" > "$stamp"
