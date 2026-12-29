#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for managed OpenCode V2 worker completion receipts (GH#43481)."""

from __future__ import annotations

from contextlib import closing, redirect_stdout
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import sqlite3
import stat
import subprocess  # nosec B404 -- hermetic unit test harness for bash helpers
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import lib.opencode_archive_api as archive_api  # noqa: E402
import lib.opencode_archive_evidence as archive_evidence  # noqa: E402
import lib.opencode_archive_policy as archive_policy  # noqa: E402
import lib.opencode_archive_receipts as archive_receipts  # noqa: E402
import opencode_archive_research as research  # noqa: E402
import opencode_archive_sync as archive_sync  # noqa: E402
import opencode_archive_worker as archive_worker  # noqa: E402


def _insert_worker_session(
    conn: sqlite3.Connection,
    sid: str,
    overrides: dict[str, int | str | None] | None = None,
) -> None:
    opts = overrides or {}
    viewed = opts.get("viewed")
    busy = opts.get("busy", 1000)
    idle = opts.get("idle", 2000)
    outcome = opts.get("outcome", "succeeded")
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


def _create_worker_db(db_path: Path, sid: str, overrides: dict[str, int | str | None] | None = None) -> None:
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
        _insert_worker_session(conn, sid, overrides)
        conn.commit()
    finally:
        conn.close()


def _shq(value: object) -> str:
    return shlex.quote(str(value))


def _has_only_root_symlinks(path: Path) -> bool:
    cur = Path(path.anchor) if path.anchor else Path("/")
    for part in path.parts[1:]:
        cur = cur / part
        try:
            st = cur.lstat()
        except OSError:
            return False
        if stat.S_ISLNK(st.st_mode) and st.st_uid != 0:
            return False
    return True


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
        self.v2_root.mkdir(mode=0o700)
        self.v2_root.chmod(0o700)
        self.state = self.v2_root / "archive-sync"
        self.state.mkdir(mode=0o700)
        self.state.chmod(0o700)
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

    def test_research_completion_requires_one_exact_unprotected_generation(self) -> None:
        database = self.v2_root / "data/opencode/opencode.db"
        database.parent.mkdir(parents=True)
        self.worker_db.rename(database)
        with mock.patch.dict(os.environ, {"AIDEVOPS_OPENCODE_V2_ROOT": str(self.v2_root),
                                         "AIDEVOPS_OPENCODE_V2_DATA_HOME": str(self.v2_root / "data"),
                                         "AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE": "1",
                                         "AIDEVOPS_AI_RESEARCH_ARCHIVE_ON_COMPLETE": "1"}), \
                mock.patch.object(research, "ArchiveAPI") as factory:
            title = research.prepare()
            start = int(title.split()[-1].split("-")[0])
            with sqlite3.connect(database) as db:
                db.execute("ALTER TABLE session_v2 ADD COLUMN title TEXT")
                db.execute("ALTER TABLE session_v2 ADD COLUMN directory TEXT")
                db.execute("ALTER TABLE session_message ADD COLUMN type TEXT DEFAULT 'user'")
                db.execute("UPDATE session_v2 SET title=?,directory=?,time_created=?,time_updated=?,time_busy=?,time_idle=?",
                           (title, str(self.root), start, start, start, start))
            api = factory.return_value
            row = {"id": self.sid, "title": title, "outcome": "succeeded",
                   "time": dict.fromkeys(("created", "updated", "busy", "idle"), start)}
            api.session.return_value = row
            api.protected.return_value = {self.sid}
            research.finish(title, str(self.root))
            api.archive.assert_not_called()
            api.protected.return_value = set()
            with mock.patch.dict(os.environ, {"AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE": "0"}):
                self.assertFalse(research.prepare())
                research.finish(title, str(self.root))
            research.finish(title, str(self.work_dir))
            research.finish(title + "other", str(self.root))
            api.archive.assert_not_called()

            def resume(_sid):
                with sqlite3.connect(database) as connection:
                    connection.execute("UPDATE session_part SET time_updated=time_updated+1")
                return row

            api.session.side_effect = resume
            research.finish(title, str(self.root))
            api.archive.assert_not_called()
            api.session.side_effect = None
            research.finish(title, str(self.root))
            api.archive.assert_called_once_with(self.sid)
            self.assertFalse((self.state / f"{self.sid}.worker").exists())
            self.assertTrue((self.state / f"{self.sid}.done").is_file())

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

    def test_worker_db_symlink_ancestor_reports_reason(self) -> None:
        alias = self.root / "tmp-alias"
        real_dir = self.root / "real-tmp"
        real_dir.mkdir(mode=0o700)
        alias.symlink_to(real_dir)
        real_db = real_dir / "worker.db"
        _create_worker_db(real_db, self.sid)
        real_db.chmod(0o600)
        sid, reason = archive_worker.record_merge_with_reason(alias / "worker.db")
        self.assertEqual(sid, "")
        self.assertEqual(reason, "worker_db_symlink_ancestor")
        self.assertFalse((self.state / f"{self.sid}.worker").exists())

    def test_worker_db_group_writable_reports_reason(self) -> None:
        writable_db = self.root / "writable.db"
        _create_worker_db(writable_db, self.sid)
        writable_db.chmod(0o664)
        sid, reason = archive_worker.record_merge_with_reason(writable_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "worker_db_writable_mode")
        self.assertFalse((self.state / f"{self.sid}.worker").exists())

    def test_worker_db_symlink_file_fails_closed(self) -> None:
        link_db = self.root / "link.db"
        link_db.symlink_to(self.worker_db)
        sid, reason = archive_worker.record_merge_with_reason(link_db)
        self.assertEqual(sid, "")
        self.assertEqual(reason, "worker_db_symlink")

    def test_no_root_and_multiple_root_sessions_report_reasons(self) -> None:
        empty_db = self.root / "empty.db"
        _create_worker_db(empty_db, self.sid)
        with closing(sqlite3.connect(empty_db)) as conn:
            conn.execute("DELETE FROM session_v2")
            conn.commit()
        empty_db.chmod(0o600)
        self.assertEqual(archive_worker.record_merge_with_reason(empty_db), ("", "no_root_session"))

        multi_db = self.root / "multi.db"
        _create_worker_db(multi_db, self.sid)
        with closing(sqlite3.connect(multi_db)) as conn:
            conn.execute(
                """INSERT INTO session_v2
                   (id, parent_id, time_created, time_updated, time_busy, time_idle, idle_outcome)
                   VALUES ('ses_second_root', NULL, 900, 2000, 1000, 2000, 'succeeded')"""
            )
            conn.commit()
        multi_db.chmod(0o600)
        self.assertEqual(archive_worker.record_merge_with_reason(multi_db), ("", "multiple_root_sessions"))

    def test_unowned_state_and_absent_state_main_diagnostics(self) -> None:
        self.state.chmod(0o775)
        try:
            buf = io.StringIO()
            with redirect_stdout(buf):
                archive_worker.main("merged", str(self.worker_db))
            self.assertEqual(buf.getvalue().strip(), "reason=state_not_owned")
        finally:
            self.state.chmod(0o700)

        absent_root = self.root / "missing-opencode-v2"
        with mock.patch.object(archive_worker, "ROOT", absent_root):
            buf = io.StringIO()
            with redirect_stdout(buf):
                archive_worker.main("merged", str(self.worker_db))
            self.assertEqual(buf.getvalue().strip(), "reason=root_absent")

        absent_state = self.v2_root / "missing-archive-sync"
        with mock.patch.object(archive_worker, "STATE", absent_state):
            buf = io.StringIO()
            with redirect_stdout(buf):
                archive_worker.main("merged", str(self.worker_db))
            self.assertEqual(buf.getvalue(), "")

    def test_format_deferral_sanitizes_unknown_errors(self) -> None:
        self.assertEqual(
            archive_worker._format_deferral(ValueError("managed V2 loopback service unavailable")),
            "Managed worker archive deferred: ValueError (service_unavailable)",
        )
        self.assertEqual(
            archive_worker._format_deferral(ValueError("/private/secret/path")),
            "Managed worker archive deferred: ValueError",
        )
        self.assertEqual(
            archive_sync._format_deferral(ValueError("managed V2 service registration missing")),
            "Archive sync deferred: ValueError (service_missing); check managed V2 service and worker ledger",
        )
        self.assertEqual(
            archive_sync._format_deferral(ValueError("/private/secret/path")),
            "Archive sync deferred: ValueError; check managed V2 service and worker ledger",
        )

    def test_archive_api_distinguishes_registration_rejection_reasons(self) -> None:
        svc_dir = self.root / "svc-cases"
        svc_dir.mkdir(mode=0o700)
        missing_path = svc_dir / "missing.json"
        target_file = svc_dir / "target.json"
        target_file.write_text('{"url":"http://127.0.0.1:4567","pid":123}', encoding="utf-8")
        sym_path = svc_dir / "symlink.json"
        sym_path.symlink_to(target_file)
        dir_path = svc_dir / "not-a-file"
        dir_path.mkdir(mode=0o700)
        bad_json = svc_dir / "invalid.json"
        bad_json.write_text("{not-json", encoding="utf-8")
        no_url = svc_dir / "no-url.json"
        no_url.write_text('{"pid":123}', encoding="utf-8")
        non_loopback = svc_dir / "remote.json"
        non_loopback.write_text('{"url":"http://100.64.0.9:4567","pid":123}', encoding="utf-8")
        bad_url = svc_dir / "bad-url.json"
        bad_url.write_text('{"url":"ftp://127.0.0.1:4567","pid":123}', encoding="utf-8")
        localhost_url = svc_dir / "localhost.json"
        localhost_url.write_text('{"url":"http://localhost:4567","pid":123}', encoding="utf-8")

        cases = (
            (missing_path, "service_missing"),
            (sym_path, "service_symlink"),
            (dir_path, "service_not_file"),
            (bad_json, "service_invalid_json"),
            (no_url, "service_url_missing"),
            (non_loopback, "service_non_loopback"),
            (bad_url, "service_invalid_url"),
            (localhost_url, "service_non_ipv4_loopback"),
        )
        for path, expected_code in cases:
            with self.subTest(expected_code=expected_code):
                with self.assertRaises(ValueError) as ctx:
                    archive_api.ArchiveAPI(path)
                self.assertEqual(archive_api.deferral_reason_code(ctx.exception), expected_code)
                formatted = archive_sync._format_deferral(ctx.exception)
                self.assertIn(f"({expected_code})", formatted)
                self.assertNotIn("100.64.0.9", formatted)
                self.assertNotIn(str(path), formatted)

    def test_scheduled_deferral_counter_alerts_once_and_resets_on_success(self) -> None:
        fake_home = self.root / "alert-home"
        v2_root = fake_home / ".aidevops/runtimes/opencode-v2"
        archive_dir = v2_root / "archive-sync"
        toast_dir = fake_home / ".aidevops/.agent-workspace/state/v2-tui-toasts"
        log_file = fake_home / ".aidevops/logs/auto-update.log"
        archive_dir.mkdir(parents=True, mode=0o700)
        log_file.parent.mkdir(parents=True, mode=0o700)
        (archive_dir / "enabled").write_bytes(b"enabled\n")
        fake_scripts = self.root / "fake-scripts"
        fake_scripts.mkdir(mode=0o700)
        stub_sync = fake_scripts / "opencode_archive_sync.py"
        stub_sync.write_text(
            "import os, sys\n"
            "if os.environ.get('STUB_SYNC_OK') == '1':\n"
            "    print('Confirmed archived=1; remaining or skipped=0')\n"
            "    sys.exit(0)\n"
            "sys.exit('Archive sync deferred: ValueError (service_missing); check managed V2 service and worker ledger')\n",
            encoding="utf-8",
        )
        bash_bin = shutil.which("bash") or "/bin/bash"
        script = "\n".join(
            [
                "set -euo pipefail",
                f"export HOME={_shq(fake_home)}",
                f"export AIDEVOPS_OPENCODE_V2_ROOT={_shq(v2_root)}",
                f"export AIDEVOPS_V2_TOAST_DIR={_shq(toast_dir)}",
                "export AIDEVOPS_ARCHIVE_SYNC_ALERT_THRESHOLD=3",
                "export AIDEVOPS_ARCHIVE_SYNC_TOAST_INTERVAL_SECONDS=3600",
                "export AIDEVOPS_ARCHIVE_SYNC_NOW_EPOCH=1700000000",
                f"LOG_FILE={_shq(log_file)}",
                f"SCRIPT_DIR={_shq(fake_scripts)}",
                "log_warn() { printf '[WARN] %s\\n' \"$*\" >>\"$LOG_FILE\"; }",
                f"source {_shq(SCRIPTS_DIR / 'auto-update-freshness-lib.sh')}",
                "_run_opencode_v2_archive_sync",
                "_run_opencode_v2_archive_sync",
                "test ! -f \"$AIDEVOPS_V2_TOAST_DIR/toasts.jsonl\"",
                "_run_opencode_v2_archive_sync",
                "_run_opencode_v2_archive_sync",
                "SUMMARY=$(opencode_v2_archive_sync_deferral_summary)",
                "printf 'SUMMARY=%s\\n' \"$SUMMARY\"",
                "STUB_SYNC_OK=1 _run_opencode_v2_archive_sync",
                "if opencode_v2_archive_sync_deferral_summary >/dev/null 2>&1; then exit 1; fi",
            ]
        )
        proc = subprocess.run(  # nosec B603 -- hermetic unit test invoking bash with fixed script
            [bash_bin, "-c", script],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
        self.assertIn("SUMMARY=opencode2 archive sync deferred 4 consecutive cycle(s) (reason: service_missing)", proc.stdout)
        toast_lines = (toast_dir / "toasts.jsonl").read_text(encoding="utf-8").strip().splitlines()
        self.assertEqual(len(toast_lines), 1)
        payload = json.loads(toast_lines[0])
        self.assertIn("service_missing", payload["toast"]["message"])
        self.assertIn("opencode2 service start", payload["toast"]["message"])
        self.assertFalse((archive_dir / "deferral-state.json").exists())

    def test_shell_database_helpers_enforce_mode_canonicalize_and_log(self) -> None:
        fake_home = self.root / "home"
        v2_root = fake_home / ".aidevops/runtimes/opencode-v2"
        shared_db = v2_root / "data/opencode/opencode.db"
        state_dir = v2_root / "archive-sync"
        headless_dir = fake_home / ".aidevops/.agent-workspace/headless-runtime"
        logs_dir = fake_home / ".aidevops/logs"
        v2_root.mkdir(parents=True, mode=0o700)
        v2_root.chmod(0o700)
        shared_db.parent.mkdir(parents=True, mode=0o700)
        state_dir.mkdir(mode=0o700)
        state_dir.chmod(0o700)
        headless_dir.mkdir(parents=True, mode=0o700)
        (state_dir / "enabled").write_bytes(b"enabled\n")
        (state_dir / "enabled").chmod(0o600)
        _create_worker_db(shared_db, "ses_shared_schema")
        shared_db.chmod(0o600)
        sid_tightened = "ses_worker_tightened_43590"
        sid_writable_dir = "ses_worker_writabledir_43590"
        _create_ledger(headless_dir / "state.db", self.sid, sid_tightened, sid_writable_dir)
        (headless_dir / "state.db").chmod(0o600)

        # Build a 0664 schema template with a non-empty migration ledger to verify
        # _seed_worker_db_from_schema_template yields 0600 under umask 0002.
        template_db = self.root / "template.db"
        with closing(sqlite3.connect(template_db)) as conn:
            conn.execute("CREATE TABLE migration (id TEXT PRIMARY KEY)")
            conn.execute("INSERT INTO migration VALUES ('m0')")
            conn.commit()
        template_db.chmod(0o664)
        seeded_db = self.root / "seeded.db"

        # Untrusted symlink attack fixtures:
        # 1) user-owned symlink 3+ levels up
        # 2) symlinked isolated_dir with trailing double-slash (sym//opencode/opencode.db)
        # 3) path containing ..
        # 4) symlinked opencode.db file
        real_tree = self.root / "real-tree"
        (real_tree / "isolated/opencode").mkdir(parents=True, mode=0o700)
        worker_db_real = real_tree / "isolated/opencode/opencode.db"
        user_alias = self.root / "user-alias"
        user_alias.symlink_to(real_tree)
        if hasattr(os, "geteuid") and os.geteuid() == 0:
            os.lchown(user_alias, 65534, 65534)
        sym_isolated = self.root / "sym-isolated"
        sym_isolated.symlink_to(real_tree / "isolated")
        sym_db = real_tree / "isolated/opencode/symlink.db"
        sym_db.symlink_to(worker_db_real)
        user_ancestor_path = user_alias / "isolated/opencode/opencode.db"
        double_slash_sym_path = f"{sym_isolated}//opencode/opencode.db"
        dotdot_path = f"{real_tree}/isolated/../isolated/opencode/opencode.db"

        # 0664 worker DB in a private 0700 dir (tightened to 0600) vs 0775 dir (rejected).
        priv_iso = self.root / "priv-iso"
        (priv_iso / "opencode").mkdir(parents=True, mode=0o700)
        priv_iso.chmod(0o700)
        priv_db = priv_iso / "opencode/opencode.db"
        _create_worker_db(priv_db, sid_tightened)
        priv_db.chmod(0o664)

        grp_iso = self.root / "grp-iso"
        (grp_iso / "opencode").mkdir(parents=True, mode=0o700)
        grp_iso.chmod(0o775)
        grp_db = grp_iso / "opencode/opencode.db"
        _create_worker_db(grp_db, sid_writable_dir)
        grp_db.chmod(0o664)

        # Use the default OS temp root when its symlink ancestors (if any) are
        # root-owned (e.g. macOS /var -> /private/var); fall back to the
        # controlled physical fixture root if TMPDIR points through a user symlink.
        sys_tmp = Path(tempfile.gettempdir())
        tmp_base = str(sys_tmp) if _has_only_root_symlinks(sys_tmp) else str(self.root)
        os_tmp_parent = tempfile.mkdtemp(prefix="aidevops-43590-", dir=tmp_base)
        try:
            os_iso = Path(os_tmp_parent) / "opencode"
            os_iso.mkdir(mode=0o700)
            os_db_via_tmp = f"{os_tmp_parent}/opencode/opencode.db"
            os_db_physical = str((Path(os_tmp_parent).resolve()) / "opencode/opencode.db")
            bash_bin = shutil.which("bash") or "/bin/bash"
            bash_prelude = "\n".join(
                [
                    "set -euo pipefail",
                    f"export HOME={_shq(fake_home)}",
                    "export AIDEVOPS_OPENCODE_PROFILE='v2'",
                    f"export AIDEVOPS_HEADLESS_RUNTIME_DIR={_shq(headless_dir)}",
                    f"export AIDEVOPS_WORKER_DB_TEMPLATE={_shq(template_db)}",
                    f"export STATE_DB={_shq(headless_dir / 'state.db')}",
                    f"export AIDEVOPS_LOGS_DIR={_shq(logs_dir)}",
                    f"export AIDEVOPS_SESSION_BUS_DIR={_shq(self.bus_dir)}",
                    f"export AIDEVOPS_WORK_DIR={_shq(self.work_dir)}",
                    f"SCRIPT_DIR={_shq(SCRIPTS_DIR)}",
                    f"source {_shq(SCRIPTS_DIR / 'shared-constants.sh')}",
                    f"source {_shq(SCRIPTS_DIR / 'headless-runtime-lib.sh')}",
                    "umask 0002",
                ]
            )
            init_script = "\n".join(
                [
                    bash_prelude,
                    f"_initialize_worker_db_from_shared_schema_once {_shq(worker_db_real)} {_shq(shared_db)}",
                    f"_seed_worker_db_from_schema_template {_shq(seeded_db)}",
                    f"_initialize_worker_db_from_shared_schema_once {_shq(os_db_via_tmp)} {_shq(shared_db)}",
                ]
            )
            init_proc = subprocess.run(  # nosec B603 -- hermetic unit test invoking bash with fixed script
                [bash_bin, "-c", init_script],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(init_proc.returncode, 0, f"stdout={init_proc.stdout}\nstderr={init_proc.stderr}")

            with closing(sqlite3.connect(os_db_via_tmp)) as conn:
                _insert_worker_session(conn, self.sid)
                conn.commit()

            archive_script = "\n".join(
                [
                    bash_prelude,
                    f"rc_user=0; out_user=$(_canonicalize_managed_v2_worker_db {_shq(user_ancestor_path)}) || rc_user=$?",
                    f"rc_dbl=0; out_dbl=$(_canonicalize_managed_v2_worker_db {_shq(double_slash_sym_path)}) || rc_dbl=$?",
                    f"rc_dot=0; out_dot=$(_canonicalize_managed_v2_worker_db {_shq(dotdot_path)}) || rc_dot=$?",
                    f"rc_sym=0; out_sym=$(_canonicalize_managed_v2_worker_db {_shq(sym_db)}) || rc_sym=$?",
                    f"rc_os=0; out_os=$(_canonicalize_managed_v2_worker_db {_shq(os_db_via_tmp)}) || rc_os=$?",
                    "printf 'RC_USER=%s OUT_USER=%s\\nRC_DBL=%s OUT_DBL=%s\\nRC_DOT=%s OUT_DOT=%s\\nRC_SYM=%s OUT_SYM=%s\\nRC_OS=%s OUT_OS=%s\\n' \\",
                    '  "$rc_user" "$out_user" "$rc_dbl" "$out_dbl" "$rc_dot" "$out_dot" "$rc_sym" "$out_sym" "$rc_os" "$out_os"',
                    f"_archive_completed_v2_worker_sessions {_shq(os_db_via_tmp)} {_shq(shared_db)}",
                    f"_archive_completed_v2_worker_sessions {_shq(priv_db)} {_shq(shared_db)}",
                    f"_archive_completed_v2_worker_sessions {_shq(grp_db)} {_shq(shared_db)}",
                ]
            )
            proc = subprocess.run(  # nosec B603 -- hermetic unit test invoking bash with fixed script
                [bash_bin, "-c", archive_script],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
            self.assertEqual(stat.S_IMODE(worker_db_real.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(seeded_db.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(priv_db.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(grp_db.stat().st_mode), 0o664)
            self.assertIn(f"RC_USER=1 OUT_USER={user_ancestor_path}", proc.stdout)
            self.assertIn(f"RC_DBL=1 OUT_DBL={double_slash_sym_path}", proc.stdout)
            self.assertIn(f"RC_DOT=1 OUT_DOT={dotdot_path}", proc.stdout)
            self.assertIn(f"RC_SYM=1 OUT_SYM={sym_db}", proc.stdout)
            self.assertIn(f"RC_OS=0 OUT_OS={os_db_physical}", proc.stdout)
            # Legitimate OS-alias and 0700-dir tightened DBs both wrote receipts.
            for expected_sid in (self.sid, sid_tightened):
                receipt_path = state_dir / f"{expected_sid}.worker"
                self.assertTrue(receipt_path.is_file(), f"missing receipt for {expected_sid}")
                receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
                self.assertIn("generation", receipt)
            # Group-writable isolated dir refused tightening and wrote no receipt.
            self.assertFalse((state_dir / f"{sid_writable_dir}.worker").exists())
            diag_log = logs_dir / "opencode-archive-worker.log"
            self.assertTrue(diag_log.is_file(), f"missing diag log; stdout={proc.stdout} stderr={proc.stderr}")
            diag_text = diag_log.read_text(encoding="utf-8")
            self.assertIn("managed_v2_archive_deferred", diag_text)
            self.assertIn("service_missing", diag_text)
            self.assertIn("reason=worker_db_writable_mode", diag_text)
        finally:
            shutil.rmtree(os_tmp_parent, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
