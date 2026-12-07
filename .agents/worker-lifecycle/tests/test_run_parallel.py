# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for worker-lifecycle parallel runner chunking and sharding."""

from __future__ import annotations

import unittest

from tests import run_parallel


class RunParallelShardingTest(unittest.TestCase):
    def test_parse_shard_accepts_valid_specs(self) -> None:
        self.assertEqual(run_parallel.parse_shard(None), (1, 1))
        self.assertEqual(run_parallel.parse_shard("1/2"), (1, 2))
        self.assertEqual(run_parallel.parse_shard("2/2"), (2, 2))
        self.assertEqual(run_parallel.parse_shard("3/4"), (3, 4))

    def test_parse_shard_rejects_malformed_or_out_of_range(self) -> None:
        for bad in ("", "0/2", "3/2", "1/0", "a/2", "1/2/3", "-1/2"):
            with self.subTest(spec=bad):
                with self.assertRaises(ValueError):
                    run_parallel.parse_shard(bad)

    def test_select_shard_chunks_partitions_disjointly_and_completely(self) -> None:
        chunks = [
            run_parallel.TestChunk(label=f"c{i}", test_ids=(f"t{i}a", f"t{i}b"))
            for i in range(9)
        ]
        for shard_total in (1, 2, 3, 4):
            with self.subTest(shard_total=shard_total):
                seen_labels: list[str] = []
                total_tests = 0
                for shard_index in range(1, shard_total + 1):
                    selected, count = run_parallel.select_shard_chunks(
                        chunks, shard_index, shard_total
                    )
                    self.assertGreater(count, 0)
                    seen_labels.extend(chunk.label for chunk in selected)
                    total_tests += count
                self.assertEqual(sorted(seen_labels), sorted(c.label for c in chunks))
                self.assertEqual(total_tests, len(chunks) * 2)

    def test_discover_chunks_prioritizes_launcher_paths_and_shards_all_tests(self) -> None:
        chunks, total_tests = run_parallel.discover_chunks(
            run_parallel.TESTS_DIR, run_parallel.PACKAGE_ROOT
        )
        self.assertGreater(total_tests, 0)
        self.assertTrue(chunks[0].label.startswith("tests.test_launcher_paths"))
        launcher_chunks = [
            chunk for chunk in chunks if chunk.label.startswith("tests.test_launcher_paths")
        ]
        self.assertTrue(all(len(chunk.test_ids) <= 2 for chunk in launcher_chunks))

        shard1, count1 = run_parallel.select_shard_chunks(chunks, 1, 2)
        shard2, count2 = run_parallel.select_shard_chunks(chunks, 2, 2)
        ids1 = {tid for chunk in shard1 for tid in chunk.test_ids}
        ids2 = {tid for chunk in shard2 for tid in chunk.test_ids}
        self.assertEqual(ids1 & ids2, set())
        self.assertEqual(count1 + count2, total_tests)
        self.assertEqual(len(ids1 | ids2), total_tests)


if __name__ == "__main__":
    unittest.main()
