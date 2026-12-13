<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Skills & Cross-Tool

Import: `aidevops skill add <source>` (→ `*-skill.md` suffix)

**Discover**: `aidevops skills` or `/skills`. Subcommands: `search`, `browse`, `describe`, `categories`, `recommend`, `list [--imported]`

**Online registry** ([skills.sh](https://skills.sh/)):

```bash
aidevops skills search --registry "browser automation"
aidevops skills install vercel-labs/agent-browser@agent-browser
```

Local search with no results → `/skills` suggests the public registry automatically.

**Persistence**: `~/.aidevops/agents/`, tracked in `configs/skill-sources.json`. Daily auto-update. Only `custom/` and `draft/` survive `aidevops update`.

## Interrupted update: missing commands or workflow skills

Bundle activation can complete before the owning runtime disposes its update
operation. Disposal retains bounded child cleanup; it is not evidence that the
remaining registration steps completed. `aidevops update` checks registrations
even when the deployed version/SHA is already current.

For a read-only check, or recovery without rerunning setup or syncing projects:

```bash
bash ~/.aidevops/agents/scripts/command-registration-helper.sh verify
bash ~/.aidevops/agents/scripts/command-registration-helper.sh reconcile
```

The helper compares every source-backed OpenCode/Claude Code alias and enabled
Codex/Antigravity workflow pointer using the active bundle's renderers. It ignores
old process pins, honours per-runtime command opt-outs, preserves personal skill
overrides and non-regular alias entries, and regenerates only incomplete installed
integrations. Repeating recovery is a no-op once parity holds. Restart the runtime
to reload its command list. No project sync, service restart or release is run.

## Related

- `scripts/commands/add-skill.md` — Add a new skill
- `scripts/commands/skills.md` — Skills management
- `reference/services.md` — Services & Integrations index
