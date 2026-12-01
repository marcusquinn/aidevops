---
description: Hostinger fleet inventory, drift, provisioning and WordPress detection
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Hostinger: Fleet and WordPress Detection

Chapter of `hostinger.md` (parent index). Section headings are unchanged.

### Detect copied or restored WordPress sites

hPanel can report `website_type: other` and omit WordPress tools/WP Admin until a detection scan runs. `hostinger-helper.sh wordpress-detect example.com` resolves the account from the exact website, queues the non-destructive, idempotent `POST /api/hosting/v1/accounts/{username}/wordpress/installations/detect`, then polls `GET /api/hosting/v1/wordpress/installations` filtered by account/domain. This scans the **whole account**, not only that domain; it does not install, import or overwrite WordPress. Stdout contains only matching `id`, `domain`, `is_valid` metadata (the API's `valid` field is normalised to `is_valid`). An existing installation may return immediately; that is not proof the new scan finished. Polling stops after 12 checks spaced 5 seconds apart, with each request limited to 10 seconds; timeout/API errors exit nonzero. If absent, inspect hPanel or query again with `api`; never reinstall as a fallback.

### Fleet inventory and drift

`hostinger-helper.sh fleet` is read-only except for explicitly applied provisioning and layout moves: it never changes hosting. It writes private (0600) JSON to `~/.aidevops/.agent-workspace/work/hostinger-fleet/`, and the API token is injected from the secret store automatically.

```bash
hostinger-helper.sh fleet inventory --discover-networks --ssh <account-alias>
hostinger-helper.sh fleet drift --owner <org> --owner-exception <domain>=<personal-login> \
  --site-repo <review-host>=<production-domain>
hostinger-helper.sh fleet plan  --owner <org>   # content-hashed plan for onboarding
hostinger-helper.sh fleet ready [--worker-evidence] [--fail-on-not-ready]
hostinger-helper.sh fleet provision [--site <domain>]   # read-only preview of the saved plan
hostinger-helper.sh fleet provision --apply --plan-sha256 <hash>
hostinger-helper.sh fleet move --site <domain>          # read-only preview of a layout move
hostinger-helper.sh fleet move --site <domain> --apply --confirm <fleet-plan-hash>
hostinger-helper.sh fleet privacy-sync        # offline sync from the saved inventory
```

- **Inventory** fetches every page of `GET /api/hosting/v1/websites` and refuses a partial result. Sites that share an account document root form one codebase: the primary holds the shared code, and the other sites are `network-member` (WordPress) or `alias`.
- **`--discover-networks`** runs a fixed, read-only SSH probe (`wp core is-installed --network`, `wp site list`) on every `domains/*/public_html` root. It adds multisite blogs that have no panel entry. The panel's `website_type` is not reliable: a live multisite network was reported as `other`. Use `--network-map FILE` (blog → primary JSON) when SSH is unavailable.
- **Plan and drift** compare each site, using `<owner>/<domain>` repository names, against `repos.json` and the owner layout in `reference/repo-organization.md`. Results: `ok`, `ok-exception`, `new`, `unregistered-clone`, `missing-clone`, `misplaced`, `transferred`, `owner-mismatch`, `collision`, `ambiguous` and `not-in-hosting`. `drift --fail-on-drift` exits 3 when there is drift.
- **Fleet config** (optional) lives in `~/.config/aidevops/hosting-fleet.json`. It must be a regular 0600 file. It stores `owner`, `owner_exceptions` (`{domain: owner}`), `site_repos` (`{hosted-domain: repo}`) and `ignore` (`[domain]`); command-line flags add to it, and `--owner` overrides it. Use `--site-repo HOST=REPO` when a hosted site is served by a repository with a different name, for example a pre-launch review subdomain whose future production domain names the repository. Several hosts may share one mapped repository, and their clean state is `ok-exception`.
- **Privacy sync** runs automatically after inventory (including offline `--api-response` and custom `--output` inventories). Run `fleet privacy-sync [--inventory FILE] [--config FILE]` to protect an existing inventory without API access. It adds `client:` entries for fleet domains and configured site-repo names, plus `repo:owner/name` entries when the config supplies an owner, to `~/.aidevops/configs/privacy-guard-private-entities.txt` (0600). Configured `ignore` and `owner_exceptions` domains and their mapped repository names are excluded. Missing config still protects inventory domains; it only omits repo slugs. Existing manual entries and comments are preserved, colon/tab entries are deduplicated, concurrent syncs are serialized, and output contains counts only. Sync is additive: exclusions do not remove previously recorded or manual entries. Invalid config or an unsafe destination fails the command rather than silently skipping protection.
- **Readiness** (`fleet ready`, same options as `plan`) checks each plan repository once, even when several hosts share it. Problems block readiness: a non-clean plan state; a remote that is missing, public, archived, under another owner or lacks push permission; a missing remote or local `origin/<default>` ref; a missing clone or wrong `origin`; an invalid project config or a required feature (`planning`, `git_workflow`, `code_quality`) explicitly `false`; and Pulse off or maintenance `false`. Warnings do not block: no admin permission, a stale local default ref, no `origin/HEAD`, registry feature labels that are not effective, and a missing local `.aidevops.json`. Native gates then use defaults, so a missing config is not an opt-out; `aidevops project-config restore <slug>` previews the repair. `all_ready` is true only when every repository is ready and `gh` is authenticated. The result is *configured* readiness, and `--worker-evidence` adds each repository's latest merged `origin:worker` PR as separate evidence. The receipt is written to `readiness.json`. `--fail-on-not-ready` exits 4.
- **Provisioning** (`fleet provision`) reads the saved `plan.json` and acts only on `new` (remote, clone, init, deliver), `unregistered-clone` (init, deliver) and `missing-clone` (clone) repositories. Without `--apply` it is a read-only preview and writes nothing. `--apply` is account mutation and needs operator authority for each run: it requires the exact `--plan-sha256` you reviewed, and it refuses a plan older than 24 hours or one that the current fleet config contradicts (owner, ignore, site repos or owner exceptions changed). Each step re-reads live state, so a repeat run resumes and adopts finished work. **Remote** adopts an existing private repository under the expected owner, refuses a public or foreign one, and otherwise runs `gh repo create <owner>/<repo> --private --add-readme` in the workspace. **Clone** runs `gh repo clone` and refuses a destination with a different `origin`. **Init** runs native `aidevops init planning,git-workflow,code-quality`, which commits in a linked `chore/aidevops-init` worktree and registers the canonical path; init refuses a slug registered elsewhere. **Deliver** pushes that branch and opens an issue and linked PR through `gh-write-helper.sh`, then reports `pending`. It never merges: merge with `full-loop-helper.sh merge`, then re-run to record `complete`. A closed, unmerged init PR is a failure that needs a decision. Steps stop at the first failure or pending PR, the result is per repository (`complete`, `pending`, `planned`, `failed`) and never summarised as success, and `--apply` appends each step to `provision-<plan-hash>.jsonl` (0600). Any failure exits 5. Then run `fleet ready`.
- **Layout moves** (`fleet move`) repair `misplaced` and `transferred` sites. For a transfer or rename, configure the owner exception and site-repo override first; drift verifies both GitHub names resolve to the same repository ID. Readiness reports `remote-transferred` and a repair hint when the registered name redirects. Every site must be named with `--site`. The preview is read-only and prints each move, the current maintenance/Pulse flags and the fleet plan hash. `--apply --confirm <hash>` needs fresh operator authority each time. It recomputes the plan and refuses a different hash. It records each repository's flags in an owner-private snapshot (`move-automation-*.json`) and pauses each one with `aidevops repos maintenance off`. For transfers it then invokes the audited `canonical-recovery-helper.sh follow-transfer` to verify identity and update origin and registration. Next it writes a scoped native `migrate-layout plan --source ... --include-registered-paths` and refuses it unless its moves match exactly. Planning happens after the pause because the native plan records `repos.json` as a consumer before-state. Native `migrate-layout apply` streams progress, with no wrapper timeout, and both flags are restored under the current slug with `maintenance on` and then `aidevops repos pulse on`, since `maintenance on` leaves Pulse off. The flags are read back as proof. A refusal or failure before anything moved restores automation and exits 6. A partial move stays paused: finish it with the printed native resume command, then run `fleet move --restore <snapshot>`, which refuses unless every move or none happened. A new apply is refused while an unfinished snapshot covers the same repositories, so paused flags are never recorded as the originals.
- **Repairs** are separate, explicitly authorised steps.
