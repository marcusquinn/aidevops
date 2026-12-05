# Write guard ignores `local_only` and tells operators to use a route that cannot complete

## What

The canonical write guard classifies every registered repository path as a canonical code
mirror and emits:

```text
BLOCKED by canonical write policy: canonical checkouts are read-only session mirrors.
ACTION_REQUIRED=create_or_use_linked_worktree
```

For a repository registered with `"local_only": true` that instruction has no final step. The
linked worktree can be created and the change committed there, but it cannot be merged back:
there is no remote, so the push/PR route does not exist, and updating the canonical branch ref
directly is separately forbidden to interactive sessions by `.agents/AGENTS.md`.

The signal needed to classify the repository correctly is already recorded. A routines
repository created by `init-routines-helper.sh` in local mode is registered in
`~/.config/aidevops/repos.json` as:

```json
{
  "path": "<repo-root>/<routines-repo>",
  "slug": "local/<routines-repo>",
  "pulse": true,
  "priority": "tooling",
  "local_only": true
}
```

The guard does not consult `local_only`, so a local-only operational configuration repository
receives advice written for shared code repositories.

Such a repository holds no executable code. The routine scripts live in
`~/.aidevops/agents/scripts/`; the repository holds the registry `TODO.md`, generated
`routines/core/*.md` descriptions that its own README marks "DO NOT EDIT — fix at source", and
`routines/custom/` for operator-authored descriptions. `pulse-routines.sh` reads `TODO.md` from
the working tree, not from a committed ref — confirmed by observation: a repair applied to the
working tree took effect on the next pulse cycle with no commit involved.

## What this issue does not claim

A sanctioned route does exist. A write performed through a path that raises an interactive
permission prompt succeeded once the operator approved it. Nothing was permanently
unreachable.

This matters for how the issue is fixed: the defect is **misleading guidance plus an unused
classification signal**, not a missing capability. Do not resolve it by relaxing the write
guard or by adding an unprompted write path. The guard's gating behaviour is correct; its
message is wrong for this repository shape.

## Secondary observation, same area

`.agents/configs/command-policy.json` forbids `git.checkout-worktree-path` outright
("Checking out worktree paths can discard uncommitted changes and is forbidden"), while
copying the same bytes over the same file is merely prompt-gated. Both discard the same
uncommitted content, but the Git form would at least record the source ref, so the more
auditable operation is the harder one to reach. If this is addressed in the same change, the
fix should make the auditable route no harder than the unauditable one — not loosen either.

## Decision required

This changes guard semantics, so state the chosen option and rationale in the PR rather than
picking one silently.

1. **Message only (smallest).** Keep the current gating, but for `local_only` repositories
   emit guidance that can be completed: name the approval-gated route, and recommend
   committing afterwards so a recovery point exists. No change to what is permitted.
2. **Classify and allow with preservation.** Treat registered `local_only` operational
   configuration as session-writable, conditional on a pre-write backup and an audit record.
   Wider, and needs care so the carve-out cannot be reached for ordinary code repositories.
3. **Audited local converge.** Provide a helper that applies a linked-worktree commit into a
   remote-less registered repository with preservation and an audit record, so
   `create_or_use_linked_worktree` has a final step. Consistent with `.agents/AGENTS.md`,
   which already routes canonical synchronisation and branch recovery through "separate
   audited helper paths".

Option 1 is the minimum that removes the false guidance. Options 1 and 3 compose. Option 2
should not be chosen without explicit maintainer agreement.

## Acceptance

1. For a repository registered with `"local_only": true`, the guard's message names a route
   that can be completed without a remote, without a PR, and without an interactive session
   updating a canonical branch ref.
2. Classification consults the `local_only` field from the repository registry.
3. Repositories that have a remote are unaffected: the linked-worktree and PR route stays
   mandatory for code changes, and `pre-edit-check.sh` keeps its current exit-code contract.
4. No unprompted, unaudited write path is introduced. Whatever route is chosen either keeps
   the existing approval prompt or runs through an audited helper that preserves prior
   content.
5. Guard messages state what to run, not only what is forbidden.

## Verification

- Existing harnesses: `tests/test-git-safety-guard.py` and
  `.agents/scripts/tests/test-pre-edit-check.sh`. Extend whichever matches the chosen option.
- Add a case for a registry entry with `"local_only": true`: assert the emitted guidance names
  a completable route.
- Add a regression case for a registry entry with a remote: assert behaviour is unchanged.
- Assert that no code path performs a write without either an approval prompt or an audit
  record.
- `.agents/scripts/linters-local.sh --changed` must exit 0.

## Files

### Files Scope

- .agents/scripts/canonical-write-policy-helper.py
- .agents/hooks/git_safety_guard.py
- .agents/plugins/opencode-aidevops/quality-hooks-git-safety.mjs
- .agents/scripts/pre-edit-check.sh
- .agents/configs/command-policy.json
- tests/test-git-safety-guard.py

### Where to look

- `canonical-write-policy-helper.py` — the canonical write decision and the
  `create_or_use_linked_worktree` guidance string.
- `git_safety_guard.py` and `quality-hooks-git-safety.mjs` — the two runtime enforcement
  points; they must stay consistent with each other.
- `pre-edit-check.sh` — worktree requirement and exit-code contract.
- `command-policy.json` — the `git.checkout-worktree-path` forbid rule, for the secondary
  observation only.
- `init-routines-helper.sh` — the local mode that produces a `local_only` registered
  repository, and the registry fields it writes.

Locate the relevant rules by message string rather than line number:
`rg -n "create_or_use_linked_worktree"` and `rg -n "checkout-worktree-path"`.

## Context

Found while repairing a routines registry that an interrupted re-scaffold had truncated,
which caused every routine to be rejected for roughly six weeks. The truncation itself, the
absent detection, and the missing operator diagnostic are filed separately. This issue covers
only the guard's classification of a local-only configuration repository and the guidance it
prints.
