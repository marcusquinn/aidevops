<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Antigravity (`agy`) Consultant & Capability Subagent for OpenCode

OpenCode remains the primary session orchestrator and master history store (`opencode.db`), while `agy` (Antigravity CLI) is available as a subscription-backed subagent for:

- **Explicit requests** for Gemini, Antigravity, or Nano Banana.
- **Strongest-model / capability routing**, including Nano Banana (`image-generator`) image generation/editing using Antigravity's subscription allowance (`mode: "image"`).
- **Model council debates**: parallel or multi-turn (`--resume`) adversarial reviews combining OpenCode's model with Antigravity Gemini (`gemini-4-neon/carbon/hydrogen`) and/or third-party models (`claude-opus-5-5-*` / `claude-sonnet-5-5-*`).
- **Quota-pool balancing**: probing `agy usage --json` (zero tokens) and routing via `provider_group: "auto" | "gemini" | "third_party"` to whichever subscription allowance bucket has healthier headroom.

## Context-efficiency design

- **OpenCode V1:** `aidevops_agy_consult` sits behind `aidevops_on_demand`, adding only a single static one-line signature per turn (no dynamic quota text in prompts or schemas, preserving prompt-cache stability).
- **OpenCode V2:** deferred automatically by V2 Code Mode.
- **Local-only sessions:** blocked before execution (`local-only-tool-policy.mjs` + `assertLocalOnlyToolDestination`).
- **Bounded replies:** responses default to a 12,000-char cap and link the `agy` `transcript.jsonl` path when truncated.

## Quota awareness and dual-pool tier routing

`agy_consultant.py` probes `agy usage --json` (zero tokens) and `agy models`, caching the result for 5 minutes in `~/.aidevops/.agent-workspace/tmp/agy-consultant-status.json` (`0600`):

- Below **10%** remaining in either 5-hour or weekly bucket (`AIDEVOPS_AGY_MIN_QUOTA=0.10`): marked unavailable for that pool; consultation refuses unless `force: true` is passed.
- Below **25%** remaining (`AIDEVOPS_AGY_STANDARD_QUOTA=0.25`): `thinking` requests downgrade automatically to `standard`.
- `provider_group` selects the Antigravity quota pool:
  - `gemini` (default) — resolves `simple`/`standard`/`thinking` against live Gemini models (`AIDEVOPS_AGY_MODEL_<TIER>` overrides): e.g. `gemini-helium-medium`, `gemini-4-carbon-high` (with `gemini-helium-high` fallback), `gemini-4-neon-xhigh`.
  - `third_party` — resolves tiers against Antigravity's Claude/GPT pool (`AIDEVOPS_AGY_3P_MODEL_<TIER>` overrides): e.g. `claude-sonnet-5-5-low`, `claude-sonnet-5-5-high`, `claude-opus-5-5-high`.
  - `auto` — picks whichever pool has higher remaining quota above the floor (for `mode: "image"`, stays on `gemini`).

## Capability modes & built-in Antigravity subagents

When invoked from OpenCode, `aidevops_agy_consult` forwards the active session's main agent (`context.agent`) and workspace directory:

- **`mode: "consult"` (default):** strictly read-only (`--mode plan`). Uses `--agent aidevops-build-plus` when the installed Antigravity plugin exposes it as `mainAgent: true` (lean ~13.8K context with 20 `aidevops-*` specialist subagents). Pass `default_agent: true` (`--default-agent`) to run Antigravity's default agent (~16.7K) when built-in `research` is needed — custom `mainAgent` profiles cannot invoke Antigravity's built-in `research` or `image-generator` subagents.
- **`mode: "image"` (Nano Banana):** always runs Antigravity's default agent (`--mode accept-edits`, scoped strictly to image generation/editing — no repo source edits or git writes) so built-in `image-generator` (Nano Banana) can create or edit images under your Antigravity allowance and return the saved file paths (optionally into `output_dir`).
- **Multi-turn council debates:** pass `resume: "<conversation_id>"` on follow-up turns to omit the Turn-1 seed envelope and keep context lean.

## CLI usage

```bash
# Check installation, auth, dual-pool 5h/weekly quotas, and live tier->model mappings
~/.aidevops/agents/scripts/agy-consultant-helper.sh status --json

# Read-only consultation rotating automatically to the healthier Antigravity quota pool
~/.aidevops/agents/scripts/agy-consultant-helper.sh consult \
  --tier thinking \
  --provider-group auto \
  --agent Aidevops \
  --cwd /path/to/worktree \
  --prompt "Review this deployment topology for failure modes"

# Nano Banana image generation using Antigravity subscription allowance
~/.aidevops/agents/scripts/agy-consultant-helper.sh consult \
  --mode image \
  --output-dir /path/to/assets \
  --prompt "Clean minimalist technical architecture diagram for dark theme"

# Continue a council debate turn without re-sending seed context
~/.aidevops/agents/scripts/agy-consultant-helper.sh consult \
  --resume <conversation_id> \
  --prompt "Challenge option 2 against our rollback constraints"
```

## Headless worker dispatch (`headless-runtime-helper.sh`)

Antigravity (`agy`) is supported both as a first-class virtual provider in `model-routing-table.json` and via explicit `--runtime agy` or opt-in exhaustion fallback:

- **First-class virtual providers:** list `agy-3p/<model>` (Antigravity `third_party` Claude/GPT pool, e.g. `agy-3p/claude-sonnet-5-5-medium`) and `agy-gemini/<model>` (Antigravity `gemini` pool, e.g. `agy-gemini/gemini-helium-medium`, `agy-gemini/gemini-4-carbon-high`) directly in `tiers.<tier>.models`. When `agy` is installed and authenticated with quota above the floor, `headless-runtime-helper.sh` automatically selects `agy` (with `--no-server` isolation and zero-token preflight/canary checks) and rotates alongside OpenCode providers via `provider_quota_pacing.py` (`selection_policy: "budget_paced"`). When `agy` is uninstalled or below floor, those candidates are skipped cleanly.
- **Explicit runtime:** pass `--runtime agy` (alias `antigravity`) to `headless-runtime-helper.sh run`. Runs a zero-token preflight via `agy_consultant.py`, resolves the live tier model across `AIDEVOPS_AGY_PROVIDER_GROUP` (default `auto` — rotates across `gemini` and `third_party` pools), streams NDJSON (`--output-format stream-json`), passes `--no-server` for `worker`/`pulse` isolation (override via `AIDEVOPS_AGY_NO_SERVER=0`), stages large prompts via `--add-dir`, and isolates `AIDEVOPS_SESSION_BUS_DISABLE=1` and OpenCode session env.
- **Opt-in OpenCode exhaustion fallback:** set `AIDEVOPS_HEADLESS_AGY_FALLBACK=1` so `worker`/`pulse` runs whose OpenCode providers are all backed off or exhausted (exit `75`) automatically fall back to quota-checked `--runtime agy`.
- **Trust boundaries:** all paths fail closed (exit `64` / excluded in selection) under `AIDEVOPS_RUNTIME_POLICY=local-only`, `--private-workload`, or restricted vault prompt metadata; public `triage` and `model-replay` remain OpenCode-only.
