"""Per-reason hold scheduling: re-check, TTL accrual and needs-attention (GH#42174)."""

import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 # error fixtures and fixed allocator probe
import tempfile
import unittest

from worker_lifecycle import cleanup_failure, hold_policy
from worker_lifecycle.hold_policy import DAY, HOUR, HoldSchedule

T0 = 1_800_000_000.0
GENERATION = "00000000-0000-4000-8000-000000000001"


def held(reason, status="held"):
    return {"generation_id": GENERATION, "status": status, "reason": reason}


class HoldScheduleContract(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="lifecycle-holds-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name).resolve()
        os.chmod(self.directory, 0o700)
        self.holds = HoldSchedule(self.directory)

    def test_held_row_waits_for_its_recheck_outside_the_rotation(self):
        self.holds.record(GENERATION, held("open-pull-request"), now=T0)
        rows = [{"generation_id": GENERATION}, {"generation_id": "other"}]
        ready, deferred = self.holds.partition(rows, now=T0 + 6 * HOUR - 1)
        self.assertEqual((ready, deferred), ([{"generation_id": "other"}], 1))
        ready, _ = self.holds.partition(rows, lambda row: True, now=T0 + 1)
        self.assertEqual(len(ready), 2)  # Exempt rows (interrupted removals) never wait.
        self.assertFalse(self.holds.deferred(GENERATION, now=T0 + 6 * HOUR))

    def test_ttl_expiry_reports_needs_attention_with_its_action(self):
        for day in range(8):
            result = held("pull-request-not-found")
            self.holds.record(GENERATION, result, now=T0 + day * DAY)
        self.assertTrue(result["needs_attention"])
        # WIP-ref preservation (4c) and the trash grace (4d) enable `retire` (GH#42504).
        self.assertEqual(result["ttl_action"], "retire")
        self.assertEqual(self.holds.needs_attention({GENERATION}),
                         {"pull-request-not-found": 1})
        self.assertEqual(self.holds.needs_attention(set()), {})

    def test_unverified_preservation_expiry_is_never_retire(self):
        """Preservation failure, Git locks and unknown reasons stay report-only."""
        for reason in ("preservation-unknown", "git-worktree-locked", "never-seen-before"):
            with self.subTest(reason=reason):
                holds = HoldSchedule(self.directory, name=f"holds-{reason}")
                for day in range(5):
                    result = held(reason)
                    holds.record(GENERATION, result, now=T0 + day * DAY)
                self.assertTrue(result["needs_attention"])
                self.assertEqual(result["ttl_action"], "report")

    def test_deferred_network_never_advances_the_ttl(self):
        self.holds.record(GENERATION, held("preservation-unknown"), now=T0)
        for day in range(1, 5):
            result = held("pull-request-state-unavailable")
            self.holds.record(GENERATION, result, now=T0 + day * DAY)
            self.assertEqual(result["recheck_seconds"], 0)
            self.assertFalse(self.holds.deferred(GENERATION, now=T0 + day * DAY + 1))
        result = held("preservation-unknown")
        self.holds.record(GENERATION, result, now=T0 + 4 * DAY + 60)
        self.assertNotIn("needs_attention", result)
        self.assertEqual(self.holds.entries[GENERATION]["accrued"], 60)

    def test_reason_change_restarts_the_hold(self):
        self.holds.record(GENERATION, held("preservation-unknown"), now=T0)
        self.holds.record(GENERATION, held("preservation-unknown"), now=T0 + 2 * DAY)
        self.holds.record(GENERATION, held("open-pull-request"), now=T0 + 4 * DAY)
        entry = self.holds.entries[GENERATION]
        self.assertEqual((entry["reason"], entry["accrued"], entry["since"]),
                         ("open-pull-request", 0.0, T0 + 4 * DAY))

    def test_policy_table_keys_and_defaults(self):
        self.assertEqual(hold_policy.hold_key(held("parent-missing", "source-absence-unconfirmed")),
                         "source-absence-unconfirmed/parent-missing")
        self.assertEqual(hold_policy.hold_key({"status": "waiting-for-runs"}), "waiting-for-runs")
        self.assertIs(hold_policy.policy_for("git_admin:index_lock"), hold_policy.DEFAULT_POLICY)
        self.assertIs(hold_policy.policy_for("never-seen-before"), hold_policy.DEFAULT_POLICY)
        self.assertEqual(hold_policy.policy_for("open-pull-request").recheck_seconds, 6 * HOUR)
        self.assertIn("retire", hold_policy.ENABLED_TTL_ACTIONS)
        retiring = {key for key, policy in hold_policy.POLICIES.items()
                    if policy.ttl_action == "retire"}
        self.assertEqual(retiring, {"pull-request-not-found"})

    def test_daily_report_once_per_day_and_state_survives_reload(self):
        self.assertEqual(self.holds.daily_report({"x": 1}, now=T0), {"x": 1})
        self.assertIsNone(self.holds.daily_report({"x": 1}, now=T0 + DAY - 1))
        self.assertIsNone(self.holds.daily_report({}, now=T0 + 2 * DAY))
        self.holds.record(GENERATION, held("open-pull-request"), now=T0)
        report = {}
        self.holds.save(report)
        self.assertEqual(report, {})
        reloaded = HoldSchedule(self.directory)
        self.assertEqual(reloaded.entries, self.holds.entries)
        self.assertEqual(reloaded.reported_at, T0)
        reloaded.retain(set())
        self.assertEqual(reloaded.entries, {})

    def test_unreadable_schedule_degrades_to_no_holds(self):
        (self.directory / "cleanup-holds").write_text("{not json", encoding="utf-8")
        os.chmod(self.directory / "cleanup-holds", 0o600)
        self.assertEqual(HoldSchedule(self.directory).entries, {})

    def test_future_check_beyond_any_policy_is_not_deferred(self):
        self.holds.record(GENERATION, held("open-pull-request"), now=T0 + 30 * DAY)
        self.assertFalse(self.holds.deferred(GENERATION, now=T0))

    def test_git_admin_unknown_entry_classifies_as_held_and_schedules_hold(self):
        error = subprocess.CalledProcessError(
            1,
            ["python3", "-E", "-s", "-B", "/scripts/worktree_archive_snapshot.py", "--git-only", "/wt"],
            stderr=b"archive-snapshot: git_admin:unknown_entry:aidevops-recovery-hold\n",
        )
        details = cleanup_failure.failure_details(error)
        self.assertEqual(details["reason"], "git_admin_unknown_entry")
        self.assertEqual(details["entry"], "aidevops-recovery-hold")
        result = cleanup_failure.failure_result(GENERATION, details)
        self.assertEqual(result["status"], "held")
        self.assertEqual(result["_counter"], "held")
        self.assertIs(hold_policy.policy_for(result["reason"]), hold_policy.DEFAULT_POLICY)
        self.holds.schedule({"generation_id": GENERATION}, result, result["_counter"])
        self.assertTrue(self.holds.deferred(GENERATION))

    def test_pulse_cleanup_runs_single_registry_pass_with_full_budget(self):
        script = (Path(__file__).resolve().parents[2]
                  / "scripts/pulse-cleanup-worktree-removal.sh")
        probe = (
            'source "$1"; '
            'declare -F _cleanup_reclaim_finished_worktrees >/dev/null && echo has-reclaim; '
            'declare -F _cleanup_registry_worktrees >/dev/null && echo has-registry; '
            'declare -F _cleanup_launch_trash_reaper >/dev/null && echo has-reaper'
        )
        bash = shutil.which("bash") or next(
            path for path in ("/bin/bash", "/usr/bin/bash", "/run/current-system/sw/bin/bash")
            if os.access(path, os.X_OK)
        )
        completed = subprocess.run(  # nosec B603 # fixed bash + repo script
            [bash, "-c", probe, "_", str(script)],
            env={"PATH": os.defpath},
            check=True, capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(
            completed.stdout.splitlines(),
            ["has-registry", "has-reaper"],
        )


if __name__ == "__main__":
    unittest.main()
