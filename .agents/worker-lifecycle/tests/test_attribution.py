"""Removal attribution report over a fixture journal, read-only."""

from datetime import datetime, timezone
from pathlib import Path
import tempfile
import unittest
from uuid import uuid4

from worker_lifecycle.attribution import attribution_report, render_text
from worker_lifecycle.storage import LifecycleRegistry


class AttributionContract(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name).resolve() / "state"
        self.store = LifecycleRegistry.initialize(self.state)

    def add(self, payload):
        with self.store.connection(write=True) as connection:
            LifecycleRegistry._event(connection, str(uuid4()), payload)

    def test_attributes_each_remover_and_lists_unattributed(self):
        generation = str(uuid4())
        with self.store.connection(write=True) as connection:
            connection.execute("INSERT INTO generations VALUES (?,?)", (generation, "/w/registry"))
        self.add({"type": "worktree-retired", "generation_id": generation})
        self.add({"type": "reclaim-removed", "path": "/w/reclaim"})
        self.add({"type": "reconstructible-worktree-retired", "source": "/w/legacy"})
        for path in ("/w/registry", "/w/reclaim", "/w/legacy", "/w/manual"):
            self.add({"type": "worktree-absence-reconciled", "path": path, "outcome": "source-disappeared"})
        report = attribution_report(self.state, "2000-01-01T00:00:00Z")
        removed = {item["path"]: item["removed_by"] for item in report["absences"]}
        self.assertEqual(removed, {"/w/registry": "registry", "/w/reclaim": "reclaim",
                                   "/w/legacy": "legacy", "/w/manual": None})
        self.assertEqual([item["path"] for item in report["unattributed"]], ["/w/manual"])
        today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        counts = {(i["day"], i["remover"]): i["count"] for i in report["daily"]}
        self.assertEqual(counts[(today, "reclaim")], 1)
        self.assertIn("UNATTRIBUTED", render_text(report))

    def test_removal_after_absence_does_not_attribute(self):
        self.add({"type": "worktree-absence-reconciled", "path": "/w/late"})
        self.add({"type": "reclaim-removed", "path": "/w/late"})
        report = attribution_report(self.state, "2000-01-01T00:00:00Z")
        self.assertEqual(len(report["unattributed"]), 1)

    def test_restore_proof_only_explains_its_own_absence(self):
        generation = str(uuid4())
        proof = {"generation_id": generation, "operation": uuid4().hex,
                 "removed_at": "2026-12-11T02:00:00.000+00:00"}
        event = {"type": "worktree-absence-reconciled", "path": "/w/.restore-test/worktree",
                 "outcome": "creation-unconfirmed", "generation_id": generation}
        self.add(dict(event, restore_proof=proof))
        self.add(dict(event, generation_id=str(uuid4()), restore_proof=proof))
        self.add(dict(event, generation_id=str(uuid4())))
        report = attribution_report(self.state, "2000-01-01T00:00:00Z")
        self.assertEqual([r["removed_by"] for r in report["absences"]], ["restore-proof", None, None])
        self.assertEqual(report["absences"][0]["removed_at"], proof["removed_at"])
        self.assertEqual(len(report["unattributed"]), 2)
        self.assertEqual(report["daily"], [])

    def test_path_history_and_read_only_while_writer_holds_lock(self):
        self.add({"type": "reclaim-removed", "path": "/w/one"})
        self.add({"type": "reclaim-removed", "path": "/w/two"})
        with self.store.connection(write=True):  # a cleanup pass holding the write lock
            report = attribution_report(self.state, None, "/w/one")
        self.assertEqual([item["type"] for item in report["history"]], ["reclaim-removed"])

    def test_invalid_since_and_missing_registry_are_refused(self):
        with self.assertRaises(ValueError):
            attribution_report(self.state, "not-a-date")
        with self.assertRaises(ValueError):
            attribution_report(Path(self.tmp.name) / "absent")


if __name__ == "__main__":
    unittest.main()
