#!/usr/bin/env python3
"""Check an outbound Tailcat callback, reverse SSH data, and automatic restart.

Credentials come from a private file, never command-line arguments or reports.
The Docker mode validates the image, not Cloudflare's network or lifecycle.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time
import urllib.error
import urllib.request
import urllib.parse
import uuid


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, file, code, message, headers, new_url):
        return None


def docker(*args, env=None):
    result = subprocess.run(["docker", *args], env=env, capture_output=True, text=True)
    if result.returncode:
        # Do not print Docker output: runtime configuration contains credentials.
        raise RuntimeError("Docker operation failed: " + args[0])
    return result.stdout.strip()


class Probe:
    def __init__(self, args):
        self.args = args
        self.directory = Path(args.state_dir)
        self.secrets = json.loads((self.directory / "secrets.json").read_text())
        self.name = "graftty-tailcat-poc-" + uuid.uuid4().hex[:12]
        self.url = args.url.rstrip("/") if args.url else None
        self.created = False
        self.environment = "local-docker"
        if self.url:
            target = urllib.parse.urlparse(self.url)
            local = target.hostname in ("127.0.0.1", "localhost", "::1")
            if target.username or target.password or target.query or target.fragment or target.path not in ("", "/"):
                raise RuntimeError("Use the prototype origin without credentials, query, or path")
            if target.scheme != "https" and not (target.scheme == "http" and local):
                raise RuntimeError("A remote control endpoint must use HTTPS")
            self.environment = "wrangler-local" if local else "cloudflare"
        self.http = urllib.request.build_opener(NoRedirect)

    def request(self, method, path, authenticated=True):
        headers = {"User-Agent": "Graftty-Tailcat-Probe/1.0"}
        if self.args.url and authenticated:
            headers["Authorization"] = "Bearer " + self.secrets["CONTROL_TOKEN"]
        request = urllib.request.Request(self.url + path, method=method, headers=headers)
        with self.http.open(request, timeout=45) as response:
            data = response.read(65537)
            if len(data) > 65536:
                raise RuntimeError("Oversized control response")
            return json.loads(data)

    def start(self, relay=False, restart=False):
        if self.args.url:
            if restart:
                self.request("POST", "/stop")
            self.request("POST", "/wake" + ("?relay=1" if relay else ""))
            return
        if restart:
            docker("restart", self.name)
            endpoint = docker("port", self.name, "8080/tcp").splitlines()[0]
            self.url = "http://" + endpoint
            return
        if self.created:
            docker("rm", "--force", self.name)
            self.created = False
        # Values are passed through the process environment, not argv or an image layer.
        environment = dict(os.environ)
        environment.update(self.secrets)
        environment["TS_DEBUG_ALWAYS_USE_DERP"] = "true" if relay else "false"
        environment["POC_MAX_SECONDS"] = "300"
        arguments = [
            "run", "--detach", "--name", self.name, "--platform", "linux/amd64",
            "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
            "--memory", "256m", "--cpus", "0.25", "--publish", "127.0.0.1::8080",
        ]
        for variable in ("PARENT_TAILCAT_ADDRESS", "PARENT_SSH_PUBLIC_KEY", "WORKER_SSH_PRIVATE_KEY", "TS_DEBUG_ALWAYS_USE_DERP", "POC_MAX_SECONDS"):
            arguments += ["--env", variable]
        docker(*arguments, self.args.image, env=environment)
        self.created = True
        endpoint = docker("port", self.name, "8080/tcp").splitlines()[0]
        self.url = "http://" + endpoint

    def wait(self, previous=None, relay=False):
        deadline = time.monotonic() + 90
        last = {}
        while time.monotonic() < deadline:
            try:
                last = self.request("GET", "/status")
                identity = last.get("identity", {})
                if last.get("connected") and last.get("probes", 0) > 0 and identity.get("boot_id") != previous:
                    if identity.get("uid", 0) == 0 or last.get("tun_descriptor") != "not-open":
                        raise RuntimeError("Worker privilege or open-TUN assertion failed")
                    capabilities = last.get("effective_capabilities", "unknown")
                    if capabilities == "unknown" or int(capabilities, 16) != 0:
                        raise RuntimeError("Worker capability assertion failed")
                    if not relay or (last.get("relay_forced") and last.get("route") == "relay" and last.get("relay_region", 0) > 0):
                        self.verify_parent_record(identity["boot_id"])
                        return last
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                pass
            time.sleep(1)
        raise RuntimeError("No verified callback before deadline; stage=" + last.get("last_stage", "unavailable"))

    def verify_parent_record(self, boot_id):
        path = self.directory / "events.jsonl"
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            for line in path.read_text().splitlines():
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if record.get("event") == "verified" and record.get("boot_id") == boot_id and record.get("bytes") == 1048576:
                    return
            time.sleep(0.1)
        raise RuntimeError("Parent did not verify the reverse-channel payload")

    def stop(self):
        if self.args.url:
            self.request("POST", "/stop")
        elif self.created:
            docker("rm", "--force", self.name)
            self.created = False

    def run(self):
        credential_hash = hashlib.sha256((self.directory / "secrets.json").read_bytes()).hexdigest()
        report = {"environment": self.environment, "phases": []}
        try:
            if self.args.url:
                self.request("POST", "/stop")
                try:
                    self.request("POST", "/wake", authenticated=False)
                    raise RuntimeError("Unauthenticated wake succeeded")
                except urllib.error.HTTPError as error:
                    if error.code != 401:
                        raise RuntimeError("Expected unauthenticated wake to return 401") from None
                report["unauthenticated_wake_rejected"] = True
                if self.request("GET", "/status").get("running") is not False:
                    raise RuntimeError("Unauthenticated wake started a container")
            previous = None
            for name, restart, relay in (("initial", False, False), ("restart", True, False), ("forced-relay", False, True)):
                if name == "forced-relay" and self.args.url:
                    self.request("POST", "/stop")
                started = time.monotonic()
                self.start(relay=relay, restart=restart)
                status = self.wait(previous=previous, relay=relay)
                ready_ms = round((time.monotonic() - started) * 1000, 2)
                previous = status["identity"]["boot_id"]
                # Leave the channel alive long enough to verify several parent probes.
                end = time.monotonic() + self.args.hold_seconds
                while time.monotonic() < end:
                    time.sleep(min(2, max(0, end-time.monotonic())))
                    status = self.request("GET", "/status")
                    if not status.get("connected") or status["identity"]["boot_id"] != previous:
                        raise RuntimeError("Callback did not remain connected")
                status["phase"] = name
                status["ready_ms"] = ready_ms
                status["held_seconds"] = self.args.hold_seconds
                report["phases"].append(status)
                print(json.dumps({"phase": name, "verified": True, "ready_ms": ready_ms, "route": status.get("route"), "probes": status.get("probes")}))
            if credential_hash != hashlib.sha256((self.directory / "secrets.json").read_bytes()).hexdigest():
                raise RuntimeError("Credentials changed during the restart test")
            report["same_bootstrap_credentials"] = True
            report["passed"] = True
            Path(self.args.output).write_text(json.dumps(report, indent=2) + "\n")
            return report
        finally:
            self.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", required=True)
    parser.add_argument("--url", help="Authenticated Cloudflare prototype Worker URL; omit for local Docker")
    parser.add_argument("--image", default="graftty-tailcat-phonehome-poc:local")
    parser.add_argument("--hold-seconds", type=int, default=30)
    parser.add_argument("--output", required=True, help="Sanitized JSON report")
    arguments = parser.parse_args()
    if arguments.hold_seconds < 5:
        parser.error("hold-seconds must be at least 5")
    try:
        Probe(arguments).run()
    except Exception as error:
        # Errors are fixed stage strings, not raw credential-bearing responses.
        raise SystemExit("Prototype failed: " + str(error)) from None


if __name__ == "__main__":
    main()
