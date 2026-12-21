# t19677: fix: resolve bash from PATH in three Python helpers instead of hardcoding /bin/bash

## Origin

- Created: 2026-12-21
- Created by: interactive session, at the operator's request ("update aidevops")
- Target repository: marcusquinn/aidevops
- Conversation context: `aidevops update` reports v3.39.460 as current, but OpenCode V2 2.6.6 stays staged and never activates. Every auto-update run since the stage logs `OpenCode V2: [Errno 2] No such file or directory: '/bin/bash'` followed by `OpenCode V2 update pending`. The host is NixOS 26.05, where neither `/bin/bash` nor `/usr/bin/bash` exists; bash is on PATH via the system profile. The same applies to any non-FHS layout that provides bash only through PATH.

## What

Three Python helpers execute the literal path `/bin/bash`. Resolve bash from PATH instead, using the pattern the other helpers already use (`worktree_archive_prune.py:59`, `credential_inventory_view.py:26`, `worktree_recovery_*.py`): `shutil.which("bash")`, failing closed with a clear message when it is absent. No distro-specific fallback paths.

| File | Effect of the hardcoded path on a host without `/bin/bash` |
| --- | --- |
| `.agents/scripts/opencode_v2_channel.py` `activate()` (lines ~68 and ~78) | Staged OpenCode V2 updates never activate; `aidevops update` and every auto-update cycle report `update pending`. |
| `.agents/scripts/jev-pilot.py` `scan_request()` (line ~36) | The prompt-guard scan always fails, so every request is rejected as unscanned. |
| `.agents/scripts/buzz_doctor_worktrees.py` `run_worktree_helper()` (line ~59) | Buzz doctor worktree checks always report a helper error. |

## How

1. `opencode_v2_channel.py`: resolve `bash = shutil.which("bash")` once in `activate()`; raise `FileNotFoundError("OpenCode V2 activation requires bash on PATH")` when it is None, before any service or rotation step. Use it for both the guard and the restart call. Keep the existing `nosec` rationale accurate.
2. `jev-pilot.py`: resolve bash with `shutil.which`; return False (scan unavailable, fail closed) when absent.
3. `buzz_doctor_worktrees.py`: resolve bash with `shutil.which`; return `127, "", "bash unavailable"` when absent, matching the existing missing-helper return.
4. `.agents/scripts/tests/test-jev-pilot.py:156`: assert the argv uses the PATH-resolved bash, not the literal `/bin/bash`.

### Files Scope

- .agents/scripts/opencode_v2_channel.py
- .agents/scripts/jev-pilot.py
- .agents/scripts/buzz_doctor_worktrees.py
- .agents/scripts/tests/test-jev-pilot.py

## Acceptance

1. No Python helper under `.agents/scripts/` (tests excluded) passes the literal `/bin/bash` as an executable.
2. On a host without `/bin/bash`, `opencode_v2_channel.py update` reaches the activation guard instead of failing with `ENOENT`.
3. FHS Linux and macOS behaviour is unchanged (bash is still found on PATH there).

## Verification

- `python3 -m pytest .agents/scripts/tests/test-jev-pilot.py` (or `python3 .agents/scripts/tests/test-jev-pilot.py`)
- `git grep -n '"/bin/bash"' -- '.agents/scripts/*.py' ':!.agents/scripts/tests/*'` returns nothing
- A run of the activation guard in a container without `/bin/bash` and with bash on PATH
- `.agents/scripts/linters-local.sh --changed`
