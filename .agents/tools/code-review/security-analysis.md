---
description: AI-powered security vulnerability analysis for code changes, full codebase, and git history
mode: subagent
tools:
  read: true
  write: true
  edit: true
  bash: true
  glob: true
  grep: true
  webfetch: true
  task: true
mcp:
  - osv-scanner
  - gemini-cli-security
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Security Analysis - AI-Powered Vulnerability Detection

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Helper**: `.agents/scripts/security-helper.sh`
- **Commands**: `analyze [diff|staged|branch|full]` | `scan-deps [path]` | `history [commits]` | `skill-scan` | `vt-scan [status|file|url|domain|skill] [target]` | `ferret` | `report [--format=sarif]` | `scanners [install|status|run]`
- **Workflow**: pre-commit (`analyze staged`) → PR review (`analyze branch`) → weekly (`analyze full`) → post-dep-change (`scan-deps`)
- **Output**: `.security-analysis/` — `SECURITY_REPORT.md`, `security-report.json`, `security-report.sarif`
- **Severity**: critical > high > medium > low > info; assigned only to `confirmed` records after independent verification (see below)
- **Benchmarks**: 90% precision, 93% recall (OpenSSF CVE Benchmark)
- **Integrations**: OSV-Scanner (deps), Secretlint (secrets), Ferret (AI configs), VirusTotal (file/URL/domain), Shannon (pentesting), Snyk/SonarCloud/CodeQL (optional)
- **MCP**: `gemini-cli-security` — `find_line_numbers`, `get_audit_scope`, `run_poc`

**Categories**: Secrets (keys, passwords, connection strings) · Injection (XSS, SQLi, SSRF, SSTI, command) · Crypto (weak algorithms, short keys) · Auth (bypass, weak sessions) · Data (PII, insecure deserialization, sensitive logging) · LLM Safety (prompt injection, insecure tool use) · AI Config (jailbreaks, backdoors via Ferret)

<!-- AI-CONTEXT-END -->

## Two-Pass Investigation

**Pass 1 — Recon**: Fast scan; identify all untrusted input sources. Checklist example: `SAST Recon on src/auth/handler.ts → Investigate data flow from userId:15, userInput:42`.

**Pass 2 — Trace**: For each source: (1) origin (req.body, req.query), (2) trace through calls/transforms, (3) sink (SQL query, HTML output, shell command), (4) verify sanitization.

Record each traced candidate as `confirmed`, `needs_validation` (name the one missing fact) or `rejected`, with the evidence chain and impact-based severity defined in `tools/code-review/security-audit.md` "Finding Dispositions and Evidence". Checklist gaps without an exploit path are hardening notes, not findings.

## Independent Verification

The finder never verifies its own findings. Before reporting a record as `confirmed`:

1. Build a neutral packet for each candidate: the evidence-chain fields plus the cited source excerpts at the reviewed ref. Leave out the finder's reasoning, confidence and severity argument.
2. Ask a fresh-context reviewer to **refute** it against that source: find the control, unreachable path or false precondition that defeats it. Use the bounded roles and envelope in `reference/agent-routing.md` ("Focused domain delegation", "Blind acceptance review"; `specialist-advisor` for evidenced difficulty). The reviewer is inference-only: no tools, writes or network, and never runs target code.
3. The parent keeps the disposition. Refuted → `rejected` with the reviewer's reason. A missing fact identified → `needs_validation`. Not refuted → `confirmed`, labelled `fresh-context advisory`.
4. Any material upgrade after verification (new root cause, wider impact, higher severity) needs a fresh pass on the revised record.

If no fresh-context route is available in the runtime, label the record `self-review` and state the limitation in the report. Do not present it as independently verified.

## Stage Outcomes

Report scanner availability and failures, investigation coverage, verification and blockers separately (template: `tools/code-review/security-audit.md` "Stage Outcomes"). A clean Secretlint/OSV run or a well-formed report shows that those tools ran, not that a security audit is complete. `security-helper.sh analyze` covers only the scanner stage.

## Integrations

**OSV-Scanner** (deps): npm/Yarn/pnpm, pip, Go, Cargo, Composer, Maven/Gradle. [Docs](https://github.com/google/osv-scanner) | [OSV DB](https://osv.dev/)

**gitleaks** (secrets incl. git history), **trivy** (vuln, misconfig, secrets, Dockerfile/IaC), **zizmor** (GitHub Actions): pinned, SHA-256-verified releases pinned in `.agents/configs/security-scanners.conf`; `security-helper.sh scanners install all` then `scanners run all <path>`. gitleaks always runs with `--redact`.

**VirusTotal**: SHA256 hash lookup (70+ AV engines), domain/URL scanning. Rate-limited (16s/request, max 8/skill scan). Verdicts: SAFE/MALICIOUS/SUSPICIOUS/UNKNOWN. Does not block imports (Cisco Skill Scanner is the gate). API key: `aidevops secret set VIRUSTOTAL_MARCUSQUINN`. [API v3](https://docs.virustotal.com/reference/overview)

**Ferret** (AI CLI configs): Prompt injection, jailbreaks, credential leaks, backdoors in Claude Code/Cursor/Windsurf/Continue/Aider/Cline. 65+ rules, 9 threat categories. [Docs](https://github.com/fubak/ferret-scan) — `npx ferret-scan`. Custom rules: `.ferretrc.json`. Baseline: `ferret baseline create`.

**Shannon** (pentesting): Taint analysis (Pro), exploit validation. **Snyk/SonarCloud/CodeQL**: dependency scanning, taint analysis, CI/CD. [CWE DB](https://cwe.mitre.org/) | [OWASP Top 10](https://owasp.org/Top10/)

**Gemini CLI Security MCP config**: `"gemini-cli-security": { "command": "npx", "args": ["-y", "gemini-cli-security-mcp-server"] }`, `"osv-scanner": { "command": "osv-scanner", "args": ["mcp"] }`.

## Allowlisting

**Allowlist file** — `.security-analysis/vuln_allowlist.txt` (format: `CWE-ID:file:line:reason`):

```text
CWE-89:src/test/fixtures/sql.ts:15:Test fixture with intentional vulnerability
CWE-79:src/components/RawHtml.tsx:10:Sanitized by DOMPurify before render
```

**Inline suppression**: `// security-ignore CWE-89: reason` (single line) or `/* security-ignore-start CWE-79 */` … `/* security-ignore-end */` (block). Always verify before allowlisting; prefer code fixes over suppressions.

## CI/CD Integration

**GitHub Actions:**

```yaml
- uses: actions/checkout@v4
  with: { fetch-depth: 0 }
- run: |
    ./.agents/scripts/security-helper.sh analyze branch
    ./.agents/scripts/security-helper.sh scan-deps
- uses: github/codeql-action/upload-sarif@v3
  with: { sarif_file: .security-analysis/security-report.sarif }
- run: grep -q '"severity": "critical"' .security-analysis/security-report.json && exit 1 || true
```

**Pre-commit hook:** `./.agents/scripts/security-helper.sh analyze staged --severity-threshold=high || exit 1`

## Remediation SLAs

| Severity | SLA | Action |
|----------|-----|--------|
| Critical | 24h | Immediate fix, consider rollback |
| High | 7d | Prioritize in current sprint |
| Medium | 30d | Schedule for next sprint |
| Low | 90d | Address in maintenance cycle |

## Troubleshooting

- **"No files in scope"**: Check `git status` and `git diff --stat`.
- **"OSV-Scanner not found"**: `go install github.com/google/osv-scanner/cmd/osv-scanner@latest` or `brew install osv-scanner`.
- **"Analysis timeout"**: Target specific paths or use `analyze branch` instead of `analyze full`.
- **"Too many false positives"**: Use `vuln_allowlist.txt` or `ferret baseline create`.
