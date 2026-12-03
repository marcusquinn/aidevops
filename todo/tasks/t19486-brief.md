<!-- aidevops:brief-schema=v2 -->
# t19486: security-audit: pinned checksum-verified gitleaks, trivy, zizmor and osv-scanner

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `security scanner pipeline skills trailofbits sentry gitleaks osv trivy zizmor` → 0 hits — no relevant lessons
- [x] Discovery pass: 2 commits / 0 merged PRs / 0 open PRs touch target files in last 48h (`prework-discovery-helper.sh`; the 2 commits are unrelated stderr/credentials fixes)
- [x] File refs verified: 9 refs checked, all present at HEAD (`security-helper.sh` functions and line ranges below, `qlty-install-pinned.sh`, both methodology docs)
- [x] Tier: `tier:standard` — design decided below; worker fills upstream digests and verifies CLI flags
- [x] Seeded draft PR decision recorded: skipped — digests must be fetched at implementation time

## Origin

- **Created:** 2026-12-03
- **Session:** opencode:ses_dc4e0d226ffeGTLf2JlgUuSnMs
- **Created by:** ai-interactive
- **Conversation context:** The user compared an external security-audit pipeline (recon, scanners, parallel hunts, verify, fix tasks) with aidevops `/security-audit`. Its scanner stage pins gitleaks, osv-scanner, trivy and zizmor with checksum verification. aidevops runs only OSV (unpinned, `@latest`) and Secretlint. Git-history secrets, IaC/Dockerfile and GitHub Actions checks are `rg` patterns.

## What

A new helper, `.agents/scripts/security-scanners-helper.sh`, that:

1. Installs gitleaks, trivy, zizmor and osv-scanner at versions pinned in `.agents/configs/security-scanners.conf`. Each archive or binary must match its pinned SHA-256 before extraction.
2. Runs them against a path, writing JSON results to `.security-analysis/scanners/<tool>.json`.
3. Reports each tool as `ran` / `unavailable` / `failed`, which feeds the "Stage Outcomes" section of the audit report.

`security-helper.sh scanners <subcommand>` delegates to it. The `/security-audit` methodology names the new commands in the categories they strengthen.

## Why

- `cmd_install` installs `osv-scanner@latest` (`.agents/scripts/security-helper.sh:1080-1090`, `:1117-1125`). A moving version means unreviewed code runs on a security path.
- The methodology has no history-aware secret scanner (`security-audit.md` §2.1 is `rg` + Secretlint). It has no GitHub Actions analyser beyond regexes (§2.4) and no Dockerfile/IaC misconfiguration scanner (§2.5).
- The repo's own workflows already carry `# zizmor: ignore[...]` annotations (`.github/workflows/review-bot-gate.yml:28`), but no aidevops command runs zizmor.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No: the worker must fetch the current digests and verify the CLI flags for each pinned version.
- [x] **Targets and reference pattern verified?**
- [x] **No semantic or design decision remains?** Manifest format, install location, output layout and exit semantics are decided below.
- [x] **Bounded, reversible, low-consequence impact?** Only new files plus a thin dispatch case.
- [x] **No stateful coordination to invent?**
- [x] **Focused verification and rollback are explicit?**
- [x] **No dispatch-path risk override?** None of the target files is in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** a known pinned-download pattern (`qlty-install-pinned.sh`) extended to four tools, with the remaining work being upstream lookups.

## How (Approach)

### Worker Quick-Start

```bash
# Reference pattern: pinned download + sha256 check + version assertion
sed -n '1,48p' .agents/scripts/qlty-install-pinned.sh
# Functions you must NOT grow (complexity gate 100 lines): cmd_status 171-266 (96 lines), cmd_install 1072-1168 (97 lines)
rg -n '^cmd_status\(\)|^cmd_install\(\)|^main\(\)' .agents/scripts/security-helper.sh
```

Upstream releases verified on 2026-12-03 (re-check for newer releases; any version is acceptable if its digest is pinned):

| Tool | Version | Linux x86_64 asset | Digest source |
|------|---------|--------------------|---------------|
| gitleaks | v8.30.1 | `gitleaks_8.30.1_linux_x64.tar.gz` | `gitleaks_8.30.1_checksums.txt` |
| trivy | v0.77.0 | `trivy_0.77.0_Linux-64bit.tar.gz` | `trivy_0.77.0_checksums.txt` |
| zizmor | v1.33.1 | `zizmor-x86_64-unknown-linux-gnu.tar.gz` | no checksums file; use the GitHub release asset `digest` field (`gh api repos/zizmorcore/zizmor/releases/tags/v1.33.1 --jq '.assets[]\|[.name,.digest]'`). For example, linux x86_64 is `sha256:3e6a301c7a820a2501915f5a9de8c0486da82bdec7965f068477538a98743d43` |
| osv-scanner | v2.7.1 | `osv-scanner_linux_amd64` (raw binary, no archive) | `osv-scanner_SHA256SUMS` |

Pin these four platforms per tool: `linux-x86_64`, `linux-arm64`, `darwin-arm64`, `darwin-x86_64`.

### Files to Modify

- `NEW: .agents/configs/security-scanners.conf`: one line per tool and platform: `tool|version|platform|asset|sha256`. Lines starting with `#` are comments. Model the header comment on other `.conf` files in `.agents/configs/`.
- `NEW: .agents/scripts/security-scanners-helper.sh`: subcommands `install [tool|all]`, `status`, `run <tool|all> [path]`, `help`. Model the download, digest check and version assertion on `.agents/scripts/qlty-install-pinned.sh:24-46`. Make it portable: `shasum -a 256` on macOS, `sha256sum` on Linux (pattern in `.agents/scripts/shared-constants.sh:1864-1867`).
- `EDIT: .agents/scripts/security-helper.sh`:
  - `print_usage` (`:40-70`): add one line for `scanners <install|status|run> ...`.
  - `main()` (`:1171-1216`): add a `scanners)` case that runs `"$SCRIPT_DIR/security-scanners-helper.sh" "$@"`.
  - Do not edit `cmd_status`, `cmd_install` or `cmd_scan_deps`.
- `EDIT: .agents/tools/code-review/security-audit.md`:
  - Quick Reference "Tools" line (`:29`): add `security-helper.sh scanners run all <path>`.
  - §2.1 (`:68-79`): add the gitleaks line.
  - §2.4 (`:95-103`): add the zizmor line.
  - §2.5 (`:105-112`): add the trivy line.
  - Do not touch §2.11, §4 or the Report Template; t19487 and t19488 edit those.
- `EDIT: .agents/tools/code-review/security-analysis.md`: in the Quick Reference "Commands" line (`:28`), add `scanners [install|status|run]`. In "Integrations" (`:63+`), add one line each for gitleaks, trivy and zizmor.

### Complete Write Surface

- **Callers/readers:**
  - `security-helper.sh main()` is the only new caller.
  - `/security-audit` and `/security-analysis` reach the commands through the two methodology docs.
  - `rg -n 'security-helper.sh' .agents --glob '*.md'` lists the doc readers; none parse its output.
- **Writers/mutation paths:**
  - Install dir `${AIDEVOPS_SECURITY_SCANNERS_DIR:-$HOME/.aidevops/tools/security-scanners}/<tool>-<version>/`.
  - Scan output `.security-analysis/scanners/` under the scanned path's working directory, matching the existing `OUTPUT_DIR` (`security-helper.sh:19`).
  - Do NOT install into `~/.aidevops/bin`: it is the shellcheck shim directory and is prepended to PATH (`.agents/scripts/setup/modules/shell-env.sh:975-982`), so binaries there would shadow user tools.
- **Existing verification/tests:** `rg -l 'security-helper' .agents/scripts/tests` returns none. Verification is the production CLI path below, plus ShellCheck. No new test harness.
- **Schemas/config:** the new `.agents/configs/security-scanners.conf` only.
- **Generated/deployed mirrors:** `setup.sh` copies `.agents/scripts/` and `.agents/configs/` to `~/.aidevops/agents/`. No generated files.
- **Migrations/backfills:** N/A. This is new opt-in tooling, and existing `osv-scanner` on PATH keeps working for `scan-deps`.
- **Cleanup/rollback paths:** `install` writes into a temp dir and moves it into place only after digest and version checks pass. Rollback is reverting the PR plus deleting the install dir.

### Implementation Steps

1. Write the manifest with 16 lines (4 tools × 4 platforms). Copy every digest from the upstream checksums file, or for zizmor from the release asset `digest` field. Never compute a digest from a file you downloaded yourself and treat it as authoritative.
2. Write the helper (Bash 3.2 compatible, `local var="$1"`, explicit `return 0`/`return 1`, source `shared-constants.sh`). Skeleton:

   ```bash
   # _scanner_platform: uname -s/-m -> linux-x86_64|linux-arm64|darwin-arm64|darwin-x86_64, else return 1
   # _scanner_manifest_line <tool> <platform>: read the conf (path overridable via AIDEVOPS_SECURITY_SCANNERS_MANIFEST)
   # _scanner_url <tool> <version> <asset>: https://github.com/<owner>/<repo>/releases/download/<tag>/<asset>
   #   gitleaks/gitleaks tag v<ver>; aquasecurity/trivy tag v<ver>; zizmorcore/zizmor tag v<ver>; google/osv-scanner tag v<ver>
   # _scanner_install <tool>: mktemp -d under the install root; curl --fail --location --retry 2 --max-time 300
   #   verify sha256 BEFORE extracting; extract only the tool binary; assert `<bin> --version` contains <version>;
   #   mv into <root>/<tool>-<version>/; on any failure remove the temp dir and return 1
   # _scanner_bin <tool>: absolute path of the pinned binary, or return 1 (never fall back to PATH)
   # cmd_run <tool|all> [path]: per tool, print "SCANNER=<tool> STATUS=ran|unavailable|failed OUTPUT=<file>"
   ```

3. Run commands. Check every flag against `<bin> --help` of the pinned version before relying on it:
   - gitleaks: `dir <path> --redact --report-format json --report-path <out>`. `--redact` is mandatory: secret values must never be printed (`tools/security/security-audit.md` rule 3).
   - trivy: `fs --scanners vuln,misconfig,secret --format json --output <out> --cache-dir <root>/trivy-cache <path>`.
   - zizmor: `--offline --format json <path>`. Offline mode means no GitHub token is needed.
   - osv-scanner: `scan source -r --format json <path>`.

   Exit codes: if a tool reports "findings found", record `ran`. Any other non-zero exit is `failed`, with the tool's exit code.
4. Add the `scanners)` dispatch case and usage line to `security-helper.sh`, then the doc lines.
5. Run the verification block.

### Hazards and Compatibility

- **Concurrency/atomicity:** two concurrent installs of the same tool each extract into their own `mktemp -d` and use `mv` into place. If the target already exists with the same version, keep it and discard the temp dir. Nothing is left half-extracted.
- **Migration/rollback:** no state to migrate. Existing `scan-deps` keeps using whatever `osv-scanner` is on PATH, so behaviour for current users is unchanged.
- **Mixed-version/backward compatibility:** all existing `security-helper.sh` commands and output stay unchanged. `scanners` is additive.
- **Idempotency/retry:** a re-run of `install` is a no-op when `<tool>-<version>/` exists and its binary reports the pinned version. A failed download can be retried safely.
- **Partial failure/recovery:**
  - If one tool fails to download or verify, `install all` continues with the others and exits non-zero, listing the failures.
  - `run all` reports per-tool status so the audit can report a partial scanner stage.
  - Network or offline failures for trivy's vulnerability DB count as `failed` for trivy only.

### Complexity Impact

- **Target function:** `main` in `.agents/scripts/security-helper.sh`
- **Current line count:** 46 lines (threshold: 100)
- **Estimated growth:** +3 lines
- **Projected post-change:** 49 lines (49% of threshold)
- **Action required:** None. `cmd_status` (96 lines) and `cmd_install` (97 lines) must not be edited.

### Verification Before Dispatch

```bash
d="$HOME/.aidevops/.agent-workspace/tmp/t19486-scanners"
AIDEVOPS_SECURITY_SCANNERS_DIR="$d" .agents/scripts/security-helper.sh scanners install all
AIDEVOPS_SECURITY_SCANNERS_DIR="$d" .agents/scripts/security-helper.sh scanners status
AIDEVOPS_SECURITY_SCANNERS_DIR="$d" .agents/scripts/security-helper.sh scanners run all .
# negative: a corrupted digest must refuse install and leave no binary
awk -F'|' 'BEGIN{OFS="|"} /^gitleaks\|/{$5="0000000000000000000000000000000000000000000000000000000000000000"} {print}' .agents/configs/security-scanners.conf > "$d/bad.conf"
AIDEVOPS_SECURITY_SCANNERS_MANIFEST="$d/bad.conf" AIDEVOPS_SECURITY_SCANNERS_DIR="$d/neg" .agents/scripts/security-scanners-helper.sh install gitleaks; test $? -ne 0 && test ! -e "$d/neg/gitleaks-8.30.1"
shellcheck .agents/scripts/security-scanners-helper.sh .agents/scripts/security-helper.sh
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:**
  - `install` / `status` / `run` exercise the manifest, the digest and version checks, and the output layout and status lines.
  - The negative pair proves a digest mismatch fails closed.
  - ShellCheck and the changed-file linters cover both scripts and the doc edits.
- **Broad verification trigger:** Not required. Additive helper plus doc lines; no shared contract changes.

### Files Scope

- `.agents/configs/security-scanners.conf`
- `.agents/scripts/security-scanners-helper.sh`
- `.agents/scripts/security-helper.sh`
- `.agents/tools/code-review/security-audit.md`
- `.agents/tools/code-review/security-analysis.md`

## Acceptance Criteria

- [ ] `security-helper.sh scanners install all` installs all four tools at the pinned versions on Linux and macOS, verifying the pinned SHA-256 before extraction. `scanners run all <path>` writes `.security-analysis/scanners/<tool>.json` and prints one `SCANNER=… STATUS=…` line per tool.

  ```yaml
  verify:
    method: codebase
    pattern: "STATUS=(ran|unavailable|failed)"
    path: ".agents/scripts/security-scanners-helper.sh"
  ```

- [ ] Negative: a digest mismatch exits non-zero and leaves no installed binary. The helper never runs a scanner from PATH or from `@latest`.

  ```yaml
  verify:
    method: codebase
    pattern: "@latest|go install"
    path: ".agents/scripts/security-scanners-helper.sh"
    expect: absent
  ```

- [ ] gitleaks always runs with `--redact`. No scanner output prints secret values to the terminal.
- [ ] Existing `security-helper.sh` commands (`status`, `scan-deps`, `install`) behave as before. `cmd_status` and `cmd_install` are unchanged.
- [ ] ShellCheck and changed-file linters are clean.

## Context & Decisions

- Pinned binaries live outside PATH (`~/.aidevops/tools/security-scanners/`) and are called by absolute path. This avoids shadowing user-installed versions and the shim dir.
- Non-goal: switching `scan-deps` to the pinned osv-scanner or adding these tools to CI. Either can be a follow-up after this lands.
- Non-goal: a JSON findings schema (t19487) and skill imports (t19488).

## Relevant Files

- `.agents/scripts/qlty-install-pinned.sh:7-46`: pinned download, digest check and version assertion pattern
- `.agents/scripts/security-helper.sh:19,40-70,1171-1216`: `OUTPUT_DIR`, usage, dispatch
- `.agents/tools/code-review/security-audit.md:29,68-112`: tool line and categories 2.1, 2.4, 2.5
- `.agents/tools/code-review/security-analysis.md:28,63-75`: commands and integrations

## Dependencies

- **Blocked by:** none
- **Blocks:** none (t19487 and t19488 edit other sections of the same docs)
- **External:** GitHub release downloads for the four tools

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 20m | reference script, upstream checksums, `--help` per tool |
| Implementation | 2h | manifest, helper, dispatch, docs |
| Verification | 30m | install/run/negative on one OS, shellcheck, linters |
| **Total** | **~3h** | |
