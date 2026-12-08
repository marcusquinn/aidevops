#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Local loopback HTTP wake/injection server wrapping warm `agy` stream-json sessions."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess  # nosec B404 -- daemonizes this fixed script argv only, never a shell
import sys
import threading
import time
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from _agy_serve_client import cmd_send, cmd_status, cmd_stop  # noqa: E402
from _agy_serve_http import AgyServeHTTPServer  # noqa: E402
from _agy_serve_protocol import AgyStreamConfig, AgyStreamProcess  # noqa: E402
from _agy_serve_state import (  # noqa: E402
    WAKES_PER_HOUR,
    build_presence,
    claim_wake_batch,
    fire_idle_notices,
    generate_session_id,
    generate_token,
    publish_presence,
    remove_presence,
    remove_server_state,
    state_file,
    write_server_state,
)


class AgyServeRuntime:
    """Coordinates warm `agy` turns, session-bus presence, and inbox wakeups."""

    def __init__(self, args: argparse.Namespace, port: int, token: str) -> None:
        self.cwd = str(Path(args.cwd).expanduser().resolve())
        self.session_id = args.session_id or generate_session_id(args.conversation)
        self.token = token
        self.port = port
        self.model = args.model
        self.title = args.title
        self.status = "idle"
        self._status_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._wake_times: list[float] = []
        self._http_server: AgyServeHTTPServer | None = None
        self.process = AgyStreamProcess(
            AgyStreamConfig(
                cwd=self.cwd,
                session_id=self.session_id,
                agy_bin=args.agy_bin,
                model=args.model,
                mode=args.mode,
                agent=args.agent,
                conversation_id=args.conversation,
            )
        )
        self.presence = build_presence(self.session_id, self.cwd, self.title, f"http://127.0.0.1:{port}")

    def start(self, server: AgyServeHTTPServer) -> None:
        self._http_server = server
        self.port = int(server.server_address[1])
        self.presence["server_url"] = f"http://127.0.0.1:{self.port}"
        self.process.start()
        self.presence = publish_presence(self.presence, "idle")
        write_server_state({
            "session_id": self.session_id,
            "handle": self.presence["handle"],
            "pid": os.getpid(),
            "start_token": self.presence["start_token"],
            "host": "127.0.0.1",
            "port": self.port,
            "token": self.token,
            "cwd": self.cwd,
            "model": self.model,
            "title": self.presence["title"],
            "conversation_id": self.process.conversation_id,
            "created_epoch": int(time.time()),
        })
        threading.Thread(target=self._poll_inbox, daemon=True, name="agy-serve-bus-poll").start()

    def run_prompt(self, prompt: str, timeout: float = 180.0, task_hint: str = "") -> dict[str, Any]:
        with self._status_lock:
            self.status = "busy"
            self.presence = publish_presence(self.presence, "busy", task_hint or prompt.splitlines()[0])
        try:
            return self.process.send_turn(prompt, timeout=timeout)
        finally:
            with self._status_lock:
                self.status = "idle"
                self.presence = publish_presence(self.presence, "idle")
                fire_idle_notices(self.presence)

    def _poll_inbox(self) -> None:
        while not self._stop_event.wait(1.0):
            if not self.process.is_alive():
                self.request_shutdown()
                return
            if self.status != "idle":
                continue
            now = time.time()
            self._wake_times = [ts for ts in self._wake_times if ts > now - 3600.0]
            if len(self._wake_times) >= WAKES_PER_HOUR:
                continue
            claimed, framed = claim_wake_batch(self.session_id)
            if not claimed:
                continue
            self._wake_times.append(now)
            first_id = str(claimed[0].get("id") or "peer")
            self.run_prompt(framed, task_hint=f"session-bus {first_id}")

    def request_shutdown(self) -> None:
        if self._stop_event.is_set():
            return
        self._stop_event.set()
        if self._http_server is not None:
            threading.Thread(target=self._http_server.shutdown, daemon=True).start()

    def cleanup(self) -> None:
        self._stop_event.set()
        self.process.stop()
        remove_server_state(self.session_id)
        remove_presence(self.session_id)


def _spawn_daemon(args: argparse.Namespace) -> int:
    sid = args.session_id or generate_session_id(args.conversation)
    argv = [
        sys.executable, str(Path(__file__).resolve()), "start",
        "--session-id", sid, "--port", str(args.port), "--cwd", args.cwd,
    ]
    for flag, value in (
        ("--model", args.model),
        ("--mode", args.mode),
        ("--agent", args.agent),
        ("--conversation", args.conversation),
        ("--title", args.title),
        ("--agy-bin", args.agy_bin),
    ):
        if value:
            argv.extend([flag, value])
    # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-audit.dangerous-subprocess-use-audit,python.django.security.injection.command.subprocess-injection.subprocess-injection
    subprocess.Popen(  # nosec B603 nosemgrep -- fixed local agy-serve daemon argv, shell=False.
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    path = state_file(sid)
    deadline = time.time() + 10.0
    while time.time() < deadline:
        if path.is_file():
            data = json.loads(path.read_text(encoding="utf-8"))
            summary = {
                "session_id": data["session_id"],
                "handle": data["handle"],
                "url": f"http://127.0.0.1:{data['port']}",
                "pid": data["pid"],
            }
            print(json.dumps(summary) if args.json else f"Started {summary['handle']} at {summary['url']} ({summary['session_id']})")
            return 0
        time.sleep(0.1)
    print("agy-serve daemon failed to become ready within 10s", file=sys.stderr)
    return 1


def _run_server(args: argparse.Namespace) -> int:
    if args.daemon:
        return _spawn_daemon(args)
    runtime = AgyServeRuntime(args, args.port, generate_token())
    server = AgyServeHTTPServer(args.port, runtime)

    def _on_signal(_signum: int, _frame: Any) -> None:
        runtime.request_shutdown()

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)
    try:
        runtime.start(server)
        if args.json:
            print(json.dumps({
                "session_id": runtime.session_id,
                "handle": runtime.presence["handle"],
                "url": f"http://127.0.0.1:{runtime.port}",
                "pid": os.getpid(),
            }), flush=True)
        server.serve_forever(poll_interval=0.5)
        return 0
    finally:
        server.server_close()
        runtime.cleanup()


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    start_p = sub.add_parser("start", help="Start a warm agy-serve session")
    start_p.add_argument("--daemon", action="store_true")
    start_p.add_argument("--port", type=int, default=0)
    start_p.add_argument("--cwd", default=os.getcwd())
    start_p.add_argument("--model", default="")
    start_p.add_argument("--mode", default="")
    start_p.add_argument("--agent", default="")
    start_p.add_argument("--conversation", default="")
    start_p.add_argument("--title", default="")
    start_p.add_argument("--session-id", default="")
    start_p.add_argument("--agy-bin", default="")
    start_p.add_argument("--json", action="store_true")

    status_p = sub.add_parser("status", help="List live agy-serve sessions")
    status_p.add_argument("--json", action="store_true")

    send_p = sub.add_parser("send", help="Send a prompt over loopback HTTP")
    send_p.add_argument("target", help="Session ID, handle, or 6-char suffix")
    send_p.add_argument("prompt", nargs="+")
    send_p.add_argument("--no-wait", action="store_true")
    send_p.add_argument("--timeout", type=float, default=180.0)
    send_p.add_argument("--json", action="store_true")

    stop_p = sub.add_parser("stop", help="Stop one or all agy-serve sessions")
    stop_p.add_argument("target", nargs="?", default="")
    stop_p.add_argument("--all", action="store_true")
    return parser


def main() -> int:
    args = _build_parser().parse_args()
    if args.command == "start":
        return _run_server(args)
    if args.command == "status":
        return cmd_status(args.json)
    if args.command == "send":
        return cmd_send(args.target, " ".join(args.prompt), not args.no_wait, args.timeout, args.json)
    return cmd_stop(args.target, args.all)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as error:
        print(f"aidevops agy-serve: {error}", file=sys.stderr)
        raise SystemExit(1) from None
