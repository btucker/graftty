#!/usr/bin/env python3
"""Probe a synthetic history installed by NativeConversationTests in an isolated home."""

import argparse
import http.server
import json
import os
from pathlib import Path
import subprocess
import threading


def codex_resume(binary, cwd, env, session):
    with subprocess.Popen([binary, "app-server", "--listen", "stdio://"], cwd=cwd, env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as server:
        def request(number, method, params):
            server.stdin.write(json.dumps(dict(id=number, method=method, params=params)) + "\n")
            server.stdin.flush()
            for line in server.stdout:
                reply = json.loads(line)
                if reply.get("id") == number:
                    return reply["result"]
            raise RuntimeError("Codex closed before replying")

        try:
            request(1, "initialize", {"clientInfo": {"name": "migration-test", "version": "1"}})
            thread = request(2, "thread/resume", {"threadId": session, "cwd": str(cwd)})["thread"]
            assert thread["id"] == session and "Synthetic migration marker" in json.dumps(thread["turns"])
        finally:
            server.terminate()


def claude_resume(binary, cwd, env, session):
    observed = threading.Event()

    class Fixture(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = json.dumps(request.get("messages", []))
            if "Synthetic migration marker" in messages and "Continue fixture" in messages:
                observed.set()
            answer = {"id": "msg_fixture", "type": "message", "role": "assistant", "model": "claude-sonnet-4-6",
                      "content": [{"type": "text", "text": "Confirmed."}], "stop_reason": "end_turn",
                      "stop_sequence": None, "usage": {"input_tokens": 3, "output_tokens": 1}}
            if request.get("stream"):
                events = [
                    ("message_start", {"message": {**answer, "content": [], "stop_reason": None}}),
                    ("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}}),
                    ("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": "Confirmed."}}),
                    ("content_block_stop", {"index": 0}),
                    ("message_delta", {"delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}}),
                    ("message_stop", {}),
                ]
                body = "".join(f"event: {kind}\ndata: {json.dumps({**value, 'type': kind})}\n\n"
                               for kind, value in events).encode()
                content_type = "text/event-stream"
            else:
                body, content_type = json.dumps(answer).encode(), "application/json"
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as api:
        threading.Thread(target=api.serve_forever, daemon=True).start()
        env.update(ANTHROPIC_BASE_URL=f"http://127.0.0.1:{api.server_port}", ANTHROPIC_API_KEY="synthetic",
                   CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1", DISABLE_AUTOUPDATER="1")
        try:
            result = subprocess.run([binary, "--resume", session, "--print", "--output-format", "json", "--model", "sonnet",
                                     "--setting-sources", "", "--strict-mcp-config", "Continue fixture."],
                                    check=True, cwd=cwd, env=env, stdout=subprocess.PIPE, text=True, timeout=45)
            assert json.loads(result.stdout)["session_id"] == session and observed.is_set()
        finally:
            api.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", choices=["claude", "codex"])
    parser.add_argument("binary", type=Path)
    parser.add_argument("home", type=Path)
    parser.add_argument("worktree", type=Path)
    parser.add_argument("session")
    args = parser.parse_args()
    environment = {"HOME": str(args.home), "PATH": os.environ["PATH"], "LANG": "en_US.UTF-8",
                   "CODEX_HOME": str(args.home / ".codex"), "CLAUDE_CONFIG_DIR": str(args.home / ".claude")}
    probe = claude_resume if args.runtime == "claude" else codex_resume
    probe(args.binary, args.worktree, environment, args.session)
