#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit and integration tests for multi-harness profile metrics collection."""

from __future__ import annotations

import contextlib
import datetime as dt
import json
import os
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

_SCRIPTS_DIR = Path(__file__).resolve().parent.parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

from profile_harness_metrics import collect_combined_usage, collect_external_sessions  # noqa: E402
from profile_harness_metrics.common import (  # noqa: E402
    is_synthetic_model,
    normalize_model,
    scoped_env_dir,
)
from session_time_aggregate import aggregate  # noqa: E402
from session_time_incremental import collect_incremental  # noqa: E402

UTC = dt.timezone.utc


def _write_json(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _write_jsonl(path: Path, records: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(json.dumps(rec) for rec in records) + "\n", encoding="utf-8")


def _create_obs_rollup(path: Path, rows: list[tuple]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with contextlib.closing(sqlite3.connect(path)) as conn:
        conn.execute(
            "CREATE TABLE usage_rollup ("
            "hour TEXT, model_id TEXT, session_id TEXT, requests INTEGER, "
            "tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, "
            "tokens_cache_write INTEGER, cost REAL, duration_ms REAL, duration_invalid INTEGER)"
        )
        conn.executemany(
            "INSERT INTO usage_rollup VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", rows
        )
        conn.commit()


def _create_v2_opencode_db(path: Path, rows: list[tuple]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with contextlib.closing(sqlite3.connect(path)) as conn:
        conn.execute(
            "CREATE TABLE session_message ("
            "id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT)"
        )
        conn.executemany(
            "INSERT INTO session_message VALUES (?, ?, ?, ?, ?)", rows
        )
        conn.commit()


def _create_hermes_db(path: Path, sessions: list[tuple], model_usage: list[tuple], messages: list[tuple]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with contextlib.closing(sqlite3.connect(path)) as conn:
        conn.execute(
            "CREATE TABLE sessions ("
            "id TEXT PRIMARY KEY, source TEXT, model TEXT, title TEXT, "
            "started_at REAL, ended_at REAL, input_tokens INTEGER, output_tokens INTEGER, "
            "cache_read_tokens INTEGER, cache_write_tokens INTEGER, api_call_count INTEGER)"
        )
        conn.execute(
            "CREATE TABLE session_model_usage ("
            "session_id TEXT, model TEXT, api_call_count INTEGER, input_tokens INTEGER, "
            "output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER)"
        )
        conn.execute(
            "CREATE TABLE messages (session_id TEXT, role TEXT, timestamp REAL)"
        )
        conn.executemany("INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", sessions)
        conn.executemany("INSERT INTO session_model_usage VALUES (?, ?, ?, ?, ?, ?, ?)", model_usage)
        conn.executemany("INSERT INTO messages VALUES (?, ?, ?)", messages)
        conn.commit()


class TestProfileHarnessPrimitives(unittest.TestCase):
    def test_model_normalization_and_synthetic_filter(self) -> None:
        self.assertEqual(normalize_model("gemini-4-neon-tiered-high", "antigravity"), "gemini-4-neon")
        self.assertEqual(normalize_model("claude-opus-4-6-high", "agy"), "claude-opus-4-6")
        self.assertEqual(normalize_model("qwen4-max", "antigravity"), "qwen4-max")
        self.assertEqual(normalize_model("claude-opus-4-6-high", "opencode"), "claude-opus-4-6-high")
        self.assertEqual(normalize_model("claude-sonnet-4-5-20250929", "claude-code"), "claude-sonnet-4-5")

        self.assertTrue(is_synthetic_model("fake-model"))
        self.assertTrue(is_synthetic_model("<synthetic>"))
        self.assertTrue(is_synthetic_model("mock-provider-1"))
        self.assertFalse(is_synthetic_model("gpt-5.4"))

    def test_scoped_env_dir_ignores_host_override_outside_home(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "sandbox-home"
            inside = home / "custom-ag"
            outside = Path(tmp) / "host-ag"
            inside.mkdir(parents=True)
            outside.mkdir(parents=True)

            with mock.patch.dict(os.environ, {"ANTIGRAVITY_APP_DATA_DIR": str(outside)}):
                resolved = scoped_env_dir("ANTIGRAVITY_APP_DATA_DIR", home)
                self.assertIsNone(resolved)

            with mock.patch.dict(os.environ, {"ANTIGRAVITY_APP_DATA_DIR": str(inside)}):
                resolved = scoped_env_dir("ANTIGRAVITY_APP_DATA_DIR", home)
                self.assertEqual(resolved, inside)


class TestAllHarnessCollectors(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.home = Path(self._tmp.name) / "home"
        self.home.mkdir()
        self.now = dt.datetime(2026, 12, 10, 12, 0, 0, tzinfo=UTC)
        self.recent_ts = "2026-12-09T10:00:00Z"
        self.recent_ms = int(dt.datetime(2026, 12, 9, 10, 0, 0, tzinfo=UTC).timestamp() * 1000)
        self.old_ts = "2026-09-01T10:00:00Z"
        self.old_ms = int(dt.datetime(2026, 9, 1, 10, 0, 0, tzinfo=UTC).timestamp() * 1000)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _seed_antigravity_and_agy(self) -> None:
        # Antigravity App: parent + child transcript (distinct tokens, no double-count)
        ag_base = self.home / ".gemini/antigravity/brain"
        _write_jsonl(
            ag_base / "conv-parent/.system_generated/logs/transcript.jsonl",
            [
                {"type": "USER_INPUT", "created_at": "2026-12-09T10:00:00Z"},
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": "2026-12-09T10:00:10Z",
                    "model": "gemini-4-neon-tiered-high",
                    "input_tokens": 1000,
                    "output_tokens": 200,
                    "cache_read_tokens": 5000,
                },
                {"type": "TOOL_RESULT", "created_at": "2026-12-09T10:00:25Z"},
                {"type": "USER_INPUT", "created_at": "2026-12-09T10:02:10Z"},
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": "2026-12-09T10:02:30Z",
                    "model": "gemini-4-neon-tiered-high",
                    "input_tokens": 400,
                    "output_tokens": 100,
                    "cache_read_tokens": 6000,
                },
            ],
        )
        _write_jsonl(
            ag_base / "conv-child/.system_generated/logs/transcript.jsonl",
            [
                {"type": "USER_INPUT", "created_at": "2026-12-09T10:01:00Z"},
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": "2026-12-09T10:01:20Z",
                    "model": "gemini-4-neon-low",
                    "input_tokens": 500,
                    "output_tokens": 50,
                    "cache_read_tokens": 1000,
                },
            ],
        )
        # Summary DB marking conv-child as subagent (worker) with workspace URI
        db_path = self.home / ".gemini/antigravity/conversation_summaries.db"
        db_path.parent.mkdir(parents=True, exist_ok=True)
        with contextlib.closing(sqlite3.connect(db_path)) as conn:
            conn.execute(
                "CREATE TABLE conversation_summaries ("
                "conversation_id TEXT PRIMARY KEY, title TEXT, parent_conversation_id TEXT, workspace_uris TEXT)"
            )
            conn.execute(
                "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?)",
                ("conv-parent", "Parent chat", "", json.dumps(["file:///workspace/project"])),
            )
            conn.execute(
                "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?)",
                ("conv-child", "Subagent", "conv-parent", json.dumps(["file:///workspace/project"])),
            )
            conn.commit()

        # Antigravity CLI (agy)
        _write_jsonl(
            self.home / ".gemini/antigravity-cli/brain/agy-1/.system_generated/logs/transcript.jsonl",
            [
                {"type": "USER_INPUT", "created_at": "2026-12-09T11:00:00Z"},
                {
                    "type": "PLANNER_RESPONSE",
                    "created_at": "2026-12-09T11:00:15Z",
                    "model": "claude-opus-4-6-high",
                    "input_tokens": 300,
                    "output_tokens": 80,
                    "cache_read_tokens": 700,
                },
            ],
        )

    def _seed_claude_and_codex(self) -> None:
        # Claude Code: duplicate streaming message.id + <synthetic> row (must be filtered)
        _write_jsonl(
            self.home / ".claude/projects/-workspace-project/cl-sess-1.jsonl",
            [
                {"type": "user", "timestamp": "2026-12-09T09:00:00Z", "cwd": "/workspace/project"},
                {
                    "type": "assistant",
                    "timestamp": "2026-12-09T09:00:05Z",
                    "message": {
                        "id": "msg_1",
                        "model": "claude-sonnet-4-5-20250929",
                        "usage": {"input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 500, "cache_creation_input_tokens": 50},
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-12-09T09:00:10Z",
                    "message": {
                        "id": "msg_1",
                        "model": "claude-sonnet-4-5-20250929",
                        "usage": {"input_tokens": 100, "output_tokens": 90, "cache_read_input_tokens": 500, "cache_creation_input_tokens": 50},
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-12-09T09:00:12Z",
                    "message": {
                        "id": "msg_syn",
                        "model": "<synthetic>",
                        "usage": {"input_tokens": 999, "output_tokens": 999},
                    },
                },
            ],
        )

        # Codex: modern token_usage_record (deduped by response_id, input includes cached_input)
        # PLUS legacy event_msg:token_count file with exec source (worker)
        _write_jsonl(
            self.home / ".codex/sessions/2026/12/09/rollout-modern.jsonl",
            [
                {
                    "type": "session_meta",
                    "timestamp": "2026-12-09T08:00:00Z",
                    "payload": {"id": "codex-modern", "cwd": "/workspace/project", "source": "cli"},
                },
                {
                    "type": "turn_context",
                    "timestamp": "2026-12-09T08:00:01Z",
                    "payload": {"model": "gpt-5.4"},
                },
                {
                    "type": "event_msg",
                    "timestamp": "2026-12-09T08:00:02Z",
                    "payload": {"type": "user_message", "message": "hello"},
                },
                {
                    "type": "token_usage_record",
                    "timestamp": "2026-12-09T08:00:12Z",
                    "payload": {
                        "response_id": "resp-1",
                        "model": "gpt-5.4",
                        "usage": {"input_tokens": 1000, "cached_input_tokens": 800, "output_tokens": 150},
                    },
                },
                {
                    "type": "token_usage_record",
                    "timestamp": "2026-12-09T08:00:12Z",
                    "payload": {
                        "response_id": "resp-1",
                        "model": "gpt-5.4",
                        "usage": {"input_tokens": 1000, "cached_input_tokens": 800, "output_tokens": 150},
                    },
                },
            ],
        )
        _write_jsonl(
            self.home / ".codex/sessions/2026/09/01/rollout-legacy.jsonl",
            [
                {
                    "type": "session_meta",
                    "timestamp": "2026-09-01T08:00:00Z",
                    "payload": {"id": "codex-legacy", "cwd": "/workspace/project", "source": "exec"},
                },
                {
                    "type": "turn_context",
                    "timestamp": "2026-09-01T08:00:01Z",
                    "payload": {"model": "gpt-5.3-codex"},
                },
                {
                    "type": "event_msg",
                    "timestamp": "2026-09-01T08:00:02Z",
                    "payload": {"type": "user_message", "message": "run headless"},
                },
                {
                    "type": "event_msg",
                    "timestamp": "2026-09-01T08:00:22Z",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 600},
                            "last_token_usage": {"input_tokens": 500, "cached_input_tokens": 300, "output_tokens": 100},
                        },
                    },
                },
                # Repeated unchanged total_token_usage snapshot must be deduplicated
                {
                    "type": "event_msg",
                    "timestamp": "2026-09-01T08:00:23Z",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 600},
                            "last_token_usage": {"input_tokens": 500, "cached_input_tokens": 300, "output_tokens": 100},
                        },
                    },
                },
            ],
        )

    def _seed_amp_pi_hermes_gemini(self) -> None:
        # Amp
        _write_json(
            self.home / ".local/share/amp/threads/T-amp-1.json",
            {
                "id": "T-amp-1",
                "created": self.recent_ms,
                "title": "Amp test",
                "env": {"initial": {"trees": [{"uri": "file:///workspace/project"}]}},
                "messages": [
                    {"role": "user", "messageId": 0, "meta": {"sentAt": self.recent_ms}},
                    {
                        "role": "assistant",
                        "messageId": 1,
                        "usage": {
                            "model": "claude-opus-4-6",
                            "inputTokens": 200,
                            "outputTokens": 100,
                            "cacheReadInputTokens": 400,
                            "cacheCreationInputTokens": 50,
                        },
                    },
                ],
                "usageLedger": {
                    "events": [
                        {"timestamp": "2026-12-09T10:00:15Z", "toMessageId": 1, "model": "claude-opus-4-6"}
                    ]
                },
            },
        )

        # Pi (pii)
        _write_jsonl(
            self.home / ".pi/agent/sessions/--workspace-project--/2026-12-09_pi-1.jsonl",
            [
                {"type": "session", "id": "pi-sess-1", "cwd": "/workspace/project", "timestamp": "2026-12-09T07:00:00Z"},
                {"type": "model_change", "modelId": "gpt-5.4", "timestamp": "2026-12-09T07:00:01Z"},
                {"type": "message", "timestamp": "2026-12-09T07:00:02Z", "message": {"role": "user"}},
                {
                    "type": "message",
                    "timestamp": "2026-12-09T07:00:22Z",
                    "message": {
                        "role": "assistant",
                        "model": "gpt-5.4",
                        "usage": {"input": 300, "output": 120, "cacheRead": 600, "cacheWrite": 40},
                    },
                },
            ],
        )

        # Hermes
        hermes_ts = dt.datetime(2026, 12, 9, 6, 0, 0, tzinfo=UTC).timestamp()
        _create_hermes_db(
            self.home / ".hermes/state.db",
            sessions=[
                ("hermes-1", "cli", "gpt-5.4", "Hermes chat", hermes_ts, hermes_ts + 40, 250, 75, 500, 0, 2)
            ],
            model_usage=[
                ("hermes-1", "gpt-5.4", 2, 250, 75, 500, 0)
            ],
            messages=[
                ("hermes-1", "user", hermes_ts),
                ("hermes-1", "assistant", hermes_ts + 15),
                ("hermes-1", "user", hermes_ts + 30),
                ("hermes-1", "assistant", hermes_ts + 40),
            ],
        )

        # Gemini CLI (input includes cached; thoughts added to output)
        _write_json(
            self.home / ".gemini/tmp/projhash/chats/session-gem-1.json",
            {
                "sessionId": "gem-1",
                "startTime": "2026-12-09T05:00:00Z",
                "lastUpdated": "2026-12-09T05:00:20Z",
                "messages": [
                    {"type": "user", "timestamp": "2026-12-09T05:00:00Z"},
                    {
                        "type": "gemini",
                        "timestamp": "2026-12-09T05:00:20Z",
                        "model": "gemini-3-flash-preview",
                        "tokens": {"input": 1000, "cached": 700, "output": 80, "thoughts": 40},
                    },
                ],
            },
        )

    def test_combined_usage_merges_all_harnesses_and_dedupes_v2(self) -> None:
        self._seed_antigravity_and_agy()
        self._seed_claude_and_codex()
        self._seed_amp_pi_hermes_gemini()

        # Observability rollup with: 1 OpenCode V1 session, 1 OpenCode 2 session (already logged),
        # and 1 fake-model row that must be filtered.
        obs_rollup = self.home / ".aidevops/.agent-workspace/observability/profile-usage-rollup.db"
        _create_obs_rollup(
            obs_rollup,
            [
                ("2026-12-09T10", "claude-opus-4-6", "oc-v1-1", 4, 400, 100, 2000, 100, 0.5, 40000.0, 0),
                ("2026-12-09T10", "claude-opus-4-6", "oc-v2-logged", 2, 200, 50, 1000, 0, 0.2, 20000.0, 0),
                ("2026-12-09T10", "fake-model", "oc-fake", 12, 1000, 100, 0, 0, 0.0, 1000.0, 0),
            ],
        )

        # OpenCode 2 DB with BOTH oc-v2-logged (must NOT double-count) AND oc-v2-unlogged (must recover!)
        v2_db = self.home / ".aidevops/runtimes/opencode-v2/data/opencode/opencode.db"
        _create_v2_opencode_db(
            v2_db,
            [
                (
                    "m1",
                    "oc-v2-logged",
                    "assistant",
                    self.recent_ms,
                    json.dumps({
                        "model": {"id": "claude-opus-4-6"},
                        "tokens": {"input": 200, "output": 50, "cache": {"read": 1000, "write": 0}},
                        "time": {"created": self.recent_ms, "completed": self.recent_ms + 10000},
                    }),
                ),
                (
                    "m2",
                    "oc-v2-unlogged",
                    "assistant",
                    self.recent_ms,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 150, "output": 60, "cache": {"read": 300, "write": 20}},
                        "time": {"created": self.recent_ms, "completed": self.recent_ms + 15000},
                    }),
                ),
            ],
        )

        cache_db = self.home / ".aidevops/.agent-workspace/observability/profile-harness-rollup.db"
        payload = collect_combined_usage(self.home, obs_rollup_db=obs_rollup, cache_db=cache_db, now_utc=self.now)

        by_harness = {row["harness"]: row for row in payload["harnesses"]}
        self.assertEqual(
            set(by_harness.keys()),
            {"opencode", "opencode-v2", "antigravity", "agy", "claude-code", "codex", "amp", "pi", "hermes", "gemini-cli"},
        )
        # OpenCode V1 kept separate from OpenCode 2; fake-model excluded
        self.assertEqual(by_harness["opencode"]["requests_all"], 4)
        # OpenCode 2 = 2 logged (from obs rollup) + 1 unlogged (from V2 DB) = 3, NOT 5!
        self.assertEqual(by_harness["opencode-v2"]["requests_all"], 3)
        self.assertEqual(by_harness["opencode-v2"]["sessions_all"], 2)
        # Antigravity = 2 parent + 1 child = 3 requests
        self.assertEqual(by_harness["antigravity"]["requests_all"], 3)
        self.assertEqual(by_harness["agy"]["requests_all"], 1)
        # Claude Code: 2 streaming chunks with same message.id collapsed to 1; <synthetic> dropped
        self.assertEqual(by_harness["claude-code"]["requests_all"], 1)
        self.assertEqual(by_harness["claude-code"]["tokens_all"], 100 + 90 + 500 + 50)
        # Codex: 1 recent (modern, deduped) + 1 old (legacy, deduped) = 2 all-time, 1 recent
        self.assertEqual(by_harness["codex"]["requests_all"], 2)
        self.assertEqual(by_harness["codex"]["requests_30d"], 1)
        # Codex uncached input = 1000 - 800 = 200; total tokens = 200 + 150 + 800 = 1150 (NOT 1950!)
        self.assertEqual(by_harness["codex"]["tokens_30d"], 1150)
        # Amp, Pi, Hermes, Gemini CLI
        self.assertEqual(by_harness["amp"]["requests_all"], 1)
        self.assertEqual(by_harness["pi"]["requests_all"], 1)
        self.assertEqual(by_harness["hermes"]["requests_all"], 2)
        self.assertEqual(by_harness["gemini-cli"]["requests_all"], 1)
        # Gemini CLI: uncached_in=300 + out=(80+40)=120 + cache=700 = 1120
        self.assertEqual(by_harness["gemini-cli"]["tokens_all"], 1120)

        # Synthetic models must never appear in models list
        models_all = {row["model"]: row for row in payload["all"]}
        models_week = {row["model"]: row for row in payload["week"]}
        self.assertNotIn("fake-model", models_all)
        self.assertNotIn("<synthetic>", models_all)
        self.assertIn("gemini-4-neon", models_all)
        self.assertEqual(models_all["gemini-4-neon"]["requests"], 3)
        self.assertEqual(models_week["gemini-4-neon"]["requests"], 3)
        self.assertNotIn("gpt-5.3-codex", models_week)

        # --exclude-opencode-v2 skips V2 rows cleanly (for opencode.db fallback path)
        no_v2 = collect_combined_usage(
            self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now, exclude_opencode_v2=True
        )
        self.assertNotIn("opencode-v2", {row["harness"] for row in no_v2["harnesses"]})

    def test_combined_usage_separates_7d_30d_and_all_time_windows(self) -> None:
        obs_rollup = self.home / ".aidevops/.agent-workspace/observability/profile-usage-rollup.db"
        # self.now is 2026-12-10T12:00:00Z -> 7d cutoff is 2026-12-03T12, 30d cutoff is 2026-11-10T12.
        _create_obs_rollup(
            obs_rollup,
            [
                ("2026-12-03T12", "model-7d-edge", "s-7d", 2, 100, 20, 400, 0, 0.1, 2000.0, 0),
                ("2026-12-03T11", "model-8d", "s-8d", 3, 150, 30, 600, 0, 0.2, 3000.0, 0),
                ("2026-11-10T11", "model-31d", "s-31d", 4, 200, 40, 800, 0, 0.3, 4000.0, 0),
            ],
        )
        cache_db = self.home / ".aidevops/.agent-workspace/observability/profile-harness-rollup.db"
        payload = collect_combined_usage(self.home, obs_rollup_db=obs_rollup, cache_db=cache_db, now_utc=self.now)

        week_models = {row["model"]: row["requests"] for row in payload["week"]}
        recent_models = {row["model"]: row["requests"] for row in payload["recent"]}
        all_models = {row["model"]: row["requests"] for row in payload["all"]}

        self.assertEqual(week_models, {"model-7d-edge": 2})
        self.assertEqual(recent_models, {"model-7d-edge": 2, "model-8d": 3})
        self.assertEqual(all_models, {"model-7d-edge": 2, "model-8d": 3, "model-31d": 4})

    def test_cache_invalidates_on_file_growth_and_external_sessions_aggregate(self) -> None:
        self._seed_antigravity_and_agy()
        self._seed_claude_and_codex()
        cache_db = self.home / "harness-cache.db"

        sessions_first = collect_external_sessions(self.home, cache_db=cache_db)
        by_id = {s["session_id"]: s for s in sessions_first}
        self.assertFalse(by_id["agy_app_conv-parent"]["is_worker"])
        self.assertTrue(by_id["agy_app_conv-child"]["is_worker"])
        self.assertTrue(by_id["codex_codex-legacy"]["is_worker"])
        self.assertFalse(by_id["codex_codex-modern"]["is_worker"])

        # Append a new turn to agy transcript and verify cache refreshes it
        agy_file = self.home / ".gemini/antigravity-cli/brain/agy-1/.system_generated/logs/transcript.jsonl"
        with agy_file.open("a", encoding="utf-8") as handle:
            handle.write(
                json.dumps({
                    "type": "PLANNER_RESPONSE",
                    "created_at": "2026-12-09T11:01:00Z",
                    "model": "claude-opus-4-6-high",
                    "input_tokens": 100,
                    "output_tokens": 50,
                    "cache_read_tokens": 0,
                }) + "\n"
            )
        payload = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now)
        agy_row = next(r for r in payload["harnesses"] if r["harness"] == "agy")
        self.assertEqual(agy_row["requests_all"], 2)

        # Aggregate external sessions via session_time_aggregate
        since = self.old_ms - 86_400_000
        now_ms = int(self.now.timestamp() * 1000)
        summary = aggregate(sessions_first, {}, since, now_ms, True)
        self.assertEqual(summary["status"], "ok")
        self.assertGreaterEqual(summary["interactive_sessions"], 3)
        self.assertGreaterEqual(summary["worker_sessions"], 2)
        self.assertIn("antigravity", summary["harnesses"])
        self.assertIn("codex", summary["harnesses"])

    def test_settled_live_db_skip_in_incremental_collector(self) -> None:
        oc_db = self.home / ".local/share/opencode/opencode.db"
        oc_db.parent.mkdir(parents=True)
        old_ms = int((time.time() - 86_400) * 1000)
        with contextlib.closing(sqlite3.connect(oc_db)) as conn:
            conn.execute("CREATE TABLE session (id TEXT, title TEXT, parent_id TEXT, directory TEXT)")
            conn.execute("CREATE TABLE message (session_id TEXT, time_created INTEGER, data TEXT)")
            conn.execute("INSERT INTO session VALUES ('s-old', 'Old chat', NULL, '/project')")
            conn.execute(
                "INSERT INTO message VALUES ('s-old', ?, ?)",
                (old_ms, json.dumps({"role": "assistant", "time": {"completed": old_ms + 5000}})),
            )
            conn.commit()
        old_mtime = time.time() - 10_000
        os.utime(oc_db, (old_mtime, old_mtime))

        state_file = self.home / ".aidevops/.agent-workspace/observability/session-time-state.json"
        state_file.parent.mkdir(parents=True, exist_ok=True)
        counter_file = self.home / "scan-counter.log"
        now_ms = int(time.time() * 1000)
        since_ms = now_ms - 365 * 86_400_000

        with mock.patch.dict(os.environ, {
            "AIDEVOPS_SESSION_SCAN_COUNTER": str(counter_file),
            "PROFILE_HARNESS_USAGE_DISABLED": "1",
        }):
            first = collect_incremental(self.home, "", str(state_file), since_ms, now_ms)
            self.assertTrue(first["complete"])
            self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 1)

            # Second run with untouched settled DB must skip re-opening it completely
            second = collect_incremental(self.home, "", str(state_file), since_ms, now_ms)
            self.assertTrue(second["complete"])
            self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 1)
            self.assertEqual(len(second["sessions"][""]), 1)

    def test_opencode_v2_incremental_rowid_settle_shrink_and_archive_dedup(self) -> None:
        from profile_harness_metrics import opencode_v2 as v2_mod

        now_ms = int(time.time() * 1000)
        settled_ms = now_ms - v2_mod.V2_SETTLE_MS - 3_600_000
        live_ms = now_ms - 60_000
        v2_dir = self.home / ".aidevops/runtimes/opencode-v2/data/opencode"
        v2_db = v2_dir / "opencode.db"
        _create_v2_opencode_db(
            v2_db,
            [
                (
                    "m-old",
                    "v2-old",
                    "assistant",
                    settled_ms,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 100, "output": 20, "cache": {"read": 0, "write": 0}},
                        "time": {"created": settled_ms, "completed": settled_ms + 5000},
                    }),
                ),
                (
                    "m-live",
                    "v2-live",
                    "assistant",
                    live_ms,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 50, "output": 10, "cache": {"read": 0, "write": 0}},
                        "time": {"created": live_ms, "completed": live_ms + 2000},
                    }),
                ),
            ],
        )
        cache_db = self.home / "v2-inc-cache.db"
        first = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=dt.datetime.now(UTC))
        self.assertEqual(first["status"], "ok")
        self.assertEqual(first["cache_status"], "complete")
        m_first = {r["model"]: r for r in first["all"]}
        self.assertEqual(m_first["gpt-5.4"]["requests"], 2)
        self.assertEqual(m_first["gpt-5.4"]["input_tokens"], 150)

        # Verify watermark stopped at settled rowid=1 while rowid=2 lives in pending.
        with contextlib.closing(sqlite3.connect(cache_db)) as conn:
            extra = json.loads(
                conn.execute("SELECT extra_json FROM source_files WHERE source_path = ?", (str(v2_db),)).fetchone()[0]
            )
            self.assertEqual(extra["msg_rowid"], 1)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM harness_usage_pending").fetchone()[0], 1)

        # Update unsettled row tokens in-place + append a new row; verify no double-count.
        with contextlib.closing(sqlite3.connect(v2_db)) as conn:
            conn.execute(
                "UPDATE session_message SET data = ? WHERE id = 'm-live'",
                (json.dumps({
                    "model": {"id": "gpt-5.4"},
                    "tokens": {"input": 50, "output": 90, "cache": {"read": 0, "write": 0}},
                    "time": {"created": live_ms, "completed": live_ms + 4000},
                }),),
            )
            conn.execute(
                "INSERT INTO session_message VALUES (?, ?, 'assistant', ?, ?)",
                (
                    "m-live-2",
                    "v2-live",
                    live_ms + 5000,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 30, "output": 40, "cache": {"read": 0, "write": 0}},
                        "time": {"created": live_ms + 5000, "completed": live_ms + 7000},
                    }),
                ),
            )
            conn.commit()
        os.utime(v2_db, (time.time() + 2, time.time() + 2))

        second = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=dt.datetime.now(UTC))
        m_second = {r["model"]: r for r in second["all"]}
        self.assertEqual(m_second["gpt-5.4"]["requests"], 3)
        self.assertEqual(m_second["gpt-5.4"]["input_tokens"], 180)
        self.assertEqual(m_second["gpt-5.4"]["output_tokens"], 150)

        # Archive v2-old into opencode-archive.db without rescanning live DB: must NOT double-count.
        archive_db = v2_dir / "opencode-archive.db"
        _create_v2_opencode_db(
            archive_db,
            [
                (
                    "m-old",
                    "v2-old",
                    "assistant",
                    settled_ms,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 100, "output": 20, "cache": {"read": 0, "write": 0}},
                        "time": {"created": settled_ms, "completed": settled_ms + 5000},
                    }),
                ),
            ],
        )
        third = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=dt.datetime.now(UTC))
        m_third = {r["model"]: r for r in third["all"]}
        self.assertEqual(m_third["gpt-5.4"]["requests"], 3)
        self.assertEqual(m_third["gpt-5.4"]["input_tokens"], 180)

        # Restored session receives a new live message while archive copy remains: keep live superset.
        with contextlib.closing(sqlite3.connect(v2_db)) as conn:
            conn.execute(
                "INSERT INTO session_message VALUES (?, ?, 'assistant', ?, ?)",
                (
                    "m-old-restored-2",
                    "v2-old",
                    live_ms + 9000,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 25, "output": 5, "cache": {"read": 0, "write": 0}},
                        "time": {"created": live_ms + 9000, "completed": live_ms + 10000},
                    }),
                ),
            )
            conn.commit()
        os.utime(v2_db, (time.time() + 4, time.time() + 4))
        fourth = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=dt.datetime.now(UTC))
        m_fourth = {r["model"]: r for r in fourth["all"]}
        self.assertEqual(m_fourth["gpt-5.4"]["requests"], 4)
        self.assertEqual(m_fourth["gpt-5.4"]["input_tokens"], 205)

        # Empty live table and insert MORE rows reusing rowids (max_msg >= prev_msg): boundary ID mismatch resets.
        with contextlib.closing(sqlite3.connect(v2_db)) as conn:
            conn.execute("DELETE FROM session_message")
            for idx in range(5):
                conn.execute(
                    "INSERT INTO session_message VALUES (?, ?, 'assistant', ?, ?)",
                    (
                        f"m-reused-{idx}",
                        f"v2-new-{idx}",
                        settled_ms + idx * 1000,
                        json.dumps({
                            "model": {"id": "gpt-5.4"},
                            "tokens": {"input": 40, "output": 10, "cache": {"read": 0, "write": 0}},
                        }),
                    ),
                )
            conn.commit()
        os.utime(v2_db, (time.time() + 6, time.time() + 6))
        fifth = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=dt.datetime.now(UTC))
        m_fifth = {r["model"]: r for r in fifth["all"]}
        # 1 archived (v2-old) + 5 newly inserted rows in live (not skipped by rowid reuse).
        self.assertEqual(m_fifth["gpt-5.4"]["requests"], 6)
        self.assertEqual(m_fifth["gpt-5.4"]["input_tokens"], 300)

    def test_v2_promotion_reset_lock_and_external_completeness_guards(self) -> None:
        import fcntl

        from profile_harness_metrics import (
            UsageQueryOptions,
            collect_combined_usage_with_options,
            opencode_v2 as v2_mod,
        )

        self._seed_antigravity_and_agy()
        v2_dir = self.home / ".aidevops/runtimes/opencode-v2/data/opencode"
        v2_db = v2_dir / "opencode.db"
        base_now_ms = int(time.time() * 1000)
        unsettled_ms = base_now_ms - 60_000

        # 1. Session-only bootstrap must NOT certify usage cache before OpenCode v2 is synced.
        rows = [
            (
                f"m-p-{i}",
                "v2-promo",
                "assistant",
                unsettled_ms + i,
                json.dumps({"model": {"id": "gpt-5.4"}, "tokens": {"input": 10, "output": 1}}),
            )
            for i in range(6)
        ]
        _create_v2_opencode_db(v2_db, rows)
        cache_db = self.home / "guards-cache.db"
        sessions = collect_external_sessions(self.home, cache_db=cache_db)
        self.assertGreaterEqual(len(sessions), 2)
        with mock.patch("profile_harness_metrics.cache.time.monotonic", side_effect=[100.0, 200.0, 200.0, 200.0]):
            uncertified = collect_combined_usage_with_options(
                self.home,
                UsageQueryOptions(obs_rollup_db=None, cache_db=cache_db, now_utc=self.now, budget_s=1.0),
            )
        self.assertEqual(uncertified["status"], "incomplete")

        # 2. Mid-promotion budget expiry must return incomplete (never double-count pending + settled).
        with mock.patch.object(v2_mod, "V2_CHUNK_ROWS", 2):
            full1 = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now)
            self.assertEqual(full1["status"], "ok")
            self.assertEqual({r["model"]: r["requests"] for r in full1["all"]}["gpt-5.4"], 6)
            # Age those 6 rows past V2_SETTLE_MS and append 1 new row; expire after first 2-row chunk.
            aged_ms = base_now_ms - v2_mod.V2_SETTLE_MS - 120_000
            with contextlib.closing(sqlite3.connect(v2_db)) as conn:
                conn.execute("UPDATE session_message SET time_created = ?", (aged_ms,))
                conn.execute(
                    "INSERT INTO session_message VALUES ('m-p-6', 'v2-promo', 'assistant', ?, ?)",
                    (base_now_ms, json.dumps({"model": {"id": "gpt-5.4"}, "tokens": {"input": 10, "output": 1}})),
                )
                conn.commit()
            os.utime(v2_db, (time.time() + 2, time.time() + 2))
            # Allow chunk 1 to commit, then expire before chunk 2.
            real_opts = v2_mod.V2SyncOptions
            ticks = iter([100.0, 200.0, 200.0])
            with mock.patch.object(
                v2_mod, "V2SyncOptions", side_effect=lambda **_kw: real_opts(chunk_rows=2, deadline=105.0)
            ), mock.patch("profile_harness_metrics.opencode_v2.time.monotonic", side_effect=lambda: next(ticks, 200.0)):
                mid_promo = collect_combined_usage_with_options(
                    self.home,
                    UsageQueryOptions(obs_rollup_db=None, cache_db=cache_db, now_utc=self.now, budget_s=None),
                )
            self.assertEqual(mid_promo["status"], "incomplete")
            with contextlib.closing(sqlite3.connect(cache_db)) as conn:
                promo_extra = json.loads(
                    conn.execute("SELECT extra_json FROM source_files WHERE source_path = ?", (str(v2_db),)).fetchone()[0]
                )
                self.assertEqual(promo_extra["msg_rowid"], 2)
                self.assertTrue(promo_extra["v2_pending_dirty"])
            # Completing retry produces exact 7 requests (no double-count).
            after_promo = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now)
            self.assertEqual(after_promo["status"], "ok")
            self.assertEqual({r["model"]: r["requests"] for r in after_promo["all"]}["gpt-5.4"], 7)

            # 3. Reset source (shrunk settled DB: 6 -> 5 rows) expiring after 2 chunks stays unbootstrapped/incomplete.
            with contextlib.closing(sqlite3.connect(v2_db)) as conn:
                conn.execute("DELETE FROM session_message WHERE id IN ('m-p-5', 'm-p-6')")
                conn.commit()
            os.utime(v2_db, (time.time() + 4, time.time() + 4))
            ticks2 = iter([100.0, 101.0, 200.0, 200.0])
            with mock.patch.object(
                v2_mod, "V2SyncOptions", side_effect=lambda **_kw: real_opts(chunk_rows=2, deadline=105.0)
            ), mock.patch("profile_harness_metrics.opencode_v2.time.monotonic", side_effect=lambda: next(ticks2, 200.0)):
                mid_reset = collect_combined_usage_with_options(
                    self.home,
                    UsageQueryOptions(obs_rollup_db=None, cache_db=cache_db, now_utc=self.now, budget_s=None),
                )
            self.assertEqual(mid_reset["status"], "incomplete")
            with contextlib.closing(sqlite3.connect(cache_db)) as conn:
                reset_extra = json.loads(
                    conn.execute("SELECT extra_json FROM source_files WHERE source_path = ?", (str(v2_db),)).fetchone()[0]
                )
                self.assertEqual(reset_extra["msg_rowid"], 4)
                self.assertFalse(reset_extra["v2_bootstrapped"])
            after_reset = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now)
            self.assertEqual(after_reset["status"], "ok")
            self.assertEqual({r["model"]: r["requests"] for r in after_reset["all"]}["gpt-5.4"], 5)

        # 4. Contended cache lock does not write or double-count; returns lagging on bootstrapped cache.
        lock_file = Path(f"{cache_db}.lock")
        fd = os.open(str(lock_file), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            contended = collect_combined_usage_with_options(
                self.home,
                UsageQueryOptions(obs_rollup_db=None, cache_db=cache_db, now_utc=self.now, budget_s=0.05),
            )
            self.assertEqual(contended["status"], "ok")
            self.assertEqual(contended["cache_status"], "lagging")
            self.assertEqual({r["model"]: r["requests"] for r in contended["all"]}["gpt-5.4"], 5)
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

        # 5. Incomplete external session refresh propagates complete=False to collect_incremental.
        v2_db.unlink()
        state_file = self.home / "ext-incomplete-state.db"
        fresh_ext_cache = self.home / "ext-incomplete-cache.db"
        ext_lock = Path(f"{fresh_ext_cache}.lock")
        ext_fd = os.open(str(ext_lock), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(ext_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with mock.patch.dict(
                os.environ,
                {
                    "PROFILE_HARNESS_ROLLUP_DB_FILE": str(fresh_ext_cache),
                    "PROFILE_HARNESS_SESSIONS_BUDGET_S": "0.05",
                },
            ):
                inc = collect_incremental(self.home, "", str(state_file), self.old_ms, base_now_ms)
        finally:
            fcntl.flock(ext_fd, fcntl.LOCK_UN)
            os.close(ext_fd)
        self.assertFalse(inc["complete"])
        self.assertIn("external-harnesses", inc["incomplete_sources"])

    def test_lazy_antigravity_summaries_and_external_sessions_skip_v2(self) -> None:
        from profile_harness_metrics import antigravity_discover, opencode_v2 as v2_mod

        self._seed_antigravity_and_agy()
        v2_db = self.home / ".aidevops/runtimes/opencode-v2/data/opencode/opencode.db"
        _create_v2_opencode_db(
            v2_db,
            [
                (
                    "m1",
                    "oc-v2-only",
                    "assistant",
                    self.recent_ms,
                    json.dumps({
                        "model": {"id": "gpt-5.4"},
                        "tokens": {"input": 100, "output": 20, "cache": {"read": 0, "write": 0}},
                    }),
                ),
            ],
        )
        cache_db = self.home / "lazy-cache.db"

        # Initial combined run populates both Antigravity and OpenCode 2.
        payload = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=cache_db, now_utc=self.now)
        self.assertEqual(payload["status"], "ok")
        self.assertIn("opencode-v2", {h["harness"] for h in payload["harnesses"]})

        # Unchanged transcripts must not touch conversation_summaries.db at all,
        # and collect_external_sessions must not discover or prune opencode-v2.
        with mock.patch.object(
            antigravity_discover, "load_summaries_for_ids", side_effect=AssertionError("unexpected summary read")
        ), mock.patch.object(
            v2_mod, "discover_opencode_v2_dbs", side_effect=AssertionError("unexpected opencode-v2 scan")
        ):
            sessions = collect_external_sessions(self.home, cache_db=cache_db)
            self.assertGreaterEqual(len(sessions), 2)

        # Verify opencode-v2 source_files entry survived collect_external_sessions intact.
        with contextlib.closing(sqlite3.connect(cache_db)) as conn:
            v2_count = conn.execute("SELECT COUNT(*) FROM source_files WHERE harness = 'opencode-v2'").fetchone()[0]
            self.assertEqual(v2_count, 1)

    def test_v1_cache_upgrades_in_place_and_budget_statuses(self) -> None:
        from profile_harness_metrics import cache as cache_mod

        self._seed_antigravity_and_agy()
        cache_db = self.home / "v1-migrate.db"
        # Seed a legacy schema v1 cache containing an already-cached source row.
        with contextlib.closing(sqlite3.connect(cache_db)) as conn:
            conn.executescript(
                "CREATE TABLE cache_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);"
                "CREATE TABLE source_files (source_path TEXT PRIMARY KEY, harness TEXT NOT NULL, "
                "size_bytes INTEGER NOT NULL, mtime_ns INTEGER NOT NULL, extra_json TEXT NOT NULL DEFAULT '{}');"
                "CREATE TABLE harness_usage (source_path TEXT NOT NULL, harness TEXT NOT NULL, hour TEXT NOT NULL, "
                "model_id TEXT NOT NULL, session_id TEXT NOT NULL, requests INTEGER NOT NULL, "
                "tokens_input INTEGER NOT NULL, tokens_output INTEGER NOT NULL, tokens_cache_read INTEGER NOT NULL, "
                "tokens_cache_write INTEGER NOT NULL, duration_ms REAL NOT NULL, duration_invalid INTEGER NOT NULL, "
                "PRIMARY KEY (source_path, harness, hour, model_id, session_id)) WITHOUT ROWID;"
                "CREATE TABLE harness_sessions (source_path TEXT NOT NULL, session_id TEXT NOT NULL, "
                "harness TEXT NOT NULL, payload_json TEXT NOT NULL, PRIMARY KEY (source_path, session_id)) WITHOUT ROWID;"
                "CREATE TABLE harness_known_sessions (source_path TEXT NOT NULL, harness TEXT NOT NULL, "
                "session_id TEXT NOT NULL, PRIMARY KEY (source_path, harness, session_id)) WITHOUT ROWID;"
                "INSERT INTO cache_meta VALUES ('schema_version', '1');"
                "INSERT INTO source_files VALUES ('/keep', 'antigravity', 1, 1, '{}');"
                "INSERT INTO harness_usage VALUES ('/keep', 'antigravity', '2026-12-09T10', 'gemini-4-neon', 's0', 5, 10, 2, 0, 0, 100.0, 0);"
            )
            conn.commit()

        conn = cache_mod._open_cache(cache_db)
        try:
            ver = conn.execute("SELECT value FROM cache_meta WHERE key = 'schema_version'").fetchone()[0]
            kept = conn.execute("SELECT COUNT(*) FROM harness_usage WHERE source_path = '/keep'").fetchone()[0]
            self.assertEqual(ver, cache_mod.CACHE_SCHEMA_VERSION)
            self.assertEqual(kept, 1)
        finally:
            conn.close()

        # Unbootstrapped cache hitting immediate budget expiry reports incomplete.
        from profile_harness_metrics import UsageQueryOptions, collect_combined_usage_with_options

        fresh_cache = self.home / "budget-fresh.db"
        with mock.patch("profile_harness_metrics.cache.time.monotonic", side_effect=[100.0, 200.0, 200.0, 200.0]):
            incomplete_payload = collect_combined_usage_with_options(
                self.home,
                UsageQueryOptions(obs_rollup_db=None, cache_db=fresh_cache, now_utc=self.now, budget_s=1.0),
            )
        self.assertEqual(incomplete_payload["status"], "incomplete")
        self.assertEqual(incomplete_payload["cache_status"], "incomplete")

        # Complete bootstrap, then expire budget on a later delta -> lagging (still ok with cached rows).
        ok_payload = collect_combined_usage(self.home, obs_rollup_db=None, cache_db=fresh_cache, now_utc=self.now)
        self.assertEqual(ok_payload["status"], "ok")
        self.assertEqual(ok_payload["cache_status"], "complete")
        agy_file = self.home / ".gemini/antigravity-cli/brain/agy-1/.system_generated/logs/transcript.jsonl"
        with agy_file.open("a", encoding="utf-8") as handle:
            handle.write('{"type":"PLANNER_RESPONSE","created_at":"2026-12-09T11:02:00Z","model":"gemini-4-neon-xhigh","input_tokens":50,"output_tokens":10}\n')
        with mock.patch("profile_harness_metrics.cache.time.monotonic", side_effect=[100.0, 200.0, 200.0, 200.0]):
            lagging_payload = collect_combined_usage_with_options(
                self.home,
                UsageQueryOptions(obs_rollup_db=None, cache_db=fresh_cache, now_utc=self.now, budget_s=1.0),
            )
        self.assertEqual(lagging_payload["status"], "ok")
        self.assertEqual(lagging_payload["cache_status"], "lagging")
        self.assertIn("gemini-4-neon", {r["model"] for r in lagging_payload["all"]})


if __name__ == "__main__":
    unittest.main()
