# `aidevops check-routines` is documented in always-loaded guidance but absent from the CLI

## What

`.agents/AGENTS.md` lists `check-routines` in its Quick Reference command set:

```text
- CLI: `aidevops [init|update|status|repos|skills|features|check-workflows|sync-workflows|badges|metrics|knowledge|circuit-breaker]`.
```

The deployed CLI rejects it:

```text
$ aidevops check-routines
[ERROR] Unknown command: check-routines

AI DevOps Framework CLI v3.39.330
```

The help output offers `init-routines` (scaffold the routines repo) but no routine health or
check command. The actual diagnostic exists as a script,
`.agents/scripts/routines-health-helper.sh` (`check`, `explain`, `repair-safe`), which is not
reachable through `aidevops`.

Note that the same Quick Reference line also advertises `check-workflows` and
`sync-workflows`; verify each name in that list against the CLI rather than assuming only
`check-routines` is wrong.

## Why it matters

This is the documented entry point for exactly the failure mode that went undetected on the
reporting host for roughly six weeks: a malformed routines registry caused pulse to skip all
24 core routines on every cycle, logging the same line 800 times. An operator following
always-loaded guidance runs `aidevops check-routines`, gets `Unknown command`, and has no
pointer to `routines-health-helper.sh`.

`.agents/AGENTS.md` is always-loaded context, so a wrong command name there is also a
recurring source of failed tool calls by agents, not just by humans.

## Change requested

Pick one and apply it consistently:

1. **Add the command** — wire `aidevops check-routines` (or `aidevops routines check`) to
   `routines-health-helper.sh`, passing through `--json` and `--routine`. Prefer this if the
   diagnostic is meant to be operator-facing, which the documentation implies. Match the
   naming convention of neighbouring commands rather than inventing a new shape, and decide
   deliberately between a top-level verb and a `routines <cmd>` subcommand group.
2. **Or correct the documentation** — remove `check-routines` from the Quick Reference and
   point to `routines-health-helper.sh` where routine health is discussed.

Whichever is chosen, audit the rest of that Quick Reference list against the CLI's actual
dispatch table in the same change, so the remaining names are verified rather than assumed.

Do not add a new command merely to satisfy the docs if the maintainers consider the helper
script the intended interface; in that case option 2 is correct and cheaper.

## Acceptance

1. Every command named in the `.agents/AGENTS.md` Quick Reference CLI list resolves in the
   deployed CLI, or is removed from that list.
2. If the command is added: `aidevops check-routines` produces the same report as
   `routines-health-helper.sh check`, `--json` is passed through, and `--help` documents it.
3. Routine health is discoverable from documentation without knowing the helper's filename.
4. `.agents/AGENTS.md` stays within the CI size ratchet; prefer a pointer over inline detail.

## Verification

- Run every command name from the Quick Reference list against the CLI and confirm none
  returns `Unknown command`.
- If a command is added, add a dispatch test alongside the existing CLI command tests; locate
  them with `rg -n "Unknown command" .agents/` and follow the established pattern.
- If documentation is corrected instead, confirm the routines reference and the Quick
  Reference agree on the supported entry point.
- `.agents/scripts/linters-local.sh --changed` must exit 0.

## Files

### Files Scope

- .agents/AGENTS.md
- .agents/reference/routines.md
- .agents/scripts/routines-health-helper.sh

### Where to look

- `.agents/AGENTS.md` Quick Reference — the CLI command list containing `check-routines`.
- `.agents/scripts/routines-health-helper.sh` — the existing `check`/`explain`/`repair-safe`
  implementation and its options.
- The `aidevops` CLI dispatch table — locate with `rg -n "Unknown command" .agents/`; the
  deployed help text above lists the current command set. The CLI entry point file is not
  named here because it was not confirmed; find it rather than guessing.

Line numbers are intentionally omitted; locate the Quick Reference line by searching for
`check-routines`.

## Context

Found while investigating why routine r904 (worker watchdog) had not run on a host. The root
cause and the missing detection are filed separately; this issue covers only the missing
documented entry point.
