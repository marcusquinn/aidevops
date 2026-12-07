"""Tests for Wave 11 lock sweep and batch/reconstructible/reclaim retirement proof (GH#42054)."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from uuid import UUID, uuid4, uuid5

from worker_lifecycle.retirement_locks import sweep_retirement_locks
from worker_lifecycle.retirement_proof import verify_retirement
from worker_lifecycle.retirement_proof_batch import verify_retirement_batch
from worker_lifecycle.storage import LifecycleRegistry, StoreConflict


class TestWave11ProofAndLocks(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="aidevops-wave11-")).resolve()
        self.store = LifecycleRegistry.initialize(self.root / "state")

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def _touch_lock(self, key: str) -> Path:
        lock = self.store.directory / f"retirement-{key}.lock"
        lock.write_bytes(b"")
        lock.chmod(0o600)
        return lock

    def test_lock_sweep_reaps_absence_legacy_and_archived_terminal_locks(self) -> None:
        abs_gen = str(uuid4())
        legacy_op = str(uuid4())
        archived_gen = str(uuid4())
        unknown_gen = str(uuid4())
        with self.store.connection(write=True) as conn:
            self.store._event(
                conn,
                str(uuid5(UUID(abs_gen), "retirement-absence-reconciled")),
                {"type": "worktree-absence-reconciled", "generation_id": abs_gen},
            )
            self.store._event(
                conn,
                str(uuid5(UUID(legacy_op), "legacy-retired")),
                {"type": "reconstructible-worktree-retired", "source": str(self.root / "gone")},
            )
            conn.execute(
                "CREATE TABLE IF NOT EXISTS archived_event_ids ("
                "event_id TEXT PRIMARY KEY, archive_file TEXT NOT NULL, recorded_at TEXT NOT NULL)"
            )
            conn.execute(
                "INSERT INTO archived_event_ids(event_id, archive_file, recorded_at) VALUES (?,?,?)",
                (str(uuid5(UUID(archived_gen), "retirement-retired")), "events-archive-1.json", "2026-01-01T00:00:00Z"),
            )
        locks = {k: self._touch_lock(k) for k in (abs_gen, legacy_op, archived_gen, unknown_gen)}
        with self.store.connection() as conn:
            counts = sweep_retirement_locks(self.store, conn)
        self.assertEqual(counts, {"removed": 3, "refused": 0})
        self.assertFalse(locks[abs_gen].exists())
        self.assertFalse(locks[legacy_op].exists())
        self.assertFalse(locks[archived_gen].exists())
        self.assertTrue(locks[unknown_gen].exists())

    def test_verify_reconstructible_and_reclaim_single_and_batch(self) -> None:
        gone_recon = self.root / "wt-recon"
        gone_reclaim = self.root / "wt-reclaim"
        gone_tampered = self.root / "wt-tampered"
        live_wt = self.root / "wt-live"
        live_wt.mkdir()

        archive_ok = self.root / "arch-ok"
        archive_ok.mkdir()
        ok_bytes = json.dumps({"repo": "example/repo", "source_worktree": str(gone_reclaim)}).encode()
        (archive_ok / "manifest.json").write_bytes(ok_bytes)
        ok_sha = hashlib.sha256(ok_bytes).hexdigest()

        archive_bad = self.root / "arch-bad"
        archive_bad.mkdir()
        (archive_bad / "manifest.json").write_bytes(b'{"tampered":true}')

        with self.store.connection(write=True) as conn:
            ev_open = str(uuid4())
            self.store._event(conn, ev_open, {
                "type": "open-admission",
                "generation_id": str(uuid4()),
                "path": str(gone_recon),
            })
            conn.execute("UPDATE events SET recorded_at=? WHERE event_id=?", ("2026-12-01T00:00:00Z", ev_open))
            ev_recon = str(uuid4())
            self.store._event(conn, ev_recon, {
                "type": "reconstructible-worktree-retired",
                "source": str(gone_recon),
                "repo": "example/repo",
                "branch": "refs/heads/feature/demo",
            })
            conn.execute("UPDATE events SET recorded_at=? WHERE event_id=?", ("2026-12-01T02:00:00Z", ev_recon))
            ev_reclaim = str(uuid4())
            self.store._event(conn, ev_reclaim, {
                "type": "reclaim-removed",
                "path": str(gone_reclaim),
                "repository": "example/repo",
                "archive": {"path": str(archive_ok), "manifest_sha256": ok_sha},
            })
            conn.execute("UPDATE events SET recorded_at=? WHERE event_id=?", ("2026-12-01T03:00:00Z", ev_reclaim))
            ev_tampered = str(uuid4())
            self.store._event(conn, ev_tampered, {
                "type": "reclaim-removed",
                "path": str(gone_tampered),
                "repository": "example/repo",
                "archive": {"path": str(archive_bad), "manifest_sha256": ok_sha},
            })
            conn.execute("UPDATE events SET recorded_at=? WHERE event_id=?", ("2026-12-01T03:00:00Z", ev_tampered))

        proof = verify_retirement(
            self.store, gone_recon, "example/repo", "feature/demo", "2026-12-01T01:00:00Z",
        )
        self.assertEqual(proof["status"], "retirement-verified")
        self.assertFalse(proof["cleanup_authorized"])

        with self.assertRaises(StoreConflict):
            verify_retirement(
                self.store, gone_recon, "example/repo", "feature/wrong", "2026-12-01T01:00:00Z",
            )
        with self.assertRaises(StoreConflict):
            verify_retirement(
                self.store, gone_recon, "example/repo", "feature/demo", "2025-01-01T00:00:00Z",
            )
        with self.assertRaises(StoreConflict):
            verify_retirement(
                self.store, gone_tampered, "example/repo", "feature/tampered", "2026-12-01T01:00:00Z",
            )

        batch_tsv = "\n".join([
            f"/r/1.json\t{gone_recon}\texample/repo\tfeature/demo\t2026-12-01T01:00:00Z",
            f"/r/2.json\t{gone_reclaim}\texample/repo\tfeature/reclaim\t2026-12-01T01:00:00Z",
            f"/r/3.json\t{gone_tampered}\texample/repo\tfeature/tampered\t2026-12-01T01:00:00Z",
            f"/r/4.json\t{live_wt}\texample/repo\tfeature/live\t2026-12-01T01:00:00Z",
        ])
        batch = verify_retirement_batch(self.store, batch_tsv)
        self.assertEqual(batch["status"], "ok")
        self.assertEqual(batch["checked"], 4)
        self.assertEqual(batch["verified"], ["/r/1.json", "/r/2.json"])
        self.assertFalse(batch["cleanup_authorized"])


if __name__ == "__main__":
    unittest.main()
