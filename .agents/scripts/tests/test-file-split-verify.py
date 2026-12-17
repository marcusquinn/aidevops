#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""End-to-end tests for file-split-verify.py (shell and TS/JS splits, GH#43149)."""

import pathlib
import shutil
import subprocess  # nosec B404 -- fixed local git and verifier fixture commands only
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "file-split-verify.py"
GIT = shutil.which("git") or "/usr/bin/git"


def _git(repo, *args):
    subprocess.run(  # nosec B603 -- fixed system git binary and local fixture repo
        [GIT, *args],
        cwd=repo,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def _write_files(root, files):
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")


def _verify_split(base_files, head_files):
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        _git(root, "init", "-q", "-b", "main")
        _git(root, "config", "user.email", "test@example.com")
        _git(root, "config", "user.name", "Test")
        _write_files(root, base_files)
        _git(root, "add", ".")
        _git(root, "commit", "-q", "-m", "base")
        _write_files(root, head_files)
        _git(root, "add", ".")
        _git(root, "commit", "-q", "-m", "split")
        return subprocess.run(  # nosec B603 -- fixed local verifier script and fixture repo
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
            "import { shared } from './shared';\n\n"
            "interface HelperConfig {\n  retries: number;\n}\n\n"
            "function formatItem(name: string, cfg: HelperConfig): string {\n"
            "  return `${shared(name)}:${cfg.retries}`;\n}\n\n"
            "export function run(name: string): string {\n"
            "  return formatItem(name, { retries: 2 });\n}\n"
        )
        orchestrator_ts = (
            "import {\n  type HelperConfig,\n  formatItem,\n} from './mod-helpers';\n"
            "export { formatItem } from './mod-helpers';\n"
            "export type { HelperConfig } from './mod-helpers';\n\n"
            "export function run(name: string): string {\n"
            "  return formatItem(name, { retries: 2 });\n}\n"
        )
        helper_ts = (
            "// Extracted helpers (GH#43149)\n"
            "/* pure move banner */ // trailing note\n"
            "/*\n * Pure move from mod.ts\n */\n"
            "import { shared } from './shared';\n\n"
            "export interface HelperConfig {\n  retries: number;\n}\n\n"
            "export function formatItem(name: string, cfg: HelperConfig): string {\n"
            "  return `${shared(name)}:${cfg.retries}`;\n}\n"
        )
        proc = _verify_split(
            {"src/mod.ts": base_ts},
            {"src/mod.ts": orchestrator_ts, "src/mod-helpers.ts": helper_ts},
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        summary = proc.stdout.splitlines()[0]
        for token in ("removed-only=0", "review=0", "gated=0", "result=PASS"):
            self.assertIn(token, summary)

    def test_ts_negative_cases_fail_closed(self):
        base_fn = "function helper(x: number): number {\n  return x + 1;\n}\n"
        cases = (
            (
                "logic_mutation",
                {"src/a.ts": base_fn},
                {
                    "src/a.ts": "export * from './b';\n",
                    "src/b.ts": "export function helper(x: number): number {\n  return x + 2;\n}\n",
                },
                ("removed-only=1", "review=1", "result=FAIL"),
            ),
            (
                "signature_edit_and_new_export",
                {"src/a.ts": base_fn},
                {
                    "src/a.ts": "export * from './b';\n",
                    "src/b.ts": (
                        "export function helper(x: number, y = 0): number {\n  return x + 1;\n}\n"
                        "export const sneaky = 42;\n"
                    ),
                },
                ("removed-only=1", "review=2", "result=FAIL"),
            ),
            (
                "code_inside_import_block",
                {"src/a.ts": "export const keep = 1;\n"},
                {
                    "src/a.ts": "import {\n  evilCall(),\n} from './mod';\nexport const keep = 1;\n",
                },
                ("result=FAIL",),
            ),
            (
                "code_between_single_line_block_comments",
                {"src/a.ts": "export const keep = 1;\n"},
                {
                    "src/a.ts": "/* note */ runSideEffect(); /* end */\nexport const keep = 1;\n",
                },
                ("review=1", "result=FAIL"),
            ),
            (
                "code_after_multiline_block_comment_close",
                {"src/a.ts": "export const keep = 1;\n"},
                {
                    "src/a.ts": "/*\n * note\n */ runSideEffect();\nexport const keep = 1;\n",
                },
                ("result=FAIL",),
            ),
        )
        for name, base_files, head_files, expected in cases:
            with self.subTest(case=name):
                proc = _verify_split(base_files, head_files)
                self.assertEqual(proc.returncode, 1, proc.stdout)
                summary = proc.stdout.splitlines()[0]
                for token in expected:
                    self.assertIn(token, summary)

    def test_shell_split_unchanged_and_rejects_ts_import_syntax(self):
        base_sh = "#!/usr/bin/env bash\nfoo() {\n  echo hi\n}\n"
        ok_proc = _verify_split(
            {"main.sh": base_sh},
            {
                "main.sh": '#!/usr/bin/env bash\nsource "${SCRIPT_DIR}/sub.sh"\n',
                "sub.sh": (
                    "#!/usr/bin/env bash\n"
                    '[[ -n "${_SUB_LOADED:-}" ]] && return 0\n'
                    "_SUB_LOADED=1\nfoo() {\n  echo hi\n}\n"
                ),
            },
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stdout + ok_proc.stderr)
        self.assertIn("result=PASS", ok_proc.stdout.splitlines()[0])

        bad_proc = _verify_split(
            {"main.sh": base_sh},
            {"main.sh": base_sh + "import { x } from './y';\n"},
        )
        self.assertEqual(bad_proc.returncode, 1, bad_proc.stdout)
        self.assertIn("review=1", bad_proc.stdout.splitlines()[0])


if __name__ == "__main__":
    unittest.main()
