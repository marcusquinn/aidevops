#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit and integration tests for `aidevops agy-serve` loopback wake server."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess  # nosec B404 -- runs local agy-serve CLI against fake stream-json stub
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request

SCRIPTS = Path(__file__).resolve().parents[1]
AGY_SERVE = SCRIPTS / "agy-serve.py"


def _make_fake_agy(root: Path, reply_bus_dir: Path | None = None) -> Path:
    script = root / "fake-agy.py"
    bus_str = str(reply_bus_dir) if reply_bus_dir else ""
    script.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, pathlib, re, sys\n"
        "conv = 'fake-conv-123456'\n"
        "turns = 0\n"
        "history = []\n"
        "print('warning: non-json startup notice', flush=True)\n"
        "print(json.dumps({'event': 'init', 'conversation_id': conv}), flush=True)\n"
        "for raw in sys.stdin:\n"
        "    line = raw.strip()\n"
        "    if not line:\n"
        "        continue\n"
        "    msg = json.loads(line)\n"
        "    content = str(msg.get('message', {}).get('content', ''))\n"
        "    turns += 1\n"
        "    history.append(content)\n"
        "    # Simulate replying over the session bus when a framed ask arrives.\n"
        f"    bus_dir = {bus_str!r}\n"
        "    matches = re.findall(r'aidevops sessions reply (msg_[A-Za-z0-9]+)', content)\n"
        "    if bus_dir and matches:\n"
        "        outbox = pathlib.Path(bus_dir) / 'outbox' / 'cli'\n"
        "        outbox.mkdir(parents=True, exist_ok=True)\n"
        "        (outbox / f'1700000000002-msg_rep{turns}.json').write_text(json.dumps({\n"
        "            'v': 1, 'id': f'msg_rep{turns}', 'type': 'reply', 're': matches[-1],\n"
        "            'from': {'session_id': f'agy_{os.environ.get(\"ANTIGRAVITY_CONVERSATION_ID\", \"\")}', 'handle': 'srv'},\n"
        "            'text': f'echo:{turns}:{os.environ.get(\"ANTIGRAVITY_CONVERSATION_ID\", \"\")}',\n"
        "        }) + '\\n', encoding='utf-8')\n"
        "    resp = f'turn={turns} prev={history[-2] if len(history) > 1 else \"none\"} cur={content[:40]}'\n"
        "    print(json.dumps({'event': 'result', 'result': {\n"
        "        'conversation_id': conv, 'status': 'SUCCESS', 'response': resp, 'num_turns': turns,\n"
        "    }}), flush=True)\n",
        encoding="utf-8",
    )
    script.chmod(0o700)
    return script


def _run_cli(args: list[str], env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # nosec B603 -- fixed local agy-serve.py test invocation
        [sys.executable, str(AGY_SERVE), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )


def _queue_bus_msg(bus: Path, sid: str, msg_id: str, msg_type: str = "ask", hops: int = 0) -> None:
    inbox = bus / "inbox" / sid
    inbox.mkdir(parents=True, exist_ok=True)
    payload = {
        "v": 1,
        "id": msg_id,
        "type": msg_type,
        "from": {"session_id": "", "handle": "shell:test", "origin": "cli"},
        "to": sid,
        "text": f"question {msg_id}",
        "hops": hops,
        "created_ms": 1700000000001,
    }
    (inbox / f"1700000000001-{msg_id}.json").write_text(json.dumps(payload) + "\n", encoding="utf-8")


class AgyServeTests(unittest.TestCase):
    def test_daemon_http_auth_multiturn_bus_wake_and_stop(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bus = root / "bus"
            state = root / "agy-serve"
            work = root / "workspace"
            work.mkdir()
            fake_agy = _make_fake_agy(root, reply_bus_dir=bus)
            env = {
                **os.environ,
                "AIDEVOPS_SESSION_BUS_DIR": str(bus),
                "AIDEVOPS_AGY_SERVE_DIR": str(state),
            }

            started = _run_cli(
                ["start", "--daemon", "--cwd", str(work), "--title", "Issue #99: warm agy", "--agy-bin", str(fake_agy), "--json"],
                env,
            )
            self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
            info = json.loads(started.stdout)
            sid = info["session_id"]
            url = info["url"]

            try:
                # 0600 state file holds bearer token; token is never exposed in start/status output.
                st_file = state / f"{sid}.json"
                self.assertEqual(stat.S_IMODE(st_file.stat().st_mode), 0o600)
                st_data = json.loads(st_file.read_text(encoding="utf-8"))
                self.assertNotIn(st_data["token"], started.stdout)

                # Unauthenticated /prompt is rejected with 401 (#aidevops:trust-boundary).
                req = urllib.request.Request(
                    f"{url}/prompt",
                    data=b'{"prompt":"unauth"}',
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req, timeout=5)  # nosec B310 -- loopback test
                self.assertEqual(ctx.exception.code, 401)
                ctx.exception.close()

                # Warm multi-turn HTTP /prompt preserves state across turns in one process.
                t1 = _run_cli(["send", sid, "alpha-token", "--json"], env)
                self.assertEqual(t1.returncode, 0, t1.stdout + t1.stderr)
                self.assertIn("turn=1", json.loads(t1.stdout)["response"])

                t2 = _run_cli(["send", sid, "second-turn", "--json"], env)
                self.assertEqual(t2.returncode, 0, t2.stdout + t2.stderr)
                r2 = json.loads(t2.stdout)["response"]
                self.assertIn("turn=2", r2)
                self.assertIn("prev=alpha-token", r2)

                # Presence record registers kind=agy-serve with loopback server_url.
                pres = json.loads((bus / "presence" / f"{sid}.json").read_text(encoding="utf-8"))
                self.assertEqual(pres["kind"], "agy-serve")
                self.assertTrue(pres["messageable"])
                self.assertEqual(pres["server_url"], url)

                # Info and hops>=3 messages do not wake; ask wakes and routes reply via ANTIGRAVITY_CONVERSATION_ID.
                _queue_bus_msg(bus, sid, "msg_info1", msg_type="info")
                _queue_bus_msg(bus, sid, "msg_hop3", msg_type="ask", hops=3)
                time.sleep(1.3)
                self.assertFalse((bus / "outbox" / "cli").exists())

                _queue_bus_msg(bus, sid, "msg_wake1", msg_type="ask", hops=0)
                deadline = time.time() + 6.0
                outbox_files: list[Path] = []
                while time.time() < deadline:
                    outbox_files = list((bus / "outbox" / "cli").glob("*.json"))
                    if outbox_files:
                        break
                    time.sleep(0.15)
                self.assertEqual(len(outbox_files), 1, "bus ask should wake agy-serve and trigger reply")
                reply = json.loads(outbox_files[0].read_text(encoding="utf-8"))
                self.assertEqual(reply["re"], "msg_wake1")
                self.assertEqual(reply["from"]["session_id"], sid)

                # Status reports live server without leaking bearer token.
                status = _run_cli(["status", "--json"], env)
                self.assertEqual(status.returncode, 0, status.stdout + status.stderr)
                rows = json.loads(status.stdout)
                self.assertEqual(len(rows), 1)
                self.assertTrue(rows[0]["healthy"])
                self.assertNotIn("token", rows[0])
            finally:
                stopped = _run_cli(["stop", sid], env)
                self.assertEqual(stopped.returncode, 0, stopped.stdout + stopped.stderr)

            self.assertFalse((state / f"{sid}.json").exists())
            self.assertFalse((bus / "presence" / f"{sid}.json").exists())


if __name__ == "__main__":
    unittest.main()
