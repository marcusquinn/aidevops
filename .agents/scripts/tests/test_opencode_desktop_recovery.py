#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Exercise the login probe and the Desktop store, never the user's profile."""

from contextlib import closing, redirect_stdout
from importlib import import_module
from io import StringIO
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess  # nosec B404 -- isolated repository hook and a fixed child to test dead PID handling
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
with patch.object(sys, "path", [str(SCRIPTS), *sys.path]):
    recovery = import_module("opencode_desktop_recovery")
    native = import_module("opencode_desktop_native")
    profile = import_module("lib.opencode_desktop_profile")

URL = "http://127.0.0.1:4097"


class Recovery(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.live = self.home / "opencode.sqlite"
        self.store = self.home / "copies"
        self.store.mkdir()
        service = self.home / "service.json"
        service.write_text(json.dumps({"url": URL}))
        service.chmod(0o600)
        overrides = patch.multiple(recovery, LIVE=self.live, SERVICE=service, STORE=self.store)
        overrides.start()
        self.addCleanup(overrides.stop)
        self.live.touch(mode=0o600)
        self.db = sqlite3.connect(self.live)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            CREATE TABLE state(name,key,value);
            CREATE TABLE plugin_trust(id);
            CREATE TABLE plugin(id);
            CREATE TABLE outbox(id);
            INSERT INTO state VALUES ('opencode.global.dat','navigation.pins','{"items":[1]}');
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
        """)
        self.db.execute("INSERT INTO state VALUES ('opencode.global.dat','rune.outbox.sidecar_url',?)",
                        (json.dumps([URL]),))
        self.db.execute("INSERT INTO state VALUES ('window','tabs','[1,2]')")
        self.db.commit()

    def test_wal_restore_and_undo(self):
        self.assertGreater(Path(str(self.live) + "-wal").stat().st_size, 0)
        recovery.snapshot()
        recovery.snapshot()
        saved, = recovery.snapshots("snap")
        self.assertEqual(recovery.describe(saved)[1:], (1, 2))
        self.db.execute("UPDATE state SET value='[]' WHERE key='tabs'")
        self.db.execute("UPDATE state SET value='[]' WHERE key='rune.outbox.sidecar_url'")
        self.db.commit()
        recovery.snapshot()
        self.assertEqual(recovery.snapshots("snap"), [saved])
        self.db.close()
        with patch.object(recovery, "require_closed"):
            with redirect_stdout(StringIO()) as output:
                recovery.restore(saved.name)
            self.assertNotIn("Launch with", output.getvalue())
            with closing(recovery.connect(self.live, "rw")) as restored:
                self.assertEqual(recovery.layout(restored)[1:], (1, 2))
            with redirect_stdout(StringIO()) as output:
                recovery.restore(recovery.snapshots("undo")[0].name)
            self.assertIn("Verify the original service", output.getvalue())
            with closing(recovery.connect(self.live, "rw")) as original:
                self.assertEqual(recovery.layout(original)[1:], (1, 0))

    def test_preserve_outbox_and_plugin_approvals(self):
        recovery.snapshot()
        saved, = recovery.snapshots("snap")
        self.db.execute("INSERT INTO outbox VALUES (1)")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "Pending outbox"):
            recovery.snapshot()
        self.db.execute("DELETE FROM outbox")
        self.db.execute("INSERT INTO plugin_trust VALUES (1)")
        self.db.commit()
        self.db.close()
        with patch.object(recovery, "require_closed"), self.assertRaisesRegex(ValueError, "approvals"):
            recovery.restore(saved.name)
        self.assertFalse(recovery.snapshots("undo"))

    def test_first_install_and_local_changes(self):
        agent = self.home / "Library/LaunchAgents" / (recovery.LABEL + ".plist")
        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(recovery, "AGENT", agent), patch.object(subprocess, "run") as cli:
            cli.return_value.returncode = 1
            recovery.schedule(True)
            self.assertEqual(plistlib.loads(agent.read_bytes())["StartInterval"], 120)
            self.assertEqual(cli.call_args.args[0][1], "bootstrap")
            helper = self.store / "recovery.py"
            helper.write_text("# local edit\n")
            with self.assertRaisesRegex(ValueError, "script differs"):
                recovery.schedule(True)
            self.assertEqual(helper.read_text(), "# local edit\n")
            agent.write_text("unmanaged")
            with self.assertRaisesRegex(ValueError, "Unmanaged LaunchAgent"):
                recovery.schedule(False)
            self.assertEqual(agent.read_text(), "unmanaged")

    def test_running_client_and_path_escape(self):
        with self.assertRaises(ValueError):
            recovery.restore("../saved-20260101-000000-000000.sqlite")
        output = f"{os.getuid()} /Applications/OpenCode.app/Contents/MacOS/OpenCode\n"
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=output)):
            with self.assertRaisesRegex(ValueError, "Fully quit"):
                recovery.restore("saved-20260101-000000-000000.sqlite")

    def test_stale_registration_is_not_a_live_mismatch(self):
        registration = {"version": "2.6.6", "pid": 300, "url": URL}
        with patch.object(os, "kill", side_effect=ProcessLookupError):
            self.assertTrue(profile.compatible_registration(registration, "2.6.7"))
            self.assertFalse(profile.compatible_registration(dict(registration, url="invalid"), "2.6.7"))
            self.assertFalse(profile.compatible_registration(dict(registration, pid=-1), "2.6.7"))
        with patch.object(os, "kill", side_effect=PermissionError):
            self.assertFalse(profile.compatible_registration(registration, "2.6.7"))
        self.assertFalse(profile.compatible_registration(dict(registration, pid=os.getpid()), "2.6.7"))

    def desktop_paths(self):
        root = self.home / ".aidevops/runtimes/opencode-v2"
        app = self.home / "Contents"
        for directory in ("config/opencode", "state/opencode", "runtime/node_modules/.bin",
                          "runtime/node_modules/@opencode/cli", "data", "cache"):
            (root / directory).mkdir(parents=True)
        (app / "Resources").mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "ai.opencode.desktop"}))
        (app / "Resources/opencode-cli.version").write_text("2.6.7\n")
        (root / "runtime/node_modules/.bin/opencode2").touch(mode=0o700)
        (root / "runtime/node_modules/@opencode/cli/package.json").write_text('{"version":"2.6.7"}')
        (root / "config/opencode/service.json").write_text('{"port":4097}')
        stock = self.home / ".config/opencode/service.json"
        stock.parent.mkdir(parents=True)
        return root, app, stock

    def test_launch_recommendation(self):
        root, app, _ = self.desktop_paths()
        official = "open /Applications/OpenCode.app from Finder or the Dock"
        with patch.multiple(profile, ROOT=root, HOME=self.home, APP=app), patch.multiple(
            native, ROOT=root, HOME=self.home, LOGIN=self.home / ".zlogin", HOOK=root / "desktop-login.sh",
            DISABLED=root / "desktop.disabled", UPDATES=root / "desktop.staged-updates", eligible=lambda: True,
        ), patch.dict(os.environ, {}, clear=True):
            with redirect_stdout(StringIO()):
                native.reconcile("enable")
            for key in ("OPENCODE_DESKTOP_SERVER_CHANNEL", "OPENCODE_SERVER_URL", "RUNE_DIRS_ROOT", "OPENCODE_CONFIG"):
                with self.subTest(key=key), patch.dict(os.environ, {key: "custom-override"}), redirect_stdout(StringIO()) as output:
                    native.reconcile("status")
                    self.assertIn(native.FALLBACK, output.getvalue())
                    self.assertNotIn(official, output.getvalue())
                    self.assertNotIn("custom-override", output.getvalue())
            for version, state, disabled, expected in (
                ("2.6.7", ".local/state", False, official),
                ("2.6.7", str(root / "state"), False, official),
                ("2.6.6", ".local/state", False, native.FALLBACK),
                ("2.6.7", "custom", False, native.FALLBACK),
                ("2.6.7", ".local/state", True, native.FALLBACK),
            ):
                with self.subTest(version=version, state=state, disabled=disabled):
                    (app / "Resources/opencode-cli.version").write_text(version)
                    os.environ["XDG_STATE_HOME"] = str(self.home / state)
                    if disabled:
                        native.DISABLED.write_text("disabled\n")
                    with redirect_stdout(StringIO()) as output:
                        native.reconcile("status")
                    self.assertIn(expected, output.getvalue())
                    self.assertNotIn(native.FALLBACK if expected == official else official, output.getvalue())

    def test_setup_remembers_managed_only_when_unambiguous(self):
        root, app, stock = self.desktop_paths()
        marker = root / "desktop.prefer-managed"
        with patch.multiple(profile, ROOT=root, HOME=self.home, APP=app), patch.multiple(
            native, ROOT=root, LOGIN=self.home / ".zlogin", HOOK=root / "desktop-login.sh",
            DISABLED=root / "desktop.disabled", UPDATES=root / "desktop.staged-updates",
            eligible=lambda: True,
        ):
            stock.write_text("{}")
            with self.assertRaisesRegex(ValueError, "separate service"):
                native.reconcile("sync")
            self.assertFalse(marker.exists())
            stock.unlink()
            (app / "Resources/opencode-cli.version").write_text("2.6.6")
            native.reconcile("sync")
            self.assertFalse(marker.exists())
            (app / "Resources/opencode-cli.version").write_text("2.6.7")
            native.reconcile("status")
            self.assertFalse(marker.exists())
            native.reconcile("sync")
            self.assertTrue(profile.prefers_managed())
            # A fallback launch creates its own registration before next login.
            registration = self.home / ".local/state/opencode/service.json"
            registration.parent.mkdir(parents=True)
            registration.write_text("{}")
            native.reconcile("sync")
            self.assertTrue(profile.prefers_managed())
            native.reconcile("disable")
            native.reconcile("sync")
            self.assertFalse(marker.exists())
            with self.assertRaisesRegex(ValueError, "separate service"):
                native.reconcile("enable")
            self.assertFalse(marker.exists())
            native.reconcile("prefer-managed")
            self.assertTrue(profile.prefers_managed())
            self.assertEqual(registration.read_text(), "{}")

    @unittest.skipUnless(sys.platform == "darwin", "macOS zsh and plutil")
    def test_native_login(self):
        root, app, stock = self.desktop_paths()
        stock.write_text("{}")
        # Only substitute the installed app location and the parent identity.
        hook = (SCRIPTS / "opencode-desktop-login.sh").read_text()
        hook = hook.replace("/Applications/OpenCode.app/Contents", "$HOME/Contents")
        hook = hook.replace('$(/bin/ps -p "$PPID" -o comm=)', "$app/MacOS/OpenCode")
        probe = hook + '\nprint -r -- "${XDG_STATE_HOME:-stock}"'

        def run(**env):
            return subprocess.check_output(  # nosec B603 -- repository hook, fixed zsh, isolated fixture HOME
                ["/bin/zsh", "-fc", probe], text=True, timeout=10, env={"HOME": str(self.home), **env}).strip()

        self.assertEqual(run(), "stock")
        marker = root / "desktop.prefer-managed"
        for text, mode in (("managed", 0o600), ("managed\n\n", 0o600), ("managed\n", 0o620)):
            marker.write_text(text)
            marker.chmod(mode)
            self.assertEqual(run(), "stock")
            with patch.object(profile, "ROOT", root), self.assertRaises(ValueError):
                profile.prefers_managed()
        marker.chmod(0o600)
        self.assertEqual(run(), str(root / "state"))
        self.assertEqual(run(AIDEVOPS_OPENCODE_PROFILE="v1"), "stock")
        self.assertEqual(run(XDG_STATE_HOME="/custom"), "/custom")
        registration = root / "state/opencode/service.json"
        data = {"url": URL, "version": "2.6.6", "pid": os.getpid()}
        registration.write_text(json.dumps(data))
        self.assertEqual(run(), "stock")
        dead = subprocess.Popen(["/usr/bin/true"])  # nosec B603 -- fixed no-op to obtain a reaped PID
        dead.wait(timeout=5)
        registration.write_text(json.dumps(dict(data, pid=dead.pid)))
        self.assertEqual(run(), str(root / "state"))
        (app / "Resources/opencode-cli.version").write_text("2.6.5")
        self.assertEqual(run(), "stock")
        self.assertEqual(stock.read_text(), "{}")


if __name__ == "__main__":
    unittest.main()
