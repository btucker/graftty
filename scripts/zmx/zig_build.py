#!/usr/bin/env python3
"""Run `zig build` for zmx, surviving failed dependency downloads.

Usage (from the zmx checkout): zig_build.py ZIG build [ARG...]

zmx gets translate-c and arocc from Codeberg, which at times fails or stalls.
Fetch them before the build: from Codeberg, or from GitHub if Codeberg fails
or exceeds its time limit. Zig finds packages by content hash, so the build
then uses them without contacting Codeberg, and a compiler error can never
start the fallback.

This file is not part of the zmx cache keys: it passes the arguments through,
and Zig checks every package against its pinned hash.
"""
import os
from pathlib import Path
import re
import subprocess
import sys

# Codeberg URL as the depending manifest gives it, GitHub repository with the
# same commits, and content hash. A build that uses another one fails.
PACKAGES = (
    ("git+https://codeberg.org/ziglang/translate-c?ref=zig-0.17.x#cfac21f3199b2b02ce3fd7db652aa456421fe4ab",
     "ziglang/translate-c", "translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx"),
    ("git+https://codeberg.org/ziglang/arocc?ref=zig-0.17.x#630d99ed60fe61ccabe721f1af60881f8b2adde3",
     "Vexu/arocc", "aro-0.0.0-JSD1QvCRNwC2O1Jkop9TO6sXb1U1vhrH8FnYK1VdEMKn"),
    # For Ghostty's older translate-c. Zig 0.17.0 does not report a failure to
    # fetch this one (lazy in one manifest, eager in another); it segfaults.
    ("git+https://codeberg.org/ziglang/arocc#d0c8c4d9c55daa7ef6e40cf0f630a5b5e900989b",
     "Vexu/arocc", "aro-0.0.0-JSD1QtuBNwCASyBtNF3pqTl_W3oAJQGEVyFAtrBSE_Pa"),
)
# Seconds. A healthy fetch takes a few; the limits are generous for slow links.
CODEBERG_TIMEOUT = float(os.environ.get("GRAFTTY_ZMX_CODEBERG_TIMEOUT", 60))
MIRROR_TIMEOUT = 120
ATTEMPTS = 3

CODEBERG_DEPENDENCY = re.compile(r'\.url\s*=\s*"[^"]*codeberg\.org[^"]*"\s*,\s*\.hash\s*=\s*"([^"]+)"')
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


def fetch_with_fallback(zig, url, repository, expected):
    if fetch(zig, url, expected, CODEBERG_TIMEOUT) == 0:
        return
    log("Codeberg download failed; using the GitHub mirror")
    # Not GitHub's .tar.gz: `zig fetch` accepts its hash but caches it with the
    # extra top-level directory, and the build then reports a hash mismatch.
    mirror = f"git+https://github.com/{repository}#{url.rpartition('#')[2]}"
    for attempt in range(1, ATTEMPTS + 1):
        status = fetch(zig, mirror, expected, MIRROR_TIMEOUT)
        if status == 0:
            return
        if attempt < ATTEMPTS:
            pause(attempt)
    log(f"could not download {expected} from Codeberg or GitHub")
    sys.exit(exit_status(status))


def fetch_codeberg_packages(zig):
    """Put the Codeberg packages into Zig's global cache."""
    environment = subprocess.run([zig, "env"], stdout=subprocess.PIPE, text=True, check=True).stdout
    cache = Path(re.search(r'\.global_cache_dir = "([^"]+)"', environment)[1])
    missing = [package for package in PACKAGES if not (cache / "p" / f"{package[2]}.tar.gz").exists()]
    if missing:
        # With an empty cache, Zig first compiles its package manager, which
        # can outlast the download limit. This does so without a download.
        subprocess.run([zig, "fetch", "--help"], stdout=subprocess.DEVNULL, check=True)
    for package in missing:
        fetch_with_fallback(zig, *package)


def unlisted_packages():
    """Codeberg packages that the unpacked manifests name but PACKAGES lacks."""
    manifests = [Path("build.zig.zon"), *Path("zig-pkg").glob("*/build.zig.zon")]
    named = {name for path in manifests for name in CODEBERG_DEPENDENCY.findall(path.read_text())}
    return sorted(named - {expected for _, _, expected in PACKAGES})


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
            break
        log(f"Retrying Zig dependency download after attempt {attempt}/{ATTEMPTS}")
        pause(attempt)
    unlisted = unlisted_packages()
    if unlisted:
        log(f"add these Codeberg packages to PACKAGES in scripts/zmx/zig_build.py: {', '.join(unlisted)}")
    return exit_status(status) or bool(unlisted)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
