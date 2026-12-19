#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit tests for provider_quota_pacing.py."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import provider_quota_pacing as mod  # noqa: E402


def _iso_after(now_s: float, hours: float) -> str:
    return datetime.fromtimestamp(now_s + hours * 3600.0, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class ProviderQuotaPacingTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.now_s = 1_800_000_000.0
        self.env_patch = mock.patch.dict(
            os.environ,
            {
                "HOME": str(self.root),
                "AIDEVOPS_AGY_CACHE_FILE": str(self.root / "agy-status.json"),
                "AIDEVOPS_OAUTH_POOL_FILE": str(self.root / "oauth-pool.json"),
                "AIDEVOPS_INTERACTIVE_AFFINITY_FILE": str(self.root / "affinity.json"),
                "AIDEVOPS_HEADLESS_METRICS_FILE": str(self.root / "metrics.jsonl"),
                "AIDEVOPS_MODEL_ROUTING_TABLE": str(self.root / "routing.json"),
            },
            clear=False,
        )
        self.env_patch.start()

    def tearDown(self) -> None:
        self.env_patch.stop()
        self._tmp.cleanup()

    def _write_json(self, name: str, data: object) -> Path:
        path = self.root / name
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def test_clean_environment_preserves_configured_priority_order(self) -> None:
        cands = [
            "openai/gpt-6.3-astra",
            "agy-3p/claude-sonnet-5-5-medium",
            "anthropic/claude-sonnet-5-5",
            "opencode-go/deepseek-v4.1-flash",
        ]
        ranked = mod.score_candidates(cands, tier="standard", now_s=self.now_s)
        self.assertEqual([r["model"] for r in ranked], cands)

    def test_unused_agy_3p_beats_interactive_heavy_pools(self) -> None:
        self._write_json("agy-status.json", {
            "installed": True,
            "authenticated": True,
            "groups": {
                "third_party": {
                    "buckets": {
                        "weekly": {"remaining_pct": 100.0, "reset_time": ""},
                        "5h": {"remaining_pct": 100.0, "reset_time": ""},
                    }
                },
                "gemini": {
                    "buckets": {
                        "weekly": {"remaining_pct": 46.6, "reset_time": _iso_after(self.now_s, 29)},
                        "5h": {"remaining_pct": 95.1, "reset_time": _iso_after(self.now_s, 4)},
                    }
                },
            },
        })
        self._write_json("oauth-pool.json", {
            "openai": [{"email": "u@example.com", "status": "active"}],
            "anthropic": [{
                "email": "a@example.com",
                "status": "active",
                "usage7dResetAt": int((self.now_s + 120 * 3600) * 1000),
                "usage7dRemainingPct": 80,
                "usage5hResetAt": int((self.now_s + 4 * 3600) * 1000),
                "usage5hRemainingPct": 95,
            }],
        })
        self._write_json("affinity.json", {
            "computed_at_epoch": int(self.now_s),
            "affinity": {"openai": 0.50, "anthropic": 0.45, "agy-gemini": 0.70, "agy-3p": 0.0},
        })
        cands = [
            "openai/gpt-6.3-astra",
            "agy-3p/claude-sonnet-5-5-medium",
            "anthropic/claude-sonnet-5-5",
            "agy-gemini/gemini-4-carbon-high",
            "opencode-go/deepseek-v4.1-flash",
        ]
        ranked = mod.score_candidates(cands, tier="standard", now_s=self.now_s)
        self.assertEqual(ranked[0]["model"], "agy-3p/claude-sonnet-5-5-medium")
        # OpenAI (unmeasured 1-seat, high interactive affinity) ranks last.
        self.assertEqual(ranked[-1]["model"], "openai/gpt-6.3-astra")

    def test_time_decayed_reserve_protects_early_and_frees_near_reset(self) -> None:
        self._write_json("affinity.json", {
            "computed_at_epoch": int(self.now_s),
            "affinity": {"agy-gemini": 0.80, "agy-3p": 0.0},
        })
        # Early in week (150h left) at 35% remaining: reserve = 10 + 0.8*40*(150/168) = 38.6% -> reserve-protected!
        self._write_json("agy-status.json", {
            "installed": True,
            "authenticated": True,
            "groups": {
                "gemini": {"buckets": {"weekly": {"remaining_pct": 35.0, "reset_time": _iso_after(self.now_s, 150)}}},
                "third_party": {"buckets": {"weekly": {"remaining_pct": 40.0, "reset_time": _iso_after(self.now_s, 120)}}},
            },
        })
        early = mod.score_candidates(["agy-gemini/gemini-helium-medium", "agy-3p/claude-sonnet-5-5-medium"], "simple", now_s=self.now_s)
        by_model_early = {r["model"]: r for r in early}
        self.assertTrue(by_model_early["agy-gemini/gemini-helium-medium"]["reserve_protected"])
        self.assertEqual(early[0]["model"], "agy-3p/claude-sonnet-5-5-medium")

        # Near reset (12h left) at same 35% remaining: reserve = 10 + 0.8*40*(12/168) = 12.3% -> 22.7% burnable over 12h!
        self._write_json("agy-status.json", {
            "installed": True,
            "authenticated": True,
            "groups": {
                "gemini": {"buckets": {"weekly": {"remaining_pct": 35.0, "reset_time": _iso_after(self.now_s, 12)}}},
                "third_party": {"buckets": {"weekly": {"remaining_pct": 40.0, "reset_time": _iso_after(self.now_s, 120)}}},
            },
        })
        late = mod.score_candidates(["agy-gemini/gemini-helium-medium", "agy-3p/claude-sonnet-5-5-medium"], "simple", now_s=self.now_s)
        by_model_late = {r["model"]: r for r in late}
        self.assertFalse(by_model_late["agy-gemini/gemini-helium-medium"]["reserve_protected"])
        self.assertEqual(late[0]["model"], "agy-gemini/gemini-helium-medium")

    def test_five_hour_burst_guard_and_anti_herding_and_efficiency(self) -> None:
        self._write_json("agy-status.json", {
            "installed": True,
            "authenticated": True,
            "groups": {
                "third_party": {
                    "buckets": {
                        "weekly": {"remaining_pct": 90.0, "reset_time": _iso_after(self.now_s, 24)},
                        "5h": {"remaining_pct": 10.0, "reset_time": _iso_after(self.now_s, 2)},
                    }
                },
                "gemini": {
                    "buckets": {
                        "weekly": {"remaining_pct": 70.0, "reset_time": _iso_after(self.now_s, 48)},
                        "5h": {"remaining_pct": 90.0, "reset_time": _iso_after(self.now_s, 4)},
                    }
                },
            },
        })
        ranked = mod.score_candidates(["agy-3p/claude-sonnet-5-5-medium", "agy-gemini/gemini-4-carbon-high"], "standard", now_s=self.now_s)
        self.assertEqual(ranked[0]["model"], "agy-gemini/gemini-4-carbon-high")
        self.assertTrue(ranked[1]["five_h_guarded"])

        # Empirical worker efficiency + anti-herding
        metrics_lines = []
        for i in range(8):
            metrics_lines.append(json.dumps({
                "ts": int(self.now_s - 3600 * (i + 1)),
                "role": "worker",
                "provider": "agy-3p",
                "model": "agy-3p/claude-sonnet-5-5-medium",
                "result": "success",
                "exit_code": 0,
            }))
            metrics_lines.append(json.dumps({
                "ts": int(self.now_s - 3600 * (i + 1)),
                "role": "worker",
                "provider": "agy-gemini",
                "model": "agy-gemini/gemini-4-carbon-high",
                "result": "premature_exit",
                "exit_code": 1,
            }))
        # Add recent 10m dispatches for anti-herding on agy-3p
        for i in range(4):
            metrics_lines.append(json.dumps({
                "ts": int(self.now_s - 60 * (i + 1)),
                "role": "worker",
                "provider": "agy-3p",
                "model": "agy-3p/claude-sonnet-5-5-medium",
                "result": "rate_limit",
                "exit_code": 0,
            }))
        (self.root / "metrics.jsonl").write_text("\n".join(metrics_lines) + "\n", encoding="utf-8")
        eff, recent = mod.load_metrics_signals(self.now_s, mod.DEFAULT_PACING_CONFIG)
        self.assertGreater(eff["agy-3p/claude-sonnet-5-5-medium"], 1.10)
        self.assertLess(eff["agy-gemini/gemini-4-carbon-high"], 0.65)
        self.assertEqual(recent["agy-3p"], 4)

    def test_opencode_v2_db_interactive_affinity_excludes_background_sessions(self) -> None:
        v2_db = self.root / ".aidevops" / "runtimes" / "opencode-v2" / "data" / "opencode" / "opencode.db"
        v2_db.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(v2_db))
        conn.execute("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, title TEXT)")
        conn.execute("CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        ts_ms = int((self.now_s - 3600) * 1000)
        conn.execute("INSERT INTO session_v2 VALUES ('s1', 'Feature work')")
        conn.execute("INSERT INTO session_v2 VALUES ('s2', 'Supervisor Pulse')")
        conn.execute("INSERT INTO session_message VALUES ('m1', 's1', ?, ?)", (ts_ms, json.dumps({"role": "assistant", "providerID": "openai"})))
        conn.execute("INSERT INTO session_message VALUES ('m2', 's1', ?, ?)", (ts_ms, json.dumps({"role": "assistant", "providerID": "openai"})))
        conn.execute("INSERT INTO session_message VALUES ('m3', 's1', ?, ?)", (ts_ms, json.dumps({"role": "assistant", "providerID": "anthropic"})))
        conn.execute("INSERT INTO session_message VALUES ('m4', 's2', ?, ?)", (ts_ms, json.dumps({"role": "assistant", "providerID": "anthropic"})))
        conn.commit()
        conn.close()

        snap = mod.snapshot_interactive_affinity(self.now_s, mod.DEFAULT_PACING_CONFIG, refresh=True)
        self.assertEqual(snap["counts"]["openai"], 2)
        self.assertEqual(snap["counts"]["anthropic"], 1)
        self.assertGreater(snap["affinity"]["openai"], snap["affinity"]["anthropic"])


if __name__ == "__main__":
    unittest.main()
