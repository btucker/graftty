#!/usr/bin/env python3
"""Delete superseded GitHub Actions caches for rolling main cache prefixes.

Rolling main build caches (keyed by commit SHA) can quickly exceed GitHub's
10 GB repository cache limit and LRU-evict expensive caches such as
native-compile-v1, native-archive-v1, macos-deps-v3, and linux-zig-v1.

Uses Python's standard library HTTP client so it runs identically on macOS
runners and inside minimal Linux build containers without the `gh` CLI.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request


API_ROOT = "https://api.github.com"


def api_request(repo: str, path: str, token: str, *, method: str = "GET") -> dict | None:
    url = f"{API_ROOT}/repos/{repo}/actions/{path}"
    request = urllib.request.Request(
        url,
        method=method,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "graftty-ci-cache-pruner",
        },
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        if method == "DELETE" or response.status == 204:
            return None
        return json.loads(response.read().decode("utf-8"))


def select_stale_caches(
    caches: list[dict],
    *,
    ref: str,
    prefix: str,
    keep_latest: int = 1,
    keep_key: str | None = None,
) -> list[dict]:
    if keep_latest < 0:
        raise ValueError("keep_latest must be non-negative")
    matching = [
        cache for cache in caches
        if cache.get("ref") == ref and str(cache.get("key", "")).startswith(prefix)
    ]
    matching.sort(key=lambda c: c.get("created_at") or "", reverse=True)
    kept_ids: set[int] = set()
    if keep_key:
        for cache in matching:
            if cache.get("key") == keep_key and cache.get("id") is not None:
                kept_ids.add(int(cache["id"]))
    remaining_budget = max(0, keep_latest - len(kept_ids))
    for cache in matching:
        if remaining_budget == 0:
            break
        cache_id = cache.get("id")
        if cache_id is None or int(cache_id) in kept_ids:
            continue
        kept_ids.add(int(cache_id))
        remaining_budget -= 1
    return [cache for cache in matching if cache.get("id") is not None and int(cache["id"]) not in kept_ids]


def prune(
    repo: str,
    token: str,
    *,
    ref: str,
    prefix: str,
    keep_latest: int = 1,
    keep_key: str | None = None,
) -> int:
    caches: list[dict] = []
    page = 1
    query_ref = urllib.parse.quote(ref, safe="")
    query_prefix = urllib.parse.quote(prefix, safe="")
    while True:
        batch = api_request(
            repo,
            f"caches?ref={query_ref}&key={query_prefix}&per_page=100&page={page}",
            token,
        ) or {}
        entries = batch.get("actions_caches", [])
        caches.extend(entries)
        if not entries or len(caches) >= batch.get("total_count", len(caches)):
            break
        page += 1

    stale = select_stale_caches(caches, ref=ref, prefix=prefix, keep_latest=keep_latest, keep_key=keep_key)
    deleted = 0
    for cache in stale:
        cache_id = int(cache["id"])
        try:
            api_request(repo, f"caches/{cache_id}", token, method="DELETE")
            deleted += 1
        except (OSError, urllib.error.URLError) as error:
            print(f"::warning::Failed to delete stale cache {cache_id} ({cache.get('key')}): {error}", file=sys.stderr)
    print(f"Pruned {deleted} stale cache(s) for {prefix}* on {ref} (kept up to {keep_latest})")
    return deleted


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "btucker/graftty"))
    parser.add_argument("--ref", required=True)
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--keep-latest", type=int, default=1)
    parser.add_argument("--keep", dest="keep_key", default=None)
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if not token:
        print("::warning::Skipping cache pruning because GH_TOKEN/GITHUB_TOKEN is unset", file=sys.stderr)
        return 0
    prune(args.repo, token, ref=args.ref, prefix=args.prefix, keep_latest=args.keep_latest, keep_key=args.keep_key)
    return 0


if __name__ == "__main__":
    sys.exit(main())
