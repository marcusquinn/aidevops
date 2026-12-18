# Dispatch-Blocker Vocabulary (t2754)

This is the **single source of truth** for labels, states, and conditions that block automated worker dispatch or auto-merge. Maintained here to support Phase 4 of [#20402](https://github.com/marcusquinn/aidevops/issues/20402) (inverting the dispatch default from opt-in to opt-out).

For the `#auto-dispatch` positive opt-in criteria, see `workflows/plans.md` "Auto-Dispatch Tagging". For enforcement architecture, see `reference/auto-dispatch.md`.

---

## Label-Level Blockers

Applied to GitHub issues. The pulse checks these before spawning a worker.

### Unconditional Dispatch Blocks (no assignee required)

| Label | Enforced by | Rationale |
|-------|-------------|-----------|
| `parent-task` | `dispatch-dedup-helper.sh` `_is_assigned_check_parent_task` | Epics/trackers — children implement, not this issue. Permanent until explicitly removed; review-label normalization cannot override it (t2211). |
| `meta` | Same as `parent-task` — treated as an alias | Alternative spelling of `parent-task`. |
| `publication:pending` | `pulse-wrapper-cycle-gates.sh`, `dispatch-dedup-helper.sh` `_is_assigned_check_publication_pending`, and `pulse-dispatch-core.sh` `_has_publication_pending_label` | Opt-in hold (GH#34232: issues are canonical by default; batch template bodies and legacy issues still carry it): canonical TODO/brief publication is still pending. It blocks candidate discovery, dedup, and direct dispatch until exact default-branch reconciliation validates the task/issue mapping and removes it last. Temporary: if the creating session never publishes, Pulse TODO sync captures the brief and seeds the TODO row after `AIDEVOPS_PUBLICATION_REPAIR_HOURS` (default 6) for collaborator-authored issues (GH#34149). Manual removal is never required. |
| `no-auto-dispatch` | `dispatch-dedup-helper.sh` `_is_assigned_check_no_auto_dispatch` (t2832), `issue-sync-lib.sh`, `pulse-merge-partial-continuation.sh`, `interactive-session-helper.sh` lockdown | Durable explicit manual hold for issues. Blocks dispatch (`NO_AUTO_DISPATCH_BLOCKED`), ordinary/bulk/pulse enrich, and decomposition. Adding `no-auto-dispatch` automatically removes `auto-dispatch` (GH#41393); merely removing `auto-dispatch` on an `origin:worker` issue is not a durable hold because `available-dispatch-recovery` (GH#37043) restores it once the issue is unassigned `status:available`. Routine interactive ownership uses `status:in-review` + assignment instead. The explicit maintainer-only `issue-sync-helper.sh sync-body tNNN` exception can update only the authoritative body while continuously verifying the hold and all metadata; it cannot dispatch, change labels, or bypass a genuine claim. Applied by `interactive-session-helper.sh lockdown`. |
| `hold-for-review` | `dispatch-dedup-helper.sh` `_is_assigned_check_hold_for_review`, `issue-sync-lib.sh`; PR merge checks below | Confirmed unresolved internal, manual, policy, or security review hold backed by explicit durable decision evidence. On issues, same dispatch-block intent as `no-auto-dispatch` (`HOLD_FOR_REVIEW_BLOCKED` signal). On PRs, blocks auto-merge until a maintainer removes the label. It does not represent missing author authority and needs no cryptographic self-approval. Label actor, timing, or missing automation provenance alone is insufficient. Scanner availability, temporary-file, input, and execution failures are infrastructure retries and must not apply this label. |
| `review:YYYY-MM-DD` | `dispatch-dedup-assignment.sh` `_is_assigned_check_hold_for_review`, `issue-hold-marker-lib.sh`, `terminal-blocker-recovery-holds.sh`, `pulse-merge.sh` | Date-gated review hold (GH#42612, e.g. `review:2026-12-15`). Paired with `hold-for-review` or standalone, blocks issue dispatch (`HOLD_FOR_REVIEW_BLOCKED`) and PR auto-merge unconditionally (including after the date arrives — the date wakes a supervisor review via `review_date_due`, never blind dispatch). Parks quietly in `/decisions` and suppresses `unexplained_hold` until `YYYY-MM-DD` (UTC). Distinct from triage `review:approve`, `review:feedback`, and `review:decline`. |
| `status:needs-info` | `pulse-repo-meta.sh`, `dispatch-dedup-helper.sh` `_is_assigned_check_needs_info`, `pulse-dispatch-core.sh`, `pulse-check-queue-scan.py`, `pulse-wrapper-cycle-gates.sh` | External-information wait. Candidate discovery, direct dispatch, worker assignment, and runnable queue accounting all block (`NEEDS_INFO_BLOCKED`) even if stale `status:available` and `auto-dispatch` labels coexist. `pulse-ancillary-dispatch.sh` removes it only after contributor-reply reconciliation; explicit interactive work may still proceed. |
| `needs-maintainer-review` | `pulse-nmr-approval.sh` `auto_approve_maintainer_issues`, external-author workflows | External-author authority gate. Authors without verified write authority require maintainer cryptographic approval (`sudo aidevops approve issue <N>`) before dispatch. Write-authorized authors never self-approve: explicit durable human-decision evidence normalizes to `hold-for-review`, machine-breaker evidence becomes `status:blocked`, and unreasoned residue is removed without replacing active `status:*`. Unknown authority or incomplete required evidence fails closed by retaining NMR unchanged. |
| `needs-maintainer-permissions` | `worker-permission-helper.sh`, `dispatch-dedup-helper.sh`, `pulse-dispatch-core.sh`, candidate filters | Worker paused after requesting a capability outside its sandbox. Only the request-specific signed permission command clears this label; dispatch also verifies historical applications against the matching unexpired grant, so removing the label alone cannot bypass the hold. It is distinct from scope/trust approval. |
| `needs-credentials` | `label-sync-helper.sh` SYSTEM_LABELS | Task requires credentials, API keys, or account access — cannot be completed by a headless worker autonomously. Add when the TODO entry has `#no-auto-dispatch` due to credential dependency. |
| `persistent` | `pulse-issue-reconcile.sh` | Monitoring/tracking issue — must not be dispatched as a code task. Dashboard content, privacy and lifecycle contract: `reference/persistent-dashboards.md`. |
| `supervisor` | `pulse-issue-reconcile.sh` | Supervisor health dashboard — pulse-managed, not a dispatch target. |
| `contributor` | `pulse-issue-reconcile.sh` | Contributor health dashboard — pulse-managed, not a dispatch target. |
| `quality-review` | `pulse-issue-reconcile.sh` | Daily quality review tracker — pulse-managed. |
| `routine-tracking` | `pulse-issue-reconcile.sh` | Routine execution tracking — pulse skips these unconditionally. |
| `status:blocked` | `dispatch-dedup-helper.sh`, dependency and circuit-breaker recovery | Machine-recoverable structural block or stopped partial draft. It is never bare: it always travels with a `needs-*` companion (below) naming what unblocks it. Its structured evidence must state the minimal reason and next action. Restore `status:available` only after the blocker is verified resolved. |

### Blocked Companion Labels (GH#38360)

A bare `status:blocked` says nothing about who acts, so it is a false block.
`set_issue_status ... blocked` adds the caller's `needs-*` label, keeps a live
one, or falls back to `needs-ai-recovery` with a warning. Callers name the reason
with `blocked_needs_label_for_reason <class>` (`shared-gh-wrappers-status.sh`).
The label-invariant pass (`pulse-issue-reconcile-normalize.sh`) routes any
remaining bare hold to `needs-ai-recovery`, and removes blocked-owned companions
from issues that are no longer blocked.

| Companion | Owner | Typical classes | Cleared by |
|-----------|-------|-----------------|------------|
| `needs-ai-recovery` | Recovery supervisor (no human) | `unknown`, `runner_capability_unmet`, policy timeouts, `missing_files_scope`, `files_scope_excluded`, `target_code_blocker`, cost breaker, infrastructure failures, any unrecognised reason | Leaving `status:blocked` (blocked-owned) |
| `needs-dependency` | Whoever solves the linked issue | `blocked-by` edges, circuit-breaker meta issues, `external_trigger_pending` | Dependency release (blocked-owned) |
| `needs-maintainer-input` | Maintainer | `input_required`, `permission_required` without a scoped request, `ACTION REQUIRED` | Leaving `status:blocked` (blocked-owned) |
| `needs-credentials` | Maintainer | Missing or starved runner secrets, `source_access_blocked`, token scopes | Terminal re-arm; otherwise its own maintainer lifecycle |
| `needs-maintainer-permissions` | Maintainer | Scoped grant requests only (`worker-permission-helper.sh`) | Signed permission decision |

Blocked-owned companions are removed by `set_issue_status` on every exit from
`status:blocked`. AI-resolvable classes never route to a human label: the
supervisor solves or releases the hold, or names the one human input with a
specific label and comment. Unclassified intake (`terminal-blocker-recovery-helper.sh`)
skips holds whose companion already names a human or dependency owner.

Permission grants are limited to exact-pattern `bash` and `external_directory` requests, bound to the issue, request digest, worker session, branch, and worktree hash, and expire after four hours. Action-only permissions and credential-bearing or unbounded paths remain non-grantable.

Every request, grantable or not, can be released with a signed withdrawal (`--withdraw`). The withdrawal grants nothing and binds to one request digest; a newer request still blocks. A non-grantable latest request (for example a `task` denial) on an issue with label history blocks dispatch (`MALFORMED_REQUEST`) until it is withdrawn. To clear many stale holds with one sudo prompt and one `WITHDRAW` confirmation, run `sudo aidevops approve permissions batch --withdraw --all-blocked <owner/repo>`, or list explicit `issue:<n>:perm-<id>` targets instead of `--all-blocked`. Each request is preflighted (trusted, intact, still latest) and signed individually. Grants are never batched.

Scratch `external_directory` requests are owned recovery, not holds: `write`/`edit` on `tmp`, `temp` or `.cache` paths, and `bash`/`read` on `tmp`/`temp` paths outside `node_modules` or on OS binary directories (`/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`). The worker is pointed at `AIDEVOPS_TEMP_DIR` and the issue redispatches without a grant.

Avoid the request entirely: any absolute path written into a bash tool command outside the worktree triggers `external_directory`. The common cause is an inline restricted `PATH` for test stubs (GH#38523). Build stubs under `AIDEVOPS_TEMP_DIR`, set `PATH` inside a worktree script from variables, and run the script with a worktree-relative command.

The permission broker, approval flow, and grant verifier append blocker-state
transitions to `~/.aidevops/logs/worker-progress-blockers.jsonl`. Diagnose the
label and its exact local reason with `pulse-diagnose-helper.sh issue <N> --repo
<owner/repo>`; removing the label does not alter or bypass grant verification.

### Bounded dependency-read remediation (GH#31372)

Before worker launch, the existing restore controller may provision npm/pnpm
dependency sources into its registered linked worktree. Root restore defaults to
`auto`; `WORKTREE_NODE_MODULES_RESTORE_ROOT_ENABLED=0` still disables it. Each
snapshot is limited to 64 MiB and 20,000 entries, with at most two successful
package directories per restore. `WORKTREE_NODE_MODULES_RESTORE_MAX_BYTES` can
lower (not raise) the byte ceiling. Missing dependencies, unsupported install
metadata, stale package/lock identities, foreign owners, writable shared sources,
credential-bearing paths and escaping links cause a skip, never an installation
or external-directory grant. Canonical npm hidden-lock and pnpm v9 installed-lock
metadata are required, with complete matching package inventories (including
physical resolution roots, not just manifests). Unsupported YAML serializations,
partial/platform-filtered installations and Bun/Yarn-only trees remain
unprovisioned rather than receiving a weaker identity check.

The path reuses the restore controller, registry and lock machinery. Security
review ruled out whole-directory `fast_cp`: a changing source could exceed its
preflight size during copying. The bounded copier pins source directories with
no-follow descriptors, enforces limits during copying, and validates a private
staged snapshot before atomic no-replace promotion. Source and output directories
are descriptor-pinned. Promotion requires Linux `renameat2` or macOS
`renameatx_np`; other platforms skip safely. This trades CoW speed for a hard
resource bound and performs multiple bounded reads to verify snapshot identity.

For an already denied dependency read, `worker-permission-helper.sh` adds an
owned-recovery instruction to the existing request-specific, deduplicated
permission dossier. The pattern is only a candidate for investigation, never a
trusted source path or authority. Broad external `bash`, credentials and mixed
requests remain held. Preserve the original request and audit evidence, commits,
branch, checkpoint PR and runtime session. Provisioning may not displace a live
or foreign owner, including a dead owner without an explicit ownership transfer.

**Signed decisions only:** both the dispatch label gate and historical signed-grant
gate require a request-specific signed decision. There is no unsigned supersession
or automatic expiry path, because unsigned expiry would let a worker abandon a
permission wall and be relaunched under an implied grant. To decline a request,
for example when its session has ended, the maintainer runs
`sudo aidevops approve permissions issue <N> <slug> --request perm-<id> --withdraw`
(on a Linux user-local install, the printed form names the launcher, such as
`sudo ~/.local/bin/aidevops ...`, because sudo's `secure_path` omits it; see
`reference/auto-merge.md` "Linux launcher path").
That signs a capability-free decision bound to the request digest, revokes any
local grant for that request, and clears the label. `verify-permissions` then
returns `WITHDRAWN`, which never counts as `VERIFIED`, and dispatch resumes
without a grant. A newer request evaluates on its own and still blocks.
The AI brief owner/coordinator owns assessment of the in-boundary alternative and
any authorized exact-checkpoint continuation; a copy alone does not clear either
gate. Repeated unchanged evidence uses the same permission request rather than
new comments, grants or replacement workers. Verify with dependency fixtures,
permission broker/helper tests and dispatch permission/history fixtures.

### Conditional Dispatch Blocks (require active claim state)

These labels DO NOT block dispatch on their own. They become blockers only when combined with an active claim signal — see "Claim-State Blockers" below.

| Label | Block condition |
|-------|----------------|
| `origin:interactive` + any assignee | GH#18352: interactive session claimed this issue — blocks dispatch until `interactive-session-helper.sh release` |
| `status:queued` / `status:in-progress` / `status:in-review` / `status:claimed` + non-passive assignee | Active lifecycle state with owner — safe to dispatch only when `_has_active_claim` returns false. `status:in-review` is reserved for a non-draft review-ready PR; interactive ownership uses `status:claimed`. |

### PR Auto-Merge Blockers (block merge, not dispatch)

Applied to pull requests. The merge pass checks these before merging.

| Label | Enforced by | Rationale |
|-------|-------------|-----------|
| `hold-for-review` / `review:YYYY-MM-DD` | `pulse-merge.sh` `_check_interactive_pr_gates` (t2411), `_check_pr_merge_gates` (t2449), `_pm_gate_origin_authority` (GH#42612) | Opt-out of auto-merge — holds PR for explicit or date-gated maintainer review. Both labels also block issue dispatch when applied to issues. |
| Draft PR status | `pulse-merge.sh` | Draft PRs are never auto-merged. |
| CHANGES_REQUESTED review | `review-bot-gate-helper.sh` | Unresolved review blocks merge. Exception: `coderabbit-nits-ok` label dismisses CodeRabbit-only CHANGES_REQUESTED (t2179). |

---

## Claim-State Blockers

These are not labels — they are runtime state signals checked by `dispatch-dedup-helper.sh is-assigned`.

| Signal | Exit code | Meaning |
|--------|-----------|---------|
| `PARENT_TASK_BLOCKED` | 0 (blocked) | `parent-task` / `meta` label — unconditional block |
| `PUBLICATION_PENDING_BLOCKED` | 0 (blocked) | `publication:pending` label — canonical planning publication is incomplete |
| `NO_AUTO_DISPATCH_BLOCKED` | 0 (blocked) | `no-auto-dispatch` label — unconditional block (t2832) |
| `HOLD_FOR_REVIEW_BLOCKED` | 0 (blocked) | `hold-for-review` label — unconditional issue dispatch block and PR auto-merge hold |
| `NEEDS_INFO_BLOCKED` | 0 (blocked) | `status:needs-info` label — worker dispatch waits for contributor-reply reconciliation |
| `ASSIGNED: issue #N in repo` | 0 (blocked) | Active assignee with blocking claim state |
| `GUARD_UNCERTAIN` | 0 (blocked, fail-closed) | API or jq failure — dispatch refused to avoid collision |
| No assignees | 1 (allow dispatch) | Safe to dispatch |
| Passive assignees only (owner/maintainer without active claim) | 1 (allow dispatch) | Owner bookkeeping — not a live claim |

Stale assignment recovery: if the blocking assignee has no live worker process AND the last dispatch comment is >1h old AND no progress in the last hour, `_is_stale_assignment` clears the block and allows re-dispatch (GH#15060).

---

## Validator-State Blockers

### Runner-local requirements (GH#33341)

Before claiming, `pulse-dispatch-core.sh` checks the repository's `.aidevops.json`:

```json
{"dispatch_class_requirements":{"data-publication":{"secrets":["STAGING_TOKEN"],"probe":"scripts/check-local-data"}}}
```

The key matches the suffix of `dispatch-class:data-publication`. All matching
classes are combined. An issue may additionally declare a standalone
`requires-secrets: STAGING_TOKEN, DATABASE_KEY` line. Secret names must be uppercase
identifiers; duplicates are checked once. `aidevops secret check NAME` returns only
an exit status (zero means a non-empty value resolves), not a value. The existing
secret resolver performs any necessary decryption internally; inventory alone
cannot prove a locked store is usable. Each check has a five-second timeout and
no stdin. No credential contents are read by the dispatcher or logged.

A probe is an executable repository-relative path, without arguments or shell
syntax, configured only in the trusted local repository config, never issue text.
It must resolve inside that repository (including symlinks), run without stdin,
and exit zero within five seconds. Probes must be read-only, local checks: no
publication, network operations or mutation. Output is discarded. At most 32
secrets and eight probes are allowed. Invalid requirements, missing executables,
failed checks and timeouts fail closed.

A local tool prerequisite (GH#37587) is a standalone issue-body line such as
`requires-tools: docker, jq`, or a `"tools": ["docker"]` list in a dispatch
class. Each name must be a bare lowercase command name (`[a-z][a-z0-9._-]{0,63}`),
never a path, argument or shell text; at most eight per declaration and overall.
The dispatcher only resolves each name on `PATH` (`shutil.which`) and never
executes it. A missing tool defers with `tool_missing name=<name>`
(`cooldown=eligible`); an invalid name defers with `invalid_requirements`. Use
this, not a gitignored per-runner dispatch class, when every runner in the fleet
must enforce the gate.

A local service prerequisite (GH#37638) is a standalone issue-body line such as
`requires-loopback-health: 8191/health` (port 1024-65535, optional path of
`[A-Za-z0-9_./-]{0,64}` without `..`), or a `"loopback_health": ["8191/health"]`
list in a dispatch class; at most four entries. The dispatcher sends one `GET` to
`http://127.0.0.1:<port>/<path>` (no redirects, 2 s timeout, 4 KiB read) and
requires a 2xx response. Issue text never supplies a host, method, header or
command. Results are cached per port and path for the pulse cycle. An
unhealthy service defers with `service_unhealthy port=<port>`
(`cooldown=eligible`); an invalid value defers with `invalid_requirements`. This
runs after the `PATH` tool check and before secret reads.

A host-bound task (GH#38547) is a standalone issue-body line such as
`requires-device: device-1783820013-77368-17015` (at most four comma/space
separated ids, each `device-<digits>-<digits>-<digits>`). Only the runner whose
local device id matches may claim; the id is read from `AIDEVOPS_DEVICE_ID_FILE`
or `~/.aidevops/state/device-id`, the same source as dispatch claims. Every other
runner defers locally with `device_mismatch` (`cooldown=eligible`); a missing or
unreadable device file defers with `device_unknown` (no cooldown), and a
malformed or oversized list with `invalid_requirements`. This is the first
check, before tools, services and secret reads. Device ids are already public in
claim comments and are not secrets.

A repository Node pin (GH#40077) needs no declaration. Before the per-issue
metadata read, the fresh gate resolves the repo's `.nvmrc`, `.node-version`,
`.tool-versions` or `engines.node` with the same resolver worker prelaunch uses
(`project-node-runtime.sh`). A runner with no satisfying installed Node defers
every candidate of that repo with `node_unsatisfied active=<v> required="<pin>"`
(`cooldown=none`) and logs one `runner_health:` line naming the Node to install;
an unreadable pin defers with `node_requirement_unreadable`. The verdict is cached
per requirement for `AIDEVOPS_RUNNER_CAPABILITY_NODE_TTL_SECONDS` (default 300),
so installing Node reopens the repo within minutes. Before this gate, the gap
surfaced only after claim, as `CLAIM_RELEASED reason=project_node_environment_failure`.

Host IPC health (GH#40180) is a runner-wide check that runs before the Node gate.
A macOS host can lose `opendirectoryd`, `trustd` or the Mach bootstrap port while
its daemons look alive; every worker then claims an issue and fails the same way.
The probe fails on `id -un` printing a bare uid (`getpwuid`), `gh auth status
--hostname github.com` showing `OSStatus`/`x509:` (`trust_service`), hanging
(`tls_timeout`) or returning an unrecognized nonzero status (`tls_unknown`), and,
only with `AIDEVOPS_RUNNER_CAPABILITY_BROWSER_PROBE=1`, a
headless Chromium launch hitting the bootstrap error (`browser_bootstrap`;
override the launcher with `AIDEVOPS_RUNNER_CAPABILITY_BROWSER_PROBE_CMD`). An
opted-in launcher exceeding its deadline defers with `browser_timeout`, even
without a bootstrap diagnostic. The default launcher uses the verified Playwright
runtime resolver (including `AIDEVOPS_PLAYWRIGHT_MODULE`); an unavailable module
or launcher defers with `browser_unavailable`. Other failures (signed out, no
browser binary installed) are not IPC faults and stay
healthy. An unhealthy host defers every candidate with
`reason=host_ipc_unhealthy check=<name>` (`cooldown=none`) before the fresh
capability gate's metadata reread or claim. Manual dispatch still reads issue
metadata earlier during target validation. There is one
`runner_health: host IPC unhealthy` line per recheck. The
verdict is shared under a lock for `AIDEVOPS_RUNNER_CAPABILITY_HOST_IPC_TTL_SECONDS`
(default 120, 0 = off), so recovery reopens dispatch at the next recheck.
`AIDEVOPS_RUNNER_CAPABILITY_HOST_IPC=auto|1|0` (default `auto`: Darwin only).

Unmet candidates log `runner_capability_unmet` locally and return before claim,
scope writes or worker launch. No issue label or comment is posted, so a capable
peer can dispatch normally. A worker discovering the same problem after claiming
uses `TERMINAL_BLOCKER_REASON=runner_capability_unmet` with `BLOCKED:` evidence.
This is a known runner-local class, never a global circuit or shared backoff;
the next runner independently checks capabilities. It does not grant credentials
or bypass permission/security guards. Repositories without declarations retain
the existing behavior.

Per-runner exclusion (GH#37752): the releasing runner's own
`terminal-blocker-observation` is imported as a local cooldown with no TTL. It
holds while the brief revision is unchanged and no OWNER/MEMBER retry follows.
It is lifted by a brief edit, a trusted retry, a later trusted `DISPATCH_CLAIM`
by another runner, a framework deploy after a verified failed capability
self-probe burst (GH#41068, GH#41945 — passing-probe issue-specific blocks stay
held across updates), or a change to this runner's capability inputs (repo
registry, `.aidevops.json`, JS readiness), which discards earlier observations
whether the observation import or a log-derived deferral sees the change first;
a newer release re-arms it. Without a recorded capability anchor, a recent
observation or repeated same-revision observations (`>= 2`, GH#41945) hold; a
single older observation re-probes once. Persistent skips feed
`dispatch-exclusion-age-helper.sh` (`persistent_exclusion`,
`reason=runner_capability_unmet`) so a single-runner fleet escalates once to the
recovery supervisor without imposing a global hold on capable peers. Other
runners are unaffected. The 6h TTL (`AIDEVOPS_DISPATCH_CAPABILITY_COOLDOWN_SECONDS`)
still bounds only log-derived records.

Host binaries (GH#35576): the worker sandbox may not expose host tools such as
`ip`, `xauth`, `Xtigervnc` or `docker`. A child using a sanitized PATH
(`/usr/sbin:/usr/bin:/sbin:/bin`) fails with `ENOENT` where the worker shell resolves
them elsewhere (for example `/run/current-system/sw/bin`). Do not widen application
PATH, skip tests or bypass the sandbox. Declare the dependency in the trusted local
`dispatch_class_requirements` as a `probe` that runs each required binary with that
same sanitized PATH, so unsuitable runners defer before claim. A worker that finds
the binary missing after claim uses `TERMINAL_BLOCKER_REASON=runner_capability_unmet`
naming the binary and the PATH used.

Manual dispatch (`dispatch-single-issue-helper.sh`) also checks the registered
checkout's origin before claim, in dry-run and real dispatch alike (GH#33629).
`reason=repository_identity_drift` means the origin is a verified former name of
the same GitHub repository (same numeric ID via redirect); review, then run
`dispatch-single-issue-helper.sh repair-origin <owner/repo> --apply`, which
compare-and-swaps only `remote.origin.url`, preserving transport. Any other
mismatch is `reason=repository_origin_mismatch` and is never rewritten. Neither
weakens the repository-bound worker credential check.

Checked by `pre-dispatch-validator-helper.sh` and the pre-dispatch eligibility gate (t2424) before spawning a worker.

| Condition | Exit | Enforced by |
|-----------|------|-------------|
| Issue already CLOSED | 10 (close + skip) | `pre-dispatch-validator-helper.sh` |
| `status:done` / `status:resolved` label | 10 (skip) | Pre-dispatch eligibility gate |
| Linked PR merged in last 5 min | 10 (skip) | Pre-dispatch eligibility gate |
| Cost circuit breaker fired (t2007) | 0 (blocked) | `dispatch-dedup-helper.sh` `_is_assigned_check_cost_budget` |
| Hydration window active <30s (t2436) | 0 (blocked) | `dispatch-dedup-helper.sh` `_is_assigned_check_hydration_window` |
| GraphQL budget < 30% (t2690) | pause all dispatch | Pulse circuit breaker in `pulse-wrapper.sh` |

---

## Adding a New Blocker

To add a new label-level dispatch blocker:

1. **Register in `label-sync-helper.sh`** — add to `SYSTEM_LABELS` array with a description starting "Opt-out:" or "Block:". The `cmd_sync` command will create it on all admin repos.
2. **Protect in `issue-sync-helper.sh`** — add to `_is_protected_label()` exact-match list so the enrich path cannot strip it.
3. **Enforce in `dispatch-dedup-helper.sh`** (if unconditional) — add label check to the pre-assignee block, before `_is_assigned_compute_blocking`, plus candidate and direct-dispatch guards when the label prevents launch. Or for conditional blockers, update `_has_active_claim`.
4. **Document here** — add a row to the relevant table above with the enforcement point.

---

## Cross-References

- `reference/auto-dispatch.md` — combined signal rule (`(active status label) AND (non-self assignee)`) and full dispatch lifecycle
- `reference/auto-merge.md` — auto-merge timing rules (t2411, t2449) and external-author NMR semantics
- `reference/parent-task-lifecycle.md` — `parent-task` label lifecycle in detail (t2442)
- `reference/worker-diagnostics.md` — pre-dispatch eligibility gate (t2424) and circuit breakers
- `.agents/scripts/dispatch-dedup-helper.sh` — `is-assigned` command and all layer checks
- `.agents/scripts/label-sync-helper.sh` — `SYSTEM_LABELS` canonical registry + `cmd_sync`
- `.agents/scripts/issue-sync-helper.sh` — `_is_protected_label()` enrich-survivor set
- `.agents/scripts/pulse-merge.sh` — `_check_interactive_pr_gates` and `_check_pr_merge_gates`
