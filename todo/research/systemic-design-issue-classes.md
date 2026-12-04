# Research note: which aidevops issues were preventable by design

- **Date:** 2026-12-03
- **Repo:** marcusquinn/aidevops
- **Session:** OpenCode interactive (ai-interactive)
- **Status:** analysis complete; briefs drafted; publication blocked on maintainer direction and on disk capacity (see Safety stop)
- **Artifacts:** `parent-brief.md`, `child-a-ownership-authority.md`, `child-b-capability-resolution.md`, `child-c-gate-parity-and-generated-fixtures.md`, `child-d-external-outcome-classifier.md` in this directory

## Question

Do the harness's own objectives imply a systemic strategy that would have prevented a
meaningful share of recent issues, rather than the per-instance fixes currently applied?

## Method

1. Read the objective and decision documents: `.agents/aidevops/purpose.md`,
   `.agents/aidevops/architecture.md`, `.agents/reference/self-improvement.md`,
   `.agents/AGENTS.md`, `.agents/reference/workflow-strategy.md`,
   `.agents/reference/safety-stop-recovery.md`, `.agents/workflows/brief.md`.
2. Read the live issue set (21 open) and the most recent ~120 closed issues with labels.
3. Counted volume and label families through the GitHub search API
   (`is:issue` / `is:pr` scoped, so PRs are excluded from issue counts).
4. Ran a coarse keyword classifier over the 500 most recent issues
   (`issue-family-scan2.sh`, kept in `~/.aidevops/.agent-workspace/tmp/`).
   Counts overlap and are indicative only.
5. Verified every structural claim against `HEAD` with `rg` / `git ls-files`
   before citing it.

## Volume (evidence)

| Measure | Window | Count |
|---|---|---|
| Issues created | 2026-11-03 → 12-03 | 2175 (~72/day) |
| PRs created | same | 2596 |
| Issues labelled `fix-the-fixer` | same | 376 (17% of issues) |
| `origin:worker` issues | same | 656 |
| `external-contributor` issues | same | 232 (11%) |
| `consolidation-task` issues | same | 75 |
| Issues created | 2026-10-01 → 12-03 | 3575 |
| … full-text `worker_ownership_lost` / "ownership conflict" / "ownership fence" | same | 171 |
| … title: rate-limit / timeout / transient / cooldown / re-arm | same | 102 |
| … title: shellcheck / preflight / fixture / import-check / baseline | same | 90 |
| … title: scheduler / systemd / launchd / nix / homebrew | same | 50 |
| … title: ownership | same | 32 |

Coarse classifier over the 500 most recent issues (overlapping): gate/verification 104,
ownership/coordination 90, transient-vs-terminal 75, host/runtime 70, stale-state/perf 64,
human-attention/capability 63, untagged 156.

Read: the maintenance load is dominated by the harness's own coordination machinery, and
about one issue in nine comes from another person's agent reporting defects in it.

## Objective criteria applied

- `purpose.md:55-58` — make organisational sources of truth structural: explicit ownership,
  generated views, consistency checks, verified migration or fallback behaviour, **not
  reminders to update copied prose**.
- `purpose.md:58-59` — repository knowledge owns tasks/plans/evidence; forge conversations
  stay linked but replaceable.
- `architecture.md:86-90` — decision test: if the expected result is mechanically decidable,
  implement or strengthen deterministic enforcement; keep judgment for open-ended decisions.
- `AGENTS.md` — human attention is the scarcest resource; never present intent as completed
  work; do not claim tool access is unavailable without attempting it.
- `workflow-strategy.md:4-19` — changes to when work moves, what stops it, what a label
  means, or who owns it need maintainer direction.

## Findings: five classes that were preventable by design

### A. Ownership/authority of a unit of work

- **Evidence:** 41078, 41221, 41242, 41191, 41190, 41107, 41177, 41144, 41148 (open),
  plus 171 issues in two months referencing ownership-loss/conflict/fence strings.
- **Structural gap:** ownership is re-derived independently by several components from
  different partial signals — labels, PID ancestry, `st_dev`, worktree path, footprint
  overlap, PR head recency. `pre-edit-check.sh:670` `_headless_wrapper_owner_matches`
  returns 1 silently from any of eight checks and is called at `:873`, emitting
  `WORKTREE_OWNERSHIP_CONFLICT=true` at `:640` without naming which proof failed.
  `dispatch-claim-helper.sh:771` blocks with `live_interactive_owner`, consumed by
  `pulse-dispatch-dedup-layers.sh:1051-1053`. `release-if-dead` exists only as a manual,
  same-host subcommand (`interactive-session-helper-scan.sh:274`). The worktree ownership
  registry is machine-local (`worktree-helper-cmds.sh:732`), so 41148's cross-machine case
  has no signal at all.
- **Recurrence:** 41059 → 41078 → 41221 (worker refused by its own launcher);
  GH#40830 → 41029 (sandbox ps-table).
- **In flight, do not duplicate:** PR #41150 (adoption marker for 41148), PR #41079 (41078).

### B. Host/runtime capability resolution

- **Evidence:** 41262, 41251, 41260, 41204, 41252, 41114, 41248, 41249, 41241, 41235,
  41224, 41287, 41261, 40962, 35902, 39363; 50 issues in two months by title.
- **Structural gap:** each helper detects platform, toolchain and backend itself. 41262 is
  literally "the override is honoured by 3 of 8 decision sites". The fix created one
  resolver (`platform-detect.sh:75-138`, `aidevops_scheduler_backend` /
  `aidevops_use_systemd`) and a test (`tests/test-scheduler-setup-failure.sh`), but nothing
  prevents a ninth site: `attribution-detection-helper.sh:552-565` still decides with
  `uname -s`, and `auto-update-helper.sh:1056` still compares the backend against
  `command -v systemctl`. 35902 (V2 parity) is a hand-ticked checklist, which
  `purpose.md:55-58` rules out.
- **In flight:** PR #41297 (41252 LaunchDaemon), PR #40965 (40962 V2 MCP).

### C. Gate/verdict divergence across enforcement points

- **Evidence:** 41271, 41267, 41239, 41299, 41281, 41284 (open), 41195/41194/41101,
  41048/41050, 41187, 41210; 90 issues in two months by title.
- **Structural gap:** the same check runs with different inputs in PR CI, release preflight,
  pre-push and the worker sandbox. 41281 and 41284 are the same defect on the same day: a
  new `source` dependency broke two fixtures whose copy sets are hand-maintained (36 `cp`
  lines across 9 fixtures), each blocking a release `import-check`. 41210 shows a
  verification-level string parsed by regex in more than one place.
- **Precedent that worked:** 41271's fix made PR CI run the same command, severity and file
  set as preflight (`code-quality.yml:269-298` mirrors `version-manager-preflight.sh:316`),
  merged as PR #41276. The pattern is not generalised and no parity test asserts it.

### D. Transient-vs-terminal classification of external calls

- **Evidence:** 41170, 41168, 41066, 41062, 41068, 41061, 41145, 41131, 41178, 41144,
  41038/41082; 102 issues in two months by title.
- **Structural gap:** rate limits, timeouts and transient transport faults are recorded as
  terminal states at many call sites (`premature_exit`, `runner_capability_unmet`, "author
  lookup failed", privacy-guard blame), then holds never re-arm (41062/41068) or block
  permanently (41144). Partial machinery exists — `headless-runtime-result.sh:307-311`,
  `headless-runtime-worker-terminal.sh:123`, `headless-runtime-verification-retry.sh:51`,
  `worker-terminal-health.py:15`, `shared-gh-secondary-cooldown.sh`,
  `runner-source-cooldown-helper.sh` — but classification is per call site and holds carry
  no machine-readable clearing condition.
- **Recurrence:** GH#40775 → 41038 (hold flap).

### E. Human-attention leaks and unevidenced capability claims

- **Evidence:** 41122, 41120, 41121, 41164, 41159, 41146, 41193.
- **Structural gap:** the What Next block and keep-going guard reward asks (41122); FTS5
  implicit-AND makes recall return nothing so agents re-ask (41120); unreachable MCPs make
  agents tell users they cannot read something (41121) even though the runtime instruction
  already forbids unevidenced "cannot access" claims.

## The registry that should carry these classes is empty of them

`.agents/configs/prompt-hook-candidates.conf` is the harness's own migration registry for
"deterministic rule → hook/validator". It has ~25 entries and **none** for ownership
resolution, capability resolution, gate parity, or transient classification — the four
highest-volume sources of `fix-the-fixer` issues.

## Open-issue mapping

Of the 21 open issues, excluding four persistent dashboards and the five held PQC items,
nine are actionable. **Seven are instances of the classes above:** 41284 (C), 41148 (A),
41078 (A), 40962 (B), 41252 (B), 35902 (B), 39363 (B).

## Not systemicisable now

- **41209 / 41228-41231 (PQC phases):** held for maintainer authority; risk appetite, not mechanics.
- **40522 / 40523:** feature work, not class defects.
- **32273 / 32523:** external upstream blockers.
- **41263 (deploy stage 10-38 min holding the setup lock):** root cause explicitly unknown —
  the stage logs one total with no per-step timing. Instrumentation is already in flight
  (PR #41283), so this needs measurement before design, plus a separate lock-scope question.

## Requirements any strategy must meet

1. Works cross-machine and cross-runtime (V1/V2/Claude/Codex) — 41148, 40962.
2. Adds no new holds, waits or label meanings — `workflow-strategy.md:4-19`.
3. Repo-owned state with the forge as a linked view — `purpose.md:58-59`.
4. Enforceable by a validator, not prose — `architecture.md:86-90`.
5. Never fails closed silently: every refusal names the failing check and its clearing
   condition — 41078, 41242, 41062.
6. Cheap: registry entry plus pointer, no new always-loaded context.

## Safety stop and recovery (this session)

- **Original objective:** draft a parent-task plus four worker-ready briefs for review, and
  persist this analysis as a `todo/research/` note in a linked worktree.
- **Preserved user directions:** draft for review before any GitHub write; persist the note.
- **Trigger and evidence:** `pre-edit-check` refused worktree creation —
  `Refusing to create a worktree because filesystem capacity is unsafe`;
  `df -h /System/Volumes/Data` reported 3.6Ti size with 463Mi available, falling to 308Mi;
  minimum required is 5242880KB and a 5% floor. `~/Git/_worktrees` held 830 entries.
  `storage-inventory-helper.sh status` produced no output within 120s and was not retried.
- **Measurement discrepancy:** macOS reported 727.3 GB available, of which 727.06 GB purgeable,
  while `diskutil info /System/Volumes/Data` showed 234.3 MB container free and `df` showed
  308 MiB. `tmutil listlocalsnapshots` listed 5 Time Machine local snapshots plus 3 OS-update
  snapshots. The refusal was correct by design: `.agents/scripts/disk-capacity-lib.sh:183`
  keeps the absolute minimum on raw `df` so purge latency cannot reach ENOSPC, and the refusal
  reason was `below-minimum-kb`.
- **Completed and verified:** analysis, evidence, and all five drafts written to
  `~/.aidevops/.agent-workspace/work/aidevops-systemic-design/`; all five passed
  `verify-brief-helper.sh check-readiness` and `check-preflight`.
- **Recovery:** the maintainer reclaimed space in a separate session; `df` then reported 769Gi
  available at 80% used, and a linked worktree was created for this note.
- **Residual finding:** the refusal message omitted the measured purgeable figure, so it read as
  "filesystem capacity is unsafe" while Finder reported hundreds of GB available. The library
  already measures important usage (`AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB`) but
  `aidevops_disk_capacity_reclaim_hint` prints only a snapshot count. Filed separately.
- **Unsafe route not to repeat:** creating a worktree or writing into the canonical checkout
  while the volume is full; running destructive reclaim (Time Machine thinning, worktree
  deletion) without explicit authority.
