#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for gh_quota_debug_request static endpoint classification."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import gh_native_response
import gh_quota_debug_request as qdr


class QuotaDebugRequestTests(unittest.TestCase):
    def test_standard_repos_paths(self) -> None:
        cases = [
            (b"/repos/owner/repo/issues?state=open", "repos-issues", "repos/:o/:r/issues"),
            (b"/repos/owner/repo/issues/42/comments", "repos-issues", "repos/:o/:r/issues/:id/comments"),
            (b"/repos/owner/repo/pulls/7/reviews", "repos-pulls", "repos/:o/:r/pulls/:id/reviews"),
            (b"/repos/owner/repo/collaborators/alice/permission", "repos-other", "repos/:o/:r/collaborators/:u/permission"),
            (b"/repos/owner/repo/git/matching-refs/heads/main", "repos-git", "repos/:o/:r/git/:id"),
            (b"/repos/owner/repo", "repos-other", "repos-other"),
        ]
        for target, want_class, want_family in cases:
            with self.subTest(target=target):
                self.assertEqual(qdr._endpoint_class(target), want_class)
                self.assertEqual(qdr._endpoint_family(target), want_family)

    def test_paginated_numeric_repositories_paths_match_repos_paths(self) -> None:
        cases = [
            (b"/repositories/123456789/issues?per_page=100&page=2", "repos-issues", "repos/:o/:r/issues"),
            (b"/repositories/123456789/issues/42/comments?page=3", "repos-issues", "repos/:o/:r/issues/:id/comments"),
            (b"/repositories/123456789/pulls?state=open&page=2", "repos-pulls", "repos/:o/:r/pulls"),
            (b"/repositories/123456789/pulls/99/reviews?page=2", "repos-pulls", "repos/:o/:r/pulls/:id/reviews"),
            (b"/repositories/123456789/actions/runs?page=2", "repos-actions", "repos/:o/:r/actions/:id"),
            (b"/repositories/123456789/commits?page=2", "repos-commits", "repos/:o/:r/commits"),
            (b"/repositories/123456789/contents/README.md?ref=abc", "repos-contents", "repos/:o/:r/contents/:id"),
            (b"/repositories/123456789/collaborators/alice/permission", "repos-other", "repos/:o/:r/collaborators/:u/permission"),
            (b"/repositories/123456789", "repos-other", "repos-other"),
        ]
        for target, want_class, want_family in cases:
            with self.subTest(target=target):
                got_class = qdr._endpoint_class(target)
                got_family = qdr._endpoint_family(target)
                self.assertEqual(got_class, want_class)
                self.assertEqual(got_family, want_family)
                self.assertNotIn("123456789", got_class)
                self.assertNotIn("123456789", got_family)

    def test_non_numeric_and_root_repositories_stay_other(self) -> None:
        cases = [
            (b"/repositories", "other", "other"),
            (b"/repositories/not-numeric/issues", "other", "other"),
            (b"/user", "users", "user"),
            (b"/rate_limit", "rate-limit", "rate-limit"),
            (b"/search/issues?q=foo", "search", "search"),
        ]
        for target, want_class, want_family in cases:
            with self.subTest(target=target):
                self.assertEqual(qdr._endpoint_class(target), want_class)
                self.assertEqual(qdr._endpoint_family(target), want_family)

    def test_native_request_labels_paginated_repositories(self) -> None:
        labels = gh_native_response.request_labels(
            ["api", "repositories/987654321/issues?per_page=100&page=2"]
        )
        self.assertEqual(
            labels,
            {
                "request_method": "GET",
                "endpoint_class": "repos-issues",
                "endpoint_family": "repos/:o/:r/issues",
            },
        )

    def test_request_metadata_handles_repositories_frame(self) -> None:
        frame = [
            b"* Request at 2026-12-08 05:00:00.000000000 +0000 UTC\n",
            b"> GET /repositories/424242/pulls/12/files?page=2 HTTP/2.0\r\n",
        ]
        self.assertEqual(
            qdr._request_metadata(frame),
            ("GET", "repos-pulls", "repos/:o/:r/pulls/:id/files"),
        )


if __name__ == "__main__":
    unittest.main()
