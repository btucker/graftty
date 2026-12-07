#!/usr/bin/env python3
"""Exercise the curl | bash runner bootstrap against a fake release server."""
import hashlib
import io
import socket
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / "install-runner.sh"
RELEASES = "https://github.com/btucker/graftty/releases"


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


class InstallRunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="graftty-install-runner-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.server = self.root / "server"
        self.server.mkdir()
        self.log = self.root / "log"
        self.log.touch()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.linger = self.root / "linger"
        # The user manager's bus socket, which the script waits for.
        self.bus = socket.socket(socket.AF_UNIX)
        self.bus.bind(str(self.root / "bus"))
        self.addCleanup(self.bus.close)
        py = sys.executable
        # Serves files under server/ by URL path; records every request.
        executable(self.bin / "curl", f"#!{py}\n" + f"""
import shutil, sys
args = sys.argv[1:]
url = args[-1]
open({str(self.log)!r}, 'a').write('curl ' + url + '\\n')
if '--head' in args:
    if url != {RELEASES!r} + '/latest': sys.exit(22)
    sys.stdout.write({RELEASES!r} + '/tag/v' + open({str(self.server / 'latest')!r}).read().strip())
    sys.exit(0)
source = {str(self.server)!r} + '/' + url.split('/releases/download/', 1)[1]
try: shutil.copyfile(source, args[args.index('--output') + 1])
except FileNotFoundError:
    sys.stderr.write('curl: (22) The requested URL returned error: 404\\n'); sys.exit(22)
""")
        executable(self.bin / "uname", "#!/bin/sh\ncase \"$1\" in -s) echo Linux;; -m) echo x86_64;; esac\n")
        executable(self.bin / "sha256sum", f"#!{py}\n" + """
import hashlib, sys
expected, name = sys.stdin.read().split()
sys.exit(0 if hashlib.sha256(open(name, 'rb').read()).hexdigest() == expected else 1)
""")
        # CI runs as root in a container; the installer must see a normal user.
        executable(self.bin / "id", f"#!/bin/sh\ncase \"$1\" in -u) cat {self.root / 'uid'} 2>/dev/null || echo 1000;; -un) echo dev;; esac\n")
        executable(self.bin / "flock", "#!/bin/sh\nexit 0\n")
        executable(self.bin / "git", "#!/bin/sh\nexit 0\n")
        executable(self.bin / "systemctl", f"#!/bin/sh\necho \"systemctl $*\" >> {self.log}\n")
        executable(self.bin / "loginctl", f"""#!/bin/sh
echo "loginctl $*" >> {self.log}
case "$1" in
  show-user) cat {self.linger} 2>/dev/null || echo no ;;
  --no-ask-password) test -e {self.root / 'deny-linger'} && exit 1; echo yes > {self.linger} ;;
esac
""")

    def publish(self, version, *, invite_help=True, corrupt=False):
        """Write a release archive whose install.sh installs a fake runner."""
        runner = (
            "#!/bin/sh\n"
            f"echo \"runner $*\" >> {self.log}\n"
            "if [ \"$1 $2\" = 'invite --help' ]; then exit " + ("0" if invite_help else "64") + "; fi\n"
            # Tailcat comes online on the third invite request.
            f"n=$(cat {self.root / 'invites'} 2>/dev/null || echo 0); n=$((n + 1)); echo $n > {self.root / 'invites'}\n"
            "[ $n -ge 3 ] || { echo 'not listening' >&2; exit 1; }\n"
            "echo graftty-invite-1:secret\n"
        )
        install = (
            "#!/bin/bash\nset -e\n"
            f"echo \"install $* stdin=$(test -t 0 && echo tty || cat | wc -c | tr -d ' ')\" >> {self.log}\n"
            "mkdir -p \"$HOME/.local/bin\"\n"
            "cp \"$(dirname \"$0\")/bin/graftty-runner\" \"$HOME/.local/bin/graftty-runner\"\n"
        )
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w:gz") as archive:
            for name, text in [("install.sh", install), ("bin/graftty-runner", runner)]:
                body = text.encode()
                info = tarfile.TarInfo(name)
                info.size, info.mode = len(body), 0o755
                archive.addfile(info, io.BytesIO(body))
        directory = self.server / f"v{version}"
        directory.mkdir()
        name = f"graftty-linux-{version}-x86_64.tar.gz"
        (directory / name).write_bytes(data.getvalue())
        digest = hashlib.sha256(b"tampered" if corrupt else data.getvalue()).hexdigest()
        (directory / f"{name}.sha256").write_text(f"{digest}  {name}\n")

    def run_installer(self, *args):
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(self.home),
            "XDG_RUNTIME_DIR": str(self.root),
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/dev/null",
        }
        # Pipe the script on stdin, as curl | bash does.
        return subprocess.run(["bash", "-s", "--", *args], input=SCRIPT.read_text(), env=env,
                              capture_output=True, text=True, timeout=60)

    def calls(self, prefix):
        return [line for line in self.log.read_text().splitlines() if line.startswith(prefix)]

    def test_installs_latest_release_and_prints_invite(self):
        """Covered by DIST-4.17."""
        (self.server / "latest").write_text("0.9.1\n")
        self.publish("0.9.0")
        self.publish("0.9.1")
        result = self.run_installer()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"curl {RELEASES}/download/v0.9.1/graftty-linux-0.9.1-x86_64.tar.gz", self.calls("curl"))
        self.assertEqual(self.calls("install"), ["install --bind-address 127.0.0.1 stdin=0"])
        self.assertIn("loginctl --no-ask-password enable-linger -- dev", self.calls("loginctl"))
        self.assertIn("graftty remote add 'graftty-invite-1:secret'", result.stdout)
        self.assertEqual(len(self.calls("runner invite")) - 1, 3)  # --help, then three attempts
        self.assertEqual(list((self.home / ".local/share/graftty/releases").iterdir()), [])

    def test_refuses_tampered_or_missing_archives_before_installing(self):
        """Covered by DIST-4.18."""
        self.publish("0.9.0", corrupt=True)
        self.publish("0.8.0", invite_help=False)
        cases = [
            (["--version", "0.9.0"], "does not match its published checksum"),
            (["--version", "0.8.0"], "predates runner invites"),
            (["--version", "0.7.0"], "has no published Linux archive"),
            (["--version", "1.0; rm -rf ~"], "is not a published release version"),
        ]
        for args, message in cases:
            with self.subTest(args=args):
                result = self.run_installer(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertEqual(self.calls("install"), [])
                self.assertEqual(self.calls("loginctl --no-ask-password"), [])

    def test_denied_linger_names_the_administrator_command(self):
        """Covered by DIST-4.19."""
        (self.root / "deny-linger").touch()
        self.publish("0.9.0")
        result = self.run_installer("--version", "0.9.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sudo loginctl enable-linger", result.stderr)
        self.assertEqual(self.calls("install"), [])

    def test_refuses_root(self):
        """Covered by DIST-4.21."""
        (self.root / "uid").write_text("0\n")
        self.publish("0.9.0")
        result = self.run_installer("--version", "0.9.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not root", result.stderr)
        self.assertEqual(self.calls("curl"), [])

    def test_no_invite_installs_without_issuing_one(self):
        """Covered by DIST-4.20."""
        self.publish("0.9.0")
        result = self.run_installer("--version", "0.9.0", "--no-invite")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("runner invite"), ["runner invite --help"])
        self.assertIn("graftty-runner invite", result.stdout)


if __name__ == "__main__":
    unittest.main()
