#!/usr/bin/env bash
set -euo pipefail
recipe=$(cd "$(dirname "$0")" && pwd)
archive=${1:?Usage: build.sh ARCHIVE [IMAGE]}
image=${2:-graftty-runner:local}
case "$archive" in
    *-x86_64.tar.gz) platform=linux/amd64 ;;
    *-aarch64.tar.gz) platform=linux/arm64 ;;
    *) echo 'Archive name must include its supported architecture' >&2; exit 64 ;;
esac
[[ -f $archive ]] || { echo "Missing Linux archive: $archive" >&2; exit 66; }
context=$(mktemp -d)
trap 'rm -rf -- "$context"' EXIT
# Never send a checkout, home directory, or credentials to the image builder.
cp "$recipe/Dockerfile" "$recipe/install-packages.sh" "$recipe/supervisor.py" "$context/"
cp "$archive" "$context/graftty-linux.tar.gz"
options=(--platform "$platform" --tag "$image")
# Releases reuse unchanged layers from the previous image, so upgrades do not
# download them again. A missing cache image only makes the build slower.
if [[ -n ${GRAFTTY_RUNNER_CACHE_IMAGE:-} ]]; then
    options+=(--cache-from "type=registry,ref=$GRAFTTY_RUNNER_CACHE_IMAGE" --build-arg BUILDKIT_INLINE_CACHE=1
              --build-arg "PACKAGES_WEEK=${GRAFTTY_RUNNER_PACKAGES_WEEK:-$(date -u +%G-%V)}")
fi
docker build "${options[@]}" "$context"
