#!/bin/bash
set -eu

root="$(cd "$(dirname "$0")/../.." && pwd)"
failed=0
problem() {
    echo "$1"
    failed=1
}

# scripts/deps creates its cache directory even for host queries.
if host="$(GRAFTTY_DEPS_CACHE=. "$root/scripts/deps" host 2>/dev/null)" && [[ $host == *-linux ]]; then
    echo "Host: $host"
else
    problem "unsupported host: use x86_64 or aarch64 Linux"
fi

for tool in git flock curl tar gzip awk sed find grep swiftc swift-test; do
    command -v "$tool" >/dev/null || problem "missing: $tool"
done
if ! command -v shasum >/dev/null && ! command -v sha256sum >/dev/null; then
    problem "missing: shasum or sha256sum"
fi

read -r image < "$root/scripts/linux/SWIFT_IMAGE"
echo "CI image: $image"
read -r _ _ minimum < "$root/Package.swift"
if ! command -v swift >/dev/null; then
    problem "missing: swift (install the Linux Swift toolchain with SwiftPM)"
elif version="$(swift --version 2>/dev/null)" && [[ $version =~ Swift\ version\ ([0-9]+)\.([0-9]+) ]]; then
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    echo "Swift: $major.$minor"
    if (( major < 6 || (major == 6 && minor < 2) )); then
        problem "upgrade to Swift 6.2 or newer for @concurrent"
    elif (( major < ${minimum%.*} || (major == ${minimum%.*} && minor < ${minimum#*.}) )); then
        problem "upgrade Swift for Package.swift (swift-tools-version $minimum)"
    fi
else
    problem "cannot determine Swift version"
fi

read -r -a compiler <<< "${CC:-clang}"
if [[ ${CC:-} == *\"* || ${CC:-} == *\'* ]]; then
    problem "quoted CC arguments are unsupported by preflight"
elif ! command -v "${compiler[0]:-}" >/dev/null; then
    if [[ -n ${CC:-} ]]; then
        problem "missing: compiler selected by CC"
    else
        problem "missing: clang (install clang or set CC to a C compiler)"
    fi
elif ! "${compiler[@]}" -E -x c -include zlib.h /dev/null >/dev/null 2>&1; then
    problem "C compiler cannot preprocess zlib.h (check CC and zlib development headers)"
fi

if (( failed )); then
    exit 1
fi
echo "Next: scripts/swiftpm test --filter LinuxProcessStatTests"
