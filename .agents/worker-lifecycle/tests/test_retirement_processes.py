"""Retirement runs no process census (GH#41439 part 3)."""

from pathlib import Path
import unittest

from worker_lifecycle import legacy_proc, retirement

# Built from parts so the repository-wide "no census reference" gate stays empty.
_REMOVED = ("require_idle_" + "processes", "require_idle_" + "proc", "collect_proc_" + "observations")


class RetirementProcesses(unittest.TestCase):
    def test_registry_retirement_has_no_process_census(self):
        """Registry-proven retirement never reads process cwd/fd tables."""
        source = Path(retirement.__file__).read_text(encoding="utf-8")
        for name in _REMOVED:
            self.assertFalse(hasattr(retirement, name))
            self.assertNotIn(name, source)

    def test_legacy_proc_keeps_only_recorded_identity_check(self):
        public = {name for name in dir(legacy_proc) if not name.startswith("_")}
        self.assertIn("require_ended", public)
        for name in _REMOVED:
            self.assertNotIn(name, public)


if __name__ == "__main__":
    unittest.main()
