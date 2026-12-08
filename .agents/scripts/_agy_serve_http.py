#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Loopback HTTP server and request handler for `aidevops agy-serve`."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading
from typing import Any

from _agy_serve_state import verify_bearer

_MAX_BODY_BYTES = 256_000


class AgyServeHTTPServer(ThreadingHTTPServer):
    """Loopback ThreadingHTTPServer carrying a typed runtime reference."""

    def __init__(self, port: int, runtime: Any) -> None:
        self.runtime = runtime
        super().__init__(("127.0.0.1", port), AgyServeHandler)


class AgyServeHandler(BaseHTTPRequestHandler):
    """Authenticated loopback HTTP handler for `/health`, `/prompt`, and `/shutdown`."""

    server: AgyServeHTTPServer

    def log_message(self, _fmt: str, *_args: Any) -> None:
        return

    def _send_json(self, code: int, payload: dict[str, Any]) -> None:
        raw = (json.dumps(payload) + "\n").encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self) -> dict[str, Any] | None:
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            return None
        if length <= 0 or length > _MAX_BODY_BYTES:
            return None
        try:
            parsed = json.loads(self.rfile.read(length).decode("utf-8"))
            return parsed if isinstance(parsed, dict) else None
        except ValueError:
            return None

    def _authorized(self) -> bool:
        if verify_bearer(self.headers.get("Authorization", ""), self.server.runtime.token):
            return True
        self._send_json(401, {"ok": False, "error": "unauthorized"})
        return False

    def do_GET(self) -> None:  # noqa: N802
        if self.path != "/health":
            self._send_json(404, {"ok": False, "error": "not found"})
            return
        rt = self.server.runtime
        self._send_json(200, {
            "ok": rt.process.is_alive(),
            "session_id": rt.session_id,
            "handle": rt.presence["handle"],
            "status": rt.status,
            "conversation_id": rt.process.conversation_id,
            "turns": rt.process.turns,
        })

    def _handle_prompt(self) -> None:
        body = self._read_json() or {}
        prompt = str(body.get("prompt") or "").strip()
        if not prompt:
            self._send_json(400, {"ok": False, "error": "prompt is required"})
            return
        timeout = float(body.get("timeout") or 180.0)
        rt = self.server.runtime
        if body.get("wait", True):
            result = rt.run_prompt(prompt, timeout=timeout)
            self._send_json(200 if result.get("ok") else 500, result)
            return
        threading.Thread(target=rt.run_prompt, args=(prompt, timeout), daemon=True).start()
        self._send_json(202, {"ok": True, "queued": True, "session_id": rt.session_id})

    def do_POST(self) -> None:  # noqa: N802
        if not self._authorized():
            return
        if self.path == "/shutdown":
            self._send_json(200, {"ok": True})
            self.server.runtime.request_shutdown()
            return
        if self.path == "/prompt":
            self._handle_prompt()
            return
        self._send_json(404, {"ok": False, "error": "not found"})
