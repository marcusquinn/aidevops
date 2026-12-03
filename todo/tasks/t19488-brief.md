<!-- aidevops:brief-schema=v2 -->
# t19488: security-audit: import getsentry gha-security-review skill (Apache-2.0) and wire it into /security-audit

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `security scanner pipeline skills trailofbits sentry gitleaks osv trivy zizmor` → 0 hits — no relevant lessons
- [x] Discovery pass: 0 commits / 0 merged PRs / 0 open PRs touch target files in last 48h (`prework-discovery-helper.sh`)
- [x] File refs verified: 6 refs checked, all present at HEAD (`add-skill.md` staging section, `add-skill-helper-import.sh:560-567`, `skill-sources.json`, `security-audit.md` §2.11/§3)
- [x] Tier: `tier:standard` — licence and placement decided below; worker runs the reviewed import flow
- [x] Seeded draft PR decision recorded: skipped — import must run through the staged add-skill flow

## Origin

- **Created:** 2026-12-03
- **Session:** opencode:ses_dc4e0d226ffeGTLf2JlgUuSnMs
- **Created by:** ai-interactive
- **Conversation context:** The user's reference pipeline uses getsentry `security-review` in its hunt steps and `gha-security-review` for CI/secrets/config. A licence check during briefing found the two differ:
  - `gha-security-review` is covered only by the repository's Apache-2.0 licence, so it can be imported into this MIT repo.
  - `skills/security-review/LICENSE` states its reference material derives from the OWASP Cheat Sheet Series under **CC BY-SA 4.0**. Like trailofbits/skills, it must not be vendored into aidevops; the user installs such skills locally instead.

## What

1. `gha-security-review` from getsentry/skills, imported at a pinned commit through the reviewed `/add-skill` staging flow:
   - target: `.agents/tools/security/sentry-gha-security-review-skill.md`;
   - its `references/` in the companion dir `.agents/tools/security/sentry-gha-security-review-skill/`;
   - the Apache-2.0 licence text and attribution retained;
   - a registry entry in `.agents/configs/skill-sources.json`.
2. A short optional-skills subsection in the `/security-audit` methodology:
   - use the imported skill for GitHub Actions review (category 2.4);
   - if the user has locally installed third-party skills (`security-review`, trailofbits `audit-context-building`, `fp-check`, `variant-analysis`, `insecure-defaults`), the agent may load them;
   - never require them, and fall back to the built-in methodology when absent.

## Why

- Category 2.4 (`security-audit.md:95-103`) is four `rg` patterns.
- `gha-security-review` adds exploitation-focused checks (pwn-request, expression injection, credential escalation, comment-triggered commands, AI prompt injection via CI, runner infrastructure, supply chain) with PoC scenarios.
- Naming the optional local skills lets users who installed them (as this user did) get them used consistently, without licence-incompatible vendoring.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No: the content review of imported files is part of the task.
- [x] **Targets and reference pattern verified?**
- [x] **No semantic or design decision remains?** Licence handling, names and placement are decided below.
- [x] **Bounded, reversible, low-consequence impact?**
- [x] **No stateful coordination to invent?**
- [x] **Focused verification and rollback are explicit?**
- [x] **No dispatch-path risk override?**

**Selected tier:** `tier:standard`

**Tier rationale:** an established import workflow with decided licence and placement. The remaining work is a review of upstream content.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/tools/build-agent/add-skill.md` "Staging and Promotion" (`:83-89`). It is the mandatory import procedure.
- **Load only if:** `.agents/scripts/add-skill-helper-import.sh:520-570` when companion files are missing after the helper run.
- **Why:** the helper copies only `scripts/`, `references/` and `assets/` (`add-skill-helper-import.sh:562`). Everything else must be copied by hand in staging.
- **Stop when:** staged files are reviewed, licence files are present and the registry entry is valid JSON.

### Files to Modify

- `NEW: .agents/tools/security/sentry-gha-security-review-skill.md`: the converted `skills/gha-security-review/SKILL.md` from getsentry/skills, pinned at commit `a582c51ee29d0f35e6ac321340796f77d43da733` (HEAD on 2026-12-03; a newer commit is fine if recorded). Header:
  - `<!-- SPDX-License-Identifier: Apache-2.0 -->`
  - `<!-- SPDX-FileCopyrightText: 2025 Functional Software, Inc. dba Sentry -->`
  - one line stating the source URL, the commit and "modified: frontmatter converted for aidevops".

  Do NOT use the MIT header: this file is not Marcus Quinn's work.
- `NEW: .agents/tools/security/sentry-gha-security-review-skill/references/*.md`: the 9 upstream reference files:
  - `ai-prompt-injection-via-ci.md`, `comment-triggered-commands.md`, `credential-escalation.md`;
  - `expression-injection.md`, `permissions-and-secrets.md`, `pwn-request.md`;
  - `real-world-attacks.md`, `runner-infrastructure.md`, `supply-chain.md`.
- `NEW: .agents/tools/security/sentry-gha-security-review-skill/LICENSE`: the full Apache-2.0 text from the getsentry/skills root `LICENSE`.
- `EDIT: .agents/configs/skill-sources.json`: add an entry with:
  - `name: "sentry-gha-security-review"`, `upstream_url: "https://github.com/getsentry/skills"`, `upstream_commit`;
  - `local_path: ".agents/tools/security/sentry-gha-security-review-skill.md"`, `format_detected: "skill-md-nested"`, `merge_strategy: "added"`;
  - `notes` with the licence (Apache-2.0), per-file review verdicts, and "security-review intentionally not imported: CC BY-SA 4.0 (OWASP-derived)".

  Model on the `cloudron-app-packaging` entry.
- `EDIT: .agents/tools/code-review/security-audit.md`: insert a new `## 2a. Optional Skill-Assisted Review` section between the end of §2.11 (`:156-162`) and `## 3.` (`:164`), at most 12 lines:
  - 2.4 → load `tools/security/sentry-gha-security-review-skill.md`;
  - list the optional locally installed skills and their roles: context building before the hunt, `fp-check` alongside the existing Independent Verification, `variant-analysis` after a confirmed finding, `insecure-defaults` and `security-review` checklists during the hunt;
  - "use only if present in the runtime's skill list; never fetch or vendor them; findings still follow §4".

  Do not edit §2.4 itself: t19486 edits it.

### Complete Write Surface

- **Callers/readers:**
  - `setup.sh` `create_skill_symlinks` (`.agents/scripts/setup/modules/plugins.sh:396-488`) reads `skill-sources.json` and symlinks each entry into `~/.claude/skills/<name>/SKILL.md`, `~/.codex/skills` and `~/.config/amp/tools`.
  - `/add-skill check-updates` reads the entry.
  - The methodology doc reads the new section.
- **Writers/mutation paths:** the staged `add-skill-helper.sh add` run (in an isolated `AIDEVOPS_AGENTS_DIR`), then manual promotion. No runtime code writes these files.
- **Existing verification/tests:**
  - `security-helper.sh skill-scan sentry-gha-security-review` (Cisco Skill Scanner) and `prompt-guard-helper.sh scan-file` on each imported file.
  - `test-setup-skill-symlink-dedup.sh` covers symlink behaviour and needs no change.
- **Schemas/config:** `.agents/configs/skill-sources.json` (one new array entry).
- **Generated/deployed mirrors:** setup deploys the files and symlinks the skill name. Check the name `sentry-gha-security-review` for collisions: `jq -r '.skills[].name' .agents/configs/skill-sources.json | rg -x 'sentry-gha-security-review'` must be empty before adding.
- **Migrations/backfills:** N/A. `jq -r '.skills[].name' .agents/configs/skill-sources.json` has no `sentry-*` or `gha-security-review` entry at HEAD, so there is no prior import to migrate. Existing installs pick up the new skill on the next `setup.sh` run via `create_skill_symlinks`, with no backfill step.
- **Cleanup/rollback paths:** `add-skill-helper.sh remove sentry-gha-security-review` removes the target, the companion dir and the registry entry. Reverting the PR has the same effect.

### Implementation Steps

1. Follow add-skill "Staging and Promotion" with `getsentry/skills/skills/gha-security-review` at the pinned commit, in a staging dir under `~/.aidevops/.agent-workspace/tmp/`.
2. In staging, check whether the helper missed anything outside `scripts/`/`references/`/`assets/`. At the pinned commit only `SKILL.md` and `references/` exist. Copy the repo-root `LICENSE` into the companion dir by hand.
3. Review every file:
   - run `prompt-guard-helper.sh scan-file` on each `.md`;
   - run `skill-scanner scan <staged dir>`;
   - read the content for instructions that conflict with aidevops rules (for example running untrusted workflow code, or posting to GitHub). Adapt or reject per file, and record verdicts in `notes`.
4. Set the SPDX header described above and keep the upstream body text unmodified except for path fixes.
5. Promote, add the registry entry, then add the §2a section to `security-audit.md`.
6. Run the verification block.

### Hazards and Compatibility

- **Concurrency/atomicity:** promotion is a file copy plus one JSON array append. Validate the JSON with `jq` after the edit so a malformed registry cannot break `setup.sh` symlinking for every skill.
- **Migration/rollback:** none. The remove command or a PR revert restores the prior state.
- **Mixed-version/backward compatibility:** `/security-audit` keeps working unchanged when the skill is absent (older deploys); §2a is explicitly optional.
- **Idempotency/retry:** re-running the staged import into a fresh staging dir is safe. Promotion must not duplicate the registry entry; check by name first.
- **Partial failure/recovery:**
  - If review rejects the whole skill, do not promote. Record the evidence in the PR and close the task with that verdict.
  - If individual references are rejected, drop them and list them in `notes`.
- **Licensing:**
  - Apache-2.0 §4 requires the licence text, retained attribution and a modification notice. All three are covered above.
  - The URL allowlist workflow is informational for collaborators and may flag new hostnames in the imported text.

### Verification Before Dispatch

```bash
jq -e '.skills[] | select(.name=="sentry-gha-security-review") | .upstream_commit | test("^[0-9a-f]{40}$")' .agents/configs/skill-sources.json
test -f .agents/tools/security/sentry-gha-security-review-skill/LICENSE && rg -q 'Apache License' .agents/tools/security/sentry-gha-security-review-skill/LICENSE
rg -q 'SPDX-License-Identifier: Apache-2.0' .agents/tools/security/sentry-gha-security-review-skill.md
.agents/scripts/security-helper.sh skill-scan sentry-gha-security-review
~/.aidevops/agents/scripts/prompt-guard-helper.sh scan-file .agents/tools/security/sentry-gha-security-review-skill.md
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:**
  - `jq` proves a valid, pinned registry entry.
  - The `test`/`rg` pair proves the licence text and SPDX attribution.
  - `skill-scan` and `prompt-guard` prove the security review ran.
  - The linters cover the Markdown and JSON edits.
- **Broad verification trigger:** Not required. One registry entry plus new docs.

### Files Scope

- `.agents/tools/security/sentry-gha-security-review-skill.md`
- `.agents/tools/security/sentry-gha-security-review-skill/LICENSE`
- `.agents/tools/security/sentry-gha-security-review-skill/references/ai-prompt-injection-via-ci.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/comment-triggered-commands.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/credential-escalation.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/expression-injection.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/permissions-and-secrets.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/pwn-request.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/real-world-attacks.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/runner-infrastructure.md`
- `.agents/tools/security/sentry-gha-security-review-skill/references/supply-chain.md`
- `.agents/configs/skill-sources.json`
- `.agents/tools/code-review/security-audit.md`

## Acceptance Criteria

- [ ] The imported skill and its references are present with the Apache-2.0 licence text, Sentry attribution and a pinned commit in `skill-sources.json`. Skill scan and prompt-guard are clean or reviewed.

  ```yaml
  verify:
    method: bash
    run: "jq -e '.skills[] | select(.name==\"sentry-gha-security-review\")' .agents/configs/skill-sources.json"
  ```

- [ ] Negative: no CC BY-SA content is vendored. getsentry `security-review` and no trailofbits/skills files appear anywhere in `.agents/`.

  ```yaml
  verify:
    method: codebase
    pattern: "OWASP Cheat Sheet Series|trail-of-bits-mark|creativecommons.org/licenses/by-sa"
    path: ".agents/tools/security"
    expect: absent
  ```

- [ ] `security-audit.md` has the optional §2a section, which states the skills are used only when present and that findings still follow §4. §2.4 and §4 are untouched by this PR.
- [ ] Changed-file linters are clean.

## Context & Decisions

- getsentry `security-review` is excluded: its `LICENSE` states CC BY-SA 4.0 (OWASP-derived), the same share-alike issue as trailofbits/skills. Users install such skills locally, outside the repo. The user did this for trailofbits on 2026-12-03 (Claude Code marketplace plus `~/.config/opencode/skills/`).
- The `sentry-` prefix avoids confusion with the aidevops `/security-review` command and its generated `aidevops-security-review` skill.
- Non-goal: changing `.agents/tools/security/security-review.md`.

## Relevant Files

- `.agents/tools/build-agent/add-skill.md:83-89`: staging and promotion procedure
- `.agents/scripts/add-skill-helper-import.sh:560-567`: which companion dirs the helper copies
- `.agents/configs/skill-sources.json`: `cloudron-app-packaging` entry as the model
- `.agents/tools/code-review/security-audit.md:95-103,156-164`: category 2.4, end of §2.11, start of §3
- `.agents/scripts/setup/modules/plugins.sh:396-488`: how registry entries become runtime skills

## Dependencies

- **Blocked by:** none
- **Blocks:** none
- **External:** GitHub read access to getsentry/skills

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 20m | add-skill staging, upstream files |
| Implementation | 1h | staged import, review, licence, registry, §2a |
| Verification | 20m | skill-scan, prompt-guard, jq, linters |
| **Total** | **~1h40m** | |
