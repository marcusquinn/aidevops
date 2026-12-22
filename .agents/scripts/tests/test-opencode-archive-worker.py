#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for managed OpenCode V2 worker completion receipts (GH#43481)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import lib.opencode_archive_evidence as archive_evidence  # noqa: E402
import lib.opencode_archive_policy as archive_policy  # noqa: E402
import lib.opencode_archive_receipts as archive_receipts  # noqa: E402
import opencode_archive_worker as archive_worker  # noqa: E402


def _create_worker_db(db_path: Path, sid: str, overrides: dict[str, int | str | None] | None = None) -> None:
    opts = overrides or {}
    viewed = opts.get("viewed")
    busy = opts.get("busy", 1000)
    idle = opts.get("idle", 2000)
    outcome = opts.get("outcome", "succeeded")
    conn = sqlite3.connect(db_path)
    try:
        conn.executescript(
            """
            CREATE TABLE session_v2 (
                id TEXT PRIMARY KEY,
                parent_id TEXT,
                time_created INTEGER,
                time_updated INTEGER,
                time_busy INTEGER,
                time_idle INTEGER,
                idle_outcome TEXT,
                time_viewed INTEGER,
                time_archived INTEGER,
                time_suspended INTEGER,
                time_compacting INTEGER,
                fork_session_id TEXT,
                share_url TEXT,
                revert TEXT
            );
            CREATE TABLE session_inbox (session_id TEXT);
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT,
                time_created INTEGER,
                time_updated INTEGER
            );
            CREATE TABLE session_part (
                id TEXT PRIMARY KEY,
                session_id TEXT,
                time_created INTEGER,
                time_updated INTEGER
            );
            """
        )
        conn.execute(
            """INSERT INTO session_v2
               (id, parent_id, time_created, time_updated, time_busy, time_idle, idle_outcome, time_viewed)
               VALUES (?, NULL, 900, 2000, ?, ?, ?, ?)""",
            (sid, busy, idle, outcome, viewed),
        )
        conn.execute(
            "INSERT INTO session_message (id, session_id, time_created, time_updated) VALUES ('m1', ?, 1000, 1500)",
            (sid,),
        )
        conn.execute(
            "INSERT INTO session_part (id, session_id, time_created, time_updated) VALUES ('p1', ?, 1000, 1500)",
            (sid,),
        )
        conn.commit()
    finally:
        conn.close()


def _create_ledger(ledger_path: Path, *sids: str) -> None:
    conn = sqlite3.connect(ledger_path)
    try:
        conn.execute(
            "CREATE TABLE worker_sessions (session_id TEXT PRIMARY KEY, recorded_at TEXT)"
        )
        for sid in sids:
            conn.execute(
                "INSERT INTO worker_sessions (session_id, recorded_at) VALUES (?, '2026-12-21T20:00:00Z')",
                (sid,),
            )
        conn.commit()
    finally:
        conn.close()


class TestOpenCodeArchiveWorkerReceipts(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        self.v2_root = self.root / "opencode-v2"
        self.state = self.v2_root / "archive-sync"
        self.state.mkdir(parents=True, mode=0o700)
        self.enabled = self.state / "enabled"
        self.enabled.write_bytes(b"enabled\n")
        self.enabled.chmod(0o600)
        self.ledger = self.root / "state.db"
        self.bus_dir = self.root / "session-bus"
        (self.bus_dir / "presence").mkdir(parents=True, mode=0o700)
        self.work_dir = self.root / "work"
        self.work_dir.mkdir(parents=True, mode=0o700)
        self.worker_db = self.root / "worker.db"
        self.sid = "ses_worker_test_43481"
        _create_worker_db(self.worker_db, self.sid)
        self.worker_db.chmod(0o600)
        _create_ledger(self.ledger, self.sid)
        self.ledger.chmod(0o600)

        self._patches = [
            mock.patch.object(archive_policy, "ROOT", self.v2_root),
            mock.patch.object(archive_policy, "STATE", self.state),
            mock.patch.object(archive_policy, "ENABLED", self.enabled),
            mock.patch.object(archive_policy, "LEDGER", self.ledger),
            mock.patch.object(archive_receipts, "ROOT", self.v2_root),
            mock.patch.object(archive_receipts, "STATE", self.state),
            mock.patch.object(archive_evidence, "ROOT", self.v2_root),
            mock.patch.object(archive_evidence, "STATE", self.state),
            mock.patch.object(archive_evidence, "LEDGER", self.ledger),
            mock.patch.object(archive_worker, "ROOT", self.v2_root),
            mock.patch.object(archive_worker, "STATE", self.state),
            mock.patch.object(archive_worker, "ENABLED", self.enabled),
            mock.patch.object(archive_worker, "LEDGER", self.ledger),
            mock.patch.dict(
                os.environ,
                {
                    "AIDEVOPS_SESSION_BUS_DIR": str(self.bus_dir),
                    "AIDEVOPS_WORK_DIR": str(self.work_dir),
                },
                clear=False,
            ),
        ]
        for patcher in self._patches:
            patcher.start()

    def tearDown(self) -> None:
        for patcher in reversed(self._patches):
            patcher.stop()
        self._tmp.cleanup()

    def _write_presence(self, record: dict) -> Path:
        path = self.bus_dir / "presence" / f"{self.sid}.json"
        path.write_text(json.dumps(record), encoding="utf-8")
        path.chmod(0o600)
        return path

    def test_dead_headless_presence_allows_complete_receipt(self) -> None:
        self._write_presence({
            "v": 1,
            "session_id": self.sid,
            "kind": "headless",
            "pid": 99999999,
            "start_token": "ps:Mon Dec 21 20:00:00 2026",
        })
        with mock.patch.object(archive_evidence, "exited", return_value=True):
            sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, self.sid)
        self.assertEqual(reason, "")
        receipt = json.loads((self.state / f"{self.sid}.worker").read_text(encoding="utf-8"))
        self.assertIn("generation", receipt)
        self.assertIsInstance(receipt.get("at"), int)

    def test_live_headless_presence_blocks_with_reason(self) -> None:
        live_token = archive_evidence._pid_start_token(os.getpid()) or "ps:Mon Dec 21 20:00:00 2026"
        self._write_presence({
            "v": 1,
            "session_id": self.sid,
            "kind": "headless",
            "pid": os.getpid(),
            "start_token": live_token,
        })
        with mock.patch.object(archive_evidence, "_pid_start_token", return_value=live_token):
            sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "presence_live")
        receipt = json.loads((self.state / f"{self.sid}.worker").read_text(encoding="utf-8"))
        self.assertEqual(receipt.get("reason"), "presence_live")
        self.assertNotIn("generation", receipt)

    def test_recycled_pid_headless_presence_is_detached(self) -> None:
        self._write_presence({
            "v": 1,
            "session_id": self.sid,
            "kind": "headless",
            "pid": os.getpid(),
            "start_token": "ps:Mon Dec 21 10:00:00 2026",
        })
        with mock.patch.object(
            archive_evidence, "_pid_start_token", return_value="ps:Mon Dec 21 21:00:00 2026"
        ):
            sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, self.sid)
        self.assertEqual(reason, "")

    def test_interactive_tui_presence_stays_protected_even_if_pid_exited(self) -> None:
        self._write_presence({
            "v": 1,
            "session_id": self.sid,
            "kind": "tui",
            "pid": 99999999,
            "start_token": "ps:Mon Dec 21 20:00:00 2026",
        })
        with mock.patch.object(archive_evidence, "exited", return_value=True):
            sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "presence_live")

    def test_symlink_presence_fails_closed(self) -> None:
        target = self.root / "target.json"
        target.write_text('{"kind":"headless","pid":99999999}', encoding="utf-8")
        link = self.bus_dir / "presence" / f"{self.sid}.json"
        link.symlink_to(target)
        sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "presence_live")

    def test_viewed_session_records_guard_reason(self) -> None:
        viewed_db = self.root / "viewed.db"
        _create_worker_db(viewed_db, self.sid, {"viewed": 2500})
        viewed_db.chmod(0o600)
        sid, reason = archive_worker.record_merge_with_reason(viewed_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "guard_time_viewed")

    def test_done_marker_preserves_manual_restore(self) -> None:
        done = self.state / f"{self.sid}.done"
        done.write_text("worker 1700000000\n", encoding="utf-8")
        done.chmod(0o600)
        sid, reason = archive_worker.record_merge_with_reason(self.worker_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "already_done")

    def test_same_millisecond_idle_equals_busy_succeeds(self) -> None:
        fast_db = self.root / "fast.db"
        _create_worker_db(fast_db, self.sid, {"busy": 2000, "idle": 2000})
        fast_db.chmod(0o600)
        sid, reason = archive_worker.record_merge_with_reason(fast_db)
        self.assertEqual(sid, self.sid)
        self.assertEqual(reason, "")


if __name__ == "__main__":
    unittest.main()
