# Build the Linux runner without root

On Ubuntu 26.04 x86_64, use the native Swift archive for the compiler version
in [scripts/linux/SWIFT_IMAGE](../scripts/linux/SWIFT_IMAGE). CI uses Ubuntu
24.04 (Noble). A native build targets the host and does not establish that
the binary will run on older distributions.

Start in a checkout with Bash, curl, CA certificates, GnuPG (including
gpgv), tar, gzip, Git, Python 3, flock, GCC, the C and C++ development
libraries and zlib headers. On minimal Ubuntu 26.04 hosts, check that
`libncurses6`, `libtinfo6`, `libxml2-16`, `libcurl4t64`, `libsqlite3-0`,
`libuuid1` and `libzstd1` are available. Ask the host administrator to
provision any missing system prerequisites before continuing.

Allow at least 10 GiB plus room for growth on an executable home
filesystem. A first runner build and test compilation used about 9.3 GiB
including the archive. The repository downloads pinned Go for Tailcat.
Swift includes Clang. You need network access to Swift, Ubuntu's keyserver, GitHub and Go
module and toolchain hosts. The isolated home assumes public dependency
access without personal Git settings.

## Install once per user

Run this block in Bash from the repository root. It stops if the pin or
platform differs, or the cache already exists. For another distribution,
select the matching [Swift Linux archive](https://www.swift.org/install/linux/)
and check its prerequisites first.

```bash
(
set -euo pipefail
umask 077
source /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 && $(uname -m) == x86_64 ]] || exit 1
[[ $(cat scripts/linux/SWIFT_IMAGE) == swift:6.4.2-noble ]] || exit 1
root="$HOME/.cache/Graftty/linux-development"
mkdir -p "$HOME/.cache/Graftty"
mkdir "$root"
cd "$root"
mkdir home tmp verify
name=swift-6.4.2-RELEASE-ubuntu26.04
url=https://download.swift.org/swift-6.4.2-release/ubuntu2604/swift-6.4.2-RELEASE/$name.tar.gz
fingerprint=52BB7E3DE28A71BE22EC05FFEF80A866B47A981F
curl -fsSL --proto '=https' "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint" |
  gpg --homedir verify --dearmor -o ubuntu.gpg
curl -fsSL --proto '=https' "$url.sig" -o release.sig
curl -fsSL --proto '=https' "$url" -o "$name.tar.gz"
gpgv --keyring "$root/ubuntu.gpg" --status-fd 1 release.sig "$name.tar.gz" > status
grep -q "^\\[GNUPG:\\] GOODSIG ${fingerprint: -16} " status
grep -q "^\\[GNUPG:\\] VALIDSIG $fingerprint " status
tar -xzf "$name.tar.gz"
cat > swiftpm <<'LAUNCHER'
#!/bin/bash
set -eu
umask 077
if [[ $(cat scripts/linux/SWIFT_IMAGE) != swift:6.4.2-noble ]]; then
  echo 'Run from a checkout pinned to swift:6.4.2-noble or provision its matching toolchain.' >&2
  exit 1
fi
root="$(dirname "$0")"
name=swift-6.4.2-RELEASE-ubuntu26.04
export HOME="$root/home" TMPDIR="$root/tmp" GRAFTTY_SWIFTPM_SHARED_DIR="$root/SwiftPM" GRAFTTY_DEPS_CACHE="$root/deps" GOMAXPROCS=2
export PATH="$root/$name/usr/bin:$PATH"
exec scripts/swiftpm "$1" --force-resolved-versions "${@:2}"
LAUNCHER
chmod 700 swiftpm
HOME="$root/home" TMPDIR="$root/tmp" "$root/$name/usr/bin/swift" --version
"$root/$name/usr/bin/clang" --version
)
```

Check the fingerprint against [Swift's active release keys](https://www.swift.org/keys/active/).
The keyserver supplies renewed key material. An expired key can still produce
a valid mathematical signature, so require both status checks before extracting.
If verification fails, leave the archive unused and check the published key
and release before starting again in a fresh directory.

## Build and test from any worktree root

```bash
driver="$HOME/.cache/Graftty/linux-development/swiftpm"
"$driver" build --product graftty-runner -j 2
"$driver" test -j 2 --no-parallel --filter 'HeadlessHostRuntimeTests/(hostPaths|providerSetup)'
```

Use the same absolute launcher path in every worktree. It gives the build
a private home and temporary directory, limits Go concurrency and uses
`--force-resolved-versions` to prevent Linux resolution from dropping
Apple-only pins from `Package.resolved`. It calls
[the shared wrapper](../scripts/swiftpm). The wrapper serializes commands
with flock and prepares SSH and Tailcat. Waiting for another worktree is
expected. The two smoke tests check host paths and provider setup. As in
[Linux CI](../.github/workflows/linux.yml), use `--no-parallel` for these
runtime tests. The job count limits compilation, not test execution.
