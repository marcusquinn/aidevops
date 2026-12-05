<!-- aidevops:brief-schema=v2 -->

# Add a helper that replays a workflow github-script step against live GitHub payloads with writes captured

## Origin

- **Created:** 2026-12-05
- **Created by:** marcusquinn (ai-interactive)
- **Conversation context:** PR #41533 (t19544) changed `.github/workflows/issue-triage-gate-reusable.yml`. `full-loop-helper.sh commit-and-pr` derived **Critical** runtime risk and refused `self-assessed` evidence. The workflow only runs on GitHub `issues` events from the default branch, so no pre-merge runtime path existed. The session wrote a one-off node probe: it extracted the `script: |` block, ran it against live issue payloads with real `gh api` reads and captured every write. That produced honest `runtime-verified` evidence. Future workflow PRs will hit the same gate, so the probe should become a reusable helper.

## What

`workflow-script-probe-helper.sh` (new). It takes a workflow file, a step selector, an event kind (`issues`/`pull_request`), an action (default `opened`), target numbers with an optional `:fresh` suffix (replay with labels cleared) and `--env KEY=VALUE` pairs. It runs the step's `actions/github-script` body in node with:

- **Reads:** `github.request('GET ...')` and `github.rest.*.get*` resolved through `gh api`.
- **Writes:** every other `github.rest.*` call recorded and never sent.
- **Output:** one JSON line per target: labels added/removed, comments (body digest plus a short preview), assignees, `core.warning`/`core.error` messages.

The output is pasted as `--testing` evidence for `commit-and-pr --testing-level runtime-verified`.

## Why

Critical/High workflow PRs otherwise need `runtime-pending` plus an after-merge check, or a waiver. Replaying the script against live payloads with writes captured is real runtime evidence, and it is safe because nothing is mutated.

## Tier

**Selected tier:** `tier:standard`

**Tier rationale:** new helper with node glue and a narrow, well-defined interface; reference implementation described below.

## How (Approach)

### Files to Modify

- `NEW: .agents/scripts/workflow-script-probe-helper.sh`: bash wrapper (sources `shared-constants.sh`, `local var="$1"`, explicit returns). It validates arguments and calls the node module.
- `NEW: .agents/scripts/workflow-script-probe.mjs`: the reference logic used in t19544:
  - Split the workflow text at the step's `script: |` line (indented 10 spaces), then strip the 12-space indent from the block body.
  - Build `new AsyncFunction('context','github','core', script)`.
  - Load the payload from `gh api repos/{slug}/issues/{n}`, or `pulls/{n}` for the pull_request event.
  - Build `context = {repo:{owner,repo}, payload:{action, issue|pull_request}}`.
  - Proxy `github.rest.<ns>.<method>`: names that start with `get`/`list` run as reads; everything else is captured.
  - Expand `github.request` routes (`GET /repos/{owner}/{repo}/...`) with the params, then call `gh api`. Refuse non-GET routes.
  - Support multiple `script:` steps through a 1-based `--step N` selector, and fail clearly when the selected step is not `actions/github-script`.
- `EDIT: .agents/workflows/full-loop.md` "Runtime Testing Gate": one sentence pointing Critical/High `.github/workflows/*` changes at the helper.

### Reference

- Mocked harness that already parses the same block: `.agents/scripts/tests/test-issue-triage-gate-fail-closed.sh` (`check_permission_behavior`, `check_unsigned_behavior`).

### Complete Write Surface

- **Callers/readers:** new helper; its only consumer is a human or agent pasting the JSON into `full-loop-helper.sh commit-and-pr --testing`. `rg -n "workflow-script-probe" .agents` currently returns nothing.
- **Writers/mutation paths:** none on GitHub by design. Every non-read `github.rest.*` call and every non-GET `github.request` is captured in memory. Local writes go only to stdout.
- **Existing verification/tests:** `.agents/scripts/tests/test-issue-triage-gate-fail-closed.sh` parses the same `script: |` block with a mocked client. Leave it unchanged.
- **Schemas/config:** none. CLI flags only; no config file. The `.agents/configs/testing.*.json` risk patterns are unchanged.
- **Generated/deployed mirrors:** `setup.sh` deploys `.agents/scripts/*` to `~/.aidevops/agents/scripts/` automatically. No generated output.
- **Migrations/backfills:** N/A (new-file-only task): the helper keeps no state file, database or label, so there is nothing to order or backfill.
- **Cleanup/rollback paths:** N/A (new-file-only task): the helper creates no temp files (payloads stay in memory) and makes no GitHub writes. Rollback means deleting `.agents/scripts/workflow-script-probe-helper.sh` and `.agents/scripts/workflow-script-probe.mjs`.

### Implementation Steps

1. Create `.agents/scripts/workflow-script-probe.mjs`. Port the logic from "Files to Modify" above. Skeleton:

```js
// Usage: node workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>
import fs from 'node:fs';
import {execFileSync} from 'node:child_process';
const ghGet = path => JSON.parse(execFileSync('gh', ['api', path], {encoding: 'utf8'}));
// 1. extract step N's `script: |` block and de-indent; build AsyncFunction(context, github, core)
// 2. for each target "N[:fresh]": fetch payload (issues/N or pulls/N), clear labels when :fresh
// 3. github.rest = Proxy: get*/list* -> ghGet(route); other methods -> push {ns, method, request} and return {data: {}}
// 4. github.request(route, params): refuse anything not starting with "GET "; expand {placeholders}; ghGet
// 5. run the script, then print one JSON line {target, writes, warnings, errors}
```

2. Create `.agents/scripts/workflow-script-probe-helper.sh`. It parses `--event`, `--action`, `--step`, `--repo`, repeated `--env KEY=VALUE` (exported for the node child only) and the targets, checks that `node` and `gh` exist, then runs the module. Model the argument handling on an existing small helper such as `.agents/scripts/verify-brief-helper.sh`.
3. Add one sentence to `.agents/workflows/full-loop.md` "Runtime Testing Gate", after the Critical/High table, that names the helper for `.github/workflows/*` github-script changes.
4. Run the verification block below.

### Hazards and Compatibility

- **Concurrency/atomicity:** read-only GitHub access with no shared state; parallel runs do not interact.
- **Migration/rollback:** no stored state; deleting the files fully reverts the change.
- **Mixed-version/backward compatibility:** workflows whose script relies on Actions-only globals (`require` of the action's bundled modules, `exec`, `glob`) must fail with a clear message naming the missing global, not a silent pass. `context`, `github` and `core` are the supported surface.
- **Idempotency/retry:** the reads are idempotent; reruns give the same output for unchanged payloads.
- **Partial failure/recovery:** a `gh api` read failure for one target prints an error line for that target and exits non-zero after processing the rest, so evidence is never silently partial.

### Verification Before Dispatch

```bash
.agents/scripts/workflow-script-probe-helper.sh .github/workflows/issue-triage-gate-reusable.yml \
  --event issues --repo marcusquinn/aidevops --env AIDEVOPS_REPOSITORY=marcusquinn/aidevops \
  --env REDIRECT_LINK_SPAM=false 41455:fresh 41521:fresh 41527
# expect: #41455 adds not-posted-with-aidevops plus a request comment; #41521 adds origin:interactive and the generic tip; #41527 is a trusted bypass with no writes
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** the probe command proves the read-through and capture behaviour (all acceptance criteria except the docs line) and the read-only hazard: confirm that the three issues' timelines are unchanged after the run. `linters-local.sh --changed` covers ShellCheck/shfmt on the helper and markdownlint on `full-loop.md`. For the non-GET refusal, run the probe on a workflow step that calls `github.request('POST ...')`, or check the refusal branch in review.

### Files Scope

- `.agents/scripts/workflow-script-probe-helper.sh`
- `.agents/scripts/workflow-script-probe.mjs`
- `.agents/workflows/full-loop.md`

## Acceptance Criteria

- [ ] The helper replays a github-script step against live issue/PR payloads; reads are real and writes are captured, never sent
- [ ] Non-GET `github.request` routes are refused
- [ ] It emits one JSON line per target, suitable for `--testing` evidence
- [ ] `full-loop.md` Runtime Testing Gate points Critical/High workflow changes at it
