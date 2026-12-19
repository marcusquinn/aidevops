#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit tests for agy_consultant.py (t19627/GH#42116)."""

from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import _agy_consultant_io as probe_mod  # noqa: E402
import agy_consultant as mod  # noqa: E402


def _usage_group(name: str, prefix: str, weekly: float, five_h: float) -> dict[str, object]:
    return {
        "name": name,
        "buckets": [
            {"id": f"{prefix}-weekly", "window": "weekly", "remaining_fraction": weekly, "reset_time": "2026-12-14T00:00:00Z"},
            {"id": f"{prefix}-5h", "window": "5h", "remaining_fraction": five_h, "reset_time": "2026-12-08T06:00:00Z"},
        ],
    }


SAMPLE_USAGE_JSON = json.dumps({
    "conversation_id": "",
    "status": "SUCCESS",
    "command": {
        "name": "usage",
        "data": {
            "groups": [
                _usage_group("Gemini Models", "gemini", 0.77, 0.89),
                _usage_group("Claude and GPT models", "3p", 1.0, 1.0),
            ],
        },
    },
})

SAMPLE_MODELS_TEXT = "\n".join([
    "\r⠋ Fetching available models...\r",
    "gemini-4-neon-high             Gemini 4 Neon (High)",
    "gemini-4-neon-xhigh            Gemini 4 Neon (XHigh)",
    "gemini-4-carbon-high           Gemini 4 Carbon (High)",
    "gemini-4-carbon-medium         Gemini 4 Carbon (Medium)",
    "gemini-4-hydrogen-medium       Gemini 4 Hydrogen (Medium)",
    "gemini-4-hydrogen-low          Gemini 4 Hydrogen (Low)",
    "claude-sonnet-5-5-high         Claude Sonnet 5.5 (High)",
])


class _FakeProc:
    def __init__(self, returncode: int = 0, stdout: str = "", stderr: str = ""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class AgyConsultantTests(unittest.TestCase):
    def test_parse_usage_and_models_and_tier_resolution(self) -> None:
        groups = mod.parse_usage_payload(json.loads(SAMPLE_USAGE_JSON))
        self.assertEqual(groups["gemini"]["min_remaining_fraction"], 0.77)
        self.assertEqual(groups["gemini"]["buckets"]["5h"]["remaining_pct"], 89.0)
        self.assertEqual(groups["third_party"]["min_remaining_fraction"], 1.0)

        models = mod.parse_models_output(SAMPLE_MODELS_TEXT)
        self.assertEqual(len(models), 7)
        tiers = mod.resolve_tier_models(models)
        self.assertEqual(tiers["simple"], "gemini-4-hydrogen-medium")
        self.assertEqual(tiers["standard"], "gemini-4-carbon-high")
        self.assertEqual(tiers["thinking"], "gemini-4-neon-xhigh")

    def test_quota_thresholds_compute_max_tier(self) -> None:
        ok, tier, _ = mod.compute_recommended_max_tier(0.05, min_quota=0.10, standard_quota=0.25)
        self.assertFalse(ok)
        self.assertEqual(tier, "none")

        ok, tier, _ = mod.compute_recommended_max_tier(0.18, min_quota=0.10, standard_quota=0.25)
        self.assertTrue(ok)
        self.assertEqual(tier, "standard")

        ok, tier, _ = mod.compute_recommended_max_tier(0.70, min_quota=0.10, standard_quota=0.25)
        self.assertTrue(ok)
        self.assertEqual(tier, "thinking")

    def test_probe_status_caches_and_refreshes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "status.json"
            calls: list[list[str]] = []

            def fake_run(argv: list[str], **_: object) -> _FakeProc:
                calls.append(argv)
                if argv[1] == "usage":
                    return _FakeProc(0, SAMPLE_USAGE_JSON)
                return _FakeProc(0, SAMPLE_MODELS_TEXT)

            with mock.patch.object(probe_mod, "find_agy_bin", return_value="/usr/local/bin/agy"), \
                 mock.patch.object(probe_mod, "run_agy", side_effect=fake_run):
                first = mod.probe_status(cache_path=cache, ttl_seconds=300)
                second = mod.probe_status(cache_path=cache, ttl_seconds=300)
                third = mod.probe_status(refresh=True, cache_path=cache, ttl_seconds=300)

            self.assertTrue(first["available"])
            self.assertFalse(first["cached"])
            self.assertTrue(second["cached"])
            self.assertFalse(third["cached"])
            self.assertEqual(len(calls), 4)
            self.assertEqual(cache.stat().st_mode & 0o777, 0o600)

    def test_agent_seed_alignment_and_resume_prompt(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            agents_dir = root / "agents"
            plugin_dir = root / "plugin"
            (agents_dir).mkdir()
            (plugin_dir / "agents").mkdir(parents=True)

            (agents_dir / "build-plus.md").write_text(
                "---\ndescription: Unified Build+ coding and DevOps agent\n---\n# Build+\n",
                encoding="utf-8",
            )
            (agents_dir / "seo.md").write_text(
                "---\ndescription: SEO and GEO search strategist\n---\n# SEO\n",
                encoding="utf-8",
            )
            (plugin_dir / "agents" / "aidevops-build-plus.md").write_text(
                "---\nname: aidevops-build-plus\nmainAgent: true\n---\n",
                encoding="utf-8",
            )
            (plugin_dir / "agents" / "aidevops-seo.md").write_text(
                "---\nname: aidevops-seo\nmainAgent: false\n---\n",
                encoding="utf-8",
            )

            build_seed = mod.resolve_agent_seed("Build+", agents_dir=agents_dir, plugin_dir=plugin_dir)
            self.assertEqual(build_seed["slug"], "build-plus")
            self.assertEqual(build_seed["agy_agent"], "aidevops-build-plus")
            self.assertTrue(build_seed["seed_file"].endswith("build-plus.md"))

            seo_seed = mod.resolve_agent_seed("SEO", agents_dir=agents_dir, plugin_dir=plugin_dir)
            self.assertEqual(seo_seed["slug"], "seo")
            self.assertEqual(seo_seed["agy_agent"], "")
            self.assertIn("SEO and GEO", seo_seed["role_summary"])

            turn1 = mod.build_consult_prompt("Audit robots.txt", seo_seed, cwd="/repo", tier="thinking")
            self.assertIn("Parent OpenCode agent: SEO", turn1)
            self.assertIn(seo_seed["seed_file"], turn1)
            self.assertIn("Audit robots.txt", turn1)

            resumed = mod.build_consult_prompt(
                "Follow-up question", seo_seed, cwd="/repo", tier="thinking", resume="conv-123"
            )
            self.assertEqual(resumed, "Follow-up question")

    def test_consult_downgrades_on_low_quota_and_truncates_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "status.json"
            cli_dir = root / "cli"
            transcript = cli_dir / "brain" / "conv-abc" / ".system_generated" / "logs" / "transcript.jsonl"
            transcript.parent.mkdir(parents=True)
            transcript.write_text("{}\n", encoding="utf-8")

            low_usage = json.loads(SAMPLE_USAGE_JSON)
            low_usage["command"]["data"]["groups"][0]["buckets"][0]["remaining_fraction"] = 0.20

            seen_argv: list[list[str]] = []

            def fake_run(argv: list[str], **_: object) -> _FakeProc:
                seen_argv.append(argv)
                if argv[1] == "usage":
                    return _FakeProc(0, json.dumps(low_usage))
                if argv[1] == "models":
                    return _FakeProc(0, SAMPLE_MODELS_TEXT)
                return _FakeProc(
                    0,
                    json.dumps({
                        "conversation_id": "conv-abc",
                        "status": "SUCCESS",
                        "response": "A" * 1200,
                        "duration_seconds": 2.1,
                        "num_turns": 1,
                        "usage": {"total_tokens": 500},
                    }),
                )

            with mock.patch.object(probe_mod, "find_agy_bin", return_value="/usr/local/bin/agy"), \
                 mock.patch.object(probe_mod, "run_agy", side_effect=fake_run):
                res = mod.consult(
                    mod.ConsultRequest(
                        prompt="Check architecture",
                        tier="thinking",
                        agent="Build+",
                        cwd=str(root),
                        max_output_chars=600,
                    ),
                    mod.ConsultEnv(
                        cache_path=cache,
                        agents_dir=root,
                        plugin_dir=root,
                        cli_data_dir=cli_dir,
                    ),
                )

            self.assertTrue(res["ok"])
            self.assertEqual(res["requested_tier"], "thinking")
            self.assertEqual(res["effective_tier"], "standard")
            self.assertEqual(res["model"], "gemini-4-carbon-high")
            self.assertTrue(res["truncated"])
            self.assertIn(str(transcript), res["response"])
            consult_argv = seen_argv[-1]
            self.assertIn("--mode", consult_argv)
            self.assertIn("plan", consult_argv)
            self.assertTrue(any(arg.startswith("--print=") for arg in consult_argv))

    def test_consult_refuses_below_floor_unless_forced(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "status.json"
            exhausted = json.loads(SAMPLE_USAGE_JSON)
            exhausted["command"]["data"]["groups"][0]["buckets"][1]["remaining_fraction"] = 0.04

            def fake_run(argv: list[str], **_: object) -> _FakeProc:
                if argv[1] == "usage":
                    return _FakeProc(0, json.dumps(exhausted))
                return _FakeProc(0, SAMPLE_MODELS_TEXT)

            with mock.patch.object(probe_mod, "find_agy_bin", return_value="/usr/local/bin/agy"), \
                 mock.patch.object(probe_mod, "run_agy", side_effect=fake_run):
                refused = mod.consult(
                    mod.ConsultRequest(prompt="Check", cwd=str(root)),
                    mod.ConsultEnv(cache_path=cache),
                )
            self.assertFalse(refused["ok"])
            self.assertIn("quota too low", refused["error"])

    def test_consult_invalidates_cache_on_quota_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "status.json"

            def fake_run(argv: list[str], **_: object) -> _FakeProc:
                if argv[1] == "usage":
                    return _FakeProc(0, SAMPLE_USAGE_JSON)
                if argv[1] == "models":
                    return _FakeProc(0, SAMPLE_MODELS_TEXT)
                return _FakeProc(1, "", "429 quota exceeded")

            with mock.patch.object(probe_mod, "find_agy_bin", return_value="/usr/local/bin/agy"), \
                 mock.patch.object(probe_mod, "run_agy", side_effect=fake_run):
                failed = mod.consult(
                    mod.ConsultRequest(prompt="Check", cwd=str(root)),
                    mod.ConsultEnv(cache_path=cache),
                )
            self.assertFalse(failed["ok"])
            self.assertFalse(cache.exists())

    def test_provider_group_auto_rotation_and_image_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "status.json"
            plugin_dir = root / "plugin"
            (plugin_dir / "agents").mkdir(parents=True)
            (plugin_dir / "agents/aidevops-build-plus.md").write_text(
                "---\nname: aidevops-build-plus\nmainAgent: true\n---\n",
                encoding="utf-8",
            )
            models_text = SAMPLE_MODELS_TEXT + "\nclaude-opus-5-5-high           Claude Opus 5.5 (High)\n"
            seen_argv: list[list[str]] = []

            def fake_run(argv: list[str], **_: object) -> _FakeProc:
                seen_argv.append(argv)
                if argv[1] == "usage":
                    return _FakeProc(0, SAMPLE_USAGE_JSON)
                if argv[1] == "models":
                    return _FakeProc(0, models_text)
                return _FakeProc(0, json.dumps({
                    "conversation_id": "conv-rot",
                    "status": "SUCCESS",
                    "response": "Generated /tmp/out.png",
                    "duration_seconds": 1.2,
                    "num_turns": 1,
                    "usage": {"total_tokens": 300},
                }))

            with mock.patch.object(probe_mod, "find_agy_bin", return_value="/usr/local/bin/agy"), \
                 mock.patch.object(probe_mod, "run_agy", side_effect=fake_run):
                # auto picks healthier third_party (1.0 > gemini 0.77)
                rot = mod.consult(
                    mod.ConsultRequest(
                        prompt="Debate architecture",
                        tier="thinking",
                        provider_group="auto",
                        default_agent=True,
                        cwd=str(root),
                    ),
                    mod.ConsultEnv(cache_path=cache, agents_dir=root, plugin_dir=plugin_dir),
                )
                # image mode always uses default agent, accept-edits, and gemini quota pool
                img = mod.consult(
                    mod.ConsultRequest(
                        prompt="Minimalist dark architecture diagram",
                        mode="image",
                        provider_group="auto",
                        output_dir=str(root / "assets"),
                        cwd=str(root),
                    ),
                    mod.ConsultEnv(cache_path=cache, agents_dir=root, plugin_dir=plugin_dir),
                )

            self.assertTrue(rot["ok"])
            self.assertEqual(rot["model"], "claude-opus-5-5-high")
            self.assertEqual(rot["quota_group"], "third_party")
            self.assertEqual(rot["agy_agent"], "")
            rot_argv = seen_argv[-2]
            self.assertNotIn("--agent", rot_argv)
            self.assertIn("plan", rot_argv)

            self.assertTrue(img["ok"])
            self.assertEqual(img["mode"], "image")
            self.assertEqual(img["quota_group"], "gemini")
            self.assertEqual(img["agy_agent"], "")
            img_argv = seen_argv[-1]
            self.assertNotIn("--agent", img_argv)
            self.assertIn("accept-edits", img_argv)
            self.assertTrue(any("image-generator" in arg and "assets" in arg for arg in img_argv))

    def test_helium_and_neon_tier_preferences(self) -> None:
        live_models = mod.parse_models_output("\n".join([
            "gemini-4-neon-xhigh            Gemini 4 Neon (XHigh)",
            "gemini-4-neon-medium           Gemini 4 Neon (Medium)",
            "gemini-4-carbon-high           Gemini 4 Carbon (High)",
            "gemini-helium-xhigh            Gemini Helium (XHigh)",
            "gemini-helium-high             Gemini Helium (High)",
            "gemini-helium-medium           Gemini Helium (Medium)",
            "gemini-4-hydrogen-medium       Gemini 4 Hydrogen (Medium)",
        ]))
        tiers = mod.resolve_tier_models(live_models)
        self.assertEqual(tiers["simple"], "gemini-helium-xhigh")
        self.assertEqual(tiers["standard"], "gemini-4-neon-medium")
        self.assertEqual(tiers["thinking"], "gemini-4-neon-xhigh")

        no_neon_medium = [m for m in live_models if m["id"] != "gemini-4-neon-medium"]
        fallback_tiers = mod.resolve_tier_models(no_neon_medium)
        self.assertEqual(fallback_tiers["standard"], "gemini-4-carbon-high")


if __name__ == "__main__":
    unittest.main()
