#!/usr/bin/env python3
"""Exercise paired project setup on fresh, non-root Docker runners."""
import base64
import hashlib
from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import signal
import struct
import subprocess
import sys
import shlex
import tempfile
import time
import uuid


def run(*command, data=None):
    return subprocess.run(command, input=data, stdout=subprocess.PIPE, check=True, timeout=450).stdout


def field(value):
    return struct.pack(">I", len(value)) + value


@contextmanager
def paired_runner(image, scratch):
    name = "graftty-setup-test-" + uuid.uuid4().hex
    try:
        run("docker", "run", "-d", "--name", name, "-p", "127.0.0.1::8801", image)
        key = scratch / name
        run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key))
        public_key = base64.b64decode(key.with_suffix(".pub").read_text().split()[1])
        prefix = field(b"ssh-ed25519") + struct.pack(">I", 32)
        assert public_key.startswith(prefix) and len(public_key) == len(prefix) + 32
        raw = public_key[len(prefix):]
        for _ in range(100):
            status = subprocess.run(["docker", "exec", name, "graftty-runner", "status", "--json"],
                                    capture_output=True, timeout=10)
            if status.returncode == 0 and json.loads(status.stdout)["running"]:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("Runner never became ready")
        trust = {"deviceID": str(uuid.uuid4()), "displayName": "Setup fixture",
                 "publicKey": base64.b64encode(raw).decode()}
        identity = json.loads(run("docker", "exec", "-i", name, "graftty-runner", "trust-client", "--stdin", "--json",
                                  data=json.dumps(trust).encode()))
        host_key = field(b"ssh-ed25519") + field(base64.b64decode(identity["publicKey"]))
        port = run("docker", "port", name, "8801/tcp").decode().strip().split(":")[-1]
        known = key.with_suffix(".hosts")
        known.write_text(f"[127.0.0.1]:{port} ssh-ed25519 {base64.b64encode(host_key).decode()}\n")
        ssh = ["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oIdentitiesOnly=yes", "-oIdentityAgent=none",
               "-oStrictHostKeyChecking=yes", "-oUserKnownHostsFile=" + str(known), "-i", str(key), "-p", port,
               "-s", "fixture@127.0.0.1", "worktree-management@graftty.dev"]
        with subprocess.Popen(ssh, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as transport:
            def request(message):
                transport.stdin.write(field(json.dumps(message).encode()))
                transport.stdin.flush()
                prefix = transport.stdout.read(4)
                if len(prefix) != 4:
                    raise RuntimeError("Runner closed the setup channel")
                size, = struct.unpack(">I", prefix)
                assert 0 < size <= 8 * 1024 * 1024
                reply = json.loads(transport.stdout.read(size))
                if reply["type"] == "error":
                    raise RuntimeError(reply["message"])
                return reply

            try:
                yield name, request
            finally:
                transport.terminate()
    finally:
        subprocess.run(["docker", "rm", "-f", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)


def setup(image):
    with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
        source, read = stack.enter_context(paired_runner(image, Path(directory)))
        dest, write = stack.enter_context(paired_runner(image, Path(directory)))
        assert run("docker", "exec", dest, "id", "-u").strip() == b"10001"
        repo = "/home/runner/projects/setup-fixture"
        origin = "https://example.invalid/fixture/setup-fixture.git"
        run("docker", "exec", source, "git", "init", "-q", "-b", "main", repo)
        run("docker", "exec", source, "git", "-C", repo, "-c", "user.name=Fixture", "-c",
            "user.email=fixture@example.invalid", "commit", "-q", "--allow-empty", "-m", "Synthetic setup test")
        run("docker", "exec", source, "git", "-C", repo, "remote", "add", "origin", origin)
        run("docker", "exec", source, "graftty-runner", "project", "add", repo, "--json")
        run("docker", "exec", source, "sh", "-eu", "-c", """
mkdir -p "$HOME/.claude/skills/setup-marker"
printf '%s\n' '{"model":"sonnet","env":{"EXCLUDED_MARKER":"synthetic-only"}}' > "$HOME/.claude/settings.json"
printf '%s\n' 'Remember the synthetic setup marker.' > "$HOME/.claude/CLAUDE.md"
printf '%s\n' '---' 'name: setup-marker' 'description: A synthetic setup check.' '---' 'Fixture.' > "$HOME/.claude/skills/setup-marker/SKILL.md"
printf '%s\n' 'synthetic-only' > "$HOME/.claude/.credentials.json"
""")

        def action(send, verb, **args):
            return send({"type": "project_setup_action", "projectSetup": {verb: args}})

        origin_key = origin  # Generic HTTPS origins retain their scheme and .git suffix.
        choices = {"origin": origin, "expectedOriginKey": origin_key, "agents": ["claude"]}
        assert action(write, "check", _0=choices)["type"] == "ok"
        export = action(read, "export", repositoryID=repo, originKey=origin_key)["projectSetup"]["exported"]
        upload = action(write, "receive", _0=choices, _1=export["_1"])["projectSetup"]["started"]["_0"]
        offset = 0
        while offset < export["_1"]["size"]:
            encoded = action(read, "read", _0=export["_0"], offset=offset)["projectSetup"]["bytes"]["_0"]
            chunk = base64.b64decode(encoded, validate=True)
            assert chunk and action(write, "append", _0=upload, offset=offset, bytes=encoded)["type"] == "ok"
            offset += len(chunk)
        result = action(write, "finish", _0=upload)
        action(read, "close", _0=export["_0"])
        assert result["type"] == "repositories" and result["repositories"][0]["id"] == repo
        assert b"Claude Code" in run("docker", "exec", dest, "/home/runner/.local/bin/claude", "--version")
        print("Paired checkout and native Claude installation passed as UID 10001.", flush=True)
        # Capture and transfer the user profile over the same authenticated RPCs as Add Worktree.
        def profile_action(send, verb, **args):
            return action(send, "claudeProfile", _0={verb: args})

        profile = profile_action(read, "export", repositoryID=repo, originKey=origin_key)["projectSetup"]["claudeProfile"]
        info = profile["_1"]
        receive = profile_action(write, "receive", repositoryID=repo, originKey=origin_key, info=info)
        profile_id = receive["projectSetup"]["started"]["_0"]
        payload = bytearray()
        while len(payload) < info["size"]:
            encoded = action(read, "read", _0=profile["_0"], offset=len(payload))["projectSetup"]["bytes"]["_0"]
            chunk = base64.b64decode(encoded, validate=True)
            assert chunk and action(write, "append", _0=profile_id, offset=len(payload), bytes=encoded)["type"] == "ok"
            payload.extend(chunk)
        assert hashlib.sha256(payload).hexdigest() == info["sha256"]
        captured = json.loads(payload)
        assert json.loads(base64.b64decode(captured["settings"])) == {"model": "sonnet"}
        assert base64.b64decode(captured["instructions"]).strip() == b"Remember the synthetic setup marker."
        assert [item["path"] for item in captured["skills"]["files"]] == [".claude/skills/setup-marker/SKILL.md"]
        assert profile_action(write, "install", _0=profile_id)["type"] == "ok"
        action(read, "close", _0=profile["_0"])

        created = write({"type": "create_with_agent", "repositoryID": repo, "worktreeName": "child",
                         "branchName": "fixture-child", "launchDefaultAgent": True,
                         "agent": {"provider": "claude", "taskDescription": ""}})
        assert created["type"] == "created", created["type"]
        worktree = created["worktreeID"]
        # Match the actual primary process to the created pane's slot and checkout.
        # The sign-in screen is enough: the test never submits a paid model request.
        probe_process = r"""
for entry in /proc/[0-9]*; do
  test "$(readlink "$entry/cwd" 2>/dev/null)" = "$1" || continue
  test -r "$entry/environ" && test -r "$entry/cmdline" || continue
  tr '\000' '\n' < "$entry/environ" | grep -q '^GRAFTTY_MANAGED_AGENT_ID=.' || continue
  tr '\000' '\n' < "$entry/cmdline" | grep -Fxq -- '--settings' || continue
  tr '\000' '\n' < "$entry/cmdline" | grep -Eq '/claude-profiles/.*/settings.json$' || continue
  case "$(readlink "$entry/exe" 2>/dev/null)" in */claude/*|*/claude) exit 0;; esac
done
exit 1
"""
        for _ in range(100):
            active = subprocess.run(["docker", "exec", dest, "sh", "-c", probe_process, "_", worktree],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if active.returncode == 0:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("The created managed Claude pane did not start its configured native process")
        # Verify the real native marketplace registration after the non-root resource copy.
        inventory = json.loads(run("docker", "exec", dest, "/home/runner/.local/bin/claude", "plugin", "list", "--json"))
        assert any(plugin.get("id") == "graftty@graftty" and plugin.get("enabled") for plugin in inventory)
        # Start a separate normal Graftty shell in that worktree to exercise its startup files.
        run("docker", "exec", dest, "graftty", "pane", "add", worktree)
        probe = """set -e
test -n "$GRAFTTY_CLAUDE_PROFILE"
test "$(command -v claude)" = "$GRAFTTY_CLAUDE_PROFILE/bin/claude"
test ! -e "$HOME/.claude/.credentials.json"
test -r "$GRAFTTY_CLAUDE_PROFILE/.claude/skills/setup-marker/SKILL.md"
test "$(cat "$GRAFTTY_CLAUDE_PROFILE/CLAUDE.md")" = 'Remember the synthetic setup marker.'
claude --version > /tmp/setup-native-version
printf '%s' "$GRAFTTY_CLAUDE_PROFILE" > /tmp/setup-profile
"""
        run("docker", "exec", dest, "graftty", "pane", "send", worktree + ":2", "sh -ec " + shlex.quote(probe))
        for _ in range(100):
            result = subprocess.run(["docker", "exec", dest, "test", "-s", "/tmp/setup-profile"])
            if result.returncode == 0:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("The worktree pane did not load its scoped Claude configuration")
        assert b"Claude Code" in run("docker", "exec", dest, "cat", "/tmp/setup-native-version")
        directory = run("docker", "exec", dest, "cat", "/tmp/setup-profile").decode()
        init = {"type": "control_request", "request_id": "setup-check", "request": {"subtype": "initialize"}}
        stream = run("docker", "exec", "-i", "-w", worktree, dest, "env", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
                     "ANTHROPIC_BASE_URL=http://127.0.0.1:1", directory + "/bin/claude", "--print", "--verbose",
                     "--input-format", "stream-json", "--output-format", "stream-json",
                     data=json.dumps(init).encode() + b"\n")
        responses = [json.loads(line) for line in stream.splitlines() if line]
        reply = next(row["response"] for row in responses if row.get("type") == "control_response")
        assert reply["subtype"] == "success"
        assert "setup-marker" in {entry["name"] for entry in reply["response"]["commands"]}
        print("The native Claude process discovered the copied skill in the managed worktree.", flush=True)


if __name__ == "__main__":
    def timeout(*_):
        raise TimeoutError("Runner setup timed out")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(600)
    setup(sys.argv[1])
