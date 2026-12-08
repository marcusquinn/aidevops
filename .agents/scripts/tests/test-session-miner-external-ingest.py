#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit and end-to-end tests for session-miner/ingest_external.py (t19628/GH#42117)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

MINER_DIR = Path(__file__).resolve().parents[1] / "session-miner"
sys.path.insert(0, str(MINER_DIR))

import ingest_external as mod  # noqa: E402


def _create_summaries_db(root: Path, rows: list[tuple[str, str, str, str, str]]) -> None:
    db = root / "conversation_summaries.db"
    conn = sqlite3.connect(str(db))
    conn.execute(
        """CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            workspace_uris TEXT NOT NULL DEFAULT '[]',
            agent_name TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT ''
        )"""
    )
    conn.executemany(
        "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?)",
        rows,
    )
    conn.commit()
    conn.close()


def _write_transcript(root: Path, conv_id: str, events: list[dict | str]) -> Path:
    path = root / "brain" / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = [ev if isinstance(ev, str) else json.dumps(ev) for ev in events]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


class ExternalIngestTests(unittest.TestCase):
    def test_ingest_and_full_extract_compress_pipeline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo_dir = base / "Git" / "sample-repo"
            repo_dir.mkdir(parents=True)
            app_root = base / "antigravity"
            cli_root = base / "antigravity-cli"
            app_root.mkdir()
            cli_root.mkdir()
            out_db = base / "external-sessions.db"

            _create_summaries_db(
                app_root,
                [(
                    "conv-app-1",
                    "DevOps strategy session",
                    json.dumps([f"file://{repo_dir}"]),
                    "aidevops-build-plus",
                    "",
                )],
            )
            _write_transcript(
                app_root,
                "conv-app-1",
                [
                    {
                        "step_index": 0,
                        "type": "USER_INPUT",
                        "created_at": "2026-12-08T03:29:00Z",
                        "content": (
                            "<USER_REQUEST>\n"
                            "Actually, never use unquoted globs in shell commands; always use rg --files instead of raw globs going forward.\n"
                            "</USER_REQUEST>\n"
                            "<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"
                        ),
                    },
                    {
                        "step_index": 1,
                        "type": "PLANNER_RESPONSE",
                        "created_at": "2026-12-08T03:29:05Z",
                        "model": "gemini-4-neon-xhigh",
                        "input_tokens": 1000,
                        "output_tokens": 120,
                        "cache_read_tokens": 500,
                        "tool_calls": [
                            {"name": "run_command", "args": {"CommandLine": "\"ls *.sh\""}},
                        ],
                    },
                    {
                        "step_index": 2,
                        "type": "GENERIC",
                        "status": "ERROR",
                        "error": "BLOCKED by shared command policy: unquoted shell glob syntax is unsupported",
                        "created_at": "2026-12-08T03:29:05Z",
                        "content": "denied",
                    },
                    {
                        "step_index": 3,
                        "type": "PLANNER_RESPONSE",
                        "created_at": "2026-12-08T03:29:05Z",
                        "model": "gemini-4-neon-xhigh",
                        "tool_calls": [
                            {"name": "run_command", "args": {"CommandLine": "\"rg --files -g '*.sh'\""}},
                        ],
                    },
                    {
                        "step_index": 4,
                        "type": "GENERIC",
                        "status": "DONE",
                        "created_at": "2026-12-08T03:29:05Z",
                        "content": "ok.sh",
                    },
                    "not valid json line that must be skipped cleanly",
                ],
            )
            _write_transcript(
                cli_root,
                "conv-cli-1",
                [
                    {
                        "step_index": 0,
                        "type": "USER_INPUT",
                        "created_at": "2026-12-08T03:35:00Z",
                        "content": "Remember this rule going forward: always run shellcheck after editing shell helpers.",
                    },
                    {
                        "step_index": 1,
                        "type": "PLANNER_RESPONSE",
                        "created_at": "2026-12-08T03:35:02Z",
                        "model": "gemini-4-hydrogen-medium",
                        "content": "Understood.",
                    },
                ],
            )

            first = mod.sync_external_sessions(
                out_db=out_db,
                antigravity_roots=[("app", app_root), ("cli", cli_root)],
            )
            self.assertEqual(first["synced"], 2)
            self.assertEqual(first["skipped"], 0)
            self.assertEqual(first["failed"], 0)
            self.assertEqual(first["total_sessions"], 2)
            self.assertEqual(out_db.stat().st_mode & 0o777, 0o600)

            # Second run with unchanged transcripts skips both cleanly.
            second = mod.sync_external_sessions(
                out_db=out_db,
                antigravity_roots=[("app", app_root), ("cli", cli_root)],
            )
            self.assertEqual(second["synced"], 0)
            self.assertEqual(second["skipped"], 2)

            # Run real extract.py + compress.py against external-sessions.db!
            extract_out = base / "miner-out"
            extract_proc = subprocess.run(
                [
                    sys.executable,
                    str(MINER_DIR / "extract.py"),
                    "--db",
                    str(out_db),
                    "--format",
                    "chunks",
                    "--no-git",
                    "--output",
                    str(extract_out),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            summary = json.loads(extract_proc.stdout)
            self.assertGreaterEqual(summary["steerage_count"], 1)
            self.assertEqual(summary["error_count"], 1)
            self.assertEqual(summary["error_categories"].get("command_policy"), 1)
            self.assertGreaterEqual(summary["instruction_candidates_count"], 1)

            chunks_dir = Path(summary["output"])
            compressed_file = base / "compressed_signals.json"
            subprocess.run(
                [
                    sys.executable,
                    str(MINER_DIR / "compress.py"),
                    str(chunks_dir),
                    "--output",
                    str(compressed_file),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            compressed = json.loads(compressed_file.read_text(encoding="utf-8"))
            self.assertIn("extraction_metadata", compressed["stats"])
            patterns = compressed["errors"]["patterns"]
            self.assertTrue(any(p["tool"] == "bash" and p["error_category"] == "command_policy" for p in patterns))

            # Verify recovery was paired despite same-second ISO timestamps!
            conn = sqlite3.connect(f"file:{out_db}?mode=ro", uri=True)
            conn.row_factory = sqlite3.Row
            from extract_errors import extract_errors  # noqa: E402
            errs = extract_errors(conn)
            conn.close()
            self.assertEqual(len(errs), 1)
            self.assertEqual(errs[0]["tool"], "bash")
            self.assertIsNotNone(errs[0]["recovery"])
            self.assertIn("rg --files", errs[0]["recovery"]["approach"])

    def test_missing_roots_noop_without_creating_db(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            out_db = base / "external-sessions.db"
            res = mod.sync_external_sessions(
                out_db=out_db,
                antigravity_roots=[("app", base / "missing-app"), ("cli", base / "missing-cli")],
            )
            self.assertEqual(res["synced"], 0)
            self.assertEqual(res["total_sessions"], 0)
            self.assertFalse(out_db.exists())

    def test_modified_transcript_replaces_session_idempotently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cli_root = base / "antigravity-cli"
            out_db = base / "external-sessions.db"
            tpath = _write_transcript(
                cli_root,
                "conv-grow",
                [{"step_index": 0, "type": "USER_INPUT", "created_at": "2026-12-08T03:40:00Z", "content": "First user turn with enough chars."}],
            )
            mod.sync_external_sessions(out_db=out_db, antigravity_roots=[("cli", cli_root)])
            # Append a second turn and bump size/mtime.
            with tpath.open("a", encoding="utf-8") as handle:
                handle.write(json.dumps({
                    "step_index": 1,
                    "type": "USER_INPUT",
                    "created_at": "2026-12-08T03:41:00Z",
                    "content": "Second user turn with enough chars.",
                }) + "\n")
            os.utime(tpath, None)
            res = mod.sync_external_sessions(out_db=out_db, antigravity_roots=[("cli", cli_root)])
            self.assertEqual(res["synced"], 1)
            conn = sqlite3.connect(str(out_db))
            msg_count = conn.execute("SELECT COUNT(*) FROM message").fetchone()[0]
            sess_count = conn.execute("SELECT COUNT(*) FROM session").fetchone()[0]
            conn.close()
            self.assertEqual(sess_count, 1)
            self.assertEqual(msg_count, 2)


if __name__ == "__main__":
    unittest.main()
