#!/usr/bin/env python3
"""Observe a live Tailcat callback without polling the Worker control endpoint."""

import argparse
import datetime
import json
from pathlib import Path
import time

from probe import Probe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--seconds", type=int, default=210)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    if args.seconds < 5 or args.seconds > 600:
        parser.error("seconds must be between 5 and 600")
    args.image = "graftty-tailcat-phonehome-poc:local"
    probe = Probe(args)
    try:
        probe.request("POST", "/stop")
        probe.start(relay=True)
        initial = probe.wait(relay=True)
        boot_id = initial["identity"]["boot_id"]
        print(json.dumps({"event": "quiet-window-started", "seconds": args.seconds}), flush=True)
        start_utc = datetime.datetime.now(datetime.timezone.utc)
        start = time.monotonic()
        # Only the Mac sends Tailcat/SSH data during this window. No Worker HTTP polling.
        while time.monotonic() - start < args.seconds:
            time.sleep(max(0, min(1, args.seconds - (time.monotonic()-start))))
        end_utc = datetime.datetime.now(datetime.timezone.utc)
        final = probe.request("GET", "/status")
        records = []
        for line in (Path(args.state_dir)/"events.jsonl").read_text().splitlines():
            try:
                item = json.loads(line)
                at = datetime.datetime.fromisoformat(item.get("at", "").replace("Z", "+00:00"))
                if item.get("event") == "verified" and item.get("boot_id") == boot_id and start_utc <= at <= end_utc:
                    records.append(item)
            except (json.JSONDecodeError, ValueError):
                continue
        report = {
            "environment": probe.environment,
            "quiet_seconds": args.seconds,
            "worker_http_requests_during_window": 0,
            "initial": initial,
            "final": final,
            "verified_mac_probes_during_window": len(records),
            "last_verified_after_seconds": round((datetime.datetime.fromisoformat(records[-1]["at"].replace("Z", "+00:00"))-start_utc).total_seconds(), 3) if records else None,
            "same_worker_connected_after_window": final.get("connected") is True and final.get("identity", {}).get("boot_id") == boot_id,
        }
        Path(args.output).write_text(json.dumps(report, indent=2)+"\n")
        print(json.dumps({key: report[key] for key in ("quiet_seconds", "verified_mac_probes_during_window", "last_verified_after_seconds", "same_worker_connected_after_window")}), flush=True)
    finally:
        probe.stop()


if __name__ == "__main__":
    main()
