## What

Stop issue-sync enrich from replacing a full issue title with its own 80-character truncation. When the title built from TODO.md ends in `...` and the current issue title begins with that title minus the `...`, keep the current title.

## Why

On 2026-12-04 at 18:08:42Z, the TODO.md → GitHub sync (push run 47394084696, "Enriched #41329 (t19517)") renamed GH#41329 from
`t19517: External outcome classifier: one transient-vs-terminal decision and a re-arm invariant`
to
`t19517: External outcome classifier: one transient-vs-terminal decision and a re-arm ...`.
The body was preserved ("Preserving authored brief"), but the title was still rewritten. The rename was by `github-actions[bot]`. Two effects:

- It lost the end of the maintainer-authored title.
- It changed approved content, so `approval-helper.sh verify issue 41329` now reports `STALE_APPROVAL` (`stale-or-unproven-continuity`).

The title was restored by hand. The next sync that enriches this issue will truncate it again until this is fixed.

## How

- `.agents/scripts/issue-sync-helper.sh:189-205` `_build_title`: titles from descriptions over 80 characters become `${description:0:77}...`.
- `.agents/scripts/issue-sync-helper-enrich.sh:423-441` `_enrich_update_issue`: the title-only update runs whenever `current_title != title`. Before it, skip the update when `title` ends in `...` and `current_title` starts with `${title%...}` and is longer. Apply the same rule to the combined body+title edit at line 414: pass `current_title` there instead of the truncated title.
- Keep the t2377 empty/stub-title guards unchanged.

### Files Scope

- .agents/scripts/issue-sync-helper-enrich.sh

## Acceptance Criteria

- An issue whose title is a longer form of the truncated built title keeps its title after enrich, with and without a body update.
- A genuinely different title is still updated (TODO.md stays authoritative for real renames).
- No change for descriptions of 80 characters or fewer.

## Verification

- `shellcheck .agents/scripts/issue-sync-helper-enrich.sh`
- Run the existing issue-sync enrich tests: `rg -l "_enrich_update_issue" .agents/scripts/tests` and run each match.
- After merge, confirm that the next sync leaves the GH#41329 title unchanged.
