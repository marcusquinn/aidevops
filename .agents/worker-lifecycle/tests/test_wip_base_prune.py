"""wip-base pin pruning keeps anything still referenced and fails closed (GH#42539)."""

import contextlib
import io
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
sys.path.insert(0, str(SCRIPTS))

import worktree_wip_base_prune as pruner  # noqa: E402

PREFIX = pruner.PREFIX


class WipBasePrune(unittest.TestCase):
    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.top = Path(holder.name)
        self.repo = self.top / "repo"
        self.root = self.top / "archives"
        self.state = self.top / "state"
        for directory in (self.repo, self.root, self.state):
            directory.mkdir()
        self.git("init", "-q")
        self.commits = [self.commit(name) for name in ("a", "b", "c", "d")]
        self.database = sqlite3.connect(self.state / "registry.sqlite3")
        self.database.execute("CREATE TABLE events (payload TEXT NOT NULL)")

    def git(self, *arguments):
        binary = shutil.which("git")
        if binary is None:
            self.fail("git unavailable")
        done = subprocess.run(  # nosec B603 -- resolved Git, test-owned argv, no shell
            [binary, "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
             "-c", "commit.gpgsign=false", *arguments],
            capture_output=True, text=True, check=True)
        return done.stdout.strip()

    def commit(self, name):
        self.git("commit", "-q", "--allow-empty", "-m", name)
        return self.git("rev-parse", "HEAD")

    def pin(self, name, oid):
        self.git("update-ref", PREFIX + name, oid)

    def event(self, payload):
        self.database.execute("INSERT INTO events VALUES (?)", (json.dumps(payload),))
        self.database.commit()

    def archive(self, base):
        directory = self.root / "o" / "1" / "stamp"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "manifest.json").write_text(json.dumps({"base_sha": base}))

    def refs(self):
        return set(self.git("for-each-ref", "--format=%(refname)", PREFIX).splitlines())

    def run_prune(self, mode):
        with contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            code = pruner.prune(self.repo, self.root, self.state, mode)
        return code, out.getvalue()

    def test_archive_open_plan_and_expired(self):
        self.pin("kept-archive", self.commits[0])
        self.archive(self.commits[0])
        self.pin("kept-open", self.commits[1])
        self.event({"type": "wip-preserved", "generation_id": "g1",
                    "base_ref": PREFIX + "kept-open"})
        self.pin("expired", self.commits[2])
        self.pin("retired", self.commits[3])
        self.event({"type": "wip-preserved", "generation_id": "g2",
                    "base_ref": PREFIX + "retired"})
        self.event({"type": "worktree-retired", "generation_id": "g2"})

        code, output = self.run_prune("dry-run")
        self.assertEqual(code, 0)
        self.assertIn("would-delete\t" + PREFIX + "expired", output)
        self.assertEqual(len(self.refs()), 4)

        code, _ = self.run_prune("apply")
        self.assertEqual(code, 0)
        self.assertEqual(self.refs(), {PREFIX + "kept-archive", PREFIX + "kept-open"})

    def test_unreadable_state_deletes_nothing(self):
        self.pin("expired", self.commits[0])
        (self.state / "registry.sqlite3").write_bytes(b"not a database")
        code, _ = self.run_prune("apply")
        self.assertEqual(code, 1)
        self.assertEqual(self.refs(), {PREFIX + "expired"})
        self.root.rmdir()
        (self.state / "registry.sqlite3").unlink()
        code, _ = self.run_prune("apply")
        self.assertEqual(code, 1)
        self.assertEqual(self.refs(), {PREFIX + "expired"})


if __name__ == "__main__":
    unittest.main()
