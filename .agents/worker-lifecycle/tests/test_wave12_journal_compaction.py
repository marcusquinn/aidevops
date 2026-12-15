"""Regression tests for Wave 12 absence-reconciled and reconstructible-removing compaction."""

from __future__ import annotations

from pathlib import Path
import tempfile
import unittest
from uuid import UUID, uuid4, uuid5

from worker_lifecycle.absence import reconcile_absence
from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.retirement import _event_id
from worker_lifecycle.retirement_fence import require_not_removing
from worker_lifecycle.storage import LifecycleRegistry, StoreConflict, encode


class TestWave12JournalCompaction(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.store = LifecycleRegistry.initialize(self.root / "state")

    def _insert_old_events(self, rows: list[tuple[str, dict]]) -> None:
        with self.store.connection(write=True, maintenance=False) as connection:
            connection.executemany(
                "INSERT INTO events(event_id,payload,recorded_at) VALUES (?,?,?)",
                [(eid, encode(payload), "2000-01-01T00:00:00Z") for eid, payload in rows],
            )

    def test_absence_generation_compacts_and_preserves_replay_and_history(self) -> None:
        gen = str(uuid4())
        source = self.root / "wt-absent"
        source_str = str(source)
        with self.store.connection(write=True, maintenance=False) as connection:
            connection.execute("INSERT INTO generations VALUES (?,?)", (gen, source_str))
        self._insert_old_events([
            (str(uuid5(UUID(gen), "enroll")), {"type": "open-admission", "generation_id": gen, "path": source_str}),
            (str(uuid5(UUID(gen), "created-worktree")), {
                "type": "created-worktree", "generation_id": gen, "creator_run_id": str(uuid4()), "path": source_str,
            }),
            (_event_id(gen, "absence-reconciled"), {
                "type": "worktree-absence-reconciled",
                "status": "source-absent-reconciled",
                "generation_id": gen,
                "path": source_str,
                "outcome": "source-disappeared",
                "preservation": "unverified",
                "registered_runs": [],
                "cleanup_authorized": False,
            }),
        ])

        preview = self.store.compact(apply=False)
        self.assertEqual(preview["eligible_events"], 3)
        applied = self.store.compact(apply=True)
        self.assertEqual(applied["archived_events"], 3)
        self.assertEqual(self.store.summary()["events"], 0)

        # Replay returns exact archived receipt and rejects mismatched path.
        replayed = reconcile_absence(self.store, source, gen)
        self.assertEqual(replayed["status"], "source-absent-reconciled")
        self.assertEqual(replayed["path"], source_str)
        with self.assertRaisesRegex(StoreConflict, "absence-path-changed"):
            reconcile_absence(self.store, self.root / "other-path", gen)

        # Enrollment history still classifies the archived generation as modern.
        self.assertTrue(GenerationEnrollment(self.store)._has_enrollment_history(source))
        with self.store.connection() as connection:
            generation_row = connection.execute(
                "SELECT generation_id, path FROM generations WHERE generation_id=?",
                (gen,),
            ).fetchone()
        self.assertIsNotNone(generation_row)
        self.assertEqual(generation_row["path"], source_str)

        # Tampering/removing archive fails closed on replay.
        archive_path = self.root / "state" / str(applied["archive"])
        archive_path.unlink()
        with self.assertRaisesRegex(StoreConflict, "archived-absence-evidence-unavailable"):
            reconcile_absence(self.store, source, gen)

    def test_reconstructible_removing_compacts_only_after_retired(self) -> None:
        done_src = str(self.root / "wt-rec-done")
        inflight_src = str(self.root / "wt-rec-inflight")
        self._insert_old_events([
            (str(uuid4()), {"type": "reconstructible-worktree-removing", "plan": {"source": done_src}}),
            (str(uuid4()), {"type": "reconstructible-worktree-retired", "source": done_src, "branch_preserved": True}),
            (str(uuid4()), {"type": "reconstructible-worktree-removing", "plan": {"source": inflight_src}}),
        ])

        applied = self.store.compact(apply=True)
        self.assertEqual(applied["archived_events"], 1)
        self.assertEqual(self.store.summary()["events"], 2)

        with self.store.connection() as connection:
            require_not_removing(connection, done_src)
            with self.assertRaisesRegex(StoreConflict, "generation-retirement-reserved"):
                require_not_removing(connection, inflight_src)


if __name__ == "__main__":
    unittest.main()
