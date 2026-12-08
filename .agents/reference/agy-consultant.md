<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Antigravity (`agy`) Consultant Subagent for OpenCode

OpenCode remains the primary session orchestrator and master history store (`opencode.db`), while `agy` (Antigravity CLI) is available as a subscription-backed, read-only consultant subagent for second opinions, DevOps/infrastructure strategy, architecture trade-offs, and cross-model review.

## Context-efficiency design

- **OpenCode V1:** `aidevops_agy_consult` sits behind `aidevops_on_demand`, adding only a single static one-line signature per turn (no dynamic quota text in prompts or schemas, preserving prompt-cache stability).
- **OpenCode V2:** deferred automatically by V2 Code Mode.
- **Local-only sessions:** blocked before execution (`local-only-tool-policy.mjs` + `assertLocalOnlyToolDestination`).
- **Bounded replies:** responses default to a 12,000-char cap and link the `agy` `transcript.jsonl` path when truncated.

## Quota awareness and tier routing

`agy_consultant.py` probes `agy usage --json` (zero tokens) and `agy models`, caching the result for 5 minutes in `~/.aidevops/.agent-workspace/tmp/agy-consultant-status.json` (`0600`):

- Below **10%** remaining in either 5-hour or weekly bucket (`AIDEVOPS_AGY_MIN_QUOTA=0.10`): marked unavailable; consultation refuses unless `force: true` is passed.
- Below **25%** remaining (`AIDEVOPS_AGY_STANDARD_QUOTA=0.25`): `thinking` requests downgrade automatically to `standard`.
- Canonical tiers resolve dynamically against `agy models` (with optional overrides `AIDEVOPS_AGY_MODEL_SIMPLE`, `AIDEVOPS_AGY_MODEL_STANDARD`, `AIDEVOPS_AGY_MODEL_THINKING`):
  - `simple` — fast/light Gemini model (e.g. `gemini-4-hydrogen-medium` / `low`)
  - `standard` — mid-tier Gemini model (e.g. `gemini-4-carbon-high` / `medium`)
  - `thinking` — flagship Gemini model (e.g. `gemini-4-neon-xhigh` / `high`)

## Main-agent seed alignment and internal subagents

When invoked from OpenCode, `aidevops_agy_consult` forwards the active session's main agent (`context.agent`, e.g. `Build+`, `SEO`, `Aidevops`, `Research`, `Business`, `Legal`, `Vault`) and workspace directory:

- Resolves the canonical domain seed file `~/.aidevops/agents/<slug>.md`.
- Passes `--agent aidevops-<slug>` when the installed Antigravity plugin exposes it as a `mainAgent: true` profile.
- Prepends a compact Turn-1 seed-instruction envelope pointing to the canonical domain file and read-only contract (`--mode plan`). Follow-up turns with `resume: "<conversation_id>"` omit the envelope to avoid redundant context.
- Because `agy --mode plan` runs Antigravity's native agent loop with the installed `aidevops` plugin, the consultant can spawn its own internal read-only subagents (`research`, `aidevops-*`) when helpful while OpenCode retains sole ownership of edits, git, and hooks.

## CLI usage

```bash
# Check installation, auth, 5h/weekly quota, and live tier->model resolution
~/.aidevops/agents/scripts/agy-consultant-helper.sh status --json

# Run a read-only consultation aligned to an OpenCode main agent
~/.aidevops/agents/scripts/agy-consultant-helper.sh consult \
  --tier thinking \
  --agent Aidevops \
  --cwd /path/to/worktree \
  --prompt "Review this deployment topology for failure modes"

# Continue the same consultant conversation without re-sending seed context
~/.aidevops/agents/scripts/agy-consultant-helper.sh consult \
  --resume <conversation_id> \
  --prompt "Compare option 2 against our rollback constraints"
```
