<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Routines Reference

Recurring operational jobs live in `TODO.md` under `## Routines`. Git-tracked, `r`-prefixed IDs distinguish them from one-off `t`-prefixed tasks. Use `/routine` to design, dry-run, and install recurring scheduler entries.

Route by trigger:

- Recurring calendar work → `/routine` and a `repeat:` definition in `TODO.md`
- One delayed execution → `aidevops schedule once`; private state lives outside Git
- Condition-driven queue work → Pulse, not a fake calendar interval

One-shot jobs accept either an exact UTC `--at` timestamp or a relative
`--after` duration. `aidevops schedule status [JOB_ID]` reports the lifecycle,
and `aidevops schedule cancel JOB_ID` cancels work that has not started. The
versioned state machine is `queued → claimed → running →
success|failure|cancelled`. A single platform scheduler calls `run-due`, so
queued jobs survive reboot without one service or sleeper per job. Prompt
material, dispatch paths, and logs remain private with restrictive modes.

## Follow-ups and later checks

Use a one-shot recheck job when a session finishes what it can now but an
outcome depends on time: a DNS/SSL change propagating, an upstream PR review,
a quota reset, a 24-hour incident recheck. Do not leave it as "check back
later" in prose, a sleeping process, or a user reminder.

1. Record the check in Git first: a comment on the tracking issue (or a
   `TODO.md` entry) naming the success criteria and where evidence goes. The
   scheduled worker is a fresh session; it does not resume the current
   conversation, so that record plus the prompt file is its only context.
2. Write a private prompt file (outside Git, mode 600) that is self-contained:
   target repo/issue/PR, exact commands to verify, success criteria, where
   to report, and what to do when the criteria are met (comment, close, file
   the follow-up). Never put secrets in it; name the secret, not its value.
3. Schedule it with a bounded recheck policy:

   ```bash
   aidevops schedule once --after 24h --name "recheck-<repo>-<N>" \
     --dir <repo-checkout> --prompt-file <private-prompt-file> \
     --recheck-every 12h --max-checks 4 --until <YYYY-MM-DDTHH:MM:SSZ>
   ```

   Names allow letters, digits, spaces, `.`, `_` and `-` only (no `#` or `/`);
   put the issue reference in the prompt and the tracking comment.

4. Report the job ID on the tracking issue so the next session can find it
   with `aidevops schedule status <JOB_ID>`.

Each run receives the prompt plus a check contract naming its job. Criteria
met: the worker reports evidence and ends; the job closes as `success`. Not
met yet: the worker runs `aidevops schedule snooze <JOB_ID> --reason "<what is
unmet>"` (optionally `--after 6h`) and ends; the runner queues the next check.
Failed runs retry on the same interval. When checks or the deadline run out,
the job ends as `failure`/`recheck_exhausted` and leaves a session-start
advisory (`deferred-job-<JOB_ID>`) with the last unmet reason, so nothing
fails silently. Rechecks require `--prompt-file` or `--worktree` (minimum
interval 5m, default 6 checks, max 100); manual `--issue` dispatch cannot
report a snooze.

Prefer Pulse instead when the condition is queue state Pulse already watches
(open PR checks, review gates, issue labels), and a recurring routine when
the check never ends.

## Format

```markdown
## Routines

- [x] r001 Weekly SEO rankings export repeat:weekly(mon@09:00) ~30m run:custom/scripts/seo-export.sh
- [x] r002 Daily health check repeat:daily(@06:00) timezone:UTC ~2m run:custom/scripts/health-check.sh
- [ ] r003 Monthly content calendar review repeat:monthly(1@09:00) ~15m agent:Content
- [x] r004 Nightly repo triage repeat:cron(15 2 * * *) ~20m agent:Build+
```

Pulse reads routine definitions from exactly one top-level `## Routines`
section in each `TODO.md`. Fenced code, HTML comments, indented Markdown code,
and all other sections are documentation only. A `TODO.md` with no registry and
no routine-shaped lines simply has no routines: Pulse skips it silently. A
duplicate canonical heading, routine-shaped lines (`- [x] rNNN ... repeat:`)
outside any registry, or an unclosed fence/comment that makes the boundaries
ambiguous fails closed: Pulse dispatches no routines from that file and records
a local diagnostic.

## Fields

| Field | Meaning |
|-------|---------|
| `[x]` / `[ ]` | Enabled / disabled (keep disabled entries for auditability) |
| `r001` / `r-name` | Stable `r`-prefixed ID — never reuse |
| `repeat:` | Recurrence expression (see below) |
| `timezone:` | Optional per-routine IANA timezone token, such as `UTC`, `Europe/Jersey`, or `Etc/GMT+1` |
| `~30m` | Expected runtime estimate |
| `run:` | Script path relative to `~/.aidevops/agents/` — deterministic, no LLM tokens |
| `agent:` | Agent name dispatched via `headless-runtime-helper.sh` |

## `repeat:` syntax

| Form | Example | When to use |
|------|---------|-------------|
| `daily(@HH:MM)` | `daily(@06:00)` | Every day at a fixed time |
| `weekly(day@HH:MM)` | `weekly(mon@09:00)` | Weekly on a named day |
| `monthly(N@HH:MM)` | `monthly(1@09:00)` | Day N of each month |
| `cron(expr)` | `cron(15 2 * * *)` | Complex schedules only |

Markdown formatters can rewrite `*` in `TODO.md`. Prettier writes `\*`, or `_` where two asterisks could form emphasis. The scheduler reads both as `*`; check a routine's effective schedule with `routine-schedule-helper.sh parse '<expression>'`.

Calendar expressions use this precedence: the routine's optional `timezone:`
field, global `AIDEVOPS_SCHEDULE_TIMEZONE`, the inherited `TZ`, then the host
timezone. A per-routine field therefore provides a version-controlled exception
without changing unrelated routines. For example:

```markdown
- [x] r005 UTC report repeat:daily(@00:30) timezone:UTC run:custom/scripts/report.sh
```

Timezone values are single IANA-style tokens; malformed fields fail closed
instead of falling back to the global or host timezone. `is-due` and `next-run`
use the same local-calendar boundaries: a run is due when its last
successful/terminal run predates the latest boundary.
This catches up missed slots and prevents an off-slot bootstrap or manual run from
suppressing the next boundary. Repeated fall-back hours belong to their first
occurrence; nonexistent spring-forward local times fail closed with a diagnostic.
Only successful runs advance `last_run`. Active runs remain blocked for up to six
hours, and failures retry after 15 minutes by default
(`AIDEVOPS_ROUTINE_FAILURE_RETRY_SECONDS`) rather than waiting a full period.
GitHub API cooldown exits are recorded as `deferred`, not `failure`. Their next
eligible attempt is persisted at the shared cooldown reset or `Retry-After`
boundary plus up to 60 seconds of deterministic jitter
(`AIDEVOPS_ROUTINE_COOLDOWN_JITTER_MAX_SECONDS`); Pulse does not sleep or launch
a long-lived retry process.

## Dispatch rules

1. `run:` present → execute script directly (deterministic-first)
2. `agent:` present → dispatch via `headless-runtime-helper.sh`
3. Both present → prefer `run:`
4. Neither → try `custom/scripts/{routine_id}.sh` (e.g. `r001.sh`), else `agent:Build+`

Use `run:` for scripts, exports, health checks. Use `agent:` when judgment or summarisation is needed. A rejected registry (GH#41467) disables all routines in that repo: the pulse logs the cause with line numbers on onset/change/6h reminders and keeps state in `~/.aidevops/logs/routines-registry-rejected/`; `routines-health-helper.sh check|explain` uses the same validator and fails (exit 1).

Agent routines and other `headless-runtime-helper.sh run` callers keep the
activity watchdog's liveness deferrals: a quiet worker with an open API socket,
CPU activity or CI-wait text is killed only by the `WORKER_STALL_HARD_KILL_SECONDS`
cap (default 1500s; `0` disables it). The cap is checked only when a stall is
confirmed, and each deferral resets the stall timer, so the kill lands at the
first confirmed stall after the cap: one more `WORKER_STALL_TIMEOUT` window
(default 600s) plus poll overhead at most, up to about 2100s with defaults. Keep
any outer per-attempt limit (`timeout(1)`, systemd `TimeoutStartSec`) above
cap + stall timeout + margin, or lower the cap in the routine's environment.
Otherwise the outer limit fires first and leaves only the shared lifecycle log's
`worker_stall_deferred` events as the deferral record (GH#36700; see
[worker diagnostics](worker-diagnostics.md#activity-watchdog-v36126-fixed-v36140)).

Script routines inherit Pulse's `SSH_AUTH_SOCK` from `~/.ssh/agent.env`, which holds
only the headless signing key and is restarted automatically after a reboot. A
routine that SSHes to other hosts needs its own scoped key via `IdentityFile`; see
[Git signing → Agent lifecycle](git-signing.md#agent-lifecycle).

Core routine **r923**, certificate watch, runs daily at 06:40 via
`scripts/cert-watch-helper.sh run --apply`. It baselines Certificate Transparency,
audits inherited CAA, and files deduplicated operator-triage issues only in
verified private repositories. It never changes DNS or revokes certificates.
See [cert-watch configuration and triage](../tools/security/cert-watch.md).

### Single-owner custom adapters

For `run:custom/scripts/<name>.sh`, install the adapter only on its owner host.
Other Pulse hosts sharing the registry skip an absent adapter and log
`owner adapter not installed on this host; skipping`. Their local routine state
records `last_status: skipped_not_owner` without increasing `consecutive_failures`
or advancing the successful `last_run` boundary. Existing failure counts are
preserved, not reset. The next due evaluation checks for the adapter again, so
installing it allows normal execution without a state reset. No execution
lifecycle success or failure is recorded for the skip, and no agent fallback runs.

An installed but non-executable adapter, a broken symlink, or an adapter that
executes and fails still records a failure. Missing scripts outside
`custom/scripts/` (including paths containing `..`) also remain failures. This
behavior does not verify host identity: a copy installed on another host will
run there too. Do not install duplicate adapters for single-writer routines.

## Routine PR trust and tracking anchors

A routine may publish repository changes through a PR without a new task issue per run. Choose the admission route by whether an LLM interprets a brief:

- **Deterministic built-in scripts and workflows** with verifiable fixed-scope outputs (`badges-sync`, `sync-workflows`, `star-history`) MUST use verified diff-scope admission (`<!-- aidevops:routine-pr:<key> -->` in `routine-pr-scope-lib.sh`, GH#39785 / GH#39793 / GH#42162). Do not create permanent `persistent` tracking issues for deterministic generators: there is no LLM brief to trust, a check on the actual diff is stronger evidence, and per-repo anchors create open issue noise.
- **Agent-driven routines** (where an LLM interprets a maintainer SOP and may edit arbitrary files) still need a verifiable maintainer brief: the t2449 worker-briefed trust gate does not accept a routine ID or a TODO.md link alone. Use one persistent tracking issue per PR-producing agent routine instead of adding a special merge exemption.

During maintainer-led `/routine` setup, run:

```bash
routine-log-helper.sh create-issue r004 --repo owner/repo \
  --title "r004: Nightly repo triage" --schedule "cron(15 2 * * *)" --type "agent:Build+"
```

The helper provisions missing labels and creates an anchor labelled `routines`, `routine-tracking`, `persistent`, and `no-auto-dispatch`; its stdout is the issue number. The latter two labels record the durable tracking-only purpose: keep it open and never dispatch it as an implementation task. Do not add `parent-task`. Existing local tracking state is reused, so verify that its repository and open issue number are correct before installing the SOP. Existing anchors need these labels applied during migration; closed anchors must be reopened or replaced by the maintainer, not silently reused as merge authority.

Write the actual standalone `Ref #N` line into the maintainer-authored routine SOP nested under its TODO.md entry and into any scheduler prompt/prompt file. Every generated PR must copy that line into its body. Use `Ref`, not `Resolves`, `Fixes`, or `Closes`: a successful run must not close the recurring anchor. Keep the anchor focused on tracking the routine rather than describing a partial implementation or a child-task checklist that triggers partial-closeout handling.

The normal GH#17671 boundary remains binding: the linked anchor's author must pass the existing OWNER/MEMBER, live maintainer permission, trusted-author, or verified cryptographic approval checks. A `routine-tracking` label is not proof of authority. A missing link, closed anchor, `parent-task` anchor, untrusted author, or failed metadata lookup still denies worker-briefed admission. All other CI, review, approval and branch-protection gates remain unchanged; never remove `origin:worker` or use `--admin` to bypass them.

Validate the generated PR body and run `full-loop-helper.sh pre-merge-gate N owner/repo` before attempting the normal guarded merge. Existing routines can adopt this convention by creating/reusing a maintainer-authored anchor and updating their persisted SOP/prompt once; no new issue is required each run.

Badge sync r921 uses `<!-- aidevops:routine-pr:badges-sync -->` instead of an anchor (GH#39785), retaining `origin:worker`. The marker selects a live diff-scope policy, not trust: the author needs write/maintain/admin permission, the head must be in the base repository on `chore/badges-sync-*`, and the complete diff must touch only declared outputs. README edits are confined byte-for-byte to the badge block; the metrics workflow must equal the canonical rendered caller and pin a framework commit reachable from main. Missing evidence, API errors and full/truncated file pages fail closed. CI, review and hold gates still apply. The verdict is bound to the head it checked: Pulse re-runs it pinned to the head it merges, and full-loop pins the admitted head for the merge transport.

Each badge sync run calls `routine-log-helper.sh retire-anchor badges-sync --repo SLUG`. It marks an unreferenced legacy anchor `routine-anchor-retiring`, removes `persistent` and closes it as not planned. Any open PR body mentioning `#N` (`Ref`, `For`, closing keywords) keeps it open. A reference that appears during the close reopens it with `persistent`; the marker is cleared only after retirement or restoration completes, so a failed step is retried in any state. Legacy PRs still use the existing linked-issue trust route unchanged.

Workflow sync PRs use `<!-- aidevops:routine-pr:sync-workflows -->` (GH#39793) when the run is headless, has no explicit `--issue`, touches one managed caller (`issue-sync`, `review-bot-gate`, `review-bot-gate-fork-review`, `maintainer-gate`, `loc-badge`, `issue-triage-gate`; never `linked-issue-check` or CONTRIBUTING.md), uses a `chore/workflow-sync-*` branch and pins a 40-hex ref. The gate keeps every badge-sync check (write permission, same-repo head, complete SHA-pinned file list, regular blobs, no hold, head pinning) and also requires the PR base to be the repository default branch. It then re-renders the caller byte-for-byte in `routine-pr-content.py` from the template at the pinned ref in `marcusquinn/aidevops` (reachable from main, and not older than the base caller's pin when it has one), the declared registry policy (`workflow_reusable_repo`, `runner`, mirror helper provenance and secret injection), the base file's runner and the default-branch filter. Nothing from the PR is executed; any mismatch, unknown workflow, unreachable ref, pin downgrade or missing evidence denies.

The publisher and the gate share one decision, `_routine_sync_render_admits` in `routine-pr-scope-lib.sh` (GH#39830). Before choosing the marker, the publisher runs it over the exact bytes it will write and the caller at the PR merge base. The publisher renders from the deployed template, so a template change not yet in the pinned ref fails this check and the run keeps the anchor identity instead of opening a marker PR the gate would reject. When such a run pushes to an open exact-branch marker PR, the helper replaces the marker with the anchor `Ref` line, because `ensure-pr-anchor` skips marker bodies. Runs that cannot meet these conditions (for example a floating `@main` pin) keep `ensure-anchor` / `ensure-pr-anchor`. The sync helper never retires its anchor automatically: those runs still need it, and `ensure-anchor` reuses only an open anchor, so per-run retirement would create a new anchor each cycle. Maintainer-defined agent routines also retain their `create-issue` tracking anchors.

Star History refresh PRs (`.github/workflows/star-history-reusable.yml`) use `<!-- aidevops:routine-pr:star-history -->` instead of a persistent tracking issue (GH#42162), retaining `origin:worker`. The gate keeps every shared routine-scope check (live write/maintain/admin author permission, same-repo head, base equal to the repository default branch, `automation/star-history-*` head branch prefix, non-draft, no `hold-for-review`, complete SHA-pinned diff, single regular blob at `docs/assets/star-history.svg`, TOCTOU metadata re-read, and head pinning) and validates the SVG blob in `routine-pr-content.py` (`--star-history-validate`) against `star_history.py`'s exact template, style block, axis geometry, repository slug, and monotonic chart bounds. Legacy `tracking_issue` caller inputs are deprecated and ignored; `routine-log-helper.sh retire-anchor star-history --repo SLUG` retires any unreferenced `<!-- aidevops:routine-anchor:star-history -->` issue.

## Scheduler ownership

Enabled `repeat:` routines in registered repositories are evaluated by the shared supervisor Pulse; their schedule and enabled state live in `TODO.md` without dedicated launchd/systemd units. Check the Pulse service and routine state file when diagnosing a missed run. Pulse-owned routines start on the first `evaluate_routines` pass after their scheduled slot (up to one pulse cycle late on a busy host); treat a run as missed only if a later pass did not mark it due (`rg "Stage start: evaluate_routines|routine <id> is due" ~/.aidevops/logs/pulse.log`). Platform-unit routines (launchd/systemd) are unaffected.

### Explicit manual trigger (GH#42186)

Start an already-registered, enabled Pulse routine immediately outside its schedule via `pulse-routine-run-now.sh --repo <owner/repo> --routine <rNNN>` (or from Buzz on explicit owner request via `aidevops buzz handoff run-routine`). It validates `repos.json` and the canonical `## Routines` section (`_routine_registry_section` + `_routine_parse_line`), refuses disabled, unregistered, persistent, supervisor, platform-owned, or interactive-approval routines, enforces the per-routine runner lock (`already running since ...`), and launches `_routine_execute` with an empty schedule so calendar slots remain untouched. Bound Buzz threads receive only factual status, exit code, duration, and receipt path (`~/.aidevops/logs/routines/<id>.log`) — never report contents.

Only routines explicitly documented as persistent or externally scheduled use a dedicated platform unit; generated descriptions name that unit when one exists (never derive a service label from the title or ID).

For core routines with dedicated units, Pulse is a fallback scheduler and skips the canonical core ID/target pair when its launchd job is loaded, systemd user timer is enabled/active, or uncommented aidevops crontab entry runs that target (a plist or unit file alone is not ownership evidence). Removing or disabling the platform scheduler restores Pulse evaluation; Pulse-only routines (r916–r918) and custom targets are unaffected. This applies equally to r906, r908, r914, r919 and r922; diagnose their platform failures in their service logs rather than duplicate Pulse retries.

r922 Storage hygiene is the scheduled form of `aidevops cleanup all --apply`
(`scripts/storage-cleanup-helper.sh`); run `aidevops cleanup` for current store
sizes and whether its scheduler is installed. Its `gitlocks` store removes stale,
unheld Git locks and pack temporaries in canonical repos (GH#39722).

Platform wrappers retain per-routine tracking state under
`~/.aidevops/.agent-workspace/cron/<id>/routine-state.json`. Successful updates
persist `last_success`; Pulse reads the newer of that boundary and its shared
`routine-state.json` successful `last_run`. Failed attempts never advance the
successful calendar boundary. Legacy successful tracking entries use `last_run`
until their first updated run.

Framework-managed routines have no `TODO.md` line; `pulse-routines.sh` evaluates
them through the same schedule, retry and REST-budget path:

| ID | Default schedule | Runs | Opt-out |
| --- | --- | --- | --- |
| `r-session-miner` | `daily(@04:40)` (`AIDEVOPS_SESSION_MINER_SCHEDULE`) | `session-miner-pulse.sh --create-issues` | — |
| `r-issue-archive` | `daily(@05:20)` (`AIDEVOPS_ISSUE_ARCHIVE_SCHEDULE`) | `issue-archive-helper.sh run` | host: `AIDEVOPS_ISSUE_ARCHIVE_ENABLED=0`; repo: `"issue_archive": false` in `repos.json` |

`r-issue-archive` archives issue/PR discussions of each pulse-enabled,
non-`local_only` registered repo to its orphan `aidevops/issues-archive` branch.
Enable it on one pulse host per repo so there is a single writer. Details:
`reference/forge-portability.md` "Issue and PR discussion archive".

### macOS launchd and privacy permissions

A launchd job does not inherit the terminal app's TCC (privacy) grants. A
successful terminal dry run, even under `env -i`, is not evidence of scheduled
access: clearing environment variables keeps the terminal's TCC attribution.
For example, read-only SQLite access to Mail's Envelope Index can succeed in a
terminal with Full Disk Access but fail under launchd with `unable to open
database file`.

Before installing a routine that reads protected Mail (`~/Library/Mail`),
Messages, Safari, Photos, Calendar or Contacts stores, or sends Apple Events,
verify access with a **one-shot launchd probe**:

1. Create a temporary plist with a unique label, `RunAtLoad=true`, no recurring
   schedule or `KeepAlive`, and the same `ProgramArguments[0]` as the planned
   job. Preserve its interpreter/child-process chain, arguments affecting that
   chain, working directory and relevant environment; replace the workload with
   a bounded read-only subset exercising the required access.
2. Load it with `launchctl bootstrap` in the same user/domain as the planned
   job, not from a terminal-only invocation of the script. Capture exit status
   and sanitized success/error results in a private temporary file; do not dump
   protected records or raw TCC rows. An Apple Event probe can prompt for consent
   even when read-only: do not automate approval or treat a prompt as success.
3. Inspect the results before installing the recurring job. In cleanup, run
   `launchctl bootout` for this probe only, including after failure, then remove
   its temporary plist and output after recording sanitized evidence. A failed
   probe requires resolving the specific permission and repeating the probe;
   terminal success is not a substitute.

Prefer per-app Automation (Apple Events), when it supplies the required data,
over Full Disk Access on `/bin/bash` or `/bin/zsh`: a shell-wide grant extends
to every script that shell runs. Grants require explicit user action; do not
programmatically grant permissions or reset TCC as a diagnostic shortcut.

For non-bundled interpreters, Automation and Full Disk Access grants can be
attributed to the resolved binary path rather than the wrapper shell or stable
symlink. For example, Python spawning `osascript` to control Mail can receive
the Automation grant at its Homebrew Cellar Python path, not `/bin/bash`.
Homebrew Python or Node upgrades change that resolved path, so previous grants
may stop applying and consent may be requested again. Re-run the launchd probe
after interpreter upgrades and verify the actual attributed binary rather than
assuming the wrapper's permissions cover it.

## Anti-patterns

- Separate routine registry outside `TODO.md`
- Fake recurring entries or sleeping processes for one-shot work
- One-off task entries for routine execution history
- Running deterministic scripts through an LLM agent
- Schedule semantics outside version control
- Collapsing SOP, targets, and schedule into a single prompt — keep them independent

## Knowledge collector freshness (r047)

`r047` is a disabled, deterministic routine for configured folder, inbox-watch,
mailbox, and social sources. It does not launch an LLM or duplicate Pulse. A
private mode-0600 `knowledge-collectors.json` declares opaque connection IDs,
allowlisted connector IDs, source mode (`event`, `poll`, `watch`, `hybrid`,
`archive`, or `manual`), minimum/freshness/reconciliation intervals, bounded
runtime, installation-local arguments, and an explicit canonical
`projection_root` for active document collectors. Social collectors omit that
field because their transaction updates the social query index directly. Event notifications use a new opaque
`event_token` for each durable event; successful collection acknowledges that
token exactly once while the bounded reconciliation interval remains active.

Run `knowledge-collector-routine.sh plan` first. `run --dry-run` reports only due
opaque IDs; enabled execution is sequential, lease-protected by the state lock,
and invokes fixed local argv vectors without `eval`. Manual/archive sources are
reported as manual and are never polled. Event/hybrid sources reconcile on their
bounded interval. Poll/watch sources respect both useful freshness and a minimum
interval. Successful changed runs trigger incremental enrichment/indexing;
empty or failed runs do not.

Content-free owner-only health state records attempt/success/failure boundaries,
changed counts, projection status, next due state, rate-reset state, and
consecutive terminal failures. It never records account IDs, paths, filters,
arguments, provider output, or content. Alerts become eligible only after the
configured consecutive-failure threshold; pending, rate-reset, manual, and
disabled states are not terminal failures.

Operator-private setup:

1. Copy the schema from `test-knowledge-collector-routine.sh` into
   `~/.config/aidevops/knowledge-collectors.json`; keep mode `0600`.
2. Use only opaque connection IDs and local arguments; credentials remain in
   `aidevops secret`/provider profiles, never config arguments. Set
   `projection_root` to the exact existing `_knowledge` directory written by
   each non-social active collector; it is never inferred from the process
   working directory.
3. Run `plan`, then `run --dry-run`, inspect `health`, and execute one bounded
   manual `run` before enabling r047 in the installation's private override.
4. Keep the public repository definition disabled unless its checked-in config
   is intentionally installation-neutral.

## Runtime Health Audit (r-runtime-audit, t3072)

The supervisor LLM cycle triages GitHub state — issues, PRs, labels, scanner findings — but never inspects processes, logs, pulse-stats counters, or deployed-script mtimes. That gap is a structural blind spot: bugs visible to any operator running `ps`, `jq`, `tail` go unraised for hours.

`r-runtime-audit` runs a registry of small detectors against **local files only** — no GitHub API or GraphQL calls (which would amplify the blind spot many of the detectors surface). When a detector fires, the orchestrator either prints the finding (`--dry-run`, default) or files an issue tagged with `<!-- aidevops:generator=runtime-audit detector=<id> -->`. Findings are `auto-dispatch` only on the framework repo (`marcusquinn/aidevops`), whose worktrees contain the `.agents/scripts/` sources the briefs cite; `--apply --repo <other>` files operator-triage issues without `auto-dispatch` (GH#33574). The pre-dispatch validator re-runs the cited detector before any worker spawns, so transient regressions (the kind that resolve before a worker arrives) are auto-closed instead of consuming worker time.

### Detectors

| ID | Surfaces |
|----|----------|
| `counter-trend-delta` | 3x regression in any pulse-stats counter over the last 4h vs prior 4h |
| `process-count-anomaly` | More than 5 `pulse-wrapper.sh` processes (lifecycle reap leak) |
| `deployed-vs-source-mtime-drift` | Hot deployed script lags source by >24h (stale deploy) |
| `log-pattern-novelty` | New high-frequency log template absent from prior baseline |
| `idle-state-stuck` | `pulse.pid` shows `SETUP:<pid>` with a dead PID (lifecycle wedged) |

Each detector lives in `.agents/scripts/runtime-audit-rules/<id>.sh` as a self-contained file with `runtime_audit_id` + `runtime_audit_check` functions. To add a new detector, copy any existing rule file and add a fixture pair to `.agents/scripts/tests/test-runtime-audit-detectors.sh`.

### Operator workflow

1. **Dry-run first.** The routine ships **disabled** in `TODO.md` so the operator can review baseline noise: `runtime-health-audit-helper.sh --dry-run`.
2. **Tune thresholds.** Each detector has env-overridable inputs (e.g. `REGRESSION_MULT`, `LEAK_THRESHOLD`, `DRIFT_SECONDS`). If the dry-run flags benign conditions, raise the threshold or add the routine entry to `~/.aidevops/cron-overrides.conf` with custom env.
3. **Enable.** Flip the `[ ]` to `[x]` in the `## Routines` block once you're satisfied.
4. **Investigate findings.** Filed issues are real — they cite local files an operator can confirm in seconds. Close with rationale if benign; otherwise, on the framework repo, the issue body itself contains the worker-ready brief (file paths, verification commands, acceptance criteria) per t1900. Findings filed elsewhere are operator triage: confirm locally, then report upstream with `framework-issue-helper.sh log`.

### Anti-patterns specific to this routine

- **Adding a detector that calls `gh`, `curl`, or any network API.** The whole point is local-only inspection — network calls amplify the very blind spot we're closing.
- **Filing a finding without a marker.** The marker is what the pre-dispatch validator uses to re-check before dispatch. Without it, stale findings consume worker time.
- **Lowering thresholds to surface "everything".** Every false positive trains the operator to ignore the routine. Tune for high precision; the supervisor's task triage is the lower-precision layer.

## Pulse Check (r915)

`r915` runs `pulse-check-helper.sh apply` once daily. Unlike
`r-runtime-audit`, it is intentionally allowed to make bounded GitHub reads: its
job is to compare **current worker utilisation** with the **repos.json
auto-dispatch queue** and provider/API budget signals.

The helper is also the backing command for `/pulse-check` in interactive chats:

```bash
pulse-check-helper.sh report
pulse-check-helper.sh json
pulse-check-helper.sh apply --repo owner/repo
```

It gathers evidence from:

- `pulse-current-state-helper.sh --window 15m --json` for live dispatch,
  launch, guardrail, and API-budget state.
- `worker-activity-helper.sh summary --since 1h/24h --json --no-pr-check` for
  canonical recent and historical worker outcomes.
- A privacy-preserving aggregate scan of open `auto-dispatch` issues across
  pulse-enabled `repos.json` entries.

`apply` mode files only deduplicated self-improvement issues with the marker
`<!-- aidevops:generator=pulse-check finding=... -->`; issue bodies must stay
aggregate-only and must not include private repo names, local paths, issue
titles, or raw worker examples.

## Private mirror sync (r919)

Register private mirrors in `~/.config/aidevops/repos.json` under
`initialized_repos` with `slug` (the mirror's `owner/repo`) and
`mirror_upstream` (a string upstream `owner/repo`). Optional
`mirror_upstream_url` overrides the upstream fetch URL. Boolean
`mirror_upstream` is a privacy marker only and is not synchronised. Set
`"mirror_sync": false` on an entry to opt out.

When eligible entries exist, setup installs a daily 20:00 job with label
`sh.aidevops.mirror-sync` on macOS (or a systemd/cron equivalent on Linux).
`mirror-sync-helper.sh check [--repo owner/repo]` inspects without pushing;
`sync` fetches upstream and mirror in a disposable repository. It pushes only
to the private mirror: a pure mirror advances by fast-forward; divergence
creates a dated `sync/upstream-YYYYMMDD` branch and fast-forward pushes the
clean merge. Conflicts leave the default branch untouched and appear in
`mirror-sync-helper.sh status`. Neither force pushes, tags nor writes to the
upstream are performed. Mirror identities and conflict paths remain local;
do not copy them to public issues or TODOs.
