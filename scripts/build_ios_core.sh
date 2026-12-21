#!/usr/bin/env bash
# Build the editor core for the iOS app (app/ios/core, docs/remote.md): the
# Mojo `Editor` compiled for iOS (ios_core.mojo), libonig for its grammars,
# and the C stand-ins for what the Mac gets from the Rust shim
# (ios_shim.c), one static library per platform in an xcframework. Also
# stages the grammars the app bundles.
#
#   scripts/build_ios_core.sh   # no-op when nothing it builds from changed
#
# Output: .build/ios-core/TurboKodCore.xcframework and
# .build/ios-core/resources/src/turbokod/grammars.
set -euo pipefail

cd "$(dirname "$0")/.."
root="$(pwd)"
out="$root/.build/ios-core"
onig_version=6.9.10
onig_src="$root/.build/onig-src/onig-$onig_version"
min_ios=17.0

# Rebuild when any input is newer than the xcframework.
xcframework="$out/TurboKodCore.xcframework"
if [ -d "$xcframework" ] && [ -z "$(find src/turbokod app/ios/core pixi.lock scripts/build_ios_core.sh \
    -newer "$xcframework/Info.plist" -type f 2>/dev/null | head -1)" ]; then
  exit 0
fi
echo "[ios-core] building" >&2
mkdir -p "$out"

# libonig, once per version.
if [ ! -d "$onig_src" ]; then
  mkdir -p "$root/.build/onig-src"
  curl -fsSL "https://github.com/kkos/oniguruma/releases/download/v$onig_version/onig-$onig_version.tar.gz" \
    | tar -xz -C "$root/.build/onig-src"
fi

build_platform() {  # <name> <sdk> <mojo triple> <clang target>
  local name=$1 sdk=$2 triple=$3 target=$4
  local dir="$out/$name"
  mkdir -p "$dir"
  if [ ! -f "$dir/onig/libonig.a" ]; then
    cmake -S "$onig_src" -B "$dir/onig-build" -DCMAKE_SYSTEM_NAME=iOS \
      -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=$min_ios -DBUILD_SHARED_LIBS=OFF \
      -DCMAKE_BUILD_TYPE=Release -DINSTALL_DOCUMENTATION=OFF -DBUILD_TEST=OFF \
      -DCMAKE_INSTALL_PREFIX="$dir/onig" -DCMAKE_INSTALL_LIBDIR=. > "$dir/onig.log" 2>&1
    cmake --build "$dir/onig-build" --target install -j 4 >> "$dir/onig.log" 2>&1
  fi
  pixi run mojo build -I src --target-triple "$triple" --emit object \
    -o "$dir/core.o" app/ios/core/ios_core.mojo
  xcrun -sdk "$sdk" clang -target "$target" -O2 -c app/ios/core/ios_shim.c -o "$dir/shim.o"
  rm -f "$dir/libTurboKodCore.a"
  libtool -static -o "$dir/libTurboKodCore.a" "$dir/core.o" "$dir/shim.o" "$dir/onig/libonig.a" 2>/dev/null
}

build_platform ios iphoneos "arm64-apple-ios$min_ios" "arm64-apple-ios$min_ios"
build_platform ios-sim iphonesimulator "arm64-apple-ios$min_ios-simulator" "arm64-apple-ios$min_ios-simulator"

mkdir -p "$out/include"
cp app/ios/core/TurboKodCore.h "$out/include/"
rm -rf "$xcframework"
xcodebuild -create-xcframework \
  -library "$out/ios/libTurboKodCore.a" -headers "$out/include" \
  -library "$out/ios-sim/libTurboKodCore.a" -headers "$out/include" \
  -output "$xcframework" > /dev/null

# The grammars, where the core looks for them: relative to the working
# directory, which the app sets to its resources.
rm -rf "$out/resources"
mkdir -p "$out/resources/src/turbokod"
cp -R src/turbokod/grammars "$out/resources/src/turbokod/"
