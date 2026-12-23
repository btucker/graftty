"""Container entrypoint. Keep the container and its volume alive across runner upgrades."""
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

RELEASES = "https://github.com/btucker/graftty/releases"
CURL = ["/usr/bin/curl", "-q", "-fsSL", "--proto", "=https", "--max-time", "300"]


def stable_version(version):
    if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        return tuple(map(int, version.split(".")))
    raise ValueError("A stable Graftty version is required")


def extract(archive, checksum, target):
    archive.seek(0)
    digest = hashlib.sha256()
    for chunk in iter(lambda: archive.read(1024 * 1024), b""):
        digest.update(chunk)
    if digest.hexdigest() != checksum:
        raise ValueError("Release checksum mismatch")
    archive.seek(0)
    with tarfile.open(fileobj=archive, mode="r:gz") as bundle:
        size = 0
        for index, item in enumerate(bundle):
            size += item.size
            if (index >= 100000 or size > 2**31 or item.mode & 0o6000 or
                    not (item.isfile() or item.isdir() or item.issym()) or
                    item.name.startswith("/") or ".." in Path(item.name).parts):
                raise ValueError("Unsafe release archive")
            bundle.extract(item, target, filter="data")


def ready(before, after):
    return (after.get("running") is True and before["repositoryCount"] == after.get("repositoryCount")
            and (not before.get("tailcat") or after.get("tailcat") is True))


def claude_updates_disabled(home, manual):
    # An explicit "claude update" bypasses Claude's background updater opt-out.
    flags = ["DISABLE_UPDATES"]
    if not manual:
        flags.extend(["DISABLE_AUTOUPDATER", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"])

    def disabled(env):
        return any(str(env.get(key, "")).lower() in ("1", "true", "yes", "on") for key in flags)

    if disabled(os.environ):
        return True
    settings = home / (os.environ.get("CLAUDE_CONFIG_DIR") or ".claude") / "settings.json"
    if not settings.is_file():
        return False
    config = json.loads(settings.read_text())
    if not isinstance(config, dict) or not isinstance(config.get("env", {}), dict):
        raise ValueError("Invalid Claude settings or environment")
    return disabled(config.get("env", {}))


def update_claude(manual):
    home = Path.home()
    launcher = home / ".local/bin/claude"
    versions = home / ".local/share/claude/versions"
    # Only the native installer owns this link. Never search project PATH or
    # run a profile wrapper, install a missing tool, or replace a custom CLI.
    if not launcher.is_symlink():
        return False
    before = launcher.resolve()
    if before.parent != versions.resolve() or claude_updates_disabled(home, manual):
        return False
    for argument, timeout in (("update", 300), ("--version", 15)):
        subprocess.run([launcher, argument], cwd=home, stdin=subprocess.DEVNULL, check=True, timeout=timeout)
    return launcher.resolve() != before


class Runner:
    def __init__(self, current, settings, args):
        self.current = current
        self.settings = settings
        self.args = args
        self.automatic = settings / "automatic"
        self.manual = settings / "check-now"
        self.next_check = 0
        self.retry = 0
        self.child = None
        self.stopping = False

    def phase(self, name):
        with tempfile.NamedTemporaryFile(dir=self.settings, delete=False) as f:
            f.write(name.encode())
        os.replace(f.name, self.settings / "phase")

    def start(self):
        version = (self.current / "VERSION").read_text().strip()
        self.child = subprocess.Popen([self.current / "bin/graftty-runner", *self.args],
                                      env=dict(os.environ, GRAFTTY_CONTAINER_VERSION=version))

    def stop(self):
        if self.child and self.child.poll() is None:
            self.child.terminate()
            self.child.wait(timeout=30)

    def status(self):
        output = subprocess.check_output([self.current / "bin/graftty-runner", "status", "--json"], timeout=10)
        status = json.loads(output)
        if not status.get("running") or "repositoryCount" not in status:
            raise RuntimeError("Runner unavailable")
        return status

    def stage(self):
        latest = subprocess.check_output([*CURL, "-I", "-o", "/dev/null", "-w", "%{url_effective}",
                                          RELEASES + "/latest"], text=True).strip()
        version = latest.removeprefix(RELEASES + "/tag/v")
        if stable_version(version) <= stable_version((self.current / "VERSION").read_text().strip()):
            return None
        arch = {"amd64": "x86_64", "arm64": "aarch64"}.get(platform.machine(), platform.machine())
        url = f"{RELEASES}/download/v{version}/graftty-linux-{version}-{arch}.tar.gz"
        digest = subprocess.check_output([*CURL, "--max-filesize", "1024", url + ".sha256"], text=True).split()[0]
        # Keep at most two writable slots, on the container filesystem outside HOME.
        root = self.current.parent
        slot = root / ("b" if self.current.resolve() == root / "a" else "a")
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            target = Path(tmp) / "bundle"
            with tempfile.TemporaryFile(dir=tmp) as archive:
                subprocess.run([*CURL, "--max-filesize", str(2**30), url], stdout=archive, check=True)
                extract(archive, digest, target)
            if (target / "VERSION").read_text().strip() != version:
                raise ValueError("Unexpected bundle version")
            subprocess.run([target / "bin/graftty-runner", "serve", "--help"],
                           check=True, stdout=subprocess.DEVNULL, timeout=20)
            if slot.exists():
                shutil.rmtree(slot)
            target.rename(slot)
        return slot

    def activate(self, target):
        link = self.current.with_suffix(".new")
        link.unlink(missing_ok=True)
        link.symlink_to(target)
        link.replace(self.current)

    def wait_ready(self, before):
        deadline = time.monotonic() + 45
        while self.child.poll() is None and time.monotonic() < deadline and not self.stopping:
            try:
                if ready(before, self.status()):
                    return True
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
                pass
            time.sleep(1)
        return False

    def replace(self, candidate, before):
        previous = self.current.resolve()
        self.stop()
        if self.stopping:
            return
        try:
            self.activate(candidate)
            self.start()
            if not self.wait_ready(before):
                raise RuntimeError("Updated runner did not become ready")
        except Exception:
            self.stop()
            self.activate(previous)
            if not self.stopping:
                self.start()
            raise

    def due(self):
        now = time.monotonic()
        return now >= self.retry and (self.manual.exists() or (self.automatic.exists() and now >= self.next_check))

    def check(self, manual):
        def cancelled():
            if self.stopping or (not manual and not self.automatic.exists()):
                self.phase("idle")
                return True
            return False

        self.retry = time.monotonic() + 30
        status = self.status()
        if cancelled():
            return
        if status.get("paneCount") != 0:
            self.phase("waiting")
            return
        self.retry = 0
        self.phase("checking")
        # Claude lives on the home volume and has its own release channel.
        # Check it independently of GitHub availability and bundle upgrades.
        try:
            result = "updated" if update_claude(manual) else "current"
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            print(f"Claude update failed: {error}", file=sys.stderr, flush=True)
            result = "failed"
        if cancelled():
            return
        candidate = self.stage()
        if cancelled():
            return
        if candidate:
            before = self.status()
            if cancelled():
                return
            if before.get("paneCount") != 0:
                self.retry = time.monotonic() + 30
                self.phase("waiting")
                return
            self.replace(candidate, before)
        if candidate and result != "failed":
            result = "updated"
        self.phase(result)
        if manual:
            self.manual.unlink(missing_ok=True)
        self.next_check = time.monotonic() + 3600

    def shutdown(self, *_):
        self.stopping = True
        if self.child:
            self.child.terminate()

    def run(self):
        signal.signal(signal.SIGINT, self.shutdown)
        signal.signal(signal.SIGTERM, self.shutdown)
        self.settings.mkdir(mode=0o700, exist_ok=True, parents=True)
        self.phase("idle")
        self.start()
        while not self.stopping:
            try:
                code = self.child.wait(timeout=5)
                return 0 if self.stopping else code
            except subprocess.TimeoutExpired:
                pass
            if self.due():
                manual = self.manual.exists()
                try:
                    self.check(manual)
                except Exception as error:
                    print(f"Runner update failed: {error}", file=sys.stderr, flush=True)
                    self.phase("failed")
                    if manual:
                        self.manual.unlink(missing_ok=True)
                    self.next_check = time.monotonic() + 3600
        self.stop()
        return 0


if __name__ == "__main__":
    current = Path("/opt/graftty-runtime/current")
    if sys.argv[1:2] != ["serve"]:
        os.execv(current / "bin/graftty-runner", ["graftty-runner", *sys.argv[1:]])
    sys.exit(Runner(current, Path(os.environ["GRAFTTY_STATE_DIR"]) / "runner-updates", sys.argv[1:]).run())
