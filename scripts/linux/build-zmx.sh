#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
arch=${1:-$(uname -m)}
output=${2:?Usage: build-zmx.sh ARCH OUTPUT}
case "$arch" in x86_64|aarch64) ;; *) echo "Unsupported architecture: $arch" >&2; exit 64 ;; esac
expected_zig=$(tr -d '[:space:]' < "$repo/deps/zig/VERSION")
[[ $(zig version) == "$expected_zig" ]] || { echo "Zig $expected_zig is required" >&2; exit 1; }
commit=$(tr -d '[:space:]' < "$repo/scripts/zmx/UPSTREAM_COMMIT")
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo 'Invalid zmx upstream commit' >&2; exit 1; }
graftty_revision=$(tr -d '[:space:]' < "$repo/scripts/zmx/GRAFTTY_REVISION")
[[ $graftty_revision =~ ^graftty[0-9]+$ ]] || { echo 'Invalid Graftty zmx revision' >&2; exit 1; }
patches=(graftty.patch paging.patch always-run-tests.patch)
preparing=''
transient_stage=''
cleanup() {
    [[ -z $preparing ]] || rm -rf -- "$preparing"
    [[ -z $transient_stage ]] || rm -rf -- "$transient_stage"
}
trap cleanup EXIT
if [[ -n ${GRAFTTY_ZMX_CACHE_DIR:-} ]]; then
    [[ $GRAFTTY_ZMX_CACHE_DIR == /* ]] || { echo 'Zmx cache path must be absolute' >&2; exit 64; }
    fingerprint=$(python3 - "$repo" "$arch" <<'PY'
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
digest = hashlib.sha256(sys.argv[2].encode())
for name in ('linux/build-zmx.sh', '../deps/zig/VERSION', 'zmx/UPSTREAM_COMMIT', 'zmx/GRAFTTY_REVISION',
             'zmx/graftty.patch', 'zmx/paging.patch', 'zmx/always-run-tests.patch'):
    digest.update((root / 'scripts' / name).read_bytes())
print(digest.hexdigest())
PY
)
    mkdir -p "$GRAFTTY_ZMX_CACHE_DIR"
    stage="$GRAFTTY_ZMX_CACHE_DIR/$fingerprint"
    # A stable source path lets Zig reuse compiled modules. Serialize callers
    # sharing this opt-in cache, including preparation and the final copy.
    exec 9>"$stage.lock"
    flock 9
    mkdir -p "$stage"
    export ZIG_GLOBAL_CACHE_DIR="$GRAFTTY_ZMX_CACHE_DIR/global"
    export ZIG_LOCAL_CACHE_DIR="$stage/local"
else
    stage=$(mktemp -d)
    transient_stage=$stage
fi
if [[ ! -f "$stage/source/.graftty-prepared" ]]; then
    [[ ! -e "$stage/source" ]] || { echo "Incomplete zmx source cache: $stage/source" >&2; exit 1; }
    preparing=$(mktemp -d "$stage/preparing.XXXXXX")
    git clone --quiet https://github.com/neurosnap/zmx.git "$preparing/source"
    git -C "$preparing/source" checkout --quiet "$commit"
    for patch in "${patches[@]}"; do
        git -C "$preparing/source" apply --check "$repo/scripts/zmx/$patch"
        git -C "$preparing/source" apply "$repo/scripts/zmx/$patch"
    done
    touch "$preparing/source/.graftty-prepared"
    mv "$preparing/source" "$stage/source"
    rmdir "$preparing"
    preparing=''
fi
version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",$/\1/p' "$stage/source/build.zig.zon")
[[ -n $version ]] || { echo 'Missing zmx version' >&2; exit 1; }
(
    cd "$stage/source"
    zig fmt --check src
    # Use musl so zmx itself does not need a particular glibc version.
    started=$SECONDS
    python3 -B "$repo/scripts/zmx/zig_build.py" zig build test -j2 "-Dtarget=$arch-linux-musl" -Doptimize=ReleaseSafe --summary all
    echo "Zmx compile and test: $((SECONDS - started)) seconds"
    started=$SECONDS
    python3 -B "$repo/scripts/zmx/zig_build.py" zig build -j2 "-Dtarget=$arch-linux-musl" -Doptimize=ReleaseSafe \
        "-Dversion=$version-g${commit:0:7}-$graftty_revision" --prefix "$stage/install" --summary all
    echo "Zmx ReleaseSafe build: $((SECONDS - started)) seconds"
)
mkdir -p "$(dirname "$output")"
install -m 755 "$stage/install/bin/zmx" "$output"
