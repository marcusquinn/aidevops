# An interrupted routines re-scaffold permanently disables every routine

## What

`_write_todo_md` in `.agents/scripts/init-routines-helper.sh:55-139` rewrites the live
routines registry in place, with no atomic write:

- `:64` reads the existing `## User Routines` tail into a shell variable with `awk`.
- `:72` `cat >"${repo_path}/TODO.md"` — **truncates the live file immediately**.
- `:113` appends one core-routine line per iteration with `printf >>`.
- `:121` appends the preserved tail back with a single `printf`.

Between `:72` and `:121` the registry on disk is structurally invalid. If the process is
killed or fails anywhere in that window, the file stays invalid permanently, because nothing
re-runs the generator to completion and nothing detects the damage.

This is not hypothetical. On the reporting host the local routines repo's `TODO.md`
(registered under purpose `routines`, slug `local/<routines-repo>`) was left at
4097 bytes, ending mid-word:

```text
- [ ] r002 Monthly content c
```

`git diff` against the scaffold commit shows `:113` completed through r924, then the single
`:121` tail write was cut off inside the `r002` example line, losing the rest of that line,
the closing `-->`, the blank line, the `## Tasks` heading and its comment.

The same function already knows the correct pattern: `:487` uses `tmp_json=$(mktemp)` for
JSON output. Only the registry rewrite is unprotected.

## Why it matters

`_routine_extract_section` in `.agents/scripts/pulse-routines.sh:1118-1190` validates the
whole file before dispatching anything, deliberately, so partial files cannot partially
dispatch. A truncated file fails two independent conditions:

- `:1176-1178` — the dedicated layout must reach phase 3, which only
  `_routine_dedicated_heading_transition` (`:1092-1102`) grants on `## Tasks`. Missing
  heading leaves `dedicated_phase=2`, so `structure_error=1`.
- `:1185` — an unterminated `<!--` leaves `_RML_IN_COMMENT=1`, which also returns 1.

Either alone makes `evaluate_routines` (`:1517-1524`) skip the entire registry. Measured on
the host with the framework's own validator:

```text
canonical-broken:  rc=1 routine_lines=0
worktree-repaired: rc=0 routine_lines=24
rc_meaning: 0=valid 1=malformed_or_duplicate 2=no_registry
```

So one interrupted re-scaffold silently stopped all 24 core routines. `pulse.log` carries the
consequence 800 times:

```text
[pulse-wrapper] evaluate_routines: local/<routines-repo> TODO.md has a duplicate or malformed routines registry, or routine lines outside it — skipping
```

`routines-health-helper.sh explain` on the same host reported `r920 memory audit: stale
(964h ago)` — roughly 40 days — so the registry had been rejected since late October and was
re-broken on 2026-12-03 at 20:25. Routines that survived did so only because `setup.sh`
installs independent systemd timers for some of them; the rest simply never ran.

## Change requested

1. Make the registry rewrite atomic. Build the new content in a temp file in the same
   directory and `mv` it over `TODO.md` only after it is complete, so an interrupted run
   leaves the previous valid file untouched. Follow the existing `mktemp` usage at `:487`.
2. Validate before replacing. The generated content must satisfy the same contract the
   scheduler enforces, so a generator bug cannot publish a file pulse will reject. Reuse
   `_routine_extract_section` rather than duplicating its rules; if sourcing
   `pulse-routines.sh` from the generator is not acceptable, factor the validator into a
   small shared library both can source, and say so in the PR.
3. Preserve the tail safely. `:64`'s `awk` capture must not be the only copy of user content
   while the destination is already truncated; with an atomic write this follows naturally.
4. Fail loudly. If the generated file does not validate, leave the existing file in place and
   exit non-zero with the reason, rather than publishing a file that disables scheduling.

## Acceptance

1. Killing the generator at any point during `_write_todo_md` leaves the pre-existing
   `TODO.md` byte-identical, and the registry still validates.
2. A successful run produces a file for which `_routine_extract_section` returns 0 and
   extracts every enabled routine.
3. If the generated content would not validate, the command exits non-zero, prints the cause,
   and does not modify `TODO.md`.
4. Existing behaviour is retained: user routines and the `## Tasks` section survive a
   re-scaffold verbatim, and per-routine enabled/disabled state is still carried over from
   the previous file (`:68`, `:100-112`).
5. A brand-new repo still gets the seeded placeholder tail (`:123-136`).

## Verification

- Add a regression test that truncates or kills the write mid-way and asserts the original
  file survives. `.agents/scripts/tests/test-init-routines-readonly-guard.sh` is the existing
  harness for this script and the natural place to extend.
- Assert the generated file against `_routine_extract_section` directly, as the host check
  above did: expect `rc=0` and a routine count equal to the number of enabled entries.
- Exercise the three preservation paths: existing tail reused, absent tail seeded, and
  enabled/disabled state carried over.
- `.agents/scripts/linters-local.sh --changed` must exit 0.
- Runtime: run the scaffold against a scratch copy of a routines repo, confirm the file
  validates, then confirm `evaluate_routines` no longer logs the skip line.

## Files

### Files Scope

- .agents/scripts/init-routines-helper.sh
- .agents/scripts/pulse-routines.sh
- .agents/scripts/tests/test-init-routines-readonly-guard.sh

### Where to look

- `.agents/scripts/init-routines-helper.sh:55-139` — the rewrite; `:487` — the atomic pattern
  already used for JSON in the same file.
- `.agents/scripts/pulse-routines.sh:1092-1102` — heading sequence;
  `:1118-1190` — the validator and its return codes; `:1517-1524` — the skip.
- `.agents/scripts/routines/core-routines.sh:17-45` — seed entries and the
  `id|enabled|title|schedule|estimate|script|type|timezone` format.

Line numbers are at commit `8855a9d68f`. Re-read each range before editing.

## Context

Detection of this damage and the missing operator diagnostic are filed separately as siblings
of this issue; fixing the write is the root cause and should land first. GH#34169 established
that an absent registry is normal and must stay quiet, which is why the malformed case is only
a log line today.
