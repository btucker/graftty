#!/usr/bin/env python3
"""Set deterministic mtimes on Git-tracked files from their blob SHAs.

Ephemeral CI checkouts assign every file the current clock time, which makes
Swift Build recompile all first-party targets even after restoring a compiled
.build cache. Mapping each tracked blob SHA to a deterministic whole-second
timestamp strictly in the past preserves incremental hits for unchanged files
across VMs while guaranteeing any content edit changes the file's mtime.
"""
import argparse
import os
from pathlib import Path
import subprocess
import sys

# Whole-second range in [2015-01-01, 2025-01-01): strictly older than 2026+
# build outputs and immune to sub-second truncation in tar/SQLite/filesystems.
EPOCH_START = 1420070400
EPOCH_SPAN = 315360000


def timestamp_for_blob(blob_sha: str) -> int:
    return EPOCH_START + (int(blob_sha[:12], 16) % EPOCH_SPAN)


def normalize_repo(repo_root: Path) -> int:
    repo_root = repo_root.resolve()
    output = subprocess.check_output(
        ["git", "-c", f"safe.directory={repo_root}", "ls-tree", "-r", "-z", "HEAD"],
        cwd=repo_root,
    )
    updated = 0
    for entry in output.split(b"\0"):
        if not entry:
            continue
        meta, _, raw_path = entry.partition(b"\t")
        if not raw_path:
            continue
        parts = meta.decode("ascii").split(" ")
        if len(parts) != 3:
            continue
        mode, obj_type, blob_sha = parts
        if obj_type != "blob" or mode == "120000":
            continue
        path = repo_root / os.fsdecode(raw_path)
        if not path.is_file() or path.is_symlink():
            continue
        ts = timestamp_for_blob(blob_sha)
        os.utime(path, (ts, ts))
        updated += 1
    return updated


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", nargs="?", default=".", help="Repository root (default: .)")
    args = parser.parse_args(argv)
    count = normalize_repo(Path(args.repo).resolve())
    print(f"Normalized mtimes for {count} tracked files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
