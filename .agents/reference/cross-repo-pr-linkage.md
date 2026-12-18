<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
# Cross-repo PR linkage (GH#43264)

A PR opened in a repository other than the dispatched issue's repo must link an
open **issue** in its own repo (t2449 merge gate).

1. Create a tracking issue there with `gh-write-helper.sh issue create` (origin/tier
   labels, originating case in the body), then use `Resolves #<local>`.
2. Never write `For #N` with a number borrowed from another repo or guessed:
   `gh-write-helper.sh pr create --repo` refuses links to pull requests, closed or
   missing issues.
3. A BLOCKED exit waiting on that PR to merge must emit
   `TERMINAL_BLOCKER_REASON=external_trigger_pending` and
   `TERMINAL_BLOCKER_TRIGGER=<repo>#<PR> merges`, never an unclassified blocker.
