#!/usr/bin/env bash
# Called only after an exact Actions cache restore. Don't let a partial tar
# leave key files in .deps that would fool the source-build fallback.
set -euo pipefail
driver="$(dirname "$0")/../deps"
stage="$(mktemp -d .native-restore.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
tar -xf "$1" -C "$stage"

test -s "$stage/GhosttyKit.xcframework/Info.plist"
test -s "$stage/Tailcat.xcframework/Info.plist"
for slice in macos-arm64_x86_64 ios-arm64 ios-arm64_x86_64-simulator; do
  test -s "$stage/GhosttyKit.xcframework/$slice/libghostty.a"
  test -s "$stage/Tailcat.xcframework/$slice/libTailcat.a"
done
test -s "$stage/swift-nio-ssh/Package.swift"
test -s "$stage/zmx/zmx"
test -x "$stage/zmx/zmx"
for component in ghostty zmx ssh; do
  key="$("$driver" key "$component")"
  if [[ "$component" == ghostty ]]; then key="$key ios,macos"; fi
  test "$(cat "$stage/$component.key")" = "$key"
done
# Tailcat's key includes the producer's Xcode version, not the consumer's.
grep -Eq '^[0-9a-f]{64} ios,macos$' "$stage/tailcat.key"
test ! -e .deps
mv "$stage" .deps
