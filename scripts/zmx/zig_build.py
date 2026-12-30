#!/usr/bin/env python3
"""Run `zig build` for zmx, surviving failed dependency downloads.

Usage (from the zmx checkout): zig_build.py ZIG build [ARG...]

zmx gets translate-c, and through it arocc, from Codeberg, which at times
fails or stalls. Fetch both before the build: from Codeberg, or from GitHub if
Codeberg fails or exceeds its time limit. Zig finds packages by content hash,
so the build then uses them without contacting Codeberg, and a compiler error
can never start the fallback.

This file is not part of the zmx cache keys: it passes the arguments through,
and Zig checks every package against its pinned hash.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile

# Codeberg repository → GitHub repository with the same commits.
MIRRORS = {"ziglang/translate-c": "ziglang/translate-c", "ziglang/arocc": "Vexu/arocc"}
# Seconds. A healthy fetch takes a few; the limits are generous for slow links.
CODEBERG_TIMEOUT = float(os.environ.get("GRAFTTY_ZMX_CODEBERG_TIMEOUT", 60))
MIRROR_TIMEOUT = 120
ATTEMPTS = 3

DEPENDENCY = re.compile(r'\.url\s*=\s*"([^"]+)"\s*,\s*\.hash\s*=\s*"([^"]+)"')
CODEBERG_URL = re.compile(r"git\+https://codeberg\.org/([^/]+/[^/?#]+?)(?:\.git)?(?:\?[^#]*)?#([0-9a-f]{40})")
# Only failed dependency transfers are retryable. Compiler errors, test
# failures, and checksum mismatches retain their original status.
TRANSFER_ERROR = re.compile(
    rb"^.*\.zon:[0-9]+:[0-9]+: error: (HTTP response read failure"
    rb"|unable to discover remote git server capabilities|unable to connect to server): "
    rb"(ConnectionResetByPeer|ConnectionTimedOut|TemporaryNameServerFailure|ProtocolError"
    rb"|UnexpectedEof|EndOfStream|HttpConnectionClosing)\s*$", re.MULTILINE)


def log(message):
    print(message, file=sys.stderr, flush=True)


def pause(attempt):
    subprocess.run(["sleep", str(attempt * 2)], check=True)


def fetch(zig, url, expected, timeout):
    """Fetch one package into the global cache; return Zig's exit status."""
    log(f"→ fetching {url}")
    try:
        result = subprocess.run([zig, "fetch", url], stdout=subprocess.PIPE, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        log(f"no complete response within {timeout:g} seconds")
        return 124
    if result.returncode == 0 and result.stdout.strip() != expected:
        sys.exit(f"hash mismatch for {url}: expected {expected}, got {result.stdout.strip()}")
    return result.returncode


def fetch_with_fallback(zig, url, repository, commit, expected):
    if fetch(zig, url, expected, CODEBERG_TIMEOUT) == 0:
        return
    log("Codeberg download failed; using the GitHub mirror")
    # Not GitHub's .tar.gz: `zig fetch` accepts its hash but caches it with the
    # extra top-level directory, and the build then reports a hash mismatch.
    mirror = f"git+https://github.com/{MIRRORS[repository]}#{commit}"
    for attempt in range(1, ATTEMPTS + 1):
        status = fetch(zig, mirror, expected, MIRROR_TIMEOUT)
        if status == 0:
            return
        if attempt < ATTEMPTS:
            pause(attempt)
    log(f"could not download {expected} from Codeberg or GitHub")
    sys.exit(exit_status(status))


def fetch_codeberg_packages(zig):
    """Put every Codeberg package that has a mirror into Zig's global cache."""
    packages = None
    warm = False
    manifests = [Path("build.zig.zon").read_text()]
    while manifests:
        for url, expected in DEPENDENCY.findall(manifests.pop()):
            if "codeberg.org" not in url:
                continue
            match = CODEBERG_URL.fullmatch(url)
            if not match or match[1] not in MIRRORS:
                log(f"warning: no GitHub mirror for {url.split('://')[-1]}")
                continue
            if packages is None:
                environment = subprocess.run([zig, "env"], stdout=subprocess.PIPE, text=True, check=True).stdout
                packages = Path(re.search(r'\.global_cache_dir = "([^"]+)"', environment)[1]) / "p"
            package = packages / f"{expected}.tar.gz"
            if not package.exists():
                if not warm:
                    # With an empty cache, Zig first compiles its package
                    # manager, which can outlast the download limit.
                    subprocess.run([zig, "fetch", "--help"], stdout=subprocess.DEVNULL, check=True)
                    warm = True
                fetch_with_fallback(zig, url, match[1], match[2], expected)
            with tarfile.open(package) as archive:
                manifests.append(archive.extractfile(f"{expected}/build.zig.zon").read().decode())


def build(command):
    """Run Zig once, passing its output on; return its status and output."""
    output = bytearray()
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        while chunk := process.stdout.read1(65536):
            output += chunk
            sys.stderr.buffer.write(chunk)
            sys.stderr.buffer.flush()
    return process.returncode, output


def exit_status(status):
    return status if status >= 0 else 128 - status


def main(command):
    fetch_codeberg_packages(command[0])
    for attempt in range(1, ATTEMPTS + 1):
        status, output = build(command)
        if status == 0 or attempt == ATTEMPTS or not TRANSFER_ERROR.search(output):
            return exit_status(status)
        log(f"Retrying Zig dependency download after attempt {attempt}/{ATTEMPTS}")
        pause(attempt)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
