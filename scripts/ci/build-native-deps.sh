#!/usr/bin/env bash
# Keep the commands that produce and verify native-archive-v1 in its cache key.
# Separate steps retain the gate timeouts and limit GH_TOKEN to the download.
set -euo pipefail

case "${1:?expected a native build step}" in
  fetch-zmx)
    tag=$(gh release list --repo btucker/graftty --exclude-drafts --limit 1 --json tagName --jq '.[0].tagName')
    test -n "$tag"
    echo "Checking compatibility with Graftty $tag"
    gh release download "$tag" --repo btucker/graftty --pattern 'Graftty-*.zip' --output "$RUNNER_TEMP/previous-graftty.zip"
    unzip -p "$RUNNER_TEMP/previous-graftty.zip" 'Graftty.app/Contents/Helpers/zmx' > "$RUNNER_TEMP/previous-zmx"
    chmod +x "$RUNNER_TEMP/previous-zmx"
    ;;
  build) scripts/deps prepare all --platforms macos,ios ;;
  test-ghostty) scripts/deps test ghostty ;;
  test-zmx) scripts/zmx/verify.sh --previous "$RUNNER_TEMP/previous-zmx" ;;
  package)
    # Dereference the cache links. Tar preserves the executable bits.
    tar -chf "$RUNNER_TEMP/native-deps.tar" -C .deps .
    ;;
  *) echo "Unknown native build step: $1" >&2; exit 64 ;;
esac
