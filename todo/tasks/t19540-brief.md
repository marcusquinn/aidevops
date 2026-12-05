---
mode: subagent
---

<!-- aidevops:brief-schema=v2 -->

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
# t19540: PQC Phase 2 batch 1: keyed-hash credential comparison and PQ-hybrid SSH KEX guidance

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `hold-for-review issues triage aidevops` → 0 hits — no relevant lessons
- [x] Discovery pass: 0 commits / 0 merged PRs / 0 open PRs touch target files in last 48h (`git log --since=48.hours origin/main -- <files>`; `gh pr list --search`)
- [x] File refs verified: 2 refs checked, all present at `origin/main` `633de0cfdc` (`premium-plugin-updates.md:44`, `security.md:52-60`)
- [x] Tier: `tier:simple` — exact oldString/newString supplied, documentation-only, no file in `.agents/configs/self-hosting-files.conf`
- [x] Seeded draft PR decision recorded: skipped — two exact doc edits; a seed adds nothing

## Origin

- **Created:** 2026-12-05
- **Session:** opencode:interactive-2026-12-05
- **Created by:** ai-interactive (operator alex-solovyev present)
- **Parent task:** t19490 / GH#41228 (PQC audit Phase 2, held tracker)
- **Blocked by:** none
- **Conversation context:** The operator reviewed the held PQC Phase 2 tracker and authorized only items A and B (documentation) for worker dispatch. Item C (local TLS defaults) is deferred to a later interactive session; item D (WordPress `.sha1` check) stays in the held tracker.

## What

Two documentation corrections, nothing else:

1. **A.** `.agents/tools/wordpress/premium-plugin-updates.md` stops recommending a truncated unsalted MD5 fingerprint (`substr(md5($key), 0, 8)`) for comparing licence keys across sites, and instead documents a keyed HMAC-SHA-256 comparison with a throwaway secret.
2. **B.** `.agents/aidevops/security.md` "SSH Hardening" client config puts a hybrid post-quantum key exchange first, in a form that still parses on OpenSSH 8.5–9.8 clients, and explains when to use `mlkem768x25519-sha256`.

## Why

PQC audit #41209, Phase 2 (#41228): strengthen present-day security without weakening verification or breaking compatibility.

- A short unsalted MD5 prefix of a licence key is a guessable fingerprint that leaks key material to anyone who sees the output; HMAC with a per-comparison secret reveals only equality.
- The current `KexAlgorithms curve25519-sha256@libssh.org,diffie-hellman-group16-sha512` pin **removes** the PQ-hybrid exchanges that modern OpenSSH would otherwise negotiate (Git over SSH to GitHub already negotiates `sntrup761x25519-sha512`, per the Phase 1 result on #41209). Following the doc today downgrades users.

## Tier

### Tier checklist (verify before assigning)

- [x] **Exact execution contract supplied?** Both edits have complete oldString/newString below.
- [x] **Targets and reference pattern verified?** Line content checked at `origin/main` `633de0cfdc`.
- [x] **No semantic or design decision remains?** Algorithm order and version guidance decided by the operator session, verified with `ssh -G` on OpenSSH 9.6.
- [x] **Bounded, reversible, low-consequence impact?** Documentation only; revert = revert the commit.
- [x] **No stateful coordination to invent?** Two independent text edits.
- [x] **Focused verification and rollback are explicit?** See Verification Before Dispatch.
- [x] **No dispatch-path risk override?** Neither file is listed in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** verbatim documentation replacements with mechanical verification (`ssh -G` parse of the documented block, pattern checks) and trivial rollback; the paragraph insertion after the code block is an instruction rather than an oldString/newString pair, so issue sync classified it as tier:standard.

## PR Conventions

Leaf task: the PR body uses a closing keyword for this task's own issue only. For the held tracker #41228 use `For #41228` — it must stay open (items C and D remain there).

## How (Approach)

### Files to Modify

- `EDIT: .agents/tools/wordpress/premium-plugin-updates.md:44` — replace the MD5 fingerprint advice with keyed HMAC-SHA-256 comparison.
- `EDIT: .agents/aidevops/security.md:50-60` — PQ-hybrid-first `KexAlgorithms` with version guidance.

### Complete Write Surface

- **Callers/readers:** documentation read by agents; `rg -n "md5\(" .agents --glob '*.md'` finds only this line plus `.agents/services/email/ses.md:299` (FluentSMTP's own external identifier format — out of scope, Phase 5). `rg -n "KexAlgorithms" .agents` finds only `security.md:55`.
- **Writers/mutation paths:** N/A — static Markdown; no script generates or rewrites these files (searched `rg -n "premium-plugin-updates|aidevops/security.md" .agents/scripts` → no writers).
- **Existing verification/tests:** no tests encode this text; markdown lint via `.agents/scripts/linters-local.sh` covers both files.
- **Schemas/config:** none affected. Searched `rg -n "KexAlgorithms|hash_hmac|md5" configs .agents/configs` — no config file or schema mirrors this guidance; the real user `~/.ssh/config` is never edited by this task.
- **Generated/deployed mirrors:** `setup.sh` copies `.agents/` to `~/.aidevops/agents/` on the next deploy; no manual mirror edit.
- **Migrations/backfills:** N/A because this is documentation-only. The guidance is read at use time; existing user SSH configs and earlier MD5 comparison outputs are not stored by aidevops, so there is nothing to backfill.
- **Cleanup/rollback paths:** rollback is `git revert <commit>` of the single PR commit; no temp files persist beyond `${AIDEVOPS_TEMP_DIR}/t19540/ssh.conf` from verification, which may be deleted after the run.

### Implementation Steps

1. Edit `.agents/tools/wordpress/premium-plugin-updates.md`.

   oldString:

   ```markdown
   - Compare credentials across sites by hash (for example `substr(md5($key), 0, 8)`), never by printing the key.
   ```

   newString:

   ```markdown
   - Compare credentials across sites with a keyed hash, never by printing the key or a short unsalted digest such as a truncated MD5. Generate one random comparison secret for the session, pass it to each site in an environment variable, compare the full output of `hash_hmac('sha256', $key, getenv('AIDEVOPS_KEY_CMP_SECRET'))` (for example inside `wp eval`), and discard the secret afterwards. Equal outputs mean equal keys; nothing else about the key is revealed.
   ```

2. Edit `.agents/aidevops/security.md`.

   oldString:

   ```text
   Host *
       PasswordAuthentication no
       KexAlgorithms curve25519-sha256@libssh.org,diffie-hellman-group16-sha512
       Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
   ```

   newString:

   ```text
   Host *
       PasswordAuthentication no
       # Hybrid post-quantum key exchange first (sntrup761x25519 needs OpenSSH 8.5+).
       # On OpenSSH 9.9+ put mlkem768x25519-sha256 first; clients reject names that
       # `ssh -Q kex` does not list, so never add it on older clients.
       KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512
       Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
   ```

   Then, directly after the closing fence of that `text` block (before `## Script Security`), insert this paragraph separated by blank lines:

   ```markdown
   Pinning `KexAlgorithms` replaces the client defaults. OpenSSH 10.0+ already prefers `mlkem768x25519-sha256`, so on those clients omit the line rather than pin an older list.
   ```

3. Run the verification below, commit, open the PR.

### Hazards and Compatibility

- **Concurrency/atomicity:** N/A — two static doc edits; no runtime state.
- **Migration/rollback:** revert the commit; no stored state depends on the text.
- **Mixed-version/backward compatibility:** the uncommented `KexAlgorithms` line must parse on OpenSSH 8.5+. Verified in the authoring session: OpenSSH 9.6 accepts the new line via `ssh -G`, and **rejects** a line containing `mlkem768x25519-sha256` with `Bad SSH2 KexAlgorithms` — this is why mlkem stays in a comment. Do not move mlkem into the active line.
- **Idempotency/retry:** re-applying the edits is a no-op once the oldString is gone.
- **Partial failure/recovery:** if only one edit lands, the other is independent; finish it in the same PR.

### Verification Before Dispatch

```bash
# B: the documented ssh_config block parses on the runner's OpenSSH (Linux and macOS).
tmp="${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}/t19540"; mkdir -p "$tmp"
awk '/^Host \*$/{f=1} f&&/^```/{exit} f' .agents/aidevops/security.md > "$tmp/ssh.conf"
ssh -G -F "$tmp/ssh.conf" example.invalid | grep -E '^kexalgorithms sntrup761x25519-sha512@openssh.com,'
# A + B: required text present, old text gone.
grep -F "hash_hmac('sha256'" .agents/tools/wordpress/premium-plugin-updates.md
! grep -F 'substr(md5(' .agents/tools/wordpress/premium-plugin-updates.md
! grep -E '^ +KexAlgorithms .*mlkem' .agents/aidevops/security.md
# Lint for changed Markdown.
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** `ssh -G` proves item B's active line is valid and PQ-first on a real OpenSSH client (compatibility hazard); the `grep` pair proves item A's replacement and the regression guard; the mlkem `grep` proves the older-client hazard stays closed; `linters-local.sh --changed` covers markdown style for both files.
- **Broad verification trigger:** Not required — documentation-only, no shared tooling or contracts touched.

### Scope Boundaries

Initial implementation map. Directly necessary adjacent integration follows
`reference/worker-integration-recovery.md` "Integration scope recovery".

**Hard boundaries:** documentation only. Do not change `.agents/scripts/webhosting-helper.sh`, `configs/webhosting-config.json.txt` (item C, deferred to an interactive session), `.agents/scripts/wp-fleet-helper.sh` (item D, held in #41228), `.agents/services/email/ses.md` (external FluentSMTP format, Phase 5), or any Phase 3–5 file. Do not remove labels from #41228.

**AI brief owner:** alex-solovyev interactive session (operator).

**Recovery:** preserve the current PR and use the structured runtime request
and Pulse intake in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/tools/wordpress/premium-plugin-updates.md`
- `.agents/aidevops/security.md`

## Acceptance Criteria

- [ ] The documented SSH client block parses on OpenSSH and negotiates PQ-hybrid first.

  ```yaml
  verify:
    method: bash
    run: "tmp=\"${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}/t19540\"; mkdir -p \"$tmp\" && awk '/^Host \\*$/{f=1} f&&/^```/{exit} f' .agents/aidevops/security.md > \"$tmp/ssh.conf\" && ssh -G -F \"$tmp/ssh.conf\" example.invalid | grep -qE '^kexalgorithms sntrup761x25519-sha512@openssh.com,'"
  ```

- [ ] The WordPress guidance documents a keyed HMAC-SHA-256 comparison.

  ```yaml
  verify:
    method: codebase
    pattern: "hash_hmac\\('sha256'"
    path: ".agents/tools/wordpress/premium-plugin-updates.md"
  ```

- [ ] Regression guard: the truncated-MD5 advice is gone.

  ```yaml
  verify:
    method: codebase
    pattern: "substr\\(md5\\("
    path: ".agents/tools/wordpress/premium-plugin-updates.md"
    expect: absent
  ```

- [ ] Regression guard: no active `KexAlgorithms` line names `mlkem768x25519-sha256` (it would break OpenSSH < 9.9 clients).

  ```yaml
  verify:
    method: codebase
    pattern: "^ +KexAlgorithms .*mlkem"
    path: ".agents/aidevops/security.md"
    expect: absent
  ```

- [ ] Changed-file lint is clean (`.agents/scripts/linters-local.sh --changed`).
- [ ] #41228 stays open with its hold labels; the PR references it with `For #41228`.

## Context & Decisions

- Operator decision (2026-12-05): dispatch A+B to a worker; keep D in the held tracker; do C later interactively because it needs live TLS negotiation evidence a worker cannot produce.
- `mlkem768x25519-sha256` was added in OpenSSH 9.9 and is the default preference from 10.0; `sntrup761x25519-sha512@openssh.com` exists since 8.5. Authoring host: OpenSSH 9.6 lists sntrup but not mlkem (`ssh -Q kex`).
- HMAC over a throwaway secret was chosen over plain SHA-256 because licence keys can be low-entropy and a stable unkeyed digest is a reusable fingerprint.
- Non-goals: server-side `sshd_config` guidance, TLS/nginx defaults, WordPress package authenticity, any PQ migration of stored data or signatures.

## Relevant Files

- `.agents/tools/wordpress/premium-plugin-updates.md:44` — item A target.
- `.agents/aidevops/security.md:50-60` — item B target.
- `.agents/tools/deployment/cloudron-os-upgrade.md:122-126` — prior art documenting the `X25519MLKEM768` TLS group (guidance only).

## Dependencies

- **Blocked by:** none
- **Blocks:** nothing; #41228 remains held for items C and D.
- **External:** none

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 5m | this brief only |
| Implementation | 10m | two exact edits |
| Verification | 10m | `ssh -G`, greps, changed-file lint |
| **Total** | **25m** | |
