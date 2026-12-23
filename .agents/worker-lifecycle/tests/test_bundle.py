"""Single-file distribution must work without a checkout on sys.path."""

import ast
import os
from pathlib import Path
import re
import subprocess  # nosec B404 # bounded execution of locally built test artifacts
import sys
import tempfile
import unittest
import zipfile

from worker_lifecycle.bundle import build


def _extract_scripts(bundle: Path, root: Path) -> tuple[Path, list[str]]:
    scripts_dir = root / "scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    modules: list[str] = []
    with zipfile.ZipFile(bundle) as archive:
        for info in archive.infolist():
            if info.file_size > 262144:
                raise AssertionError(f"bundle member exceeds 262144 bytes: {info.filename} ({info.file_size})")
            if not info.filename.startswith("scripts/"):
                continue
            target = root / info.filename
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.read(info))
            if info.filename.endswith(".py"):
                modules.append(info.filename[len("scripts/"):-3])
    return scripts_dir, sorted(modules)


class BundleContract(unittest.TestCase):
    def test_registry_bundle_contains_shared_archive_validator(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            bundle = root / "registry.pyz"
            build(bundle, suite="registry")
            imported = subprocess.run(  # nosec B603 # imports locally built bundle
                [sys.executable, "-I", "-B", "-c",
                 "import sys; sys.path.insert(0, sys.argv[1]); "
                 "import worker_lifecycle.cleanup; "
                 "from worker_lifecycle.archive_path import validate_archive_path",
                 str(bundle)],
                cwd=root, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(imported.returncode, 0, imported.stderr)

    def test_registry_bundle_imports_every_bundled_module(self):
        """The exact allowlist must cover the import closure of what it bundles (GH#38411)."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            bundle = root / "registry.pyz"
            build(bundle, suite="registry")
            with zipfile.ZipFile(bundle) as archive:
                # Importing the dispatchers alone never executes their lazy imports.
                for dispatcher in ("registry", "cleanup_cli"):
                    source = archive.read(f"worker_lifecycle/{dispatcher}.py")
                    for node in ast.walk(ast.parse(source)):
                        if isinstance(node, ast.ImportFrom) and node.level == 1:
                            targets = [node.module] if node.module else [a.name for a in node.names]
                            for target in targets:
                                self.assertIn(f"worker_lifecycle/{target}.py", archive.namelist())
                modules = sorted(
                    name[:-3].replace("/", ".").removesuffix(".__init__")
                    for name in archive.namelist()
                    if name.endswith(".py") and name.startswith(("worker_lifecycle/", "tests/"))
                )
            imported = subprocess.run(  # nosec B603 # imports locally built bundle
                [sys.executable, "-I", "-B", "-c",
                 "import importlib, sys; sys.path.insert(0, sys.argv[1]); "
                 "[importlib.import_module(name) for name in sys.argv[2:]]",
                 str(bundle), *modules],
                cwd=root, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(imported.returncode, 0, imported.stderr)

    def test_registry_bundle_imports_every_bundled_script_module(self):
        """Every bundled scripts/*.py module must resolve its top-level imports in isolation (GH#43531)."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            bundle = root / "registry.pyz"
            build(bundle, suite="registry")
            scripts_dir, script_modules = _extract_scripts(bundle, root)
            self.assertTrue(script_modules)
            imported = subprocess.run(  # nosec B603 # imports extracted bundle scripts
                [sys.executable, "-I", "-B", "-c",
                 "import importlib, sys; sys.path.insert(0, sys.argv[1]); "
                 "[importlib.import_module(name) for name in sys.argv[2:]]",
                 str(scripts_dir), *script_modules],
                cwd=root, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(imported.returncode, 0, imported.stderr)

    def test_registry_bundle_covers_archive_local_import_closure(self):
        """Function-local worktree_archive_* imports and active git_snapshot paths must stay bundled (GH#43531)."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            bundle = root / "registry.pyz"
            build(bundle, suite="registry")
            scripts_dir, script_modules = _extract_scripts(bundle, root)
            bundled = set(script_modules)

            missing_ast: list[tuple[str, str]] = []
            for module in script_modules:
                source = (scripts_dir / f"{module}.py").read_text(encoding="utf-8")
                tree = ast.parse(source, filename=f"scripts/{module}.py")
                for node in ast.walk(tree):
                    if isinstance(node, ast.Import):
                        targets = [alias.name.split(".")[0] for alias in node.names]
                    elif isinstance(node, ast.ImportFrom) and node.module:
                        targets = [node.module.split(".")[0]]
                    else:
                        continue
                    for target in targets:
                        if target.startswith("worktree_archive_") and target not in bundled:
                            missing_ast.append((module, target))
            self.assertEqual(missing_ast, [], f"missing worktree_archive_* imports in ARCHIVE_SOURCES: {missing_ast}")

            helper_text = (scripts_dir / "worktree-archive-helper.sh").read_text(encoding="utf-8")
            helper_imports = sorted(set(re.findall(r"from\s+(worktree_archive_[a-zA-Z0-9_]+)\s+import", helper_text)))
            missing_helper = [name for name in helper_imports if name not in bundled]
            self.assertEqual(missing_helper, [], f"missing helper inline imports in ARCHIVE_SOURCES: {missing_helper}")

            repo = root / "repo"
            repo.mkdir()
            git_env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
            git_env.update(
                HOME=str(root), GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                GIT_TERMINAL_PROMPT="0", GIT_AUTHOR_NAME="Fixture", GIT_COMMITTER_NAME="Fixture",
                GIT_AUTHOR_EMAIL="fixture@example.invalid", GIT_COMMITTER_EMAIL="fixture@example.invalid",
            )
            for git_args in (
                ["git", "init", "-q", str(repo)],
                ["git", "-C", str(repo), "commit", "--allow-empty", "-qm", "base"],
            ):
                res = subprocess.run(  # nosec B603 B607 # disposable git fixture
                    git_args, cwd=root, env=git_env, capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(res.returncode, 0, res.stderr)

            snapshot = subprocess.run(  # nosec B603 # executes extracted bundle script in isolation
                [sys.executable, "-I", "-B", "-c",
                 "import sys; sys.path.insert(0, sys.argv[1]); "
                 "from worktree_archive_snapshot import git_snapshot; "
                 "from worktree_archive_local_verify import verify_local; "
                 "assert callable(verify_local); "
                 "assert isinstance(git_snapshot(sys.argv[2]), dict)",
                 str(scripts_dir), str(repo)],
                cwd=root, env=git_env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(snapshot.returncode, 0, snapshot.stderr)

            helper_check = subprocess.run(  # nosec B603 B607 # exercises bundled shell source closure
                ["bash", str(scripts_dir / "worktree-archive-helper.sh"), "--help"],
                cwd=root, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(helper_check.returncode, 0, helper_check.stderr)

    def test_reproducible_and_preserves_failed_exit_status(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            first, second = root / "first.pyz", root / "second.pyz"
            build(first)
            build(second)
            self.assertEqual(first.read_bytes(), second.read_bytes())
            with self.assertRaises(FileExistsError):
                build(first)
            with zipfile.ZipFile(first) as archive:
                self.assertNotIn("worker_lifecycle/storage.py", archive.namelist())
            listed = subprocess.run([sys.executable, "-I", "-B", str(first), "--list-checks"],  # nosec B603 # bundle built above
                                    cwd=root, capture_output=True, text=True, timeout=5)
            self.assertEqual(listed.returncode, 0, listed.stderr)
            # Selecting the existing bundle as report output must fail without
            # overwriting it, and the zipapp must propagate main()'s exit code.
            failed = subprocess.run([sys.executable, "-I", "-B", str(first), "--samples", "1",  # nosec B603 # bundle built above
                                     "--output", str(first)], cwd=root, capture_output=True,
                                    text=True, timeout=35)
            self.assertEqual(failed.returncode, 2, failed.stdout)
            self.assertEqual(first.read_bytes(), second.read_bytes())


if __name__ == "__main__":
    unittest.main()
