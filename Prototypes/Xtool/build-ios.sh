#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 DARWIN_SDK_DIRECTORY XTOOL_APPIMAGE" >&2
    exit 64
fi

root="$(cd "$(dirname "$0")/../.." && pwd)"
sdk="$(cd "$1" && pwd)"
xtool="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
if [[ ! -f "$sdk/darwin-sdk-version.txt" || ! -x "$xtool" ]]; then
    echo "Provide an installed Darwin SDK and an executable xtool AppImage." >&2
    exit 1
fi
project="$root/Prototypes/Xtool/GrafttyMobile.xcodeproj"
if [[ ! -f "$project/project.pbxproj" ]]; then
    echo "Generate the xtool project with XcodeGen. See Prototypes/Xtool/README.md." >&2
    exit 1
fi
if [[ ! -f "$root/.deps/ghostty.key" ||
      ! -f "$root/.deps/GhosttyKit.xcframework/ios-arm64/libghostty.a" ||
      ! -f "$root/.deps/Tailcat.xcframework/ios-arm64/libTailcat.a" ]]; then
    echo "Install the matching GhosttyKit and Tailcat artifacts. See Prototypes/Xtool/README.md." >&2
    exit 1
fi

"$root/scripts/deps" prepare ssh

# xtool seeds its SwiftPM workspace from the Xcode project's lockfile.
lock_dir="$project/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$lock_dir"
cp "$root/Package.resolved" "$lock_dir/Package.resolved"

exec docker run --rm --init \
    --mount "type=bind,src=$root,dst=/workspace" \
    --mount "type=bind,src=$sdk,dst=/root/.config/xtool/darwin.xtoolsdk,readonly" \
    --mount "type=bind,src=$xtool,dst=/usr/local/bin/xtool,readonly" \
    --workdir /workspace/Prototypes/Xtool \
    --env APPIMAGE_EXTRACT_AND_RUN=1 --env GRAFTTY_DARWIN_CROSS_BUILD=1 \
    graftty-xtool bash -eu -o pipefail -c '
        xtool dev build --scheme GrafttyMobile --triple arm64-apple-ios
        file xtool/GrafttyMobile.app/GrafttyMobile | grep -F "Mach-O 64-bit arm64 executable"
    '
