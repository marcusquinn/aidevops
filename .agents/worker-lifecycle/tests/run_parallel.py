# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Run worker-lifecycle unittest chunks concurrently with fail-closed accounting."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import os
from pathlib import Path
import re
import subprocess  # nosec B404 # fixed unittest chunk subprocess runner
import sys
import time
import unittest

TESTS_DIR = Path(__file__).resolve().parent
PACKAGE_ROOT = TESTS_DIR.parent
RAN_RE = re.compile(r"^Ran (\d+) tests? in ", re.MULTILINE)
DEFAULT_CHUNK_SIZE = 4
# Modules whose per-test cost exceeds their source byte size (for example,
# spawning multiple Bash/sandbox or Git-archive subprocesses). Ordering them
# ahead of file-size sorting prevents a slow tail chunk and keeps round-robin
# shards balanced across CI runners.
HEAVY_MODULE_PRIORITY: dict[str, int] = {
    "tests.test_launcher_paths": 0,
    "tests.test_retirement": 1,
    "tests.test_retirement_resume": 1,
    "tests.test_retirement_cleanup": 1,
    "tests.test_preservation": 2,
    "tests.test_foreign_retirement": 3,
    "tests.test_local_archive_verification": 4,
    "tests.test_admission_recovery": 5,
}
MODULE_CHUNK_SIZE_OVERRIDES: dict[str, int] = {
    "tests.test_launcher_paths": 2,
}


@dataclass(frozen=True)
class TestChunk:
    label: str
    test_ids: tuple[str, ...]


@dataclass(frozen=True)
class ChunkResult:
    label: str
    returncode: int
    expected: int
    tests_run: int
    elapsed: float
    output: str

    @property
    def ok(self) -> bool:
        return (
            self.returncode == 0
            and self.expected > 0
            and self.tests_run == self.expected
        )


def _iter_test_cases(suite: unittest.TestSuite) -> list[unittest.TestCase]:
    cases: list[unittest.TestCase] = []
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            cases.extend(_iter_test_cases(item))
        else:
            cases.append(item)
    return cases


def _module_size_order(tests_dir: Path) -> dict[str, int]:
    return {
        f"tests.{path.stem}": path.stat().st_size
        for path in tests_dir.glob("test_*.py")
    }


def discover_chunks(
    tests_dir: Path,
    package_root: Path,
    chunk_size: int = DEFAULT_CHUNK_SIZE,
) -> tuple[list[TestChunk], int]:
    """Discover all unittest cases and split large modules into LPT chunks."""
    root_text = str(package_root)
    if root_text not in sys.path:
        sys.path.insert(0, root_text)

    loader = unittest.TestLoader()
    grouped: dict[str, list[str]] = {}
    for path in sorted(tests_dir.glob("test_*.py"), key=lambda item: item.name):
        mod_name = f"tests.{path.stem}"
        suite = loader.loadTestsFromName(mod_name)
        for case in _iter_test_cases(suite):
            test_id = case.id()
            if test_id.startswith("unittest.loader."):
                raise RuntimeError(f"unittest discovery failed: {test_id}")
            grouped.setdefault(mod_name, []).append(test_id)

    sizes = _module_size_order(tests_dir)
    ordered_modules = sorted(
        grouped.keys(),
        key=lambda mod: (
            HEAVY_MODULE_PRIORITY.get(mod, len(HEAVY_MODULE_PRIORITY)),
            -sizes.get(mod, 0),
            -len(grouped[mod]),
            mod,
        ),
    )
    default_step = max(1, chunk_size)
    chunks: list[TestChunk] = []
    total_tests = 0
    for mod in ordered_modules:
        ids = sorted(grouped[mod])
        total_tests += len(ids)
        override = MODULE_CHUNK_SIZE_OVERRIDES.get(mod)
        step = min(default_step, override) if override is not None else default_step
        slices = [ids[i : i + step] for i in range(0, len(ids), step)]
        part_count = len(slices)
        for index, part in enumerate(slices, start=1):
            label = f"{mod}[{index}/{part_count}]" if part_count > 1 else mod
            chunks.append(TestChunk(label=label, test_ids=tuple(part)))
    return chunks, total_tests


def parse_shard(spec: str | None) -> tuple[int, int]:
    """Parse an optional 1-based INDEX/TOTAL shard specification (fail-closed)."""
    if spec is None:
        return 1, 1
    parts = spec.split("/")
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        raise ValueError(f"invalid --shard specification {spec!r}; expected INDEX/TOTAL")
    shard_index, shard_total = int(parts[0]), int(parts[1])
    if shard_total < 1 or shard_index < 1 or shard_index > shard_total:
        raise ValueError(
            f"out-of-range --shard {spec!r}; expected 1 <= INDEX <= TOTAL"
        )
    return shard_index, shard_total


def select_shard_chunks(
    chunks: list[TestChunk], shard_index: int, shard_total: int
) -> tuple[list[TestChunk], int]:
    """Select one round-robin shard from LPT-ordered chunks."""
    if shard_total < 1 or shard_index < 1 or shard_index > shard_total:
        raise ValueError(
            f"out-of-range shard {shard_index}/{shard_total}; expected 1 <= INDEX <= TOTAL"
        )
    selected = chunks[shard_index - 1 :: shard_total]
    expected_tests = sum(len(chunk.test_ids) for chunk in selected)
    return selected, expected_tests


def _worker_env(package_root: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    existing = env.get("PYTHONPATH", "")
    root_text = str(package_root)
    env["PYTHONPATH"] = f"{root_text}{os.pathsep}{existing}" if existing else root_text
    return env


def run_chunk(chunk: TestChunk, package_root: Path) -> ChunkResult:
    """Execute one unittest chunk in an isolated Python subprocess."""
    started = time.monotonic()
    completed = subprocess.run(  # nosec B603 # fixed unittest chunk invocation
        [sys.executable, "-B", "-m", "unittest", *chunk.test_ids],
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
    return ChunkResult(
        label=chunk.label,
        returncode=completed.returncode,
        expected=len(chunk.test_ids),
        tests_run=tests_run,
        elapsed=elapsed,
        output=output,
    )


def _print_result(result: ChunkResult) -> None:
    status = "PASS" if result.ok else "FAIL"
    print(
        f"{status} {result.label} "
        f"({result.tests_run}/{result.expected} tests, {result.elapsed:.2f}s)",
        flush=True,
    )
    if not result.ok:
        print(f"--- {result.label} output (rc={result.returncode}) ---", flush=True)
        print(result.output.rstrip(), flush=True)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--workers",
        type=int,
        default=max(1, os.cpu_count() or 1),
        help="Maximum concurrent test chunk workers.",
    )
    parser.add_argument(
        "--chunk-size",
        type=int,
        default=DEFAULT_CHUNK_SIZE,
        help="Maximum test methods per worker chunk.",
    )
    parser.add_argument(
        "--shard",
        default=None,
        help="Optional 1-based shard selection (INDEX/TOTAL) using round-robin LPT.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        shard_index, shard_total = parse_shard(args.shard)
        all_chunks, discovered_total = discover_chunks(
            TESTS_DIR, PACKAGE_ROOT, chunk_size=args.chunk_size
        )
        chunks, expected_total = select_shard_chunks(
            all_chunks, shard_index, shard_total
        )
    except (RuntimeError, ValueError) as exc:
        print(f"FAIL {exc}", file=sys.stderr)
        return 1
    if not chunks or expected_total <= 0:
        print("FAIL no worker-lifecycle tests discovered for shard", file=sys.stderr)
        return 1

    workers = max(1, min(args.workers, len(chunks)))
    started = time.monotonic()
    results: list[ChunkResult] = []
    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = [executor.submit(run_chunk, chunk, PACKAGE_ROOT) for chunk in chunks]
        for future in as_completed(futures):
            result = future.result()
            results.append(result)
            _print_result(result)

    total_tests = sum(item.tests_run for item in results)
    failures = [item for item in results if not item.ok]
    elapsed = time.monotonic() - started
    count_mismatch = total_tests != expected_total
    shard_note = (
        f", shard={shard_index}/{shard_total} of {discovered_total}"
        if shard_total > 1
        else ""
    )
    print(
        f"Ran {total_tests}/{expected_total} tests across {len(results)} chunks "
        f"in {elapsed:.2f}s (workers={workers}{shard_note})",
        flush=True,
    )
    if count_mismatch:
        print(
            f"FAIL test count mismatch: expected {expected_total}, ran {total_tests}",
            file=sys.stderr,
        )
    return 1 if failures or count_mismatch else 0


if __name__ == "__main__":
    raise SystemExit(main())
