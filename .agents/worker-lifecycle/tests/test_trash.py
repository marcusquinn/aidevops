"""Verify crash-window grace protection using disposable directories."""

import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from worker_lifecycle import trash


class TrashGrace(unittest.TestCase):
    def test_old_source_cannot_be_reaped_between_rename_and_stamp(self):
        with tempfile.TemporaryDirectory(prefix="lifecycle-trash-") as directory:
            base = Path(directory).resolve()
            source = base / "tree"
            source.mkdir()
            old = time.time() - 3 * 86400
            os.utime(source, (old, old))
            entry = trash.trash_entry(source, "fixture")

            def interrupted_stamp(*arguments):
                # The producer has published the renamed tree, but has not
                # stamped it. Exercise an overlapping reaper, then a crash.
                self.assertEqual(trash.reap(base)["deferred_grace"], 1)
                raise OSError("fixture crash before stamp")

            with patch.object(trash, "_stamp", side_effect=interrupted_stamp):
                with self.assertRaisesRegex(OSError, "fixture crash"):
                    trash.move_to_trash(source, "fixture")
            self.assertTrue(entry.exists())
            self.assertEqual(trash.reap(base)["deferred_grace"], 1)
            self.assertEqual(trash.reap(base, grace_seconds=0)["reaped"], 1)


if __name__ == "__main__":
    unittest.main()
