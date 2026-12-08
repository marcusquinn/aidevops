#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Warm multi-turn `agy --input-format stream-json --output-format stream-json` process manager."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field
import json
import os
import queue
import shutil
import subprocess  # nosec B404 -- spawns fixed local agy stream-json CLI argv only, never a shell
import threading
from typing import Any


@dataclass(frozen=True)
class AgyStreamConfig:
    """Configuration for a warm `agy` stream-json subprocess."""

    cwd: str
    session_id: str
    agy_bin: str = ""
    model: str = ""
    mode: str = ""
    agent: str = ""
    conversation_id: str = ""
    extra_env: dict[str, str] = field(default_factory=dict)


def _build_argv(config: AgyStreamConfig) -> list[str]:
    binary = config.agy_bin or shutil.which("agy") or ""
    if not binary:
        raise FileNotFoundError("agy binary not found on PATH")
    argv = [binary, "--input-format", "stream-json", "--output-format", "stream-json"]
    for flag, value in (
        ("--model", config.model),
        ("--mode", config.mode),
        ("--agent", config.agent),
        ("--conversation", config.conversation_id),
    ):
        if value:
            argv.extend([flag, value])
    return argv


def _build_env(config: AgyStreamConfig) -> dict[str, str]:
    raw_id = config.session_id[4:] if config.session_id.startswith("agy_") else config.session_id
    env = dict(os.environ)
    env.update(config.extra_env)
    # Keep PreToolUse fail-closed while agy-serve owns session-bus presence and wake delivery.
    env["AIDEVOPS_SESSION_BUS_DISABLE"] = "1"
    env["ANTIGRAVITY_CONVERSATION_ID"] = raw_id
    return env


class AgyStreamProcess:
    """Thread-safe wrapper around one persistent `agy` stream-json child process."""

    def __init__(self, config: AgyStreamConfig) -> None:
        self.config = config
        self.conversation_id = config.conversation_id
        self.turns = 0
        self._proc: subprocess.Popen[str] | None = None
        self._turn_lock = threading.Lock()
        self._result_queue: queue.Queue[dict[str, Any]] = queue.Queue()
        self._stderr_lines: deque[str] = deque(maxlen=64)
        self._closed = threading.Event()

    def start(self) -> None:
        argv = _build_argv(self.config)
        # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-audit.dangerous-subprocess-use-audit,python.django.security.injection.command.subprocess-injection.subprocess-injection
        self._proc = subprocess.Popen(  # nosec B603 nosemgrep -- fixed agy stream-json argv, shell=False.
            argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            cwd=self.config.cwd,
            env=_build_env(self.config),
        )
        threading.Thread(target=self._read_stdout, daemon=True, name="agy-serve-stdout").start()
        threading.Thread(target=self._read_stderr, daemon=True, name="agy-serve-stderr").start()

    def is_alive(self) -> bool:
        return self._proc is not None and self._proc.poll() is None

    def _read_stderr(self) -> None:
        if self._proc is None or self._proc.stderr is None:
            return
        for raw in self._proc.stderr:
            line = raw.strip()
            if line:
                self._stderr_lines.append(line)

    def _read_stdout(self) -> None:
        if self._proc is None or self._proc.stdout is None:
            return
        for raw in self._proc.stdout:
            line = raw.strip()
            if not line or not line.startswith("{"):
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            self._handle_event(event)
        self._closed.set()
        self._result_queue.put({"event": "eof", "returncode": self._proc.poll()})

    def _handle_event(self, event: dict[str, Any]) -> None:
        kind = event.get("event")
        if kind == "init" and event.get("conversation_id"):
            self.conversation_id = str(event["conversation_id"])
            return
        if kind == "result":
            payload = event.get("result") if isinstance(event.get("result"), dict) else {}
            if payload.get("conversation_id"):
                self.conversation_id = str(payload["conversation_id"])
            self._result_queue.put({"event": "result", "result": payload})

    def send_turn(self, prompt: str, timeout: float = 180.0) -> dict[str, Any]:
        """Serialize one user turn through the warm `agy` process and return its result."""
        with self._turn_lock:
            if not self.is_alive() or self._proc is None or self._proc.stdin is None:
                return {"ok": False, "error": "agy process is not running"}
            frame = json.dumps({"event": "user", "message": {"content": prompt}}) + "\n"
            try:
                self._proc.stdin.write(frame)
                self._proc.stdin.flush()
            except OSError as error:
                return {"ok": False, "error": f"stdin write failed: {error}"}
            return self._await_result(timeout)

    def _await_result(self, timeout: float) -> dict[str, Any]:
        try:
            item = self._result_queue.get(timeout=max(1.0, timeout))
        except queue.Empty:
            return {"ok": False, "error": f"timed out after {int(timeout)}s waiting for agy result"}
        if item.get("event") == "eof":
            tail = "; ".join(list(self._stderr_lines)[-3:])
            return {"ok": False, "error": f"agy exited unexpectedly (rc={item.get('returncode')}): {tail}"}
        res = item.get("result") if isinstance(item.get("result"), dict) else {}
        status = str(res.get("status") or "")
        ok = status.upper() == "SUCCESS"
        if ok:
            self.turns += 1
        return {
            "ok": ok,
            "status": status,
            "response": str(res.get("response") or ""),
            "error": str(res.get("error") or ""),
            "conversation_id": self.conversation_id,
            "duration_seconds": res.get("duration_seconds", 0),
            "num_turns": res.get("num_turns", self.turns),
            "usage": res.get("usage") if isinstance(res.get("usage"), dict) else {},
        }

    def stop(self) -> None:
        proc = self._proc
        if proc is None:
            return
        try:
            if proc.stdin:
                proc.stdin.close()
        except OSError:
            pass
        if proc.poll() is None:
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.terminate()
                try:
                    proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    proc.kill()
