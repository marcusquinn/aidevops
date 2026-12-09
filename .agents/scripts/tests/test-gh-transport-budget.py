# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Focused admission invariants; no network or production state access."""

import hashlib
import importlib.util
import io
import json
import os
import select
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from gh_transport_budget import (
    Budget,
    Deferred,
    admission_status,
    process_birth,
    quota_owner,
    reconcile_scope,
    scope_key,
)
from gh_transport_identity import configure_owner, resolve_owner_proof
from gh_transport_recovery import bound_credentials, note_live_window
from gh_transport_schema import BINDING_RECENCY_SECONDS, BINDING_SEEN_TRIGGER

SPEC = importlib.util.spec_from_file_location("governor", SCRIPTS / "gh-transport-governor.py")
governor = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(governor)


def headers(remaining=102, reset=2000, resource="core"):
    return {"x-ratelimit-remaining": str(remaining), "x-ratelimit-reset": str(reset),
            "x-ratelimit-resource": resource, "x-ratelimit-limit": "5000" if resource == "core" else "30"}


class ProcessBirthTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "linux", "requires Linux procfs")
    def test_linux_preserves_legacy_identity_without_subprocess(self):
        pid = os.getpid()
        ps = shutil.which("ps")
        self.assertIsNotNone(ps, "legacy identity comparison requires native ps")
        output = subprocess.check_output(  # nosec B603 -- resolved native ps, fixed options and this process's numeric PID; no shell
            [ps, "-p", str(pid), "-o", "lstart="], timeout=2, env={**os.environ, "LC_ALL": "C"},
        )
        legacy = hashlib.sha256(output.strip()).hexdigest()
        with patch.dict(os.environ, {"LC_ALL": "C"}), \
                patch("gh_process_birth.subprocess.check_output", side_effect=AssertionError("fork")):
            self.assertEqual(process_birth(pid), legacy)
            self.assertEqual(process_birth(-1), "")
            self.assertEqual(process_birth(2147483647), "")

    def test_linux_parses_binary_comm_after_final_parenthesis(self):
        stat = b"123 (odd ) \xff name) " + b" ".join([b"S"] + [b"0"] * 18 + [b"12345"])
        with patch("gh_process_birth.sys.platform", "linux"), \
                patch.dict(os.environ, {"LC_ALL": "C.UTF-8"}), \
                patch.object(Path, "read_bytes", return_value=stat), \
                patch("gh_process_birth._linux_boot_time", return_value=1000), \
                patch("gh_process_birth.os.sysconf", return_value=100):
            self.assertEqual(process_birth(123), hashlib.sha256(time.ctime(1123).encode()).hexdigest())

    def test_linux_malformed_or_unreadable_procfs_is_unknown(self):
        with patch("gh_process_birth.sys.platform", "linux"), \
                patch.dict(os.environ, {"LC_ALL": "C"}), \
                patch.object(Path, "read_bytes", return_value=b"malformed"):
            self.assertEqual(process_birth(123), "")
        with patch("gh_process_birth.sys.platform", "linux"), \
                patch.dict(os.environ, {"LC_ALL": "C"}), \
                patch.object(Path, "read_bytes", side_effect=PermissionError):
            self.assertEqual(process_birth(123), "")

    def test_linux_non_english_time_locale_keeps_legacy_ps_identity(self):
        # procps localizes lstart via LC_TIME; English-only ctime would diverge.
        for environment in ({"LC_ALL": "fr_FR.UTF-8"}, {"LC_ALL": "", "LC_TIME": "de_DE.UTF-8"}):
            with self.subTest(environment=environment), \
                    patch("gh_process_birth.sys.platform", "linux"), \
                    patch.dict(os.environ, environment), \
                    patch.object(Path, "read_bytes", side_effect=AssertionError("procfs")), \
                    patch("gh_process_birth.subprocess.check_output", return_value=b"sam. 14 nov.\n") as ps:
                self.assertEqual(process_birth(123), hashlib.sha256(b"sam. 14 nov.").hexdigest())
                self.assertEqual(ps.call_args.args[0], ["ps", "-p", "123", "-o", "lstart="])

    def test_darwin_retains_ps_identity(self):
        with patch("gh_process_birth.sys.platform", "darwin"), \
                patch("gh_process_birth.subprocess.check_output", return_value=b"  legacy\n") as ps:
            self.assertEqual(process_birth(123), hashlib.sha256(b"legacy").hexdigest())
            self.assertEqual(ps.call_args.args[0], ["ps", "-p", "123", "-o", "lstart="])


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        root = Path(os.environ.get("AIDEVOPS_TEMP_DIR", str(Path.home() / ".aidevops/.agent-workspace/tmp")))
        root.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix="gh-budget-test-", dir=root)
        self.directory = Path(self.temp.name)
        self.budget = Budget(self.directory, "owner-one")

    def tearDown(self):
        self.budget.close()
        self.temp.cleanup()

    def seed(self, remaining=102, reset=2000, resource="core"):
        token = self.budget.acquire(resource, now=1000)
        self.budget.finish(token, resource, headers(remaining, reset, resource), started=1000, now=1001)

    def test_atomic_reservations_allow_final_point_but_not_overspend(self):
        self.seed(2)
        self.budget.acquire("core", now=1002)
        other = Budget(self.directory, "owner-one")
        try:
            other.acquire("core", now=1002)
            with self.assertRaises(Deferred):
                other.acquire("core", now=1002)
        finally:
            other.close()

    def test_initialized_open_does_not_replay_schema_writes(self):
        self.assertEqual(self.budget.db.execute("PRAGMA user_version").fetchone()[0], 2)
        self.assertEqual(self.budget.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        self.budget.db.execute("BEGIN IMMEDIATE")
        try:
            other = Budget.__new__(Budget)
            other.db = sqlite3.connect(self.directory / "admission.sqlite3", timeout=0.1,
                                       isolation_level=None)
            other._ensure_schema()
            other.db.close()
        finally:
            self.budget.db.execute("ROLLBACK")

    def test_future_schema_fails_closed(self):
        self.budget.close()
        connection = sqlite3.connect(self.directory / "admission.sqlite3")
        connection.execute("PRAGMA user_version=3")
        connection.close()
        with self.assertRaisesRegex(ValueError, "schema is newer"):
            Budget(self.directory, "owner-one")
        self.budget = Budget.__new__(Budget)
        self.budget.close = lambda: None

    def test_open_budget_fails_closed_after_concurrent_schema_upgrade(self):
        connection = sqlite3.connect(self.directory / "admission.sqlite3")
        connection.execute("PRAGMA user_version=3")
        connection.close()
        with self.assertRaisesRegex(ValueError, "schema changed"), self.budget.transaction():
            pass
        self.budget.db.execute("PRAGMA user_version=2")

    def test_legacy_schema_migrates_to_wal_once(self):
        self.budget.close()
        connection = sqlite3.connect(self.directory / "admission.sqlite3")
        connection.execute("PRAGMA journal_mode=DELETE")
        connection.execute("PRAGMA user_version=1")
        connection.close()
        self.budget = Budget(self.directory, "owner-one")
        self.assertEqual(self.budget.db.execute("PRAGMA user_version").fetchone()[0], 2)
        self.assertEqual(self.budget.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")

    def test_concurrent_legacy_opens_serialize_wal_migration(self):
        self.budget.close()
        connection = sqlite3.connect(self.directory / "admission.sqlite3")
        connection.execute("PRAGMA journal_mode=DELETE")
        connection.execute("PRAGMA user_version=1")
        connection.close()

        def open_budget(index):
            budget = Budget(self.directory, f"owner-{index}")
            try:
                return (
                    budget.db.execute("PRAGMA user_version").fetchone()[0],
                    budget.db.execute("PRAGMA journal_mode").fetchone()[0],
                )
            finally:
                budget.close()

        with ThreadPoolExecutor(max_workers=6) as executor:
            results = list(executor.map(open_budget, range(6)))
        self.assertEqual(results, [(2, "wal")] * 6)
        self.budget = Budget(self.directory, "owner-one")

    def test_stale_and_missing_state_allow_only_one_observation(self):
        self.budget.acquire("core", now=1000)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1001)

    def test_unknown_completion_does_not_deadlock_bootstrap(self):
        token = self.budget.acquire("core", now=1000)
        self.budget.finish(token, "core", {}, started=1000, now=1001)
        probe = self.budget.acquire("core", now=1002)
        self.budget.finish(probe, "core", headers(), started=1002, now=1003)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 0)

    def test_expired_uncertain_debt_is_retired_before_capacity_check(self):
        self.seed(1, 1060, "search")
        for identity, started, state in (("old", 939, 1), ("boundary", 941, 1),
                                         ("live", 800, 2)):
            self.budget.db.execute(
                "INSERT INTO reservation VALUES(?,?,?,?,?,?,?,?)",
                (identity, "owner-one", "search", started, os.getpid(),
                 self.budget.birth, "other", state),
            )
        with self.assertRaisesRegex(Deferred, "capacity exhausted"):
            self.budget.acquire("search", now=1001)
        self.assertEqual({row[0] for row in self.budget.db.execute(
            "SELECT id FROM reservation")}, {"boundary", "live"})

    def test_missing_quota_expires_only_full_window_old_uncertain_debt(self):
        for identity, started in (("old", 939), ("boundary", 940)):
            self.budget.db.execute(
                "INSERT INTO reservation VALUES(?,?,?,?,?,?,?,1)",
                (identity, "owner-one", "search", started, os.getpid(),
                 self.budget.birth, "other"),
            )
        self.budget.acquire("search", now=1000)
        self.assertEqual(self.budget.db.execute(
            "SELECT COUNT(*) FROM reservation WHERE id='old'").fetchone()[0], 0)
        self.assertEqual(self.budget.db.execute(
            "SELECT COUNT(*) FROM reservation WHERE id='boundary'").fetchone()[0], 1)

    def test_stale_reset_still_retires_full_window_old_uncertain_debt(self):
        self.seed(5, 500, "search")
        for identity, started in (("old", 939), ("live", 940)):
            self.budget.db.execute(
                "INSERT INTO reservation VALUES(?,?,?,?,?,?,?,1)",
                (identity, "owner-one", "search", started, os.getpid(),
                 self.budget.birth, "other"),
            )
        self.budget.acquire("search", now=1000)
        self.assertEqual({r[0] for r in self.budget.db.execute(
            "SELECT id FROM reservation WHERE id IN ('old','live')")}, {"live"})

    def test_foreign_debt_requires_causally_later_same_owner_observation(self):
        token = self.budget.acquire("core", now=1000)
        for identity, started, credential in (("covered", 999, "same-owner"),
                                               ("concurrent", 1000, "same-owner"),
                                               ("unknown", 999, "unknown-owner")):
            self.budget.db.execute(
                "INSERT INTO reservation VALUES(?,?,?,?,?,?,?,1)",
                (identity, "owner-one", "core", started, os.getpid(),
                 self.budget.birth, credential),
            )
        with patch("gh_transport_budget.credentials_share_proven_owner",
                   side_effect=lambda directory, pair: pair[1] == "same-owner"):
            self.budget.finish(token, "core", headers(), started=1000, now=1001)
        self.assertEqual({row[0] for row in self.budget.db.execute(
            "SELECT id FROM reservation")}, {"concurrent", "unknown"})

    def test_late_header_never_increases_remaining(self):
        self.seed(150)
        token = self.budget.acquire("core", now=1002)
        self.budget.finish(token, "core", headers(4000), started=1002, now=1003)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 150)

    def test_newer_window_recovers_bound_credential_without_reserve_probe(self):
        self.seed(540, 4600)
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)",
                               ("owner-one", "core", 4600, 1020, 540))
        request = self.budget.acquire("core", now=1020)
        self.budget.finish(request, "core", headers(4999, 4700), started=1020, now=1021)
        self.assertEqual(self.budget.db.execute(
            "SELECT remaining,reset FROM quota"
        ).fetchone(), (4999, 4700))
        # A changed window starts a fresh schedule without waiting for its timer.
        self.budget.acquire("core", now=1021.1)
        self.assertEqual(self.budget.db.execute(
            "SELECT reset,remaining FROM pacing").fetchone(), (4700, 4999))

    def test_newer_window_does_not_recover_shared_owner_without_probe(self):
        self.seed(150)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2100), started=1002, now=1003)
            # The lower balance keeps its own reset epoch (GH#33701).
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (150, 2000))
            # The rejected newer window is remembered for diagnostics.
            self.assertEqual(admission_status(self.directory, "owner-one")
                             .get("stale_multi_credential_scope"), True)
        finally:
            other.close()

    def test_attributed_owner_accepts_newer_window_across_credentials(self):
        self.seed(540, 2000)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            other.attributed = True
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2200), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (4999, 2200))
        finally:
            other.close()

    def test_proven_same_login_credentials_accept_newer_window(self):
        self.seed(540, 2000)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            proof = {"GH_TOKEN": "ghp_example"}  # nosec B105
            with patch("gh_transport_identity.subprocess.run") as run:
                run.return_value = Mock(stdout=b"same-user\n")
                for credential in ("owner-one", "different-credential"):
                    self.assertTrue(resolve_owner_proof(
                        ("gh", "github.com"), credential, proof, self.directory))
            self.assertNotIn("same-user", (self.directory / "quota-owners.json").read_text())
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2200), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (4999, 2200))
        finally:
            other.close()

    def test_different_login_credentials_stay_isolated(self):
        self.seed(540, 2000)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            for credential, login in (("owner-one", b"user-a\n"), ("different-credential", b"user-b\n")):
                with patch("gh_transport_identity.subprocess.run") as run:
                    run.return_value = Mock(stdout=login)
                    resolve_owner_proof(("gh", "github.com"), credential,
                                        {"GH_TOKEN": "ghp_example"}, self.directory)  # nosec B105
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2200), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (540, 2000))
        finally:
            other.close()

    def test_installation_tokens_are_never_attributed_to_a_login(self):
        with patch("gh_transport_identity.subprocess.run") as run:
            self.assertIsNone(resolve_owner_proof(
                ("gh", "github.com"), "cred", {"GH_TOKEN": "ghs_example"}, self.directory))  # nosec B105
            run.assert_not_called()

    def retire_bindings(self, count, scope="owner-one"):
        """Bind many credentials, then age them out of the recency window."""
        retired = [f"retired-{index}" for index in range(count)]
        self.budget.db.executemany("INSERT OR REPLACE INTO binding VALUES(?,?)",
                                   [(credential, scope) for credential in retired])
        self.budget.db.executemany(
            "UPDATE binding_seen SET last_seen=? WHERE credential=?",
            [(time.time() - 2 * BINDING_RECENCY_SECONDS, credential) for credential in retired])
        return retired

    def prove_logins(self, logins):
        for credential, login in logins.items():
            with patch("gh_transport_identity.subprocess.run") as run:
                run.return_value = Mock(stdout=login)
                self.assertTrue(resolve_owner_proof(
                    ("gh", "github.com"), credential, {"GH_TOKEN": "ghp_example"},  # nosec B105
                    self.directory))

    def test_retired_bindings_do_not_pin_a_proven_owner_scope(self):
        # GH#38619: hundreds of retired fingerprints must not block convergence.
        self.seed(42, 2000)
        self.retire_bindings(200)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            self.prove_logins({"owner-one": b"same-user\n", "different-credential": b"same-user\n"})
            note_live_window(other, "core", 2200, 1001)
            before = admission_status(self.directory, "owner-one")
            self.assertEqual(before["bound_credentials"], 2)
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2200), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota").fetchone(), (4999, 2200))
            self.assertNotIn("stale_multi_credential_scope",
                             admission_status(self.directory, "owner-one"))
            # Retired rows are filtered, never deleted.
            self.assertEqual(other.db.execute("SELECT COUNT(*) FROM binding").fetchone()[0], 202)
        finally:
            other.close()

    def test_retired_bindings_never_merge_live_different_logins(self):
        self.seed(540, 2000)
        self.retire_bindings(20)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            self.prove_logins({"owner-one": b"user-a\n", "different-credential": b"user-b\n"})
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(4999, 2200), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota").fetchone(), (540, 2000))
        finally:
            other.close()

    def test_unknown_recency_and_reserved_bindings_stay_bound(self):
        retired = self.retire_bindings(2)
        self.budget.db.execute(
            "INSERT INTO reservation VALUES('debt','owner-one','core',1,?,?,?,1)",
            (os.getpid(), self.budget.birth, retired[0]))
        self.assertEqual(set(bound_credentials(self.budget)), {"owner-one", retired[0]})
        # An older writer or failed migration leaves no recency: stay conservative.
        self.budget.db.execute("DELETE FROM binding_seen WHERE credential=?", (retired[1],))
        self.assertIn(retired[1], bound_credentials(self.budget))
        self.budget.db.execute(f"DROP TRIGGER {BINDING_SEEN_TRIGGER}")
        self.budget.db.execute("DROP TABLE binding_seen")
        self.assertEqual(len(bound_credentials(self.budget)), 3)

    def test_binding_recency_migration_backfills_and_keeps_legacy_writers(self):
        self.budget.db.execute(f"DROP TRIGGER {BINDING_SEEN_TRIGGER}")
        self.budget.db.execute("DROP TABLE binding_seen")
        self.budget.db.execute("INSERT OR REPLACE INTO binding VALUES('legacy','owner-one')")
        self.budget.close()
        self.budget = Budget(self.directory, "owner-one")
        seen = dict(self.budget.db.execute("SELECT credential,last_seen FROM binding_seen"))
        self.assertEqual(set(seen), {"owner-one", "legacy"})
        self.assertGreater(seen["legacy"], time.time() - 60)
        self.assertEqual(self.budget.db.execute("PRAGMA user_version").fetchone()[0], 2)
        # Older bundles keep their positional two-column binding write.
        self.budget.db.execute("UPDATE binding_seen SET last_seen=0 WHERE credential='legacy'")
        self.budget.db.execute("INSERT OR REPLACE INTO binding VALUES('legacy','owner-one')")
        self.assertGreater(self.budget.db.execute(
            "SELECT last_seen FROM binding_seen WHERE credential='legacy'").fetchone()[0], 1)

    def test_configured_owner_file_reaches_callers_without_environment(self):
        with patch.dict(os.environ, {"AIDEVOPS_GH_TRANSPORT_STATE_DIR": str(self.directory)}):
            os.environ.pop("AIDEVOPS_GH_QUOTA_OWNER", None)
            self.assertEqual(quota_owner(), ("unresolved", False))
            self.assertEqual(configure_owner(self.directory, "a" * 64), "configured")
            self.assertEqual(oct((self.directory / "quota-owner").stat().st_mode & 0o777), "0o600")
            self.assertEqual(quota_owner(), ("a" * 64, True))
            self.assertEqual(configure_owner(self.directory, "a" * 64), "unchanged")
            with self.assertRaisesRegex(ValueError, "different GitHub quota owner"):
                configure_owner(self.directory, "b" * 64)
            with patch.dict(os.environ, {"AIDEVOPS_GH_QUOTA_OWNER": "unresolved"}):
                self.assertEqual(quota_owner(), ("unresolved", False))

    def test_set_owner_requires_every_live_binding_to_prove_the_same_login(self):
        import gh_transport_budget_cli as cli
        unresolved = scope_key("github.com", "unresolved")
        for credential in ("pat-one", "app-token"):
            Budget(self.directory, unresolved, credential).close()
        identity = ("pat-one", True, {"GH_TOKEN": "ghp_example"})  # nosec B105
        self.prove_logins({"pat-one": b"same-user\n"})
        with patch.object(cli, "credential_identity", return_value=identity):
            # A live unproven binding (for example a ghs_ token) is never merged.
            with self.assertRaisesRegex(ValueError, "not all proven"):
                cli.set_owner(self.directory)
            self.assertFalse((self.directory / "quota-owner").exists())
            self.budget.db.execute(
                "UPDATE binding_seen SET last_seen=? WHERE credential='app-token'",
                (time.time() - 2 * BINDING_RECENCY_SECONDS,))
            self.assertEqual(cli.set_owner(self.directory)["state"], "configured")
        with patch.dict(os.environ):
            os.environ.pop("AIDEVOPS_GH_QUOTA_OWNER", None)
            configured, attributed = quota_owner(self.directory)
        self.assertTrue(attributed)
        self.assertNotIn("same-user", configured)
        self.assertEqual(len(configured), 64)

    def test_shared_scope_stale_balance_expires_at_its_own_reset(self):
        # GH#33701: a sliding later reset from another unresolved credential
        # must not extend a stale low balance past its own window.
        self.seed(540, 2000)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            for now, reset in ((1002, 4600), (1500, 5100), (1990, 5590)):
                request = other.acquire("core", now=now)
                other.finish(request, "core", headers(4999, reset), started=now, now=now + 1)
                self.assertEqual(other.db.execute(
                    "SELECT remaining,reset FROM quota"
                ).fetchone(), (540, 2000))
            # After the stale window resets, one fresh observation is authoritative.
            request = other.acquire("core", now=2001)
            other.finish(request, "core", headers(4998, 5601), started=2001, now=2002)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (4998, 5601))
        finally:
            other.close()

    def test_shared_scope_lower_incoming_balance_keeps_its_own_reset(self):
        self.seed(4000, 4600)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            request = other.acquire("core", now=1002)
            other.finish(request, "core", headers(300, 3000), started=1002, now=1003)
            self.assertEqual(other.db.execute(
                "SELECT remaining,reset FROM quota"
            ).fetchone(), (300, 3000))
        finally:
            other.close()

    def test_newer_window_requires_matching_reservation_credential(self):
        self.seed(150)
        request = self.budget.acquire("core", now=1002)
        self.budget.db.execute("UPDATE reservation SET credential='other' WHERE id=?", (request,))
        self.budget.finish(request, "core", headers(4999, 2100), started=1002, now=1003)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 150)

    def test_reset_requires_a_new_response_not_a_new_allowance(self):
        self.seed(0, 1010)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1009)
        token = self.budget.acquire("core", now=1011)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1011)
        self.budget.finish(token, "core", headers(4999, 4600), started=1011, now=1012)
        self.budget.acquire("core", now=1013)

    def test_small_search_allowance_is_not_treated_as_core(self):
        self.seed(10, resource="search")
        self.budget.acquire("search", now=1002)

    def test_positive_stale_balance_is_usable_with_serialized_observation(self):
        self.seed(100)
        probe = self.budget.acquire("core", now=1061)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1061)
        self.budget.finish(probe, "core", headers(99), started=1061, now=1062)
        self.budget.acquire("core", now=1063)

    def test_continuous_responses_do_not_slide_revalidation_deadline(self):
        self.seed(763)
        for now in (1010, 1020, 1030, 1040, 1050, 1060):
            request = self.budget.acquire("core", now=now)
            self.budget.finish(request, "core", headers(4934), started=now, now=now + 0.1)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 763)
        probe = self.budget.acquire("core", now=1061)
        with self.assertRaisesRegex(Deferred, "serialized quota revalidation"):
            self.budget.acquire("core", now=1061.1)
        self.budget.finish(probe, "core", headers(4934), started=1061, now=1062)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 4934)

    def test_due_revalidation_drains_active_work_without_erasing_debt(self):
        self.seed(763)
        earlier = self.budget.acquire("core", now=1050)
        with self.assertRaisesRegex(Deferred, "serialized quota revalidation"):
            self.budget.acquire("core", now=1061)
        self.budget.finish(earlier, "core", {}, started=1050, now=1062)
        probe = self.budget.acquire("core", now=1063)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 2)
        self.budget.finish(probe, "core", headers(4934), started=1063, now=1064)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 0)

    def test_stale_live_probe_releases_ownership_but_retains_quota_debt(self):
        self.seed(763)
        probe = self.budget.acquire("core", now=1061)
        # This reservation belongs to the still-live test process.
        with self.assertRaisesRegex(Deferred, "serialized quota revalidation"):
            self.budget.acquire("core", now=1240)
        replacement = self.budget.acquire("core", now=1241)
        self.assertNotEqual(probe, replacement)
        self.assertEqual(self.budget.db.execute(
            "SELECT uncertain,started FROM reservation WHERE id=?", (probe,),
        ).fetchone(), (2, 1061))
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 2)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 763)
        with self.assertRaisesRegex(Deferred, "serialized quota revalidation"):
            self.budget.acquire("core", now=1242)
        self.budget.finish(replacement, "core", headers(4934), started=1241, now=1243)
        # A live expired executor can still resume: even later observations
        # must not clear its debt before it completes or is confirmed dead.
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 1)
        later = self.budget.acquire("core", now=1244)
        self.budget.finish(later, "core", headers(4933), started=1244, now=1245)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 1)
        self.budget.finish(probe, "core", {}, started=1061, now=1246)
        covered = self.budget.acquire("core", now=1247)
        self.budget.finish(covered, "core", headers(4932), started=1247, now=1248)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 0)

    def test_stale_live_bootstrap_allows_only_one_replacement(self):
        first = self.budget.acquire("core", now=1000)
        self.budget.acquire("core", now=1180)
        self.assertEqual(self.budget.db.execute(
            "SELECT uncertain FROM reservation WHERE id=?", (first,),
        ).fetchone()[0], 2)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1181)

    def test_expired_live_debt_becomes_coverable_after_executor_dies(self):
        # High quota keeps this debt-accounting test independent of pacing.
        first = self.budget.acquire("core", now=1000)
        replacement = self.budget.acquire("core", now=1180)
        self.budget.finish(replacement, "core", headers(4999), started=1180, now=1181)
        with patch("gh_transport_recovery.os.kill", side_effect=ProcessLookupError):
            later = self.budget.acquire("core", now=1182)
        self.assertEqual(self.budget.db.execute(
            "SELECT uncertain,started FROM reservation WHERE id=?", (first,),
        ).fetchone(), (1, 1182))
        self.budget.finish(later, "core", headers(4999), started=1182, now=1183)
        covered = self.budget.acquire("core", now=1184)
        self.budget.finish(covered, "core", headers(4999), started=1184, now=1185)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 0)

    def test_budget_diagnostics_are_opt_in_and_identity_free(self):
        self.seed(763)
        diagnostic = self.directory / "budget-transitions.jsonl"
        self.assertFalse(diagnostic.exists())
        output = io.StringIO()
        with patch.dict(os.environ, {"AIDEVOPS_GH_BUDGET_DIAGNOSTICS": "1"}), patch("sys.stderr", output):
            request = self.budget.acquire("core", now=1010)
            self.budget.finish(request, "core", headers(4934), started=1010, now=1011)
        self.assertEqual(output.getvalue(), "")
        event = json.loads(diagnostic.read_text())
        self.assertEqual(event["previous"]["remaining"], 763)
        self.assertEqual(event["incoming"]["remaining"], 4934)
        self.assertEqual(event["accepted"]["remaining"], 763)
        self.assertFalse(event["probe_recovered"])
        self.assertNotIn("owner-one", diagnostic.read_text())
        self.assertEqual(diagnostic.stat().st_mode & 0o777, 0o600)

    def test_serialized_reserve_probe_repairs_same_credential_stale_balance(self):
        self.seed(100)
        probe = self.budget.acquire("core", now=1061)
        self.budget.finish(probe, "core", headers(4999), started=1061, now=1062)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 4999)
        self.budget.acquire("core", now=1063)

    def test_reserve_probe_does_not_mix_unresolved_credential_balances(self):
        self.seed(100)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            probe = other.acquire("core", now=1061)
            other.finish(probe, "core", headers(4999), started=1061, now=1062)
            self.assertEqual(other.db.execute("SELECT remaining FROM quota").fetchone()[0], 100)
        finally:
            other.close()

    def test_configured_owner_recovers_shared_credential_balance(self):
        self.seed(100)
        other = Budget(self.directory, "owner-one", "different-credential", attributed=True)
        try:
            probe = other.acquire("core", now=1061)
            other.finish(probe, "core", headers(4999), started=1061, now=1062)
            self.assertEqual(other.db.execute("SELECT remaining FROM quota").fetchone()[0], 4999)
        finally:
            other.close()

    def test_configured_owner_alias_cannot_recover_before_reconciliation(self):
        self.seed(100)
        other = Budget(self.directory, "owner-one", "different-credential")
        configured = Budget(self.directory, "configured", "owner-one", attributed=True)
        try:
            self.assertFalse(configured.attributed)
            probe = configured.acquire("core", now=1061)
            configured.finish(probe, "core", headers(4999), started=1061, now=1062)
            self.assertEqual(configured.db.execute("SELECT remaining FROM quota").fetchone()[0], 100)
        finally:
            configured.close()
            other.close()

    def test_status_marks_legacy_configured_alias_for_reconciliation(self):
        from gh_transport_budget import admission_status
        self.seed(100)
        configured = Budget(self.directory, "configured", "owner-one", attributed=True)
        try:
            status = admission_status(self.directory, "configured", attributed=True)
            self.assertEqual(status["ambiguity"], "configured_owner_requires_reconciliation")
            self.assertEqual(status["reconcile_command"],
                             "python3 .agents/scripts/gh_transport_budget.py reconcile")
        finally:
            configured.close()

    def test_reconcile_requires_quiescence_without_mutating_state(self):
        self.seed(100)
        self.budget.acquire("core", now=1002)
        before = list(self.budget.db.execute("SELECT * FROM quota"))
        with self.assertRaisesRegex(Deferred, "no active or uncertain"):
            reconcile_scope(self.directory, "owner-one", "configured", now=1003)
        self.assertEqual(before, list(self.budget.db.execute("SELECT * FROM quota")))

    def test_reconcile_refuses_uncertain_reservation(self):
        self.seed(100)
        request = self.budget.acquire("core", now=1002)
        self.budget.finish(request, "core", {}, started=1002, now=1003)
        with self.assertRaisesRegex(Deferred, "no active or uncertain"):
            reconcile_scope(self.directory, "owner-one", "configured", now=1004)
        self.assertEqual(self.budget.db.execute(
            "SELECT uncertain FROM reservation"
        ).fetchone()[0], 1)

    def test_reconcile_preserves_cooldown_then_serializes_bootstrap(self):
        self.seed(100)
        self.budget.db.execute("UPDATE quota SET blocked_until=1100")
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)",
                               ("owner-one", "core", 2000, 1090, 100))
        result = reconcile_scope(self.directory, "owner-one", "configured", now=1061)
        self.assertEqual(result["state"], "reconciled")
        configured = Budget(self.directory, "configured", "owner-one", attributed=True)
        try:
            with self.assertRaisesRegex(Deferred, "server resource cooldown"):
                configured.acquire("core", now=1099)
            probe = configured.acquire("core", now=1100)
            with self.assertRaisesRegex(Deferred, "authoritative quota observation"):
                configured.acquire("core", now=1100)
            configured.finish(probe, "core", headers(4999, 2000), started=1100, now=1101)
            self.assertEqual(configured.db.execute(
                "SELECT remaining FROM quota WHERE scope='configured'"
            ).fetchone()[0], 4999)
            self.assertEqual(configured.db.execute("SELECT COUNT(*) FROM pacing").fetchone()[0], 0)
        finally:
            configured.close()

    def test_reconcile_reverses_alias_once_and_preserves_other_scope(self):
        self.seed(100)
        other = Budget(self.directory, "owner-one", "different-credential")
        independent = Budget(self.directory, "independent")
        try:
            independent_token = independent.acquire("core", now=1000)
            independent.finish(independent_token, "core", headers(77), started=1000, now=1001)
        finally:
            other.close()
            independent.close()
        result = reconcile_scope(self.directory, "owner-one", "configured", now=1061)
        self.assertEqual(result["bindings_rebound"], 2)
        self.assertEqual(reconcile_scope(
            self.directory, "owner-one", "configured", now=1062
        )["state"], "already_reconciled")
        with self.assertRaisesRegex(ValueError, "different configured owner"):
            reconcile_scope(self.directory, "owner-one", "different-owner", now=1063)
        self.assertEqual(self.budget._root("owner-one"), "configured")
        self.assertEqual(self.budget.db.execute(
            "SELECT remaining FROM quota WHERE scope='independent'"
        ).fetchone()[0], 77)

    def test_status_reports_unresolved_credential_ambiguity_without_identity(self):
        from gh_transport_budget import admission_status
        self.seed(100)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            with patch("gh_transport_recovery.time.time", return_value=1002):
                status = admission_status(self.directory, "owner-one")
            self.assertEqual(status["ambiguity"], "unresolved_scope_has_multiple_credentials")
            self.assertEqual(status["bound_credentials"], 2)
            self.assertIn("gh_transport_budget.py reconcile", status["reconcile_command"])
            self.assertNotIn("different-credential", str(status))
        finally:
            other.close()

    def test_reserve_probe_never_spends_exhaustion_or_uncertain_last_point(self):
        self.seed(1)
        final = self.budget.acquire("core", now=1061)
        self.budget.finish(final, "core", {}, started=1061, now=1062)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1063)

    def test_failed_probe_keeps_debt_and_recovery_cadence(self):
        self.seed(100)
        probe = self.budget.acquire("core", now=1061)
        self.budget.finish(probe, "core", {}, started=1061, now=1062)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 1)
        request = self.budget.acquire("core", now=1120)
        self.budget.finish(request, "core", headers(4999), started=1120, now=1121)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 100)

    def test_scope_and_resource_isolation(self):
        self.seed(0)
        other = Budget(self.directory, "owner-two")
        try:
            other.acquire("core", now=1002)
            self.budget.acquire("search", now=1002)
        finally:
            other.close()

    def test_alias_merge_preserves_probe_cadence_and_shared_owner_uncertainty(self):
        self.seed(100)
        other = Budget(self.directory, "owner-two", "credential-two")
        token = other.acquire("core", now=1000)
        other.finish(token, "core", headers(100), started=1000, now=1001)
        probe = other.acquire("core", now=1061)
        other.finish(probe, "core", {}, started=1061, now=1062)
        merged = Budget(self.directory, "owner-two", "owner-one")
        try:
            probe = merged.acquire("core", now=1121)
            merged.finish(probe, "core", headers(4999), started=1121, now=1122)
            self.assertEqual(merged.db.execute("SELECT remaining FROM quota").fetchone()[0], 100)
        finally:
            other.close()
            merged.close()

    def test_non_probe_with_matching_timestamp_cannot_restore_balance(self):
        self.seed(100)
        probe = self.budget.acquire("core", now=1061)
        self.budget.db.execute("UPDATE revalidation SET reservation_id='different-reservation'")
        self.budget.finish(probe, "core", headers(4999), started=1061, now=1062)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 100)

    def test_status_is_read_only_and_omits_identity(self):
        from gh_transport_budget import admission_status
        with patch("gh_transport_budget.time.time", return_value=1002):
            self.seed(100)
            before = self.budget.db.total_changes
            status = admission_status(self.directory, "owner-one")
            self.assertEqual(status["state"], "available")
            self.assertEqual(status["remaining"], 100)
            self.assertEqual(status["floor"], 0)
            self.assertEqual(before, self.budget.db.total_changes)
            self.assertNotIn("owner-one", str(status))
            self.assertEqual(admission_status(self.directory / "absent", "owner-one"), {"state": "unknown"})

    def test_token_rotation_does_not_invent_a_quota_owner(self):
        with patch.dict(os.environ, {"GH_TOKEN": "fixture-one"}):
            first = scope_key("github.com")
        with patch.dict(os.environ, {"GH_TOKEN": "fixture-two"}):
            self.assertEqual(first, scope_key("github.com"))

    def test_quota_owner_requires_explicit_valid_attribution(self):
        isolated = {"AIDEVOPS_GH_TRANSPORT_STATE_DIR": str(self.directory)}
        with patch.dict(os.environ, isolated, clear=True):
            self.assertEqual(quota_owner(), ("unresolved", False))
        with patch.dict(os.environ, {"AIDEVOPS_GH_QUOTA_OWNER": "account-one"}):
            self.assertEqual(quota_owner(), ("account-one", True))
        with (patch.dict(os.environ, {"AIDEVOPS_GH_QUOTA_OWNER": "x" * 257}),
              self.assertRaisesRegex(ValueError, "invalid GitHub quota owner")):
            quota_owner()

    def test_reconcile_cli_bootstraps_configured_owner(self):
        root = Path(os.environ.get(
            "AIDEVOPS_TEMP_DIR", str(Path.home() / ".aidevops/.agent-workspace/tmp")
        ))
        with tempfile.TemporaryDirectory(prefix="gh-budget-cli-", dir=root) as temp:
            directory = Path(temp)
            unresolved = scope_key("github.com", "unresolved")
            owner = scope_key("github.com", "account-one")
            first = Budget(directory, unresolved, "credential-one")
            second = Budget(directory, unresolved, "credential-two")
            try:
                token = first.acquire("core", now=1000)
                first.finish(token, "core", headers(100), started=1000, now=1001)
            finally:
                first.close()
                second.close()
            environment = {**os.environ, "AIDEVOPS_GH_QUOTA_OWNER": "account-one",
                           "AIDEVOPS_GH_TRANSPORT_STATE_DIR": str(directory)}
            result = subprocess.run(
                [sys.executable, str(SCRIPTS / "gh_transport_budget.py"), "reconcile"],
                check=True, capture_output=True, text=True, env=environment,
            )
            self.assertEqual(json.loads(result.stdout)["state"], "reconciled")
            configured = Budget(directory, owner, "credential-one", attributed=True)
            try:
                self.assertTrue(configured.attributed)
                configured.acquire("core", now=1061)
            finally:
                configured.close()

    def test_owner_configuration_cannot_split_one_credential_budget(self):
        self.seed(0)
        other = Budget(self.directory, "new-owner-name", "owner-one")
        try:
            with self.assertRaises(Deferred):
                other.acquire("core", now=1002)
            with self.assertRaises(Deferred):
                self.budget.acquire("core", now=1002)
        finally:
            other.close()

    def test_other_credential_response_cannot_erase_unknown_spend(self):
        self.seed(4999)
        reservation = self.budget.acquire("core", now=1002)
        self.budget.finish(reservation, "core", {}, started=1002, now=1003)
        other = Budget(self.directory, "owner-one", "different-credential")
        try:
            probe = other.acquire("core", now=1004)
            other.finish(probe, "core", headers(4998), started=1004, now=1005)
            self.assertEqual(other.db.execute("SELECT COUNT(*) FROM reservation").fetchone()[0], 1)
        finally:
            other.close()

    def test_uncertain_execution_keeps_debt(self):
        self.seed(2)
        token = self.budget.acquire("core", now=1002)
        self.budget.finish(token, "core", {}, started=1002, now=1003)
        self.budget.acquire("core", now=1004)
        with self.assertRaises(Deferred):
            self.budget.acquire("core", now=1004)

    def test_concurrency_ceiling_holds_under_even_pacing(self):
        self.seed(4999, reset=1500)
        # About 0.1s per point to reset; 0.12s spacing stays on schedule.
        for i in range(100):
            self.budget.acquire("core", now=1002 + i * 0.12)
        with self.assertRaisesRegex(Deferred, "secondary ceiling"):
            self.budget.acquire("core", now=1014)
        with self.assertRaisesRegex(Deferred, "secondary ceiling"):
            self.budget.acquire("search", now=1014)

    def test_full_quota_allows_bounded_burst_then_even_spacing(self):
        self.seed(5000, reset=4600)
        for _ in range(10):
            self.budget.acquire("core", now=1002)
        with self.assertRaisesRegex(Deferred, "time to reset divided by remaining") as result:
            self.budget.acquire("core", now=1002)
        # Interval = seconds to reset / usable points (3598 / 4990).
        self.assertAlmostEqual(result.exception.retry_at, 1002 + 3598 / 4990, delta=0.01)
        self.budget.acquire("core", now=result.exception.retry_at)

    def test_scarce_quota_spaces_each_admission_until_reset(self):
        self.seed(100, reset=2000)
        request = self.budget.acquire("core", now=1002)
        self.budget.finish(request, "core", headers(99), started=1002, now=1003)
        with self.assertRaisesRegex(Deferred, "time to reset divided by remaining") as result:
            self.budget.acquire("core", now=1004)
        # A scarce window has no burst allowance: 998s / 100 points.
        self.assertAlmostEqual(result.exception.retry_at, 1002 + 998 / 100, delta=0.01)
        # The same available quota is sufficient when reset is imminent.
        self.budget.db.execute("UPDATE quota SET reset=1013")
        self.budget.acquire("core", now=1004)

    def test_free_response_refunds_pacing_slot_but_paid_does_not(self):
        self.seed(100, reset=2000)
        pacing = "SELECT retry_at FROM pacing"
        request = self.budget.acquire("core", now=1002)
        charged = self.budget.db.execute(pacing).fetchone()[0]
        self.assertGreater(charged, 1002)
        history = self.budget.db.execute("SELECT COUNT(*) FROM admission_history").fetchone()[0]
        self.budget.finish(request, "core", headers(99), started=1002, now=1002)
        self.assertEqual(self.budget.db.execute(pacing).fetchone()[0], charged)
        request = self.budget.acquire("core", now=1013)
        charged = self.budget.db.execute(pacing).fetchone()[0]
        # Free: the slot is returned, clamped to now; secondary history stays.
        self.budget.finish(request, "core", headers(99), started=1013, now=1013, free=True)
        refunded = self.budget.db.execute(pacing).fetchone()[0]
        self.assertAlmostEqual(refunded, max(1013, charged - 987 / 99), delta=0.2)
        self.assertGreaterEqual(refunded, 1013)
        self.assertEqual(self.budget.db.execute("SELECT COUNT(*) FROM admission_history").fetchone()[0],
                         history + 1)
        # Invalid headers never refund and never create a pacing row.
        request = self.budget.acquire("core", now=1030)
        charged = self.budget.db.execute(pacing).fetchone()[0]
        self.budget.finish(request, "core", {}, started=1030, now=1030, free=True)
        self.assertEqual(self.budget.db.execute(pacing).fetchone()[0], charged)

    def test_free_refund_returns_only_charged_interval(self):
        self.seed(5000, reset=4600)
        pacing = "SELECT retry_at FROM pacing"
        requests = [self.budget.acquire("core", now=1002) for _ in range(10)]
        before = self.budget.db.execute(pacing).fetchone()[0]
        self.budget.finish(requests[-1], "core", headers(100), started=1002, now=1003, free=True)
        after = self.budget.db.execute(pacing).fetchone()[0]
        self.assertLessEqual(after, before)
        self.assertLess(before - after, 1)

    def test_delivery_below_floor_refunds_charged_slot(self):
        self.seed(3, reset=2000)
        with patch.dict(os.environ, {"AIDEVOPS_GH_ADMISSION_CLASS": "delivery"}):
            request = self.budget.acquire("core", now=1002)
            charged = self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0]
            self.assertGreater(charged, 1003)
            self.budget.finish(request, "core", headers(3), started=1002, now=1003, free=True)
        self.assertLess(self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0], charged)

    def test_delivery_class_skips_pacing_only_above_floor(self):
        # GH#37570: worker-bus relay reads must not starve behind bulk demand.
        self.seed(5000, reset=4600)
        for _ in range(10):
            self.budget.acquire("core", now=1002)
        slot = self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0]
        with self.assertRaisesRegex(Deferred, "time to reset divided by remaining"):
            self.budget.acquire("core", now=1002)
        with patch.dict(os.environ, {"AIDEVOPS_GH_ADMISSION_CLASS": "delivery"}):
            self.budget.acquire("core", now=1002)
            # Delivery admissions leave the shared bulk schedule untouched.
            self.assertEqual(self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0], slot)
            # Below a quarter of the window (1249 usable < 1250), delivery is paced.
            self.budget.db.execute("UPDATE quota SET remaining=1260")
            with self.assertRaisesRegex(Deferred, "time to reset divided by remaining"):
                self.budget.acquire("core", now=1002)
            # GH#42273: late in a healthy window (600s left -> scaled floor 209),
            # delivery keeps priority above the scaled floor and paces below it.
            self.budget.db.execute("UPDATE quota SET remaining=679, reset=1602")
            self.budget.db.execute("UPDATE pacing SET reset=1602")
            self.budget.acquire("core", now=1002)
            self.budget.db.execute("UPDATE quota SET remaining=150, reset=1602")
            with self.assertRaisesRegex(Deferred, "time to reset divided by remaining"):
                self.budget.acquire("core", now=1002)

    def test_background_class_gets_no_burst_headroom(self):
        # GH#42273: background scanners pace strictly on-schedule so they never
        # consume the burst buffer ahead of interactive or merge traffic.
        self.seed(5000, reset=4600)
        self.budget.acquire("core", now=1002)
        with patch.dict(os.environ, {"AIDEVOPS_GH_ADMISSION_CLASS": "background"}):
            with self.assertRaisesRegex(Deferred, "time to reset divided by remaining"):
                self.budget.acquire("core", now=1002)
        # Ordinary callers still retain burst slots in the same window.
        self.budget.acquire("core", now=1002)

    def test_external_burn_widens_governed_pacing_interval(self):
        # GH#42273: observed non-governed spend inside a window widens interval
        # so governed + ungoverned burn stays within the hourly limit.
        self.seed(5000, reset=4600)
        first = self.budget.acquire("core", now=1002)
        self.budget.finish(first, "core", headers(4999, reset=4600), started=1002, now=1002)
        # 120s later: 99 points gone while only 1 governed paid call ran after baseline
        # -> 98 ungoverned pts in 120s (~0.817 pts/s), projecting ~2842 pts over 3478s.
        second = self.budget.acquire("core", now=1122)
        self.budget.finish(second, "core", headers(4900, reset=4600), started=1122, now=1122)
        # Free 304 responses never inflate governed paid counts.
        third = self.budget.acquire("core", now=1125)
        self.budget.finish(third, "core", headers(4900, reset=4600), started=1125, now=1125, free=True)
        # Clear pacing slot to inspect one fresh interval under external burn.
        self.budget.db.execute("DELETE FROM pacing")
        fourth = self.budget.acquire("core", now=1126)
        charged = self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0] - 1126
        unadjusted = (4600 - 1126) / 4900
        self.assertGreater(charged, unadjusted * 1.8)
        # A new reset window resets the external-burn baseline cleanly.
        self.budget.finish(fourth, "core", headers(5000, reset=8200), started=4604, now=4605)
        probe = self.budget.acquire("core", now=4606)
        self.budget.finish(probe, "core", headers(4999, reset=8200), started=4606, now=4606)
        self.budget.acquire("core", now=4607)
        reset_charged = self.budget.db.execute("SELECT retry_at FROM pacing").fetchone()[0] - 4607
        self.assertAlmostEqual(reset_charged, (8200 - 4607) / 4999, delta=0.01)

    def test_healthy_demand_does_not_force_sustainable_rate_when_unneeded(self):
        self.seed(4999)
        self.budget.db.executemany("INSERT INTO admission_history VALUES(?,?,?)", [
            ("owner-one", "core", 1001 + i) for i in range(11)
        ])
        self.budget.acquire("core", now=1012)

    def test_saved_slot_survives_reopen_with_long_reset_window(self):
        self.seed(4999, reset=80000)
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)",
                               ("owner-one", "core", 80000, 1200, 4999))
        other = Budget(self.directory, "owner-one")
        try:
            # 79k seconds / 4999 points is about 16s; a slot 188s ahead is
            # beyond the ten-point burst allowance in any process.
            with self.assertRaisesRegex(Deferred, "time to reset divided by remaining") as result:
                other.acquire("core", now=1012)
            retry_at = result.exception.retry_at
            # The returned time is admissible: slot - 9 * interval at that time.
            self.assertAlmostEqual(retry_at, 1200 - 9 * (80000 - retry_at) / 4999, delta=1e-6)
            other.acquire("core", now=retry_at)
        finally:
            other.close()

    def test_long_pacing_deadline_survives_history_expiry_and_process_reopen(self):
        self.seed(4)
        first = self.budget.acquire("core", now=1012)
        self.budget.finish(first, "core", headers(3), started=1012, now=1013)
        with self.assertRaises(Deferred) as paced:
            self.budget.acquire("core", now=1014)
        retry_at = paced.exception.retry_at
        self.assertAlmostEqual(retry_at, 1012 + 988 / 4, delta=0.01)
        other = Budget(self.directory, "owner-one")
        try:
            # A recent refresh attempt retains the pacing deadline on reopen.
            other.db.execute("UPDATE revalidation SET started=1090")
            with self.assertRaises(Deferred) as later:
                other.acquire("core", now=1100)
            self.assertEqual(later.exception.retry_at, retry_at)
            other.db.execute("UPDATE revalidation SET started=?", (retry_at - 10,))
            request = other.acquire("core", now=retry_at)
            other.finish(request, "core", headers(2), started=retry_at, now=retry_at + 0.1)
            with self.assertRaises(Deferred):
                other.acquire("core", now=retry_at + 1)
            # An actual increase in authoritative quota clears stale pacing.
            other.db.execute("UPDATE quota SET remaining=4999")
            other.acquire("core", now=retry_at + 2)
        finally:
            other.close()

    def test_stale_pacing_allows_serialized_header_refresh_before_deadline(self):
        self.seed(3)
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)",
                               ("owner-one", "core", 2000, 1900, 3))
        request = self.budget.acquire("core", now=1061)
        with self.assertRaisesRegex(Deferred, "serialized quota revalidation"):
            self.budget.acquire("core", now=1061)
        self.budget.finish(request, "core", headers(5000), started=1061, now=1062)
        self.assertEqual(self.budget.db.execute("SELECT remaining FROM quota").fetchone()[0], 5000)
        self.budget.acquire("core", now=1063)
        # The higher authoritative balance replaced the stale 1900 deadline.
        reset, slot, remaining = self.budget.db.execute(
            "SELECT reset,retry_at,remaining FROM pacing").fetchone()
        self.assertEqual((reset, remaining), (2000, 5000))
        self.assertLess(slot, 1064)

    def test_stale_pacing_refresh_keeps_secondary_and_server_limits(self):
        self.seed(3)
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)",
                               ("owner-one", "core", 2000, 1900, 3))
        self.budget.db.executemany("INSERT INTO admission_history VALUES(?,?,?)",
                                  [("owner-one", "core", 1060)] * 900)
        with self.assertRaisesRegex(Deferred, "secondary ceiling"):
            self.budget.acquire("core", now=1061)
        self.budget.db.execute("UPDATE quota SET blocked_until=1200")
        with self.assertRaisesRegex(Deferred, "server resource cooldown"):
            self.budget.acquire("core", now=1061)

    def test_pacing_cannot_withhold_the_last_primary_point(self):
        self.seed(1)
        self.budget.db.execute("INSERT INTO pacing VALUES(?,?,?,?,?)", ("owner-one", "core", 2000, 1900, 2))
        self.budget.acquire("core", now=1002)

    def test_normal_read_queues_for_pacing_longer_than_two_seconds(self):
        budget = Mock()
        budget.acquire.side_effect = [Deferred("paced", retryable=True, retry_at=1004), "permit"]
        with patch.dict(os.environ, {"AIDEVOPS_GH_READ_TIMEOUT": "15"}), \
                patch.object(governor.time, "time", return_value=1000), \
                patch.object(governor.time, "sleep") as sleep:
            self.assertEqual(governor._acquire(budget, "core"), "permit")
            sleep.assert_called_once_with(4)
        self.assertEqual(budget.acquire.call_count, 2)

    def test_pacing_outside_read_deadline_defers_without_sleep_or_http(self):
        budget = Mock()
        budget.acquire.side_effect = Deferred("paced", retryable=True, retry_at=1060)
        with patch.dict(os.environ, {"AIDEVOPS_GH_READ_TIMEOUT": "15"}), \
                patch.object(governor.time, "time", return_value=1000), \
                patch.object(governor.time, "sleep") as sleep:
            with self.assertRaises(Deferred):
                governor._acquire(budget, "core")
            sleep.assert_not_called()
        self.assertEqual(budget.acquire.call_count, 1)

    def _acquire_with_deadlines(self, retry_at, **deadlines):
        """GH#42355: run one paced admission at wall time 1000 under deadlines."""
        budget = Mock()
        budget.acquire.side_effect = [Deferred("paced", retryable=True, retry_at=retry_at), "permit"]
        environment = {"AIDEVOPS_GH_READ_TIMEOUT": "15", "AIDEVOPS_GH_CALL_DEADLINE_EPOCH": "",
                       "AIDEVOPS_GH_DEADLINE_EPOCH": "", "AIDEVOPS_GH_CALL_STARTED_EPOCH": "", **deadlines}
        with patch.dict(os.environ, environment), \
                patch.object(governor.time, "time", return_value=1000), \
                patch.object(governor.time, "sleep") as sleep:
            try:
                result = governor._acquire(budget, "core")
            except Deferred:
                result = None
        return result, sleep, budget.acquire.call_count

    def test_tight_call_deadline_defers_without_sleep_or_http(self):
        result, sleep, calls = self._acquire_with_deadlines(
            1004, AIDEVOPS_GH_CALL_DEADLINE_EPOCH="1008")
        self.assertIsNone(result)
        sleep.assert_not_called()
        self.assertEqual(calls, 1)

    def test_tight_aggregate_deadline_defers_without_sleep_or_http(self):
        result, sleep, calls = self._acquire_with_deadlines(
            1002, AIDEVOPS_GH_DEADLINE_EPOCH="1006.5")
        self.assertIsNone(result)
        sleep.assert_not_called()
        self.assertEqual(calls, 1)

    def test_elapsed_call_startup_counts_against_pacing_budget(self):
        # Eight seconds already spent (startup, identity, an earlier invocation)
        # leave two of the ten pacing seconds, so a four-second wait defers.
        result, sleep, calls = self._acquire_with_deadlines(
            1004, AIDEVOPS_GH_CALL_STARTED_EPOCH="992")
        self.assertIsNone(result)
        sleep.assert_not_called()
        self.assertEqual(calls, 1)

    def test_generous_deadlines_preserve_pacing_queue(self):
        result, sleep, calls = self._acquire_with_deadlines(
            1004, AIDEVOPS_GH_CALL_DEADLINE_EPOCH="1100", AIDEVOPS_GH_DEADLINE_EPOCH="1200",
            AIDEVOPS_GH_CALL_STARTED_EPOCH="999.5")
        self.assertEqual(result, "permit")
        sleep.assert_called_once_with(4)
        self.assertEqual(calls, 2)

    def test_invalid_deadlines_are_ignored(self):
        result, sleep, _ = self._acquire_with_deadlines(
            1004, AIDEVOPS_GH_CALL_DEADLINE_EPOCH="nan", AIDEVOPS_GH_DEADLINE_EPOCH="soon",
            AIDEVOPS_GH_CALL_STARTED_EPOCH="5000")
        self.assertEqual(result, "permit")
        sleep.assert_called_once_with(4)

    def test_zero_read_timeout_leaves_no_pacing_allowance(self):
        result, sleep, calls = self._acquire_with_deadlines(1004, AIDEVOPS_GH_READ_TIMEOUT="0")
        self.assertIsNone(result)
        sleep.assert_not_called()
        self.assertEqual(calls, 1)

    def test_spent_call_deadline_defers_before_admission(self):
        result, sleep, calls = self._acquire_with_deadlines(
            1000, AIDEVOPS_GH_CALL_DEADLINE_EPOCH="1004")
        self.assertIsNone(result)
        sleep.assert_not_called()
        self.assertEqual(calls, 0)

    def test_native_child_is_bounded_by_explicit_call_deadline(self):
        with patch.dict(os.environ, {"AIDEVOPS_GH_CALL_DEADLINE_EPOCH": "", "AIDEVOPS_GH_DEADLINE_EPOCH": ""}):
            self.assertEqual(governor._native_timeout(governor.call_deadline()), 90)
        self.assertEqual(governor._native_timeout(time.time() - 30), 1)
        # Cleanup time is reserved inside the deadline, before the wrapper kill.
        self.assertAlmostEqual(governor._native_timeout(time.time() + 13), 10, delta=0.5)
        started = time.monotonic()
        with patch.dict(os.environ, {"AIDEVOPS_GH_CALL_DEADLINE_EPOCH": str(time.time() + 1)}), \
                patch.object(governor.sys, "stderr", io.StringIO()) as stderr:
            rc = governor.execute(sys.executable, ["-c", "import time; time.sleep(30)"],
                                  subprocess.DEVNULL, os.environ.copy(), subprocess.DEVNULL)
        self.assertEqual(rc, 124)
        self.assertIn("timed out", stderr.getvalue())
        self.assertLess(time.monotonic() - started, 10)

    def test_secondary_point_window_is_shared_but_primary_demand_is_not(self):
        self.seed(4999)
        self.budget.db.executemany("INSERT INTO admission_history VALUES(?,?,?)", [
            ("owner-one", "core", 1001) for _ in range(900)
        ])
        with self.assertRaisesRegex(Deferred, "secondary ceiling"):
            self.budget.acquire("search", now=1002)
        self.budget.acquire("search", now=1062)

    def test_retry_after_remains_binding_with_available_primary_quota(self):
        self.seed(4999)
        request = self.budget.acquire("core", now=1002)
        self.budget.finish(request, "core", {**headers(4998), "retry-after": "42"},
                           started=1002, now=1003)
        with self.assertRaisesRegex(Deferred, "server resource cooldown") as result:
            self.budget.acquire("core", now=1044)
        self.assertEqual(result.exception.retry_at, 1045)
        self.budget.acquire("core", now=1045)

    def test_search_final_point_is_not_a_permanent_reserve(self):
        self.seed(1, resource="search")
        self.budget.acquire("search", now=1002)
        with self.assertRaises(Deferred):
            self.budget.acquire("search", now=1002)

    def test_unsupported_cached_and_opaque_shapes_remain_native(self):
        for args in (["api", "graphql"], ["api", "rate_limit"],
                     ["api", "user", "--cache", "1h"],
                     ["api", "user", "--paginate"],
                     ["api", "user", "-H", "X-Gh-Cache-Ttl: 1h"],
                     ["api", "user", "-H", "Authorization: fixture"],
                     ["api", "user", "-X", "POST"],
                     ["api", "user", "-f", "value=one"],
                     ["api", "user", "--input", "/dev/fd/9"],
                     ["api", "user", "-X", "GET", "-F", "q=@/dev/fd/9"],
                     ["api", "//foreign.invalid/user"],
                     ["pr", "checks", "--watch"]):
            self.assertIsNone(governor.request_shape(args))

    def test_read_parameters_do_not_change_method_or_authority(self):
        with patch.dict(os.environ, {"GH_HOST": "github.com", "GH_DEBUG": ""}):
            self.assertIsNotNone(governor.request_shape(
                ["api", "repos/owner/repo/issues?since=2026-09-04T00:00:00Z"]
            ))
            self.assertIsNotNone(governor.request_shape(
                ["api", "user", "--method", "GET", "-f", "value=one"]
            ))

    def test_native_child_uses_the_hashed_credential_without_parent_export(self):
        with patch.dict(os.environ, {}, clear=True), patch(
            "gh_transport_budget.subprocess.check_output", return_value=b"fixture-credential\n"
        ):
            fingerprint, authenticated, environment = governor.credential_identity("fixture-gh", "github.com")
            self.assertTrue(authenticated and len(fingerprint) == 64)
            self.assertTrue(environment.get("GH_TOKEN") == "fixture-credential")
            self.assertNotIn("GH_TOKEN", os.environ)

    def test_header_split_preserves_binary_body(self):
        body = b"\x00body\r\nHTTP/1.1 body text\n"
        stream = io.BytesIO(b"HTTP/2.0 200 OK\r\nX-Ratelimit-Remaining: 12\r\n\r\n" + body)
        status, values, offset = governor.included_headers(stream)
        self.assertEqual(status, 200)
        self.assertEqual(values["x-ratelimit-remaining"], "12")
        stream.seek(offset)
        self.assertEqual(stream.read(), body)

    def test_signal_during_native_wait_exits_and_reaps_child(self):
        script = (
            "import importlib.util, os, signal, sys\n"
            f"sys.path.insert(0, {str(SCRIPTS)!r})\n"
            f"spec = importlib.util.spec_from_file_location('governor', {str(SCRIPTS / 'gh-transport-governor.py')!r})\n"
            "governor = importlib.util.module_from_spec(spec)\n"
            "spec.loader.exec_module(governor)\n"
            "for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):\n"
            "    signal.signal(sig, governor.interrupted)\n"
            "child_code = 'import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(os.getpid(), flush=True); time.sleep(60)'\n"
            "governor.execute(sys.executable, ['-c', child_code], sys.stdout, os.environ.copy())\n"
        )
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=sig):
                parent = subprocess.Popen(  # nosec B603 -- current interpreter, fixed repository-owned script, no shell or untrusted argv
                    [sys.executable, "-c", script], stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE, text=True, shell=False,
                )
                child_pid = None
                try:
                    self.assertTrue(select.select([parent.stdout], [], [], 5)[0], "child did not start")
                    child_pid = int(parent.stdout.readline())
                    parent.send_signal(sig)
                    _, stderr = parent.communicate(timeout=6)
                    self.assertEqual(parent.returncode, 128 + sig, stderr)
                    with self.assertRaises(ProcessLookupError):
                        os.kill(child_pid, 0)
                finally:
                    if parent.poll() is None:
                        parent.kill()
                        parent.communicate(timeout=2)
                    if child_pid is not None:
                        try:
                            os.kill(child_pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass


if __name__ == "__main__":
    unittest.main()
