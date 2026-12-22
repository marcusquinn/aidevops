#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""GH#43565: restore-slot owner-prune cases with the production idle and admission triggers."""

from contextlib import closing
import json
import os
import sqlite3


class OwnerPruneCases:
    def _registration(self, slot):
        with closing(sqlite3.connect(self.env['WORKTREE_REGISTRY_DB'])) as connection:
            row = connection.execute('SELECT record FROM worktree_managed_lifetimes WHERE path = ?',
                                     (str(slot / 'worktree'),)).fetchone()
        # macOS/legacy-guards backends register in worktree_creation_backends instead.
        return json.loads(row[0]) if row else None

    def _install_production_triggers(self, slot):
        """Install managed-only triggers; returns False on the legacy backend."""
        if self._registration(slot) is None:
            return False
        import worktree_lifetime_idle
        import worktree_lifetime_owner
        with closing(sqlite3.connect(self.env['WORKTREE_REGISTRY_DB'])) as connection:
            worktree_lifetime_idle.initialize(connection)
            worktree_lifetime_owner.initialize_admission(connection)
            connection.commit()
        return True

    def _delete_owner(self, slot, *updates):
        with closing(sqlite3.connect(self.env['WORKTREE_REGISTRY_DB'])) as connection:
            for sql, args in updates:
                connection.execute(sql, args)
            connection.execute('DELETE FROM worktree_owners WHERE worktree_path = ?',
                               (str(slot / 'worktree'),))
            connection.commit()

    def test_restore_slot_sweep_reclaims_pruned_owner_under_production_triggers(self):
        """GH#43483/GH#43565: pruning the owner row under production triggers is not a transfer."""
        archive, journal, slot = self._sealed_slot_for_owner_cases('pruned-owner')
        managed = self._install_production_triggers(slot)
        sealed = self._registration(slot)
        self._delete_owner(slot)

        def admissions():
            with closing(sqlite3.connect(self.root / 'lifecycle' / 'registry.sqlite3')) as connection:
                return connection.execute('SELECT path FROM generation_admissions WHERE path = ?',
                                          (str(slot / 'worktree'),)).fetchall()

        if managed:
            current = self._registration(slot)
            self.assertNotEqual(current['ownership_epoch'], sealed.get('ownership_epoch'))
            self.assertEqual({**current, 'ownership_epoch': None}, {**sealed, 'ownership_epoch': None})
            self.assertEqual(len(admissions()), 1)
        swept = self.helper('sweep-restore-slots', '--apply', '--output-root', self.archives)
        self.assertEqual(swept.stdout.decode(), f'removed\t{slot}\n')
        self.assertFalse(os.path.lexists(slot))
        self.assertEqual(json.loads(journal.read_text())['canonical_restore']['state'], 'cleaned')
        if managed:
            self.assertEqual(admissions(), [])
        self.assertNotIn(os.fsencode(slot), self.git(self.repo, 'worktree', 'list', '--porcelain'))
        self.producer('verify', archive)

    def _assert_retained_after_prune(self, label, *updates, managed_only=False):
        _archive, journal, slot = self._sealed_slot_for_owner_cases(label)
        managed = self._install_production_triggers(slot)
        if managed_only and not managed:
            self.skipTest('managed lifetime registration unavailable on the legacy backend')
        self._delete_owner(slot, *updates)
        before = journal.read_bytes()
        retained = self.producer('sweep-restore-slots', self.archives, 'apply', check=False)
        self.assertNotEqual(retained.returncode, 0)
        self.assertIn(b'retained:restore-proof:registration-changed', retained.stderr)
        self.assertTrue((slot / 'worktree').is_dir())
        self.assertEqual(journal.read_bytes(), before)

    def test_restore_slot_sweep_retains_reclaimed_then_pruned_slot(self):
        """GH#43565: a slot re-claimed by another process still refuses after its owner is pruned."""
        self._assert_retained_after_prune('reclaimed-pruned', (
            'UPDATE worktree_owners SET owner_pid = owner_pid + 100000, owner_session = ? '
            'WHERE worktree_path LIKE ?', ('other-session', '%/.restore-%/worktree')), managed_only=True)

    def test_restore_slot_sweep_retains_pruned_slot_with_changed_generation(self):
        """GH#43565: any registration change besides ownership_epoch still refuses."""
        self._assert_retained_after_prune('generation-changed', (
            "UPDATE worktree_managed_lifetimes SET record = json_set(record, '$.generation', 'changed') "
            "WHERE path LIKE ?", ('%/.restore-%/worktree',)), managed_only=True)
