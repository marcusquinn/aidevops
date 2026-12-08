#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity App sidecar daemon that wakes idle tabs via `agentapi send-message`."""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import signal
import subprocess  # nosec B404 -- invokes fixed local agentapi CLI argv only, never a shell
import sys
import time
from typing import Any

HOOKS_DIR = Path(__file__).resolve().parent
if str(HOOKS_DIR) not in sys.path:
    sys.path.insert(0, str(HOOKS_DIR))

from _antigravity_session_bus_io import (  # noqa: E402
    SAFE_ID_RE,
    bus_disabled,
    bus_root,
    read_json,
)
from _antigravity_session_bus_relay_io import (  # noqa: E402
    WAKES_PER_HOUR,
    WAKE_RETRY_MAX_SECONDS,
    WAKE_RETRY_SECONDS,
    peek_wakeable_messages,
    pid_alive,
    remove_heartbeat,
    write_heartbeat,
)

_HEARTBEAT_REFRESH_SECONDS = 15.0
_MAX_WOKEN_IDS = 128


def _raw_conversation_id(session_id: str) -> str:
    raw = session_id[4:] if session_id.startswith("agy_") else session_id
    return raw if SAFE_ID_RE.fullmatch(raw) else ""


def build_wake_prompt(messages: list[dict[str, Any]]) -> str:
    """Return a concise wake nudge; PreInvocation delivers the framed message body."""
    ids = ", ".join(str(msg.get("id") or "?") for msg in messages[:5])
    return (
        f"[aidevops session-bus] Peer message(s) arrived while idle ({ids}). "
        "Review the injected [aidevops session-bus] system message and reply via "
        "`aidevops sessions reply <msg-id> \"...\"` if an ask requires an answer."
    )


def invoke_agentapi(agentapi_bin: str, conversation_id: str, prompt: str, timeout: float = 15.0) -> tuple[bool, str]:
    """Send a wake prompt to an idle Antigravity App conversation via `agentapi send-message`."""
    if not SAFE_ID_RE.fullmatch(conversation_id):
        return False, "invalid conversation ID"
    try:
        # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-audit.dangerous-subprocess-use-audit,python.django.security.injection.command.subprocess-injection.subprocess-injection
        proc = subprocess.run(  # nosec B603 nosemgrep -- fixed local agentapi send-message argv, shell=False.
            [agentapi_bin, "send-message", conversation_id, prompt],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        detail = (proc.stderr or proc.stdout or "").strip()
        return proc.returncode == 0, detail
    except (OSError, subprocess.SubprocessError) as error:
        return False, str(error)


def _session_state(state: dict[str, dict[str, Any]], session_id: str) -> dict[str, Any]:
    return state.setdefault(
        session_id,
        {"wake_times": [], "woken_ids": [], "failures": 0, "retry_after": 0.0},
    )


def _eligible_app_record(record: dict[str, Any] | None) -> bool:
    if not isinstance(record, dict) or record.get("kind") != "antigravity":
        return False
    if record.get("status") != "idle" or record.get("runtime") == "antigravity-cli":
        return False
    return pid_alive(record.get("pid"), str(record.get("start_token") or ""))


def _record_wake_outcome(entry: dict[str, Any], msg_ids: list[str], ok: bool, now: float) -> None:
    if ok:
        entry["wake_times"].append(now)
        entry["failures"] = 0
        entry["retry_after"] = 0.0
        merged = [mid for mid in entry["woken_ids"] if mid not in msg_ids] + msg_ids
        entry["woken_ids"] = merged[-_MAX_WOKEN_IDS:]
        return
    entry["failures"] += 1
    delay = min(WAKE_RETRY_SECONDS * (2 ** (entry["failures"] - 1)), WAKE_RETRY_MAX_SECONDS)
    entry["retry_after"] = now + delay


def _process_session(
    root: Path,
    record: dict[str, Any],
    agentapi_bin: str,
    state: dict[str, dict[str, Any]],
    now: float,
) -> bool:
    session_id = str(record.get("session_id") or "")
    conv_id = _raw_conversation_id(session_id)
    if not conv_id:
        return False
    entry = _session_state(state, session_id)
    entry["wake_times"] = [ts for ts in entry["wake_times"] if ts > now - 3600.0]
    if now < entry["retry_after"] or len(entry["wake_times"]) >= WAKES_PER_HOUR:
        return False

    pending = peek_wakeable_messages(root, session_id)
    fresh = [msg for msg in pending if str(msg.get("id") or "") not in entry["woken_ids"]]
    if not fresh:
        return False

    ok, detail = invoke_agentapi(agentapi_bin, conv_id, build_wake_prompt(fresh))
    _record_wake_outcome(entry, [str(msg.get("id") or "") for msg in fresh], ok, now)
    if not ok:
        print(f"[session-bus-relay] wake failed for {session_id}: {detail or 'unknown error'}", file=sys.stderr)
    return ok


def relay_pass(
    root: Path,
    agentapi_bin: str,
    state: dict[str, dict[str, Any]],
    now: float | None = None,
) -> int:
    """Run one relay pass across idle Antigravity App sessions; return wake count."""
    ts = time.time() if now is None else now
    presence_dir = root / "presence"
    if not presence_dir.is_dir():
        return 0
    woken = 0
    for path in sorted(presence_dir.glob("agy_*.json")):
        record = read_json(path)
        if not _eligible_app_record(record):
            continue
        if _process_session(root, record, agentapi_bin, state, ts):
            woken += 1
    return woken


def run_relay(root: Path, agentapi_bin: str, poll_interval: float, once: bool) -> int:
    stop_flag = {"stop": False}

    def _on_signal(_signum: int, _frame: Any) -> None:
        stop_flag["stop"] = True

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    state: dict[str, dict[str, Any]] = {}
    last_hb = 0.0
    try:
        while not stop_flag["stop"]:
            now = time.time()
            if now - last_hb >= _HEARTBEAT_REFRESH_SECONDS:
                write_heartbeat(root, agentapi_bin, now=now)
                last_hb = now
            relay_pass(root, agentapi_bin, state, now=now)
            if once:
                return 0
            time.sleep(max(0.2, poll_interval))
        return 0
    finally:
        if not once:
            remove_heartbeat(root)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="Run a single pass and exit.")
    parser.add_argument("--poll-interval", type=float, default=1.5, help="Poll interval in seconds.")
    parser.add_argument("--agentapi", default="", help="Override agentapi binary path.")
    args = parser.parse_args()

    if bus_disabled():
        return 0
    agentapi_bin = args.agentapi or shutil.which("agentapi") or ""
    if not agentapi_bin:
        print("[session-bus-relay] agentapi not found on PATH; run as an Antigravity App sidecar.", file=sys.stderr)
        return 1
    return run_relay(bus_root(), agentapi_bin, args.poll_interval, args.once)


if __name__ == "__main__":
    raise SystemExit(main())
