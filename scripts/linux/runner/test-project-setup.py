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
import os
import shlex
import select
import shutil
import socket
import tempfile
import time
import uuid


def run(*command, data=None):
    return subprocess.run(command, input=data, stdout=subprocess.PIPE, check=True, timeout=450).stdout


def field(value):
    return struct.pack(">I", len(value)) + value


def trust_and_connect(scratch, name, port, trust_client):
    """Enroll a fresh client key through the runner's local shell and return the ssh command for its setup channel."""
    key = scratch / name
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key))
    public_key = base64.b64decode(key.with_suffix(".pub").read_text().split()[1])
    prefix = field(b"ssh-ed25519") + struct.pack(">I", 32)
    assert public_key.startswith(prefix) and len(public_key) == len(prefix) + 32
    raw = public_key[len(prefix):]
    trust = {"deviceID": str(uuid.uuid4()), "displayName": "Setup fixture",
             "publicKey": base64.b64encode(raw).decode()}
    identity = json.loads(trust_client(json.dumps(trust).encode()))
    host_key = field(b"ssh-ed25519") + field(base64.b64decode(identity["publicKey"]))
    known = key.with_suffix(".hosts")
    known.write_text(f"[127.0.0.1]:{port} ssh-ed25519 {base64.b64encode(host_key).decode()}\n")
    return ["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oIdentitiesOnly=yes", "-oIdentityAgent=none",
            "-oControlMaster=auto", "-oControlPath=" + str(scratch / f"ssh-{port}"),
            "-oStrictHostKeyChecking=yes", "-oUserKnownHostsFile=" + str(known), "-i", str(key), "-p", str(port),
            "-s", "fixture@127.0.0.1", "worktree-management@graftty.dev"]


@contextmanager
def setup_channel(ssh):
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
            yield request
        finally:
            transport.terminate()


def wait_until_running(status):
    for _ in range(150):
        result = status()
        if result.returncode == 0 and json.loads(result.stdout)["running"]:
            return
        time.sleep(0.2)
    raise RuntimeError("Runner never became ready")


@contextmanager
def paired_runner(image, scratch):
    """A fresh Docker runner. Yields its name, a shell runner as the runner user, and the setup channel."""
    name = "graftty-setup-test-" + uuid.uuid4().hex
    try:
        run("docker", "run", "-d", "--name", name, "-p", "127.0.0.1::8801", image)
        wait_until_running(lambda: subprocess.run(["docker", "exec", name, "graftty-runner", "status", "--json"],
                                                  capture_output=True, timeout=10))
        port = run("docker", "port", name, "8801/tcp").decode().strip().split(":")[-1]
        ssh = trust_and_connect(scratch, name, port, lambda data: run(
            "docker", "exec", "-i", name, "graftty-runner", "trust-client", "--stdin", "--json", data=data))

        def shell(script, *args):
            return run("docker", "exec", name, "sh", "-eu", "-c", script, "_", *args)

        with setup_channel(ssh) as request:
            yield name, shell, request, ssh
    finally:
        subprocess.run(["docker", "rm", "-f", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)


def check_worktree_drawing(container, worktree, ssh, request):
    report = {"purpose": {"title": "Draw a flower", "context": "Exercise runner images."},
              "now": {"summary": "Sent the flower drawing."}, "emoji": "🌼",
              "icon": "<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='20' fill='primary'/></svg>",
              "iconDescription": "a round flower"}
    run("docker", "exec", "-i", "-w", worktree, "-e", "CLAUDE_CODE_SESSION_ID=" + str(uuid.uuid4()),
        container, "graftty", "context", "update", "--stdin", data=json.dumps(report).encode())
    # Fetch the same advertised revision a Mac or mobile sidebar would request.
    with subprocess.Popen([*ssh[:-1], "panes-state-v2@graftty.dev"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as viewer:
        try:
            deadline = time.monotonic() + 30
            buffer = bytearray()
            while time.monotonic() < deadline:
                if not select.select([viewer.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                    break
                chunk = os.read(viewer.stdout.fileno(), 65536)
                if not chunk:
                    break
                buffer.extend(chunk)
                while len(buffer) >= 4:
                    size, = struct.unpack_from(">I", buffer)
                    assert 0 < size <= 8 * 1024 * 1024
                    if len(buffer) < size + 4:
                        break
                    snapshot = json.loads(buffer[4:size + 4])
                    del buffer[:size + 4]
                    for tree in snapshot["worktrees"]:
                        revision = (tree.get("sidebar") or {}).get("drawingRevision")
                        if tree["path"] == worktree and revision:
                            reply = request({"type": "worktree_icon", "worktreeID": worktree, "revision": revision})
                            png = base64.b64decode(reply["imageData"], validate=True)
                            assert png[:8] == b"\x89PNG\r\n\x1a\n" and struct.unpack(">II", png[16:24]) == (384, 256)
                            print("Paired sidebar received the runner’s 384 × 256 worktree drawing.", flush=True)
                            return
        finally:
            viewer.terminate()
    raise RuntimeError("The runner did not advertise the reported drawing")


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


@contextmanager
def local_runner(binary, scratch):
    """A graftty-runner on this machine as the setup source, the role "This Mac" plays in Add Worktree.

    Its home, state and sockets live under the scratch directory, so it never reads or
    changes the operator's real configuration or a running Graftty."""
    home = scratch / "source-home"
    home.mkdir()
    # XDG_DATA_HOME and XDG_RUNTIME_DIR would otherwise place Linux state beside the operator's real Graftty.
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(("CLAUDE", "CODEX", "GRAFTTY", "XDG_"))}
    environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home))
    log_path = scratch / "source-runner.log"
    server = None
    runtime = Path(tempfile.mkdtemp(prefix="gsr", dir="/tmp"))  # Unix socket paths must stay short.
    try:
        paths = ["--state-directory", str(scratch / "source-state"), "--runtime-directory", str(runtime)]
        ssh_port = free_port()
        with open(log_path, "wb") as log:
            server = subprocess.Popen([binary, "serve", *paths, "--bind-address", "127.0.0.1", "--ssh-port", str(ssh_port),
                                       "--http-port", str(free_port())], env=environment, stdout=log, stderr=subprocess.STDOUT)

        def status():
            if server.poll() is not None:
                raise RuntimeError(f"The local graftty-runner exited with status {server.returncode}")
            return subprocess.run([binary, "status", *paths, "--json"], env=environment, capture_output=True, timeout=10)

        wait_until_running(status)
        ssh = trust_and_connect(scratch, "local-source", ssh_port, lambda data: subprocess.run(
            [binary, "trust-client", *paths, "--stdin", "--json"], input=data, env=environment,
            stdout=subprocess.PIPE, check=True, timeout=60).stdout)

        def shell(script, *args):
            if script.startswith("graftty-runner "):
                command = [binary, *shlex.split(script)[1:], *paths]
                return subprocess.run(command, env=environment, stdout=subprocess.PIPE, check=True, timeout=120).stdout
            return subprocess.run(["sh", "-eu", "-c", script, "_", *args], env=environment,
                                  stdout=subprocess.PIPE, check=True, timeout=120).stdout

        with setup_channel(ssh) as request:
            yield home, shell, request
    except Exception:
        # The scratch directory, and this log with it, is removed on the way out.
        if log_path.exists():
            sys.stderr.write("Local graftty-runner log:\n" + log_path.read_text(errors="replace")[-8000:] + "\n")
        raise
    finally:
        if server:
            server.terminate()
            try:
                server.wait(timeout=20)
            except subprocess.TimeoutExpired:
                server.kill()
        shutil.rmtree(runtime, ignore_errors=True)


SYNTHETIC_PROFILE = """
mkdir -p "$HOME/.claude/skills/setup-marker" "$HOME/.agents/skills/linked-marker"
printf '%s\\n' '{"model":"sonnet","env":{"EXCLUDED_MARKER":"synthetic-only"}}' > "$HOME/.claude/settings.json"
printf '%s\\n' 'Remember the synthetic setup marker.' > "$HOME/.claude/CLAUDE.md"
printf '%s\\n' '---' 'name: setup-marker' 'description: A synthetic setup check.' '---' 'Fixture.' > "$HOME/.claude/skills/setup-marker/SKILL.md"
printf '%s\\n' '---' 'name: linked-marker' 'description: A synthetic linked skill check.' '---' 'Fixture.' > "$HOME/.agents/skills/linked-marker/SKILL.md"
# The skills CLI installs into ~/.agents/skills and links each agent's skill directory there.
ln -s ../../.agents/skills/linked-marker "$HOME/.claude/skills/linked-marker"
# A skill that cannot be copied is skipped and listed; the rest still reach the runner.
mkdir -p "$HOME/.claude/skills/credential-marker"
printf '%s\\n' '---' 'name: credential-marker' 'description: Never copied.' '---' 'Fixture.' > "$HOME/.claude/skills/credential-marker/SKILL.md"
printf '%s\\n' 'synthetic-only' > "$HOME/.claude/skills/credential-marker/.env"
printf '%s\\n' 'synthetic-only' > "$HOME/.claude/.credentials.json"
"""


def copy_claude_configuration(real_home, home):
    """Copy only what a Claude profile export reads, keeping links exactly as the operator has them."""
    for relative in (".claude/skills", ".agents/skills", ".claude/settings.json", ".claude/CLAUDE.md"):
        source = real_home / relative
        target = home / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir() and not source.is_symlink():
            shutil.copytree(source, target, symlinks=True)
        elif source.exists() or source.is_symlink():
            shutil.copy2(source, target, follow_symlinks=False)
    # Absolute links into the real home must keep pointing into the copied home,
    # whether they spell the home as given or through its resolved path.
    spellings = sorted({str(real_home.absolute()), str(real_home.resolve())}, key=len, reverse=True)
    for link in [path for path in home.rglob("*") if path.is_symlink()]:
        destination = os.readlink(link)
        spelling = next((prefix for prefix in spellings if destination.startswith(prefix + "/")), None)
        if spelling:
            link.unlink()
            link.symlink_to(str(home) + destination[len(spelling):])


def expected_skills(home):
    """Directory and command names of each user skill Claude Code itself would load."""
    root = home / ".claude/skills"
    skills = {}
    for entry in sorted(root.iterdir()) if root.is_dir() else []:
        manifest = entry / "SKILL.md"
        if entry.name.startswith(".") or not manifest.is_file():
            continue
        name = entry.name
        lines = manifest.read_text(errors="replace").splitlines()
        # Only a leading frontmatter block names the skill; a body line never does.
        for line in lines[1:] if lines and lines[0].strip() == "---" else []:
            if line.strip() == "---":
                break
            if line.startswith("name:"):
                name = line.split(":", 1)[1].strip().strip("\"'")
        skills[entry.name] = name
    return skills


def setup(image, local_binary=None, real_home=None):
    with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
        scratch = Path(directory).resolve()
        if local_binary:
            source_home, source_shell, read = stack.enter_context(local_runner(local_binary, scratch))
            repo = str(source_home / "projects/setup-fixture")
        else:
            _, source_shell, read, _ = stack.enter_context(paired_runner(image, scratch))
            source_home, repo = None, "/home/runner/projects/setup-fixture"
        dest, _, write, dest_ssh = stack.enter_context(paired_runner(image, scratch))
        assert run("docker", "exec", dest, "id", "-u").strip() == b"10001"
        origin = "https://example.invalid/fixture/setup-fixture.git"
        source_shell("""git init -q -b main "$1"
git -C "$1" config user.name Fixture
git -C "$1" config user.email fixture@example.invalid
git -C "$1" commit -q --allow-empty -m 'Synthetic setup test'
git -C "$1" remote add origin "$2"
""", repo, origin)
        source_shell("graftty-runner project add " + shlex.quote(repo) + " --json")
        if real_home:
            copy_claude_configuration(real_home, source_home)
            skills = expected_skills(source_home)
        else:
            source_shell(SYNTHETIC_PROFILE)
            skills = {"linked-marker": "linked-marker", "setup-marker": "setup-marker"}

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
        assert result["type"] == "repositories"
        dest_repo = result["repositories"][0]["id"]
        assert dest_repo == "/home/runner/projects/setup-fixture", dest_repo
        assert b"Claude Code" in run("docker", "exec", dest, "/home/runner/.local/bin/claude", "--version")
        print("Paired checkout and native Claude installation passed as UID 10001.", flush=True)
        # Capture and transfer the user profile over the same authenticated RPCs as Add Worktree.
        def profile_action(send, verb, **args):
            return action(send, "claudeProfile", _0={verb: args})

        # Use native Claude on both fresh runners. Keep the optional local-source
        # mode isolated from provider binaries and profiles on the operator's Mac.
        if not local_binary:
            assert action(read, "check", _0=choices)["type"] == "repositories"
            source_shell("""mkdir -p "$HOME/flowers/.claude-plugin" "$HOME/flowers/orchid/.claude-plugin" "$HOME/flowers/violet/skills/quiet-flower"
printf '%s' '{"name":"flowers","owner":{"name":"Fixture"},"plugins":[{"name":"orchid","source":"./orchid"},{"name":"violet","source":"./violet"}]}' > "$HOME/flowers/.claude-plugin/marketplace.json"
printf '%s' '{"name":"orchid","version":"1.0.0","description":"Synthetic plugin"}' > "$HOME/flowers/orchid/.claude-plugin/plugin.json"
printf '%s\n' '---' 'name: quiet-flower' 'description: A disabled plugin fixture.' '---' 'Fixture.' > "$HOME/flowers/violet/skills/quiet-flower/SKILL.md"
"$HOME/.local/bin/claude" plugin marketplace add "$HOME/flowers"
"$HOME/.local/bin/claude" plugin install orchid@flowers --scope user
"$HOME/.local/bin/claude" plugin install violet@flowers --scope user
"$HOME/.local/bin/claude" plugin disable violet@flowers --scope user
""")
        selection = {"provider": "claude"} if not local_binary else {}
        transfer = action(read, "exportEnvironment", repositoryID=repo, originKey=origin_key, **selection)["projectSetup"]["exportedEnvironment"]
        metadata = {key: transfer["_1"][key] for key in ("size", "sha256")}
        target = action(write, "receiveEnvironment", repositoryID=dest_repo, originKey=origin_key, info=metadata)["projectSetup"]["started"]["_0"]
        offset = 0
        while offset < metadata["size"]:
            encoded = action(read, "read", _0=transfer["_0"], offset=offset)["projectSetup"]["bytes"]["_0"]
            assert action(write, "append", _0=target, offset=offset, bytes=encoded)["type"] == "ok"
            offset += len(base64.b64decode(encoded, validate=True))
        assert action(write, "installEnvironment", _0=target)["type"] == "ok"
        if not local_binary and not real_home:
            assert [item["name"] for item in transfer["_1"].get("skipped", [])] == ["credential-marker"]
        action(read, "close", _0=transfer["_0"])
        if not local_binary and not real_home:
            for name in skills:
                run("docker", "exec", dest, "test", "-r", f"/home/runner/.claude/skills/{name}/SKILL.md")

        profile = profile_action(read, "export", repositoryID=repo, originKey=origin_key)["projectSetup"]["claudeProfile"]
        info = profile["_1"]
        skipped = {entry["name"]: entry["reason"] for entry in info.get("skipped", [])}
        for name, reason in sorted(skipped.items()):
            print(f"Skipped Claude skill {name}: {reason}", flush=True)
        if real_home:
            skills = {directory: name for directory, name in skills.items() if directory not in skipped}
        else:
            assert sorted(skipped) == ["credential-marker"], skipped
        # Like the client, send the runner only the size and digest.
        info = {"size": info["size"], "sha256": info["sha256"]}
        receive = profile_action(write, "receive", repositoryID=dest_repo, originKey=origin_key, info=info)
        profile_id = receive["projectSetup"]["started"]["_0"]
        payload = bytearray()
        while len(payload) < info["size"]:
            encoded = action(read, "read", _0=profile["_0"], offset=len(payload))["projectSetup"]["bytes"]["_0"]
            chunk = base64.b64decode(encoded, validate=True)
            assert chunk and action(write, "append", _0=profile_id, offset=len(payload), bytes=encoded)["type"] == "ok"
            payload.extend(chunk)
        assert hashlib.sha256(payload).hexdigest() == info["sha256"]
        captured = json.loads(payload)
        captured_skills = {item["path"].split("/")[2] for item in captured["skills"]["files"]}
        assert captured_skills == set(skills), (sorted(captured_skills), sorted(skills))
        if not real_home:
            assert json.loads(base64.b64decode(captured["settings"])) == {"model": "sonnet"}
            assert base64.b64decode(captured["instructions"]).strip() == b"Remember the synthetic setup marker."
            assert sorted(item["path"] for item in captured["skills"]["files"]) == [
                ".claude/skills/linked-marker/SKILL.md", ".claude/skills/setup-marker/SKILL.md"]
        print(f"Exported {len(skills)} Claude skills from the source and installed them on the runner.", flush=True)
        assert profile_action(write, "install", _0=profile_id)["type"] == "ok"
        action(read, "close", _0=profile["_0"])

        created = write({"type": "create_with_agent", "repositoryID": dest_repo, "worktreeName": "child",
                         "branchName": "fixture-child", "launchDefaultAgent": True,
                         "agent": {"provider": "claude", "taskDescription": ""}})
        assert created["type"] == "created", created["type"]
        worktree = created["worktreeID"]
        assert run("docker", "exec", dest, "git", "-C", worktree, "var", "GIT_AUTHOR_IDENT").startswith(b"Fixture <fixture@example.invalid>")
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
        check_worktree_drawing(dest, worktree, dest_ssh, write)
        # Verify the real native marketplace registration after the non-root resource copy.
        inventory = json.loads(run("docker", "exec", dest, "/home/runner/.local/bin/claude", "plugin", "list", "--json"))
        assert any(plugin.get("id") == "graftty@graftty" and plugin.get("enabled") for plugin in inventory)
        if not local_binary:
            assert any(plugin.get("id") == "orchid@flowers" and plugin.get("enabled") for plugin in inventory)
            assert any(plugin.get("id") == "violet@flowers" and plugin.get("enabled") is False for plugin in inventory)
        # Start a separate normal Graftty shell in that worktree to exercise its startup files.
        run("docker", "exec", dest, "graftty", "pane", "add", worktree)
        probe = """set -e
test -n "$GRAFTTY_CLAUDE_PROFILE"
test "$(command -v claude)" = "$GRAFTTY_CLAUDE_PROFILE/bin/claude"
test ! -e "$HOME/.claude/.credentials.json"
test ! -e "$GRAFTTY_CLAUDE_PROFILE/.claude/skills/credential-marker"
for skill in "$@"; do test -r "$GRAFTTY_CLAUDE_PROFILE/.claude/skills/$skill/SKILL.md"; done
claude --version > /tmp/setup-native-version
printf '%s' "$GRAFTTY_CLAUDE_PROFILE" > /tmp/setup-profile
"""
        run("docker", "exec", dest, "graftty", "pane", "send", worktree + ":2",
            "sh -ec " + shlex.quote(probe) + " _ " + " ".join(shlex.quote(name) for name in skills))
        for _ in range(100):
            result = subprocess.run(["docker", "exec", dest, "test", "-s", "/tmp/setup-profile"])
            if result.returncode == 0:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("The worktree pane did not load its scoped Claude configuration")
        assert b"Claude Code" in run("docker", "exec", dest, "cat", "/tmp/setup-native-version")
        directory = run("docker", "exec", dest, "cat", "/tmp/setup-profile").decode()
        if not real_home:
            assert run("docker", "exec", dest, "cat", directory + "/CLAUDE.md").strip() == b"Remember the synthetic setup marker."
        init = {"type": "control_request", "request_id": "setup-check", "request": {"subtype": "initialize"}}
        stream = run("docker", "exec", "-i", "-w", worktree, dest, "env", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
                     "ANTHROPIC_BASE_URL=http://127.0.0.1:1", directory + "/bin/claude", "--print", "--verbose",
                     "--input-format", "stream-json", "--output-format", "stream-json",
                     data=json.dumps(init).encode() + b"\n")
        responses = [json.loads(line) for line in stream.splitlines() if line]
        reply = next(row["response"] for row in responses if row.get("type") == "control_response")
        assert reply["subtype"] == "success"
        discovered = {entry["name"] for entry in reply["response"]["commands"]}
        missing = set(skills.values()) - discovered
        assert not missing, f"Native Claude did not load copied skills: {sorted(missing)}"
        print(f"The native Claude process discovered all {len(skills)} copied skills in the managed worktree.", flush=True)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", help="graftty-runner image for the destination, and the source unless --local-source")
    parser.add_argument("--local-source", metavar="GRAFTTY_RUNNER",
                        help="serve the source from this local graftty-runner binary instead of a container")
    parser.add_argument("--copy-claude-config-from", metavar="HOME", type=Path,
                        help="with --local-source, copy this home's Claude skills, settings and CLAUDE.md into the "
                             "source's private home instead of the synthetic profile; nothing is written back")
    options = parser.parse_args()
    real_home = options.copy_claude_config_from.expanduser().absolute() if options.copy_claude_config_from else None
    if real_home and not options.local_source:
        parser.error("--copy-claude-config-from requires --local-source")
    if real_home and not real_home.is_dir():
        parser.error(f"--copy-claude-config-from: {real_home} is not a directory")

    def timeout(*_):
        raise TimeoutError("Runner setup timed out")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(600)
    setup(options.image, options.local_source, real_home)
