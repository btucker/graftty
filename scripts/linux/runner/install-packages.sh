#!/bin/sh
# Installs Ubuntu packages from the first server that is fast enough.
set -eu
sources=${GRAFTTY_APT_SOURCES:-/etc/apt/sources.list.d/ubuntu.sources}
seconds=${GRAFTTY_APT_SECONDS:-120}
# Ubuntu's image empties apt's usual folder on every update, which would lose
# the finished downloads when the server changes.
downloads=$(mktemp -d)
trap 'rm -rf "$downloads"' EXIT
chmod 755 "$downloads"
apt="apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Dir::Cache::archives=$downloads"

# ARM's packages have only their own server, which this leaves in place.
use_server() {
    sed -E "s#http://[a-z.]*(archive|security)\.ubuntu\.com/ubuntu/#http://$1/ubuntu/#g" "$sources" > "$sources.new"
    cat "$sources.new" > "$sources"
    rm "$sources.new"
}

# apt's own timeout only notices a server that sends nothing at all.
download() {
    timeout "$seconds" sh -ec "$apt update; $apt install -y --no-install-recommends --download-only \"\$@\"" sh "$@"
}

install() {
    $apt install -y --no-install-recommends "$@"
}

for server in azure.archive.ubuntu.com archive.ubuntu.com; do
    use_server "$server"
    if download "$@"; then
        install "$@"
        exit
    fi
    echo "Could not download the packages from $server within $seconds seconds" >&2
done
# Every server is slow, so take the time it needs. Finished downloads are kept.
$apt update
install "$@"
