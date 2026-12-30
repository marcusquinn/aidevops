# repos.json Field Reference

Config file: `~/.config/aidevops/repos.json`. Structure: `{"initialized_repos": [...], "git_parent_dirs": [...]}`.

**CRITICAL:** New entries MUST go inside the `initialized_repos` array — never as top-level keys. After any write, validate: `jq . ~/.config/aidevops/repos.json > /dev/null`. A malformed file silently breaks the pulse for ALL repos.

## Core Fields

| Field | Type | Description |
|-------|------|-------------|
| `slug` | string | `owner/repo` — ALWAYS use this for `gh` commands, never guess org names |
| `pulse` | bool | `true` = active development, tasks, issues. `false` = no task management |
| `pulse_elsewhere` | bool | Only meaningful with `pulse` not `true`: another runner dispatches this repo. The onboarding audit skips its Pulse-off gap and `claim-task-id.sh` skips its pulse-off warning; label and config gaps still report. Pulse, dispatch and scope never read it. A stale marker (the other runner stopped) hides genuinely stranded work, so remove it when that runner retires. See `reference/cross-runner-coordination.md` §5.5 |
| `maintenance` | bool | Missing/`true` = include in recurring cross-repo maintenance. `false` = keep registered but omit from routine API scans, workflow/badge rollout, and Pulse. |
| `actions` | string | Missing/`"available"` = normal remote CI. `"unavailable"` = run configured local checks from the start; full-loop requires trusted exact-head local evidence instead of polling Actions. |
| `actions_reason` | string | Optional operator explanation for unavailable Actions, for example billing or spending blocked. Not a classifier or authority grant. |
| `local_only` | bool | No remote; skip all `gh` operations |
| `badges` | bool | Missing/`true` = README badge block managed by `aidevops badges`. `false` = README is hand-maintained; `badges check` reports `OPTED-OUT` and `badges sync` never writes. Repos with a string `mirror_upstream` (`owner/repo`) are always treated as opted out (`MIRROR`); boolean `mirror_upstream` is a privacy marker only. |
| `priority` | string | `"tooling"` (infrastructure), `"product"` (user-facing), `"profile"` (docs-only) |
| `maintainer` | string | GitHub username. Auto-detected from `gh api user`; falls back to slug owner |
| `macos_maintainer` | string | Optional GitHub login for native macOS verification; overrides `maintainer` for `needs-macos-verification` review/assignment routing. |
| `role` | string | `"maintainer"` or `"contributor"`. Controls which pulse scanners run |
| `init_scope` | string | `"minimal"`, `"standard"` (default), or `"public"`. Controls `aidevops init` scaffolding |
| `has_interface` | bool | Explicit GUI/interface flag. `true` forces DESIGN.md scaffolding/backfill; `false` suppresses heuristic interface detection. |
| `agent_source` | bool | `true` = repo is a managed private agent source pack; `aidevops init` seeds core-style agent structure and `aidevops update` refreshes framework-owned organization templates |
| `purpose` | string | Optional purpose-built repository marker. `"routines"` = created by `init-routines`; like `priority: "profile"`, it needs no `.aidevops.json`, so the onboarding audit skips the Missing-config gap and `project-config restore` refuses it. |
| `features` | array | Enabled registration capabilities. `"code-quality"` activates lint policy migration and repo-verify hook rollout unless `.aidevops.json` explicitly opts out. |
| `isolate_external_reads` | bool | Opt-in (exactly `true`). OpenCode sessions rooted in this repo or its worktrees allow only `<worktree base>/<repo>-*` instead of the whole worktree base, and deny other registered repos whose worktree names start with `<repo>-`. Managed config, headless prompt and temp directories stay allowed. A tool-permission boundary only, not an OS sandbox. Cross-repo work started from this repo loses access to other repos' worktrees. If the repo cannot be resolved, the default applies. |

### GitHub Actions availability

Set `aidevops repos actions off owner/repo "billing blocked"` to record
unavailability, or `aidevops repos actions on owner/repo` to restore the default
(removes both fields). Omit the repository to select the registered current
checkout, including linked worktrees. This changes neither maintenance nor Pulse.

The field is explicit operator configuration, never inferred or automatically
set from check failures. Unknown values, missing registrations and ambiguous
duplicate slugs do not activate the exception. See
[CI gate policy](ci-gate-policy.md#github-actions-unavailable) for the trusted
local-verification receipt. Native branch protection remains enforced: this
capability does not grant an admin bypass or make a required failed check green.

### `role` detail

- **`maintainer`** (default for repos you own): all scanners run
- **`contributor`** (default for repos owned by others): session-miner insights only — files sanitized `contributor-insight` issues upstream from instruction candidates and error patterns in the contributor's own sessions. Privacy: strips private repo slugs, local file paths, credentials, email addresses.

Registration persists `maintainer` when GitHub reports `ADMIN`, `MAINTAIN`, or
`WRITE`, including organization-owned repositories, and persists `contributor`
for confirmed lower permissions. If permission evidence is unavailable, it does
not persist a downgrade; runtime resolution remains fail-closed until a later
registration can record authoritative permission. Existing explicit roles are
always preserved.

### `init_scope` detail

- `minimal`: project-specific files only (TODO.md, AGENTS.md, .aidevops.json, .gitignore, .gitattributes)
- `standard`: adds DESIGN.md, MODELS.md, collaborator pointers, README.md
- `public`: adds LICENCE, CHANGELOG.md, CONTRIBUTING.md, SECURITY.md, CODE_OF_CONDUCT.md

Auto-inferred when absent: `local_only`/no-remote → `minimal`; a GitHub remote reporting `PUBLIC` via `gh repo view` → `public`; private or unknown visibility → `standard`. An explicit scope on the canonical main-worktree entry in `repos.json` also applies in linked worktrees. Stored in `.aidevops.json` per project. Preserved on re-registration.

Repository-native verification policy lives in `.aidevops.json.features.code_quality`
and `.aidevops.json.verify`. `aidevops lint audit` reports registration/config
drift. Update migrations preserve explicit `false`, unknown keys, and tracked
configuration on canonical `main`/`master`; tracked changes require a linked-worktree PR.

### `has_interface` detail

`aidevops init` records this field in `.aidevops.json` and mirrors it into `repos.json` during registration. When absent, design helpers infer it from UI markers such as Next/Vite/Nuxt/Astro/Svelte config, React/Vue/Svelte entry files, view templates, frontend/client/web directories, or UI dependencies. Minimal-scope repos with `has_interface: true` still receive a root `DESIGN.md`; standard/public scopes continue to seed it by default.

### `keywords` object

Search-targets standard (`seo/keywords-standard.md`). `aidevops init` scaffolds `context/keywords.md` for standard/public scopes; minimal scope only when `.aidevops.json` sets `"keywords": {"enabled": true}`.

| Key | Where | Description |
|-----|-------|-------------|
| `data` | `.aidevops.json` or `repos.json` | `tracked` (commit registry) or `ignored` (gitignore it; share via the private hub). Absent → public scope or public GitHub repo resolves to `ignored`, otherwise `tracked`. |
| `enabled` | `.aidevops.json` | `true` opts a minimal-scope repo into scaffolding. |
| `budget_usd_month` | `repos.json` | Per-repo paid-provider cap; overrides config `keywords.monthly_budget_usd` (default 1). An explicit front matter `budget_usd_month` in `context/keywords.md` (shared team cap) wins over both. |

The hub slug is global local config (`keywords.hub_slug`), never a repo field, so private hub names stay out of repositories.

### `agent_source` detail

Set `"agent_source": true` on private repos that store aidevops agent packs. `"role": "agent-source"` is also accepted for compatibility, but the boolean field is preferred because it does not overload maintainer/contributor scanner role semantics.

Agent-source repos receive non-destructive template management:

- `aidevops init` creates root `AGENTS.md`, `.agents/AGENTS.md`, and the core-style `.agents/` skeleton when absent.
- `aidevops update` revisits every managed repo marked as an agent source and refreshes only framework-owned managed blocks marked with `<!-- aidevops:agent-source-template:* -->`.
- User-authored files without the managed markers are never overwritten.
- Public TODO entries, issue text, logs, and comments must not include private repo slugs; use generic wording such as "a managed private agent source repo".

## Scheduling and Lifecycle Fields

### `post_sync`: opt-in canonical maintenance

Only a maintainer may manually declare `post_sync` in the local
`~/.config/aidevops/repos.json` entry with explicit `"role": "maintainer"`.
Workers must never add, edit, or execute these declarations. The registry must
be owned by the current user, not group/world-writable, not a symlink, and outside
the target repository. Project config and `AIDEVOPS_REPOS_CONFIG` overrides are
not sources of post-sync authority. Local filesystem ownership is the trust
boundary; this is not a sandbox against arbitrary programs running as that user.

```json
{
  "post_sync": [{
    "when_changed": "packages/db/migrations/meta/_journal.json",
    "run": ["pnpm", "with-env", "pnpm", "-F", "@workspace/db", "db:migrate"],
    "timeout_seconds": 60
  }]
}
```

The audited recovery helper executes each matching declaration once after a
successful `fast-forward-current` or `sync-mirror` update, while holding its
existing canonical lock. It compares the old and new commit trees, including
deletions and both sides of renames. `when_changed` is a literal relative file
or directory path (no glob/pathspec syntax or traversal). An unchanged commit,
unborn checkout, undeclared repo, or worker/headless invocation runs no command.
Merge output forwards the `POST_SYNC outcome=...` records before reporting
`CANONICAL_SYNCED`; there is no second merge-layer hook execution.

`run` must be a nonempty argv array, never a shell string. Commands run from the
canonical checkout with closed stdin and suppressed output (to avoid credential
leaks). They inherit the maintainer environment. Review the command and its
project dependencies before enabling it; use idempotent, non-destructive commands.
The default timeout is 60 seconds, allowed range 1–300; a whole invocation is
limited to 300 seconds and 16 declarations. Timeout kills the command's process
group. Detached/daemonizing commands are not supported.

Failure, timeout, or invalid config warns without rolling back the successful
sync. Outcomes and exit codes are recorded in a private
`~/.aidevops/logs/canonical-post-sync.jsonl` ledger; argv/output are never logged.
Failure is not retried on an unchanged checkout: resolve it through a separate
maintainer-authorized operation. This feature grants no migration authority to
workers.

Registration, maintenance, and Pulse are separate scopes:

- Registration retains canonical path resolution, history, privacy guards, and
  explicit one-repository commands.
- `maintenance: false` marks a repository dormant. Recurring all-repository
  scans omit it, while an explicit `--repo owner/repo` check or repair may still
  target it without bypassing `local_only`, contributor, or permission gates.
- `pulse: true` additionally enables active task/issue automation. Dormant
  repositories are never Pulse-eligible; the CLI disables Pulse when pausing
  maintenance and does not silently re-enable it on resume.
- Safety hygiene remains registration-scoped: privacy inventory, stale claim and
  dispatch-label cleanup, dirty-PR recovery, and local worktree cleanup continue
  to see dormant repositories but never use dormancy to authorize new work.
- Missing `maintenance` defaults to `true` for backward compatibility.

Manage the state without hand-editing JSON:

```bash
aidevops repos maintenance off owner/repo   # also sets pulse: false
aidevops repos maintenance on owner/repo    # Pulse stays as it is
aidevops repos pulse on owner/repo          # refused while maintenance is paused
aidevops repos pulse off owner/repo
```

### Sync-only registration

Use `aidevops repos add <path> --sync-only` to register a third-party upstream
without opting into automation. Omit `<path>` for the current checkout. This
writes `pulse: false` and `maintenance: false` atomically with registration,
including when updating an existing entry, and preserves an existing `role` or
the normally detected role. Plain `repos add` keeps its existing defaults;
re-registering without the flag does not resume paused maintenance or Pulse.

Sync-only registration retains canonical path resolution for
`canonical-recovery-helper.sh fast-forward-current` and explicit
`worktree-helper.sh remove` (with the registered explicit-remove support from
child B of #36561). Their normal cleanliness, ownership, preservation and
permission guards still apply. It disables Pulse task/issue automation,
recurring scanners, and workflow/badge rollout; it does not disable the
registration-scoped safety hygiene described above or explicitly requested
one-repository operations.

The flag does not scaffold `.aidevops.json` or bypass bootstrap verification.
For a config-free canonical checkout, use the existing confirmed bootstrap form:

```bash
aidevops repos add <path> --sync-only --slug OWNER/REPO --confirm REGISTER_CANONICAL_REPOSITORY
```

Repository layout migration treats every explicit `initialized_repos[].path` as
authoritative. `aidevops repos migrate-layout plan` reports such entries as
excluded unless `--include-registered-paths` is supplied. That flag approves
only exact old-to-new paths embedded in the hashed plan. Apply atomically updates
those exact entries while preserving every unrelated field; rollback restores
the receipt-owned before-state only when no later config drift is present.

| Field | Type | Example | Description |
|-------|------|---------|-------------|
| `pulse_hours` | object or array | `{"start": 17, "end": 5}` or `[17, 5]` | Limits dispatch to window (24h local time). Overnight supported. Omit for 24/7. Array form is accepted for compatibility; object form is preferred for readability. |
| `pulse_interval` | integer | `600` | Minimum seconds between dispatch polls for this repo. Default: omit (poll every cycle). Min: 60. Useful for contributor-role repos with low activity — e.g. 600 polls every 5 cycles instead of every cycle, reducing GraphQL budget consumption ~5×. State: `~/.aidevops/logs/pulse-last-per-repo.json`. |
| `pulse_expires` | string | `"2026-05-01"` | Past this date, pulse auto-sets `pulse: false`. Useful for temporary windows. |
| `github_auth` | object | `{"pulse":{"read":{"provider":"github-app","profile":"team-agent-operator","installation_id":"987654"},"write":{"provider":"inherit"}}}` | Explicit per-consumer read/write identities. This stage supports App reads and inherited writes only. Manage with `aidevops github auth`; see [setup and migration](github-auth.md). |
| `pulse_auth` | object | Legacy flat App binding | Compatibility input only. Stop old Pulse processes and run `aidevops github auth migrate --confirm-stopped`; simultaneous old/new Pulse bindings are rejected. |
| `dependabot_alert_monitor` | bool | `true` | For `pulse: true` maintainer repos, pulse checks open GitHub Dependabot alerts and creates grouped, neutral, worker-ready remediation issues. Set `false` to opt out for repos that handle dependency alerts elsewhere. |
| `trusted_dependency_bots` | array of strings | `["acme-renovate"]` | GitHub App slugs (as in `app/<slug>` or `<slug>[bot]`) of non-Dependabot dependency bots such as Renovate. Pulse and `full-loop-helper.sh merge` re-prove exact-head Bot identity, same-repository head, and that every commit is authored by `<slug>[bot]`. Pulse routes terminal required-check failures and merge conflicts to scoped worker intake instead of skipping the PR, and both merge gates exempt verified PRs from the external linked-issue requirement while keeping the bot external and requiring current-head V2 PR maintainer crypto-approval (`sudo aidevops approve pr <N> <repo>`). Maintainer-local trust root; repository content never adds entries. Unlisted bots keep the skip, logged once per PR head (GH#39280, GH#43884). |
| `todo_sync_defer_on_active_checks` | bool | `true` | Defer Pulse TODO sync and monthly archive publication while an open PR targeting the default branch has strict up-to-date required checks queued/in progress or overlapping `TODO.md` edits (GH#43714). Resolved `.aidevops.json` → `repos.json` (env override: `AIDEVOPS_PULSE_TODO_SYNC_DEFER_ON_ACTIVE_CHECKS`). Set `false` to opt out per repo. |
| `todo_sync_defer_max_seconds` | integer | `10800` | Maximum seconds Pulse TODO sync defers before logging `status=defer_cap_exceeded` and proceeding with publication (GH#43714). `0` defers indefinitely while the condition holds. Resolved `.aidevops.json` → `repos.json` → `AIDEVOPS_PULSE_TODO_SYNC_DEFER_MAX_SECONDS` → `10800`. |
| `planning_skip_directives` | string or array of strings | `["[skip netlify]"]` | Additional host-specific deploy-skip phrases appended alongside `[skip ci] [skip render]` on direct planning-only publication commits (GH#43714). Resolved `.aidevops.json` → `repos.json` plus `AIDEVOPS_PLANNING_EXTRA_SKIP_DIRECTIVES`. Stripped from PR branch commits so required PR checks still run. |

## PR Throughput Preferences

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `pr_base_branch` | string | GitHub default branch | Branch PRs target when `full-loop-helper.sh commit-and-pr` creates them (always passed as an explicit `--base`) and when orphan recovery recreates them. Use for repos whose integration branch differs from the GitHub default branch, e.g. `"develop"`. Resolved by `shared-pr-base.sh`: dispatch env (`WORKER_PR_BASE_BRANCH`) → `.aidevops.json` → `repos.json` → GitHub default → `origin/HEAD`; never a hard-coded `main`. Aliases: `pr_target_branch`, `base_branch`; legacy `default_branch` is a last resort only. The pulse merge pass retargets or holds worker PRs whose base is neither this branch, a `pr_base_branches_allowed` entry, nor an open parent PR head (GH#39167). |
| `pr_base_branches_allowed` | array of strings | unset | Additional legitimate integration bases for worker PRs, e.g. `["data-integration"]` for a long-lived data branch beside the code base. The pulse merge-pass base guard lets worker PRs targeting a listed branch proceed through the normal merge gates without a retarget or `aidevops:pr-base-mismatch` hold comment (GH#42632). It does not change where `commit-and-pr` opens PRs. Same config chain as `pr_base_branch` (`.aidevops.json`, else `repos.json`; a single string is also accepted; invalid ref names are ignored). Read only from repo/runner config, never from PR labels or bodies. Worker PRs still held for a base mismatch are excluded from `dispatch_open_pr_threshold` counting until their head or base changes and are logged as `base_mismatch_held_excluded`. |
| `interactive_pr_auto_merge` | bool | unset → global config/default | Per-repo preference for `origin:interactive` PR merge throughput. `true` allows pulse to merge maintainer-authored interactive PRs after normal gates pass and the PR is ready/non-draft. `false` keeps this repo manual even if global config is true. PR-specific `allow-auto-merge` still opts in one PR; `hold-for-review` or draft state still blocks. |

| `dispatch_open_pr_threshold` | integer | unset → `PULSE_DISPATCH_GUARDRAIL_OPEN_PR_THRESHOLD` → `12` | Repository PR backlog guardrail. When this many open PRs are ready worker merge backlog, pulse suppresses ordinary dispatch for the repo (review/CI/conflict repair candidates stay exempt). Only non-draft PRs labelled `origin:worker`/`origin:worker-takeover` without `hold-for-review`/`needs-maintainer-review` count; interactive PRs and drafts never block dispatch. `0` disables the guardrail for this repo. PRs pulse cannot merge at their current head (permanently t2449-blocked, or held by the PR-base guard at their current head and base) are excluded. Logs report `open_prs_total`, `open_prs_counted`, `t2449_blocked_excluded` and `base_mismatch_held_excluded`. |

Global equivalent: `orchestration.interactive_pr_auto_merge` in `~/.config/aidevops/config.jsonc`. Env override for the current pulse/session: `AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE`.

### Dispatch footprint overlap

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `footprint_low_info_paths` | array of basenames | unset | Extra file basenames (case-insensitive) that never serialise dispatch when they are the only files two briefs share, e.g. `["README.md"]` for repos whose briefs append rows to a README table. Adds to the built-in list (`VERSION`, `CHANGELOG.md`, `CHANGES.md`, `HISTORY.md`, WordPress `changelog.txt`/`readme.txt`, …); a shared implementation file still blocks. Global override of the built-in list: `AIDEVOPS_FOOTPRINT_LOW_INFO_BASENAMES`. Consumed by `dispatch-dedup-footprint.sh`. Separately, when every linked open PR of an in-review blocker carries `hold-for-review` and has remained untouched past 7 days (`AIDEVOPS_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS`), low-conflict documentation basenames (`AIDEVOPS_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES`, default `README.md`) are ignored automatically while source-file overlap still blocks (GH#42971). Footprint entries containing `*` (glob patterns such as `data/log/*/*/*.jsonl` declared for uniquely named new files) never overlap, so template-generated batch issues need no per-runner setting for them. |

## Workflow Runner Configuration

| Field | Type | Example | Description |
|-------|------|---------|-------------|
| `runner` | string | `"ubicloud-standard-2"` | Runner label for managed reusable workflows (`issue-sync`, `maintainer-gate`, `review-bot-gate`, `loc-badge`). Omit to inherit the reusable workflow default (`ubuntu-latest`). Consumed by `aidevops sync-workflows --apply` — injected as `with: runner: <label>` in the caller YAML and preserved across future syncs. Self-hosted label groups must be YAML-encoded as a string: `"[self-hosted, linux, x64]"`. See `reference/reusable-workflows.md` "Runner override". |

## Contribution and FOSS Fields

| Field | Type | Description |
|-------|------|-------------|
| `contributed` | bool | External repos authored/commented on. Read-only monitoring; no merge/dispatch/TODO powers. Managed by `contribution-watch-helper.sh`. |
| `foss` | bool | FOSS contribution target. Enables `foss-contribution-helper.sh` budget enforcement. Combine with `app_type` and `foss_config`. See `reference/foss-contributions.md`. |
| `app_type` | string | FOSS repo type: `wordpress-plugin`, `php-composer`, `node`, `python`, `go`, `macos-app`, `browser-extension`, `cli-tool`, `electron`, `cloudron-package`, `generic` |
| `foss_config` | object | Per-repo FOSS controls (see below) |

### `cloudron_package` object fields

When `CloudronManifest.json` exists, `aidevops init` safely defaults
`app_type` to `cloudron-package` and adds lifecycle metadata without replacing
explicit values. Package slugs and paths remain local to `repos.json`.

| Key | Default | Description |
|-----|---------|-------------|
| `manifest` | `CloudronManifest.json` | Manifest path relative to the registered repository root. Absolute paths and `..` are rejected by monitors. |
| `release_workflow` | `.github/workflows/cloudron-package-release.yml` | Thin tag-triggered caller scaffolded by `aidevops init`; existing files are never overwritten. |
| `upstream_slug` | unset | Upstream GitHub `owner/repo` used for stable-release comparison. Monitoring stays disabled until this is explicitly configured. |
| `upstream_source` | `releases` | `releases` reads GitHub releases and excludes drafts/prereleases; `tags` reads paginated GitHub tags (for upstreams without releases); `commits` follows a branch head for upstreams that publish neither (see `upstream_branch`). Other values fail closed. |
| `upstream_branch` | upstream default branch | Only with `upstream_source: "commits"`. Branch whose head commit is compared with the manifest `upstreamVersion`, which must be a hex commit SHA prefix of at least 7 characters (otherwise the monitor fails closed). A head that does not start with that prefix files one finding fingerprinted by the head SHA, with the head date and first message line. |
| `upstream_tag_prefixes` | `["v", ""]` | Non-empty array of tag-stream prefixes. Each value must be a string; ASCII control characters are rejected, while the empty string allows bare semantic tags. Only tags whose configured prefix leaves a semantic version are candidates. |
| `upstream_image` | unset | Optional release-parent source gate: `{ "repository": "ghcr.io/owner/image", "signer_workflow": "owner/repo/.github/workflows/docker.yml", "qualification_annotation": "index.annotation.key", "eligibility_predicate_type": "https://example.org/attestations/deployment-eligibility/v1" }`. Requires an exact `sha-<first seven parent-SHA>` tag, a linux/amd64 + linux/arm64 OCI index with parent revision and success annotation, and matching upstream keyless SLSA provenance. The optional eligibility predicate requires an additional signed positive source/build/qualification claim. Use only when the upstream's release tag is a one-parent release-only commit and its Docker workflow publishes qualified images at the parent commit. |
| `secondary_upstreams` | unset | Optional array of independently versioned secondary images the package pins in its Dockerfile, each `{ "upstream_slug": "owner/repo", "image": "docker.io/owner/image", "upstream_tag_prefixes": ["v", ""], "upstream_source": "releases", "dockerfile": "Dockerfile" }` (`image` is `docker.io/…` or `ghcr.io/…`; the last three keys are optional). When a newer stable release exists and the registry resolves its image tag to a digest, the monitor files a `secondary-upstream-<owner>/<repo>-<version>` finding. Pair with a signed `secondary_images` standing policy (see `tools/deployment/cloudron-app-publishing-skill.md`). |
| `monitor_upstream` | `true` when `upstream_slug` is set; otherwise `false` | Include the package in the daily upstream-release routine. |
| `monitor_compatibility` | `true` | Include the package in the weekly manifest and pinned-base audit. |

```json
{
  "app_type": "cloudron-package",
  "cloudron_package": {
    "manifest": "CloudronManifest.json",
    "upstream_slug": "exampleorg/example-upstream",
    "upstream_tag_prefixes": ["v", ""],
    "monitor_upstream": true,
    "monitor_compatibility": true
  }
}
```

Use a package-specific stream when one upstream repository publishes releases
for multiple products. For example, this accepts `desktop-v0.5.3` while
rejecting unrelated `v...` tags:

```json
{
  "cloudron_package": {
    "upstream_slug": "exampleorg/multi-product-upstream",
    "upstream_tag_prefixes": ["desktop-v"],
    "monitor_upstream": true
  }
}
```

The upstream monitor paginates all GitHub releases by default, excludes drafts and
prereleases, and chooses the numerically highest stable semantic version from
the configured streams. Invalid prefix configuration or no matching stable tag
fails closed with a diagnostic rather than falling back to another stream.
With `upstream_source: "tags"`, it instead paginates GitHub tags and applies
the same prefix and stable-semver selection without release-only draft/prerelease flags.
With `upstream_image` configured, the monitor waits without filing a worker
issue when the exact release-parent image or required attestations are unavailable. A
newer passing `main` image never stands in for that release's parent. When
qualified proof appears, a previously blocked, unclaimed auto-dispatch issue
may receive one signed retry for its exact source proof; permission holds are
never retried. The setting is local to registered `repos.json` and does not
publish, deploy, or relax the package's own release preflight.

The monitors file deduplicated findings only in the package repository and only
with `ADMIN` or `MAINTAIN` authority. They never build, tag, publish, deploy, or
mutate package source. See `tools/deployment/cloudron-app-packaging.md`.

### `foss_config` object fields

| Key | Default | Description |
|-----|---------|-------------|
| `max_prs_per_week` | 2 | Weekly PR budget |
| `token_budget_per_issue` | 10000 | Enforced by `foss-contribution-helper.sh check` |
| `blocklist` | false | Maintainer opt-out flag |
| `disclosure` | true | AI note in PRs |
| `labels_filter` | `["help wanted", "good first issue", "bug"]` | Issue labels to target |

## Review Gate Configuration

`review_gate` — per-repo review add-on configuration (t2123, GH#19173; extended in t2139, GH#19251). Required project CI controls merge readiness by default; add-on completion becomes blocking only through explicit strict configuration.

```json
{
  "rate_limit_behavior": "pass",
  "completion_behavior": "fast",
  "min_edit_lag_seconds": 30,
  "advisory_check_contexts": ["CodeRabbit"],
  "tools": {
    "coderabbitai": {
      "rate_limit_behavior": "wait",
      "min_edit_lag_seconds": 90
    }
  }
}
```

| Field | Default | Description |
|-------|---------|-------------|
| `rate_limit_behavior` | `"pass"` | `"pass"` exits 0 for bot rate limits and trusted internal API exhaustion, delegating late feedback to the post-merge scanner; `"wait"` blocks when evidence cannot be evaluated. External/unknown authors always block. |
| `completion_behavior` | `"fast"` | `"fast"` is the permanent advisory default: absent, pending, unavailable, or late add-on review does not delay a merge after required CI passes. `"strict"` explicitly opts into review-before-merge and terminal completion evidence. |
| `min_edit_lag_seconds` | 30 | Seconds a bot comment must be "settled" before it counts. Defeats CodeRabbit's two-phase placeholder (stub at ~14s, final edit at ~90-120s). |
| `advisory_check_contexts` | `[]` | Exact non-required review-provider check names that may be advisory only when typed live evidence permits the outcome for the current PR head and review threads are resolved. Required, maintainer-gate, unknown, malformed-evidence, and external rate-limit failures always block. |
| `tools` | — | Per-tool overrides keyed by active bot login (`coderabbitai`, `augment-code`, `augmentcode`, `copilot`). The retired `gemini-code-assist` key is ignored by gate policy and accepted by the CLI only with `unset` for cleanup. |

Resolution order (per field independently): per-tool > per-repo > env var (`REVIEW_GATE_RATE_LIMIT_BEHAVIOR`, `REVIEW_GATE_COMPLETION_BEHAVIOR`, or `REVIEW_BOT_MIN_EDIT_LAG_SECONDS`) > hard default.

The reusable workflow exposes matching `rate_limit_behavior` and `completion_behavior` inputs for CI callers. Their defaults are `pass` and `fast`. The canonical caller maps the repository Actions variable `AIDEVOPS_REVIEW_GATE_COMPLETION_BEHAVIOR` to the completion input and falls back to `fast` when unset. `fast` never waits for add-on completion on trusted maintainer-controlled PRs; late findings are swept into follow-up issues. Set both the local `review_gate.completion_behavior` and the CI variable to `strict` only when a repository explicitly accepts the added delay of review-before-merge. External/unknown authors follow the same advisory default (GH#36931); their merge authority is exact-head maintainer crypto approval (GH#17671). Per-tool `wait`/`strict` overrides remain fail-closed when provider identity cannot be evaluated.

CLI: `aidevops review-gate --help` — configure rate-limit/completion policy and add or remove exact advisory check contexts without hand-editing JSON.

### Human-gate check contexts

`human_gate_check_contexts` (repo entry, default `[]`, GH#41491) lists exact non-required check names whose failure only means "awaiting a human label or approval", for example a workflow that fails until the owner applies a `<owner>-approved` label.

```json
{ "slug": "owner/repo", "human_gate_check_contexts": ["owner-approved"] }
```

A terminal failure of a listed check keeps the pulse merge blocked, but the pre-merge snapshot exports no CI-repair evidence: no CI-repair session or durable fallback runs, so the PR stays open until the human acts. Listed checks are classified before advisory rules and are never ignored. Required checks keep their normal handling. A malformed value (not an array of non-empty strings) fails the snapshot closed.

## Knowledge Plane

| Field | Type | Values | Description |
|-------|------|--------|-------------|
| `knowledge` | string | `"off"` (default), `"repo"`, `"personal"` | Controls knowledge plane provisioning. `"off"`: no plane (backwards-compatible default). `"repo"`: provisions `_knowledge/` inside the repo. `"personal"`: provisions at `~/.aidevops/.agent-workspace/knowledge/`. |

CLI: `aidevops knowledge init [repo|personal|off]` — sets field and provisions directories.
See `.agents/aidevops/knowledge-plane.md` for the full directory contract, meta.json schema, and 30MB threshold rationale.

## Cases Plane

| Field | Type | Values | Description |
|-------|------|--------|-------------|
| `cases` | string | `"off"` (default), `"repo"`, `"personal"` | Controls cases plane provisioning. `"off"`: no plane (backwards-compatible default). `"repo"`: provisions `_cases/` inside the repo. `"personal"`: provisions at `~/.aidevops/.agent-workspace/cases/`. |

CLI: `aidevops case init [<repo-path>]` — sets `cases: "repo"` and provisions directories.
See `.agents/aidevops/cases-plane.md` for the full directory contract, dossier.toon schema, and timeline format.

## Platform Integration

| Field | Values | Description |
|-------|--------|-------------|
| `platform` | `"shopify"` | Platform-specific MCP server integration. `"shopify"` enables `shopify-dev-mcp` (schema-aware GraphQL, Liquid validation, Admin API). Requires Shopify CLI 3.93.0+. Config: `configs/mcp-templates/shopify-dev-mcp-config.json.txt`. |

## Buzz Desktop Cross-Repo Routing

Top-level key `buzz` and per-repo fields in `~/.config/aidevops/repos.json` (never `.aidevops.json`) control opt-in Buzz Desktop cross-repo turn routing (GH#42097, GH#42170):

| Field | Scope | Type | Description |
|-------|-------|------|-------------|
| `buzz.cross_repo_default` | Top-level | bool | Opt-in registry default (`false` when absent or non-boolean). When `true`, allows cross-repo routing for entries with `role: "maintainer"`, `maintenance != false`, `local_only != true`, and `contributed != true` unless overridden per repo. |
| `buzz_cross_repo` | Repo entry | bool | Explicit per-repo override. `true` enables routing (even when default is off or repo is non-maintainer); `false` always refuses routing and beats `buzz.cross_repo_default: true`. |
| `buzz_name_routing` | Repo entry | bool | Default `true`. Set `false` to opt out of bare-name routing in Buzz owner messages while keeping explicit `repo:<owner/repo>` and `buzz_channels` routing enabled (GH#42242). |
| `buzz_channels` | Repo entry | string[] | Optional Buzz channel IDs mapped directly to this repository when cross-repo routing is effectively enabled. |

CLI: `aidevops repos buzz-cross-repo <default|slug|path|--all> <on|off|unset>` — updates `repos.json` atomically under the registry lock (`--all on` applies only to maintained repositories).
