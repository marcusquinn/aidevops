# t19677: fix: resolve bash from PATH in three Python helpers instead of hardcoding /bin/bash

## Origin

- Created: 2026-12-21
- Created by: interactive session, at the operator's request ("update aidevops")
- Target repository: marcusquinn/aidevops
- Conversation context: `aidevops update` reports v3.39.460 as current, but OpenCode V2 2.6.6 stays staged and never activates. Every auto-update run since the stage logs `OpenCode V2: [Errno 2] No such file or directory: '/bin/bash'` followed by `OpenCode V2 update pending`. The host is NixOS 26.05, where neither `/bin/bash` nor `/usr/bin/bash` exists; bash is on PATH via the system profile. The same applies to any non-FHS layout that provides bash only through PATH.

## What

Three Python helpers execute the literal path `/bin/bash`. Resolve bash through `trusted_executable("bash")` from `.agents/scripts/trusted_executable.py` instead, failing closed with a clear message when it returns None. That resolver searches PATH plus the platform default path and accepts only a root-controlled executable, with no distro-specific roots: it finds `/run/current-system/sw/bin/bash` on NixOS and still `/bin/bash` on macOS and FHS Linux, and it never runs a user-planted bash. (Review revision: the first version used `shutil.which`, which does not verify provenance and could switch macOS to a user-owned Homebrew bash.)

| File | Effect of the hardcoded path on a host without `/bin/bash` |
| --- | --- |
| `.agents/scripts/opencode_v2_channel.py` `activate()` (lines ~68 and ~78) | Staged OpenCode V2 updates never activate; `aidevops update` and every auto-update cycle report `update pending`. |
| `.agents/scripts/jev-pilot.py` `scan_request()` (line ~36) | The prompt-guard scan always fails, so every request is rejected as unscanned. |
| `.agents/scripts/buzz_doctor_worktrees.py` `run_worktree_helper()` (line ~59) | Buzz doctor worktree checks always report a helper error. |

## How

1. `opencode_v2_channel.py`: resolve `bash = trusted_executable("bash")` once in `activate()`; raise `FileNotFoundError` when it is None, before any service or rotation step. Use it for both the guard and the restart call. Keep the existing `nosec` rationale accurate.
2. `jev-pilot.py`: resolve bash with `trusted_executable`; return False (scan unavailable, fail closed) when absent.
3. `buzz_doctor_worktrees.py`: resolve bash with `trusted_executable`; return 127 when absent, matching the existing missing-helper return.
4. `.agents/scripts/tests/test-jev-pilot.py`: assert the argv uses the resolved bash, not the literal `/bin/bash`, and that no subprocess runs when no trusted bash exists.

### Files Scope

- .agents/scripts/opencode_v2_channel.py
- .agents/scripts/jev-pilot.py
- .agents/scripts/buzz_doctor_worktrees.py
- .agents/scripts/tests/test-jev-pilot.py

## Acceptance

1. None of the three helpers executes `/bin/bash` without first resolving it. Out of scope: `spawn_profile.py` and `tabby_shell_resolver.py`, which already try a PATH lookup and keep `/bin/bash` only as a later fallback candidate.
2. On a host without `/bin/bash`, `opencode_v2_channel.py update` reaches the activation guard instead of failing with `ENOENT`.
3. FHS Linux and macOS behaviour is unchanged (the root-owned `/bin/bash` or `/usr/bin/bash` is still selected there).

## Verification

- `python3 .agents/scripts/tests/test-jev-pilot.py`
- `git grep -n '"/bin/bash"' -- .agents/scripts/opencode_v2_channel.py .agents/scripts/jev-pilot.py .agents/scripts/buzz_doctor_worktrees.py` returns nothing
- A run of the activation guard on a host without `/bin/bash`
- `.agents/scripts/linters-local.sh --changed`
