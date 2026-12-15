<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
# Worktree retirement: no process census (GH#41439)

Worktree retirement no longer inspects processes. There is no process cwd or
open-file census, no `cwd-visibility-degraded` refusal and no privileged
inspector. This page replaces the former CWD-visibility contract; the filename is
kept so existing links resolve.

## Contract

| Tree class | Retires on |
| --- | --- |
| Pulse and worker trees | Registry evidence: recorded runs ended, admission closed, archive snapshot unchanged, inode/marker binding intact. See [worktree-registry.md](worktree-registry.md) |
| Interactive trees | The owner's explicit request. Nothing retires an interactive tree automatically because a process is or is not observed in it |
| Never-owned, legacy and foreign trees | Their own age, ownership, work-preservation or reconstructibility checks; none reads `/proc` or runs `lsof` |

Recorded-identity checks remain: `require_ended` and `recorded_process_status`
compare the registry's recorded PID, start time and boot identity. They read only
recorded PIDs, never enumerate other processes and never inspect another
process's cwd or file descriptors.

Unregistered writers are not inferred from cwd. A write after archiving changes
the snapshot comparison and retains the tree. A session that has `cd`'d into a
tree it no longer owns is the owner's responsibility; the owner should leave the
directory before requesting removal.

## Removed

- `worktree-process-providers.sh`, `worktree-process-policy.sh`, the
  `worktree_process_*.py` modules, `worktree_census_resolution.py` and
  `worktree-cwd-inspect.py`.
- `worker_lifecycle.protected_proc` and the removed observation-era `/proc` and
  `lsof` checks.
- The `linux-procfs-runtime-check.sh` procfs census mode. `--sudo-session`
  (GH#39130, used by `workflows/full-loop.md`) is a separate tool and stays.
- `unreadable-processes` and the root-inspector advisory in storage cleanup.

`AIDEVOPS_PROTECTED_PROC_INSPECTION` is now a no-op. Setting or unsetting it
changes nothing.

## Operator cleanup (optional)

If you installed the root inspector for an earlier release, nothing reads it any
more. You may delete:

1. The sudoers rule that allows `/usr/local/libexec/aidevops-worktree-cwd-inspect`
   (for example a file under `/etc/sudoers.d/`; edit with `visudo`).
2. The installed executable `/usr/local/libexec/aidevops-worktree-cwd-inspect`.
3. `AIDEVOPS_PROTECTED_PROC_INSPECTION` from service units or shell profiles.

Leaving them in place is harmless. A normal `setup.sh` deploy
leaves stale copies of deleted scripts under `~/.aidevops/agents/scripts/`;
they are unreferenced. `setup.sh --clean` removes them.
