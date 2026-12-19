#!/bin/sh
# Check the native app's APNs pushes (ClaudePush, the last declaration in
# app/swift/TurboKod.swift) without sending any: it's cut out, compiled with
# scripts/claude_push_check.swift, and its requests are caught.
set -e
cd "$(dirname "$0")/.."
work=tmp/claude_push_check
rm -rf "$work"
mkdir -p "$work/home"
{ printf 'import CryptoKit\nimport Foundation\nimport SystemConfiguration\n'
  sed -n '/^final class ClaudePush/,$p' app/swift/TurboKod.swift; } > "$work/claude_push.swift"
cp scripts/claude_push_check.swift "$work/main.swift"
swiftc -O "$work/main.swift" "$work/claude_push.swift" -framework SystemConfiguration -o "$work/check"
"$work/check" "$PWD/$work/home"
