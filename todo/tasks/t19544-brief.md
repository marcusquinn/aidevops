<!-- aidevops:brief-schema=v2 -->

# Label and redirect framework issues that lack the aidevops signature

## Origin

- **Created:** 2026-12-05
- **Created by:** marcusquinn (ai-interactive)
- **Conversation context:** While reviewing #41459 (closed), the maintainer noted that the issue had no aidevops signature. `/log-issue-aidevops` pre-screens duplicates, diagnostics and validity before posting, so assessing unsigned reports costs maintainer time and model tokens. The maintainer directed a rule: label these issues `not-posted-with-aidevops`, treat them with caution, and comment asking the reporter to use `/log-issue-aidevops`.

## What

- External (untrusted) issues opened on the framework repository without a `<!-- aidevops:sig -->` footer line get the `not-posted-with-aidevops` label. They also get a single welcome comment that asks the reporter to repost with `/log-issue-aidevops`, replacing the generic tip.
- Pulse automated triage (one thinking-tier model run per NMR issue) skips issues carrying that label. Removing the label returns the issue to automated triage.
- The interactive maintainer review workflow does a bounded screen for labelled issues before running the full review.
- The open unsigned NMR issues are backfilled with the label and the request.

## Why

Since 2026-11-16, 193 of 200 external issues were signed. The 7 unsigned ones skipped the pre-screen. 5 of them came from one reporter on one day, and the one reviewed so far (#41459) asked for designed behaviour to be changed. The rule targets low volume at high cost per issue.

## Tier

**Selected tier:** `tier:standard`

**Tier rationale:** it touches a trust-boundary workflow and the pulse triage prefetch, inside a decided design; implemented interactively.

## How (Approach)

### Files to Modify

- `EDIT: .github/workflows/issue-triage-gate-reusable.yml` — detect the signature line for untrusted authors on the framework repository only (`repoSlug === AIDEVOPS_REPOSITORY`, the same gate the existing tip uses). Add the label in a best-effort call after the critical trust labels, and swap the welcome tip.
- `EDIT: .agents/scripts/pulse-prefetch-workers.sh` (`_prefetch_triage_nmr_json`) — filter labelled issues out of the NMR triage candidate list, next to the existing `persistent` filter.
- `EDIT: .agents/workflows/review-issue-pr.md` — bounded-screen guidance for labelled issues.
- `EDIT: .agents/workflows/log-issue-aidevops.md` — tell reporters that unsigned reports are labelled and deprioritised.
- `EDIT: .agents/scripts/tests/test-issue-triage-gate-fail-closed.sh` — pin the label and comment behaviour in the existing harness.
- `EDIT: .agents/scripts/tests/test-pulse-prefetch-label-count.sh` — mirror the existing `persistent` exclusion scenario.
- `EDIT: .github/ISSUE_TEMPLATE/bug_report.yml`, `.github/ISSUE_TEMPLATE/feature_request.yml` — warn web-form reporters before they post.

### Hazards and Compatibility

- **Trust boundary:** the signature is an unauthenticated HTML comment. The label is a cost and priority signal only. NMR, `external-contributor` and cryptographic approval are unchanged, and a forged signature only restores today's behaviour.
- **Approval continuity:** the label is applied only at creation, before any approval exists. The backfill targets unapproved NMR issues only. Removing it after approval is a non-lifecycle label event that stales the approval, so the review guidance says to leave it.
- **Downstream repos:** gated to the framework repository; their reporters do not use aidevops.

### Verification Before Dispatch

```bash
bash .agents/scripts/tests/test-issue-triage-gate-fail-closed.sh
bash .agents/scripts/tests/test-pulse-prefetch-label-count.sh
.agents/scripts/linters-local.sh --changed
```

### Files Scope

- `.github/workflows/issue-triage-gate-reusable.yml`
- `.agents/scripts/pulse-prefetch-workers.sh`
- `.agents/workflows/review-issue-pr.md`
- `.agents/workflows/log-issue-aidevops.md`
- `.agents/scripts/tests/test-issue-triage-gate-fail-closed.sh`
- `.agents/scripts/tests/test-pulse-prefetch-label-count.sh`
- `.github/ISSUE_TEMPLATE/bug_report.yml`
- `.github/ISSUE_TEMPLATE/feature_request.yml`

## Acceptance Criteria

- [ ] An untrusted framework issue without the signature line gets `not-posted-with-aidevops` and a welcome comment asking for `/log-issue-aidevops`
- [ ] Signed issues, trusted authors and downstream repositories never get the label
- [ ] Pulse triage candidates exclude labelled issues, and NMR/trust gating is unchanged
- [ ] Open unsigned NMR issues are backfilled
