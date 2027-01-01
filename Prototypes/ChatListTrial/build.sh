#!/bin/bash
# Builds the trial without SwiftPM or Xcode projects: build.sh mac|simulator|device OUT
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; platform="$1"; out="$2"; app="$out/ChatListTrial.app"
mkdir -p "$app"
case "$platform" in
  mac) sdk=macosx; target=arm64-apple-macos15.0 ;;
  simulator) sdk=iphonesimulator; target=arm64-apple-ios18.0-simulator ;;
  device) sdk=iphoneos; target=arm64-apple-ios18.0 ;;
esac
binary="$app/ChatListTrial"
[ "$platform" = mac ] && { mkdir -p "$app/Contents/MacOS"; binary="$app/Contents/MacOS/ChatListTrial"; }
xcrun --sdk "$sdk" swiftc -O -wmo -swift-version 5 -parse-as-library -target "$target" -o "$binary" "$here"/Sources/*.swift
if [ "$platform" != mac ]; then
  cp "$here/Info.plist" "$app/Info.plist"
fi
