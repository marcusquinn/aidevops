## What

Let configured maintainers file issues from chat without the review hold. Add `broker.issues.maintainers` (Nextcloud user IDs). When everyone whose mention started the turn is a maintainer, `POST /v1/issues` leaves off `hold-for-review` and adds `broker.issues.maintainerLabels` (default `["auto-dispatch"]`), because a maintainer filing an implementation issue is the approval to implement it. The request body may send `"hold": true` to keep the hold anyway. Everyone else's requests stay held, as now.

## Why

Observed in a deployment: a maintainer confirmed an issue in chat, the broker filed it with `hold-for-review`, and the maintainer then had to remove the label by hand on GitHub. The agent correctly said it could not remove the label itself. The hold exists so maintainers can triage requests from non-maintainers; holding a maintainer's own confirmed request adds a manual step with no review value.

## How

- `.agents/scripts/chat-agent-broker-issues.mjs`: `IssueDesk.create()` decides `held` from `turn.mentions` (Talk actor IDs from the server, never from the model) against `cfg.maintainers`; set labels and the footer line from that; return `held` in the response. Keep `FORBIDDEN` filtering for `labels`, and allow only `maintainerLabels` to add dispatch labels.
- `.agents/scripts/chat-agent-broker.mjs`: `scopeInfo` reports `issues.maintainerFiling` (whether this turn's issues would skip the hold).
- `.agents/scripts/chat-agent-broker-prompt.mjs`: describe the hold rule and the `hold` field.
- `.agents/services/communications/chat-agent.md`: document `maintainers`, `maintainerLabels` and `hold`.

## Files Scope

- `.agents/scripts/chat-agent-broker-issues.mjs`
- `.agents/scripts/chat-agent-broker.mjs`
- `.agents/scripts/chat-agent-broker-prompt.mjs`
- `.agents/services/communications/chat-agent.md`

## Acceptance criteria

- With a maintainer as the only requester: no `hold-for-review`, `maintainerLabels` applied, footer says it was filed by a maintainer.
- With any non-maintainer requester, or `"hold": true`: unchanged held behaviour.
- With no `maintainers` configured: unchanged behaviour.
- `node --check` passes; `qlty smells` reports no new smells on changed files.

## Verification

Import `IssueDesk` with a stubbed `gh` path (or a dry-run of label computation) and check the label sets for the three cases above; then file one real issue from a maintainer turn in a deployment and confirm its labels.
