#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""GH#41530: pool membership and generation rotation contract (pure record logic)."""

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worktree_lifetime_pool as pool  # noqa: E402


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def created(issue="1"):
    return {"schema": 1, "manager": "pulse", "generation": "g1", "identity": {"path": "/wt"}, "state": "created",
            "launches": [], "task": {"issue": issue, "repo": "o/r"}}


def sealed(issue="1"):
    record = created(issue)
    pool.mark(record, "cls", "1", require)
    record["launches"] = [{"unit": "aidevops-worker-1", "quiescence": {"ok": True}}]
    record.update(state="sealed", sealed_at=5.0)
    return record


class PoolTests(unittest.TestCase):
    def rotate(self, record, issue="2"):
        fresh = {"provenance": {"entrypoint": "pulse"}, "task": {"issue": issue, "repo": "o/r"}, "now": 9.0}
        pool.rotate(record, ("cls", "1"), fresh, require)

    def test_rotation_mints_a_new_generation_and_keeps_history(self):
        record = sealed("1")
        self.rotate(record)
        self.assertEqual((record["state"], record["launches"], record["task"]["issue"]), ("created", [], "2"))
        self.assertNotEqual(record["generation"], "g1")
        self.assertEqual(record["pool"]["rotations"], 1)
        self.assertEqual(record["pool_history"][-1]["generation"], "g1")
        self.assertEqual(record["identity"], {"path": "/wt"})

    def test_unsealed_or_unquiesced_generation_never_rotates(self):
        for state in ("created", "reserved", "running"):
            record = sealed()
            record["state"] = state
            with self.assertRaises(ValueError):
                self.rotate(record)
        record = sealed()
        record["launches"][0].pop("quiescence")
        with self.assertRaises(ValueError):
            self.rotate(record)

    def test_non_members_wrong_slot_and_missing_task_refuse(self):
        record = created()
        record["state"] = "sealed"
        with self.assertRaises(LookupError):
            self.rotate(record)
        with self.assertRaises(ValueError):
            pool.rotate(sealed(), ("cls", "2"), {"task": {"issue": "2", "repo": ""}}, require)
        with self.assertRaises(ValueError):
            pool.rotate(sealed(), ("cls", "1"), {"task": None}, require)

    def test_retirement_in_progress_blocks_rotation(self):
        record = sealed()
        record["archive_operation"] = {"id": "x"}
        with self.assertRaises(ValueError):
            self.rotate(record)

    def test_mark_only_fresh_unlaunched_pulse_generations_once(self):
        launched = created()
        launched["launches"] = [{"unit": "u"}]
        for record in (launched, {**created(), "manager": "owner-cgroup"}, {**created(), "state": "sealed"}):
            with self.assertRaises(ValueError):
                pool.mark(record, "cls", "1", require)
        record = created()
        pool.mark(record, "cls", "1", require)
        with self.assertRaises(ValueError):
            pool.mark(record, "cls", "1", require)
        for bad in (("c/ls", "1"), ("cls", "0"), ("cls", "x"), ("", "1")):
            with self.assertRaises(ValueError):
                pool.mark(created(), *bad, require)

    def test_history_is_bounded(self):
        record = sealed()
        for index in range(pool.MAX_HISTORY + 3):
            self.rotate(record, str(index + 2))
            record["launches"] = [{"unit": "u", "admission_cancelled": True}]
            record.update(state="sealed", sealed_at=float(index))
        self.assertEqual(len(record["pool_history"]), pool.MAX_HISTORY)

    def test_summary_reports_membership_only_for_members(self):
        self.assertEqual(pool.summary(sealed("7"))["task_issue"], "7")
        with self.assertRaises(LookupError):
            pool.summary(created())


if __name__ == "__main__":
    unittest.main()
