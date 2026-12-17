# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pressure-aware oldest-first reaping of grace-held trash (GH#42975)."""

from __future__ import annotations

import os
from pathlib import Path
import tempfile
import time
import unittest

from worker_lifecycle import trash
from worker_lifecycle.trash_pressure import PressurePolicy


def _entry(root: Path, name: str, age_seconds: int) -> Path:
    entry = root / name
    entry.mkdir()
    (entry / "payload").write_text("x")
    stamp = time.time() - age_seconds
    os.utime(entry, (stamp, stamp))
    time.sleep(0.02)  # distinct ctimes: age is the later of mtime and ctime
    return entry


class PressureReapTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = trash.trash_root(self.base)
        self.root.mkdir()

    def _probe(self, pressured_until_remaining: int):
        def probe():
            remaining = len(list(self.root.iterdir()))
            return remaining > pressured_until_remaining, f"remaining={remaining}"
        return probe

    def test_oldest_first_until_headroom_returns(self) -> None:
        # ctime is "now" after utime, so use a zero floor to exercise ordering.
        old = _entry(self.root, "old", 3000)
        mid = _entry(self.root, "mid", 2000)
        new = _entry(self.root, "new", 1000)
        receipt = trash.reap(self.base, grace_seconds=172800,
                             pressure=PressurePolicy(self._probe(2), 0))
        self.assertEqual(receipt["reaped"], 1)
        self.assertFalse(old.exists())
        self.assertTrue(mid.exists() and new.exists())
        self.assertEqual(receipt["deferred_grace"], 2)

    def test_floor_and_guards_are_kept(self) -> None:
        young = _entry(self.root, "young", 10)
        guarded = _entry(self.root, "guarded", 10)
        trash.pending_retirement(guarded).write_text("")
        receipt = trash.reap(self.base, grace_seconds=172800,
                             pressure=PressurePolicy(self._probe(0), 3600))
        self.assertEqual(receipt["reaped"], 0)
        self.assertTrue(young.exists() and guarded.exists())

    def test_critical_floor_only_when_admission_blocked(self) -> None:
        # GH#43165: ctime is now, so critical floor 0 reaps only when blocked.
        def probe_for(blocked: int):
            def probe():
                remaining = len(list(self.root.iterdir()))
                return remaining > 0, f"remaining={remaining} admission_blocked={blocked}"
            return probe
        kept = _entry(self.root, "kept", 2000)
        os.utime(kept, (time.time() - 2000,) * 2)
        receipt = trash.reap(self.base, grace_seconds=172800,
                             pressure=PressurePolicy(probe_for(0), 3600, 0))
        self.assertEqual(receipt["reaped"], 0)
        self.assertTrue(kept.exists())
        receipt = trash.reap(self.base, grace_seconds=172800,
                             pressure=PressurePolicy(probe_for(1), 3600, 0))
        self.assertEqual(receipt["reaped"], 1)

    def test_no_probe_or_unmeasured_keeps_grace(self) -> None:
        kept = _entry(self.root, "kept", 10)
        trash.reap(self.base, grace_seconds=172800)
        trash.reap(self.base, grace_seconds=172800,
                   pressure=PressurePolicy(lambda: (None, "unmeasured"), 0))
        self.assertTrue(kept.exists())


if __name__ == "__main__":
    unittest.main()
