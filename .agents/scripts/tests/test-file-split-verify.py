#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""End-to-end tests for file-split-verify.py (shell and TS/JS splits, GH#43149)."""

import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "file-split-verify.py"


def _git(repo, *args):
    subprocess.run(
        ["git", *args],
        cwd=repo,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def _init_repo(root, files):
    _git(root, "init", "-q", "-b", "main")
    _git(root, "config", "user.email", "test@example.com")
    _git(root, "config", "user.name", "Test")
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(root, "add", ".")
    _git(root, "commit", "-q", "-m", "base")


def _commit_changes(root, files):
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(root, "add", ".")
    _git(root, "commit", "-q", "-m", "split")


def _run_verifier(root):
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--base", "HEAD^", "--head", "HEAD"],
        cwd=root,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )


class FileSplitVerifyTests(unittest.TestCase):
    """Verify pure-move detection for shell and TS/JS splits."""

    def test_ts_pure_move_with_imports_reexports_and_export_promotion_passes(self):
        base_ts = (
            "import { shared } from './shared';\n"
            "\n"
            "interface HelperConfig {\n"
            "  retries: number;\n"
            "}\n"
            "\n"
            "function formatItem(name: string, cfg: HelperConfig): string {\n"
            "  return `${shared(name)}:${cfg.retries}`;\n"
            "}\n"
            "\n"
            "export function run(name: string): string {\n"
            "  return formatItem(name, { retries: 2 });\n"
            "}\n"
        )
        orchestrator_ts = (
            "import {\n"
            "  type HelperConfig,\n"
            "  formatItem,\n"
            "} from './mod-helpers';\n"
            "export { formatItem } from './mod-helpers';\n"
            "export type { HelperConfig } from './mod-helpers';\n"
            "\n"
            "export function run(name: string): string {\n"
            "  return formatItem(name, { retries: 2 });\n"
            "}\n"
        )
        helper_ts = (
            "// Extracted helpers (GH#43149)\n"
            "/*\n"
            " * Pure move from mod.ts\n"
            " */\n"
            "import { shared } from './shared';\n"
            "\n"
            "export interface HelperConfig {\n"
            "  retries: number;\n"
            "}\n"
            "\n"
            "export function formatItem(name: string, cfg: HelperConfig): string {\n"
            "  return `${shared(name)}:${cfg.retries}`;\n"
            "}\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"src/mod.ts": base_ts})
            _commit_changes(root, {"src/mod.ts": orchestrator_ts, "src/mod-helpers.ts": helper_ts})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        first_line = proc.stdout.splitlines()[0]
        self.assertIn("removed-only=0", first_line)
        self.assertIn("review=0", first_line)
        self.assertIn("gated=0", first_line)
        self.assertIn("result=PASS", first_line)

    def test_ts_logic_mutation_still_fails(self):
        base_ts = (
            "function helper(x: number): number {\n"
            "  return x + 1;\n"
            "}\n"
        )
        moved_ts = (
            "export function helper(x: number): number {\n"
            "  return x + 2;\n"
            "}\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"src/a.ts": base_ts})
            _commit_changes(root, {"src/a.ts": "export * from './b';\n", "src/b.ts": moved_ts})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        first_line = proc.stdout.splitlines()[0]
        self.assertIn("removed-only=1", first_line)
        self.assertIn("review=1", first_line)
        self.assertIn("result=FAIL", first_line)

    def test_ts_new_exported_function_or_edited_signature_fails(self):
        base_ts = (
            "function helper(x: number): number {\n"
            "  return x;\n"
            "}\n"
        )
        moved_ts = (
            "export function helper(x: number, y = 0): number {\n"
            "  return x;\n"
            "}\n"
            "export const sneaky = 42;\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"src/a.ts": base_ts})
            _commit_changes(root, {"src/a.ts": "export * from './b';\n", "src/b.ts": moved_ts})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        first_line = proc.stdout.splitlines()[0]
        self.assertIn("removed-only=1", first_line)
        self.assertIn("review=2", first_line)
        self.assertIn("result=FAIL", first_line)

    def test_ts_unclosed_import_block_with_code_fails_closed(self):
        base_ts = "export const keep = 1;\n"
        bad_ts = (
            "import {\n"
            "  evilCall(),\n"
            "} from './mod';\n"
            "export const keep = 1;\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"src/a.ts": base_ts})
            _commit_changes(root, {"src/a.ts": bad_ts})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("result=FAIL", proc.stdout.splitlines()[0])

    def test_shell_split_unchanged_and_rejects_ts_import_syntax(self):
        base_sh = (
            "#!/usr/bin/env bash\n"
            "foo() {\n"
            "  echo hi\n"
            "}\n"
        )
        orch_sh = (
            "#!/usr/bin/env bash\n"
            'source "${SCRIPT_DIR}/sub.sh"\n'
        )
        sub_sh = (
            "#!/usr/bin/env bash\n"
            '[[ -n "${_SUB_LOADED:-}" ]] && return 0\n'
            "_SUB_LOADED=1\n"
            "foo() {\n"
            "  echo hi\n"
            "}\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"main.sh": base_sh})
            _commit_changes(root, {"main.sh": orch_sh, "sub.sh": sub_sh})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("result=PASS", proc.stdout.splitlines()[0])

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            _init_repo(root, {"main.sh": base_sh})
            _commit_changes(root, {"main.sh": base_sh + "import { x } from './y';\n"})
            proc = _run_verifier(root)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("review=1", proc.stdout.splitlines()[0])


if __name__ == "__main__":
    unittest.main()
