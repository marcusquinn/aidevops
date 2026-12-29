#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Regression tests for settings-only pnpm-workspace.yaml manifest parsing (GH#43813)."""

import importlib.util
from pathlib import Path
import sys
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS = TESTS_DIR.parent
sys.path.insert(0, str(SCRIPTS))


def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


manifest = _load_module("_worktree_dependency_manifest_test", SCRIPTS / "_worktree_dependency_manifest.py")
provision_tests = _load_module("test_worktree_dependency_provision", TESTS_DIR / "test-worktree-dependency-provision.py")


class WorkspaceManifestTests(unittest.TestCase):
    def test_settings_only_config_returns_no_patterns(self):
        config = b"allowBuilds:\n  cypress: true\nonlyBuiltDependencies:\n  - esbuild\n"
        self.assertEqual(manifest.workspace_patterns(config), [])

    def test_block_packages_still_parse_with_other_settings(self):
        config = b"allowBuilds:\n  cypress: true\npackages: # workspace globs\n  - 'packages/*'\n"
        self.assertEqual(manifest.workspace_patterns(config), ["packages/*"])

    def test_empty_or_inline_packages_fail_closed(self):
        for bad_config in (
            b"packages:\nallowBuilds:\n  cypress: true\n",
            b"packages:\n",
            b"packages: ['packages/*']\n",
            b"packages: []\n",
        ):
            with self.subTest(bad_config=bad_config.decode("utf-8").splitlines()[0]):
                with self.assertRaisesRegex(manifest.Rejected, "unsupported-workspace-pattern"):
                    manifest.workspace_patterns(bad_config)


class SettingsOnlyProvisionTests(unittest.TestCase):
    def setUp(self):
        self.fixture = provision_tests.ProvisionTests("runTest")
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.make_pnpm()

    def test_settings_only_pnpm_workspace_provisions_root(self):
        for parent in (self.fixture.repo, self.fixture.wt):
            (parent / "pnpm-workspace.yaml").write_text("allowBuilds:\n  cypress: true\n")
        self.fixture.run_restore()
        copied = self.fixture.wt / "node_modules" / "example" / "index.js"
        self.assertTrue(copied.resolve().is_relative_to(self.fixture.wt))
        self.assertEqual(copied.read_text(), "export const fixture = 1;\n")
        log = (self.fixture.root / "restore.log").read_text()
        self.assertEqual(log.count("outcome=provisioned elapsed_seconds="), 1)

    def test_settings_only_pnpm_workspace_enforces_hoisted(self):
        for parent in (self.fixture.repo, self.fixture.wt):
            (parent / "pnpm-workspace.yaml").write_text(
                "allowBuilds:\n  cypress: true\nnodeLinker: hoisted\n"
            )
        with self.assertRaisesRegex(provision_tests.provision.Rejected, "unsupported-node-linker-hoisted"):
            self.fixture.validate()


if __name__ == "__main__":
    unittest.main()
