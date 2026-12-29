#!/usr/bin/env python3
"""Exercise zmx client/daemon compatibility across a vendored upgrade."""

from __future__ import annotations

import argparse
from collections.abc import Callable
import fcntl
import os
import re
import resource
import select
import selectors
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path


def terminate_on_signal(signum: int, _frame: object) -> None:
    raise SystemExit(128 + signum)


def window_size(rows: int, cols: int, xpixel: int, ypixel: int) -> bytes:
    return struct.pack("HHHH", rows, cols, xpixel, ypixel)


def daemon_log_text(directory: Path) -> str:
    return "\n".join(
        path.read_text(errors="replace")
        for path in (directory / "logs").glob("*.log")
    )


def wait_for_log_count(
    directory: Path,
    marker: str,
    expected_count: int,
    timeout: float = 3.0,
) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if daemon_log_text(directory).count(marker) >= expected_count:
            return
        time.sleep(0.02)
    raise AssertionError(
        f"daemon log never reached {expected_count} occurrences of {marker!r}"
    )


def terminate_process(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=2)


def read_process_until(
    process: subprocess.Popen[bytes], marker: str, timeout: float
) -> str:
    if process.stdout is None:
        raise AssertionError("process stdout is unavailable")
    marker_bytes = marker.encode()
    output = bytearray()
    fd = process.stdout.fileno()
    os.set_blocking(fd, False)
    selector = selectors.DefaultSelector()
    selector.register(fd, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout
    try:
        while marker_bytes not in output and time.monotonic() < deadline:
            for _, _ in selector.select(timeout=0.05):
                while True:
                    try:
                        chunk = os.read(fd, 65536)
                    except BlockingIOError:
                        break
                    if not chunk:
                        break
                    output.extend(chunk)
            if process.poll() is not None:
                break
    finally:
        selector.close()

    decoded = output.decode(errors="replace")
    if marker not in decoded:
        raise AssertionError(
            f"process pid {process.pid} never emitted {marker!r}; output={decoded!r}"
        )
    return decoded


IPC_HEADER = struct.Struct("<Q")


def send_ipc(sock: socket.socket, tag: int, payload: bytes) -> None:
    header = tag | (len(payload) << 8)
    sock.sendall(IPC_HEADER.pack(header) + payload)


def read_ipc_output_until(
    sock: socket.socket, marker: str, timeout: float = 5.0
) -> str:
    marker_bytes = marker.encode()
    messages = read_ipc_frames_until(
        sock,
        lambda frames: marker_bytes
        in b"".join(payload for tag, payload in frames if tag == 1),
        f"output marker {marker!r}",
        timeout,
    )
    output = b"".join(payload for tag, payload in messages if tag == 1)
    decoded = output.decode(errors="replace")
    return decoded


def read_ipc_frames_until(
    sock: socket.socket,
    predicate: Callable[[list[tuple[int, bytes]]], bool],
    description: str,
    timeout: float = 5.0,
) -> list[tuple[int, bytes]]:
    framed = bytearray()
    messages: list[tuple[int, bytes]] = []
    sock.setblocking(False)
    selector = selectors.DefaultSelector()
    selector.register(sock, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout
    try:
        while not predicate(messages):
            if time.monotonic() >= deadline:
                break
            for _, _ in selector.select(timeout=0.05):
                try:
                    chunk = sock.recv(65536)
                except BlockingIOError:
                    continue
                if not chunk:
                    break
                framed.extend(chunk)
                while len(framed) >= IPC_HEADER.size:
                    (header,) = IPC_HEADER.unpack_from(framed)
                    tag = header & 0xFF
                    payload_len = (header >> 8) & 0xFFFF_FFFF
                    message_len = IPC_HEADER.size + payload_len
                    if len(framed) < message_len:
                        break
                    payload = bytes(framed[IPC_HEADER.size:message_len])
                    del framed[:message_len]
                    messages.append((tag, payload))
    finally:
        selector.close()

    if not predicate(messages):
        raise AssertionError(
            f"raw IPC client never received {description}; "
            f"tags={[tag for tag, _ in messages]!r}"
        )
    return messages


class Attach:
    def __init__(
        self,
        binary: Path,
        env: dict[str, str],
        session: str,
        *,
        rows: int,
        cols: int,
        xpixel: int,
        ypixel: int,
        snapshot: bool = False,
        replay_grid: bool = False,
        separate_output: bool = False,
    ) -> None:
        input_master, input_slave = os.openpty()
        output_master, output_slave = (
            os.openpty() if separate_output else (input_master, input_slave)
        )
        for master in {input_master, output_master}:
            fcntl.ioctl(master, termios.TIOCSWINSZ, window_size(rows, cols, xpixel, ypixel))
            os.set_blocking(master, False)

        def child_setup() -> None:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        try:
            attach_args = [str(binary), "attach"]
            if snapshot:
                attach_args.append("--snapshot")
            if replay_grid:
                attach_args.append("--replay-grid")
            attach_args.extend((session, "/bin/sh"))
            self.process = subprocess.Popen(
                attach_args,
                stdin=input_slave,
                stdout=output_slave,
                stderr=output_slave,
                env=env,
                close_fds=True,
                preexec_fn=child_setup,
            )
        except BaseException:
            os.close(input_master)
            if output_master != input_master:
                os.close(output_master)
            raise
        finally:
            os.close(input_slave)
            if output_slave != input_slave:
                os.close(output_slave)
        self.input_master = input_master
        self.master = output_master
        self.output = bytearray()

    def write(self, command: str) -> None:
        os.write(self.input_master, command.encode())

    def resize(
        self,
        *,
        rows: int,
        cols: int,
        xpixel: int,
        ypixel: int,
    ) -> None:
        fcntl.ioctl(
            self.input_master,
            termios.TIOCSWINSZ,
            window_size(rows, cols, xpixel, ypixel),
        )
        if self.master != self.input_master:
            fcntl.ioctl(
                self.master,
                termios.TIOCSWINSZ,
                window_size(rows, cols, xpixel, ypixel),
            )

    def wait_for(self, marker: str, timeout: float = 8.0) -> str:
        marker_bytes = marker.encode()
        deadline = time.monotonic() + timeout
        selector = selectors.DefaultSelector()
        selector.register(self.master, selectors.EVENT_READ)
        try:
            while marker_bytes not in self.output and time.monotonic() < deadline:
                if self.process.poll() is not None:
                    self._drain()
                    break
                for _, _ in selector.select(timeout=0.1):
                    self._drain()
        finally:
            selector.close()
        decoded = self.output.decode(errors="replace")
        if marker not in decoded:
            raise AssertionError(
                f"attach pid {self.process.pid} never emitted {marker!r}, "
                f"exit={self.process.poll()}, output tail={decoded[-2048:]!r}"
            )
        return decoded

    def _drain(self) -> None:
        while True:
            try:
                data = os.read(self.master, 65536)
            except BlockingIOError:
                return
            except OSError:
                return
            if not data:
                return
            self.output.extend(data)

    def clear_output(self) -> None:
        self._drain()
        self.output.clear()

    def drain_for(self, duration: float) -> str:
        deadline = time.monotonic() + duration
        selector = selectors.DefaultSelector()
        selector.register(self.master, selectors.EVENT_READ)
        try:
            while time.monotonic() < deadline:
                for _, _ in selector.select(timeout=0.05):
                    self._drain()
        finally:
            selector.close()
        return self.output.decode(errors="replace")

    def assert_raw_output(self) -> None:
        output_flags = termios.tcgetattr(self.master)[1]
        if output_flags & termios.OPOST:
            raise AssertionError(
                "snapshot attach left PTY output processing enabled; binary bytes may be rewritten"
            )

    def terminate_client(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        os.close(self.master)
        if self.input_master != self.master:
            os.close(self.input_master)


def zmx_env(directory: Path) -> dict[str, str]:
    env = dict(os.environ)
    env["ZMX_DIR"] = str(directory)
    env["SHELL"] = "/bin/sh"
    env.setdefault("TERM", "xterm-256color")
    env.pop("ZMX_SESSION", None)
    return env


def list_sessions(binary: Path, env: dict[str, str]) -> set[str]:
    result = subprocess.run(
        [str(binary), "list", "--short"],
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=3,
        check=False,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or "no stderr"
        raise RuntimeError(
            f"{binary} list failed with exit {result.returncode}: {detail}"
        )
    return {line.strip() for line in result.stdout.splitlines() if line.strip()}


def wait_for_session(
    binary: Path,
    env: dict[str, str],
    session: str,
    timeout: float = 8.0,
) -> None:
    # First wait for a shell acknowledgement or snapshot header. A list
    # probe between bind and listen can unlink a just-created socket as stale.
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            sessions = list_sessions(binary, env)
            last_error = None
            if session in sessions:
                return
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            last_error = error
        time.sleep(0.05)
    error = AssertionError(f"session {session!r} never appeared")
    if last_error is not None:
        raise error from last_error
    raise error


def kill_session(
    daemon_binary: Path,
    candidate: Path,
    legacy: Path,
    env: dict[str, str],
    session: str,
) -> None:
    last_probe_error: Exception | None = None
    binaries = tuple(dict.fromkeys((daemon_binary, candidate, legacy)))
    for binary in binaries:
        try:
            subprocess.run(
                [str(binary), "kill", "--force", session],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3,
                check=False,
            )
        except subprocess.TimeoutExpired:
            continue
        try:
            # Only the CLI that created the daemon is authoritative about
            # whether its session still exists. A cross-version client may
            # successfully return an empty list because it cannot interpret
            # the daemon, which is not proof that cleanup succeeded.
            if session not in list_sessions(daemon_binary, env):
                return
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            last_probe_error = error
            continue
    cleanup_error = RuntimeError(
        f"could not stop zmx session {session!r}; preserving {env['ZMX_DIR']} for cleanup"
    )
    if last_probe_error is not None:
        raise cleanup_error from last_probe_error
    raise cleanup_error


def cleanup_case(
    directory: Path,
    env: dict[str, str],
    session: str,
    daemon_binary: Path,
    candidate: Path,
    legacy: Path,
    *attaches: Attach | None,
) -> None:
    errors: list[Exception] = []
    for attach in attaches:
        if attach is None:
            continue
        try:
            attach.terminate_client()
        except Exception as error:
            errors.append(error)

    try:
        kill_session(daemon_binary, candidate, legacy, env, session)
    except Exception as error:
        errors.append(error)
    else:
        shutil.rmtree(directory, ignore_errors=True)

    if errors:
        raise RuntimeError(
            f"zmx compatibility cleanup failed; scope retained at {directory}"
        ) from errors[0]


def make_scope() -> tuple[Path, dict[str, str]]:
    directory = Path(tempfile.mkdtemp(prefix="zmx-compat-", dir="/tmp"))
    return directory, zmx_env(directory)


def prepare_shell(attach: Attach) -> None:
    # The marker is assembled by printf so the terminal's command echo cannot
    # satisfy the wait before the shell has actually executed it.
    attach.write("printf '__SHELL_%s__\\n' READY\n")
    attach.wait_for("__SHELL_READY__")
    attach.write("stty -echo; printf '__NOECHO_%s__\\n' READY\n")
    attach.wait_for("__NOECHO_READY__")
    attach.clear_output()


def assert_grid(attach: Attach, rows: int, cols: int, marker: str) -> None:
    # Finish the external command before printing the marker, so shell job
    # control diagnostics cannot land between the marker and its grid.
    attach.write(f"printf '%s:%s\\n' {shlex.quote(marker)} \"$(stty size)\"\n")
    output = attach.wait_for(f"{marker}:{rows} {cols}")
    if f"{marker}:{rows} {cols}" not in output:
        raise AssertionError(f"wrong grid after cross-version resize: {output!r}")


def assert_winsize(
    attach: Attach,
    rows: int,
    cols: int,
    xpixel: int,
    ypixel: int,
    marker: str,
) -> None:
    code = (
        "import fcntl,struct,termios;"
        "r,c,x,y=struct.unpack('HHHH',fcntl.ioctl(0,termios.TIOCGWINSZ,"
        "struct.pack('HHHH',0,0,0,0)));"
        f"print('{marker}:%d:%d:%d:%d' % (r,c,x,y))"
    )
    attach.write(f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n")
    expected = f"{marker}:{rows}:{cols}:{xpixel}:{ypixel}"
    output = attach.wait_for(expected)
    if expected not in output:
        raise AssertionError(f"wrong winsize after cross-version resize: {output!r}")


def old_daemon_new_client(
    legacy: Path, candidate: Path, expect_cross_version_pixels: bool
) -> None:
    directory, env = make_scope()
    session = "compat-old-daemon"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            legacy,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(legacy, env, session)
        first.write("export GRAFTTY_COMPAT_MARKER=old-daemon\nprintf 'OLD_READY\\n'\n")
        first.wait_for("OLD_READY")
        first.terminate_client()
        first = None

        second = Attach(
            candidate,
            env,
            session,
            rows=30,
            cols=100,
            xpixel=1000,
            ypixel=600,
        )
        prepare_shell(second)
        second.write("printf 'STATE:%s\\n' \"$GRAFTTY_COMPAT_MARKER\"\n")
        second.wait_for("STATE:old-daemon")
        second.resize(rows=37, cols=111, xpixel=1234, ypixel=777)
        time.sleep(0.2)
        assert_grid(second, 37, 111, "OLD_GRID")
        if expect_cross_version_pixels:
            assert_winsize(second, 37, 111, 1234, 777, "OLD_WINSIZE")

        logs = daemon_log_text(directory)
        if "unknown IPC tag=24" in logs:
            raise AssertionError("new client sent PixelSize before an old daemon advertised support")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            legacy,
            candidate,
            legacy,
            first,
            second,
        )


def new_daemon_old_client(
    legacy: Path, candidate: Path, expect_cross_version_pixels: bool
) -> None:
    directory, env = make_scope()
    session = "compat-new-daemon"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=25,
            cols=81,
            xpixel=810,
            ypixel=500,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        first.write("export GRAFTTY_COMPAT_MARKER=new-daemon\nprintf 'NEW_READY\\n'\n")
        first.wait_for("NEW_READY")
        first.terminate_client()
        first = None

        second = Attach(
            legacy,
            env,
            session,
            rows=28,
            cols=90,
            xpixel=900,
            ypixel=560,
        )
        prepare_shell(second)
        second.write("printf 'STATE:%s\\n' \"$GRAFTTY_COMPAT_MARKER\"\n")
        second.wait_for("STATE:new-daemon")
        second.resize(rows=39, cols=112, xpixel=1240, ypixel=780)
        time.sleep(0.2)
        assert_grid(second, 39, 112, "NEW_GRID")
        if expect_cross_version_pixels:
            assert_winsize(second, 39, 112, 1240, 780, "NEW_WINSIZE")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            second,
        )


def new_daemon_kitty_image_replays_to_old_client(legacy: Path, candidate: Path) -> None:
    """A session holding a Kitty image still replays to an older snapshot decoder."""
    directory, env = make_scope()
    session = "compat-kitty-image"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(candidate, env, session, rows=24, cols=80, xpixel=800, ypixel=480)
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        # Transmit and place a 1x1 RGB image, then print a marker after it.
        first.write(
            "printf '\\033_Ga=T,f=24,s=1,v=1;AAAA\\033\\\\'; "
            "printf '__KITTY_%s__\\n' PLACED\n"
        )
        first.wait_for("__KITTY_PLACED__")
        first.terminate_client()
        first = None

        second = Attach(legacy, env, session, rows=24, cols=80, xpixel=800, ypixel=480)
        replay = second.wait_for("__KITTY_PLACED__")
        if "__KITTY_PLACED__" not in replay:
            raise AssertionError(f"old client lost the replay after a Kitty image: {replay!r}")
        prepare_shell(second)
    finally:
        cleanup_case(directory, env, session, candidate, candidate, legacy, first, second)


def new_client_new_daemon_pixels(legacy: Path, candidate: Path) -> None:
    directory, env = make_scope()
    session = "compat-pixels"
    attach: Attach | None = None
    try:
        attach = Attach(
            candidate,
            env,
            session,
            rows=31,
            cols=101,
            xpixel=1313,
            ypixel=919,
        )
        prepare_shell(attach)
        wait_for_session(candidate, env, session)
        attach.resize(rows=31, cols=101, xpixel=1515, ypixel=929)
        time.sleep(0.2)

        assert_winsize(attach, 31, 101, 1515, 929, "PIXELS")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            attach,
        )


def new_daemon_snapshots_first_regular_attach(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-snapshot-first-regular"
    attach: Attach | None = None
    try:
        attach = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(attach)
        wait_for_session(candidate, env, session)
        if "serialize terminal snapshot bytes=" not in daemon_log_text(directory):
            raise AssertionError("first regular attach did not receive a snapshot")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            attach,
        )


def new_daemon_streams_snapshot(legacy: Path, candidate: Path) -> None:
    directory, env = make_scope()
    session = "compat-snapshot"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        first.write("printf '__SNAPSHOT_%s__\\n' READY\n")
        first.wait_for("__SNAPSHOT_READY__")
        first.terminate_client()
        first = None

        second = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
            snapshot=True,
            separate_output=True,
        )
        second.wait_for("GHOSTSNP")
        second.assert_raw_output()
        second.write("printf '__SNAPSHOT_LIVE_%s__\\n' READY\n")
        second.wait_for("__SNAPSHOT_LIVE_READY__")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            second,
        )


def new_daemon_orders_snapshot_before_active_output(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-snapshot-race"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        # Keep one foreground job for the entire race. A shell loop handing
        # the terminal to a new sleep process each tick can miss Ctrl+C.
        producer = (
            "import itertools, time\n"
            "try:\n"
            "    for i in itertools.count():\n"
            "        print(f'__RACE_{i}__', flush=True)\n"
            "        time.sleep(0.01)\n"
            "except KeyboardInterrupt:\n"
            "    pass"
        )
        first.write(
            f"{shlex.quote(sys.executable)} -c {shlex.quote(producer)} "
            "&& printf '__RACE_%s__\\n' STOPPED\n"
        )
        first.wait_for("__RACE_1__")
        wait_for_session(candidate, env, session)
        first.terminate_client()
        first = None

        second = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
            snapshot=True,
            separate_output=True,
        )
        second.wait_for("GHOSTSNP")
        if not bytes(second.output).startswith(b"GHOSTSNP"):
            raise AssertionError("live PTY output preceded the snapshot envelope")
        second.write("\x03")
        second.wait_for("__RACE_STOPPED__")
        second.write("printf '__RACE_LIVE_%s__\\n' READY\n")
        second.wait_for("__RACE_LIVE_READY__")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            second,
        )


def new_daemon_snapshots_first_attach(legacy: Path, candidate: Path) -> None:
    directory, env = make_scope()
    session = "compat-snapshot-first"
    attach: Attach | None = None
    try:
        attach = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
            snapshot=True,
            separate_output=True,
        )
        attach.wait_for("GHOSTSNP")
        wait_for_session(candidate, env, session)
        if not bytes(attach.output).startswith(b"GHOSTSNP"):
            raise AssertionError("snapshot stream was prefixed by non-snapshot output")
        attach.write("printf '__FIRST_LIVE_%s__\\n' READY\n")
        attach.wait_for("__FIRST_LIVE_READY__")
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            attach,
        )


def new_daemon_preserves_tail_output(
    legacy: Path,
    candidate: Path,
    tail_binary: Path,
    label: str,
) -> None:
    directory, env = make_scope()
    session = f"compat-tail-{label}"
    attach: Attach | None = None
    tail_process: subprocess.Popen[bytes] | None = None
    try:
        attach = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(attach)
        wait_for_session(candidate, env, session)
        connected_before = daemon_log_text(directory).count("client connected fd=")
        tail_process = subprocess.Popen(
            [str(tail_binary), "tail", session],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        wait_for_log_count(
            directory,
            "client connected fd=",
            connected_before + 1,
        )
        attach.write(f"printf '__TAIL_{label}_%s__\\n' READY\n")
        read_process_until(tail_process, f"__TAIL_{label}_READY__", timeout=3.0)
    finally:
        if tail_process is not None:
            terminate_process(tail_process)
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            attach,
        )


def new_daemon_keeps_silent_tail_inference_reversible(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-reversible-tail-classification"
    first: Attach | None = None
    delayed_client: socket.socket | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)

        delayed_client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        delayed_client.connect(str(directory / session))
        time.sleep(1.1)
        first.write("printf '__DELAYED_ATTACH_%s__\\n' READY\n")
        first.wait_for("__DELAYED_ATTACH_READY__", timeout=3.0)

        pre_init = read_ipc_frames_until(
            delayed_client,
            lambda frames: any(tag == 1 for tag, _ in frames),
            "Output",
        )
        if pre_init[0][0] != 23:
            raise AssertionError(
                "new daemon did not advertise snapshot support before "
                f"silent-tail output; tags={[tag for tag, _ in pre_init]!r}"
            )

        send_ipc(delayed_client, 23, struct.pack("<Q", 0b111))
        send_ipc(delayed_client, 7, struct.pack("<HH", 24, 80))
        post_init = read_ipc_frames_until(
            delayed_client,
            lambda frames: any(tag == 22 for tag, _ in frames),
            "Snapshot",
        )
        snapshot_payload = next(payload for tag, payload in post_init if tag == 22)
        if not snapshot_payload.startswith(b"GHOSTSNP"):
            raise AssertionError("delayed attach did not receive a valid snapshot")
    finally:
        if delayed_client is not None:
            delayed_client.close()
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
        )


def new_daemon_bounds_unclassified_output(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-bounded-unclassified-output"
    first: Attach | None = None
    stalled_client: socket.socket | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)

        stalled_client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stalled_client.connect(str(directory / session))
        stalled_client.sendall(b"\0")
        code = "import os;os.write(1,b'x'*(1024*1024+4096))"
        first.write(f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n")
        first.drain_for(3.0)
        wait_for_log_count(
            directory,
            "deferred PTY output exceeded",
            1,
            timeout=3.0,
        )
        wait_for_session(candidate, env, session, timeout=3.0)
    finally:
        if stalled_client is not None:
            stalled_client.close()
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
        )


def new_daemon_preserves_stream_continuation(
    legacy: Path,
    candidate: Path,
    replay_binary: Path,
    label: str,
) -> None:
    directory, env = make_scope()
    session = f"compat-snapshot-continuation-{label}"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        code = (
            "import os,time;"
            "os.write(1,b'__CONT_START__\\n\\xe2');"
            "time.sleep(2);"
            "os.write(1,b'\\x82\\xac__CONT_READY__\\n')"
        )
        first.write(f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n")
        first.wait_for("__CONT_START__")
        first.terminate_client()
        first = None

        second = Attach(
            replay_binary,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        output = second.wait_for("__CONT_READY__", timeout=5.0)
        if "€__CONT_READY__" not in output:
            raise AssertionError(
                f"snapshot lost split UTF-8 continuation state: {output!r}"
            )
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            second,
        )


def snapshot_export_failure_keeps_daemon_alive(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-snapshot-export-failure"
    first: Attach | None = None
    snapshot: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        code = (
            "import os;"
            "os.write(1,b'\\x1b]0;'+b'x'*(1024*1024+4096))"
        )
        first.write(f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n")
        first.drain_for(2.0)
        if len(first.output) <= 1024 * 1024:
            raise AssertionError("test did not exceed the continuation tracking cap")
        first.terminate_client()
        first = None

        snapshot = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
            snapshot=True,
            separate_output=True,
        )
        try:
            return_code = snapshot.process.wait(timeout=3.0)
        except subprocess.TimeoutExpired as error:
            raise AssertionError("failed raw snapshot client did not exit") from error
        if return_code == 0:
            raise AssertionError("failed raw snapshot negotiation exited successfully")
        wait_for_session(candidate, env, session, timeout=3.0)
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            snapshot,
        )


def new_daemon_accepts_upstream_resize_shape(
    legacy: Path, candidate: Path
) -> None:
    directory, env = make_scope()
    session = "compat-upstream-resize"
    first: Attach | None = None
    raw_client: socket.socket | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        first.terminate_client()
        first = None

        raw_client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        raw_client.connect(str(directory / session))
        send_ipc(raw_client, 7, window_size(33, 103, 1200, 700))  # Init
        send_ipc(raw_client, 2, window_size(41, 119, 1309, 799))  # Resize
        code = (
            "import fcntl,struct,termios;"
            "r,c,x,y=struct.unpack('HHHH',fcntl.ioctl(0,termios.TIOCGWINSZ,"
            "struct.pack('HHHH',0,0,0,0)));"
            "print('__UPSTREAM_RESIZE__:%d:%d:%d:%d' % (r,c,x,y))"
        )
        command = f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n"
        send_ipc(raw_client, 0, command.encode())  # Input
        read_ipc_output_until(
            raw_client,
            "__UPSTREAM_RESIZE__:41:119:1309:799",
        )
    finally:
        if raw_client is not None:
            raw_client.close()
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
        )


def new_daemon_preserves_large_scrollback(legacy: Path, candidate: Path) -> None:
    directory, env = make_scope()
    session = "compat-large-scrollback"
    first: Attach | None = None
    second: Attach | None = None
    try:
        first = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        first.write(
            "/usr/bin/awk 'BEGIN { "
            'for (i = 1; i <= 10000; i++) printf "__H_%05d__\\n", i; '
            'print "__HISTORY_DONE__"'
            " }' "
            "&& printf '__HISTORY_%s__\\n' STABLE\n"
        )
        first.wait_for("__HISTORY_STABLE__", timeout=15.0)
        first.terminate_client()
        first = None

        second = Attach(
            candidate,
            env,
            session,
            rows=24,
            cols=80,
            xpixel=800,
            ypixel=480,
        )
        replay = second.wait_for("__HISTORY_STABLE__", timeout=8.0)
        second.write("printf '__REPLAY_DRAINED_%s__\\n' READY\n")
        second.wait_for("__REPLAY_DRAINED_READY__", timeout=8.0)
        replay = second.drain_for(0.25)
        history_rows = re.findall(r"__H_\d{5}__", replay)

        if len(history_rows) != 10000:
            raise AssertionError(
                "large-history reattach did not preserve every generated row: "
                f"received {len(history_rows)} rows"
            )
        if "__H_00001__" not in replay or "__H_10000__" not in replay:
            raise AssertionError("large-history replay dropped the oldest or newest row")
        if replay.count("__HISTORY_STABLE__") != 1:
            raise AssertionError(
                "large-history reattach duplicated the stable screen marker: "
                f"count={replay.count('__HISTORY_STABLE__')}"
            )
    finally:
        cleanup_case(
            directory,
            env,
            session,
            candidate,
            candidate,
            legacy,
            first,
            second,
        )


def replay_grid_precedes_vt(
    daemon_binary: Path,
    candidate: Path,
    expected_grid: tuple[int, int],
    source_grid: tuple[int, int] = (80, 24),
    *,
    separate_output: bool = False,
) -> None:
    """Report the snapshot grid while the follower's outer PTY stays 40x40."""
    directory, env = make_scope()
    session = "replay-grid"
    leader = follower = None
    try:
        leader = Attach(
            daemon_binary, env, session, rows=source_grid[1], cols=source_grid[0],
            xpixel=800, ypixel=480,
        )
        leader.drain_for(0.3)
        # Fill a source row with recognizable text at both edges.
        row = "LEFT" + "." * (source_grid[0] - 9) + "RIGHT"
        leader.write("stty -echo; printf '%s\\r\\n' " + shlex.quote(row) + "\n")
        leader.wait_for(row)
        leader.drain_for(0.2)
        follower = Attach(
            candidate, env, session, rows=40, cols=40, xpixel=400, ypixel=800,
            replay_grid=True, separate_output=separate_output,
        )
        follower.wait_for("RIGHT")
        follower.drain_for(0.2)
        output = bytes(follower.output)
        assert output[:8] == b"GFTGRID1", repr(output[:80])
        assert struct.unpack("<HH", output[8:12]) == expected_grid, repr(output[:12])
        assert termios.tcgetwinsize(follower.master) == (40, 40)
        assert row.encode() in output[12:], repr(output[12:])
    finally:
        cleanup_case(directory, env, session, daemon_binary, candidate, daemon_binary, leader, follower)


# Must match PagedTerminalLimits.codec and ipc.PAGED_CODEC.
PAGED_CODEC = b"ghostty-8af6897c-paging-1"
PAGED_SNAPSHOT_CAPABILITY = 1 << 3
TERMINAL_RESTORE = b"\x1bc\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\"
CANONICAL_LFLAGS = termios.ECHO | termios.ICANON | termios.ISIG


def signal_client_once(candidate: Path, env: dict[str, str], session: str, sig: int) -> None:
    master, slave = os.openpty()
    process = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, window_size(24, 80, 0, 0))
        original = termios.tcgetattr(slave)
        # Hold the slave so output and termios survive the client's exit.
        process = subprocess.Popen(
            [str(candidate), "attach", session, "/bin/sh"],
            stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True,
        )
        deadline = time.monotonic() + 5
        while termios.tcgetattr(slave)[3] & CANONICAL_LFLAGS:
            assert process.poll() is None and time.monotonic() < deadline, (sig, "no raw mode")
            time.sleep(0.02)
        time.sleep(0.2)
        while select.select([master], [], [], 0)[0]:
            os.read(master, 65536)
        os.kill(process.pid, sig)
        # Keep reading while the client exits: its TCSAFLUSH termios restore
        # waits until the master drains any output still queued for it.
        output = bytearray()
        deadline = time.monotonic() + 5
        while process.poll() is None:
            assert time.monotonic() < deadline, (sig, "client still running")
            if select.select([master], [], [], 0.05)[0]:
                output.extend(os.read(master, 65536))
        assert process.returncode == -sig, (sig, process.returncode)
        while select.select([master], [], [], 0.1)[0]:
            output.extend(os.read(master, 65536))
        assert TERMINAL_RESTORE in output, (sig, bytes(output))
        assert termios.tcgetattr(slave) == original, sig
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            process.wait(timeout=5)
        os.close(master)
        os.close(slave)


def shell_signal_status(candidate: Path) -> None:
    for command, expected in [("(exit 137); exit", 0), ("kill -KILL $$", 200)]:
        directory, env = make_scope()
        env["GRAFTTY_REPORT_SHELL_SIGNAL"] = "1"
        session = "shell-exit"
        owner = None
        try:
            owner = Attach(candidate, env, session, rows=24, cols=80, xpixel=0, ypixel=0)
            prepare_shell(owner)
            if expected:
                # Let the daemon queue more than one socket read and close
                # before the attach client processes the final output.
                owner.process.send_signal(signal.SIGSTOP)
                try:
                    subprocess.run([str(candidate), "send", session,
                                    "printf '%8192sEND_MARKER' x; " + command + "\n"],
                                   env=env, check=True, timeout=3)
                    time.sleep(0.2)
                finally:
                    owner.process.send_signal(signal.SIGCONT)
            else:
                owner.write(command + "\n")
            output = owner.drain_for(0.5)
            if expected:
                assert "END_MARKER" in output, output[-80:]
            actual = owner.process.wait(timeout=5)
            assert actual == expected, (command, actual, expected)
        finally:
            cleanup_case(directory, env, session, candidate, candidate, candidate, owner)


def slow_terminal_keeps_shell_signal(candidate: Path) -> None:
    """A shell killed while its terminal is behind still reports the signal, after its output."""
    directory, env = make_scope()
    env["GRAFTTY_REPORT_SHELL_SIGNAL"] = "1"
    session = "slow-shell-exit"
    owner = None
    try:
        owner = Attach(candidate, env, session, rows=24, cols=80, xpixel=0, ypixel=0)
        prepare_shell(owner)
        owner.write("printf 'SHELL_%s_\\n' $$\n")
        shell = int(re.search(r"SHELL_(\d+)_\r", owner.wait_for("_\r"))[1])
        owner.clear_output()
        owner.write("echo; seq -f '%015.0f' 1 200000; kill -KILL $$\n")
        # Read nothing until the daemon has reaped the shell.
        reaped = time.monotonic() + 10
        while subprocess.run(["ps", "-p", str(shell)], stdout=subprocess.DEVNULL).returncode == 0:
            assert time.monotonic() < reaped, "shell never exited"
            time.sleep(0.02)
        deadline = time.monotonic() + 15
        while owner.process.poll() is None and time.monotonic() < deadline:
            owner.drain_for(0.05)
        output = owner.drain_for(0.1)
        assert owner.process.returncode == 200, owner.process.returncode
        # The client allows 500 ms for the last 256 KiB, which a loaded machine can miss.
        assert len(output) > 3_000_000, (len(output), output[-80:])
    finally:
        cleanup_case(directory, env, session, candidate, candidate, candidate, owner)


def slow_terminal_outlives_daemon_quietly(candidate: Path) -> None:
    """Input typed after the daemon is gone does not spin a client that is behind."""
    directory, env = make_scope()
    session = "slow-daemon-exit"
    owner = None
    try:
        owner = Attach(candidate, env, session, rows=24, cols=80, xpixel=0, ypixel=0)
        prepare_shell(owner)
        used = resource.getrusage(resource.RUSAGE_CHILDREN)
        owner.write("seq -f '%015.0f' 1 200000\n")
        time.sleep(0.5)
        kill_session(candidate, candidate, candidate, env, session)
        owner.write("x")
        time.sleep(1.5)
        assert owner.process.poll() is None, owner.process.returncode
        owner.drain_for(0.5)
        owner.process.wait(timeout=5)
        now = resource.getrusage(resource.RUSAGE_CHILDREN)
        cpu = now.ru_utime + now.ru_stime - used.ru_utime - used.ru_stime
        assert cpu < 0.7, cpu
    finally:
        cleanup_case(directory, env, session, candidate, candidate, candidate, owner)


def client_signal_restores_terminal(daemon_binary: Path, candidate: Path) -> None:
    """A signaled client restores its terminal, dies by that signal, and detaches."""
    directory, env = make_scope()
    session = "signal-restore"
    owner = None
    try:
        owner = Attach(daemon_binary, env, session, rows=24, cols=80, xpixel=0, ypixel=0)
        prepare_shell(owner)
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            signal_client_once(candidate, env, session, sig)
            assert session in list_sessions(daemon_binary, env), sig
        owner.write("printf '__OWNER_%s__\\n' ALIVE\n")
        owner.wait_for("__OWNER_ALIVE__")
    finally:
        cleanup_case(directory, env, session, daemon_binary, candidate, daemon_binary, owner)


def dense_history_pages_stay_bounded(candidate: Path) -> None:
    directory, env = make_scope()
    session = "compat-dense-history"
    first: Attach | None = None
    try:
        first = Attach(candidate, env, session, rows=24, cols=80, xpixel=800, ypixel=480)
        prepare_shell(first)
        wait_for_session(candidate, env, session)
        first.write(
            "i=0; while [ $i -lt 2000 ]; do "
            "printf '🧪 history-row-%06d /workspace/project/src/components/HistoryPanel.swift:100\\n' $i; "
            "i=$((i+1)); done; printf '__DENSE_%s__\\n' READY\n"
        )
        first.wait_for("__DENSE_READY__", timeout=15)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(str(directory / session))
            send_ipc(client, 23, struct.pack("<Q", 9))
            # Check paging support before attaching: a daemon without it ignores
            # the request, so waiting for READY would only time out.
            frames = read_ipc_frames_until(client, lambda values: any(tag == 23 for tag, _ in values), "capabilities")
            advertised = next(data for tag, data in frames if tag == 23)
            if struct.unpack("<Q", advertised)[0] & PAGED_SNAPSHOT_CAPABILITY == 0:
                raise AssertionError("daemon did not advertise paged snapshots")
            send_ipc(client, 26, PAGED_CODEC)
            frames = read_ipc_frames_until(client, lambda values: any(tag == 27 for tag, _ in values), "READY")
            ready = next(data for tag, data in frames if tag == 27)
            incarnation, checkpoint = struct.unpack_from("<QQ", ready)
            if not ready[20] & 1:
                raise AssertionError("dense fixture did not create unloaded history")
            imported_rows = 0
            for ordinal in range(100):
                request = struct.pack("<QQQQH6x", incarnation, checkpoint, ordinal + 1, ordinal, 0)
                send_ipc(client, 28, request)
                frames = read_ipc_frames_until(client, lambda values: any(tag in (29, 30) for tag, _ in values), "history page")
                tag, payload = next((tag, data) for tag, data in frames if tag in (29, 30))
                if tag != 29:
                    raise AssertionError(f"dense history refused at ordinal {ordinal}: reason={payload[40]}")
                if payload[:40] != request or len(payload) > 48 + 256 * 1024:
                    raise AssertionError("history response exceeded its budget or changed request identity")
                # The PAGE codec header/checksum occupies ten bytes. Its
                # payload begins with column and row counts, both little endian.
                page = payload[48:]
                if not page or struct.unpack_from("<H", page)[0] != 3:
                    raise AssertionError("expected an independent PAGE record")
                imported_rows += struct.unpack_from("<H", page, 12)[0]
                send_ipc(client, 28, request)
                retry = read_ipc_frames_until(client, lambda values: any(tag in (29, 30) for tag, _ in values), "history retry")
                if next((tag, data) for tag, data in retry if tag in (29, 30)) != (29, payload):
                    raise AssertionError("history retry changed bytes or completion metadata")
                if payload[40]:
                    break
            else:
                raise AssertionError("dense history never completed")
            if imported_rows < 1000 or ordinal < 3:
                raise AssertionError("dense fixture did not exercise split native pages")
    finally:
        cleanup_case(directory, env, session, candidate, candidate, candidate, first)


def main() -> None:
    # Convert cancellation into a Python exception so each compatibility
    # case unwinds through its `finally` cleanup instead of abandoning a
    # persistent zmx daemon and shell.
    signal.signal(signal.SIGTERM, terminate_on_signal)

    parser = argparse.ArgumentParser()
    parser.add_argument("--legacy", required=True, type=Path)
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--expect-cross-version-pixels", action="store_true")
    parser.add_argument("--expect-legacy-replay-grid", action="store_true")
    args = parser.parse_args()
    legacy = args.legacy.resolve()
    candidate = args.candidate.resolve()
    if not os.access(legacy, os.X_OK) or not os.access(candidate, os.X_OK):
        parser.error("legacy and candidate must both be executable")

    replay_grid_precedes_vt(candidate, candidate, (80, 24))
    print("  ✓ replay source grid precedes VT on a differently sized follower")
    replay_grid_precedes_vt(candidate, candidate, (266, 10), (266, 10), separate_output=True)
    print("  ✓ replay grid binary newline bytes survive the PTY")
    replay_grid_precedes_vt(
        legacy, candidate, (80, 24) if args.expect_legacy_replay_grid else (0, 0)
    )
    print("  ✓ running old daemon replay grid or explicit unknown")
    old_daemon_new_client(legacy, candidate, args.expect_cross_version_pixels)
    print("  ✓ old daemon → new client")
    new_daemon_old_client(legacy, candidate, args.expect_cross_version_pixels)
    print("  ✓ new daemon → old client")
    new_daemon_kitty_image_replays_to_old_client(legacy, candidate)
    print("  ✓ a session holding a Kitty image replays to an old client")
    new_client_new_daemon_pixels(legacy, candidate)
    print("  ✓ negotiated pixel-size resize")
    new_daemon_snapshots_first_regular_attach(legacy, candidate)
    print("  ✓ first regular attach negotiates a snapshot")
    new_daemon_streams_snapshot(legacy, candidate)
    print("  ✓ negotiated binary snapshot stream")
    new_daemon_orders_snapshot_before_active_output(legacy, candidate)
    print("  ✓ snapshot precedes active live output")
    new_daemon_snapshots_first_attach(legacy, candidate)
    print("  ✓ first attach starts with a snapshot envelope")
    new_daemon_preserves_tail_output(legacy, candidate, candidate, "current")
    print("  ✓ current Tail preserves classification-window output")
    new_daemon_preserves_tail_output(legacy, candidate, legacy, "legacy")
    print("  ✓ legacy Tail preserves classification-window output")
    new_daemon_keeps_silent_tail_inference_reversible(legacy, candidate)
    print("  ✓ silent Tail inference remains reversible for delayed attach")
    new_daemon_bounds_unclassified_output(legacy, candidate)
    print("  ✓ unclassified output buffering is bounded")
    new_daemon_preserves_stream_continuation(
        legacy, candidate, candidate, "snapshot"
    )
    print("  ✓ snapshot preserves split stream continuation")
    new_daemon_preserves_stream_continuation(
        legacy, candidate, legacy, "legacy"
    )
    print("  ✓ legacy replay preserves split stream continuation")
    snapshot_export_failure_keeps_daemon_alive(legacy, candidate)
    print("  ✓ snapshot export failure leaves daemon alive")
    new_daemon_accepts_upstream_resize_shape(legacy, candidate)
    print("  ✓ upstream 8-byte resize remains compatible")
    new_daemon_preserves_large_scrollback(legacy, candidate)
    print("  ✓ complete, non-duplicated large-history replay")
    shell_signal_status(candidate)
    slow_terminal_keeps_shell_signal(candidate)
    print("  ✓ shell signal and final output reach a slow terminal")
    slow_terminal_outlives_daemon_quietly(candidate)
    print("  ✓ slow client outlives its daemon without spinning")
    dense_history_pages_stay_bounded(candidate)
    print("  ✓ dense wide history stays bounded with stable page retries")
    client_signal_restores_terminal(candidate, candidate)
    print("  ✓ signaled client restores its terminal and keeps the session")
    client_signal_restores_terminal(legacy, candidate)
    print("  ✓ signaled client restores its terminal against a running old daemon")


if __name__ == "__main__":
    main()
