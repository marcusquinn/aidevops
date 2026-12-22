#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
import importlib.util
import sqlite3
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

scripts = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(scripts))
spec = importlib.util.spec_from_file_location('registry_owner', scripts / 'shared-worktree-registry-owner.py')
owner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner)


class CodexOwnershipTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.execute('''CREATE TABLE worktree_owners (
            worktree_path TEXT PRIMARY KEY, branch TEXT, owner_pid INTEGER,
            owner_session TEXT, owner_batch TEXT, task_id TEXT, owner_comm TEXT,
            owner_process_start TEXT, owner_dead_seen_at TEXT)''')

    def seed(self, session, start='start', comm='codex'):
        self.db.execute('INSERT INTO worktree_owners VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
                        ('/fixture', 'old', 123, session, '', '', comm, start, ''))

    def claim(self, session, pid=123, start='start', trusted='2'):
        args = ['', '/fixture', 'new', str(pid), session, '', '', 'codex', start, trusted]
        with patch.object(owner.os, 'kill'):
            return owner.claim(self.db, args)

    def current(self):
        return self.db.execute('SELECT owner_pid, owner_session, branch FROM worktree_owners').fetchone()

    def test_new_codex_owner_requires_session(self):
        self.assertNotEqual(self.claim('', trusted='0'), '123|')
        self.assertIsNone(self.current())

    def test_register_codex_owner_requires_session(self):
        args = ['', '/fixture', 'new', '123', '', '', '', 'codex', 'start', '0']
        self.assertEqual(owner.write_owner(self.db, 'register', args), (False, ''))
        self.assertIsNone(self.current())

    def test_same_process_different_threads_cannot_claim(self):
        self.seed('thread-a')
        self.assertNotEqual(self.claim('thread-b'), '123|thread-b')
        self.assertEqual(self.current(), (123, 'thread-a', 'old'))

    def test_matching_thread_can_claim(self):
        self.seed('thread-a')
        self.assertEqual(self.claim('thread-a'), '123|thread-a')
        self.assertEqual(self.current(), (123, 'thread-a', 'new'))

    def test_unscoped_codex_owner_cannot_be_adopted(self):
        self.seed('')
        self.assertNotEqual(self.claim('thread-a'), '123|thread-a')
        self.assertEqual(self.current(), (123, '', 'old'))
        self.assertNotEqual(self.claim('', trusted='0'), '123|')
        self.assertEqual(self.current(), (123, '', 'old'))

    def test_reused_pid_with_new_generation_can_be_claimed(self):
        self.seed('', start='old-start')
        self.assertEqual(self.claim('thread-a', start='new-start'), '123|thread-a')

    def test_same_thread_survives_wrapper_pid_change(self):
        self.seed('thread-a')
        self.assertEqual(self.claim('thread-a', pid=124), '124|thread-a')
        self.assertEqual(self.current(), (124, 'thread-a', 'new'))


if __name__ == '__main__':
    unittest.main()
