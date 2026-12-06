<!-- aidevops:brief-schema=v2 -->

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
# t19599: fix(profile): split contribution chart GraphQL batches on GitHub 502 timeouts

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `profile README contributions chart update` → 5 hits — relevant lesson: profile contribution reads must stay sequential and fail closed (PR #26944 corruption from parallel `gh api`); no prior lesson on GraphQL 502s
- [x] Discovery pass: 0 commits / 0 merged PRs / 0 open PRs touch target files in last 48h (`prework-discovery-helper.sh`, 2026-12-06)
- [x] File refs verified: 9 refs checked, all present at HEAD (`profile-contribution-chart.py:36-52,65-101,147-166`, `test-profile-contribution-chart.py:27-33,65-77,86-91`, `profile-contribution-chart.md:23-29`, `profile-readme-helper.sh:1088-1093`, `test-profile-readme-boundary.sh:102-103`)
- [x] Tier: `tier:standard` — not simple: bisect/split recursion and error classification need implementation judgement; no unresolved architecture/trust decision
- [x] Seeded draft PR decision recorded: skipped — diagnosis is complete and the change is small; a seed adds little over the skeleton below

## Origin

- **Created:** 2026-12-06
- **Session:** opencode:interactive
- **Created by:** marcusquinn (ai-interactive)
- **Conversation context:** The user reported that the Total Contributions chart on the public GitHub profile README stopped updating. Diagnosis found that every daily refresh since 2026-11-02 failed closed: the published `assets/contributions/total.json` still says `updated: 2026-11-01`, `through: 2026-10-31`.

## What

The daily chart refresh (`profile-contribution-chart.py`) must keep completing when GitHub's GraphQL API returns HTTP 502/503/504 or times out on heavy query batches. When a batch fails that way, split it into smaller batches. When a single month fails, split that month by date. Then sum the sub-window totals back into the same monthly records. Published output (`total.json` schema `aidevops.total-contributions/v1` and both SVGs) stays unchanged in shape. The refresh warning must also name the failure class, so the next diagnosis does not need ad-hoc scripts.

## Why

GitHub computes `contributionsCollection` server-side, and query time grows with contribution volume. Measured on 2026-12-06 for this account:

- Single months: 2026-03 (17,243 contributions) 5.2s; 2026-10 (13,989) 3.6s; 2026-11 (25,904) 4.9s.
- Batches: 2026-10..2026-12 (3 aliases) → `gh: HTTP 502` after 11.1s; 2026-07..2026-12 (6 aliases) → 502 after 11.5s; 2026-01..2026-06 (6) → OK in 9.3s.
- The current fixed batch of 12 months (2026-01..2026-12) → 502 after 10.8s on every run.

`graphql()` turns the 502 into `FetchError`. `refresh()` then prints `Warning: GitHub chart refresh unavailable; retaining the last successful chart` and keeps the stale chart. No fresh `total.json` gets written, so the hourly `sh.aidevops.profile-readme-update` job retries and fails about 14 GraphQL calls every hour, indefinitely. The README stats keep updating, so the stale chart is easy to miss. Heavy users of aidevops (high automated contribution volume) all hit the same ceiling.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** Skeleton only, not complete oldString/newString.
- [x] **Targets and reference pattern verified?**
- [ ] **No semantic or design decision remains?** Recursion shape and budget value are left to the worker within the stated rules.
- [x] **Bounded, reversible, low-consequence impact?**
- [x] **No stateful coordination to invent?**
- [x] **Focused verification and rollback are explicit?**
- [x] **No dispatch-path risk override?** None of the target files are listed in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** The pattern is known (fixed GraphQL batching inside a decided fail-closed boundary), but the bisect/date-split recursion and transient-error classification need local implementation choices → tier:standard.

## PR Conventions

Leaf task: the PR uses `Resolves #NNN`.

## How (Approach)

### Worker Quick-Start

```bash
# Current fixed batching (replace):    .agents/scripts/profile-contribution-chart.py:77-95
# Error funnel to classify:            .agents/scripts/profile-contribution-chart.py:36-52 (check=True hides 502 in CalledProcessError)
# Warning to enrich:                   .agents/scripts/profile-contribution-chart.py:162-166
# Fixture client pattern for tests:    .agents/scripts/tests/test-profile-contribution-chart.py:27-33 (regex over "(m\d+):contributionsCollection")
# A 502 from gh: returncode=1, stderr contains "gh: HTTP 502", stdout is nginx HTML (not JSON).
```

### Files to Modify

- `EDIT: .agents/scripts/profile-contribution-chart.py:32-101,162-166`: add `TransientFetchError(FetchError)`, classify gateway/timeout failures in `graphql()`, replace the fixed 12-month batching loop in `fetch_history()` with adaptive splitting under a request budget, and include the fixed-string failure reason in the refresh warning.
- `EDIT: .agents/scripts/tests/test-profile-contribution-chart.py`: add focused cases for batch bisection, single-month date splitting, and persistent-failure fail-closed with a bounded request count. Justification: the 502 depends on live GitHub load and cannot be reproduced deterministically, so the fixture client is the cheapest way to prove the split path.
- `EDIT: .agents/scripts/profile-contribution-chart.md:23-26`: replace "at most 12 monthly aliases per request ... about 14 requests" with the adaptive-splitting description and the request budget.

### Complete Write Surface

- **Callers/readers:** `profile-readme-helper.sh:1088-1093` runs `python3 profile-contribution-chart.py --repo --readme --user [--dry-run]`. A non-zero exit aborts the README update, while `refresh()` returning False (FetchError) only warns. That contract must stay the same: `TransientFetchError` subclasses `FetchError`, so the existing `except FetchError` at line 164 still catches it. `main()` (lines 191-209) is unchanged.
- **Writers/mutation paths:** `refresh()` staging plus `os.replace` (lines 178-186) is unchanged. Writes happen only after `fetch_history()` returns complete, validated data.
- **Existing verification/tests:** `.agents/scripts/tests/test-profile-contribution-chart.py` (`test_history_is_batched_into_at_most_twelve_months` must still pass: keep the initial batch size at 12 when there are no failures); `.agents/scripts/tests/test-profile-readme-boundary.sh` copies `profile-contribution-chart.py` and `profile_contribution_data.py` (lines 102-103). Do not add a new Python module, or that copy list must also change.
- **Schemas/config:** `total.json` schema `aidevops.total-contributions/v1` (`profile_contribution_data.py` `valid_history`) is unchanged; only monthly totals are published.
- **Generated/deployed mirrors:** `setup.sh` deploys the file to `~/.aidevops/agents/scripts/profile-contribution-chart.py`; the launchd job runs the deployed copy. No generated files.
- **Migrations/backfills:** N/A because `assets/contributions/total.json` is fully regenerated on each successful day: the first successful run after deployment rebuilds the full monthly history through the prior UTC day and publishes it in the normal combined README commit.
- **Cleanup/rollback paths:** reverting the change to `.agents/scripts/profile-contribution-chart.py` restores fixed batching; fail-closed retention in `refresh()` means the old chart stays published either way. No temp state beyond the existing `.contribution-chart-*` staging directory, which `tempfile.TemporaryDirectory` removes.

### Implementation Steps

1. In `graphql()`, use `check=False` and inspect the result. `subprocess.TimeoutExpired` → `TransientFetchError`. A non-zero return code whose stderr contains `HTTP 502`, `HTTP 503` or `HTTP 504` → `TransientFetchError`. Any other non-zero code, bad JSON, GraphQL `errors`, or identity mismatch → plain `FetchError`, as today. Never include stderr/stdout content in exception messages (fixed strings only).
2. Replace the batching loop in `fetch_history()` with a helper that returns totals aligned with the input windows:

```python
class TransientFetchError(FetchError):
    """GitHub gateway timeout/overload; a smaller query may succeed."""

MAX_CONTRIBUTION_REQUESTS = 120  # identity + batches + split retries; bounded

def _window_totals(login, windows, client, budget):
    """Sequential, fail-closed totals for (begin, end) windows; split on transient errors."""
    budget.spend()  # raises FetchError("Contribution request budget exhausted") past the cap
    try:
        response = client(_batch_query(windows), login)
    except TransientFetchError:
        if len(windows) > 1:
            middle = len(windows) // 2
            return _window_totals(login, windows[:middle], client, budget) + \
                _window_totals(login, windows[middle:], client, budget)
        halves = _split_by_date(windows[0])  # None when the window is a single UTC day
        if halves is None:
            raise
        return [sum(_window_totals(login, halves, client, budget))]
    return [_validated_total(response, f"m{i}") for i in range(len(windows))]
```

   Keep month labels from `monthly_windows()`. `_split_by_date` splits at a UTC midnight, giving two disjoint windows with no gap or overlap (the first ends at `T23:59:59Z`, the second starts at `T00:00:00Z`). `_validated_total` keeps the current `type(total) is int and total >= 0` checks and the "Missing contribution month" / "Incomplete contribution totals" errors. Initial batches stay at 12 windows, and all requests stay strictly sequential.
3. In `refresh()`, change the warning to `Warning: GitHub chart refresh unavailable ({exc}); retaining the last successful chart`. Safe because every `FetchError` message is a fixed literal from this module.
4. Add tests modelled on the fixture `client` at lines 27-33. Use a window-aware client whose total equals the number of days in each window, so date splitting preserves the sum:
   - Batch bisection: raise `chart.TransientFetchError` for any query with more than 2 aliases; assert month totals match the non-failing client.
   - Single-month split: raise for any query containing a whole-month window for one chosen month; assert that month's total equals its day count.
   - Persistent failure: raise for every contribution query; assert `chart.FetchError` and that the call count is at most `chart.MAX_CONTRIBUTION_REQUESTS`.
5. Update `profile-contribution-chart.md` "Data definition" request-count wording.

### Hazards and Compatibility

- **Concurrency/atomicity:** keep requests sequential; no threads or async (PR #26944 lesson). The profile update lock in `profile-readme-helper.sh` already serialises runs. Asset writes stay atomic through the existing staging directory.
- **Migration/rollback:** no data migration; `total.json` is fully regenerated each successful day. Rollback = revert; the last good chart is retained.
- **Mixed-version/backward compatibility:** output schema and file set are unchanged, and the cached-`total.json` freshness check is unchanged. `TransientFetchError` subclasses `FetchError`, so the existing catch sites still work.
- **Idempotency/retry:** after a success the daily skip still applies (`cached["updated"] == today`). On persistent failure the hourly retry remains, but each run is bounded by `MAX_CONTRIBUTION_REQUESTS`.
- **Partial failure/recovery:** any sub-window that fails non-transiently, or a single-day window that still fails transiently, raises `FetchError` and nothing is written (fail closed). Partial totals must never be published.

### Complexity Impact

- **Target function:** `fetch_history` in `.agents/scripts/profile-contribution-chart.py`
- **Current line count:** 37 lines
- **Estimated growth:** net −10 in `fetch_history` (the loop moves into `_window_totals`) and about +45 in new helpers
- **Projected post-change:** under 40 lines per function
- **Action required:** None. Keep the helpers separate for Qlty.

### Verification Before Dispatch

```bash
python3 .agents/scripts/tests/test-profile-contribution-chart.py
bash .agents/scripts/tests/test-profile-readme-boundary.sh
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** the unit test covers `graphql()` classification (via the client contract), `_window_totals` bisection and date split, budget fail-closed, and the unchanged 12-alias batching. The boundary test covers helper→chart invocation and the copied-module set. The changed-file lint covers Python and Markdown style.
- **Broad verification trigger:** Not required (single-script change behind an existing boundary; no shared contracts or release infrastructure).

### Safety-Stop Recovery

- **Original objective:** The profile Total Contributions chart refreshes daily again despite GitHub GraphQL 502 timeouts on high-volume months.
- **Preserved user directions:** Keep the fail-closed, sequential, aggregate-only behaviour.
- **Trigger and evidence:** not triggered
- **Completed and verified:** diagnosis (502 reproduction table above)
- **Remaining acceptance criteria:** all
- **Unsafe route not to repeat:** parallel GraphQL requests; publishing partial history
- **Next safe route:** smaller batches or date splits within the request budget
- **Resume condition:** n/a
- **Owner and status:** worker; not-triggered

### Scope Boundaries

**Hard boundaries:** do not change the published asset schema, the README chart block, or the profile scheduler cadence; do not add third-party chart services.

**AI brief owner:** marcusquinn interactive session that filed this issue.

**Recovery:** preserve the current PR and use the structured runtime request and Pulse intake in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/scripts/profile-contribution-chart.py`
- `.agents/scripts/tests/test-profile-contribution-chart.py`
- `.agents/scripts/profile-contribution-chart.md`

## Acceptance Criteria

- [ ] Heavy batches that hit gateway timeouts are split until they succeed, and monthly totals match an unsplit fetch.

  ```yaml
  verify:
    method: bash
    run: "python3 .agents/scripts/tests/test-profile-contribution-chart.py"
  ```

- [ ] Transient failures are classified separately from permanent ones.

  ```yaml
  verify:
    method: codebase
    pattern: "class TransientFetchError\\(FetchError\\)"
    path: ".agents/scripts/profile-contribution-chart.py"
  ```

- [ ] Requests stay sequential (no concurrency introduced).

  ```yaml
  verify:
    method: codebase
    pattern: "ThreadPoolExecutor|concurrent\\.futures|asyncio|multiprocessing"
    path: ".agents/scripts/profile-contribution-chart.py"
    expect: absent
  ```

- [ ] Helper-to-chart boundary still passes with the copied module set unchanged.

  ```yaml
  verify:
    method: bash
    run: "bash .agents/scripts/tests/test-profile-readme-boundary.sh"
  ```

- [ ] After deployment, the maintainer's next scheduled profile run publishes `assets/contributions/total.json` with `updated` equal to that UTC day, and the log no longer shows the bare chart warning.

  ```yaml
  verify:
    method: manual
    prompt: "Check the profile repo's assets/contributions/total.json updated/through dates and the profile-readme-update.log after the next hourly run."
  ```

- [ ] Changed-file lint is clean (`.agents/scripts/linters-local.sh --changed`).

## Context & Decisions

- Chose adaptive splitting over a permanently smaller fixed batch: light historical months still batch 12 at a time (about 14 requests total), and only heavy recent windows pay for extra requests.
- Single-month date splitting is included because one month (2026-11, 25,904 contributions, 4.9s) is already halfway to the roughly 10s server limit.
- Ruled out: retrying the same batch (deterministic timeout), parallel requests (corruption risk, PR #26944), third-party chart services (scope boundary).
- Separate, not in scope: the profile publication worktree retirement warnings in the same log (`retirement-refused ... worktree-archive-helper.sh_verify-local`), which do not block publication.

## Relevant Files

- `.agents/scripts/profile-contribution-chart.py:36-101` — fetch and batching to change
- `.agents/scripts/profile-contribution-chart.py:147-166` — refresh fail-closed boundary and warning
- `.agents/scripts/tests/test-profile-contribution-chart.py:27-91` — fixture client and existing batching/failure tests
- `.agents/scripts/profile-readme-helper.sh:1088-1093` — caller contract
- `.agents/scripts/profile-contribution-chart.md:13-29` — data definition docs

## Dependencies

- **Blocked by:** none
- **Blocks:** profile Total Contributions chart freshness
- **External:** GitHub GraphQL via authenticated `gh` (runner default)

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 10m | ~370 lines across the three files |
| Implementation | 45m | classification, split helper, warning, docs |
| Verification | 15m | unit, boundary, changed-file lint |
| **Total** | **~1h10m** | |
