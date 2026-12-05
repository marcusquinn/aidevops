# Scheduler setup-failure suite claims macOS executability but dies in its second test there

## What

`.agents/scripts/tests/test-scheduler-setup-failure.sh` carries this claim in its own header
comment:

```text
# Override only host identity and external tools, never the setup dispatcher.
# This also makes the regression executable on non-systemd hosts and macOS.
```

The macOS half is false. The suite stubs `aidevops_systemd_host` but not `uname`, so on Darwin
the real platform branches run, and the second test dies:

```text
PASS: shared host-gate libraries preserve caller platform state and overrides
.agents/scripts/setup/modules/schedulers-linux.sh: line 573: print_warning: command not found
exit=127
```

`schedulers-linux.sh:573` is reached only on the non-Linux path and calls `print_warning`,
which is not defined in the context the test sources. Everything after the first assertion is
therefore unprotected on macOS: the suite reports a single `PASS` and then aborts.

This is pre-existing, not caused by any recent change. Verified by running both revisions from
one checkout with a `uname` that prints `Darwin` placed ahead of `PATH`:

```text
A. origin/main, simulated Darwin   -> dies at schedulers-linux.sh:573, exit 127
B. GH#41361 head, simulated Darwin -> dies at schedulers-linux.sh:573, exit 127
C. origin/main, real Linux host    -> all assertions pass
```

## Second, dependent gap

The block added by GH#41361 at the end of the file ("worker-watchdog backend follows the
shared resolver") is a separate subshell and does not stub `uname` either, unlike the sibling
cron block earlier in the file which does. `aidevops_scheduler_backend` switches on
`uname -s` before anything else (`platform-detect.sh:118`) and returns `launchd` on Darwin
without consulting `aidevops_systemd_host`, so that block's assertion would compare `launchd`
against `systemd` and fail.

It was left unfixed deliberately: the suite cannot reach that block on Darwin while the
earlier failure stands, so the stub alone would change nothing observable. Fix the earlier
failure and this stub in the same change, or the claim stays unenforced either way.
Discussion: GH#41363 review thread.

## Decision latitude

Either approach is acceptable; state which was chosen and why.

1. Make the Darwin path self-sufficient — ensure `print_warning` (and any sibling print
   helpers that branch reaches) is available in the context the test sources.
2. Have the test stub the print helpers it does not want to exercise, consistent with how it
   already stubs `print_info` and `print_error`.

Option 1 is preferable if the undefined call would also bite a real macOS `setup.sh` run; that
is worth checking while in the file, and if so it is a production defect rather than a test
defect and should be called out as such in the PR.

## Acceptance

1. The suite passes end to end under a `uname` reporting `Darwin`, with every `PASS` line
   printed, not just the first.
2. The suite still passes unchanged on Linux.
3. The GH#41361 block stubs `uname` like its sibling, so it exercises the systemd path rather
   than comparing against `launchd`.
4. The header comment's claim is enforced by an actual run rather than asserted in prose —
   either the suite is executed under a simulated Darwin in CI, or the claim is narrowed to
   what is really covered.
5. If the undefined `print_warning` is reachable from a real macOS `setup.sh` run, that is
   fixed too, or filed separately with evidence.

## Verification

Reproduce and confirm with the technique used above, which needs no macOS host:

```sh
work="$(mktemp -d)"; mkdir -p "$work/bin"
printf '#!/bin/sh\necho Darwin\n' > "$work/bin/uname"; chmod +x "$work/bin/uname"
PATH="$work/bin:$PATH" bash .agents/scripts/tests/test-scheduler-setup-failure.sh
```

Before the fix this stops after one `PASS` with exit 127. After the fix every `PASS` line must
appear and the exit status must be 0. Then run the suite normally to confirm Linux is
unaffected, and `.agents/scripts/linters-local.sh --changed` must exit 0.

A real macOS host is better evidence if one is available, but is not required to close this.

## Files

### Files Scope

- .agents/scripts/tests/test-scheduler-setup-failure.sh
- .agents/scripts/setup/modules/schedulers-linux.sh

### Where to look

- `.agents/scripts/tests/test-scheduler-setup-failure.sh` — the header claim, the existing
  stub set (`print_info`, `print_error`, `systemctl`, `crontab`), the sibling block that does
  stub `uname`, and the GH#41361 block at the end that does not.
- `.agents/scripts/setup/modules/schedulers-linux.sh` — the non-Linux branch that calls
  `print_warning`; locate it with `rg -n "print_warning" .agents/scripts/setup/modules/schedulers-linux.sh`.
- `.agents/scripts/platform-detect.sh` — `aidevops_scheduler_backend`, for why a Darwin
  `uname` short-circuits the host gate.

## Context

Found while verifying GH#41363 on a live systemd host. A CodeRabbit thread on that PR flagged
the missing `uname` stub; checking it showed the macOS claim was already false on `main` for an
unrelated and earlier reason, so the stub was routed here instead of patching that PR. The
scheduler-detection behaviour itself is verified and merged; this issue is only about the
suite's platform coverage.
