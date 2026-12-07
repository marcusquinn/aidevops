# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Run worker-lifecycle unittest modules concurrently with fail-closed accounting."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import os
from pathlib import Path
import re
import subprocess  # nosec B404 # fixed unittest module subprocess runner
import sys
import time

TESTS_DIR = Path(__file__).resolve().parent
PACKAGE_ROOT = TESTS_DIR.parent
RAN_RE = re.compile(r"^Ran (\d+) tests? in ", re.MULTILINE)


@dataclass(frozen=True)
class ModuleResult:
    module: str
    returncode: int
    tests_run: int
    elapsed: float
    output: str

    @property
    def ok(self) -> bool:
        return self.returncode == 0 and self.tests_run > 0


def discover_modules(tests_dir: Path) -> list[str]:
    """Return test module names ordered largest-first for LPT scheduling."""
    paths = sorted(
        tests_dir.glob("test_*.py"),
        key=lambda path: (-path.stat().st_size, path.name),
    )
    return [f"tests.{path.stem}" for path in paths]


def _worker_env(package_root: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    existing = env.get("PYTHONPATH", "")
    root_text = str(package_root)
    env["PYTHONPATH"] = f"{root_text}{os.pathsep}{existing}" if existing else root_text
    return env


def run_module(module: str, package_root: Path) -> ModuleResult:
    """Execute one unittest module in an isolated Python subprocess."""
    started = time.monotonic()
    completed = subprocess.run(  # nosec B603 # fixed unittest module invocation
        [sys.executable, "-B", "-m", "unittest", module],
        cwd=str(package_root),
        env=_worker_env(package_root),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
    elapsed = time.monotonic() - started
    output = completed.stdout or ""
    matches = RAN_RE.findall(output)
    tests_run = int(matches[-1]) if matches else 0
    return ModuleResult(module, completed.returncode, tests_run, elapsed, output)


def _print_result(result: ModuleResult) -> None:
    status = "PASS" if result.ok else "FAIL"
    print(
        f"{status} {result.module} ({result.tests_run} tests, {result.elapsed:.2f}s)",
        flush=True,
    )
    if not result.ok:
        print(f"--- {result.module} output (rc={result.returncode}) ---", flush=True)
        print(result.output.rstrip(), flush=True)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--workers",
        type=int,
        default=max(1, os.cpu_count() or 1),
        help="Maximum concurrent test module workers.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    modules = discover_modules(TESTS_DIR)
    if not modules:
        print("FAIL no worker-lifecycle test modules discovered", file=sys.stderr)
        return 1

    workers = max(1, min(args.workers, len(modules)))
    started = time.monotonic()
    results: list[ModuleResult] = []
    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = [executor.submit(run_module, mod, PACKAGE_ROOT) for mod in modules]
        for future in as_completed(futures):
            result = future.result()
            results.append(result)
            _print_result(result)

    total_tests = sum(item.tests_run for item in results)
    failures = [item for item in results if not item.ok]
    elapsed = time.monotonic() - started
    print(
        f"Ran {total_tests} tests across {len(results)} modules "
        f"in {elapsed:.2f}s (workers={workers})",
        flush=True,
    )
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
