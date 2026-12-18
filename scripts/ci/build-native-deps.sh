#!/usr/bin/env bash
# Keep the commands that produce and verify native-archive-v1 in its cache key.
# Separate steps retain the gate timeouts and limit GH_TOKEN to release queries.
set -euo pipefail

# Ubuntu cannot inspect the macOS toolchain. Pin the builder here so changing
# Xcode invalidates the key along with any other change to this script.
export DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer

case "${1:?expected a native build step}" in
  inputs)
    # The actual release, including prereleases, determines the zmx gate.
    # Use the same tag for the download even if a release lands mid-build, but
    # key the archive on the shipped zmx input key from native-deps-record.json
    # so releases with an unchanged zmx do not invalidate native-archive-v1.
    tag=$(gh release list --repo btucker/graftty --exclude-drafts --limit 1 --json tagName --jq '.[0].tagName')
    test -n "$tag"
    prev_zmx_key=$(gh release download "$tag" --repo btucker/graftty --pattern 'native-deps-record.json' --output - 2>/dev/null \
      | python3 -c 'import json,re,sys; k=json.load(sys.stdin).get("zmx",{}).get("key",""); print(k if isinstance(k,str) and re.fullmatch(r"[0-9a-f]{64}",k) else "")' 2>/dev/null || true)
    if [[ -z "$prev_zmx_key" ]]; then
      prev_zmx_key="$tag"
    fi
    # Tree IDs cover filenames, modes and patch order as well as contents.
    # License scanning for Sources/GhosttyKit and Sources/GhosttyTerminal runs
    # in verify-specs on Linux so Swift UI edits do not invalidate native-deps.
    key=$( {
      echo "$prev_zmx_key"
      git ls-tree HEAD -- scripts/ci/build-native-deps.sh deps scripts/deps scripts/build-tailcat-framework \
        scripts/zmx scripts/test_zmx_compatibility.py Prototypes/Tailcat/UPSTREAM_COMMIT
    } | shasum -a 256 | cut -d ' ' -f 1)
    echo "key=native-archive-v1-ARM64-$key" >> "$GITHUB_OUTPUT"
    echo "tag=$tag" >> "$GITHUB_OUTPUT"
    ;;
  fetch-zmx)
    echo "Checking compatibility with Graftty $PREVIOUS_TAG"
    gh release download "$PREVIOUS_TAG" --repo btucker/graftty --pattern 'Graftty-*.zip' --output "$RUNNER_TEMP/previous-graftty.zip"
    unzip -p "$RUNNER_TEMP/previous-graftty.zip" 'Graftty.app/Contents/Helpers/zmx' > "$RUNNER_TEMP/previous-zmx"
    chmod +x "$RUNNER_TEMP/previous-zmx"
    ;;
  build)
    test "$(uname -m)" = arm64
    xcodebuild -version
    scripts/deps prepare all --platforms macos,ios
    ;;
  test-ghostty) scripts/deps test ghostty ;;
  test-zmx) scripts/zmx/verify.sh --previous "$RUNNER_TEMP/previous-zmx" ;;
  package)
    # Dereference the cache links. Tar preserves the executable bits.
    mkdir -p .ci-cache
    tar -chf .ci-cache/native-deps.tar -C .deps .
    ;;
  *) echo "Unknown native build step: $1" >&2; exit 64 ;;
esac
