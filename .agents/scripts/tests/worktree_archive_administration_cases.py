#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Administration validation cases using the archive lifecycle test suite."""

import hashlib
import json
from pathlib import Path
import re
import tempfile

from worktree_archive_administration import administration_files


CODEX_CONFIG = b'[codex]\n\tlocalEnvironmentConfigPath = /fixture/environment.toml\n'


class AdministrationCases:
    def test_codex_archive_identity_is_preserved_without_rebinding(self):
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        config = admin / 'codex-archive.config'
        content = b'[codex]\n\tarchiveid = fixture-identity\n'
        config.write_bytes(content)
        (self.work / 'mixed.txt').write_bytes(b'preserved codex identity change\n')
        archive = self.archive()
        manifest_bytes = (archive / 'manifest.json').read_bytes()
        manifest = json.loads(manifest_bytes)
        self.assertEqual(manifest['source_fingerprint']['codex_archive_config_sha256'],
                         hashlib.sha256(content).hexdigest())
        self.assertNotIn(b'fixture-identity', manifest_bytes)
        self.helper('verify', archive)
        self.helper('source-matches', archive, self.work)
        artifact = archive / 'codex-archive-config-v1'
        self.assertEqual(artifact.read_bytes(), content)
        self.assertEqual(artifact.stat().st_mode & 0o777, 0o600)
        target = self.root / 'archive-id-restore'
        self.helper('restore', archive, '--target', target)
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertFalse((restored_admin / 'codex-archive.config').exists())
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'preserved codex identity change\n')
        proof, record = self.canonical_proof(archive)
        proof.check()
        self.assertEqual(record['canonical_restore']['state'], 'cleaned')
        config.write_bytes(content + b'\n')
        self.assertNotEqual(self.helper('source-matches', archive, self.work, check=False).returncode, 0)
        config.unlink()
        clean = self.archive()
        config.write_bytes(content)
        self.assertNotEqual(self.helper('source-matches', clean, self.work, check=False).returncode, 0)
        config.unlink()
        config.symlink_to(admin / 'HEAD')
        with self.assertRaisesRegex(ValueError, 'git_admin:symlink:codex-archive.config'):
            administration_files(admin, admin, True)

    def test_codex_archive_identity_fails_closed_on_unsafe_inputs(self):
        from worktree_archive_codex_identity import classify, verify
        from worktree_archive_fingerprint import git_snapshot
        from worktree_archive_index import git_index_state

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        config = admin / 'codex-archive.config'
        for data in (b'', b'[codex]\n\tother = x\n',
                     b'[codex]\n\tarchiveid = x\n[include]\n\tpath = /x\n',
                     b'x' * (1024 * 1024 + 1)):
            with self.subTest(data_length=len(data)):
                config.write_bytes(data)
                with self.assertRaisesRegex(ValueError, r'git_admin:(requires_preservation|readiness_too_large):codex-archive\.config'):
                    git_index_state(self.work)
                with self.assertRaisesRegex(ValueError, r'git_admin:(requires_preservation|readiness_too_large):codex-archive\.config'):
                    git_snapshot(self.work)
        config.write_bytes(b'[codex]\n\tarchiveid = fixture\n')
        archive = self.archive()
        manifest = json.loads((archive / 'manifest.json').read_text())
        artifact = archive / 'codex-archive-config-v1'
        artifact.write_bytes(b'[codex]\n\tarchiveid = changed\n')
        with self.assertRaisesRegex(ValueError, 'git_admin:codex_identity_artifact_mismatch'):
            verify(archive, manifest)
        artifact.unlink()
        with self.assertRaisesRegex(ValueError, 'git_admin:missing_codex_identity_artifact'):
            verify(archive, manifest)
        config.unlink()
        clean = self.archive()
        clean_manifest = json.loads((clean / 'manifest.json').read_text())
        (clean / 'codex-archive-config-v1').write_bytes(b'[codex]\n\tarchiveid = unexpected\n')
        with self.assertRaisesRegex(ValueError, 'git_admin:unexpected_codex_identity_artifact'):
            verify(clean, clean_manifest)
        config.symlink_to(admin / 'HEAD')
        with self.assertRaisesRegex(ValueError, 'git_admin:requires_preservation:codex-archive.config'):
            classify(self.work, admin)
        config.unlink()
        self.start_conflicted_merge()
        config.write_bytes(b'[codex]\n\tarchiveid = fixture\n')
        with self.assertRaisesRegex(ValueError, r'^git_admin:requires_preservation:codex-archive\.config$'):
            git_snapshot(self.work)

    def test_codex_identity_preserved_in_git_admin_but_not_restored(self):
        from unittest.mock import patch
        from worktree_archive_administration import administration
        from worktree_archive_snapshot import restore_administration

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        content = b'[codex]\n\tarchiveid = fixture-identity\n'
        (admin / 'codex-archive.config').write_bytes(content)
        state = administration(self.work)
        self.assertEqual(bytes.fromhex(state['files']['codex-archive.config']), content)
        archive = self.root / 'admin-artifact'
        archive.mkdir()
        (archive / 'git-admin.json').write_text(json.dumps(state))
        target = self.root / 'restore-fixture'
        target.mkdir()
        restored_admin = target / '.git'
        restored_admin.mkdir()

        def fake_git(_root, *args, **_kwargs):
            if args[:2] == ('rev-parse', '--absolute-git-dir'):
                return (str(restored_admin) + '\n').encode()
            return b''

        with patch('worktree_archive_snapshot.git', side_effect=fake_git):
            restore_administration(target, archive, preserved=True)
        self.assertFalse((restored_admin / 'codex-archive.config').exists())
        self.assertTrue((restored_admin / 'index').is_file())

    def test_git_administration_git_only_refuses_nonempty_worktree_config(self):
        from worktree_archive_index import git_index_state

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        config = admin / 'config.worktree'
        self.git(self.repo, 'config', 'extensions.worktreeConfig', 'true')
        config.write_bytes(b'')
        (admin / 'codex-thread.json').write_text('fixture runtime record\n')
        archive = self.archive()
        reason = 'git_admin:requires_preservation:config.worktree'
        # GH#36883: only an all-runtime-local key set is supported; unknown,
        # mixed and comment-only configuration stay refused.
        for content in (b'[fixture]\n\tvalue = private\n', b'# private comment only\n',
                        CODEX_CONFIG + b'[fixture]\n\tvalue = private\n'):
            with self.subTest(content=content):
                config.write_bytes(content)
                with self.assertRaisesRegex(ValueError, f'^{re.escape(reason)}$'):
                    git_index_state(self.work)
                result = self.helper('archive', self.work, '--repo', 'fixture/repo',
                                     '--issue', '99', '--reason', 'failed-worker',
                                     '--base-branch', 'develop', '--output-root', self.archives,
                                     check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(reason.encode(), result.stderr)
                # A config added after capture cannot authorize source retirement.
                self.assertNotEqual(self.helper('source-matches', archive, self.work,
                                                check=False).returncode, 0)
                self.assertTrue(self.work.is_dir())
                self.assertEqual(config.read_bytes(), content)
        config.unlink()
        # A symlinked config is refused (by Git itself or git_admin:symlink).
        config.symlink_to(admin / 'HEAD')
        self.assertNotEqual(self.helper('archive', self.work, '--repo', 'fixture/repo',
                                        '--issue', '99', '--reason', 'failed-worker',
                                        '--base-branch', 'develop', '--output-root', self.archives,
                                        check=False).returncode, 0)
        self.assertTrue(config.is_symlink())
        config.unlink()
        self.archive()  # A runtime marker without private config remains supported.

    def test_runtime_local_worktree_config_is_preserved_not_restored(self):
        from worktree_archive_runtime_config import NAME

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        config = admin / 'config.worktree'
        self.git(self.repo, 'config', 'extensions.worktreeConfig', 'true')
        config.write_bytes(CODEX_CONFIG)
        (self.work / 'mixed.txt').write_bytes(b'preserved working change\n')
        archive = self.archive()
        manifest = json.loads((archive / 'manifest.json').read_text())
        saved = manifest['source_fingerprint']
        self.assertEqual(saved['config_worktree_keys'], ['codex.localenvironmentconfigpath'])
        self.assertNotIn(b'/fixture/environment.toml', (archive / 'manifest.json').read_bytes())
        self.assertEqual((archive / NAME).read_bytes(), CODEX_CONFIG)
        self.assertEqual((archive / NAME).stat().st_mode & 0o777, 0o600)
        self.helper('verify', archive)
        self.helper('source-matches', archive, self.work)
        target = self.root / 'runtime-config-restore'
        restored = self.helper('restore', archive, '--target', target)
        self.assertIn(b'codex.localenvironmentconfigpath', restored.stderr)
        self.assertNotIn(b'/fixture/environment.toml', restored.stderr)
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertFalse((restored_admin / 'config.worktree').exists())
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'preserved working change\n')
        proof, record = self.canonical_proof(archive)
        proof.check()
        self.assertEqual(record['canonical_restore']['state'], 'cleaned')
        self.assertEqual(record['canonical_restore']['omitted_runtime_config'],
                         ['codex.localenvironmentconfigpath'])
        self.assertEqual(config.read_bytes(), CODEX_CONFIG)
        # Drift: changed or removed configuration blocks source retirement.
        for drift in (CODEX_CONFIG.replace(b'environment', b'other'), None):
            with self.subTest(drift=drift):
                if drift is None:
                    config.unlink()
                else:
                    config.write_bytes(drift)
                self.assertNotEqual(self.helper('source-matches', archive, self.work,
                                                check=False).returncode, 0)
        config.write_bytes(CODEX_CONFIG)
        self.helper('source-matches', archive, self.work)
        # Tamper: a consistent manifest cannot launder a non-runtime key.
        tampered = CODEX_CONFIG + b'[fixture]\n\tvalue = private\n'
        (archive / NAME).write_bytes(tampered)
        for item in manifest['artifacts']:
            if item['name'] == NAME:
                item.update(size=len(tampered), sha256=hashlib.sha256(tampered).hexdigest())
        manifest['source_fingerprint']['config_worktree_sha256'] = hashlib.sha256(tampered).hexdigest()
        (archive / 'manifest.json').write_text(json.dumps(manifest))
        result = self.helper('verify', archive, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'config_worktree_artifact_mismatch', result.stderr)
        # A config added after a config-free capture also blocks retirement.
        config.unlink()
        clean = self.archive()
        config.write_bytes(CODEX_CONFIG)
        self.assertNotEqual(self.helper('source-matches', clean, self.work, check=False).returncode, 0)

    def test_git_only_rejects_unpreserved_opaque_records(self):
        from worktree_archive_fingerprint import git_snapshot
        from worktree_archive_index import git_index_state

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        (admin / 'aidevops').mkdir(mode=0o700)
        for merge in (False, True):
            if merge:
                self.start_conflicted_merge()
            archive = self.archive()
            for name in ('aidevops/js-admission.json',):
                with self.subTest(merge=merge, name=name):
                    record = admin / name
                    record.write_bytes(b'opaque historical record\n')
                    # Policy-neutral index validation must still support preserve-v1.
                    metadata = git_index_state(self.work)
                    reason = f'git_admin:requires_preservation:{name}'
                    with self.assertRaisesRegex(ValueError, re.escape(reason)):
                        git_snapshot(self.work, metadata=metadata)
                    result = self.helper('archive', self.work, '--repo', 'fixture/repo',
                                         '--issue', '99', '--reason', 'failed-worker',
                                         '--base-branch', 'develop', '--output-root', self.archives,
                                         check=False)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(reason.encode(), result.stderr)
                    # A record added after capture must block source retirement too.
                    self.assertNotEqual(self.helper('source-matches', archive, self.work,
                                                    check=False).returncode, 0)
                    self.assertTrue(self.work.is_dir())
                    self.assertEqual(record.read_bytes(), b'opaque historical record\n')
                    record.unlink()

    def test_legacy_js_admission_round_trip_preserves_local_commits(self):
        from worktree_archive_administration import administration
        from worktree_archive_snapshot import capture_administration, restore_administration, snapshot

        for number in range(2):
            (self.work / 'mixed.txt').write_text(f'local commit {number}\n')
            self.git(self.work, 'commit', '-qam', f'local commit {number}')
        head = self.git(self.work, 'rev-parse', 'HEAD').decode().strip()
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        record = admin / 'aidevops/js-admission.json'
        record.parent.mkdir(mode=0o700)
        content = json.dumps({
            'schema': 1, 'branch': 'feature/fixture', 'head': head,
            'policy': 'none', 'resume_condition': 'historical fixture only',
            'state': 'blocked', 'status': 'not-ready', 'tools': {'tsc': 'missing'},
        }).encode() + b'\n'
        record.write_bytes(content)
        record.chmod(0o600)
        before = snapshot(self.work, True, True)
        # Exercise the retained legacy metadata format, not obsolete CLI flags.
        archive = self.root / 'legacy-admission-archive'
        archive.mkdir()
        capture_administration(self.work, archive, True)
        stored = json.loads((archive / 'git-admin.json').read_text())
        self.assertEqual(bytes.fromhex(stored['files']['aidevops/js-admission.json']), content)
        self.assertEqual(record.read_bytes(), content)
        self.assertEqual(snapshot(self.work, True, True), before)
        target = self.root / 'legacy-admission-restore'
        self.run_command('git', 'clone', '-q', archive / 'commits.bundle', target)
        restore_administration(target, archive)
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertEqual((restored_admin / 'aidevops/js-admission.json').read_bytes(), content)
        self.assertEqual((restored_admin / 'aidevops').stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.git(target, 'rev-parse', 'HEAD').decode().strip(), head)
        self.assertEqual(self.git(target, 'rev-list', '--count', 'HEAD').strip(), b'3')
        self.assertEqual(snapshot(target, True, True), before)
        # The record participates in source matching rather than being discarded.
        record.write_bytes(content + b' ')
        self.assertNotEqual(snapshot(self.work, True, True), before)
        self.assertNotEqual(administration(self.work), stored)

    def test_permission_pending_marker_is_not_restored(self):
        self.check_runtime_marker('aidevops-permission-pending')

    def test_generation_marker_is_not_restored(self):
        self.check_runtime_marker('aidevops-generation.json')

    def test_codex_thread_marker_is_not_restored(self):
        self.check_runtime_marker('codex-thread.json')

    def test_dirty_pr_sweep_owner_marker_is_not_restored(self):
        self.check_runtime_marker('aidevops-dirty-pr-sweep-owner')

    def check_runtime_marker(self, name):
        from worktree_archive_administration import administration

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        marker = admin / name
        escaped_name = re.escape(name)
        marker.write_text('fixture permission request\n')
        self.assertNotIn(marker.name, administration(self.work)['files'])
        (self.work / 'mixed.txt').write_bytes(b'preserved working change\n')
        archive = self.archive()
        target = self.root / 'permission-marker-restore'
        self.helper('restore', archive, '--target', target)
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        restored_marker = restored_admin / marker.name
        if name == 'aidevops-generation.json':
            self.assertNotEqual(restored_marker.read_text(), marker.read_text())
            self.assertIsInstance(json.loads(restored_marker.read_text()), dict)
        else:
            self.assertFalse(restored_marker.exists())
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'preserved working change\n')
        self.assertEqual(marker.read_text(), 'fixture permission request\n')
        marker.unlink()
        marker.symlink_to(admin / 'HEAD')
        with self.assertRaisesRegex(ValueError, f'^git_admin:symlink:{escaped_name}$'):
            administration(self.work)
        marker.unlink()
        marker.mkdir()
        with self.assertRaisesRegex(ValueError, f'^git_admin:unknown_entry:{escaped_name}$'):
            administration(self.work)

    def test_git_administration_preserves_lint_staged_backup(self):
        from worktree_archive_administration import administration

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        backup = admin / 'lint-staged_unstaged.patch'
        backup.write_bytes(b'diff --git a/x b/x\n')
        self.assertEqual(administration(self.work)['files'][backup.name],
                         b'diff --git a/x b/x\n'.hex())
        backup.write_bytes(b'x' * (1024 * 1024 + 1))
        with self.assertRaisesRegex(ValueError, '^git_admin:readiness_too_large:lint-staged_unstaged.patch$'):
            administration(self.work)
        backup.unlink()
        unknown = admin / 'foo.bin'
        unknown.write_bytes(b'x')
        with self.assertRaisesRegex(ValueError, '^git_admin:unknown_entry:foo.bin$'):
            administration(self.work)

    def test_git_administration_fetch_head_validation(self):
        from worktree_archive_administration import administration, fetch_head_roots, load_administration

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertEqual(fetch_head_roots(''), [])
        self.assertEqual(fetch_head_roots((b'a' * 64 + b'\t\tSHA256 fixture\n').hex()), ['a' * 64])
        payload = self.root / 'admin-payload'
        payload.mkdir()
        state = administration(self.work)
        for data in (b'bad line\n', b'0' * 40 + b'\t\tzero\n',
                     b'f' * 40 + b'\tunexpected\tflag\n', b'--option\t\tunsafe\n'):
            with self.subTest(data=data):
                (admin / 'FETCH_HEAD').write_bytes(data)
                with self.assertRaisesRegex(ValueError, 'invalid_FETCH_HEAD'):
                    administration(self.work)
                state['files']['FETCH_HEAD'] = data.hex()
                (payload / 'git-admin.json').write_text(json.dumps(state))
                with self.assertRaisesRegex(ValueError, 'invalid_FETCH_HEAD'):
                    load_administration(payload)

    def test_git_administration_rejects_batch_command_injection(self):
        from worktree_archive_snapshot import administration, administration_roots

        state = administration(self.work)
        head = self.git(self.work, 'rev-parse', 'HEAD').strip()
        for suffix in (b'\nupdate refs/heads/injected ' + head,
                       b'\x00delete refs/heads/archive-head'):
            with self.subTest(suffix=suffix):
                state['files']['ORIG_HEAD'] = (head + suffix).hex()
                with self.assertRaisesRegex(ValueError, 'git_admin:invalid_object_id'):
                    administration_roots(self.work, state)

    def test_git_administration_rejects_unknown_operations_and_locks(self):
        import worktree_archive_snapshot as snapshots
        from worktree_archive_admin_entries import OPERATIONS

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        for name in sorted(OPERATIONS | {'index.lock', 'unknown-entry'}):
            with self.subTest(name=name):
                path = admin / name
                path.write_text('fixture')
                # Validate legacy administration without writing an obsolete format.
                with self.assertRaisesRegex(ValueError, 'git_admin:'):
                    snapshots.snapshot(self.work, True, True)
                self.assertTrue(path.exists())
                if name == 'index.lock':
                    default = self.helper('archive', self.work, '--repo', 'fixture/repo',
                                          '--issue', '2', '--reason', 'failed-worker',
                                          '--base-branch', 'develop', '--output-root', self.archives,
                                          check=False)
                    self.assertNotEqual(default.returncode, 0)
                    self.assertIn(b'git_admin:index_locked:index.lock', default.stderr)
                path.unlink()
        self.assertFalse(list(self.archives.rglob('manifest.json')))

    def test_recovery_hold_is_a_named_refusal(self):
        # GH#42613: a regular hold file is named; a symlink stays a symlink refusal.
        with tempfile.TemporaryDirectory() as temporary:
            admin = Path(temporary)
            hold = admin / "aidevops-recovery-hold"
            hold.write_text("hold")
            with self.assertRaisesRegex(ValueError, "git_admin:recovery_hold:aidevops-recovery-hold"):
                administration_files(admin, admin, True)
            hold.unlink()
            hold.symlink_to(admin / "target")
            with self.assertRaisesRegex(ValueError, "git_admin:symlink:aidevops-recovery-hold"):
                administration_files(admin, admin, True)

    def test_legacy_branches_requires_empty_independent_directory(self):
        with tempfile.TemporaryDirectory() as temporary:
            admin = Path(temporary)
            branches = admin / "branches"
            branches.mkdir()
            self.assertEqual(administration_files(admin, admin, False), {})
            # GH#36607: an empty legacy directory carries no state, linked or not.
            self.assertEqual(administration_files(admin, admin, True), {})
            child = branches / "origin"
            child.write_text("legacy remote\n")
            with self.assertRaisesRegex(ValueError, "^git_admin:unknown_entry:branches$"):
                administration_files(admin, admin, False)
            child.unlink()
            child.mkdir()
            with self.assertRaisesRegex(ValueError, "^git_admin:unknown_entry:branches$"):
                administration_files(admin, admin, False)
            child.rmdir()
            branches.rmdir()
            branches.write_text("not a directory\n")
            with self.assertRaisesRegex(ValueError, "^git_admin:unknown_entry:branches$"):
                administration_files(admin, admin, False)
            branches.unlink()
            branches.symlink_to(admin, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "^git_admin:symlink:branches$"):
                administration_files(admin, admin, False)

    def test_publisher_state_dir_ignored_only_for_valid_linked_runtime_files(self):
        # GH#43003: detached release publisher IPC/log dirs are ignored fail-closed.
        with tempfile.TemporaryDirectory() as temporary:
            admin = Path(temporary)
            pub = admin / "aidevops-publisher.Mj7BRX"
            pub.mkdir()
            for name in ("ready", "go", "abort", "stdout.log", "stderr.log", "vm-exit"):
                (pub / name).write_text("fixture\n")
            self.assertEqual(administration_files(admin, admin, True), {})
            # Independent repository must still refuse.
            with self.assertRaisesRegex(ValueError, r"^git_admin:unknown_entry:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, False)
            # Unexpected child file fails closed.
            extra = pub / "unexpected.txt"
            extra.write_text("nope\n")
            with self.assertRaisesRegex(ValueError, r"^git_admin:unknown_entry:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, True)
            extra.unlink()
            # Nested subdirectory fails closed.
            nested = pub / "subdir"
            nested.mkdir()
            with self.assertRaisesRegex(ValueError, r"^git_admin:unknown_entry:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, True)
            nested.rmdir()
            # Symlinked child file fails closed.
            (pub / "stdout.log").unlink()
            (pub / "stdout.log").symlink_to(admin / "HEAD")
            with self.assertRaisesRegex(ValueError, r"^git_admin:unknown_entry:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, True)
            (pub / "stdout.log").unlink()
            for child in list(pub.iterdir()):
                child.unlink()
            pub.rmdir()
            # Regular file or symlink with matching name stays refused.
            pub.write_text("not a dir\n")
            with self.assertRaisesRegex(ValueError, r"^git_admin:unknown_entry:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, True)
            pub.unlink()
            pub.symlink_to(admin, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, r"^git_admin:symlink:aidevops-publisher\.Mj7BRX$"):
                administration_files(admin, admin, True)

    def test_linked_sparse_checkout_state_is_preserved_and_bounded(self):
        with tempfile.TemporaryDirectory() as temporary:
            admin = Path(temporary)
            info = admin / "info"
            info.mkdir()
            (info / "sparse-checkout").write_text("/src/\n")
            (admin / "TAG_EDITMSG").write_text("tag\n")
            files = administration_files(admin, admin, True)
            self.assertEqual(files["info/sparse-checkout"], b"/src/\n".hex())
            self.assertIn("TAG_EDITMSG", files)
            unknown = info / "unknown-file"
            unknown.write_text("x\n")
            with self.assertRaisesRegex(ValueError, "^git_admin:unknown_entry:info/unknown-file$"):
                administration_files(admin, admin, True)
            unknown.unlink()
            (info / "sparse-checkout").unlink()
            (info / "sparse-checkout").symlink_to(admin / "TAG_EDITMSG")
            with self.assertRaisesRegex(ValueError, "^git_admin:symlink:info/sparse-checkout$"):
                administration_files(admin, admin, True)
            (info / "sparse-checkout").unlink()
            info.rmdir()
            info.symlink_to(admin, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "^git_admin:symlink:info$"):
                administration_files(admin, admin, True)

    def test_sparse_patterns_round_trip_in_preserved_fingerprint(self):
        from worktree_archive_snapshot import capture_administration, restore_administration, snapshot

        # Include every tracked file to exercise the retained admin format
        # without relying on support for skip-worktree index entries.
        self.git(self.work, 'sparse-checkout', 'set', '--no-cone', '/*')
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        patterns = (admin / 'info/sparse-checkout').read_bytes()
        before = snapshot(self.work, True, True)
        archive = self.root / 'sparse-admin-archive'
        archive.mkdir()
        capture_administration(self.work, archive, True)
        target = self.root / 'sparse-admin-restore'
        self.run_command('git', 'clone', '-q', archive / 'commits.bundle', target)
        restore_administration(target, archive)
        info = target / '.git/info'
        self.assertEqual((info / 'sparse-checkout').read_bytes(), patterns)
        (info / 'unrelated').write_text('independent repository infrastructure\n')
        self.assertEqual(snapshot(target, True, True), before)

    def sparse_worktree(self):
        self.git(self.work, 'sparse-checkout', 'set', '--no-cone', '/mixed.txt')
        flags = self.git(self.work, 'ls-files', '-v').decode().splitlines()
        self.assertTrue(any(line.startswith('S ') for line in flags))
        return flags

    def test_git_created_sparse_worktree_archives_and_restores_layout(self):
        flags = self.sparse_worktree()
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        patterns = (admin / 'info/sparse-checkout').read_bytes()
        (self.work / 'mixed.txt').write_bytes(b'sparse working change\n')
        archive = self.archive()
        saved = json.loads((archive / 'manifest.json').read_text())['source_fingerprint']
        self.assertEqual(saved['config_worktree_keys'], ['core.sparsecheckout', 'core.sparsecheckoutcone'])
        self.assertEqual(saved['sparse_checkout'], patterns.hex())
        self.helper('verify', archive)
        self.helper('source-matches', archive, self.work)
        target = self.root / 'sparse-restore'
        restored = self.helper('restore', archive, '--target', target)
        self.assertNotIn(b'core.sparsecheckout', restored.stderr)
        self.assertEqual(self.git(target, 'ls-files', '-v').decode().splitlines(), flags)
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'sparse working change\n')
        self.assertEqual(sorted(entry.name for entry in target.iterdir()
                                if not entry.name.startswith('.')), ['mixed.txt'])
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertEqual((restored_admin / 'info/sparse-checkout').read_bytes(), patterns)
        # Drift in the pattern file blocks source retirement.
        (admin / 'info/sparse-checkout').write_bytes(patterns + b'/binary.bin\n')
        self.assertNotEqual(self.helper('source-matches', archive, self.work, check=False).returncode, 0)

    def test_disabled_index_sparse_in_config_worktree_is_captured(self):
        from worktree_archive_index import git_index_state

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        (admin / 'config.worktree').write_bytes(
            b'[core]\n\tsparseCheckout = false\n\tsparseCheckoutCone = false\n[index]\n\tsparse = false\n')
        git_index_state(self.work)
        archive = self.archive()
        saved = json.loads((archive / 'manifest.json').read_text())['source_fingerprint']
        self.assertEqual(saved['config_worktree_keys'],
                         ['core.sparsecheckout', 'core.sparsecheckoutcone', 'index.sparse'])
        target = self.root / 'index-sparse-restore'
        self.helper('restore', archive, '--target', target)
        restored_admin = Path(self.git(target, 'rev-parse', '--absolute-git-dir').decode().strip())
        self.assertFalse((restored_admin / 'config.worktree').exists()
                         and b'sparse' in (restored_admin / 'config.worktree').read_bytes())
        with (admin / 'config.worktree').open('ab') as config:
            config.write(b'[fixture]\n\tvalue = private\n')
        with self.assertRaisesRegex(ValueError, '^git_admin:requires_preservation:config.worktree$'):
            git_index_state(self.work)

    def assert_snapshot_refusal(self, reason):
        import sys
        import worktree_archive_snapshot as snapshots

        result = self.run_command(sys.executable, '-E', '-s', '-B', snapshots.__file__,
                                  '--git-only', self.work, check=False)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stderr.strip(), f'archive-snapshot: git_admin:{reason}'.encode())

    def test_staged_sparse_exclusion_is_a_named_refusal(self):
        (self.work / 'binary.bin').write_bytes(b'staged change')
        self.git(self.work, 'add', 'binary.bin')
        self.sparse_worktree()
        self.assert_snapshot_refusal('staged_skip_worktree')

    def test_missing_index_with_tracked_files_is_a_named_refusal(self):
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        (admin / 'index').unlink()
        self.assert_snapshot_refusal('missing_index')
        self.assertFalse((admin / 'index').exists())

    def test_empty_tree_needs_no_index(self):
        from worktree_archive_index import git_index_state

        self.git(self.work, 'rm', '-r', '.')
        self.git(self.work, 'commit', '-qm', 'empty tree')
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        (admin / 'index').unlink()
        git_index_state(self.work)

    def test_sparse_support_keeps_unsupported_state_fail_closed(self):
        from worktree_archive_index import git_index_state

        self.sparse_worktree()
        git_index_state(self.work)
        # Excluded path present on disk: nothing may be silently dropped.
        # Git normally clears the flag of a recreated file; guard a stale flag directly.
        from worktree_archive_index import sparse_skip_worktree

        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        with self.assertRaisesRegex(ValueError, '^git_admin:skip_worktree_present$'):
            sparse_skip_worktree(self.work, admin, [b'mixed.txt'])

        # Assume-unchanged entries and unknown config keys stay refused.
        self.git(self.work, 'update-index', '--assume-unchanged', 'mixed.txt')
        with self.assertRaisesRegex(ValueError, 'skip-worktree/assume-unchanged'):
            git_index_state(self.work)
        self.git(self.work, 'update-index', '--no-assume-unchanged', 'mixed.txt')
        admin = Path(self.git(self.work, 'rev-parse', '--absolute-git-dir').decode().strip())
        with (admin / 'config.worktree').open('ab') as config:
            config.write(b'[fixture]\n\tvalue = private\n')
        with self.assertRaisesRegex(ValueError, '^git_admin:requires_preservation:config.worktree$'):
            git_index_state(self.work)

    def test_skip_worktree_without_sparse_state_is_refused(self):
        from worktree_archive_index import git_index_state

        (self.work / 'binary.bin').unlink()
        self.git(self.work, 'update-index', '--skip-worktree', 'binary.bin')
        with self.assertRaisesRegex(ValueError, 'outside sparse-checkout .git_admin:skip_worktree_without_sparse_patterns'):
            git_index_state(self.work)
