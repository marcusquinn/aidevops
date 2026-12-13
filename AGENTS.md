<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# AI DevOps Framework - Developer Guide

<!-- AI-CONTEXT-START -->

## Quick Reference

- This guide is for contributors. `./setup.sh` deploys `.agents/AGENTS.md` to `~/.aidevops/agents/AGENTS.md` for users. Follow that shared guide for runtime, safety, Git and completion rules.
- Tasks: `TODO.md`; plans/PRDs: `todo/`. Before committing run `.agents/scripts/linters-local.sh --changed` including scoped ShellCheck. For explicitly authorized publication follow `.agents/workflows/release.md`.

**Before extending**: Read `.agents/aidevops/architecture.md` (design patterns, conventions, extension guide) and `.agents/aidevops/purpose.md` (value, ownership, and decision criteria).

<!-- AI-CONTEXT-END -->

## Contributing

- Setup: `.agents/aidevops/setup.md`. MCP development: `.agents/tools/build-mcp/build-mcp.md`; discovery, calls and CLIs: `.agents/tools/mcp-toolkit/mcporter.md`.
- Agents: `.agents/tools/build-agent/build-agent.md` and `.agents/tools/build-agent/agent-review.md`. Search `rg "pattern" .agents/` before adding guidance. Use placeholders and name secure storage in examples.

## Agent Design Principles

Keep instructions applicable to >80% of tasks inline; route the rest to specialists. Investigate over 50–100 instructions, never cut for count alone. Prefer stable search patterns or headings over non-authoritative examples.

Contributor rule: changes that add or expand always-loaded guidance (`AGENTS.md`,
`.agents/AGENTS.md`, `.agents/prompts/build.txt`) must prefer a short pointer plus a
reference/workflow document, keep `.agents/AGENTS.md` under the CI size ratchet,
and justify any intentional baseline increase in the PR body.

## Self-Assessment Protocol

For failures, corrections, contradictions, stale guidance, repeated friction or reusable success, preserve the outcome, cite evidence, classify scope/sensitivity and deduplicate. Fix and verify or route per `.agents/reference/self-improvement.md`.

## Search targets

Search keywords, AI-answer questions and search entities live in `context/keywords.md` and `context/keywords/` (standard: `~/.aidevops/agents/seo/keywords-standard.md`). Read them, or run `aidevops keywords brief`, before naming, copy, metadata, schema, media, social or PR work. If the files are missing in a clone, run `aidevops keywords sync`.
