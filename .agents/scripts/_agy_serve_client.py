#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Loopback HTTP client commands (`status`, `send`, `stop`) for `aidevops agy-serve`."""

from __future__ import annotations

import json
import os
import signal
import time
from typing import Any
import urllib.error
import urllib.request

from _agy_serve_state import list_live_servers, remove_presence, remove_server_state


def _request_json(
    url: str,
    method: str = "GET",
    token: str = "",
    body: dict[str, Any] | None = None,
    timeout: float = 10.0,
) -> tuple[int, dict[str, Any]]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Accept": "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # nosec B310 -- loopback 127.0.0.1 only
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as err:
        raw = err.read().decode("utf-8", errors="replace")
        try:
            return err.code, json.loads(raw)
        except ValueError:
            return err.code, {"ok": False, "error": raw or str(err)}
    except (OSError, urllib.error.URLError, ValueError) as err:
        return 0, {"ok": False, "error": str(err)}


def _server_url(record: dict[str, Any]) -> str:
    return f"http://127.0.0.1:{int(record['port'])}"


def _probe_health(record: dict[str, Any]) -> dict[str, Any]:
    code, payload = _request_json(f"{_server_url(record)}/health", timeout=2.0)
    return {
        "session_id": record.get("session_id"),
        "handle": record.get("handle"),
        "pid": record.get("pid"),
        "url": _server_url(record),
        "cwd": record.get("cwd"),
        "model": record.get("model"),
        "title": record.get("title"),
        "healthy": code == 200 and payload.get("ok") is True,
        "status": payload.get("status", "unreachable"),
        "conversation_id": payload.get("conversation_id") or record.get("conversation_id") or "",
        "turns": payload.get("turns", 0),
    }


def resolve_server(target: str) -> dict[str, Any]:
    servers = list_live_servers()
    if not servers:
        raise RuntimeError("no live agy-serve sessions running")
    if not target and len(servers) == 1:
        return servers[0]
    matches = [
        rec for rec in servers
        if target in (rec.get("session_id"), rec.get("handle"), str(rec.get("session_id") or "")[-6:])
    ]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise RuntimeError(f"ambiguous target {target!r}: {[m.get('handle') for m in matches]}")
    raise RuntimeError(f"no live agy-serve session matching {target!r}")


def cmd_status(as_json: bool) -> int:
    rows = [_probe_health(rec) for rec in list_live_servers()]
    if as_json:
        print(json.dumps(rows, indent=2))
        return 0
    if not rows:
        print("No live agy-serve sessions.")
        return 0
    for row in rows:
        print(
            f"{row['handle']} [agy-serve] · {row['status']} · {row['url']} · "
            f"turns={row['turns']} · {row['session_id']}"
        )
    return 0


def cmd_send(target: str, prompt: str, wait: bool, timeout: float, as_json: bool) -> int:
    rec = resolve_server(target)
    code, payload = _request_json(
        f"{_server_url(rec)}/prompt",
        method="POST",
        token=str(rec.get("token") or ""),
        body={"prompt": prompt, "wait": wait, "timeout": timeout},
        timeout=timeout + 10.0 if wait else 10.0,
    )
    if as_json:
        print(json.dumps(payload, indent=2))
    elif code in (200, 202) and payload.get("ok"):
        print(payload.get("response") if wait else f"Queued prompt on {rec.get('handle')}.")
    else:
        print(f"agy-serve send failed (http={code}): {payload.get('error', 'unknown error')}")
    return 0 if code in (200, 202) and payload.get("ok") else 1


def _stop_one(rec: dict[str, Any]) -> bool:
    sid = str(rec.get("session_id") or "")
    pid = int(rec.get("pid") or 0)
    code, _ = _request_json(
        f"{_server_url(rec)}/shutdown",
        method="POST",
        token=str(rec.get("token") or ""),
        body={},
        timeout=5.0,
    )
    if code != 200 and pid > 0:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.time() + 5.0
    while time.time() < deadline and pid > 0:
        try:
            os.kill(pid, 0)
        except OSError:
            break
        time.sleep(0.1)
    remove_server_state(sid)
    remove_presence(sid)
    return True


def cmd_stop(target: str, stop_all: bool) -> int:
    targets = list_live_servers() if stop_all else [resolve_server(target)]
    if not targets:
        print("No live agy-serve sessions.")
        return 0
    for rec in targets:
        _stop_one(rec)
        print(f"Stopped {rec.get('handle')} ({rec.get('session_id')}).")
    return 0
