# A rejected routines registry stops every routine with no alert, and the health tool disagrees

## What

When `_routine_extract_section` rejects a routines registry, `evaluate_routines` writes one
log line and continues (`.agents/scripts/pulse-routines.sh:1517-1524`):

```sh
elif [[ "$extract_rc" -ne 0 ]]; then
	echo "[pulse-wrapper] evaluate_routines: ${_routine_slug} TODO.md has a duplicate or malformed routines registry, or routine lines outside it — skipping" >>"$LOGFILE"
	continue
fi
```

That is the entire response to "every scheduled operation in this repo is now disabled".
There is no alert, no escalation, no self-healing, and no surfaced state. On the reporting
host the line appears **800 times** in `pulse.log` while all 24 core routines silently did
not run, for roughly six weeks.

Worse, the designated health tool reports the opposite. `routines-health-helper.sh explain`
on the same host, with the registry being rejected on every cycle:

```text
Routine scheduler health
- Platform: Linux
- Enabled routines: 24
- r920 memory audit: stale (964h ago)
- Scheduler: systemd pulse not active or unavailable
```

It counts 24 enabled routines from the same file the scheduler refuses to parse, so an
operator checking health is told the registry is fine. The only true signal, `r920 ... stale
(964h ago)`, is reported as a per-routine staleness fact rather than as the systemic cause.
The two components disagree because they parse the file with different rules: the helper
counts routine-shaped lines, while `_routine_extract_section` enforces the full document
contract.

## Why it matters

The failure is silent, total, and persistent. Nothing escalates, so it is only found by
reading `pulse.log` or noticing a second-order symptom. On the reporting host the undetected
window was about six weeks, and the routines that kept working did so only because
`setup.sh` installs independent systemd timers for a subset of them.

A malformed registry is categorically different from the case GH#34169 deliberately
silenced. GH#34169 made an *absent* registry quiet, because most repos have none — that is
why `_routine_extract_section` returns 2 for "no registry and no routine lines"
(`:1182-1184`) and 1 only for genuine malformation. Return code 1 means "this repo intends to
schedule work and cannot", which deserves a different response from a log line.

## Change requested

1. Surface the rejection. A registry that returns 1 must produce operator-visible state, not
   only a log line: report it through the same channel other pulse health problems use, and
   include the repo slug and the specific reason. Prefer an existing mechanism over a new
   one — find how comparable pulse failures are escalated and follow it.
2. Make the reason specific. The current message lists four possible causes at once
   ("duplicate or malformed routines registry, or routine lines outside it"). The validator
   already distinguishes duplicate headings, unexpected heading order, unterminated comment,
   unclosed fence and stray routine lines; report which one, with the offending line number.
   That alone turns a six-week mystery into a one-line fix.
3. Do not spam. 800 identical lines is its own defect. Log the transition and periodic
   reminders, not one line per cycle per repo.
4. Reconcile the health tool. `routines-health-helper.sh check/explain` must use the same
   validator as the scheduler and report a rejected registry as the headline finding, instead
   of counting enabled routines the scheduler will never dispatch. Reuse
   `_routine_extract_section` rather than duplicating its rules; if sourcing is awkward,
   factor it into a shared library both can source.
5. Consider safe self-healing, but only where it cannot lose user content. The sibling issue
   makes the generator write atomically, which prevents recurrence; a repair path here is
   optional and must never rewrite a user's registry without explicit intent. If
   `repair-safe` gains a registry case, keep it strictly additive and evidence-gated.

## Acceptance

1. With a malformed registry, pulse produces operator-visible state naming the repo and the
   specific structural cause, through an existing escalation channel.
2. The log records the onset and bounded reminders, not one line per cycle.
3. `routines-health-helper.sh check` and `explain` report a rejected registry as a failure for
   that repo, and do not present a routine count as healthy state while the scheduler is
   rejecting the file. `--json` reflects the same conclusion.
4. GH#34169 behaviour is preserved exactly: a repo with no registry and no routine-shaped
   lines stays silent in both tools.
5. A valid registry produces no new noise.

## Verification

- `.agents/scripts/tests/test-routines-health-helper.sh` is the existing harness for the
  health tool; extend it with a malformed-registry fixture and assert the new conclusion in
  both text and `--json`.
- Pulse side: `.agents/scripts/tests/test-pulse-routines-selector.sh` and
  `test-pulse-routines-cron-extraction.sh` cover registry parsing; add cases asserting the
  specific cause is reported and that repeated cycles do not re-log every time.
- Reproduce the real shape by truncating a fixture exactly as observed: drop the closing
  `-->` and the `## Tasks` heading, which triggers both `:1176` and `:1185`.
- Confirm the no-registry path still returns 2 and stays silent.
- `.agents/scripts/linters-local.sh --changed` must exit 0.

## Files

### Files Scope

- .agents/scripts/pulse-routines.sh
- .agents/scripts/routines-health-helper.sh
- .agents/scripts/tests/test-routines-health-helper.sh
- .agents/scripts/tests/test-pulse-routines-selector.sh

### Where to look

- `.agents/scripts/pulse-routines.sh:1118-1190` — the validator, its distinct error
  conditions and return codes; `:1517-1524` — the one-line skip.
- `.agents/scripts/routines-health-helper.sh` — `check`, `explain`, `repair-safe` and the
  routine counting that currently disagrees with the scheduler.
- `.agents/reference/routines.md` — operator-facing documentation; update if the reported
  state changes.

Line numbers are at commit `8855a9d68f`. Re-read each range before editing.

## Context

Observed on a host where an interrupted re-scaffold truncated the registry; the root cause of
the truncation is filed separately and should land first. GH#34169 is the issue that
deliberately silenced the absent-registry case and must not be regressed.
