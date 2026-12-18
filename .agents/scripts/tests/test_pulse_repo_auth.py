#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Focused standard-library checks for the repository auth boundary."""

import errno
import json
import contextlib
import io
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- local test harness runs fixed repo shell helpers
import sys
import tempfile
import time
import types
import unittest
import uuid
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import github_app_auth as backend
import pulse_auth_usage as usage
import pulse_repo_auth as auth
import github_auth_cli as cli
import github_auth_config as config
import github_auth_migration as migration
import github_auth_runtime as runtime
from github_auth_policy import policy


class RepositoryAuthTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.shim = str(Path(auth.__file__).resolve().with_name("gh"))
        self.personal_credential = uuid.uuid4().hex
        self.installation_credential = uuid.uuid4().hex
        self.key = self.root / "key.pem"
        self.key.write_text("test-key-material")
        self.key.chmod(0o600)
        self.profile = {"app_id": "123", "private_key_path": str(self.key)}
        self.config = self.root / "app.json"
        self.config.write_text(json.dumps({"profiles": {"team": self.profile}}))
        # Independent of the host umask (002 makes it group-writable).
        self.config.chmod(0o600)
        self.data = {"initialized_repos": [
            {"slug": "owner/repo", "pulse": False, "pulse_auth": {
                "provider": "github-app", "profile": "team", "installation_id": "456"}},
            {"slug": "owner/legacy", "pulse": True}]}
        self.env = patch.dict(os.environ, {"AIDEVOPS_PULSE_AUTH": "1",
                                          "GH_TOKEN": self.personal_credential,
                                          "GH_HOST": "github.com"})
        self.env.start()
        self.addCleanup(self.env.stop)
        os.environ.pop("AIDEVOPS_PULSE_REPO", None)

    def test_read_and_write_classification(self):
        for command in (["issue", "list"], ["pr", "view"],
                        ["api", "/repos/owner/repo/issues"],
                        ["api", "graphql", "-f", "query=query { viewer { login } }"]):
            self.assertEqual(auth.operation(command), "read")
        for command in (["issue", "create"], ["pr", "merge"],
                        ["api", "/repos/owner/repo/issues", "-f", "title=test"],
                        ["api", "graphql", "-f", "query=mutation { something }"]):
            self.assertEqual(auth.operation(command), "write")
        self.assertEqual(auth.operation(["api", "graphql", "--input", "body.json"]), "unknown")

    def test_explicit_single_repository(self):
        self.assertEqual(auth.repository(["issue", "list", "-Rowner/repo"]), "owner/repo")
        self.assertEqual(auth.repository(["api", "/repos/owner/repo/issues"]), "owner/repo")
        with self.assertRaises(backend.AuthError):
            auth.repository(["issue", "list"])
        with self.assertRaises(backend.AuthError):
            auth.repository(["issue", "list", "-R", "owner/repo", "--repo", "other/repo"])
        with patch.dict(os.environ, {"AIDEVOPS_PULSE_REPO": "other/repo"}):
            with self.assertRaises(backend.AuthError):
                auth.repository(["api", "/repos/owner/repo"])

    def test_read_isolation_and_no_retry(self):
        original = os.environ.copy()
        with patch.object(auth, "cached_token", return_value={"token": self.installation_credential}), \
                patch.object(auth.subprocess, "call", return_value=1) as call:
            self.assertEqual(auth.execute(self.shim, ["issue", "list", "-R", "owner/repo"], self.data, self.config), 1)
        call.assert_called_once()
        env = call.call_args.kwargs["env"]
        self.assertEqual(env["GH_TOKEN"], self.installation_credential)
        self.assertEqual(env["AIDEVOPS_GH_AUTH_PRINCIPAL"], "app-installation:456")
        self.assertEqual(env["AIDEVOPS_GITHUB_APP_ENABLED"], "0")
        self.assertNotIn(self.installation_credential, call.call_args.args[0])
        self.assertFalse(Path(env["GH_CONFIG_DIR"]).exists())
        self.assertEqual(os.environ, original)

    def assert_existing_route(self, command, reason):
        with patch.object(auth, "cached_token") as mint, \
                patch.object(auth.subprocess, "call", return_value=0) as call:
            self.assertEqual(auth.execute(self.shim, command, self.data, self.config), 0)
        mint.assert_not_called()
        env = call.call_args.kwargs["env"]
        self.assertEqual(env["GH_TOKEN"], self.personal_credential, command)
        self.assertEqual(env["AIDEVOPS_GH_AUTH_REASON"], reason, command)
        self.assertEqual(env["AIDEVOPS_PULSE_AUTH_ACTIVE"], "1")

    def test_writes_and_unconfigured_repos_keep_original_credentials(self):
        self.assert_existing_route(["pr", "merge", "1", "-R", "owner/repo"], "write")
        self.assert_existing_route(["issue", "list", "-R", "owner/legacy"], "not-configured")
        # Unregistered repositories are not configuration errors.
        self.assert_existing_route(["issue", "list", "-R", "elsewhere/unregistered"], "not-configured")

    def test_unprovable_reads_keep_existing_auth_with_reason(self):
        # One App repository must not break unrelated or unscoped Pulse reads.
        cases = ((["api", "/search/issues"], "unscoped"),
                 (["issue", "list"], "unscoped"),
                 (["issue", "list", "-R", "owner/repo", "-R", "owner/legacy"], "unscoped"),
                 (["custom-extension"], "unclassified"),
                 (["label", "create", "x", "-R", "owner/repo"], "unclassified"),
                 (["api", "graphql", "--input", "body.json"], "unclassified"),
                 (["api", "user"], "account"),
                 (["api", "/repos/owner/repo", "-H", "Authorization: example"], "explicit-auth"),
                 (["api", "/repos/owner/repo", "--hostname", "other.example"], "other-host"),
                 (["api", "/repos/owner/repo", "--verbose"], "verbose"))
        for command, reason in cases:
            self.assert_existing_route(command, reason)

    def test_no_registry_configuration_short_circuits(self):
        data = {"initialized_repos": [{"slug": "owner/legacy", "pulse": True}]}
        self.assertEqual(auth.decide(["issue", "list"], data, self.config), ("not-configured", None))

    def test_app_read_is_labelled(self):
        with patch.object(auth, "cached_token", return_value={"token": self.installation_credential}), \
                patch.object(auth.subprocess, "call", return_value=0) as call:
            auth.execute(self.shim, ["api", "/repos/OWNER/repo/issues"], self.data, self.config)
        env = call.call_args.kwargs["env"]
        self.assertEqual(env["AIDEVOPS_GH_AUTH_REASON"], "app")
        self.assertEqual(env["AIDEVOPS_GH_AUTH_MODE"], "github-app")

    def test_failed_mint_never_invokes_personal_transport(self):
        with patch.object(auth, "cached_token", side_effect=backend.AuthError("denied")), \
                patch.object(auth, "record_app_failure") as record, \
                patch.object(auth.subprocess, "call") as call:
            with self.assertRaisesRegex(backend.AuthError, "owner/repo.*no personal-token retry"):
                auth.execute("gh", ["issue", "list", "-R", "owner/repo"], self.data, self.config)
        call.assert_not_called()
        record.assert_called_once_with("456")

    def test_usage_window_parsing(self):
        self.assertEqual(usage.parse_window("90"), 90)
        self.assertEqual(usage.parse_window("30m"), 1800)
        self.assertEqual(usage.parse_window("2d"), 172800)
        for value in ("0", "1w", "-1h", "h"):
            with self.assertRaises(backend.AuthError):
                usage.parse_window(value)

    def test_account_identity_is_not_replaced_by_bot(self):
        for command in (["api", "user"], ["api", "rate_limit"]):
            self.assertEqual(auth.operation(command), "account")
            self.assert_existing_route(command, "account")
        with patch.dict(os.environ, {"AIDEVOPS_PULSE_REPO": "owner/repo"}):
            self.assertEqual(auth.operation(["api", "rate_limit"]), "read")

    def test_api_option_order_graphql_variables_and_mixed_documents(self):
        command = ["api", "-X", "GET", "--hostname", "github.com", "/repos/owner/repo"]
        self.assertEqual(auth.operation(command), "read")
        self.assertEqual(auth.repository(command), "owner/repo")
        command = ["api", "graphql", "-F", "owner=owner", "-F", "name=repo",
                   "-f", "query=query { repository(owner: $owner, name: $name) { id } }"]
        self.assertEqual(auth.repository(command), "owner/repo")
        self.assertEqual(auth.operation(command + ["-f", "query=mutation { delete }"]), "unknown")
        self.assertEqual(auth.operation(["api", "graphql", "-f", "query=query { viewer { login } } mutation { delete }"]), "unknown")
        self.assertFalse(auth.valid_slug("../repo"))

    def test_graphql_search_variable_scopes_one_repository(self):
        # GH#41145: dispatch-dedup passes `repo:R` in a queryString variable.
        query = "query=query($queryString: String!) { search(query: $queryString, type: ISSUE) { issueCount } }"
        command = ["api", "graphql", "-f", query, "-f", "queryString=repo:owner/repo is:pr is:open"]
        self.assertEqual(auth.operation(command), "read")
        self.assertEqual(auth.repository(command), "owner/repo")
        with self.assertRaises(backend.AuthError):
            auth.repository(["api", "graphql", "-f", query,
                             "-f", "queryString=repo:owner/repo repo:owner/legacy is:pr"])
        with patch.dict(os.environ, {"AIDEVOPS_PULSE_REPO": "other/repo"}):
            with self.assertRaises(backend.AuthError):
                auth.repository(command)
        # A `repo:` alias in the query document is not a search qualifier.
        aliased = ["api", "graphql", "-F", "owner=owner", "-F", "name=repo",
                   "-f", "query=query { repo:repository(owner: $owner, name: $name) { id } }"]
        self.assertEqual(auth.repository(aliased), "owner/repo")
        # Free-text filter variables such as a label name are not search scope.
        labelled = ["api", "graphql", "-F", "owner=owner", "-F", "name=repo",
                    "-f", "label=needs repo:owner/other",
                    "-f", "query=query($owner: String!, $name: String!, $label: String!) "
                          "{ repository(owner: $owner, name: $name) { label(name: $label) { id } } }"]
        self.assertEqual(auth.repository(labelled), "owner/repo")

    def test_malformed_registry_names_the_registry(self):
        # A corrupt registry fails closed (it carries write policies) but says so.
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "repos.json"
            path.write_text("{not json", encoding="utf-8")
            path.chmod(0o600)
            with self.assertRaisesRegex(backend.AuthError, "Invalid repository registry"):
                config.registry(path)

    def test_duplicate_registry_and_write_permissions_rejected(self):
        self.data["initialized_repos"].append(self.data["initialized_repos"][0].copy())
        with self.assertRaises(backend.AuthError):
            auth.settings(self.data, "owner/repo", self.config)
        self.data["initialized_repos"].pop()
        self.profile["permissions"] = {"issues": "write"}
        self.config.write_text(json.dumps({"profiles": {"team": self.profile}}))
        with self.assertRaises(backend.AuthError):
            auth.settings(self.data, "owner/repo", self.config)

    def test_cli_set_is_atomic_and_preserves_pulse(self):
        registry = self.root / "repos.json"
        data = json.loads(json.dumps(self.data))
        data["initialized_repos"][0]["github_auth"] = {"pulse": policy(data["initialized_repos"][0])}
        del data["initialized_repos"][0]["pulse_auth"]
        registry.write_text(json.dumps(data))
        registry.chmod(0o600)
        env = dict(os.environ, AIDEVOPS_REPOS_CONFIG=str(registry), AIDEVOPS_GITHUB_APP_CONFIG=str(self.config))
        command = [sys.executable, str(Path(auth.__file__)), "set", "owner/repo", "--profile", "team", "--installation-id", "789"]
        # Interpreter and sibling test target are fixed; no shell or external command input.
        result = subprocess.run(command, env=env, capture_output=True, text=True, check=False)  # nosec B603
        self.assertEqual(result.returncode, 0, result.stderr)
        actual = json.loads(registry.read_text())
        self.assertFalse(actual["initialized_repos"][0]["pulse"])
        self.assertEqual(actual["initialized_repos"][0]["github_auth"]["pulse"]["read"]["installation_id"], "789")
        self.assertEqual(actual["initialized_repos"][1], self.data["initialized_repos"][1])
        self.assertFalse(Path(str(registry) + ".lock").exists())

    def new_policy(self):
        entry = self.data["initialized_repos"][0]
        routes = policy(entry)
        entry["github_auth"] = {"pulse": routes}
        del entry["pulse_auth"]
        return routes

    def test_new_routes_preserve_app_reads_and_inherited_writes(self):
        self.new_policy()
        self.test_read_isolation_and_no_retry()
        self.test_writes_and_unconfigured_repos_keep_original_credentials()
        self.test_failed_mint_never_invokes_personal_transport()

    def test_invalid_new_routes_fail_before_transport(self):
        routes = self.new_policy()
        routes["write"] = routes["read"].copy()
        with patch.object(auth, "run_shim") as run:
            with self.assertRaisesRegex(backend.AuthError, "write routing is not supported"):
                auth.execute(self.shim, ["pr", "merge", "1", "-R", "owner/repo"], self.data, self.config)
            run.assert_not_called()
        routes["write"] = {"provider": "inherit", "profile": "team"}
        with self.assertRaises(backend.AuthError):
            policy(self.data["initialized_repos"][0])
        del routes["write"]
        with self.assertRaises(backend.AuthError):
            policy(self.data["initialized_repos"][0])

    def test_migration_is_explicit_idempotent_and_preserves_unrelated_fields(self):
        registry = self.root / "repos.json"
        backend.atomic_json(registry, self.data)
        with self.assertRaises(backend.AuthError):
            migration.migrate(registry, self.config, False)
        with patch.dict(os.environ, {"AIDEVOPS_GITHUB_AUTH_CONFIG": str(self.config)}), \
                contextlib.redirect_stdout(io.StringIO()):
            migration.migrate(registry, self.config, True)
            first = registry.read_bytes()
            migration.migrate(registry, self.config, True)
        self.assertEqual(registry.read_bytes(), first)
        migrated = json.loads(first)
        self.assertEqual(migrated["initialized_repos"][1], self.data["initialized_repos"][1])
        entry = migrated["initialized_repos"][0]
        self.assertFalse(entry["pulse"])
        self.assertNotIn("pulse_auth", entry)
        self.assertEqual(entry["github_auth"]["pulse"]["write"], {"provider": "inherit"})
        self.assertTrue(first.endswith(b"\n"))

    def test_migration_conflict_does_not_partially_write(self):
        registry = self.root / "repos.json"
        conflicting = dict(self.data["initialized_repos"][0], slug="owner/conflict")
        conflicting["github_auth"] = {"pulse": policy(conflicting)}
        self.data["initialized_repos"].append(conflicting)
        backend.atomic_json(registry, self.data)
        original = registry.read_bytes()
        with self.assertRaisesRegex(backend.AuthError, "Conflicting"):
            migration.migrate(registry, self.config, True)
        self.assertEqual(registry.read_bytes(), original)

    def test_cli_requires_explicit_mutation_selectors(self):
        parser = cli.parser()
        with contextlib.redirect_stderr(io.StringIO()):
            for arguments in (["set", "owner/repo", "--inherit"],
                              ["clear", "owner/repo", "--consumer", "pulse"],
                              ["set", "owner/repo", "--consumer", "pulse", "--operation", "write",
                               "--inherit", "--profile", "team"]):
                with self.assertRaises(SystemExit):
                    parser.parse_args(arguments)

    def test_usage_filter_uses_recorded_consumer_not_current_binding(self):
        log = self.root / "gh-api-calls.log"
        # Append consumer metadata to otherwise identical valid v2 attempts.
        record = [str(int(time.time())), "test", "rest", "github-app", "rest-core", "app", "", "v2",
                  "attempt", "logical", "attempt", "1", "0", "success", "200", "2", "1", "app"]
        rows = ["\t".join(record + ["pulse"])]
        record[10] = "other-attempt"
        rows.append("\t".join(record))
        log.write_text("\n".join(rows) + "\n")
        # Exercise the production reporter, including its consumer environment,
        # against an isolated log instead of launching a separate awk command.
        with patch.dict(os.environ, {"AIDEVOPS_GH_API_LOG": str(log)}):
            report = usage.aggregate(3600, "pulse")
            unfiltered = usage.aggregate(3600)
        self.assertEqual(report["_meta"]["attempted_requests"], 1)
        self.assertEqual(report["by_consumer"]["pulse"]["attempted_requests"], 1)
        self.assertEqual(unfiltered["_meta"]["attempted_requests"], 2)
        self.assertEqual(unfiltered["by_consumer"]["unknown"]["attempted_requests"], 1)

    def test_usage_rejects_failed_reporter(self):
        with patch.object(usage.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)):
            with self.assertRaises(backend.AuthError):
                usage.aggregate(3600)

    def test_check_never_reports_inherited_transport_as_app_success(self):
        self.new_policy()
        registry = self.root / "repos.json"
        backend.atomic_json(registry, self.data)
        args = cli.parser().parse_args(["check", "owner/repo"])
        with patch.dict(os.environ, {"GH_HOST": "other.example"}), patch.object(cli, "execute") as run:
            with self.assertRaises(backend.AuthError):
                cli.describe(args, registry, self.config)
            run.assert_not_called()

    def test_null_policy_and_malformed_profiles_do_not_inherit(self):
        entry = {"slug": "owner/repo", "github_auth": {"pulse": None}}
        with self.assertRaises(backend.AuthError):
            policy(entry)
        for document in ([], {"profiles": []}):
            backend.atomic_json(self.config, document)
            with self.assertRaisesRegex(backend.AuthError, "Invalid GitHub auth profiles"):
                auth.settings(self.data, "owner/repo", self.config)

    def test_migration_detects_profile_identity_collision(self):
        registry = self.root / "repos.json"
        old = self.root / "github-app-auth.json"
        new = self.root / "github-auth.json"
        backend.atomic_json(registry, self.data)
        backend.atomic_json(old, {"profiles": {"team": self.profile}})
        backend.atomic_json(new, {"profiles": {"team": dict(self.profile, app_id="999")}})
        original = registry.read_bytes()
        with patch.dict(os.environ, {"AIDEVOPS_GITHUB_AUTH_CONFIG": "", "AIDEVOPS_GITHUB_APP_CONFIG": ""}), \
                patch.object(migration, "profile_destination", return_value=new):
            with self.assertRaisesRegex(backend.AuthError, "Conflicting profile files"):
                migration.migrate(registry, new, True)
        self.assertEqual(registry.read_bytes(), original)

    def test_profile_cli_and_registry_lifecycle(self):
        registry = self.root / "repos.json"
        backend.atomic_json(registry, self.data)
        env = {"AIDEVOPS_GITHUB_AUTH_CONFIG": str(self.config), "AIDEVOPS_REPOS_CONFIG": str(registry)}
        commands = [
            ["profile", "set", "second", "--app-id", "123", "--private-key-path", str(self.key)],
            ["profile", "list"], ["profile", "show", "second"],
            ["migrate", "--confirm-stopped"],
            ["set", "owner/repo", "--consumer", "pulse", "--operation", "read", "--inherit"],
            ["status", "owner/repo"],
            ["set", "owner/repo", "--consumer", "pulse", "--operation", "read",
             "--profile", "second", "--installation-id", "456"],
            ["clear", "owner/repo", "--consumer", "pulse", "--operation", "read"],
        ]
        with patch.dict(os.environ, env), contextlib.redirect_stdout(io.StringIO()):
            for arguments in commands:
                with patch.object(sys, "argv", ["github_auth_cli.py", *arguments]):
                    self.assertEqual(cli.main(), 0)
        updated = json.loads(registry.read_text())["initialized_repos"]
        self.assertFalse(updated[0]["pulse"])
        self.assertEqual(updated[0]["github_auth"]["pulse"]["read"], {"provider": "inherit"})
        self.assertEqual(updated[1], self.data["initialized_repos"][1])
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)

    def test_cache_refresh_rotation_and_scope(self):
        cache = self.root / "cache"
        response = {"token": self.installation_credential, "expires_at_epoch": time.time() + 3600}
        with patch.object(backend, "exchange", return_value=response) as mint:
            backend.cached_token(self.profile, "456", "owner/repo", cache)
            backend.cached_token(self.profile, "456", "owner/repo", cache)
            self.assertEqual(mint.call_count, 1)
            backend.cached_token(self.profile, "789", "owner/repo", cache)
            backend.cached_token(self.profile, "456", "owner/another", cache)
            self.key.write_text("rotated-key-material")
            backend.cached_token(self.profile, "456", "owner/repo", cache)
            self.assertEqual(mint.call_count, 4)
            for path in cache.glob("*.json"):
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                value = json.loads(path.read_text())
                value["expires_at_epoch"] = time.time() + 30
                path.write_text(json.dumps(value))
            backend.cached_token(self.profile, "456", "owner/repo", cache)
            self.assertEqual(mint.call_count, 5)

    def test_exchange_caps_permissions_to_installation_grants(self):
        requested = {name: "read" for name in backend.DEFAULT_PULSE_READ_PERMISSIONS}
        granted = {"metadata": "read", "issues": "write", "pull_requests": "read"}
        identity = {"app_id": 123, "account": {"login": "owner"}, "permissions": granted}
        response = {"token": self.installation_credential, "expires_at": "2099-01-01T00:00:00Z"}
        required = {name: "read" for name in backend.REQUIRED_PULSE_PERMISSIONS}
        self.assertEqual(backend.missing_permissions(required), [])
        for grants in (granted, required, requested):
            with patch.object(backend, "jwt", return_value="test-jwt"), \
                    patch.object(backend, "api", side_effect=[dict(identity, permissions=grants), response]) as api:
                backend.exchange(self.profile, "456", "owner/repo", requested)
            body = api.call_args.args[3]
            self.assertEqual(body["permissions"], {name: "read" for name in grants})
            self.assertEqual(body["repositories"], ["repo"])

    def test_legacy_default_migrates_but_custom_scope_is_preserved(self):
        legacy = {"metadata": "read", "issues": "read", "pull_requests": "read"}
        previous = {name: "read" for name in backend.REQUIRED_PULSE_PERMISSIONS}
        custom = {"metadata": "read", "issues": "read"}
        response = {"token": self.installation_credential, "expires_at_epoch": time.time() + 3600}
        for configured in (None, legacy, previous, custom):
            profile = dict(self.profile)
            if configured is not None:
                profile["permissions"] = configured
            else:
                profile.pop("permissions", None)
            with patch.object(backend, "exchange", return_value=response) as mint:
                backend.cached_token(profile, "456", "owner/repo", self.root / ("cache-" + str(configured)))
            expected = (custom if configured == custom else
                        {name: "read" for name in backend.DEFAULT_PULSE_READ_PERMISSIONS})
            self.assertEqual(mint.call_args.args[3], expected)
            self.assertEqual(profile.get("permissions"), configured)

    def test_check_names_missing_installation_permissions_before_mint(self):
        registry = self.root / "repos.json"
        backend.atomic_json(registry, self.data)
        args = cli.parser().parse_args(["check", "owner/repo"])
        grants = {name: "read" for name in backend.REQUIRED_PULSE_PERMISSIONS if name != "contents"}
        with patch.object(runtime, "installation_permissions", return_value=grants), \
                patch.object(runtime, "cached_token") as mint:
            with self.assertRaisesRegex(backend.AuthError, "installation.*contents"):
                runtime.auth_status(args, registry, self.config)
        mint.assert_not_called()

    def test_private_file_and_lock_safety(self):
        with self.assertRaises(backend.AuthError):
            auth.run_shim("/untrusted/program", [], {})
        self.key.chmod(0o644)
        with self.assertRaises(backend.AuthError):
            backend.private_read(self.key, secret=True)
        link = self.root / "link"
        link.symlink_to(self.key)
        with self.assertRaises(OSError):
            backend.private_read(link)
        with backend.lock(self.root / "lock"):
            with self.assertRaises(backend.AuthError):
                with backend.lock(self.root / "lock", timeout=0):
                    self.fail("Lock should not be acquired twice")

    def test_private_read_upg_and_shared_group_boundary(self):
        import private_file_permissions as priv_perms
        registry = self.root / "repos.json"
        registry.write_text('{"initialized_repos": []}\n')
        registry.chmod(0o664)
        st = registry.stat()
        owner_pw = types.SimpleNamespace(pw_uid=st.st_uid, pw_gid=st.st_gid, pw_name="alice")
        upg_grp = types.SimpleNamespace(gr_gid=st.st_gid, gr_name="alice", gr_mem=[])
        shared_grp = types.SimpleNamespace(gr_gid=st.st_gid, gr_name="staff", gr_mem=[])
        other_user = types.SimpleNamespace(pw_uid=st.st_uid + 1, pw_gid=st.st_gid, pw_name="bob")
        enodata = OSError(errno.ENODATA, "no data")
        enotsup = OSError(errno.ENOTSUP, "not supported")

        with patch.object(priv_perms.sys, "platform", "linux"), \
                patch.object(priv_perms.pwd, "getpwuid", return_value=owner_pw), \
                patch.object(priv_perms.pwd, "getpwall", return_value=[owner_pw]), \
                patch.object(priv_perms.grp, "getgrgid", return_value=upg_grp), \
                patch.object(priv_perms.os, "getxattr", side_effect=enodata, create=True):
            self.assertEqual(json.loads(backend.private_read(registry)), {"initialized_repos": []})
            with self.assertRaises(backend.AuthError):
                backend.private_read(registry, secret=True)

        # Shared group name, extra primary-gid account, ACL present, ENOTSUP, and non-Linux all fail closed.
        for platform, grp_obj, pwall, xattr_effect in (
            ("linux", shared_grp, [owner_pw], enodata),
            ("linux", upg_grp, [owner_pw, other_user], enodata),
            ("linux", upg_grp, [owner_pw], lambda *_args: b"acl"),
            ("linux", upg_grp, [owner_pw], enotsup),
            ("darwin", upg_grp, [owner_pw], enodata),
        ):
            side_effect = xattr_effect if isinstance(xattr_effect, Exception) else None
            return_value = None if side_effect else b"acl"
            with patch.object(priv_perms.sys, "platform", platform), \
                    patch.object(priv_perms.pwd, "getpwuid", return_value=owner_pw), \
                    patch.object(priv_perms.pwd, "getpwall", return_value=pwall), \
                    patch.object(priv_perms.grp, "getgrgid", return_value=grp_obj), \
                    patch.object(priv_perms.os, "getxattr", side_effect=side_effect, return_value=return_value, create=True):
                with self.assertRaises(backend.AuthError):
                    backend.private_read(registry)

        registry.chmod(0o666)
        with patch.object(priv_perms.sys, "platform", "linux"), \
                patch.object(priv_perms.pwd, "getpwuid", return_value=owner_pw), \
                patch.object(priv_perms.pwd, "getpwall", return_value=[owner_pw]), \
                patch.object(priv_perms.grp, "getgrgid", return_value=upg_grp), \
                patch.object(priv_perms.os, "getxattr", side_effect=enodata, create=True):
            with self.assertRaises(backend.AuthError):
                backend.private_read(registry)

    def _run_bash_fixture(self, script, *, env=None, quiet=False):
        bash_bin = shutil.which("bash") or "/bin/bash"
        io_target = subprocess.DEVNULL if quiet else None
        subprocess.run(  # nosec B603 -- fixed local shell helper fixture under isolated tmpdir
            [bash_bin, "-c", script],
            check=True,
            env=env,
            stdout=io_target,
            stderr=io_target,
        )

    def test_shell_repos_writers_stay_non_group_writable_under_umask_0002(self):
        scripts_dir = Path(__file__).resolve().parents[1]
        repos = self.root / "repos.json"
        repos.write_text('{"initialized_repos": [{"path": "/tmp/demo", "slug": "owner/demo"}]}\n')
        repos.chmod(0o664)
        # 1. aidevops_with_registry_lock multi-step reuse after mv under umask 0002
        script = (
            f'umask 0002; source "{scripts_dir}/worktree-paths.sh"; '
            f'_step() {{ printf "{{\\"initialized_repos\\":[]}}\\n" >"$AIDEVOPS_REGISTRY_TEMP_FILE" '
            f'&& mv "$AIDEVOPS_REGISTRY_TEMP_FILE" "$1" '
            f'&& printf "{{\\"initialized_repos\\":[{{\\"path\\":\\"/tmp/demo\\",\\"slug\\":\\"owner/demo\\"}}]}}\\n" >"$AIDEVOPS_REGISTRY_TEMP_FILE" '
            f'&& mv "$AIDEVOPS_REGISTRY_TEMP_FILE" "$1"; }}; '
            f'aidevops_with_registry_lock "{repos}" _step "{repos}"'
        )
        self._run_bash_fixture(script)
        self.assertEqual(repos.stat().st_mode & 0o022, 0)
        # 2. review-gate-config-helper _safe_write_repos_json heals 0664 under umask 0002
        repos.chmod(0o664)
        env = dict(os.environ, AIDEVOPS_REPOS_JSON=str(repos))
        self._run_bash_fixture(
            f'umask 0002; bash "{scripts_dir}/review-gate-config-helper.sh" owner/demo pass',
            env=env, quiet=True,
        )
        self.assertEqual(repos.stat().st_mode & 0o022, 0)
        # 3. repo-verify-config-lib clamps group-write bit when preserving mode on repos.json
        demo_repo = self.root / "demo-repo"
        demo_repo.mkdir()
        (demo_repo / ".aidevops.json").write_text('{"verify": {"lint": "echo ok"}}\n')
        repos.write_text(json.dumps({"initialized_repos": [{"path": str(demo_repo), "slug": "owner/demo"}]}) + "\n")
        repos.chmod(0o664)
        verify_env = dict(os.environ, AIDEVOPS_REPOS_FILE=str(repos))
        self._run_bash_fixture(
            f'umask 0002; source "{scripts_dir}/repo-verify-config-lib.sh"; '
            f'repo_verify_migrate_registration "{demo_repo}"',
            env=verify_env,
        )
        self.assertEqual(repos.stat().st_mode & 0o022, 0)
        # 4. repo-sync-helper creates and updates repos.json 0600 under umask 0002
        fake_home = self.root / "fake-home"
        fake_home.mkdir()
        sync_env = dict(os.environ, HOME=str(fake_home))
        self._run_bash_fixture(
            f'umask 0002; bash "{scripts_dir}/repo-sync-helper.sh" dirs add "{demo_repo}"',
            env=sync_env, quiet=True,
        )
        sync_repos = fake_home / ".config" / "aidevops" / "repos.json"
        self.assertEqual(sync_repos.stat().st_mode & 0o022, 0)


if __name__ == "__main__":
    unittest.main()
