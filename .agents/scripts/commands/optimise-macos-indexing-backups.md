---
description: Audit and optionally apply safe macOS indexing and backup exclusions
agent: Build+
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

```bash
~/.aidevops/agents/scripts/optimise-indexing-backups-helper.sh macos scan $ARGUMENTS
```

## Modes

| Invocation | Result |
|------------|--------|
| `/optimise-macos-indexing-backups` | Dry-run audit of Spotlight, Time Machine, Backblaze, and high-churn paths |
| `/optimise-macos-indexing-backups --json` | Emit machine-readable recommendations |
| `/optimise-macos-indexing-backups --apply` | Apply only safe writable exclusions after explicit flag |
| `/optimise-macos-indexing-backups status` | Show last successful run and reminder state |

Default mode never requires sudo and never edits backup configs. Use `--apply` only after reviewing the dry-run output.

For a memory complaint, run the helper directly with `macos health --json`,
then `macos churn --days 2` and `macos spotlight` instead of passing those
verbs to `scan`. Compare service footprint, compression, swap trend and recent
uploads. Follow [Backblaze memory pressure](../../tools/terminal/optimise-macos-indexing-backups.md#backblaze-memory-pressure);
neither `scan` nor `--apply` authorizes service restarts or watchdog installation.

For CPU use beyond indexing and backups, start a separate read-only `/optimise-cpu` audit.
