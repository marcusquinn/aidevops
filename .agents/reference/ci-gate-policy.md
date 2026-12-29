<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# CI Gate Policy

Use CI as a throughput control, not a progress trap. Required merge gates should
match the risk of the target branch; slower integration checks should create
feedback loops when they find defects.

## GitHub Actions unavailable

Before implementation, check the registered repository's `actions` capability
in `repos.json` (see [field reference](repos-json-fields.md)). When explicitly
`"unavailable"`, run **all configured/documented local checks** from the start:
the repository's lint, typecheck and unit scripts, or documented equivalents
such as `scripts/lint.sh` and `scripts/smoke-test.sh`. Do not invent a lighter
check set, skip applicable checks, or introduce test infrastructure to substitute
for existing scripts. Preserve command results and diagnostics.

After the final commit, record its full head SHA and each command/result in the
PR body or a comment from a currently write-authorized collaborator. Use this
marker followed immediately by one JSON line (replace the placeholder SHA):

```text
<!-- aidevops:local-verification:v1 -->
{"head":"FULL_40_CHARACTER_HEAD_SHA","status":"passed","checks_complete":true,"checks":[{"command":"bash scripts/lint.sh","exit_code":0,"result":"Lint passed"},{"command":"bash scripts/smoke-test.sh","exit_code":0,"result":"Smoke checks passed"}]}
```

`checks_complete: true` attests the complete configured/documented local check
set. A prose "tested" claim, an empty check list, failed commands, stale SHA or
external-author receipt is insufficient. New commits invalidate prior evidence;
rerun applicable checks and publish a new receipt for the pushed exact head.
Never record `passed` before checks actually pass.

`full-loop-helper.sh merge` and `wait-checks` make one exact-head observation,
without polling unavailable Actions. Only terminal failures from GitHub Actions
whose annotations match `CI_BILLING_OUTAGE_PATTERN` are non-blocking with the
trusted receipt. Non-billing terminal failures, including optional checks and
commit statuses, still block; API/parse failures fail closed. Review-bot,
external-author/cryptographic approval and native protection gates are unchanged.
If native protection requires unavailable checks, defer to the repository owner;
local evidence cannot bypass it. Admin fallback reads native required-check
evidence, not this local exception. No remote checks at all can be acceptable
with trusted local evidence; absence alone is never verification.

## Evidence-guided verification

Tests and checks are evidence-gathering methods, not independent objectives.
Even when the user requests a testing deliverable, tie it to the behaviour,
decision, or risk it is intended to protect. Start from the session aim and the
uncertainty blocking it.

**Validation credential boundary.** Full-loop Node checks, installs, retries
and base comparisons run with an allowlisted environment and disposable HOME.
Do not forward operator credentials, XDG paths or real pool locations to fix a
fixture. Provider tests must import `tests/auth-fixture.mjs` before plugin
imports, mock network transports and compare credentials as booleans with
constant diagnostics. Use synthetic data only. For standalone shell checks
start with `env -i` and a private HOME and TMPDIR. Test isolation protects
against accidental inheritance, not malicious code: use a disposable offline
sandbox for untrusted workloads. Only the filtered validator stream belongs
in diagnostics; never attach original logs to issues or chat.

Time-to-functional is the default priority. Running existing checks and creating
new test assets are separate decisions:

1. Start with the production-facing behaviour through the existing app, API,
   CLI, integration, or deployment path. Prefer standard logs, telemetry,
   framework diagnostics, and existing targeted checks over synthetic machinery.
   Get code diagnostics from the project's lint, typecheck, or compiler
   commands; do not depend on editor or runtime LSP diagnostics (OpenCode 2
   does not run language servers).
2. Run explicit repository-required gates directly. Before adding or broadening
   test code, or running a non-required broad suite, identify what decision its
   result can change or what material uncertainty it reduces. Do not create a
   test for information already supported by sufficient existing evidence.
3. Do not add or expand test code merely because code changed or a suite exists.
   Add a focused test only when the user or acceptance criteria explicitly asks
   for it, a repository policy specifically requires the coverage, or it is the
   lowest-cost way to resolve material uncertainty. A required test command
   requires running existing tests, not automatically writing more.
4. New runners, harnesses, mock systems, fixture frameworks, test-only product
   interfaces, coverage thresholds, and CI test gates are scope expansion. Get
   explicit user approval unless the task itself explicitly requests that
   infrastructure. Keep one-off diagnostic probes temporary and out of the
   committed diff.
5. Missing new coverage is not itself a defect or an automatic follow-up task.
   Durable regression protection may be back-filled after behaviour and design
   stabilise; named security, destructive-operation, portability, or repository
   contract requirements remain scoped exceptions.
6. Review retained tests against the outcome that justified them. Keep coverage
   that protects an important contract; narrow, update, or remove tests whose
   signal no longer justifies their maintenance or execution cost.
7. Treat observed behaviour, user reports, production and usage logs, existing
   contracts, targeted reproductions, and tests as complementary evidence.
   Compare provenance, freshness, relevance, and reliability; synthetic tests
   do not automatically outrank live evidence.
8. Stop gathering evidence and make the reasoned improvement once the available
   information is sufficient for a safe decision. Still satisfy explicit
   acceptance criteria and repository-required gates, reconsider conclusions
   when material new evidence appears, and report any remaining uncertainty.
   Passing tests alone do not prove the user-visible outcome.

### Splitting shell test suites

Before a root reaches the affected-tests per-suite timeout (240 seconds by
default), split it and verify unchanged invocation coverage with
`test-split-coverage-helper.sh check --original <ref>:<root-path> --roots <root1,root2,...> [--modules <module1,...>]`.
The static check compares bare `test_`/`run_` calls in `main()`, recursively expands
`run_` groups only in the listed modules at each revision, and fails for missing,
extra or duplicate invocations; list every moved group module and inspect any
argument-bearing or conditional calls separately.

### Running Python tests

Run a hyphenated unittest file directly from the repository root:
`python3 .agents/scripts/tests/<file>.py [-v] [-k pattern]` (for example,
`python3 .agents/scripts/tests/test-source-access-helper.py -k trusted`).
Do not pass its path to `python3 -m unittest`: hyphenated names cannot be
imported that way. `pytest` is not a framework dependency. Some `test-*.py`
files instead run script-style assertions under `__main__` or at top level;
run those directly too, without `-k` (they do not provide unittest filtering).

## Default policy

| Target | Required gates | E2E role | Merge posture |
|---|---|---|---|
| `develop` / integration work branch | Format, lint, typecheck, configured unit tests, cheap security/secret checks | Skipped or advisory by default | Optimise for continual progress and rapid worker feedback. |
| `staging` / release candidate | Core gates plus E2E/smoke tests relevant to promoted areas | Required when it protects the promotion path | Optimise for integrated confidence before production-like deployment. |
| `main` / production release | Core gates, release checks, required E2E/smoke/security checks | Required where branch rules declare it | Optimise for release assurance and auditability. |

## Design rules

1. Keep develop PR required checks fast and deterministic. Prefer format, lint,
   typecheck, and existing configured unit tests over broad browser suites.
2. Do not require "branch up to date" on high-throughput develop queues unless
   the repository has a merge queue that batches/revalidates automatically.
3. Run E2E at staging or release-promotion boundaries, where integrated state is
   the product under test.
4. Treat develop E2E as advisory unless the PR directly changes the exact
   critical path under test and the test is stable enough to provide useful
   signal.
5. Convert advisory E2E, visual, performance, and flaky integration findings
   into follow-up tasks with worker-ready evidence instead of blocking unrelated
   develop PRs or spawning duplicate worker attempts. To reproduce a flaky test,
   run `test-load-repro-helper.sh run --runs N --concurrency P -- <cmd>`.
6. If an E2E failure is required by branch protection, fix or explicitly
   quarantine the failing path before merge; do not bypass production/release
   gates silently.
7. In JS/TS monorepos, make affected-package checks non-recursive. For Turbo,
   a broad filter such as `--filter="...[origin/<base>]"` can include the
   workspace root; if root `lint`/`typecheck` scripts call Turbo, exclude root
   with `--filter="!//"` or run root checks in a separate job.
8. Keep local/headless quality gates resource-aware: scoped checks for the
   active package during the inner loop; affected-package checks before PR;
   full-repo checks only for shared tooling/contracts or final confidence.
   Background runs should avoid TUI output and cap concurrency explicitly.
   aidevops `linters-local.sh` therefore defaults to changed-file scope and
   reserves uncached `--full` execution for release boundaries.
9. Repositories with broad root scripts should expose safe defaults and override
   knobs (for example Turbo `--ui=stream --concurrency=${TURBO_LINT_CONCURRENCY:-4}`)
   so parallel workers do not exhaust local CPU/RAM.
10. Vault changes require the fast deterministic security suite on develop/main
   PRs. Broad reboot, fleet, migration-recovery, and manual crypto-review drills
   are staging/release advisory until stable enough for every PR. See
   `reference/vault-security-review.md`.
11. Before refreshing a PR branch from its base branch, check required checks on
   the current head SHA. If required checks are queued or in progress and the PR
   is not conflicted or explicitly blocked by an up-to-date ruleset, keep the
   head stable: wait for the current run or enable platform-native auto-merge.
12. Repositories that require testing the exact merge result should use merge
   queue or platform-native queued merge behaviour instead of repeatedly mutating
   PR branches while CI is active.
13. Code-quality add-on apps are advisory by default. Missing, pending,
    unavailable, rate-limited, or late add-on results never delay a trusted PR
    after required project CI passes. Sweep late findings into worker-ready
    follow-up issues. Repositories with exceptional sensitivity may explicitly
    opt into `review_gate.completion_behavior: strict`; never make that the
    framework default.
14. Qlty enforces monthly analysis-minute caps across accounts (private,
    organisation-owned, and personal public repositories). Skip a non-required
    `qlty check` commit status from `qltysh[bot]` that fails because credits or
    minutes ran out (for example "Qlty did not run because you are out of
    minutes"), and ignore non-required never-terminal `qlty usage` pending
    notices. Both are billing telemetry, not code results: do not rerun them,
    change code, file an issue or wait for them. Merge (and let `r924` process
    Cloudron releases) when the other checks pass, and note the skipped check in
    the PR body (`full-loop-helper.sh merge` records it automatically). A qlty
    failure with real findings, a required qlty check, or a spoofed non-bot
    status still blocks. The free minutes return monthly, so keep the app
    installed (it is not a reason to remove Qlty) and never make `qlty check` or
    `qlty usage` a required check. Setup guidance: `tools/code-review/qlty.md`.
15. Codacy's PR aggregation can stay `ACTION_REQUIRED` after a later commit
    removed the flagged code. `gh-checks-wait-helper.sh` runs
    `codacy-stale-check-helper.sh classify` on a failing Codacy check: when the
    head commit's `deltaIssues` is empty and every PR-level issue's `lineText`
    is absent from the head file, it reports `STALE (codacy PR aggregation)`
    with that evidence and treats the check like a skipped one (a recorded
    note, not a pass). Any missing `CODACY_API_TOKEN`, API error, present line
    or head-commit finding keeps the failure terminal. If the classifier cannot
    run, recover with a clean single-commit replacement PR; never bypass the
    gate, and `reanalyzeCommit` needs a token with write access (403 otherwise).

## Hosted CI demand and required contexts

For public aidevops CI, keep GitHub-hosted execution (GH#37499). Do not activate
`CI_RUNNER` or enroll public jobs in private infrastructure. Public job logs expose
runner and machine names; a guarded selector is not a runner admission boundary.

- Cancel superseded PR validation with a workflow/PR-number concurrency group.
  For mixed event workflows, enable cancellation only for PR events and use a
  distinct non-PR group. In `pull_request_target`, `github.ref` is the base branch,
  not a PR identity: use `github.event.pull_request.number`.
- Keep cancellation disabled for main pushes, release/publication, durable sync
  and post-merge acceptance. A shared group with `cancel-in-progress: false`
  still replaces older **pending** runs. Use SHA/run ID groups for independent
  main validation; retain serialized groups for publication or mutable state.
- Label-only refreshes must not displace head validation, even in the pending
  queue. Use separate groups/identities. The Qlty new-file gate gives label
  events unique groups; the regression gate has a separate refresh caller.
  Review-bot evaluators retain their documented job-level, non-cancelling
  admission rule (GH#2973/GH#28316).
- Consolidate small lints into steps only when their required check contexts
  remain intact. A step name does **not** publish a job check context. Without
  explicit authority to migrate protection, retain the existing lint jobs and
  names rather than manufacture successful placeholder checks. GH#37499 retains
  the counter, portability, shell-init, parity, cascade, URL and task-ID jobs on
  this basis; no branch protection is changed.
- Prefer narrow `paths:` filters for optional workflows. For required checks,
  keep the workflow triggered and scope expensive steps/jobs internally so a
  docs/planning PR does not remain permanently `expected`. Code Quality scope
  excludes nested Markdown and planning files from shell work and heavy
  substantive analysis; workflow/source edits still run full validation, and
  missing diff metadata still runs everything. Release version bumps get the
  same scope when a strict zero-context parse shows only version-reference
  lines changed in the version files (GH#39544); `main` push CI stays full.
- Keep blocking regression, portability, lifecycle and security checks on PRs.
  `code-quality-advisory.yml` consolidates the three full-tree complexity totals
  and Python Lizard/Pyflakes reports into one post-merge job. They were already
  informational; required PR regression checks are not moved or weakened.

### GH#37499 measurement checkpoint

The pre-change Code Quality run `42728170506` on head `573d73fa5` had 12 successful
jobs: job creation-to-start median **68.5 s**, max **257 s**. Actions job timestamps
show Complexity Analysis executing for 656 s (nesting 290 s; lifecycle contracts
262 s), Framework Validation 489 s, and ShellCheck 255 s. These are one-run
measurements, not a 24-hour baseline or proof of improvement.

After merge, compare equal pre/post 24-hour windows using the Actions runs and
per-run jobs APIs. Record run/job identity, head SHA, event, attempt, created/start/
completion times, sample count, median/p95/max queue delay and execution separately.
Exclude cancelled/failed runs, retries, outages and job-less samples consistently;
compare like workflows/events, and retain raw timestamps. Run-level
`run_started_at - created_at` may be zero while individual jobs queue for minutes;
it is not a substitute for job creation-to-start. The post-merge window cannot be
observed before merge; no 24-hour reduction is claimed by this PR.

## Private repositories and public launch

Code developed privately for a later open-source launch (WordPress plugins,
CLIs, libraries, apps) uses two phases, because Actions minutes and most
code-review apps are billed on private repositories and free on public ones.

1. **Private phase: fast, advisory.**
   - Build the project's own CI early: lint, static analysis with a baseline
     that only shrinks, build/release preflight, and a smoke test on the
     minimum and latest supported runtimes. Make the same scripts run locally.
   - Keep every check advisory: no branch protection, required status checks
     or paid review apps. Fix failures the PR itself causes before merge; file
     a follow-up issue with the run link for any other failure and merge.
   - Skip a qlty check that fails because the credits ran out (design
     rule 14).
   - Control cost: run only lint on draft PRs, cancel superseded runs with
     `concurrency`, cache tool results, and use short artifact retention.
   - Use secure defaults from the start, since they cost nothing: actions
     pinned to commit SHAs, `permissions: contents: read`,
     `persist-credentials: false`, no `|| true` on checks, and Dependabot for
     actions and dev tools.
2. **Public launch: full sweep, then required.** With owner approval to
   publish, in the same step:
   - turn on free whole-codebase reviewers (CodeRabbit full review, Codacy,
     SonarQube Cloud, qlty, Socket), CodeQL, secret scanning with push
     protection, Dependabot alerts, and OpenSSF Scorecard. Qlty stays
     credit-limited on organisation repositories (design rule 14);
   - fix findings in small PRs by area, security first. Fix, justify inline,
     or dismiss each one with a reason in the service;
   - empty static-analysis baselines, then raise strictness one level at a
     time while findings stay real;
   - make the core CI checks required on the default branch (rules below),
     and add `SECURITY.md` with private vulnerability reporting,
     `CONTRIBUTING.md`, and issue/PR templates;
   - run `workflows/public-launch-checklist.md` → "Open-sourcing a code
     repository".

WordPress plugin gates: `tools/wordpress/wp-plugin-release.md` → "Pull
request quality gates".

## Ruleset checklist

- Develop ruleset:
  - required status checks: core gates only;
  - strict required status checks: off, or replaced by a merge queue;
  - E2E contexts: not required.
- Staging/release ruleset:
  - strict status checks or merge queue: on;
  - E2E/smoke checks: required for the promotion surface;
  - deployment and environment gates: explicit and auditable.

## Follow-up issue pattern

When an advisory check discovers a defect:

1. Verify the failure is reproducible or cite the exact CI run/check URL and
   first failing assertion.
2. File a task with:
   - files/specs implicated;
   - expected vs actual behaviour;
   - branch/check context where it was observed;
   - reproduction or artifact path;
   - verification command.
3. Reference the source PR/check using `For #NNN` or `Ref #NNN`, not a closing
   keyword unless the new task is the direct fix.
4. Let the original PR proceed if its required gates are green and the advisory
   finding is not a defect introduced by that PR.

This mirrors review-bot handling: additive or broader findings become follow-up
work; only defects in the PR's own code block the PR.

## Anti-patterns

- Full E2E on every develop PR when most failures are unrelated flakes.
- Parallel update/rerun of many PRs when each merge invalidates the next one's
  strict up-to-date checks.
- Updating a PR branch during active required CI just to "refresh" it; this
  starts a new check suite for the new head and can discard nearly-finished work.
- Diagnosing or redispatching from a failed check without first verifying that
  the failure belongs to the current PR head SHA.
- Redispatching new workers for advisory E2E failures instead of filing focused
  follow-up tasks.
- Treating delayed, pending, cancelled, or infrastructure-timed-out checks as
  proof of a source-code defect.
- Broad affected Turbo lint/typecheck filters that include a recursive root
  script, making CI look hung or quiet instead of testing changed packages.
- Unbounded local `format:fix && lint:fix && typecheck && test` chains across
  several active sessions; they preserve quality intent but destroy throughput
  by oversubscribing CPU/RAM.
- Creating a standalone harness, mock system, coverage gate, or test-only product
  path for ordinary feature or bug work without explicit scope and evidence.
