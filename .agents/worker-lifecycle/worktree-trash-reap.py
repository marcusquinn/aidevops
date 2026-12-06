"""Reclaim-trash reaper entry point without modifying PYTHONPATH (GH#41612)."""

from worker_lifecycle.reclaim.trash import main


if __name__ == "__main__":
    raise SystemExit(main())
