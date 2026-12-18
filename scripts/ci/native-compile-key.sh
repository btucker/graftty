#!/usr/bin/env bash
# Build inputs only. The pinned Xcode path and packaging live in the driver.
# Changes to the zmx checks, previous release, or Ghostty license scan still
# invalidate the verified key and require both gates on this exact payload.
set -euo pipefail
# Keep all binary inputs, including Ghostty support sources. Its probes
# and the dependency overview affect only the verified archive key.
digest=$(git ls-tree -r HEAD -- scripts/ci/build-native-deps.sh scripts/deps deps \
    scripts/build-tailcat-framework Prototypes/Tailcat/UPSTREAM_COMMIT \
    scripts/zmx/build.sh scripts/zmx/UPSTREAM_COMMIT scripts/zmx/GRAFTTY_REVISION \
    scripts/zmx/graftty.patch scripts/zmx/paging.patch |
    awk -F '\t' '$2 != "deps/README.md" && index($2, "deps/ghostty/tests/") != 1' |
    shasum -a 256 | cut -d ' ' -f 1)
echo "key=native-compile-v1-ARM64-$digest"
