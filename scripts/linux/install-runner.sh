#!/usr/bin/env bash
# Installs the Graftty runner for the current Linux user and prints an invite.
#
#   curl -fsSL https://raw.githubusercontent.com/btucker/graftty/main/scripts/linux/install-runner.sh | bash
#
# Pass options after `bash -s --`:
#   --version X.Y.Z   install that published release instead of the latest
#   --no-invite       install only; run `graftty-runner invite` later
#
# GRAFTTY_VERSION in the environment acts as --version; unset it to install
# the latest release.
#
# The runner binds loopback and is reached over Tailcat, so the host needs
# outbound internet access only. Requires systemd, curl, Python 3 and coreutils.
# This bootstrap downloads a release, verifies its checksum, and runs the
# archive's own install.sh, which owns the service and upgrade logic.
set -euo pipefail

# The whole body is a function called on the last line, so a truncated
# download through a pipe runs nothing.
main() {
    local releases=${GRAFTTY_RELEASES_URL:-https://github.com/btucker/graftty/releases}
    local version=${GRAFTTY_VERSION:-} invite=1
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --version) [[ $# -ge 2 ]] || usage_error; version=$2; shift 2 ;;
            --no-invite) invite=0; shift ;;
            -h|--help) usage; return 0 ;;
            *) usage_error ;;
        esac
    done

    [[ $(uname -s) == Linux ]] || fail 'The Graftty runner installs on Linux only.'
    [[ $(id -u) != 0 ]] || fail 'Run this as the Linux user who will own the runner, not root. For example: sudo -iu USER bash -c "curl -fsSL URL | bash"'
    [[ -n ${HOME:-} && $HOME == /* ]] || fail 'HOME must be an absolute path.'
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch=x86_64 ;;
        aarch64|arm64) arch=aarch64 ;;
        *) fail "No Graftty Linux release supports this CPU ($(uname -m)); use x86_64 or ARM64." ;;
    esac
    local tool
    for tool in curl python3 sha256sum flock systemctl loginctl git awk grep timeout; do
        command -v "$tool" >/dev/null 2>&1 || fail "Install $tool, then rerun this installer."
    done
    # WSL and containers can ship systemctl without systemd running as init.
    [[ $(systemctl is-system-running 2>/dev/null) != offline ]] \
        || fail 'This host is not running systemd. Graftty needs systemd user services; on a container host, use the graftty-runner Docker image instead.'

    local missing="Graftty $version has no published Linux archive for $arch. Omit --version to install the latest release."
    if [[ -z $version ]]; then
        step 'Finding the latest Graftty release'
        local latest
        latest=$(fetch --head --output /dev/null --write-out '%{url_effective}' "$releases/latest") \
            || fail 'Could not reach GitHub to find the latest release. Check outbound internet access.'
        version=${latest##*/}
        version=${version#v}
        # A release publishes before its Linux archives finish uploading.
        missing="The latest Graftty release, $version, has no Linux archive for $arch yet. Retry in a few minutes, or pass --version with an earlier release."
    fi
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9]+([.-][A-Za-z0-9]+)*)?$ ]] \
        || fail "\"$version\" is not a published release version, such as 1.2.3."

    # Stage on the install filesystem: /tmp may be mounted noexec.
    local data_home=${XDG_DATA_HOME:-$HOME/.local/share}
    mkdir -p "$data_home/graftty/releases"
    work=$(mktemp -d "$data_home/graftty/releases/.bootstrap-XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    cd "$work"

    local archive="graftty-linux-$version-$arch.tar.gz"
    step "Downloading Graftty $version for $arch"
    fetch --output archive.tar.gz "$releases/download/v$version/$archive" || fail "$missing"
    fetch --output archive.sha256 "$releases/download/v$version/$archive.sha256" \
        || fail "Could not download the checksum for $archive."
    local expected
    expected=$(awk 'NR == 1 {print $1}' archive.sha256)
    [[ ${#expected} == 64 ]] || fail 'The release checksum is invalid.'
    printf '%s  archive.tar.gz\n' "$expected" | sha256sum --check --quiet - \
        || fail 'The downloaded archive does not match its published checksum.'
    # Keep this extractor in sync with LinuxHostScripts.releaseExtraction.
    umask 077
    python3 -I - archive.tar.gz unpacked <<'GRAFTTY_EXTRACT'
import shutil
import sys
import tarfile
from collections import deque
from pathlib import Path, PurePosixPath

def validate_link(path, target, members):
    resolved = list(path.parent.parts)
    remaining = deque(PurePosixPath(target).parts)
    followed = 1
    while remaining:
        component = remaining.popleft()
        if component == "..":
            if not resolved:
                raise ValueError("symlink target escapes the archive")
            resolved.pop()
            continue
        resolved.append(component)
        member = members.get(PurePosixPath(*resolved))
        if member is not None and member.issym():
            followed += 1
            if followed > 40:  # Linux's limit for a single path lookup.
                raise ValueError("symlink chain is too long or forms a loop")
            resolved.pop()
            remaining.extendleft(reversed(PurePosixPath(member.linkname).parts))

def unpack(archive, root):
    with tarfile.open(archive, "r:gz") as bundle:
        members = {}
        expanded = 0
        for member in bundle:
            path = PurePosixPath(member.name)
            if not member.name or path.is_absolute() or ".." in path.parts or path in members:
                raise ValueError("invalid or duplicate member path")
            if not (member.isfile() or member.isdir() or member.issym()):
                raise ValueError("unsupported member type")
            if member.mode & 0o6000:
                raise ValueError("setuid or setgid permissions")
            if not path.parts and not member.isdir():
                raise ValueError("archive root must be a directory")
            if member.issym() and (not member.linkname or member.linkname.startswith("/")):
                raise ValueError("invalid symlink target")
            members[path] = member
            if member.size < 0:
                raise ValueError("invalid member size")
            expanded += member.size
            if len(members) > 100_000 or expanded > 4 * 1024**3:
                raise ValueError("archive exceeds the entry or expanded-size limit")

        for path, member in members.items():
            for parent in path.parents:
                if parent in members and not members[parent].isdir():
                    raise ValueError("member nested below a non-directory")
            if member.issym():
                validate_link(path, member.linkname, members)

        # Write files before creating any symlinks.
        root.mkdir(mode=0o700)
        for path, member in members.items():
            destination = root / path
            if member.isdir():
                destination.mkdir(parents=True, exist_ok=True)
            elif member.isfile():
                destination.parent.mkdir(parents=True, exist_ok=True)
                with bundle.extractfile(member) as source, destination.open("xb") as output:
                    shutil.copyfileobj(source, output)
                destination.chmod(0o600 | (member.mode & 0o755))

        for path, member in members.items():
            if member.issym():
                destination = root / path
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.symlink_to(member.linkname)

try:
    unpack(sys.argv[1], Path(sys.argv[2]).absolute())
except (EOFError, OSError, ValueError, tarfile.TarError) as error:
    sys.exit(f"Unsafe Linux archive: {error}")
GRAFTTY_EXTRACT
    [[ -f unpacked/install.sh && ! -L unpacked/install.sh ]] || fail 'The archive is missing a regular install.sh.'
    # A loopback runner without invites would be unreachable.
    unpacked/bin/graftty-runner invite --help </dev/null >/dev/null 2>&1 \
        || fail "Graftty $version predates runner invites or cannot run on this host. Install a newer release."

    step 'Keeping the runner alive after you log out'
    ensure_linger
    ensure_user_manager

    step "Installing Graftty $version"
    bash unpacked/install.sh --bind-address 127.0.0.1 </dev/null

    local runner="$HOME/.local/bin/graftty-runner"
    if ((!invite)); then
        printf '\nGraftty is running. To add it to Graftty on your Mac, run:\n  %s invite\n' "$runner"
        return 0
    fi
    step 'Waiting for the runner to come online'
    local code remaining deadline=$((SECONDS + ${GRAFTTY_INVITE_TIMEOUT_SECONDS:-60}))
    while :; do
        remaining=$((deadline - SECONDS))
        if ((remaining <= 0)); then
            [[ ! -s invite.log ]] || cat invite.log >&2
            fail "The runner did not come online. Check outbound internet access, then run: $runner invite"
        fi
        # An unresponsive runner never answers, so the deadline bounds each attempt.
        code=$(timeout --kill-after=1 "$((remaining < 10 ? remaining : 10))" "$runner" invite </dev/null 2>invite.log) && break
        sleep 1
    done
    cat <<EOF

Graftty $version is installed and running.

Add this runner to Graftty on your Mac (Remote Hosts > Add Remote Host...),
on iPhone (Pair a Host), or from the Mac terminal:

  graftty remote add '$code'

The invite works once and expires in an hour. Treat it like a password.
For a new one, run: $runner invite
EOF
}

work=''

usage() {
    echo 'Usage: install-runner.sh [--version X.Y.Z] [--no-invite]'
}

usage_error() {
    usage >&2
    exit 64
}

fail() {
    printf 'graftty: %s\n' "$1" >&2
    exit 1
}

step() {
    printf '==> %s\n' "$1" >&2
}

fetch() {
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 300 "$@"
}

# The user's systemd manager must outlive this shell, or the runner stops at logout.
ensure_linger() {
    local user
    user=$(id -un)
    [[ $(loginctl show-user --property=Linger --value -- "$user" 2>/dev/null) == yes ]] && return 0
    loginctl --no-ask-password enable-linger -- "$user" </dev/null >/dev/null 2>&1 || true
    [[ $(loginctl show-user --property=Linger --value -- "$user" 2>/dev/null) == yes ]] \
        || fail "Ask the host administrator to run: sudo loginctl enable-linger $user, then rerun this installer."
}

# Shells without a login session, such as cloud-init or setup scripts, lack
# the variables systemctl --user needs. Linger starts the manager; find its bus.
ensure_user_manager() {
    if [[ -z ${XDG_RUNTIME_DIR:-} ]]; then
        XDG_RUNTIME_DIR="/run/user/$(id -u)"
        export XDG_RUNTIME_DIR
    fi
    # systemctl --user reaches the manager's private socket without a session bus.
    local deadline=$((SECONDS + 15))
    until [[ -S $XDG_RUNTIME_DIR/bus || -S $XDG_RUNTIME_DIR/systemd/private ]] || ((SECONDS >= deadline)); do sleep 0.5; done
    if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} && -S $XDG_RUNTIME_DIR/bus ]]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    fi
    systemctl --user show-environment </dev/null >/dev/null 2>&1 \
        || fail 'This account has no systemd user manager. Graftty needs systemd user services; on a container host, use the graftty-runner Docker image instead.'
}

main "$@"
