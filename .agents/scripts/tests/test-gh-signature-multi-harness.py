#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Multi-harness and OpenCode 2 tests for GitHub signature detection & session metrics."""

from __future__ import annotations

from contextlib import closing
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess  # nosec B404 - test harness running local repo scripts
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path

BASH_BIN = shutil.which("bash") or "/bin/bash"
SCRIPTS_DIR = Path(__file__).resolve().parents[1]
HELPER_SH = SCRIPTS_DIR / "gh-signature-helper.sh"
DETECT_SH = SCRIPTS_DIR / "gh-signature-helper-detect.sh"
SESSION_SH = SCRIPTS_DIR / "gh-signature-helper-session.sh"

if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import gh_signature_harness_metrics as metrics  # noqa: E402

HARNESS_ENV_KEYS = (
    "OPENCODE",
    "OPENCODE_PID",
    "OPENCODE_VERSION",
    "OPENCODE_SESSION_ID",
    "OPENCODE_MODEL",
    "OPENCODE_HEADLESS",
    "AIDEVOPS_OPENCODE_SESSION_ID",
    "AIDEVOPS_OPENCODE_PROFILE",
    "AIDEVOPS_OPENCODE_V2_ROOT",
    "ANTIGRAVITY_AGENT",
    "ANTIGRAVITY_APP_DATA_DIR",
    "ANTIGRAVITY_CONVERSATION_ID",
    "ANTIGRAVITY_AGENTAPI_EXE",
    "ANTIGRAVITY_LS_ADDRESS",
    "ANTIGRAVITY_LS_VERSION",
    "ANTIGRAVITY_VERSION",
    "ANTIGRAVITY_MODEL",
    "AGY_CLI",
    "AGY_SESSION_ID",
    "AGY_VERSION",
    "AGY_MODEL",
    "CLAUDE_CODE",
    "CLAUDECODE",
    "CLAUDE_CODE_IS_COWORK",
    "CLAUDE_SESSION_ID",
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_SSE_PORT",
    "CLAUDE_VERSION",
    "CLAUDE_MODEL",
    "ANTHROPIC_MODEL",
    "CODEX_CLI",
    "CODEX_CI",
    "CODEX_THREAD_ID",
    "CODEX_SANDBOX",
    "CODEX_VERSION",
    "CODEX_MODEL",
    "OPENAI_MODEL",
    "GEMINI_CLI",
    "GEMINI_CLI_VERSION",
    "GEMINI_MODEL",
    "CURSOR_SESSION",
    "CURSOR_TRACE_ID",
    "CURSOR_AGENT",
    "CURSOR_EXTENSION_HOST_ROLE",
    "WINDSURF_SESSION",
    "KIRO_SESSION",
    "CONTINUE_SESSION",
    "AIDER_SESSION",
    "FACTORY_DROID",
    "DROID_SESSION",
    "AUGMENT_SESSION",
    "AUGMENT_AGENT",
    "COPILOT_SESSION",
    "COPILOT_CLI",
    "CODY_SESSION",
    "KILO_SESSION",
    "AMP_SESSION",
    "AMP_THREAD_ID",
    "GOOSE_PROVIDER",
    "KIMI_SESSION",
    "QWEN_SESSION",
    "WARP_SESSION",
    "TERM_PROGRAM",
    "AIDEVOPS_SIG_CLI",
    "AIDEVOPS_SIG_CLI_VERSION",
    "AIDEVOPS_SIG_MODEL",
    "AIDEVOPS_SIG_TOKENS",
    "AIDEVOPS_SIG_CACHE_HIT_RATE",
    "AIDEVOPS_SIG_SESSION_ID",
    "AIDEVOPS_SESSION_ORIGIN",
    "AIDEVOPS_HEADLESS",
    "FULL_LOOP_HEADLESS",
    "GITHUB_ACTIONS",
)


def _clean_env(home_dir: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ)
    for key in HARNESS_ENV_KEYS:
        env.pop(key, None)
    # Explicitly suppress ancestor-process fallbacks for non-target harnesses so
    # tests behave deterministically regardless of which harness runs pytest/unittest.
    env["OPENCODE"] = "false"
    env["ANTIGRAVITY_AGENT"] = "0"
    env["CLAUDE_CODE"] = "0"
    env["CLAUDECODE"] = "0"
    env["CODEX_CLI"] = "0"
    env["GEMINI_CLI"] = "0"
    env["HOME"] = str(home_dir)
    env["XDG_DATA_HOME"] = str(home_dir / ".local" / "share")
    env["XDG_CACHE_HOME"] = str(home_dir / ".cache")
    env["AIDEVOPS_TEMP_DIR"] = str(home_dir / "tmp")
    (home_dir / "tmp").mkdir(parents=True, exist_ok=True)
    if extra:
        env.update(extra)
    return env


def _iso_utc(epoch_sec: float) -> str:
    return datetime.fromtimestamp(epoch_sec, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def _run_helper(args: list[str], env: dict[str, str], cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # nosec B603 - repo-controlled bash script invocation
        [BASH_BIN, str(HELPER_SH), *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def _write_jsonl(path: Path, records: list[dict[str, object]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as handle:
        for record in records:
            handle.write(json.dumps(record) + "\n")


class TestMultiHarnessSignatures(unittest.TestCase):
    """End-to-end and unit tests for multi-harness and OpenCode 2 signatures."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="aidevops-sig-multi-")
        self.root = Path(self._tmp.name)
        self.home = self.root / "home"
        self.work = self.root / "repo"
        self.home.mkdir(parents=True, exist_ok=True)
        self.work.mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _create_antigravity_fixture(
        self,
        app_data: Path,
        conv_id: str,
        now_sec: float,
        child_id: str | None = None,
    ) -> Path:
        transcript = app_data / "brain" / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
        _write_jsonl(
            transcript,
            [
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": _iso_utc(now_sec - 300),
                    "model": "gemini-4-neon-xhigh",
                    "input_tokens": 1000,
                    "cache_read_tokens": 2000,
                    "cache_write_tokens": 300,
                    "output_tokens": 400,
                    "reasoning_tokens": 50,
                },
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": _iso_utc(now_sec - 60),
                    "model": "gemini-4-neon-xhigh",
                    "input_tokens": 500,
                    "cache_read_tokens": 700,
                    "output_tokens": 250,
                },
            ],
        )
        db_path = app_data / "conversation_summaries.db"
        db_path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(str(db_path))) as conn:
            conn.execute(
                "CREATE TABLE conversation_summaries ("
                "conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, last_modified_time INTEGER)"
            )
            conn.execute(
                "CREATE TABLE conversation_parents ("
                "conversation_id TEXT PRIMARY KEY, parent_id TEXT NOT NULL)"
            )
            conn.execute(
                "INSERT INTO conversation_summaries (conversation_id, workspace_uris, last_modified_time) "
                "VALUES (?, ?, ?)",
                (conv_id, json.dumps([f"file://{self.work}"]), int((now_sec - 55) * 1000)),
            )
            if child_id:
                child_tx = app_data / "brain" / child_id / ".system_generated" / "logs" / "transcript.jsonl"
                _write_jsonl(
                    child_tx,
                    [
                        {
                            "type": "PLANNER_RESPONSE",
                            "created_at": _iso_utc(now_sec - 40),
                            "model": "gemini-4-flash",
                            "input_tokens": 200,
                            "cache_read_tokens": 100,
                            "output_tokens": 50,
                        }
                    ],
                )
                conn.execute(
                    "INSERT INTO conversation_parents (conversation_id, parent_id) VALUES (?, ?)",
                    (child_id, conv_id),
                )
            conn.commit()
        return transcript

    def test_antigravity_app_end_to_end_and_boundary_and_children(self) -> None:
        now_sec = time.time()
        app_data = self.home / ".gemini" / "antigravity"
        conv_id = "11111111-2222-3333-4444-555555555555"
        child_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        transcript = self._create_antigravity_fixture(app_data, conv_id, now_sec, child_id=child_id)

        env = _clean_env(
            self.home,
            {
                "ANTIGRAVITY_AGENT": "1",
                "ANTIGRAVITY_APP_DATA_DIR": str(app_data),
                "ANTIGRAVITY_CONVERSATION_ID": conv_id,
                "ANTIGRAVITY_LS_VERSION": "hub-2.38.0",
            },
        )
        # First turn: parent (3750 + 1450 = 5200) + child via conversation_parents (350) = 5550
        # Prompt cache: read 2000+700+100=2800, write 300, prompt 3300+1200+300=4800 -> 58.3%
        res = _run_helper(["generate"], env, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[Antigravity](https://antigravity.google) v2.38.0", res.stdout)
        self.assertIn("with gemini-4-neon-xhigh", res.stdout)
        self.assertIn("5,550 tokens on this", res.stdout)
        self.assertIn("with the user in an interactive session", res.stdout)
        self.assertIn("58.3% cache hit rate (2,800/4,800 prompt, 300 write).", res.stdout)
        self.assertIn("Usage includes cache and reasoning.", res.stdout)
        self.assertIn("<!-- aidevops:usage:full-v1 -->", res.stdout)

        # Issue-created scoping: excludes the -300s turn (3750) and keeps -60s (1450) + child -40s (350) = 1800
        # Scoped cache: read 700+100=800, prompt 1200+300=1500 -> 53.3%
        issue_iso = _iso_utc(now_sec - 120)
        res_scoped = _run_helper(["generate", "--issue-created", issue_iso], env, self.work)
        self.assertEqual(res_scoped.returncode, 0, res_scoped.stderr)
        self.assertIn("1,800 tokens on this", res_scoped.stdout)
        self.assertIn("53.3% cache hit rate (800/1,500 prompt).", res_scoped.stdout)

        # Interactive new-artifact footer creates boundary; subsequent turn only counts delta
        res_first = _run_helper(["footer"], env, self.work)
        self.assertEqual(res_first.returncode, 0, res_first.stderr)
        self.assertIn("5,550 tokens on this", res_first.stdout)
        self.assertIn("58.3% cache hit rate (2,800/4,800 prompt, 300 write).", res_first.stdout)

        # Append a new turn after boundary
        with transcript.open("a", encoding="utf-8") as handle:
            handle.write(
                json.dumps(
                    {
                        "type": "PLANNER_RESPONSE",
                        "created_at": _iso_utc(time.time() + 2),
                        "model": "gemini-4-neon-xhigh",
                        "input_tokens": 111,
                        "cache_read_tokens": 222,
                        "output_tokens": 333,
                    }
                )
                + "\n"
            )
        res_second = _run_helper(["footer"], env, self.work)
        self.assertEqual(res_second.returncode, 0, res_second.stderr)
        self.assertIn("666 tokens on this", res_second.stdout)
        self.assertIn("66.7% cache hit rate (222/333 prompt).", res_second.stdout)

        # record-child works for Antigravity child sessions
        extra_child = "cccccccc-dddd-eeee-ffff-111111111111"
        extra_tx = app_data / "brain" / extra_child / ".system_generated" / "logs" / "transcript.jsonl"
        _write_jsonl(
            extra_tx,
            [
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": _iso_utc(time.time() + 5),
                    "model": "gemini-4-flash",
                    "input_tokens": 400,
                    "output_tokens": 100,
                }
            ],
        )
        rc_rec = _run_helper(["record-child", "--child", extra_child], env, self.work)
        self.assertEqual(rc_rec.returncode, 0, rc_rec.stderr)
        ledger = self.home / ".aidevops" / ".agent-workspace" / "tmp" / f"agy_{conv_id}.children.tsv"
        self.assertTrue(ledger.is_file(), f"expected child ledger at {ledger}")
        self.assertIn(f"{extra_child}\t500\t", ledger.read_text(encoding="utf-8"))
        # Next footer includes the recorded child tokens (500) since it was recorded after boundary
        res_third = _run_helper(["footer"], env, self.work)
        self.assertEqual(res_third.returncode, 0, res_third.stderr)
        self.assertIn("500 tokens on this", res_third.stdout)
        self.assertNotIn("cache hit rate", res_third.stdout)

    def test_antigravity_cli_surface_and_version(self) -> None:
        now_sec = time.time()
        app_data = self.home / ".gemini" / "antigravity-cli"
        conv_id = "22222222-3333-4444-5555-666666666666"
        self._create_antigravity_fixture(app_data, conv_id, now_sec)

        env = _clean_env(
            self.home,
            {
                "ANTIGRAVITY_AGENT": "1",
                "ANTIGRAVITY_APP_DATA_DIR": str(app_data),
                "ANTIGRAVITY_CONVERSATION_ID": conv_id,
                "AGY_VERSION": "1.5.28",
            },
        )
        res = _run_helper(["generate"], env, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[Antigravity CLI](https://antigravity.google) v1.5.28", res.stdout)
        self.assertIn("5,200 tokens on this", res.stdout)
        self.assertIn("60.0% cache hit rate (2,700/4,500 prompt, 300 write).", res.stdout)

    def test_claude_code_streaming_dedup_and_cost_state(self) -> None:
        now_sec = time.time()
        encoded_cwd = metrics._encode_claude_project_dir(str(self.work))
        proj_dir = self.home / ".claude" / "projects" / encoded_cwd

        # Case 1: Streaming assistant records (dedup by message.id; thinking_tokens subset of output_tokens)
        sess_stream = "claude-stream-001"
        _write_jsonl(
            proj_dir / f"{sess_stream}.jsonl",
            [
                {
                    "type": "assistant",
                    "sessionId": sess_stream,
                    "version": "2.1.327",
                    "timestamp": _iso_utc(now_sec - 240),
                    "message": {
                        "id": "msg_01",
                        "model": "claude-opus-5-5",
                        "usage": {
                            "input_tokens": 100,
                            "cache_creation_input_tokens": 500,
                            "cache_read_input_tokens": 1000,
                            "output_tokens": 50,
                        },
                    },
                },
                {
                    "type": "assistant",
                    "sessionId": sess_stream,
                    "version": "2.1.327",
                    "timestamp": _iso_utc(now_sec - 235),
                    "message": {
                        "id": "msg_01",
                        "model": "claude-opus-5-5",
                        "usage": {
                            "input_tokens": 100,
                            "cache_creation_input_tokens": 500,
                            "cache_read_input_tokens": 1000,
                            "output_tokens": 300,
                            "output_tokens_details": {"thinking_tokens": 120},
                        },
                    },
                },
            ],
        )
        env_stream = _clean_env(
            self.home,
            {
                "CLAUDECODE": "1",
                "CLAUDE_SESSION_ID": sess_stream,
                "CLAUDE_VERSION": "2.1.327",
            },
        )
        res = _run_helper(["generate"], env_stream, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[Claude Code](https://claude.ai/code) v2.1.327", res.stdout)
        self.assertIn("with claude-opus-5-5", res.stdout)
        # 100 + 500 + 1000 + 300 = 1900 (thinking_tokens not double-counted; earlier msg_01 chunk deduped)
        # Cache hit rate: 1000 / (100 + 500 + 1000) = 62.5%
        self.assertIn("1,900 tokens on this", res.stdout)
        self.assertIn("62.5% cache hit rate (1,000/1,600 prompt, 500 write).", res.stdout)
        self.assertIn("with the user in an interactive session", res.stdout)

        # Case 2: cost-state-only format (Claude Code 2.1.327+), including trailing empty cost-state
        sess_cost = "claude-cost-002"
        _write_jsonl(
            proj_dir / f"{sess_cost}.jsonl",
            [
                {
                    "type": "cost-state",
                    "sessionId": sess_cost,
                    "version": "2.1.327",
                    "timestamp": _iso_utc(now_sec - 100),
                    "startTime": int((now_sec - 180) * 1000),
                    "modelUsage": {
                        "claude-sonnet-4-6": {
                            "inputTokens": 200,
                            "outputTokens": 100,
                            "cacheReadInputTokens": 1000,
                            "cacheCreationInputTokens": 600,
                        }
                    },
                },
                {
                    "type": "cost-state",
                    "sessionId": sess_cost,
                    "version": "2.1.327",
                    "timestamp": _iso_utc(now_sec - 30),
                    "startTime": int((now_sec - 180) * 1000),
                    "modelUsage": {
                        "claude-sonnet-4-6": {
                            "inputTokens": 400,
                            "outputTokens": 200,
                            "cacheReadInputTokens": 3000,
                            "cacheCreationInputTokens": 600,
                        }
                    },
                },
                {
                    "type": "cost-state",
                    "sessionId": sess_cost,
                    "version": "2.1.327",
                    "timestamp": _iso_utc(now_sec - 10),
                    "modelUsage": {},
                },
            ],
        )
        env_cost = _clean_env(
            self.home,
            {
                "CLAUDECODE": "1",
                "CLAUDE_SESSION_ID": sess_cost,
                "CLAUDE_VERSION": "2.1.327",
            },
        )
        res_cost = _run_helper(["generate"], env_cost, self.work)
        self.assertEqual(res_cost.returncode, 0, res_cost.stderr)
        self.assertIn("with claude-sonnet-4-6", res_cost.stdout)
        self.assertIn("4,200 tokens on this", res_cost.stdout)
        self.assertIn("75.0% cache hit rate (3,000/4,000 prompt, 600 write).", res_cost.stdout)

        # Windowed cost-state delta: input +200, cacheRead +2000, cacheWrite +0 -> 2000 / 2200 = 90.9%
        res_cost_scoped = _run_helper(
            ["generate", "--issue-created", _iso_utc(now_sec - 60)], env_cost, self.work
        )
        self.assertEqual(res_cost_scoped.returncode, 0, res_cost_scoped.stderr)
        self.assertIn("2,300 tokens on this", res_cost_scoped.stdout)
        self.assertIn("90.9% cache hit rate (2,000/2,200 prompt).", res_cost_scoped.stdout)

    def test_codex_cli_modern_and_legacy_and_originator(self) -> None:
        now_sec = time.time()
        dt = datetime.fromtimestamp(now_sec, tz=timezone.utc)
        day_dir = self.home / ".codex" / "sessions" / f"{dt.year:04d}" / f"{dt.month:02d}" / f"{dt.day:02d}"

        # Modern token_usage_record + codex_exec -> worker
        thread_worker = "019a0000-0000-7000-8000-000000000001"
        _write_jsonl(
            day_dir / f"rollout-2026-01-01T00-00-00-{thread_worker}.jsonl",
            [
                {
                    "timestamp": _iso_utc(now_sec - 300),
                    "type": "session_meta",
                    "payload": {
                        "id": thread_worker,
                        "timestamp": _iso_utc(now_sec - 300),
                        "cwd": str(self.work),
                        "originator": "codex_exec",
                        "cli_version": "0.157.0",
                    },
                },
                {
                    "timestamp": _iso_utc(now_sec - 290),
                    "type": "turn_context",
                    "payload": {"model": "gpt-6-astra"},
                },
                {
                    "timestamp": _iso_utc(now_sec - 120),
                    "type": "token_usage_record",
                    "payload": {
                        "response_id": "resp_1",
                        "usage": {
                            "input_tokens": 1000,
                            "cached_input_tokens": 800,
                            "output_tokens": 250,
                            "reasoning_output_tokens": 100,
                            "total_tokens": 1250,
                        },
                    },
                },
                {
                    "timestamp": _iso_utc(now_sec - 115),
                    "type": "token_usage_record",
                    "payload": {
                        "response_id": "resp_1",
                        "usage": {
                            "input_tokens": 1000,
                            "cached_input_tokens": 800,
                            "output_tokens": 300,
                            "reasoning_output_tokens": 120,
                            "total_tokens": 1300,
                        },
                    },
                },
            ],
        )
        env_worker = _clean_env(
            self.home,
            {
                "CODEX_CLI": "1",
                "CODEX_THREAD_ID": thread_worker,
            },
        )
        res_worker = _run_helper(["generate"], env_worker, self.work)
        self.assertEqual(res_worker.returncode, 0, res_worker.stderr)
        self.assertIn("[Codex CLI](https://github.com/openai/codex) v0.157.0", res_worker.stdout)
        self.assertIn("with gpt-6-astra", res_worker.stdout)
        self.assertIn("1,300 tokens on this", res_worker.stdout)
        self.assertIn("80.0% cache hit rate (800/1,000 prompt).", res_worker.stdout)
        self.assertIn("as a headless worker", res_worker.stdout)

        # Legacy event_msg:token_count + codex-tui -> interactive
        thread_tui = "019a0000-0000-7000-8000-000000000002"
        _write_jsonl(
            day_dir / f"rollout-2026-01-01T00-01-00-{thread_tui}.jsonl",
            [
                {
                    "timestamp": _iso_utc(now_sec - 180),
                    "type": "session_meta",
                    "payload": {
                        "id": thread_tui,
                        "timestamp": _iso_utc(now_sec - 180),
                        "cwd": str(self.work),
                        "originator": "codex-tui",
                        "cli_version": "0.145.0",
                    },
                },
                {
                    "timestamp": _iso_utc(now_sec - 170),
                    "type": "turn_context",
                    "payload": {"model": "gpt-5.4"},
                },
                {
                    "timestamp": _iso_utc(now_sec - 100),
                    "type": "event_msg",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 2500},
                            "last_token_usage": {"total_tokens": 2500},
                        },
                    },
                },
                {
                    "timestamp": _iso_utc(now_sec - 20),
                    "type": "event_msg",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 3400},
                            "last_token_usage": {"total_tokens": 900},
                        },
                    },
                },
            ],
        )
        env_tui = _clean_env(
            self.home,
            {
                "CODEX_CLI": "1",
                "CODEX_THREAD_ID": thread_tui,
            },
        )
        res_tui = _run_helper(["generate"], env_tui, self.work)
        self.assertEqual(res_tui.returncode, 0, res_tui.stderr)
        self.assertIn("[Codex CLI](https://github.com/openai/codex) v0.145.0", res_tui.stdout)
        self.assertIn("with gpt-5.4", res_tui.stdout)
        self.assertIn("3,400 tokens on this", res_tui.stdout)
        self.assertNotIn("cache hit rate", res_tui.stdout)
        self.assertIn("with the user in an interactive session", res_tui.stdout)

        # Windowed legacy event_msg uses last_token_usage after since_ms
        res_tui_scoped = _run_helper(["generate", "--issue-created", _iso_utc(now_sec - 50)], env_tui, self.work)
        self.assertEqual(res_tui_scoped.returncode, 0, res_tui_scoped.stderr)
        self.assertIn("900 tokens on this", res_tui_scoped.stdout)
        self.assertNotIn("cache hit rate", res_tui_scoped.stdout)

    def test_gemini_cli_session_json(self) -> None:
        now_sec = time.time()
        cwd_real = os.path.realpath(str(self.work))
        cwd_hash = hashlib.sha256(cwd_real.encode("utf-8")).hexdigest()
        chats_dir = self.home / ".gemini" / "tmp" / cwd_hash / "chats"
        chats_dir.mkdir(parents=True, exist_ok=True)
        session_file = chats_dir / "session-2026-12-10-001.json"
        session_file.write_text(
            json.dumps(
                {
                    "sessionId": "gem-sess-1",
                    "startTime": _iso_utc(now_sec - 200),
                    "lastUpdated": _iso_utc(now_sec - 10),
                    "messages": [
                        {
                            "type": "gemini",
                            "timestamp": _iso_utc(now_sec - 150),
                            "model": "gemini-2.5-pro",
                            "tokens": {"input": 700, "output": 200, "cached": 300, "thoughts": 100, "total": 1300},
                        },
                        {
                            "type": "gemini",
                            "timestamp": _iso_utc(now_sec - 20),
                            "model": "gemini-2.5-pro",
                            "tokens": {"input": 400, "output": 100, "total": 500},
                        },
                    ],
                }
            ),
            encoding="utf-8",
        )
        env = _clean_env(
            self.home,
            {
                "GEMINI_CLI": "1",
                "GEMINI_CLI_VERSION": "0.31.0",
            },
        )
        res = _run_helper(["generate"], env, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[Gemini CLI](https://geminicli.com) v0.31.0", res.stdout)
        self.assertIn("with gemini-2.5-pro", res.stdout)
        self.assertIn("1,800 tokens on this", res.stdout)
        self.assertIn("21.4% cache hit rate (300/1,400 prompt).", res.stdout)
        self.assertIn("with the user in an interactive session", res.stdout)

        # Real Gemini CLI schema: input includes cached (total == input + output + thoughts + tool)
        session_real = chats_dir / "session-2026-12-10-002.json"
        session_real.write_text(
            json.dumps(
                {
                    "sessionId": "gem-sess-2",
                    "startTime": _iso_utc(now_sec - 120),
                    "lastUpdated": _iso_utc(now_sec - 5),
                    "messages": [
                        {
                            "type": "gemini",
                            "timestamp": _iso_utc(now_sec - 10),
                            "model": "gemini-2.5-pro",
                            "tokens": {
                                "input": 15027,
                                "output": 76,
                                "cached": 12223,
                                "thoughts": 736,
                                "tool": 0,
                                "total": 15839,
                            },
                        }
                    ],
                }
            ),
            encoding="utf-8",
        )
        env_real = _clean_env(
            self.home,
            {
                "GEMINI_CLI": "1",
                "GEMINI_CLI_VERSION": "0.31.0",
                "GEMINI_SESSION_ID": "gem-sess-2",
            },
        )
        res_real = _run_helper(["generate"], env_real, self.work)
        self.assertEqual(res_real.returncode, 0, res_real.stderr)
        self.assertIn("15,839 tokens on this", res_real.stdout)
        self.assertIn("81.3% cache hit rate (12,223/15,027 prompt).", res_real.stdout)

    def test_opencode_v2_profile_version_and_session_v2_db(self) -> None:
        now_ms = int(time.time() * 1000)
        v2_root = self.home / ".aidevops" / "runtimes" / "opencode-v2"
        cli_pkg = v2_root / "runtime" / "node_modules" / "@opencode" / "cli" / "package.json"
        cli_pkg.parent.mkdir(parents=True, exist_ok=True)
        cli_pkg.write_text(json.dumps({"name": "@opencode/cli", "version": "2.4.6"}), encoding="utf-8")

        v2_data = v2_root / "data"
        db_path = v2_data / "opencode" / "opencode.db"
        db_path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(str(db_path))) as conn:
            conn.execute(
                "CREATE TABLE session_v2 ("
                "id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, "
                "version TEXT, time_created INTEGER, time_updated INTEGER)"
            )
            conn.execute(
                "CREATE TABLE session_message ("
                "id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)"
            )
            conn.execute(
                "INSERT INTO session_v2 (id, title, directory, version, time_created, time_updated) "
                "VALUES (?, ?, ?, ?, ?, ?)",
                ("ses_oc2_test", "oc2 task", str(self.work), "2.4.7", now_ms - 180_000, now_ms - 5_000),
            )
            conn.execute(
                "INSERT INTO session_message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
                (
                    "msg_oc2_1",
                    "ses_oc2_test",
                    now_ms - 60_000,
                    now_ms - 55_000,
                    json.dumps(
                        {
                            "role": "assistant",
                            "providerID": "anthropic",
                            "modelID": "claude-opus-4-6",
                            "tokens": {
                                "input": 1000,
                                "output": 500,
                                "reasoning": 200,
                                "cache": {"read": 4000, "write": 300},
                            },
                        }
                    ),
                ),
            )
            conn.commit()

        # Note: OPENCODE is unset (just like ~/.local/bin/opencode2), only AIDEVOPS_OPENCODE_PROFILE=v2!
        env = _clean_env(
            self.home,
            {
                "AIDEVOPS_OPENCODE_PROFILE": "v2",
                "AIDEVOPS_OPENCODE_V2_ROOT": str(v2_root),
                "XDG_DATA_HOME": str(v2_data),
                "OPENCODE_SESSION_ID": "ses_oc2_test",
            },
        )
        env.pop("OPENCODE", None)
        res = _run_helper(["generate"], env, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[OpenCode](https://opencode.ai) v2.4.6", res.stdout)
        self.assertIn("with claude-opus-4-6", res.stdout)
        self.assertIn("6,000 tokens on this", res.stdout)
        self.assertIn("75.5% cache hit rate (4,000/5,300 prompt, 300 write).", res.stdout)
        self.assertIn("with the user in an interactive session", res.stdout)

        # Fallback to session_v2.version when package.json is absent
        cli_pkg.unlink()
        res_db_ver = _run_helper(["generate"], env, self.work)
        self.assertEqual(res_db_ver.returncode, 0, res_db_ver.stderr)
        self.assertIn("[OpenCode](https://opencode.ai) v2.4.7", res_db_ver.stdout)

    def test_opencode_v2_detected_in_daemon_context_without_env_or_ancestor(self) -> None:
        v2_root = self.home / ".aidevops" / "runtimes" / "opencode-v2"
        cli_pkg = v2_root / "runtime" / "node_modules" / "@opencode" / "cli" / "package.json"
        cli_pkg.parent.mkdir(parents=True, exist_ok=True)
        cli_pkg.write_text(json.dumps({"name": "@opencode/cli", "version": "2.6.4"}), encoding="utf-8")

        stub_bin = self.root / "v1-path-bin"
        stub_bin.mkdir(parents=True, exist_ok=True)
        v1_stub = stub_bin / "opencode"
        v1_stub.write_text("#!/usr/bin/env bash\nprintf '1.19.6\\n'\n", encoding="utf-8")
        v1_stub.chmod(0o755)

        script = f"source '{DETECT_SH}'\n_detect_opencode_version\n"
        base_env = _clean_env(
            self.home,
            {
                "AIDEVOPS_OPENCODE_V2_ROOT": str(v2_root),
                "PATH": f"{stub_bin}:{os.environ.get('PATH', '')}",
            },
        )
        base_env.pop("OPENCODE", None)
        base_env.pop("AIDEVOPS_EFFECTIVE_OPENCODE_PROFILE", None)

        # Unset AIDEVOPS_OPENCODE_PROFILE in daemon context (no opencode2 ancestor) resolves V2.
        proc_v2 = subprocess.run(  # nosec B603 - repo-controlled bash script invocation
            [BASH_BIN, "-c", script],
            env=base_env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_v2.returncode, 0, proc_v2.stderr)
        self.assertEqual(proc_v2.stdout.strip(), "2.6.4")

        # Explicit V1 profile or V2->V1 effective fallback still reports V1.
        for key in ("AIDEVOPS_OPENCODE_PROFILE", "AIDEVOPS_EFFECTIVE_OPENCODE_PROFILE"):
            env_v1 = dict(base_env)
            env_v1[key] = "v1"
            proc_v1 = subprocess.run(  # nosec B603 - repo-controlled bash script invocation
                [BASH_BIN, "-c", script],
                env=env_v1,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc_v1.returncode, 0, proc_v1.stderr)
            self.assertEqual(proc_v1.stdout.strip(), "1.19.6", f"failed for {key}=v1")

        # Clean sandbox without V2 installed still falls back to V1 PATH probe.
        empty_v2_root = self.root / "missing-v2-root"
        env_no_v2 = dict(base_env)
        env_no_v2["AIDEVOPS_OPENCODE_V2_ROOT"] = str(empty_v2_root)
        proc_fallback = subprocess.run(  # nosec B603 - repo-controlled bash script invocation
            [BASH_BIN, "-c", script],
            env=env_no_v2,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_fallback.returncode, 0, proc_fallback.stderr)
        self.assertEqual(proc_fallback.stdout.strip(), "1.19.6")

    def test_cross_harness_isolation_blocks_ambient_antigravity_leak(self) -> None:
        now_sec = time.time()
        app_data = self.home / ".gemini" / "antigravity"
        conv_id = "33333333-4444-5555-6666-777777777777"
        self._create_antigravity_fixture(app_data, conv_id, now_sec)

        env = _clean_env(
            self.home,
            {
                "ANTIGRAVITY_AGENT": "1",
                "ANTIGRAVITY_APP_DATA_DIR": str(app_data),
                "ANTIGRAVITY_CONVERSATION_ID": conv_id,
                "ANTIGRAVITY_LS_VERSION": "hub-2.38.0",
                "OPENCODE": "false",
            },
        )
        res = _run_helper(["generate", "--cli", "OpenCode", "--model", "explicit-model"], env, self.work)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("[OpenCode](https://opencode.ai)", res.stdout)
        self.assertNotIn("gemini-4-neon-xhigh", res.stdout)
        self.assertNotIn("5,200 tokens", res.stdout)
        self.assertNotIn("with the user in an interactive session", res.stdout)

    def test_symlinked_transcript_rejected_fail_open(self) -> None:
        app_data = self.home / ".gemini" / "antigravity"
        conv_id = "44444444-5555-6666-7777-888888888888"
        outside = self.root / "outside.jsonl"
        _write_jsonl(
            outside,
            [
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": _iso_utc(time.time() - 30),
                    "model": "secret-model",
                    "input_tokens": 9999,
                    "output_tokens": 1,
                }
            ],
        )
        link_path = app_data / "brain" / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
        link_path.parent.mkdir(parents=True, exist_ok=True)
        link_path.symlink_to(outside)

        old_env = dict(os.environ)
        try:
            os.environ["ANTIGRAVITY_APP_DATA_DIR"] = str(app_data)
            os.environ["ANTIGRAVITY_CONVERSATION_ID"] = conv_id
            result = metrics._collect_antigravity("antigravity", "", [str(self.work)], 0, int(time.time() * 1000))
        finally:
            os.environ.clear()
            os.environ.update(old_env)
        self.assertEqual(result.tokens, 0)
        self.assertEqual(result.model, "")

    def test_detect_issue_cli_context_matches_any_harness(self) -> None:
        stub_bin = self.root / "stub-bin"
        stub_bin.mkdir(parents=True, exist_ok=True)
        gh_stub = stub_bin / "gh"
        gh_stub.write_text(
            "#!/usr/bin/env bash\n"
            "if [[ \"$*\" == *\"issues/101/comments\"* ]]; then\n"
            "  printf 'Done\\n---\\n[aidevops.sh](https://aidevops.sh) v3.39.391 plugin for "
            "[Antigravity](https://antigravity.google) v2.38.0 with gemini-4-neon-xhigh spent 1m\\n'\n"
            "elif [[ \"$*\" == *\"issues/102/comments\"* ]]; then\n"
            "  printf 'Done\\n---\\n[aidevops.sh](https://aidevops.sh) v3.39.391 plugin for "
            "[Claude Code](https://docs.anthropic.com/en/docs/claude-code) v2.1.327 with claude-opus-5-5\\n'\n"
            "fi\n",
            encoding="utf-8",
        )
        gh_stub.chmod(0o755)
        script = (
            f"source '{DETECT_SH}'\n"
            f"source '{SESSION_SH}'\n"
            "_detect_issue_cli_context 'owner/repo#101'\n"
            "_detect_issue_cli_context 'owner/repo#102'\n"
        )
        env = _clean_env(self.home, {"PATH": f"{stub_bin}:{os.environ.get('PATH', '')}"})
        proc = subprocess.run(  # nosec B603 - repo-controlled bash script invocation
            [BASH_BIN, "-c", script],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = [line.strip() for line in proc.stdout.strip().splitlines() if line.strip()]
        self.assertEqual(lines, ["Antigravity|2.38.0", "Claude Code|2.1.327"])


if __name__ == "__main__":
    unittest.main()
