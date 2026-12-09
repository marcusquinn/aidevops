#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Dual-DB (OpenCode V1 + OpenCode V2 + hybrid) tests for interrogation scripts."""

from __future__ import annotations

import base64
from contextlib import closing
import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
MINER_DIR = SCRIPTS_DIR / "session-miner"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
if str(MINER_DIR) not in sys.path:
    sys.path.insert(0, str(MINER_DIR))

import buzz_doctor_telemetry
import opencode_db_compat
import session_output_opencode
import session_tail_query
import session_text_search
import session_time_db
from readers.opencode_reader import OpenCodeReader, iter_sessions_from_conn


def _load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


repo_layout_sqlite = _load_module("repo_layout_migrate_sqlite_test", "repo_layout_migrate-sqlite.py")
report_token_use = _load_module("report_token_use_helper_test", "report-token-use-helper.py")


V1_DDL = """
CREATE TABLE project (
    id TEXT PRIMARY KEY,
    worktree TEXT NOT NULL
);
CREATE TABLE session (
    id TEXT PRIMARY KEY,
    project_id TEXT,
    parent_id TEXT,
    slug TEXT,
    directory TEXT,
    path TEXT,
    title TEXT,
    version TEXT,
    agent TEXT,
    model TEXT,
    tokens_input INTEGER DEFAULT 0,
    tokens_output INTEGER DEFAULT 0,
    tokens_reasoning INTEGER DEFAULT 0,
    tokens_cache_read INTEGER DEFAULT 0,
    tokens_cache_write INTEGER DEFAULT 0,
    cost REAL DEFAULT 0,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    time_compacting INTEGER
);
CREATE TABLE message (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    data TEXT NOT NULL
);
CREATE TABLE part (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    data TEXT NOT NULL
);
"""

V2_DDL = """
CREATE TABLE IF NOT EXISTS project (
    id TEXT PRIMARY KEY,
    worktree TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS session_v2 (
    id TEXT PRIMARY KEY,
    project_id TEXT,
    workspace_id TEXT,
    parent_id TEXT,
    slug TEXT,
    directory TEXT,
    path TEXT,
    title TEXT,
    version TEXT,
    summary_diffs TEXT,
    agent TEXT,
    model TEXT,
    tokens_input INTEGER DEFAULT 0,
    tokens_output INTEGER DEFAULT 0,
    tokens_reasoning INTEGER DEFAULT 0,
    tokens_cache_read INTEGER DEFAULT 0,
    tokens_cache_write INTEGER DEFAULT 0,
    cost REAL DEFAULT 0,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    time_compacting INTEGER
);
CREATE TABLE IF NOT EXISTS session_message (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    type TEXT NOT NULL,
    seq INTEGER NOT NULL DEFAULT 0,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    data TEXT NOT NULL
);
"""


def _seed_v1(conn: sqlite3.Connection, *, sid: str = "ses_v1_abcdef", repo: str = "/repo/alpha", ts: int = 1760000000000) -> None:
    conn.executescript(V1_DDL)
    conn.execute("INSERT OR IGNORE INTO project VALUES ('proj_v1', ?)", (repo,))
    conn.execute(
        """INSERT INTO session (id, project_id, parent_id, directory, path, title, agent, model,
           tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write,
           cost, time_created, time_updated, time_compacting)
           VALUES (?, 'proj_v1', NULL, ?, ?, 'V1 Legacy Session', 'Build+', ?, 100, 40, 10, 20, 5, 0.12, ?, ?, NULL)""",
        (sid, repo, repo, json.dumps({"providerID": "anthropic", "id": "claude-sonnet-4-6"}), ts, ts + 5000),
    )
    conn.execute(
        "INSERT INTO message VALUES ('msg_v1_u', ?, ?, ?, ?)",
        (sid, ts, ts, json.dumps({"role": "user", "time": {"created": ts}})),
    )
    conn.execute(
        "INSERT INTO message VALUES ('msg_v1_a', ?, ?, ?, ?)",
        (
            sid,
            ts + 1000,
            ts + 2000,
            json.dumps({
                "role": "assistant",
                "providerID": "anthropic",
                "modelID": "claude-sonnet-4-6",
                "time": {"created": ts + 1000, "completed": ts + 2000},
                "tokens": {"input": 100, "output": 40, "reasoning": 10, "cache": {"read": 20, "write": 5}},
            }),
        ),
    )
    png_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\nv1test").decode("ascii")
    conn.execute(
        "INSERT INTO part VALUES ('prt_v1_u_txt', 'msg_v1_u', ?, ?, ?, ?)",
        (sid, ts, ts, json.dumps({"type": "text", "text": "check v1 legacy preference remember_me_v1"})),
    )
    conn.execute(
        "INSERT INTO part VALUES ('prt_v1_u_img', 'msg_v1_u', ?, ?, ?, ?)",
        (sid, ts + 10, ts + 10, json.dumps({"type": "file", "mime": "image/png", "url": f"data:image/png;base64,{png_b64}"})),
    )
    conn.execute(
        "INSERT INTO part VALUES ('prt_v1_a_txt', 'msg_v1_a', ?, ?, ?, ?)",
        (sid, ts + 1100, ts + 1100, json.dumps({"type": "text", "text": "v1 assistant reply"})),
    )
    conn.execute(
        "INSERT INTO part VALUES ('prt_v1_a_tool', 'msg_v1_a', ?, ?, ?, ?)",
        (
            sid,
            ts + 1200,
            ts + 1500,
            json.dumps({
                "type": "tool",
                "tool": "bash",
                "state": {
                    "status": "completed",
                    "input": {"command": "echo v1", "description": "run v1 check"},
                    "output": "v1-ok",
                    "metadata": {"exit": 0},
                },
            }),
        ),
    )
    conn.commit()


def _seed_v2(conn: sqlite3.Connection, *, sid: str = "ses_v2_123456", repo: str = "/repo/beta", ts: int = 1760000100000) -> None:
    conn.executescript(V2_DDL)
    conn.execute("INSERT OR IGNORE INTO project VALUES ('proj_v2', ?)", (repo,))
    conn.execute(
        """INSERT INTO session_v2 (id, project_id, parent_id, directory, path, title, agent, model,
           tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write,
           cost, time_created, time_updated, time_compacting)
           VALUES (?, 'proj_v2', NULL, ?, ?, 'V2 Modern Session', 'Build+', ?, 200, 80, 15, 50, 10, 0.35, ?, ?, NULL)""",
        (sid, repo, repo, json.dumps({"providerID": "openai", "id": "gpt-5.4"}), ts, ts + 6000),
    )
    png_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\nv2test").decode("ascii")
    conn.execute(
        "INSERT INTO session_message VALUES (?, ?, 'user', 1, ?, ?, ?)",
        (
            f"msg_v2_u1_{sid}",
            sid,
            ts,
            ts,
            json.dumps({
                "time": {"created": ts},
                "text": "check v2 modern workflow remember_me_v2",
                "files": [{"mime": "image/png", "url": f"data:image/png;base64,{png_b64}", "filename": "shot.png"}],
            }),
        ),
    )
    conn.execute(
        "INSERT INTO session_message VALUES (?, ?, 'user', 2, ?, ?, ?)",
        (f"msg_v2_u2_{sid}", sid, ts + 500, ts + 500, json.dumps({"time": {"created": ts + 500}, "text": "second user turn"})),
    )
    conn.execute(
        "INSERT INTO session_message VALUES (?, ?, 'assistant', 3, ?, ?, ?)",
        (
            f"msg_v2_a1_{sid}",
            sid,
            ts + 1000,
            ts + 3000,
            json.dumps({
                "time": {"created": ts + 1000, "completed": ts + 3000},
                "agent": "Build+",
                "model": {"providerID": "openai", "id": "gpt-5.4"},
                "finish": "stop",
                "tokens": {"input": 200, "output": 80, "reasoning": 15, "cache": {"read": 50, "write": 10}},
                "content": [
                    {"type": "reasoning", "text": "thinking..."},
                    {
                        "type": "tool",
                        "id": f"call_v2_1_{sid}",
                        "name": "bash",
                        "state": {
                            "status": "completed",
                            "input": {"command": "echo v2", "description": "run v2 check"},
                            "content": [{"type": "text", "text": "v2-ok"}],
                            "metadata": {"exit": 0},
                        },
                        "time": {"created": ts + 1200, "completed": ts + 1500},
                    },
                    {
                        "type": "tool",
                        "id": f"call_v2_2_{sid}",
                        "name": "bash",
                        "state": {
                            "status": "error",
                            "input": {"command": "false"},
                            "error": {"name": "ToolError", "message": "429 rate limit exceeded"},
                        },
                        "time": {"created": ts + 1600, "completed": ts + 1700},
                    },
                    {"type": "text", "text": "v2 assistant reply"},
                ],
            }),
        ),
    )
    conn.execute(
        "INSERT INTO session_message VALUES (?, ?, 'compaction', 4, ?, ?, ?)",
        (f"msg_v2_cmp_{sid}", sid, ts + 4000, ts + 4000, json.dumps({"time": {"created": ts + 4000}, "status": "completed"})),
    )
    conn.commit()


class DualDbInterrogationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.v1_db = self.root / "v1" / "opencode" / "opencode.db"
        self.v2_db = self.root / "v2" / "data" / "opencode" / "opencode.db"
        self.hybrid_db = self.root / "hybrid" / "opencode" / "opencode.db"
        for db in (self.v1_db, self.v2_db, self.hybrid_db):
            db.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(self.v1_db)) as conn:
            _seed_v1(conn)
        with closing(sqlite3.connect(self.v2_db)) as conn:
            _seed_v2(conn)
        with closing(sqlite3.connect(self.hybrid_db)) as conn:
            _seed_v1(conn, sid="ses_shared_001", repo="/repo/shared")
            _seed_v2(conn, sid="ses_shared_001", repo="/repo/shared")
            _seed_v2(conn, sid="ses_only_v2_002", repo="/repo/shared")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_compat_session_exists_and_discovery(self) -> None:
        with closing(sqlite3.connect(self.v1_db)) as conn:
            self.assertTrue(opencode_db_compat.session_exists(conn, "ses_v1_abcdef"))
            self.assertFalse(opencode_db_compat.session_exists(conn, "ses_missing"))
        with closing(sqlite3.connect(self.v2_db)) as conn:
            self.assertTrue(opencode_db_compat.session_exists(conn, "ses_v2_123456"))
        env_backup = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT")
        os.environ["AIDEVOPS_OPENCODE_V2_ROOT"] = str(self.root / "v2")
        try:
            paths = session_time_db.db_paths(self.root / "fake_home", None)
            self.assertIn(self.v2_db, paths)
        finally:
            if env_backup is None:
                os.environ.pop("AIDEVOPS_OPENCODE_V2_ROOT", None)
            else:
                os.environ["AIDEVOPS_OPENCODE_V2_ROOT"] = env_backup

    def test_session_output_opencode_v1_and_v2(self) -> None:
        v1_results, v1_errs = session_output_opencode.extract_opencode_db(self.v1_db, "ses_v1_abcdef")
        self.assertEqual(v1_errs, 0)
        self.assertEqual(len(v1_results), 1)
        self.assertEqual(v1_results[0].tool, "bash")
        self.assertEqual(v1_results[0].output, "v1-ok")

        v2_results, v2_errs = session_output_opencode.extract_opencode_db(self.v2_db, "ses_v2_123456")
        self.assertEqual(v2_errs, 0)
        self.assertEqual(len(v2_results), 1)
        self.assertEqual(v2_results[0].tool, "bash")
        self.assertEqual(v2_results[0].output, "v2-ok")
        self.assertTrue(v2_results[0].success)

    def test_session_tail_query_v2(self) -> None:
        with closing(sqlite3.connect(self.v2_db)) as conn:
            cur = conn.cursor()
            found = session_tail_query.find_session(cur, "V2 Modern")
            self.assertEqual(found, ("ses_v2_123456", "V2 Modern Session"))
            parts = session_tail_query.fetch_recent_parts(cur, "ses_v2_123456", 10)
            entries, search_blob, newest = session_tail_query.parse_parts(parts)
            self.assertGreater(newest, 0)
            self.assertTrue(any("tool:bash(completed)" in item for item in entries))
            self.assertEqual(session_tail_query.classify_session(0, search_blob), "provider-waiting")

    def test_session_text_search_v1_v2_and_hybrid(self) -> None:
        args = session_text_search.parse_args(["--term", "remember_me", "--role", "user"])
        matcher = session_text_search.make_matcher(args.terms, args.match)
        st_v1, rows_v1 = session_text_search.search_db("v1", str(self.v1_db), args, matcher)
        st_v2, rows_v2 = session_text_search.search_db("v2", str(self.v2_db), args, matcher)
        st_hyb, rows_hyb = session_text_search.search_db("hybrid", str(self.hybrid_db), args, matcher)
        self.assertEqual(st_v1["status"], "ok")
        self.assertEqual(st_v2["status"], "ok")
        self.assertEqual(st_hyb["status"], "ok")
        self.assertEqual([r["id"] for r in rows_v1], ["ses_v1_abcdef"])
        self.assertEqual([r["id"] for r in rows_v2], ["ses_v2_123456"])
        # Hybrid deduplicates ses_shared_001 across V1 and V2 while retaining ses_only_v2_002
        self.assertEqual(sorted(r["id"] for r in rows_hyb), ["ses_only_v2_002", "ses_shared_001"])

    def test_opencode_reader_v1_v2_and_hybrid_dedup(self) -> None:
        reader = OpenCodeReader()
        v2_sessions = list(reader.iter_sessions(self.v2_db))
        self.assertEqual(len(v2_sessions), 1)
        s = v2_sessions[0]
        self.assertEqual(s.session_id, "ses_v2_123456")
        self.assertEqual(len(s.messages), 3)  # 2 user + 1 assistant
        tools = [tc for m in s.messages for tc in m.tool_calls]
        self.assertEqual(len(tools), 2)
        self.assertEqual(tools[0].tool, "bash")
        self.assertEqual(tools[1].status, "error")
        self.assertIn("429 rate limit", tools[1].error_text)
        self.assertEqual(reader.probe(self.v2_db, 1760000099999), "changed")
        self.assertEqual(reader.probe(self.v2_db, 1760000200000), "unchanged")

        with closing(sqlite3.connect(self.hybrid_db)) as conn:
            conn.row_factory = sqlite3.Row
            hyb_sessions = list(iter_sessions_from_conn(conn))
        self.assertEqual(sorted(item.session_id for item in hyb_sessions), ["ses_only_v2_002", "ses_shared_001"])

    def test_report_token_use_reads_v2_and_dedups_hybrid(self) -> None:
        with closing(sqlite3.connect(self.v2_db)) as conn:
            conn.row_factory = sqlite3.Row
            rows = report_token_use._read_sessions(conn)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0].tokens_input, 200)
            compactions = report_token_use._compaction_message_sessions(conn, ["ses_v2_123456"])
            self.assertEqual(compactions, {"ses_v2_123456"})
        with closing(sqlite3.connect(self.hybrid_db)) as conn:
            conn.row_factory = sqlite3.Row
            hyb_rows = report_token_use._read_sessions(conn)
            by_id = {r.session_id: r for r in hyb_rows}
            self.assertEqual(set(by_id), {"ses_shared_001", "ses_only_v2_002"})
            # V2 takes precedence over V1 on shared ID
            self.assertEqual(by_id["ses_shared_001"].tokens_input, 200)

    def test_repo_layout_sqlite_reads_session_v2(self) -> None:
        consumer = repo_layout_sqlite.sqlite_consumer(self.v2_db, {"/repo/beta": "/repo/beta-new"})
        tables = {row["table"] for row in consumer["rows"]}
        self.assertEqual(tables, {"project", "session_v2"})
        self.assertEqual(repo_layout_sqlite.validated_sql_target("session_v2", "directory"), ("session_v2", "directory"))

    def test_buzz_doctor_telemetry_reads_v2(self) -> None:
        total, failed, blocked = buzz_doctor_telemetry._scan_shard_db(self.v2_db, 0)
        self.assertEqual((total, failed, blocked), (2, 1, 0))
        with closing(sqlite3.connect(self.v2_db)) as conn:
            conn.execute(
                "INSERT INTO session_message VALUES ('msg_v2_buzz', 'ses_v2_123456', 'assistant', 5, ?, ?, ?)",
                (
                    1760000105000,
                    1760000105000,
                    json.dumps({
                        "content": [{
                            "type": "tool",
                            "id": "call_buzz_1",
                            "name": "bash",
                            "state": {"status": "error", "error": {"message": "BLOCKED by policy"}},
                        }]
                    }),
                ),
            )
            conn.commit()
        total, failed, blocked = buzz_doctor_telemetry._scan_shard_db(self.v2_db, 0)
        self.assertEqual((total, failed, blocked), (3, 2, 1))

    def test_shell_helpers_support_v1_and_v2(self) -> None:
        env = dict(os.environ)
        env["OPENCODE_DB"] = str(self.v2_db)
        env["AIDEVOPS_SESSION_TITLE_ID"] = "false"
        # session-rename-helper.sh on pure V2 DB
        res = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "session-rename-helper.sh"), "rename", "ses_v2_123456", "Renamed V2"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        res_title = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "session-rename-helper.sh"), "effective-title", "ses_v2_123456"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res_title.returncode, 0, res_title.stderr)
        self.assertEqual(res_title.stdout.strip(), "Renamed V2")

        # session-attachments-helper.sh list + export on pure V2 DB
        export_dir = self.root / "exported"
        res_exp = subprocess.run(
            [
                "bash", str(SCRIPTS_DIR / "session-attachments-helper.sh"),
                "export", "ses_v2_123456", "--db", str(self.v2_db), "--out", str(export_dir),
            ],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res_exp.returncode, 0, res_exp.stderr)
        exported_files = list(export_dir.glob("*.png"))
        self.assertEqual(len(exported_files), 1)
        self.assertTrue(exported_files[0].read_bytes().endswith(b"v2test"))

        # opencode-db-maintenance-helper.sh sessions metadata + --text across V1 + V2 simultaneously
        maint_env = dict(os.environ)
        maint_env["XDG_DATA_HOME"] = str(self.root / "v1")
        maint_env["AIDEVOPS_OPENCODE_V2_ROOT"] = str(self.root / "v2")
        maint_env.pop("OPENCODE_DB_PATH", None)
        maint_env["OPENCODE_INTERACTIVE_ROOT"] = str(self.root / "empty-interactive")
        res_meta = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "opencode-db-maintenance-helper.sh"), "sessions", "--json"],
            env=maint_env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res_meta.returncode, 0, res_meta.stderr)
        meta_rows = json.loads(res_meta.stdout)
        self.assertEqual(sorted(r["id"] for r in meta_rows), ["ses_v1_abcdef", "ses_v2_123456"])

        res_text = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "opencode-db-maintenance-helper.sh"), "sessions", "--text", "remember_me", "--json"],
            env=maint_env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res_text.returncode, 0, res_text.stderr)
        text_payload = json.loads(res_text.stdout)
        self.assertEqual(sorted(r["id"] for r in text_payload["results"]), ["ses_v1_abcdef", "ses_v2_123456"])

        # gh-signature-helper-session.sh on pure V2 DB
        sig_script = (
            f"source '{SCRIPTS_DIR}/gh-signature-helper-detect.sh'\n"
            f"source '{SCRIPTS_DIR}/gh-signature-helper-session.sh'\n"
            f"OPENCODE=1 XDG_DATA_HOME='{self.root / 'v2' / 'data'}' AIDEVOPS_SIG_SESSION_ID='ses_v2_123456' _detect_session_tokens\n"
            f"OPENCODE=1 XDG_DATA_HOME='{self.root / 'v2' / 'data'}' AIDEVOPS_SIG_SESSION_ID='ses_v2_123456' _detect_session_model\n"
        )
        res_sig = subprocess.run(["bash", "-c", sig_script], capture_output=True, text=True, check=False)
        self.assertEqual(res_sig.returncode, 0, res_sig.stderr)
        sig_lines = [line.strip() for line in res_sig.stdout.splitlines() if line.strip()]
        self.assertEqual(sig_lines[0], "355")
        self.assertEqual(sig_lines[1], "openai/gpt-5.4")

        # profile-readme-data-lib.sh sums V1 + V2 DBs together
        prof_script = (
            f"OPENCODE_DB_FILE='{self.v1_db}'\n"
            f"OPENCODE_ARCHIVE_DB_FILE='{self.root / 'missing-archive.db'}'\n"
            f"AIDEVOPS_OPENCODE_V2_ROOT='{self.root / 'v2'}'\n"
            f"source '{SCRIPTS_DIR}/profile-readme-data-lib.sh'\n"
            f"_token_totals_from_opencode_db\n"
        )
        res_prof = subprocess.run(["bash", "-c", prof_script], capture_output=True, text=True, check=False)
        self.assertEqual(res_prof.returncode, 0, res_prof.stderr)
        totals = json.loads(res_prof.stdout.strip())
        self.assertEqual(totals["total_input"], 300)
        self.assertEqual(totals["total_output"], 120)


if __name__ == "__main__":
    unittest.main()
