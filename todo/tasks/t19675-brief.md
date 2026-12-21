# t19675: test: keep four shell suites hermetic to the host PATH, Git shim and XDG cache

## Origin

- Created: 2026-12-21
- Created by: interactive session, at the operator's request
- Target repository: marcusquinn/aidevops
- Conversation context: while verifying GH#43436, `affected-tests-helper.sh --compare-base` reported five suites that fail identically on base and head on a NixOS 26.05 host running inside an OpenCode 2 session. CI passes them. Four have a host-environment leak in the test fixture; this task fixes those four. The fifth (`test-canonical-git-command-guard.sh`, capture guard) is tracked in GH#43439 because it touches a trust boundary.

## What

Make four suites independent of the host layout and of variables an aidevops install or an OpenCode 2 session exports, without changing any product script.

| Suite | Failure on the host | Cause |
| --- | --- | --- |
| `test-interactive-start-helper.sh` | `dirname: command not found`, then `FAIL SCRIPT_DIR fallback failed when sibling helpers are absent from PATH` | The GH#41840 case runs with `PATH=<isolated>:/usr/bin:/bin`. On NixOS coreutils live in the system profile, so the FHS dirs hold no `dirname`. |
| `test-pulse-path-precedence.sh` | `BLOCKED: native Git unavailable on PATH`, `FAIL: complexity-scan-runner.sh initial=configured` | The child shell sets PATH to fake operator dirs plus the daemon fallback; `runtime-env.sh` then cannot resolve native Git where it is not under the FHS fallback dirs. The suite asserts PATH composition, not Git discovery. |
| `test-local-branch-cleanup-helper.sh` | exit 42, `BLOCKED by canonical Git guard: ... 'git init': inherited Git environment redirects the repository` | Fixture `git` calls resolve to the aidevops Git shim whenever it leads PATH; the suite exports `GIT_CONFIG_GLOBAL`, which the guard rightly refuses for `git init`. The file header already says fixtures must bypass the wrapper and resolves `TEST_NATIVE_GIT`, but the calls do not use it. |
| `test-full-loop-merge.sh` (`test-full-loop-merge-cases.sh`) | 4 failures in `stale gh cache 401` | The case seeds `$HOME/.cache/gh`, and `run_merge_execute` overrides HOME, but an inherited `XDG_CACHE_HOME` (set by OpenCode 2 and many desktops) or `GH_CACHE_DIR` makes `gh-merge-cache-remediation-lib.sh` look elsewhere. The product resolution order is correct. |

## How

1. `.agents/scripts/tests/test-interactive-start-helper.sh` (GH#41840 block, around line 343): replace the hand-built `isolated-tools` dir and `/usr/bin:/bin` with `test_path_sandbox` from `.agents/scripts/tests/lib/test-path-sandbox-lib.sh` (pattern: `test-file-discovery-readiness.sh`), naming the tools the helper and stubs need. Sibling helper scripts stay absent from PATH.
2. `.agents/scripts/tests/test-pulse-path-precedence.sh`: resolve native Git once from the host PATH with `aidevops_resolve_native_git` (pattern: `test-canonical-git-command-guard.sh:38`) and pass it to each child shell as `AIDEVOPS_REAL_GIT_BIN`, the supported override.
3. `.agents/scripts/tests/test-local-branch-cleanup-helper.sh`: route the suite's own fixture `git` calls to `$TEST_NATIVE_GIT` through a test-local function. Helper invocations keep their PATH-resolved Git.
4. `.agents/scripts/tests/test-full-loop-merge-cases.sh` `run_merge_execute`: drop `XDG_CACHE_HOME` and `GH_CACHE_DIR` from the runner env (`env -u`, as `test-full-loop-merge.sh` already does for `XDG_CONFIG_HOME`).

### Files Scope

- .agents/scripts/tests/test-interactive-start-helper.sh
- .agents/scripts/tests/test-pulse-path-precedence.sh
- .agents/scripts/tests/test-local-branch-cleanup-helper.sh
- .agents/scripts/tests/test-full-loop-merge-cases.sh

## Acceptance

1. All four suites pass on a NixOS host inside an OpenCode 2 session, from a linked worktree.
2. They still pass on Ubuntu CI (no assertion removed or weakened).
3. No product script changes.

## Verification

- `bash .agents/scripts/tests/test-interactive-start-helper.sh`
- `bash .agents/scripts/tests/test-pulse-path-precedence.sh`
- `bash .agents/scripts/tests/test-local-branch-cleanup-helper.sh`
- `bash .agents/scripts/tests/test-full-loop-merge.sh`
- `shellcheck` on the four files; `.agents/scripts/linters-local.sh --changed`
