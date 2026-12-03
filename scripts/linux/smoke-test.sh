#!/usr/bin/env bash
set -euo pipefail
archive=${1:?Usage: smoke-test.sh ARCHIVE}
archive=$(readlink -f -- "$archive")
case "$archive" in
    *-aarch64.tar.gz) platform=linux/arm64 ;;
    *-x86_64.tar.gz) platform=linux/amd64 ;;
    *) echo 'Archive name must include its supported architecture' >&2; exit 64 ;;
esac
# Match the build container's public DNS instead of inheriting runner resolvers.
docker run --platform "$platform" --dns 1.1.1.1 --dns 8.8.8.8 --rm -i --mount "type=bind,source=$archive,target=/artifact.tar.gz,readonly" ubuntu:24.04 bash -s <<'SMOKE'
set -euo pipefail
# The stock Ubuntu image has no Swift installation.
if command -v swift; then echo "smoke image unexpectedly has swift" >&2; exit 1; fi
mkdir /bundle
tar -xzf /artifact.tar.gz -C /bundle
export HOME=/tmp/graftty-user
mkdir -p "$HOME"
/bundle/install.sh --bind-address 127.0.0.1 --ssh-port 18001 --http-port 18000 --no-start
export PATH="$HOME/.local/bin:$PATH"
graftty-runner --help
graftty-host --help
graftty --help
zmx version
export GRAFTTY_STATE_DIR=/tmp/graftty-state
export GRAFTTY_SOCK=/tmp/graftty-socket/graftty.sock
graftty-runner setup --json --runtime-directory /tmp/graftty-socket
# Runtime linkage was checked before adding Git for the fixture repository.
# Match CI's reachable Ubuntu mirror while preserving ARM's ports URI and
# Ubuntu's signing keys. The fresh image has no CA bundle until apt installs it.
sed -E -i.bak 's#http://(archive|security)\.ubuntu\.com/ubuntu/#http://azure.archive.ubuntu.com/ubuntu/#g' /etc/apt/sources.list.d/ubuntu.sources
# Bound apt so a mirror stall fails fast with a diagnostic instead of
# consuming the job timeout in silence (#571). apt's own per-connection
# timeout defaults to 120 s, so it is lowered well below the outer bound;
# otherwise timeout(1) would kill apt before its retries could ever run.
apt_timeout=120
apt_log="${apt_log:-/tmp/apt.log}"
apt_bounded() {
    local status=0
    timeout -k 10 "$apt_timeout" "$@" -o Acquire::Retries=3 -o Acquire::http::Timeout=20 </dev/null >"$apt_log" 2>&1 || status=$?
    if (( status != 0 )); then
        echo "apt step failed (exit $status; 124 = timed out after $apt_timeout s): $*" >&2
        cat "$apt_log" >&2
        return "$status"
    fi
}
apt_bounded apt-get -o APT::Update::Error-Mode=any update
# Tailcat verifies its control and relay servers against the system CA
# bundle, which real runners have (setup downloads the archive over HTTPS).
fixture_packages=(git ca-certificates)
download_packages() {
    apt_bounded apt-get install -y --no-install-recommends --download-only "${fixture_packages[@]}"
}
download_packages || {
    status=$?
    if (( status != 124 )); then exit "$status"; fi
    echo "Resuming timed-out package downloads from the apt cache." >&2
    download_packages
}
apt_bounded apt-get install -y --no-install-recommends --no-download "${fixture_packages[@]}"
mkdir /tmp/fixture
git -C /tmp/fixture init -q -b main
git -C /tmp/fixture -c user.name=Smoke -c user.email=smoke@example.invalid commit -q --allow-empty -m fixture
graftty-runner project add /tmp/fixture --json --runtime-directory /tmp/graftty-socket
grep -q '^KillMode=process$' "$HOME/.config/systemd/user/graftty-runner.service"
host_pid=""
trap 'if [[ -n $host_pid ]]; then kill "$host_pid" 2>/dev/null || true; wait "$host_pid" 2>/dev/null || true; fi' EXIT
start_host() {
    graftty-runner serve --bind-address 127.0.0.1 --ssh-port 18001 --http-port 18000 \
        --runtime-directory /tmp/graftty-socket > /tmp/graftty-serve.log 2>&1 &
    host_pid=$!
    for attempt in $(seq 1 100); do
        if graftty-runner status --json --runtime-directory /tmp/graftty-socket 2>/dev/null | grep -q '"running":true'; then return; fi
        if ! kill -0 "$host_pid" 2>/dev/null; then cat /tmp/graftty-serve.log; return 1; fi
        sleep 0.1
    done
    cat /tmp/graftty-serve.log
    return 1
}
# Tailcat is the runner's network path. Its address is a secret: compare it,
# never print it.
tailcat_endpoint() {
    for attempt in $(seq 1 300); do
        if graftty-runner status --json --runtime-directory /tmp/graftty-socket | grep -q '"tailcat":true'; then break; fi
        sleep 0.1
    done
    key=$(head -c 32 /dev/urandom | base64 -w0)
    printf '{"deviceID":"smoke-mac","displayName":"Smoke Mac","publicKey":"%s"}' "$key" \
        | graftty-runner trust-client --stdin --json --runtime-directory /tmp/graftty-socket \
        | grep -o '"tailcatEndpoint":{[^}]*}' || { echo 'runner reported no Tailcat endpoint' >&2; return 1; }
}
start_host
first_endpoint=$(tailcat_endpoint)
graftty pane add /tmp/fixture --command 'echo GRAFTTY_READY; exec bash'
graftty pane list /tmp/fixture
graftty pane send /tmp/fixture:1 'export GRAFTTY_PERSIST_PROBE=survives'
before=$(ZMX_DIR=/tmp/graftty-state/zmx zmx list --short | sort)
[[ -n $before ]]
# TERM the main host only, matching the installed KillMode=process policy.
kill -TERM "$host_pid"
wait "$host_pid" || true
host_pid=""
[[ $(ZMX_DIR=/tmp/graftty-state/zmx zmx list --short | sort) == "$before" ]]
start_host
[[ $(tailcat_endpoint) == "$first_endpoint" ]] || { echo 'Tailcat address changed across a restart' >&2; exit 1; }
[[ $(ZMX_DIR=/tmp/graftty-state/zmx zmx list --short | sort) == "$before" ]]
graftty pane send /tmp/fixture:1 'printf "GRAFTTY_PERSIST=%s\n" "$GRAFTTY_PERSIST_PROBE"'
found_marker=0
for attempt in $(seq 1 100); do
    output=$(graftty pane show /tmp/fixture:1 --lines 100)
    if [[ $output == *GRAFTTY_PERSIST=survives* ]]; then found_marker=1; break; fi
    sleep 0.1
done
[[ $found_marker == 1 ]] || { echo "$output"; exit 1; }
graftty-runner status --json --runtime-directory /tmp/graftty-socket
SMOKE
