#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Regression tests for the Antigravity App session-bus wake relay sidecar."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import time
import unittest

HOOKS = Path(__file__).resolve().parents[2] / "hooks"
sys.path.insert(0, str(HOOKS))

import _antigravity_session_bus_relay_io as relay_io  # noqa: E402
import antigravity_session_bus_relay as relay  # noqa: E402


def _make_fake_agentapi(root: Path, log_path: Path, exit_code: int = 0, name: str = "fake-agentapi.py") -> Path:
    script = root / name
    script.write_text(
        "#!/usr/bin/env python3\n"
        "import json, pathlib, sys\n"
        f"pathlib.Path({str(log_path)!r}).open('a', encoding='utf-8').write(json.dumps(sys.argv[1:]) + '\\n')\n"
        f"raise SystemExit({exit_code})\n",
        encoding="utf-8",
    )
    script.chmod(0o700)
    return script


def _write_presence(
    bus: Path,
    conv_id: str,
    status: str = "idle",
    runtime: str = "antigravity-app",
    pid: int | None = None,
) -> str:
    sid = f"agy_{conv_id}"
    target_pid = os.getpid() if pid is None else pid
    path = bus / "presence" / f"{sid}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps({
            "v": 1,
            "session_id": sid,
            "pid": target_pid,
            "start_token": "",
            "kind": "antigravity",
            "runtime": runtime,
            "messageable": True,
            "status": status,
            "handle": f"repo-{conv_id[-6:]}",
            "updated_epoch": int(time.time()),
        }) + "\n",
        encoding="utf-8",
    )
    return sid


def _queue_message(bus: Path, sid: str, msg_id: str, **overrides: object) -> None:
    inbox = bus / "inbox" / sid
    inbox.mkdir(parents=True, exist_ok=True)
    sender: dict[str, object] = {
        "session_id": "ses_peer1",
        "handle": "peer",
        "origin": overrides.get("origin", "opencode"),
    }
    if overrides.get("trust") is not None:
        sender["trust"] = overrides["trust"]
    payload = {
        "v": 1,
        "id": msg_id,
        "type": overrides.get("msg_type", "ask"),
        "from": sender,
        "to": sid,
        "text": f"message {msg_id}",
        "hops": overrides.get("hops", 0),
        "created_ms": 1700000000001,
    }
    (inbox / f"1700000000001-{msg_id}.json").write_text(json.dumps(payload) + "\n", encoding="utf-8")


class AntigravityWakeRelayTests(unittest.TestCase):
    def test_wakes_idle_app_session_once_and_preserves_inbox(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bus = root / "bus"
            log = root / "calls.jsonl"
            agentapi = _make_fake_agentapi(root, log, exit_code=0)
            conv_id = "conv-app-111111"
            sid = _write_presence(bus, conv_id, status="idle", runtime="antigravity-app")
            _queue_message(bus, sid, "msg_ask1", msg_type="ask")

            hb = relay_io.write_heartbeat(bus, str(agentapi))
            self.assertEqual(stat.S_IMODE(hb.stat().st_mode), 0o600)

            state: dict = {}
            self.assertEqual(relay.relay_pass(bus, str(agentapi), state, now=1000.0), 1)
            # Same message ID is not double-woken before PreInvocation claims it.
            self.assertEqual(relay.relay_pass(bus, str(agentapi), state, now=1002.0), 0)
            # Inbox file remains intact so PreInvocation performs the atomic claim.
            self.assertTrue((bus / "inbox" / sid / "1700000000001-msg_ask1.json").is_file())

            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:2], ["send-message", conv_id])
            self.assertIn("msg_ask1", calls[0][2])

            relay_io.remove_heartbeat(bus)
            self.assertFalse(hb.exists())

    def test_skips_busy_cli_info_hops_and_unverified_chat(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bus = root / "bus"
            log = root / "calls.jsonl"
            agentapi = _make_fake_agentapi(root, log, exit_code=0)

            busy_sid = _write_presence(bus, "conv-busy-1", status="busy", runtime="antigravity-app")
            cli_sid = _write_presence(bus, "conv-cli-1", status="idle", runtime="antigravity-cli")
            app_sid = _write_presence(bus, "conv-app-2", status="idle", runtime="antigravity-app")

            _queue_message(bus, busy_sid, "msg_b1", msg_type="ask")
            _queue_message(bus, cli_sid, "msg_c1", msg_type="ask")
            _queue_message(bus, app_sid, "msg_info", msg_type="info")
            _queue_message(bus, app_sid, "msg_hops", msg_type="ask", hops=3)
            _queue_message(
                bus,
                app_sid,
                "msg_chatunopt",
                msg_type="ask",
                origin="chat:matrix:!room",
                trust={"verified": True, "owner": True},
            )
            _queue_message(
                bus,
                app_sid,
                "msg_chatunver",
                msg_type="ask",
                origin="chat:matrix:!room",
                trust={"verified": False, "owner": False},
            )

            state: dict = {}
            self.assertEqual(relay.relay_pass(bus, str(agentapi), state, now=2000.0), 0)
            self.assertFalse(log.exists())

            # Opting into chat-wake allows verified owner chat asks, still blocking unverified ones.
            cw = bus / "chat-wake" / f"{app_sid}.json"
            cw.parent.mkdir(parents=True, exist_ok=True)
            cw.write_text(json.dumps({"v": 1, "enabled": True}) + "\n", encoding="utf-8")
            self.assertEqual(relay.relay_pass(bus, str(agentapi), state, now=2005.0), 1)

    def test_backoff_and_hourly_rate_limit(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bus = root / "bus"
            fail_log = root / "fail.jsonl"
            ok_log = root / "ok.jsonl"
            fail_api = _make_fake_agentapi(root, fail_log, exit_code=1, name="fail-agentapi.py")
            ok_api = _make_fake_agentapi(root, ok_log, exit_code=0, name="ok-agentapi.py")
            sid = _write_presence(bus, "conv-rate-1", status="idle", runtime="antigravity-app")
            _queue_message(bus, sid, "msg_f1", msg_type="ask")

            state: dict = {}
            self.assertEqual(relay.relay_pass(bus, str(fail_api), state, now=100.0), 0)
            # Inside 30s backoff window -> skipped.
            self.assertEqual(relay.relay_pass(bus, str(ok_api), state, now=115.0), 0)
            # After backoff -> succeeds.
            self.assertEqual(relay.relay_pass(bus, str(ok_api), state, now=135.0), 1)

            for idx in range(2, 8):
                _queue_message(bus, sid, f"msg_r{idx}", msg_type="ask")
                woken = relay.relay_pass(bus, str(ok_api), state, now=135.0 + idx)
                expected = 1 if idx <= relay_io.WAKES_PER_HOUR else 0
                self.assertEqual(woken, expected, f"wake #{idx}")


if __name__ == "__main__":
    unittest.main()
