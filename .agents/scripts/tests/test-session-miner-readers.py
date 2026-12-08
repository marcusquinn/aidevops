#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Reader adapter tests for session-miner (GH#42118): normalization and parity."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

MINER_DIR = Path(__file__).resolve().parents[1] / "session-miner"
sys.path.insert(0, str(MINER_DIR))

import extract as extract_mod  # noqa: E402
import extract_errors  # noqa: E402
import extract_instructions  # noqa: E402
import extract_steerage  # noqa: E402
import readers  # noqa: E402
from harness_schema import ReadOptions, canonical_tool_name  # noqa: E402
from readers import antigravity_reader, claude_code_reader, opencode_reader  # noqa: E402

STEER_TEXT = "Always run the linter before committing, never skip it."


def _jsonl(path: Path, records: list) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = [record if isinstance(record, str) else json.dumps(record) for record in records]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


def _claude_records(directory: str) -> list:
    return [
        {"type": "user", "uuid": "u1", "sessionId": "s1", "cwd": directory,
         "timestamp": "2026-01-01T00:00:00.000Z",
         "message": {"role": "user", "content": STEER_TEXT}},
        "not json",
        {"type": "assistant", "uuid": "a1", "sessionId": "s1", "cwd": directory,
         "timestamp": "2026-01-01T00:00:01.000Z",
         "message": {"id": "msg1", "model": "claude-x", "role": "assistant", "content": [
             {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "npm test"}},
             {"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "npm run lint"}},
         ]}},
        {"type": "user", "uuid": "u2", "sessionId": "s1", "cwd": directory,
         "timestamp": "2026-01-01T00:00:02.000Z",
         "message": {"role": "user", "content": [
             {"type": "tool_result", "tool_use_id": "t1", "is_error": True,
              "content": "Error: command not found: npm"},
             {"type": "tool_result", "tool_use_id": "t2", "content": "ok"},
         ]}},
    ]


def _antigravity_events() -> list:
    return [
        {"type": "USER_INPUT", "created_at": "2026-01-01T00:00:00Z",
         "content": f"<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA><USER_REQUEST>{STEER_TEXT}</USER_REQUEST>"},
        {"type": "PLANNER_RESPONSE", "created_at": "2026-01-01T00:00:01Z", "content": "Running tests",
         "tool_calls": [{"name": "run_command", "args": {"CommandLine": "npm test"}}]},
        {"type": "GENERIC", "created_at": "2026-01-01T00:00:02Z", "status": "ERROR",
         "error": "Error: command not found: npm"},
        "{broken",
    ]


def _make_antigravity_root(base: Path, directory: str, name: str = "antigravity") -> Path:
    root = base / name
    _jsonl(root / "brain" / "conv-1" / ".system_generated" / "logs" / "transcript.jsonl", _antigravity_events())
    conn = sqlite3.connect(str(root / "conversation_summaries.db"))
    conn.execute(
        "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, workspace_uris TEXT, "
        "agent_name TEXT, parent_conversation_id TEXT)"
    )
    conn.execute(
        "INSERT INTO conversation_summaries VALUES (?, ?, ?, '', '')",
        ("conv-1", "Lint rules", json.dumps([f"file://{directory}"])),
    )
    conn.commit()
    conn.close()
    return root


def _make_opencode_db(path: Path, directory: str) -> None:
    conn = sqlite3.connect(str(path))
    conn.executescript(
        """
        CREATE TABLE session (id TEXT PRIMARY KEY, title TEXT, directory TEXT,
                              time_created INTEGER, time_updated INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, data TEXT, time_created INTEGER);
        CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, data TEXT,
                           time_created INTEGER);
        """
    )
    conn.execute("INSERT INTO session VALUES ('s1', 'Lint rules', ?, 1000, 5000)", (directory,))
    conn.execute("INSERT INTO message VALUES ('m1', 's1', '{\"role\":\"user\"}', 1000)")
    conn.execute("INSERT INTO message VALUES ('m2', 's1', '{\"role\":\"assistant\",\"modelID\":\"x\"}', 2000)")
    conn.execute(
        "INSERT INTO part VALUES ('p1', 's1', 'm1', ?, 1000)",
        (json.dumps({"type": "text", "text": STEER_TEXT}),),
    )
    failed = {"type": "tool", "tool": "bash", "state": {
        "status": "error", "input": {"command": "npm test"}, "error": "Error: command not found: npm"}}
    done = {"type": "tool", "tool": "bash", "state": {
        "status": "completed", "input": {"command": "npm run lint"}}}
    conn.execute("INSERT INTO part VALUES ('p2', 's1', 'm2', ?, 2000)", (json.dumps(failed),))
    conn.execute("INSERT INTO part VALUES ('p3', 's1', 'm2', ?, 3000)", (json.dumps(done),))
    conn.commit()
    conn.close()


def _run_all_collectors(sessions: list) -> dict:
    steer = extract_steerage.SteerageCollector(None, None, None)
    errors = extract_errors.ErrorCollector(None, None, None)
    instructions = extract_instructions.InstructionCollector(None, None, None)
    with contextlib.redirect_stderr(io.StringIO()):
        for session in sessions:
            for collector in (steer, errors, instructions):
                collector.feed(session)
        return {"steerage": steer.finish(), "errors": errors.finish(), "instructions": instructions.finish()}


class SchemaTests(unittest.TestCase):
    def test_tool_names_are_canonicalized(self) -> None:
        self.assertEqual(canonical_tool_name("Bash"), "bash")
        self.assertEqual(canonical_tool_name("run_command"), "bash")
        self.assertEqual(canonical_tool_name("Read"), "read")


class ReaderNormalizationTests(unittest.TestCase):
    def test_claude_code_pairs_tool_use_with_result(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "projects"
            _jsonl(root / "-work-repo" / "s1.jsonl", _claude_records("/work/repo"))
            sessions = list(claude_code_reader.ClaudeCodeReader().iter_sessions(root))
        self.assertEqual(len(sessions), 1)
        session = sessions[0]
        self.assertEqual((session.harness, session.directory), ("claude-code", "/work/repo"))
        calls = list(session.tool_calls())
        self.assertEqual([(c.tool, c.status) for c in calls], [("bash", "error"), ("bash", "completed")])
        self.assertIn("command not found", calls[0].error_text)
        self.assertEqual(session.messages[0].text, STEER_TEXT)

    def test_antigravity_reads_transcript_and_summary_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_antigravity_root(Path(tmp), "/work/repo")
            sessions = list(antigravity_reader.AntigravityReader().iter_sessions(root))
        self.assertEqual(len(sessions), 1)
        session = sessions[0]
        self.assertEqual((session.harness, session.directory, session.title), ("antigravity", "/work/repo", "Lint rules"))
        self.assertEqual(session.messages[0].text, STEER_TEXT)
        calls = list(session.tool_calls())
        self.assertEqual([(c.tool, c.status) for c in calls], [("bash", "error")])

    def test_repo_scope_and_probe_states(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "projects"
            _jsonl(root / "-work-repo" / "s1.jsonl", _claude_records("/work/repo"))
            reader = claude_code_reader.ClaudeCodeReader()
            self.assertEqual(list(reader.iter_sessions(root, repo_dir="/elsewhere")), [])
            self.assertEqual(reader.probe(root, None), readers.PROBE_CHANGED)
            self.assertEqual(reader.probe(root, 99_999_999_999_999), readers.PROBE_UNCHANGED)
            self.assertEqual(reader.probe(Path(tmp) / "missing", None), readers.PROBE_ABSENT)


class OpenCodeParityTests(unittest.TestCase):
    def test_all_harnesses_yield_equivalent_signals(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            db = base / "opencode.db"
            _make_opencode_db(db, "/work/repo")
            claude_root = base / "projects"
            _jsonl(claude_root / "-work-repo" / "s1.jsonl", _claude_records("/work/repo"))
            agy_root = _make_antigravity_root(base, "/work/repo")
            streams = {
                "opencode": list(opencode_reader.OpenCodeReader().iter_sessions(db)),
                "claude-code": list(claude_code_reader.ClaudeCodeReader().iter_sessions(claude_root)),
                "antigravity": list(antigravity_reader.AntigravityReader().iter_sessions(agy_root)),
            }
            results = {name: _run_all_collectors(sessions) for name, sessions in streams.items()}
        for name, result in results.items():
            with self.subTest(harness=name):
                self.assertEqual(len(result["steerage"]), 1)
                self.assertEqual([e["tool"] for e in result["errors"]], ["bash"])
                self.assertEqual(result["errors"][0]["error_category"], results["opencode"]["errors"][0]["error_category"])

    def test_legacy_connection_shim_matches_reader(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "opencode.db"
            _make_opencode_db(db, "/work/repo")
            conn = sqlite3.connect(str(db))
            conn.row_factory = sqlite3.Row
            with contextlib.redirect_stderr(io.StringIO()):
                via_conn = extract_errors.extract_errors(conn)
            conn.close()
            via_reader = _run_all_collectors(list(opencode_reader.OpenCodeReader().iter_sessions(db)))["errors"]
        self.assertEqual(via_conn, via_reader)
        self.assertEqual(via_reader[0]["recovery"]["tool"], "bash")

    def test_extractors_hold_no_harness_sql(self) -> None:
        for name in ("extract_steerage.py", "extract_errors.py", "extract_git.py", "extract_instructions.py"):
            text = (MINER_DIR / name).read_text(encoding="utf-8")
            for marker in ("json_extract", "SELECT ", "conn.execute"):
                self.assertNotIn(marker, text, f"{name} embeds harness SQL ({marker})")


class RegistryAndCliTests(unittest.TestCase):
    def test_registry_lists_builtin_and_accepts_extension_readers(self) -> None:
        self.assertTrue({"opencode", "antigravity", "claude-code"} <= set(readers.available_harnesses()))

        class CodexStub(readers.HarnessReader):
            name = "codex-test"

        readers.register_reader(CodexStub())
        try:
            reader = readers.get_reader("codex-test")
            self.assertEqual(reader.default_sources(), [])
            self.assertEqual(reader.probe(Path("/nonexistent"), None), readers.PROBE_ABSENT)
        finally:
            readers._REGISTRY.pop("codex-test", None)

    def test_cli_extracts_claude_code_and_probe_exit_codes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "projects"
            _jsonl(root / "-work-repo" / "s1.jsonl", _claude_records("/work/repo"))
            out = base / "out"
            argv = ["--harness", "claude-code", "--source", str(root), "--format", "jsonl",
                    "--output", str(out), "--no-git"]
            with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                extract_mod.main(argv)
            records = [
                json.loads(line)
                for path in out.glob("extraction_*.jsonl")
                for line in path.read_text(encoding="utf-8").splitlines()
            ]
            self.assertTrue(any(r.get("type") == "error_sequence" or r.get("tool") == "bash" for r in records))
            for since, code in ((None, 0), (99_999_999_999_999, 3)):
                probe_argv = ["--harness", "claude-code", "--source", str(root), "--probe"]
                if since is not None:
                    probe_argv += ["--since-ms", str(since)]
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as raised:
                    extract_mod.main(probe_argv)
                self.assertEqual(raised.exception.code, code)
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as raised:
                extract_mod.main(["--harness", "claude-code", "--source", str(base / "none"), "--probe"])
            self.assertEqual(raised.exception.code, 4)

    def test_vault_gate_fails_closed_for_native_harness(self) -> None:
        denied = readers.VaultDenied("VAULT_LOCKED", 7)
        with mock.patch.dict(os.environ, {"AIDEVOPS_VAULT_MANAGED_SESSION_HISTORY": "1"}):
            with mock.patch.object(extract_mod, "vault_gate", side_effect=denied):
                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
                    extract_mod._gate_history("claude-code", [Path("/x")])
        self.assertEqual(raised.exception.code, 7)

    def test_read_options_are_hashable_defaults(self) -> None:
        self.assertTrue(ReadOptions().include_text)


if __name__ == "__main__":
    unittest.main()
