#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Producer cases run by the existing archive lifecycle suite and its fixture."""

from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import time
from unittest.mock import patch

import worktree_recovery_producer as producer_engine


class ProducerCases:
    def producer(self, command, path, *arguments, check=True):
        script = Path(producer_engine.__file__)
        return self.run_command(sys.executable, script, command, path, *arguments, check=check)

    def test_producer_metadata_diagnostics_are_allowlisted(self):
        messages = (
            "ownership, ACLs or extended attributes require separate preservation",
            "special permissions or hard links require separate preservation",
        )
        for message in messages:
            error = subprocess.CalledProcessError(
                1, ["private-command"], output="private stdout",
                stderr="Traceback: private path and source text\nValueError: " + message + "\n")
            reason = producer_engine.failure_reason(error)
            self.assertTrue(reason.startswith("producer:unsupported-metadata;"))
            self.assertEqual(reason, producer_engine.failure_reason(ValueError(message)))
            self.assertNotIn("private", reason)
        for stderr in (None, "", "private failure", "ValueError: " + messages[0] + " private-path",
                       "ValueError: " + messages[0] + "\nother failure", messages[0].encode()):
            error = subprocess.CalledProcessError(1, ["private-command"], stderr=stderr)
            # GH#36564: the generic reason names a bounded cause, never raw text.
            self.assertEqual(producer_engine.failure_reason(error),
                             "producer:evidence-unavailable; cause=stderr/unclassified; exit=1")
        for stderr, cause in (("private\nError: worktree changed during archive capture: /private/path",
                               "source-changed-during-capture"),
                              (b"private: No space left on device", "stderr/storage-full")):
            error = subprocess.CalledProcessError(1, ["private-command"], stderr=stderr)
            self.assertEqual(producer_engine.failure_reason(error),
                             f"producer:evidence-unavailable; cause={cause}; exit=1")
        capacity = ("producer:insufficient-capacity; estimate=10; reserve=20; free=5; "
                    "no archive written; source retained")
        error = subprocess.CalledProcessError(1, ["private-command"], stderr="private\nError: " + capacity)
        self.assertEqual(producer_engine.failure_reason(error), capacity)
        self.assertEqual(producer_engine.failure_reason(OSError(28, "private")),
                         "producer:evidence-unavailable; cause=os-error/ENOSPC")
        self.assertEqual(producer_engine.failure_reason(KeyError("private")),
                         "producer:evidence-unavailable; cause=exception/KeyError")
        timeout_reason = producer_engine.failure_reason(subprocess.TimeoutExpired("private", 1))
        self.assertTrue(timeout_reason.startswith("producer:git-timeout;"))
        self.assertNotIn("private", timeout_reason)

    def test_base_import_timeout_is_bounded_and_sanitized(self):
        import worktree_archive_snapshot as snapshot_engine
        self.assertEqual(snapshot_engine.base_import_timeout(), 300)
        for raw, expected in (("5", 60), ("99999", 1800), ("bad", 300), ("120", 120)):
            with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_BASE_IMPORT_TIMEOUT": raw}):
                self.assertEqual(snapshot_engine.base_import_timeout(), expected)
        manifest = {"base_sha": "a" * 40, "source_git_common_dir": str(self.repo / ".git")}
        with patch.object(snapshot_engine, "git", side_effect=subprocess.TimeoutExpired("private", 1)):
            with self.assertRaises(ValueError) as caught:
                snapshot_engine.seed_base(self.work, manifest)
        self.assertTrue(str(caught.exception).startswith("producer:base-import-timeout;"))
        self.assertNotIn("private", str(caught.exception))
        target = self.root / 'timed-base'
        target.mkdir(mode=0o700)
        self.git(target, 'init', '-q')
        # One deadline covers all inspection/authorization/import/verification
        # subprocesses, rather than renewing a full budget for each command.
        # The receiver check is one spawn (#38930), so the expired deadline
        # stops the graph inspection before it starts.
        with patch.dict(os.environ, self.env, clear=True), patch.object(snapshot_engine, 'time') as clock, \
                patch.object(snapshot_engine, 'git', wraps=snapshot_engine.git) as commands:
            clock.monotonic.side_effect = [0, 100, 301]
            with self.assertRaisesRegex(ValueError, 'producer:base-import-timeout'):
                snapshot_engine.seed_base(target, manifest)
        self.assertEqual([call.kwargs['timeout'] for call in commands.call_args_list], [200])

    def test_tracked_permissions_follow_git_model(self):
        self.env.pop("AIDEVOPS_WORKTREE_RECOVERY_POLICY", None)
        tracked = self.work / "mixed.txt"
        original = tracked.read_bytes()
        registration = self.git(self.repo, "worktree", "list", "--porcelain")
        for mode in (0o664, 0o775):
            with self.subTest(mode=oct(mode)):
                tracked.chmod(mode)
                archive = self.archive()
                self.helper("verify", archive)
                self.assertEqual(tracked.read_bytes(), original)
                self.assertEqual(stat.S_IMODE(tracked.stat().st_mode), mode)
                self.assertEqual(self.git(self.repo, "worktree", "list", "--porcelain"), registration)

    def test_base_import_is_exact_and_independent(self):
        import worktree_archive_snapshot as snapshot_engine
        base = self.git(self.repo, 'rev-parse', 'HEAD').decode().strip()
        expected = self.git(self.repo, 'rev-list', '--objects', '--no-object-names', base)
        (self.repo / 'future').write_bytes(b'unrelated future object\n')
        self.git(self.repo, 'add', 'future')
        self.git(self.repo, 'commit', '-qm', 'unrelated future')
        future = self.git(self.repo, 'rev-parse', 'HEAD').decode().strip()
        target = self.root / 'independent-base'
        target.mkdir()
        self.git(target, 'init', '-q')
        manifest = {'base_sha': base, 'source_git_common_dir': str(self.repo / '.git')}
        with patch.dict(os.environ, self.env, clear=True):
            snapshot_engine.seed_base(target, manifest)
        self.assertEqual(self.git(target, 'rev-list', '--objects', '--no-object-names', '--all'), expected)
        self.assertNotEqual(self.run_command('git', '-C', target, 'cat-file', '-e', future,
                                            check=False).returncode, 0)
        self.assertFalse((target / '.git/objects/info/alternates').exists())
        # Only the owned disposable source is hidden. Checkout/fsck must still
        # work with no source objects available, not just a mutable reference.
        (self.repo / '.git/objects').rename(self.repo / '.git/hidden-objects')
        self.git(target, 'checkout', '-q', '--detach', base)
        self.git(target, 'fsck', '--full')
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'base\n')

    def test_base_import_diagnostics_are_allowlisted_through_nested_cli(self):
        from worktree_archive_git import base_import_failure
        for raw, detail in ((b'private pack-objects died: malloc failed', 'allocation-failed'),
                            ('private pack-objects died: No space left on device', 'storage-full'),
                            (b'private pack-objects died: missing blob deadbeef', 'missing-object'),
                            ('private: bad tree object deadbeef', 'missing-object'),
                            (b'private: unable to read ' + b'a' * 40, 'missing-object'),
                            (b'private: could not read ' + b'b' * 64, 'missing-object'),
                            (b'private: did not send all necessary objects', 'transfer-failed'),
                            (b'private: out of memory; did not send all necessary objects',
                             'allocation-failed'),
                            ('private: permission denied; did not send all necessary objects',
                             'permission-denied'),
                            (b'private: no space left on device; did not send all necessary objects',
                             'storage-full'),
                            (b'private: cannot create thread; did not send all necessary objects',
                             'thread-failed'),
                            (b'private: malloc failed; unable to read ' + b'a' * 40,
                             'allocation-failed'),
                            (b'private: missing blob; did not send all necessary objects',
                             'missing-object'),
                            (b'private: not our ref ' + b'c' * 40, 'object-unavailable-or-denied'),
                            (b'private pack-objects died', 'unclassified'),
                            (None, 'unclassified')):
            error = subprocess.CalledProcessError(128, ['private'], stderr=raw)
            message = base_import_failure(error)
            self.assertIn('exit=128;', message)
            self.assertIn('/' + detail + ';', message)
            self.assertNotIn('private', message)
            for prefix in ('ValueError: ', 'archive-snapshot: ', ''):
                for encoded in (False, True):
                    stderr = 'private traceback\n' + prefix + message + '\n'
                    nested = subprocess.CalledProcessError(1, ['private'],
                                                          stderr=stderr.encode() if encoded else stderr)
                    self.assertEqual(producer_engine.failure_reason(nested), message)
            for suffix in (' private', '\nprivate failure'):
                nested = subprocess.CalledProcessError(1, ['private'], stderr=message + suffix)
                reason = producer_engine.failure_reason(nested)
                self.assertTrue(reason.startswith('producer:evidence-unavailable; cause=stderr/'))
                self.assertNotIn('private', reason)

    def test_local_git_missing_object_diagnostic_uses_fixed_locale(self):
        import worktree_archive_git as archive_git
        origin, base, _, _ = self.incomplete_promisor_fixture()
        oid = self.git(origin, 'rev-parse', base + '^:historical').decode().strip()
        (origin / 'objects' / oid[:2] / oid[2:]).unlink()
        environment = dict(self.env, LC_ALL='de_DE.UTF-8', LANG='de_DE.UTF-8', LANGUAGE='de')
        with patch.dict(os.environ, environment, clear=True), \
                patch.object(archive_git.subprocess, 'run', wraps=subprocess.run) as commands:
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                archive_git.git(origin, 'pack-objects', '--all', '--stdout')
        effective = commands.call_args.kwargs['env']
        self.assertEqual(effective['LC_ALL'], 'C')
        self.assertEqual(effective['LANGUAGE'], 'C')
        self.assertIn(b'unable to read ' + oid.encode(), caught.exception.stderr)
        message = archive_git.base_import_failure(caught.exception)
        self.assertIn('/missing-object;', message)
        self.assertNotIn(oid, message)
        self.assertEqual(archive_git.nested_base_import_failure(message), message)

    def incomplete_promisor_fixture(self):
        # A historical blob absent at HEAD forces full-graph verification, not
        # merely a successful checkout. Everything lives in this disposable fixture.
        (self.repo / 'historical').write_bytes(b'promised historical payload\n')
        self.git(self.repo, 'add', 'historical')
        self.git(self.repo, 'commit', '-qm', 'historical payload')
        self.git(self.repo, 'rm', '-q', 'historical')
        self.git(self.repo, 'commit', '-qm', 'remove historical payload')
        base = self.git(self.repo, 'rev-parse', 'HEAD').decode().strip()
        expected = self.git(self.repo, 'rev-list', '--objects', '--no-object-names', base)
        self.git(self.work, 'reset', '--hard', base)
        origin = self.root / 'promisor-origin'
        self.run_command('git', 'clone', '-q', '--bare', '--no-hardlinks', self.repo, origin)
        self.git(origin, 'config', 'uploadpack.allowFilter', 'true')
        (self.repo / 'future').write_bytes(b'unrelated future payload\n')
        self.git(self.repo, 'add', 'future')
        self.git(self.repo, 'commit', '-qm', 'future payload')
        future = self.git(self.repo, 'rev-parse', 'HEAD').decode().strip()
        self.git(self.repo, 'push', '-q', str(origin), 'HEAD:refs/heads/future')
        self.git(self.repo, 'reset', '--hard', base)
        partial = self.root / 'incomplete-partial'
        self.run_command('git', 'clone', '-q', '--filter=blob:none', '--no-checkout',
                         origin.as_uri(), partial)
        self.git(partial, 'checkout', '-q', '--detach', base)
        # This is a genuine filtered clone, with current checkout blobs hydrated
        # but historical promised blobs still absent. Install its object store in
        # the fixture's source without invoking any production lifecycle helper.
        (self.repo / '.git/objects').rename(self.repo / '.git/saved-full-objects')
        shutil.copytree(partial / '.git/objects', self.repo / '.git/objects')
        self.git(self.repo, 'config', 'remote.origin.url', origin.as_uri())
        self.git(self.repo, 'config', 'remote.origin.promisor', 'true')
        self.git(self.repo, 'config', 'remote.origin.partialclonefilter', 'blob:none')
        self.env['GIT_NO_LAZY_FETCH'] = '1'
        missing = self.git(self.repo, 'rev-list', '--objects', '--no-object-names', '--missing=print', base)
        self.assertTrue(any(line.startswith(b'?') for line in missing.splitlines()))
        return origin, base, future, expected

    def test_missing_promisor_fails_closed_through_producer(self):
        from worktree_archive_git import MISSING_PROMISOR_BASE
        origin, base, _, _ = self.incomplete_promisor_fixture()
        result = self.producer('capture', self.work, self.archives, 'test.sh', 'promisor')
        archive = Path(result.stdout.decode().strip())
        managed, sealed = self.seal_promisor_source()
        manifest = (archive / 'manifest.json').read_bytes()
        source_files = {path.relative_to(self.repo / '.git'): path.read_bytes()
                        for path in (self.repo / '.git').rglob('*') if path.is_file()}
        journal = producer_engine.journal_for_archive(archive)
        failed = self.producer('verify', archive, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(MISSING_PROMISOR_BASE.encode(), failed.stderr)
        self.assertNotIn(str(origin).encode(), failed.stderr)
        self.assertNotIn(base.encode(), failed.stderr)
        self.assertEqual((archive / 'manifest.json').read_bytes(), manifest)
        self.assertEqual({path.relative_to(self.repo / '.git'): path.read_bytes()
                          for path in (self.repo / '.git').rglob('*') if path.is_file()}, source_files)
        self.assertEqual(self.managed_record(managed), sealed)
        record = json.loads(journal.read_text())
        self.assertEqual(record['phase'], 'archived')
        self.assertEqual(record['source_removal_outcome'], 'pending')
        scratch = list(archive.parent.glob('.archive-verify-*'))
        self.assertEqual(len(scratch), 1)
        self.assertEqual(stat.S_IMODE(scratch[0].stat().st_mode), 0o700)
        self.assertIn(MISSING_PROMISOR_BASE.encode(),
                      (scratch[0] / '.aidevops-verify-failed').read_bytes())
        # The existing producer records each attempted restoration, but cannot
        # advance its source/removal receipt. A retry is never blocked; its
        # newer evidence replaces the old copy (GH#36468).
        failed = self.producer('verify', archive, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(MISSING_PROMISOR_BASE.encode(), failed.stderr)
        retried = json.loads(journal.read_text())
        for key in ('phase', 'source', 'source_removal_outcome', 'manifest_sha256'):
            self.assertEqual(retried[key], record[key])
        self.assertEqual(len(list(archive.parent.glob('.archive-verify-*'))), 1)
        self.assertEqual(self.managed_record(managed), sealed)

    def test_incomplete_recovery_origin_reports_missing_object_through_producer(self):
        origin, base, _, _ = self.incomplete_promisor_fixture()
        result = self.producer('capture', self.work, self.archives, 'test.sh', 'incomplete-origin')
        archive = Path(result.stdout.decode().strip())
        managed, sealed = self.seal_promisor_source()
        # The independent recovery origin cannot supply the historical blob
        # either. Remove only an object in this operation-owned disposable fixture.
        oid = self.git(origin, 'rev-parse', base + '^:historical').decode().strip()
        (origin / 'objects' / oid[:2] / oid[2:]).unlink()
        self.env.update(AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=origin.as_uri(),
                        AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=str(self.repo / '.git'))
        manifest = (archive / 'manifest.json').read_bytes()
        source_files = {path.relative_to(self.repo / '.git'): path.read_bytes()
                        for path in (self.repo / '.git').rglob('*') if path.is_file()}
        journal = producer_engine.journal_for_archive(archive)
        failed = self.producer('verify', archive, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(b'producer:base-import-failed;', failed.stderr)
        self.assertIn(b'/missing-object;', failed.stderr)
        self.assertNotIn(str(origin).encode(), failed.stderr)
        self.assertNotIn(oid.encode(), failed.stderr)
        self.assertEqual((archive / 'manifest.json').read_bytes(), manifest)
        self.assertEqual({path.relative_to(self.repo / '.git'): path.read_bytes()
                          for path in (self.repo / '.git').rglob('*') if path.is_file()}, source_files)
        self.assertEqual(self.managed_record(managed), sealed)
        record = json.loads(journal.read_text())
        self.assertEqual(record['phase'], 'archived')
        self.assertEqual(record['source_removal_outcome'], 'pending')
        scratch = list(archive.parent.glob('.archive-verify-*'))
        self.assertEqual(len(scratch), 1)
        self.assertEqual(stat.S_IMODE(scratch[0].stat().st_mode), 0o700)

    def seal_promisor_source(self):
        managed = self.managed_fixture()
        with closing(sqlite3.connect(self.env['WORKTREE_REGISTRY_DB'])) as connection:
            record = managed.load(connection, str(self.work))
            managed.seal(record)
            managed.save(connection, record)
            connection.commit()
        sealed = self.managed_record(managed)
        self.assertEqual(sealed['state'], 'sealed')
        return managed, sealed

    def test_authorized_promisor_recovery_is_exact_and_independent(self):
        import worktree_archive_snapshot as snapshot_engine
        origin, base, future, expected = self.incomplete_promisor_fixture()
        managed, sealed = self.seal_promisor_source()
        target = self.root / 'recovered-base'
        target.mkdir(mode=0o700)
        self.git(target, 'init', '-q')
        common = self.repo / '.git'
        manifest = {'base_sha': base, 'source_git_common_dir': str(common)}
        before = {path.relative_to(common): path.read_bytes() for path in common.rglob('*') if path.is_file()}
        self.env.update(AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=origin.as_uri(),
                        AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=str(common))
        with patch.dict(os.environ, self.env, clear=True):
            snapshot_engine.seed_base(target, manifest)
        self.assertEqual({path.relative_to(common): path.read_bytes() for path in common.rglob('*')
                          if path.is_file()}, before)
        self.assertEqual(self.managed_record(managed), sealed)
        self.assertEqual(self.git(target, 'rev-list', '--objects', '--no-object-names', '--all'), expected)
        self.assertFalse((target / '.git/objects/info/alternates').exists())
        self.assertNotEqual(self.run_command('git', '-C', target, 'cat-file', '-e', future,
                                            check=False).returncode, 0)
        (common / 'objects').rename(common / 'hidden-objects')
        origin.rename(self.root / 'hidden-promisor-origin')
        self.git(target, 'checkout', '-q', '--detach', base)
        self.git(target, 'fsck', '--full')
        self.assertEqual((target / 'mixed.txt').read_bytes(), b'base\n')

    def test_promisor_recovery_rejects_mismatched_authority_and_url_rewrites(self):
        import worktree_archive_snapshot as snapshot_engine
        from worktree_archive_git import MISSING_PROMISOR_BASE
        origin, base, _, _ = self.incomplete_promisor_fixture()
        common = self.repo / '.git'
        manifest = {'base_sha': base, 'source_git_common_dir': str(common),
                    'recovery_source': origin.as_uri()}  # Archive content is not authority.
        target = self.root / 'unauthorized-base'
        target.mkdir(mode=0o700)
        self.git(target, 'init', '-q')
        for source, approved_common in (('', str(common)), (origin.as_uri(), ''),
                                        (origin.as_uri(), str(self.root)),
                                        ((self.root / 'other').as_uri(), str(common))):
            with self.subTest(source=source, common=approved_common):
                environment = dict(self.env, AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=source,
                                   AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=approved_common)
                with patch.dict(os.environ, environment, clear=True), \
                        patch.object(snapshot_engine, 'git', wraps=snapshot_engine.git) as commands:
                    with self.assertRaisesRegex(ValueError, 'producer:missing-promisor-object'):
                        snapshot_engine.seed_base(target, manifest)
                    self.assertFalse(any('fetch' in call.args for call in commands.call_args_list))
        self.git(target, 'config', f'url.{(self.root / "other").as_uri()}.insteadOf', origin.as_uri())
        environment = dict(self.env, AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=origin.as_uri(),
                           AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=str(common))
        with patch.dict(os.environ, environment, clear=True):
            with self.assertRaises(ValueError) as caught:
                snapshot_engine.seed_base(target, manifest)
        self.assertEqual(str(caught.exception), MISSING_PROMISOR_BASE)
        # Invocation against either the source or its linked worktree is never
        # permission to seed a shared store, even with otherwise valid consent.
        with patch.dict(os.environ, environment, clear=True):
            for receiver in (self.repo, self.work):
                with self.assertRaisesRegex(ValueError, 'base_import_requires_independent_scratch'):
                    snapshot_engine.seed_base(receiver, manifest)

    def test_promisor_https_redirect_policy_overrides_url_specific_config(self):
        import worktree_archive_snapshot as snapshot_engine
        # No HTTP fixture or network: inspect the real fetch argv, then let Git's
        # config URL matcher prove the effective redirect policy for that argv.
        source = 'https://example.invalid/fixture/repo.git'
        common = self.repo / '.git'
        base = self.git(self.repo, 'rev-parse', 'HEAD').decode().strip()
        target = self.root / 'https-policy'
        target.mkdir(mode=0o700)
        self.git(target, 'init', '-q')
        self.git(common, 'config', 'remote.origin.url', source)
        self.git(target, 'config', f'http.{source}.followRedirects', 'true')
        real_git = snapshot_engine.git
        fetches = []

        def intercepted(root, *args, **kwargs):
            if root == common and 'rev-list' in args:
                return b'?0123456789012345678901234567890123456789\n'
            if 'fetch' in args:
                fetches.append(args)
                raise subprocess.CalledProcessError(128, ['git'], stderr=b'fixture stop before network')
            return real_git(root, *args, **kwargs)

        environment = dict(self.env, AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=source,
                           AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=str(common))
        with patch.dict(os.environ, environment, clear=True), \
                patch.object(snapshot_engine, 'git', side_effect=intercepted):
            with self.assertRaises(ValueError):
                snapshot_engine.seed_base(target, {'base_sha': base, 'source_git_common_dir': str(common)})
        self.assertEqual(len(fetches), 1)
        options = fetches[0][:fetches[0].index('fetch')]
        self.assertEqual(self.git(target, *options, 'config', '--get-urlmatch',
                                  'http.followRedirects', source).strip(), b'false')
        self.assertIn('protocol.allow=never', options)
        self.assertIn('protocol.https.allow=always', options)

    def test_promisor_authorization_rejects_unsafe_transport_and_credentials(self):
        from worktree_archive_git import authorized_base_source, git, MISSING_PROMISOR_BASE
        common = self.repo / '.git'
        for source in ('ext::private-command', 'ssh://example.invalid/private',
                       'https://user:private@example.invalid/repo', 'https://example.invalid/repo?private',
                       'https://example.invalid/repo#private', 'https://[invalid/private',
                       'https://example.invalid/private\n'):
            self.git(common, 'config', 'remote.origin.url', source)
            environment = dict(self.env, AIDEVOPS_WORKTREE_BASE_RECOVERY_SOURCE=source,
                               AIDEVOPS_WORKTREE_BASE_RECOVERY_COMMON_DIR=str(common))
            with patch.dict(os.environ, environment, clear=True):
                # seed_base also maps malformed URL parsing exceptions to the
                # same fixed diagnostic; direct validation must never fetch.
                with self.assertRaises(ValueError):
                    authorized_base_source(self.work, common, git)
        from worktree_archive_git import base_import_failure, nested_base_import_failure
        error = subprocess.CalledProcessError(128, ['private'],
                                             stderr=b'could not fetch private from promisor remote')
        self.assertEqual(base_import_failure(error), MISSING_PROMISOR_BASE)
        for prefix in ('ValueError: ', 'archive-snapshot: ', ''):
            self.assertEqual(nested_base_import_failure(prefix + MISSING_PROMISOR_BASE), MISSING_PROMISOR_BASE)
        self.assertIsNone(nested_base_import_failure(MISSING_PROMISOR_BASE + ' private'))

    def test_local_pack_failure_retains_source_archive_journal_and_scratch(self):
        result = self.producer('capture', self.work, self.archives, 'test.sh', 'pack-failure')
        archive = Path(result.stdout.decode().strip())
        journal = producer_engine.journal_for_archive(archive)
        manifest = (archive / 'manifest.json').read_bytes()
        before = self.snapshot(self.work)
        # Exercise the real nested producer -> archive Bash -> Python -> fetch
        # path. This disposable PATH shim fails only the local packing server.
        binary = self.root / 'policy bin'
        binary.mkdir()
        shim = binary / 'git'
        real_git = shutil.which('git')
        original_path = self.env['PATH']
        shim.write_text(f'#!{sys.executable}\nimport os, sys\n'
                        'if "upload-pack" in sys.argv:\n'
                        '    sys.stderr.write("private source: pack-objects died; malloc failed\\n")\n'
                        '    sys.exit(128)\n'
                        # Keep the real policy shim, but exclude this fixture's
                        # shim from its native-Git search to prevent recursion.
                        f'environment = dict(os.environ, PATH={original_path!r})\n'
                        # runtime-env can export this fixture as native Git;
                        # discard only that self-reference before delegating.
                        'for name in ("AIDEVOPS_REAL_GIT_BIN", "AIDEVOPS_REAL_GIT"):\n'
                        '    if environment.get(name) == os.path.abspath(__file__):\n'
                        '        environment.pop(name)\n'
                        f'os.execve({real_git!r}, [{real_git!r}, *sys.argv[1:]], '
                        'environment)\n')
        shim.chmod(0o700)
        self.env['PATH'] = str(binary) + os.pathsep + self.env['PATH']
        failed = self.producer('verify', archive, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(b'producer:base-import-failed; stage=base-import; exit=128;', failed.stderr)
        self.assertIn(b'stderr=pack-objects-died/allocation-failed;', failed.stderr)
        self.assertNotIn(b'private source', failed.stderr)
        self.assertEqual((archive / 'manifest.json').read_bytes(), manifest)
        self.assertEqual(self.snapshot(self.work), before)
        record = json.loads(journal.read_text())
        self.assertEqual(record['phase'], 'archived')
        self.assertEqual(record['source_removal_outcome'], 'pending')
        self.assertEqual(record['canonical_restore']['state'], 'restoring')
        self.assertTrue((journal.parent / record['canonical_restore']['slot']).is_dir())
        retained = list(archive.parent.glob('.archive-verify-*'))
        self.assertEqual(len(retained), 1)
        self.assertEqual(stat.S_IMODE(retained[0].stat().st_mode), 0o700)
        marker = (retained[0] / '.aidevops-verify-failed').read_bytes()
        self.assertIn(b'stderr=pack-objects-died/allocation-failed;', marker)
        self.assertNotIn(b'private source', marker)
        for _attempt in range(2):
            # Retries re-run verification (GH#36468); bounded evidence keeps
            # only the newest failure copy for this archive.
            retried = self.producer('verify', archive, check=False)
            self.assertNotEqual(retried.returncode, 0)
            self.assertIn(b'stderr=pack-objects-died/allocation-failed;', retried.stderr)
            self.assertEqual(len(list(archive.parent.glob('.archive-verify-*'))), 1)
            self.assertEqual((archive / 'manifest.json').read_bytes(), manifest)
            self.assertEqual(self.snapshot(self.work), before)
            record = json.loads(journal.read_text())
            self.assertEqual(record['phase'], 'archived')
            self.assertEqual(record['source_removal_outcome'], 'pending')
            # The sealed, uncompared restore slot of the previous attempt is
            # reclaimed under the operation lock; only the newest remains.
            self.assertEqual(record['canonical_restore']['state'], 'restoring')
            self.assertEqual(len(list(journal.parent.glob('.restore-*'))), 1)

    def test_restore_slot_sweep_reclaims_dead_proof_slot(self):
        """GH#41661: a dead proof's slot is reclaimed without a new restore."""
        result = self.producer('capture', self.work, self.archives, 'test.sh', 'orphan-slot')
        archive = Path(result.stdout.decode().strip())
        journal = producer_engine.journal_for_archive(archive)
        # The proof dies after creating and sealing its registered copy, before
        # comparison: the slot holds a full worktree that nothing else reclaims.
        import worktree_archive_snapshot as snapshot_engine
        with patch.dict(os.environ, self.env), patch.object(
                snapshot_engine, 'git_snapshot', side_effect=ValueError('fixture:proof-died')):
            with self.assertRaisesRegex(ValueError, 'fixture:proof-died'):
                producer_engine.check(archive)
        record = json.loads(journal.read_text())
        slot = journal.parent / record['canonical_restore']['slot']
        self.assertEqual(record['canonical_restore']['state'], 'restoring')
        self.assertEqual(sorted(entry.name for entry in slot.iterdir()), ['.creation.json', 'worktree'])
        # Dry-run and busy passes change nothing.
        before = journal.read_bytes()
        dry = self.producer('sweep-restore-slots', self.archives, 'dry-run')
        self.assertEqual(dry.stdout.decode(), f'would-remove\t{slot}\n')
        with producer_engine.operation_lock(journal.parent):
            busy = self.producer('sweep-restore-slots', self.archives, 'apply')
        self.assertIn(b'busy', busy.stderr)
        self.assertEqual(journal.read_bytes(), before)
        # An unexpected entry fails closed: the slot and its copy remain.
        (slot / 'unexpected').write_bytes(b'not proof scratch')
        retained = self.producer('sweep-restore-slots', self.archives, 'apply', check=False)
        self.assertNotEqual(retained.returncode, 0)
        self.assertIn(b'retained:restore-proof:unexpected-entry', retained.stderr)
        self.assertTrue((slot / 'worktree').is_dir() and (slot / 'unexpected').is_file())
        # Refusal happens before adoption: no cleanup-pending receipt is published.
        self.assertEqual(journal.read_bytes(), before)
        (slot / 'unexpected').unlink()
        swept = self.helper('sweep-restore-slots', '--apply', '--output-root', self.archives)
        self.assertEqual(swept.stdout.decode(), f'removed\t{slot}\n')
        self.assertFalse(os.path.lexists(slot))
        self.assertEqual(json.loads(journal.read_text())['canonical_restore']['state'], 'cleaned')
        self.assertNotIn(os.fsencode(slot), self.git(self.repo, 'worktree', 'list', '--porcelain'))
        self.assertEqual(self.producer('sweep-restore-slots', self.archives, 'apply').stdout, b'')
        # The sweep never touches the archive: a later proof still succeeds.
        self.producer('verify', archive)
        self.assertEqual(list(journal.parent.glob('.restore-*')), [])

    def _sealed_slot_for_owner_cases(self, label):
        result = self.producer('capture', self.work, self.archives, 'test.sh', label)
        archive = Path(result.stdout.decode().strip())
        journal = producer_engine.journal_for_archive(archive)
        import worktree_archive_snapshot as snapshot_engine
        with patch.dict(os.environ, self.env), patch.object(
                snapshot_engine, 'git_snapshot', side_effect=ValueError('fixture:proof-died')):
            with self.assertRaisesRegex(ValueError, 'fixture:proof-died'):
                producer_engine.check(archive)
        slot = journal.parent / json.loads(journal.read_text())['canonical_restore']['slot']
        return archive, journal, slot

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

    def test_restore_slot_sweep_reclaims_slot_with_pruned_owner_row(self):
        """GH#43483/GH#43565: pruning the owner row under production triggers is not a transfer."""
        archive, journal, slot = self._sealed_slot_for_owner_cases('pruned-owner')
        managed = self._install_production_triggers(slot)
        sealed = self._registration(slot)
        self._delete_owner(slot)
        if managed:
            current = self._registration(slot)
            self.assertNotEqual(current['ownership_epoch'], sealed.get('ownership_epoch'))
            self.assertEqual({**current, 'ownership_epoch': None}, {**sealed, 'ownership_epoch': None})
        def admissions():
            if not managed:
                return []
            with closing(sqlite3.connect(self.root / 'lifecycle' / 'registry.sqlite3')) as connection:
                return connection.execute('SELECT path FROM generation_admissions WHERE path = ?',
                                          (str(slot / 'worktree'),)).fetchall()
        self.assertEqual(len(admissions()), 1 if managed else 0)
        swept = self.helper('sweep-restore-slots', '--apply', '--output-root', self.archives)
        self.assertEqual(swept.stdout.decode(), f'removed\t{slot}\n')
        self.assertFalse(os.path.lexists(slot))
        self.assertEqual(json.loads(journal.read_text())['canonical_restore']['state'], 'cleaned')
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
            'WHERE worktree_path LIKE ?', ('other-session', '%/.restore-%/worktree')))

    def test_restore_slot_sweep_retains_pruned_slot_with_changed_generation(self):
        """GH#43565: any registration change besides ownership_epoch still refuses."""
        self._assert_retained_after_prune('generation-changed', (
            "UPDATE worktree_managed_lifetimes SET record = json_set(record, '$.generation', 'changed') "
            "WHERE path LIKE ?", ('%/.restore-%/worktree',)), managed_only=True)

    def test_restore_slot_sweep_retains_slot_with_different_owner_row(self):
        """GH#43483: a present but different owner row still refuses."""
        _archive, journal, slot = self._sealed_slot_for_owner_cases('foreign-owner')
        with closing(sqlite3.connect(self.env['WORKTREE_REGISTRY_DB'])) as connection:
            connection.execute('UPDATE worktree_owners SET task_id = ? WHERE worktree_path = ?',
                               ('someone-else', str(slot / 'worktree')))
            connection.commit()
        before = journal.read_bytes()
        retained = self.producer('sweep-restore-slots', self.archives, 'apply', check=False)
        self.assertNotEqual(retained.returncode, 0)
        self.assertIn(b'retained:restore-proof:registration-changed', retained.stderr)
        self.assertTrue((slot / 'worktree').is_dir())
        self.assertEqual(journal.read_bytes(), before)

    def test_restore_slot_sweep_rebinds_device_renumbered_by_reboot(self):
        """GH#41677: a journal from an earlier boot is re-bound only for a device-only change."""
        import worktree_archive_snapshot as snapshot_engine
        import worktree_lifetime_rebind as rebind
        from worktree_recovery_restore_slots import reclaim_directory
        result = self.producer('capture', self.work, self.archives, 'test.sh', 'renumbered-slot')
        archive = Path(result.stdout.decode().strip())
        journal = producer_engine.journal_for_archive(archive)
        with patch.dict(os.environ, self.env), patch.object(
                snapshot_engine, 'git_snapshot', side_effect=ValueError('fixture:proof-died')):
            with self.assertRaisesRegex(ValueError, 'fixture:proof-died'):
                producer_engine.check(archive)
        record = json.loads(journal.read_text())
        receipt = record['canonical_restore']
        slot = journal.parent / receipt['slot']
        live = str(journal.parent.lstat().st_dev)
        old = str(int(live) + 1)
        # Simulate the reboot: every compared identity keeps its inode number on an old device.
        for holder, key in [(record, 'directory_inode'), (record, 'output_inode')] + [
                (receipt, key) for key in receipt if key.endswith('_inode')]:
            holder[key] = f"{old}:{holder[key].split(':')[1]}"

        def sweep(boot, value):
            journal.write_text(json.dumps(value, sort_keys=True) + '\n')
            before = journal.read_bytes()
            epoch = int(journal.stat().st_mtime) + boot
            with patch.dict(os.environ, self.env), patch.object(rebind, 'boot_epoch', return_value=epoch), \
                    patch('builtins.print') as printed:
                status = reclaim_directory(journal.parent, True)
            return status, before, [call.args[0] for call in printed.call_args_list]

        mixed = json.loads(json.dumps(record))
        mixed['output_inode'] = f"{int(live) + 2}:{mixed['output_inode'].split(':')[1]}"
        for name, boot, value in (('written after boot', -60, record), ('mixed devices', 60, mixed)):
            with self.subTest(name):
                status, before, lines = sweep(boot, value)
                self.assertEqual(status, 1)
                self.assertIn(f'retained:producer:reservation-changed\t{journal.parent}', lines)
                self.assertEqual(journal.read_bytes(), before)
                self.assertTrue((slot / 'worktree').is_dir())
        status, _, lines = sweep(60, record)
        self.assertEqual((status, lines), (0, [f'removed\t{slot}']))
        self.assertFalse(os.path.lexists(slot))
        saved = json.loads(journal.read_text())
        self.assertEqual(saved['canonical_restore']['state'], 'cleaned')
        self.assertEqual(saved['directory_inode'], f'{live}:{journal.parent.lstat().st_ino}')
        self.assertEqual(saved['identity_rebinds'][0]['from_device'], old)

    def test_verification_scratch_is_bounded_and_never_blocks_retries(self):
        import fcntl
        import worktree_archive_objects as objects
        import worktree_archive_scratch as scratch_engine
        first, second = self.root / 'first-archive', self.root / 'second-archive'
        first.mkdir()
        second.mkdir()

        def scratches():
            return sorted(self.root.glob('.archive-verify-*'))

        def interrupted(archive, scratch, manifest):
            (scratch / 'evidence').write_bytes(b'interrupted verification')
            raise KeyboardInterrupt()

        # Cancellation is the caller's decision, not evidence: always removed.
        with patch.object(objects, 'verify_object_graph', side_effect=interrupted):
            with self.assertRaises(KeyboardInterrupt):
                objects.verify_in_scratch(first, {})
        self.assertEqual(scratches(), [])
        # A real failure keeps one marked copy; a retry still runs.
        with patch.object(objects, 'verify_object_graph',
                          side_effect=ValueError('fixture:failure')) as graph:
            for _attempt in range(2):
                with self.assertRaisesRegex(ValueError, 'fixture:failure'):
                    objects.verify_in_scratch(first, {})
            self.assertEqual(graph.call_count, 2)
        retained = scratches()
        self.assertEqual(len(retained), 1)
        self.assertEqual((retained[0] / '.aidevops-verify-failed').read_bytes(), b'fixture:failure\n')
        # Evidence for one archive never affects another; success supersedes it.
        with patch.object(objects, 'verify_object_graph') as graph:
            objects.verify_in_scratch(second, {})
            self.assertEqual(scratches(), retained)
            objects.verify_in_scratch(first, {})
            self.assertEqual(graph.call_count, 2)
        self.assertEqual(scratches(), [])
        # Disabled evidence retention removes failures too.
        with patch.dict(os.environ, {'AIDEVOPS_WORKTREE_VERIFY_EVIDENCE_TTL_HOURS': '0'}), \
                patch.object(objects, 'verify_object_graph', side_effect=ValueError('fixture:failure')):
            with self.assertRaises(ValueError):
                objects.verify_in_scratch(first, {})
        self.assertEqual(scratches(), [])
        # SIGKILL leftovers and legacy names are reclaimed once their grace
        # expires; live (flock-held) scratch and symlinks are never touched.
        dead = self.root / '.archive-verify-legacy1'
        fresh = self.root / ('.archive-verify-' + 'a' * 64 + '-fresh')
        live = self.root / '.archive-verify-live1'
        for path in (dead, fresh, live):
            path.mkdir()
        old = time.time() - scratch_engine.STALE_GRACE_SECONDS - 1
        for path in (dead, live):
            os.utime(path, (old, old))
        outside = self.root / 'outside-evidence'
        outside.mkdir()
        link = self.root / '.archive-verify-link1'
        link.symlink_to(outside, target_is_directory=True)
        holder = os.open(live, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(holder, fcntl.LOCK_EX)
            self.assertEqual(scratch_engine.sweep(self.root), [dead])
        finally:
            os.close(holder)
        self.assertTrue(fresh.is_dir() and live.is_dir() and link.is_symlink() and outside.is_dir())
        self.assertEqual(scratch_engine.sweep(self.root), [live])

    def test_terminated_verification_removes_its_scratch(self):
        archive = self.root / 'terminated-archive'
        archive.mkdir()
        ready = self.root / 'verification-started'
        program = ('import sys, time\n'
                   'from pathlib import Path\n'
                   'from unittest.mock import patch\n'
                   f'sys.path.insert(0, {str(Path(__file__).resolve().parents[1])!r})\n'
                   'import worktree_archive_objects as objects\n'
                   'def slow(archive, scratch, manifest):\n'
                   f'    Path({str(ready)!r}).touch()\n'
                   '    time.sleep(60)\n'
                   'with patch.object(objects, "verify_object_graph", side_effect=slow):\n'
                   f'    objects.verify_in_scratch(Path({str(archive)!r}), {{}})\n')
        process = subprocess.Popen([sys.executable, '-c', program])  # nosec B603 # fixed fixture program
        try:
            deadline = time.monotonic() + 30
            while not ready.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(ready.exists())
            self.assertEqual(len(list(self.root.glob('.archive-verify-*'))), 1)
            process.terminate()
            self.assertEqual(process.wait(timeout=30), 128 + signal.SIGTERM)
        finally:
            if process.poll() is None:
                process.kill()
        self.assertEqual(list(self.root.glob('.archive-verify-*')), [])

    def test_git_only_capture_contains_commits_and_two_patches_without_verification(self):
        self.env.pop("AIDEVOPS_WORKTREE_RECOVERY_POLICY", None)
        (self.work / "committed.txt").write_bytes(b"committed work\n")
        self.git(self.work, "add", "committed.txt")
        self.git(self.work, "commit", "-qm", "worker commit")
        head = self.git(self.work, "rev-parse", "HEAD").strip()
        (self.work / "mixed.txt").write_bytes(b"staged\n")
        (self.work / "new-staged").write_bytes(b"new staged file\n")
        (self.work / "binary.bin").write_bytes(b"\0staged\xff")
        self.git(self.work, "add", "mixed.txt", "new-staged", "binary.bin")
        self.git(self.work, "rm", "staged-delete")
        self.git(self.work, "mv", "old-name", "new-name")
        (self.work / "mixed.txt").write_bytes(b"unstaged\n")
        (self.work / "binary.bin").write_bytes(b"\0unstaged\xfe")
        (self.work / "unstaged-delete").unlink()
        (self.work / "run.sh").chmod(0o755)
        (self.work / "untracked").write_bytes(b"unique recovery data\n")
        cache = self.work / "cache.ignored"
        cache.mkdir()
        self.git(cache, "init", "-q")
        (cache / "payload").write_bytes(b"not recovery data\n")
        self.git(self.work, "config", "diff.noprefix", "true")
        self.git(self.work, "config", "color.ui", "always")
        from worktree_archive_deletions import OPTIONS, load
        options = ("--binary", "--full-index", "--no-ext-diff", "--no-textconv",
                   "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short")
        staged = self.git(self.work, "diff", "--cached", *options)
        unstaged = self.git(self.work, "diff", *options)
        # GH#36504: deletions are stored as index identities, not patch hunks.
        staged_patch = self.git(self.work, "diff", "--cached", *OPTIONS, "--diff-filter=d")
        unstaged_patch = self.git(self.work, "diff", *OPTIONS, "--diff-filter=d")
        result = self.producer("capture", self.work, self.archives, "test.sh", "git-only")
        archive = Path(result.stdout.decode().strip())
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertEqual(manifest["capture_policy"], "git-only")
        self.assertEqual(manifest["head_sha"].encode(), head)
        self.assertEqual(manifest["deletion_policy"], "compact-v1")
        self.assertEqual((archive / "staged.patch").read_bytes(), staged_patch)
        self.assertEqual((archive / "diff.patch").read_bytes(), unstaged_patch)
        deletions = load(archive)
        self.assertEqual([bytes.fromhex(entry[0]) for entry in deletions["staged"]], [b"staged-delete"])
        self.assertEqual([bytes.fromhex(entry[0]) for entry in deletions["unstaged"]], [b"unstaged-delete"])
        self.assertEqual((archive / "untracked-files.txt").read_bytes(), b"untracked\n")
        self.assertTrue((archive / "untracked.tar.gz").exists())
        self.assertFalse((archive / "git-admin.json").exists())
        self.assertIn(head + b" HEAD", self.git(self.repo, "bundle", "list-heads", str(archive / "commits.bundle")))
        record = json.loads(producer_engine.journal_for_archive(archive).read_text())
        self.assertEqual(record["phase"], "archived")
        self.assertEqual(record["source_removal_outcome"], "pending")
        rows = [json.loads(line) for line in Path(self.env["AIDEVOPS_RECOVERY_TIMING_LOG"]).read_text().splitlines()]
        commands = {row["stage"] for row in rows if row["stage"].startswith("archive-cli.")}
        self.assertEqual(commands, {"archive-cli.archive"})
        self.assertTrue(self.work.is_dir())
        self.assert_git_only_roundtrip(archive, head, options, staged, unstaged)
        (self.work / "intent-only").write_bytes(b"not staged\n")
        self.git(self.work, "add", "-N", "intent-only")
        rejected = self.producer("capture", self.work, self.archives, "test.sh", "git-only", check=False)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn(b"intent-to-add", rejected.stderr)
        self.assertTrue(self.work.is_dir())

    def assert_git_only_roundtrip(self, archive, head, options, staged, unstaged):
        # This is an external regression test, never part of archive capture.
        expected_index = self.git(self.work, "ls-files", "--stage", "-z")
        expected_status = self.git(self.work, "status", "--porcelain=v1", "--untracked-files=no")
        home = self.root / "restore-home"
        targets = self.root / "restore-worktrees"
        home.mkdir()
        targets.mkdir()
        self.env.update(HOME=str(home), AIDEVOPS_WORKTREE_BASE_DIR=str(targets),
                        AIDEVOPS_REPOS_FILE=str(home / "repos.json"),
                        WORKTREE_REGISTRY_DIR=str(home / "registry"),
                        WORKTREE_REGISTRY_DB=str(home / "registry/registry.db"))
        # Only the disposable fixture is pruned: prove restore imports the saved
        # commit from its bundle instead of borrowing an already-present object.
        base = self.git(self.repo, "rev-parse", "develop").decode().strip()
        self.git(self.repo, "update-ref", "refs/heads/feature/fixture", base)
        self.git(self.repo, "reflog", "expire", "--expire=now", "--all")
        self.git(self.repo, "gc", "--prune=now")
        missing = self.run_command("git", "-C", self.repo, "cat-file", "-e", head.decode(), check=False)
        self.assertNotEqual(missing.returncode, 0)
        restored = targets / "repo-restored"
        self.helper("restore", archive, "--target", restored)
        self.assertEqual(self.git(restored, "rev-parse", "HEAD").strip(), head)
        self.assertEqual(self.git(restored, "ls-files", "--stage", "-z"), expected_index)
        self.assertEqual(self.git(restored, "diff", "--cached", *options), staged)
        self.assertEqual(self.git(restored, "diff", *options), unstaged)
        self.assertEqual(self.git(restored, "status", "--porcelain=v1", "--untracked-files=no"), expected_status)
        for name in ("committed.txt", "mixed.txt", "binary.bin", "new-staged", "new-name", "run.sh"):
            self.assertEqual((restored / name).read_bytes(), (self.work / name).read_bytes())
        self.assertEqual((restored / "untracked").read_bytes(), b"unique recovery data\n")
        for name in ("staged-delete", "unstaged-delete", "old-name", "cache.ignored"):
            self.assertFalse((restored / name).exists())
        self.assertEqual(self.git(restored, "rev-parse", "--path-format=absolute", "--git-common-dir"),
                         self.git(self.repo, "rev-parse", "--path-format=absolute", "--git-common-dir"))

    def test_manual_cli_refuses_legacy_removal_even_with_force(self):
        scripts = Path(producer_engine.__file__).parent
        home = self.root / "home"
        home.mkdir()
        self.env.update(HOME=str(home), AIDEVOPS_DOCKER_TEARDOWN="0",
                        AIDEVOPS_WORKTREE_ARCHIVE_ROOT=str(self.archives),
                        AIDEVOPS_REPOS_FILE=str(home / "repos.json"),
                        WORKTREE_REGISTRY_DIR=str(home / "registry"),
                        WORKTREE_REGISTRY_DB=str(home / "registry/registry.db"),
                        AIDEVOPS_FULL_LOOP_CLEANUP_DIR=str(home / "receipts"),
                        AIDEVOPS_CLEANUP_LOG=str(home / "cleanup.log"),
                        GIT_OPTIONAL_LOCKS="0", GIT_CONFIG_COUNT="1",
                        GIT_CONFIG_KEY_0="diff.autoRefreshIndex", GIT_CONFIG_VALUE_0="false")
        self.run_command("bash", "-c", 'source "$1" && _init_registry_db',
                         "fixture-registry", scripts / "shared-worktree-registry.sh")
        (self.work / "mixed.txt").write_bytes(b"staged\n")
        self.git(self.work, "add", "mixed.txt")
        (self.work / "mixed.txt").write_bytes(b"unstaged\n")
        (self.work / "unique.ignored").write_bytes(b"unique ignored\n")
        (self.work / "untracked").write_bytes(b"unique untracked\n")
        before = self.snapshot(self.work)
        index = self.git(self.work, "ls-files", "--stage", "-z")
        result = self.run_command("bash", scripts / "worktree-helper.sh", "remove",
                                  self.work, "--force", cwd=self.repo, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"--force cannot override lifecycle registry checks", result.stderr)
        self.assertTrue(self.work.is_dir())
        self.assertEqual(before, self.snapshot(self.work))
        self.assertEqual(self.git(self.work, "ls-files", "--stage", "-z"), index)
        self.assertEqual((self.work / "unique.ignored").read_bytes(), b"unique ignored\n")
        self.assertIn(os.fsencode(self.work), self.git(self.repo, "worktree", "list", "--porcelain"))
        self.assertFalse(list(self.archives.rglob("manifest.json")))
        retry = self.run_command("bash", scripts / "worktree-helper.sh", "remove",
                                 self.work, "--force", cwd=self.repo, check=False)
        self.assertNotEqual(retry.returncode, 0)
        self.assertEqual(before, self.snapshot(self.work))
        self.assertFalse(list(self.archives.rglob("manifest.json")))

    def test_list_discovers_producers_without_scratch_or_legacy_entries(self):
        standalone = self.archive()
        result = self.producer("capture", self.work, self.archives, "test.sh", "list-fixture")
        archive = Path(result.stdout.decode().strip())
        manifest = (standalone / "manifest.json").read_bytes()
        for relative in (".producer-transactions/fixture/scratch/manifest.json",
                         "aidevops-worktree-cleanup-fixture/worktree/docs/manifest.json",
                         ".producer-archives/not-a-transaction/fixture__repo/1/stamp/manifest.json"):
            path = self.archives / relative
            path.parent.mkdir(parents=True)
            metadata = json.loads(manifest)
            if relative.startswith("aidevops-worktree-cleanup-"):
                metadata.update(repo="aidevops-worktree-cleanup-fixture", issue="worktree")
            path.write_text(json.dumps(metadata))
        malformed = self.archives / "fixture__repo/99/malformed/manifest.json"
        malformed.parent.mkdir(parents=True)
        malformed.write_text("[]")
        alias = self.archives / ".producer-archives" / ("a" * 64) / "fixture__repo"
        alias.parent.mkdir(parents=True)
        alias.symlink_to(standalone.parents[1], target_is_directory=True)
        rows = self.helper("list", "--output-root", self.archives).stdout.decode().splitlines()
        self.assertEqual({row.rsplit("\t", 1)[-1] for row in rows}, {str(standalone), str(archive)})
        self.assertEqual(len(rows), 2)
        filtered = self.helper("list", "--output-root", self.archives,
                               "--repo", "fixture/repo", "--issue", "1").stdout.decode().splitlines()
        self.assertEqual(len(filtered), 1)
        self.assertEqual(filtered[0].rsplit("\t", 1)[-1], str(standalone))
        self.assertTrue((archive / ".aidevops-archive-pin").is_file())

    def test_producer_transaction_round_trip_and_retry(self):
        (self.work / "mixed.txt").write_bytes(b"staged\n")
        self.git(self.work, "add", "mixed.txt")
        (self.work / "mixed.txt").write_bytes(b"unstaged\n")
        (self.work / "unique.ignored").write_bytes(b"unique ignored\n")
        (self.work / "untracked").write_bytes(b"unique untracked\n")
        result = self.producer("capture", self.work, self.archives, "test.sh", "producer-fixture")
        archive = Path(result.stdout.decode().strip())
        self.assertTrue(self.work.is_dir())
        self.assertFalse((archive / ".git").exists())
        journals = list((self.archives / ".producer-transactions").glob("*/journal.json"))
        self.assertEqual(len(journals), 1)
        journal = journals[0]
        record = json.loads(journal.read_text())
        self.assertEqual(record["phase"], "archived")
        self.assertEqual(record["source_removal_outcome"], "pending")
        self.assertFalse(list(journal.parent.glob(".restore-*")))
        self.assertFalse(list(journal.parent.glob(".cleanup-*")))
        repeat = self.producer("capture", self.work, self.archives, "test.sh", "producer-fixture")
        self.assertEqual(result.stdout, repeat.stdout)
        self.assertEqual(len(list(self.archives.rglob("manifest.json"))), 1)
        self.producer("source-matches", archive, self.work)
        self.git(self.repo, "worktree", "remove", "--force", self.work)
        self.producer("removed", archive)
        self.assertEqual(json.loads(journal.read_text())["source_removal_outcome"], "removed")
        offline = self.root / "original-repository-unavailable"
        self.repo.rename(offline)
        try:
            self.assertNotEqual(self.producer("verify", archive, check=False).returncode, 0)
        finally:
            offline.rename(self.repo)
        self.producer("verify", archive)
        restored = self.root / "independent-restore"
        self.helper("restore", archive, "--target", restored)
        self.assertEqual((restored / "mixed.txt").read_bytes(), b"unstaged\n")
        self.assertEqual(self.git(restored, "show", ":mixed.txt"), b"staged\n")
        self.assertFalse((restored / "unique.ignored").exists())
        self.assertEqual((restored / "untracked").read_bytes(), b"unique untracked\n")
        self.assertFalse((restored / ".git/objects/info/alternates").exists())

    def test_prune_expires_producer_archive_only_on_evidence(self):
        import worktree_archive_producer_retention as retention
        archive = Path(self.producer("capture", self.work, self.archives, "test.sh",
                                     "retention-fixture").stdout.decode().strip())
        journal = producer_engine.journal_for_archive(archive)
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertTrue(retention.empty_delta(manifest))
        self.assertFalse(retention.empty_delta(dict(manifest, head_sha="f" * 40)))
        prune = ["prune", "--older-than", "14d", "--max-total-size", "1K",
                 "--output-root", self.archives]
        # The source still exists: neither expiry nor the size cap may remove it.
        self.helper(*prune, "--apply")
        self.assertTrue(archive.is_dir())
        self.git(self.repo, "worktree", "remove", "--force", self.work)
        (archive / ".keep").write_bytes(b"")
        self.helper(*prune, "--apply")
        self.assertTrue(archive.is_dir())
        (archive / ".keep").unlink()
        preview = self.helper(*prune, "--dry-run")
        self.assertIn(b"empty-delta", preview.stderr)
        self.assertTrue(archive.is_dir())
        self.helper(*prune, "--apply")
        self.assertFalse(os.path.lexists(archive))
        self.assertFalse(os.path.lexists(journal.parent))
        self.assertFalse(os.path.lexists(archive.parents[2]))

    def test_producer_transaction_rejects_drift_without_duplicate(self):
        result = self.producer("capture", self.work, self.archives, "test.sh", "drift-fixture")
        archive = Path(result.stdout.decode().strip())
        (self.work / "late.txt").write_bytes(b"late data\n")
        self.assertNotEqual(self.producer("source-matches", archive, self.work, check=False).returncode, 0)
        retry = self.producer("capture", self.work, self.archives, "test.sh", "drift-fixture", check=False)
        self.assertNotEqual(retry.returncode, 0)
        self.assertIn(b"source-drift", retry.stderr)
        self.assertEqual(len(list(self.archives.rglob("manifest.json"))), 1)
        self.assertTrue((self.work / "late.txt").is_file())
        self.assertNotEqual(self.producer("removed", archive, check=False).returncode, 0)
        self.producer("verify", archive)
        manifest = archive / "manifest.json"
        manifest.write_bytes(manifest.read_bytes() + b"\n")
        self.assertNotEqual(self.producer("verify", archive, check=False).returncode, 0)
        self.assertTrue(self.work.is_dir())

    def test_producer_rejects_replaced_source_inode(self):
        self.assert_replaced_identity_rejected("path")

    def test_producer_rejects_replaced_admin_inode(self):
        self.assert_replaced_identity_rejected("admin")

    def assert_replaced_identity_rejected(self, field):
        result = self.producer("capture", self.work, self.archives, "test.sh", "identity-fixture")
        archive = Path(result.stdout.decode().strip())
        record = json.loads(producer_engine.journal_for_archive(archive).read_text())
        target = Path(record["source"]["identity"][field])
        original = target.with_name(target.name + "-original")
        target.rename(original)
        shutil.copytree(original, target, symlinks=True)
        result = self.producer("source-matches", archive, self.work, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"source-drift", result.stderr)
        self.producer("verify", archive)
        self.assertTrue(original.is_dir())
        self.assertTrue(target.is_dir())

    def test_producer_resumes_captured_archive_without_duplicate(self):
        with patch.dict(os.environ, self.env), patch.object(
                producer_engine, "allocated_bytes", side_effect=OSError("interrupted after capture")):
            with self.assertRaises(OSError):
                producer_engine.prepare(self.work, self.archives, "test.sh", "interruption-fixture")
        manifests = list(self.archives.rglob("manifest.json"))
        self.assertEqual(len(manifests), 1)
        archive = manifests[0].parent
        journal = producer_engine.journal_for_archive(archive)
        self.assertEqual(json.loads(journal.read_text())["phase"], "captured")
        self.assertNotEqual(self.producer("verify", archive, check=False).returncode, 0)
        result = self.producer("capture", self.work, self.archives, "test.sh", "interruption-fixture")
        self.assertEqual(Path(result.stdout.decode().strip()), archive)
        self.assertEqual(json.loads(journal.read_text())["phase"], "archived")
        self.assertEqual(list(self.archives.rglob("manifest.json")), manifests)
        self.assertTrue(self.work.is_dir())

    def test_producer_preserves_partial_capture_and_serializes_retry(self):
        """GH#36607: retries never reallocate over a leaked partial; only the
        guarded sweep reclaims it, after which a retry captures normally."""
        with patch.dict(os.environ, self.env):
            current, directory, output = producer_engine.reservation(self.work, self.archives)
            with producer_engine.operation_lock(directory):
                producer_engine.reserve(current, directory, output, "test.sh", "partial-fixture")
                blocked = self.producer("capture", self.work, self.archives, "test.sh", "partial-fixture", check=False)
                self.assertNotEqual(blocked.returncode, 0)
        partial = output / "owner__repo" / "unattributed" / "20260101T000000Z"
        partial.mkdir(parents=True)
        (partial / "commits.bundle").write_bytes(b"interrupted capture evidence")
        for _ in range(2):
            retry = self.producer("capture", self.work, self.archives, "test.sh", "partial-fixture", check=False)
            self.assertNotEqual(retry.returncode, 0)
            self.assertIn(b"capture-incomplete", retry.stderr)
        self.assertEqual((partial / "commits.bundle").read_bytes(), b"interrupted capture evidence")
        dry = self.producer("sweep-partials", self.archives, "dry-run")
        self.assertEqual(dry.stdout.decode(), f"would-remove\t{partial}\n")
        self.assertTrue(partial.is_dir())
        with producer_engine.operation_lock(directory):
            busy = self.producer("sweep-partials", self.archives, "apply")
        self.assertIn(b"busy", busy.stderr)
        self.assertTrue(partial.is_dir())
        swept = self.producer("sweep-partials", self.archives, "apply")
        self.assertEqual(swept.stdout.decode(), f"removed\t{partial}\n")
        self.assertEqual(list(output.iterdir()), [])
        result = self.producer("capture", self.work, self.archives, "test.sh", "partial-fixture")
        archive = Path(result.stdout.decode().strip())
        self.assertEqual(archive.parent.parent.parent, output)
        self.assertEqual(json.loads((directory / "journal.json").read_text())["phase"], "archived")
        again = self.producer("sweep-partials", self.archives, "apply")
        self.assertEqual(again.stdout, b"")
        self.assertTrue((archive / "manifest.json").is_file())
        self.assertTrue(self.work.is_dir())

    def test_producer_never_resumes_legacy_preserve_reservation(self):
        """GH#36607: a saved preserve-v1 journal cannot re-arm its refusals."""
        import hashlib
        identifier = hashlib.sha256(json.dumps(
            producer_engine.identity(self.work), sort_keys=True).encode()).hexdigest()
        legacy = self.archives / ".producer-transactions" / identifier
        producer_engine.private_directory(legacy)
        producer_engine.private_directory(self.archives / ".producer-archives" / identifier)
        producer_engine.publish(legacy / "journal.json", {
            "schema": producer_engine.SCHEMA, "phase": "reserved",
            "source": {"identity": producer_engine.identity(self.work)}, "source_bytes": 1 << 60})
        before = (legacy / "journal.json").read_bytes()
        (self.work / "empty-directory").mkdir()
        result = self.producer("capture", self.work, self.archives, "test.sh", "legacy-successor")
        archive = Path(result.stdout.decode().strip())
        successor = producer_engine.successor_identifier(identifier)
        self.assertTrue(archive.is_relative_to(self.archives / ".producer-archives" / successor))
        self.assertEqual(json.loads((archive / "manifest.json").read_text())["capture_policy"], "git-only")
        self.assertEqual((legacy / "journal.json").read_bytes(), before)
        again = self.producer("capture", self.work, self.archives, "test.sh", "legacy-successor")
        self.assertEqual(Path(again.stdout.decode().strip()), archive)

    def test_producer_refuses_unsafe_roots_and_source_aliases(self):
        for root in (self.work / "archives", self.repo / ".git/archives"):
            result = self.producer("capture", self.work, root, "test.sh", "unsafe-root", check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"unsafe-storage-root", result.stderr)
            self.assertFalse(root.exists())
        alias = self.root / "source-alias"
        alias.symlink_to(self.work, target_is_directory=True)
        result = self.producer("capture", alias, self.archives, "test.sh", "alias", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.archives.exists())
