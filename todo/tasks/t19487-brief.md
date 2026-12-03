<!-- aidevops:brief-schema=v2 -->
# t19487: security-audit: JSON schema for security findings and audit reports

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `security scanner pipeline skills trailofbits sentry gitleaks osv trivy zizmor` → 0 hits — no relevant lessons
- [x] Discovery pass: 0 commits / 0 merged PRs / 0 open PRs touch target files in last 48h (`prework-discovery-helper.sh`)
- [x] File refs verified: 5 refs checked, all present at HEAD (`security-audit.md` §4 and template, `.agents/schemas/`, ajv usage in `team-interface-validators.mjs`)
- [x] Tier: `tier:standard` — record shape decided below; worker writes the JSON Schema and docs
- [x] Seeded draft PR decision recorded: skipped — a single new schema file plus doc edits; no seed needed

## Origin

- **Created:** 2026-12-03
- **Session:** opencode:ses_dc4e0d226ffeGTLf2JlgUuSnMs
- **Created by:** ai-interactive
- **Conversation context:** The user's reference pipeline shares one "security-finding-rubric" across all steps: a JSON finding schema with severity and confidence rules. aidevops already has the rubric in prose (`security-audit.md` §4: dispositions, evidence chain, impact-based severity, stage outcomes), but no machine-readable form.

## What

1. A JSON Schema (draft 2020-12) at `.agents/schemas/security-audit-report-v1.schema.json`. It encodes the existing §4 contract:
   - one report document holding findings, hardening notes and stage outcomes;
   - conditional rules that make invalid records fail validation.
2. A short "Machine-readable output" subsection in `security-audit.md` §4. It tells `/security-audit` to write a schema-valid JSON report alongside the Markdown report, and says where.

## Why

- Today findings exist only as Markdown tables. Nothing can check that a `confirmed` record has a severity and a full evidence chain, or that `needs_validation` names its missing fact.
- Nothing downstream can consume the findings reliably: fix-task creation, comparing audits over time, SARIF export.
- The `security-helper.sh report json` stub (`.agents/scripts/security-helper.sh:1027-1042`) emits an empty, schemaless `findings` array.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No: the worker writes the schema from the decided shape below.
- [x] **Targets and reference pattern verified?**
- [x] **No semantic or design decision remains?** Fields, enums and conditional rules are decided below.
- [x] **Bounded, reversible, low-consequence impact?** New file plus doc text.
- [x] **No stateful coordination to invent?**
- [x] **Focused verification and rollback are explicit?**
- [x] **No dispatch-path risk override?**

**Selected tier:** `tier:standard`

**Tier rationale:** the record shape is fully decided, and the worker translates it into a JSON Schema with self-validating examples.

## How (Approach)

### Files to Modify

- `NEW: .agents/schemas/security-audit-report-v1.schema.json`. Model the style (`$schema`, `title`, `description`, `additionalProperties: false`, `$defs`) on `.agents/schemas/growth-recommendation.schema.json:1-30`.
- `EDIT: .agents/tools/code-review/security-audit.md`:
  - After the "Stage outcomes" bullets in §4 (ends at `:215`), add `### Machine-readable output` (≤12 lines).
  - Add one line under the "Report Template" heading (`:225`) pointing to that subsection.
  - Do not edit §2 or §2.11; t19486 and t19488 edit those.

### Decided record shape

Top level (all required unless marked optional):

- `schema_version`: const `1`
- `target`:
  - `repository` (string)
  - `source_ref` (`^[0-9a-f]{40}$`)
  - `dirty` (boolean)
  - `audit_date` (`format: date`)
  - `languages` (string array)
- `completeness`: enum `complete` | `partial`
- `overall_assessment`: enum `Excellent` | `Strong` | `Good` | `Needs Work` | `Critical Issues`
- `findings`: array of `$defs/finding`
- `hardening_notes`: array of `$defs/hardeningNote`
- `stage_outcomes`:
  - `scanners`: array of `{tool, version?, status: ran|unavailable|failed, output_ref?}`
  - `investigation`: `{traced: integer ≥0, not_reached: [{candidate, reason}]}`
  - `verification`: enum `independent` | `self-review` | `none`
  - `blockers`: string array

`$defs/finding`:

- Always present:
  - `id` (`^F-[0-9]{3,}$`)
  - `title`
  - `category`: enum `secrets`, `dependencies`, `unsafe-code`, `github-actions`, `docker`, `shell`, `cors`, `auth-rate-limiting`, `insecure-http`, `prompt-injection`, `security-automation`, `other`. These map 1:1 to the §2 categories, plus `other`.
  - `disposition`: enum `confirmed` | `needs_validation` | `rejected`
  - `location`: `{file, line?: integer ≥1}`
- Optional:
  - `source`: `{tool, rule_id?}`, for scanner-originated candidates
  - `evidence`: `{principal, entrypoint, propagation: string[], sink, controls, impact, impact_basis: const "static-only"}`
  - `remediation`
  - `severity`: enum `CRITICAL` | `HIGH` | `MEDIUM` | `LOW`
  - `verification`: enum `fresh-context advisory` | `self-review`
  - `missing_fact`
  - `rejection_reason`
- Conditionals, via `allOf` with `if`/`then`:
  - `confirmed` → requires `severity`, `evidence` (all 7 fields), `remediation`, `verification`.
  - `needs_validation` → requires `missing_fact`; `severity` must be absent (`"not": {"required": ["severity"]}`).
  - `rejected` → requires `rejection_reason`; `severity` must be absent.
- `additionalProperties: false` everywhere. There is deliberately no field for raw secret values; the description says to cite location only.

`$defs/hardeningNote`: `{priority: High|Medium|Low, note, location, category}` with `additionalProperties: false`. It has no `severity` property, so hardening gaps can never carry vulnerability severity.

Add a top-level `examples` array with at least one valid report whose `findings[0]` is `confirmed`. Include one `needs_validation` finding, one `rejected` finding and one hardening note. The verification command below uses these examples, so no separate fixture files are needed.

### Complete Write Surface

- **Callers/readers:** none yet. `rg -n 'security-audit-report' .agents` is empty at HEAD. The methodology doc becomes the first reader.
- **Writers/mutation paths:** the `/security-audit` agent writes the JSON per the new subsection, to `~/.aidevops/.agent-workspace/work/security-audit/<repo-name>-<short-sha>.json`. That is outside the clone, so it survives the mandatory clone cleanup (`tools/security/security-audit.md` step 7).
- **Existing verification/tests:** schemas are validated with ajv 2020 elsewhere (`.agents/scripts/team-interface-validators.mjs:7,46`). `ajv` is a repo dev dependency installed by worktree bootstrap. No new test files.
- **Schemas/config:** only the new `.agents/schemas/security-audit-report-v1.schema.json`. `rg -n 'security-audit-report' .agents .github` is empty at HEAD, so no config, CI workflow or validator references a schema by this name. `.agents/configs/*.schema.json` files are unrelated and are not edited.
- **Generated/deployed mirrors:** `setup.sh` deploys `.agents/schemas/` and `.agents/tools/` to `~/.aidevops/agents/`. Nothing is generated.
- **Migrations/backfills:** N/A. No existing JSON reports to migrate; Markdown reports stay the human output.
- **Cleanup/rollback paths:** reverting the PR deletes `.agents/schemas/security-audit-report-v1.schema.json` and the §4 subsection. JSON reports already written under `~/.aidevops/.agent-workspace/work/security-audit/` are plain user artefacts: nothing reads them automatically, and they can be deleted by hand. No other persisted state depends on the schema.

### Implementation Steps

1. Write the schema per the decided shape, with `$id` `urn:aidevops:security-audit-report:v1`. This follows the house URN style, e.g. `urn:aidevops:team-interface:core:v1` in `.agents/schemas/team-interface/core-v1.schema.json:3`.
2. Add `examples`, then run the verification block until the positive and negative checks both pass.
3. Add the `### Machine-readable output` subsection to §4:
   - output path;
   - "validate before reporting complete";
   - "Markdown stays the human report; JSON mirrors it, record for record";
   - pointer to the schema path.
4. Add the one-line pointer under "Report Template".

### Hazards and Compatibility

- **Concurrency/atomicity:** N/A. A static schema file; audits write separate per-repo/per-SHA files, so concurrent audits never share a path.
- **Migration/rollback:** none. No prior JSON format exists for `/security-audit`, and `security-helper.sh report json` is untouched.
- **Mixed-version/backward compatibility:** the Markdown report template and the §4 prose stay authoritative and unchanged. JSON is additive, so older deployed agents keep producing Markdown only.
- **Idempotency/retry:** re-running an audit at the same SHA overwrites the same JSON path deterministically.
- **Partial failure/recovery:** a partial audit is still schema-valid (`completeness: partial` plus `stage_outcomes.blockers`). A failed validation must be reported as a blocker, not silently dropped.

### Verification Before Dispatch

```bash
node -e 'const Ajv=require("ajv/dist/2020").default;const s=require("./.agents/schemas/security-audit-report-v1.schema.json");const v=new Ajv({allErrors:true,strict:false}).compile(s);for(const e of s.examples){if(!v(e)){console.error(JSON.stringify(v.errors));process.exit(1)}}const b=structuredClone(s.examples[0]);delete b.findings[0].severity;if(v(b)){console.error("confirmed without severity accepted");process.exit(1)}const h=structuredClone(s.examples[0]);h.hardening_notes[0].severity="HIGH";if(v(h)){console.error("hardening note with severity accepted");process.exit(1)}console.log("schema ok")'
jq empty .agents/schemas/security-audit-report-v1.schema.json
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:**
  - The `node` check compiles the schema, validates every example (positive) and proves two regressions are rejected: a confirmed finding without severity, and a hardening note with severity.
  - `jq` checks the JSON syntax.
  - The linters cover the Markdown edit.
- **Broad verification trigger:** Not required. New standalone schema plus a doc subsection.

### Files Scope

- `.agents/schemas/security-audit-report-v1.schema.json`
- `.agents/tools/code-review/security-audit.md`

## Acceptance Criteria

- [ ] The schema compiles under ajv draft 2020-12, and every embedded example validates.

  ```yaml
  verify:
    method: bash
    run: "node -e 'const Ajv=require(\"ajv/dist/2020\").default;const s=require(\"./.agents/schemas/security-audit-report-v1.schema.json\");const v=new Ajv({allErrors:true,strict:false}).compile(s);process.exit(s.examples.every(e=>v(e))?0:1)'"
  ```

- [ ] Negative: a `confirmed` finding without `severity`, a `needs_validation` finding with `severity`, and a hardening note with `severity` all fail validation.
- [ ] `security-audit.md` §4 names the schema path and the JSON output location. The §2 categories, severity table and Report Template content are unchanged apart from the one pointer line.

  ```yaml
  verify:
    method: codebase
    pattern: "security-audit-report-v1.schema.json"
    path: ".agents/tools/code-review/security-audit.md"
  ```

- [ ] Changed-file linters are clean.

## Context & Decisions

- One report schema with `$defs`, not separate finding and report files. The report carries `stage_outcomes`, which the methodology requires next to findings.
- Severity is uppercase, matching the §4 table. There is no numeric confidence field: the methodology deliberately uses dispositions instead of confidence scores.
- Non-goals: rewriting `security-helper.sh report json` and emitting SARIF from the schema. These are follow-ups once agents produce JSON.

## Relevant Files

- `.agents/tools/code-review/security-audit.md:168-215`: §4 contract that the schema encodes
- `.agents/tools/code-review/security-audit.md:225-274`: Report Template
- `.agents/schemas/growth-recommendation.schema.json:1-30`: house schema style
- `.agents/scripts/team-interface-validators.mjs:7,46`: ajv 2020 usage

## Dependencies

- **Blocked by:** none
- **Blocks:** none
- **External:** none

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 15m | §4 and the reference schema |
| Implementation | 1h30m | schema, examples, doc subsection |
| Verification | 15m | node/ajv check, linters |
| **Total** | **~2h** | |
