#!/bin/sh
# Check the keys of the native Claude chat's box on the Mac (app/chat,
# ChatTextView): key events sent to one in a window that's never shown.
set -e
cd "$(dirname "$0")/.."
work=tmp/chat_keys_check
rm -rf "$work"
mkdir -p "$work"
cp scripts/chat_keys_check.swift "$work/main.swift"
swiftc -swift-version 5 app/chat/*.swift "$work/main.swift" -o "$work/check"
"$work/check"
