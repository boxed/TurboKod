#!/usr/bin/env bash
# Build + run the Swift front-end (owns the macOS UI) over the Mojo logic
# shared-lib. Swift renders the cell grid (Core Text), owns the run loop /
# windows / menus / resize; Mojo (libturbokod.dylib) is the Desktop model.
#
#   ./run_swift.sh                       # restore session
#   ./run_swift.sh /path/to/project      # open a project
#   TK_CAPTURE=/tmp/shot.png ./run_swift.sh src/turbokod/cell.mojo   # headless render
set -uo pipefail
cd "$(dirname "$0")"
root="$(pwd)"

. scripts/lib.sh
env_prefix="$(resolve_env_prefix)"

shim_lib="$SHIM_LIB"
dylib=".build/libturbokod.dylib"
swift_binary=".build/turbokod_swift"
tk_tui=".build/tk_tui"
mkdir -p .build

ensure_shim run_swift || exit 1
ensure_relay run_swift || exit 1

# Build the Mojo logic shared-lib when any Mojo source changed, or the
# toolchain did (a Mojo bump rewrites ``pixi.lock``; without it the stale
# dylib from the old compiler would be reused).
if [ ! -f "$dylib" ] || find src "$shim_lib" pixi.lock -newer "$dylib" -print -quit 2>/dev/null | grep -q .; then
  echo "[run_swift] building Mojo shared-lib -> $dylib" >&2
  if ! pixi run mojo build --emit shared-lib -I src \
      -Xlinker "-L${env_prefix}/lib" -Xlinker "-lonig" \
      -Xlinker "$shim_lib" ${SHIM_SYS_LINK[@]+"${SHIM_SYS_LINK[@]}"} \
      -o "$dylib" src/turbokod/native_api.mojo; then
    echo "[run_swift] Mojo shared-lib build failed" >&2
    exit 1
  fi
fi

# (Re-)stamp the install_name to ``@rpath/libturbokod.dylib`` so the
# Swift binary loads it via rpath rather than baking in an absolute or
# CWD-relative path. Checked every invocation so an interrupted earlier
# build (which may have left the install_name as Mojo's default
# ``.build/libturbokod.dylib``) self-heals on the next run. Without this,
# ``open`` / Dock launches crash at dyld with ``Library not loaded``
# because the CWD-relative path doesn't resolve. Stamp only when needed:
# install_name_tool rewrites the file even for a no-op id change, and the
# fresh mtime would re-trigger the Swift build below on every launch.
if ! otool -D "$dylib" 2>/dev/null | grep -q "^@rpath/libturbokod.dylib$"; then
  install_name_tool -id "@rpath/libturbokod.dylib" "$dylib" 2>/dev/null
fi

# The Claude chat's model and SwiftUI views (app/chat, the iOS app's too), as
# a module: ``TurboKod.swift`` has top-level code, which only a file compiled
# by itself may have.
chat_lib=".build/chat/libTurboKodChat.a"
if [ ! -f "$chat_lib" ] || find app/chat -newer "$chat_lib" -print -quit | grep -q .; then
  echo "[run_swift] building chat module -> $chat_lib" >&2
  mkdir -p .build/chat
  if ! swiftc -O -swift-version 5 -parse-as-library -emit-library -static -emit-module \
      -module-name TurboKodChat -emit-module-path .build/chat/TurboKodChat.swiftmodule \
      -o "$chat_lib" app/chat/*.swift; then
    echo "[run_swift] chat module build failed" >&2
    exit 1
  fi
fi

# Build the Swift binary against the dylib + frameworks. Two rpaths:
#   * ``@executable_path/../Frameworks`` — the .app bundle's Frameworks dir,
#     where the dylib gets copied during bundle assembly below. Makes the
#     bundle relocatable (Dock launches, moved .app, etc.).
#   * ``${env_prefix}/lib`` — pixi env, where the Mojo runtime + libonig
#     live. These aren't bundle-relocatable so we keep the absolute rpath.
if [ ! -f "$swift_binary" ] || [ app/swift/TurboKod.swift -nt "$swift_binary" ] \
   || [ app/swift/turbokod.h -nt "$swift_binary" ] || [ "$dylib" -nt "$swift_binary" ] \
   || [ "$chat_lib" -nt "$swift_binary" ]; then
  echo "[run_swift] building Swift binary -> $swift_binary" >&2
  # -O: the host hashes and draws whole frames of cells; unoptimized, its
  # generic and bounds-checked loops are several times slower.
  if ! swiftc -O app/swift/TurboKod.swift \
      -import-objc-header app/swift/turbokod.h \
      -L .build -lturbokod \
      -I .build/chat -L .build/chat -lTurboKodChat \
      -framework AppKit -framework CoreText -framework CoreGraphics -framework Foundation \
      -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
      -Xlinker -rpath -Xlinker "${env_prefix}/lib" \
      -o "$swift_binary"; then
    echo "[run_swift] Swift build failed" >&2
    exit 1
  fi
fi

# Build the terminal-frontend binary (tk-tui). Unlike examples/desktop.mojo
# (which ``run.sh`` compiles with the whole core baked in, ~4.6 MB), this links
# the dylib and reaches the Desktop only through its C ABI — so it stays tiny
# (~170 KB) and shares the one bundled libturbokod.dylib instead of duplicating
# the core. Rebuild when its source, any src Mojo, or the dylib (its ABI) moved.
#   * ``-L .build -lturbokod`` links against the dylib (install_name is
#     ``@rpath/libturbokod.dylib``, stamped above), resolved at runtime by ...
#   * ``-rpath @executable_path/../Frameworks`` — tk-tui lives in Contents/MacOS,
#     the dylib in Contents/Frameworks. (``mojo build`` already bakes the
#     ``${env_prefix}/lib`` rpath for the Mojo runtime + libonig the dylib pulls
#     in at load, so we must NOT add it again — that would warn "duplicate
#     -rpath". tk-tui itself never calls libonig, so no ``-lonig`` here.)
if [ ! -f "$tk_tui" ] || [ app/tui/main.mojo -nt "$tk_tui" ] \
   || [ "$dylib" -nt "$tk_tui" ] \
   || find src -name '*.mojo' -newer "$tk_tui" -print -quit 2>/dev/null | grep -q .; then
  echo "[run_swift] building tk-tui binary -> $tk_tui" >&2
  if ! pixi run mojo build -I src \
      -Xlinker "-L${env_prefix}/lib" \
      -Xlinker "-L.build" -Xlinker "-lturbokod" \
      -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
      -o "$tk_tui" app/tui/main.mojo; then
    echo "[run_swift] tk-tui build failed" >&2
    exit 1
  fi
fi

# Assemble TurboKod.app so macOS shows the proper name + icon, and bundle the
# resources the Mojo side loads via relative paths (src/turbokod/grammars,
# src/turbokod/data). The app chdir's to Resources/ on launch, so these
# resolve regardless of where it's launched from (Dock, moved .app, no repo).
app_dir=".build/TurboKod.app"; contents="$app_dir/Contents"
resources="$contents/Resources"
frameworks="$contents/Frameworks"
rm -rf "$resources/src"
mkdir -p "$contents/MacOS" "$frameworks" "$resources/src/turbokod"
cp app/macos/TurboKod-Info.plist "$contents/Info.plist"
cp app/macos/icon.icns "$resources/icon.icns"
cp "$swift_binary" "$contents/MacOS/TurboKod"
# The terminal frontend, launched by the ``tk`` CLI helper (and over SSH).
# It rpath-loads the same Contents/Frameworks/libturbokod.dylib as the Swift host.
cp "$tk_tui" "$contents/MacOS/tk-tui"
# Replaced, not written over: a chat's relay may be running from it. And
# only when it changed: a running relay execs a replaced program once its
# chat is idle, ending that chat's Claude (docs/claude-relay.md).
relay_bundled=".build/tk-claude.bundled"
relay_new=0
if [ ! -f "$contents/MacOS/tk-claude" ] || ! cmp -s "$RELAY_BIN" "$relay_bundled"; then
  rm -f "$contents/MacOS/tk-claude"
  cp "$RELAY_BIN" "$contents/MacOS/tk-claude"
  cp "$RELAY_BIN" "$relay_bundled"
  relay_new=1
fi
# Embed the Mojo dylib so the .app is self-contained for it. The Swift
# binary's rpath ``@executable_path/../Frameworks`` resolves to this
# location regardless of where the .app is launched from.
cp "$dylib" "$frameworks/libturbokod.dylib"
cp -R src/turbokod/grammars "$resources/src/turbokod/grammars"
cp -R src/turbokod/data     "$resources/src/turbokod/data"
cp app/assets/TurboKodVGA16x32.ttf "$resources/TurboKodVGA16x32.ttf"

# Ad-hoc re-sign the assembled bundle, innermost first. The executable and
# dylib can land here with a signature that no longer matches (a stale
# linker signature, or one invalidated by install_name_tool), and arm64
# macOS SIGKILLs (``Killed: 9``) any binary whose signature doesn't
# validate — the launch dies before main() with no output. Re-signing on
# every assembly is cheap (<100 ms) and makes the bundle always runnable.
codesign --force --sign - "$frameworks/libturbokod.dylib" 2>/dev/null
codesign --force --sign - "$contents/MacOS/tk-tui" 2>/dev/null
[ "$relay_new" = 1 ] && codesign --force --sign - "$contents/MacOS/tk-claude" 2>/dev/null
codesign --force --sign - "$app_dir" 2>/dev/null

# ``TURBOKOD_BUILD_ONLY=1`` skips the launch — used by ``make app`` so
# the bundle gets refreshed without forcing an interactive launch.
# Relaunching the .app via Dock then picks up the fresh dylib (see
# docs/app-bundle.md "Gotcha: relaunching the .app skips the bundle sync").
if [ -n "${TURBOKOD_BUILD_ONLY:-}" ]; then
  echo "[run_swift] built $contents/MacOS/TurboKod (TURBOKOD_BUILD_ONLY=1; not launching)" >&2
  exit 0
fi
exec "$contents/MacOS/TurboKod" "$@"
