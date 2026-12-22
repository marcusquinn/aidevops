# t19676: fix(git-guard): snapshot capture refuses a skipHash index rewritten by Git 2.54

## Origin

- Created: 2026-12-21
- Created by: interactive session, at the operator's request
- Target repository: marcusquinn/aidevops
- Conversation context: found while triaging host-only suite failures for GH#43438. `test-canonical-git-command-guard.sh` fails on a NixOS 26.05 host with Git 2.54.0 on both `main` (b31333be4d) and the PR head; the PATH portability CI job (Ubuntu, Git 2.56.1) passes it.

## What

`test-canonical-git-capture.py` (run by `test-canonical-git-command-guard.sh:655`) fails at its first step:

```text
AssertionError: (['write-tree'], 42, b'BLOCKED by canonical Git guard: private capture failed: unverified index\n')
FAIL bound private v2 capture and isolation controls
Tests: 363, Failures: 1
```

The snapshot store config the guard requires (`check_config` in `.agents/scripts/canonical_git_capture.py`) sets `feature.manyFiles = true`, which implies `index.skipHash = true`. Under that setting Git writes an all-zero 20-byte index trailer instead of a SHA-1 checksum. Reproduced with Git 2.54.0 outside the guard: after `git -c feature.manyFiles=true write-tree` the index is rewritten (new inode) and its trailer is all zeros; without the setting the trailer is a valid SHA-1.

`transaction()` already skips publishing when a no-op `write-tree` leaves the copied seed untouched (comment "A no-op write-tree may leave a manyFiles/skipHash seed untouched"). On Git 2.54 the index is rewritten, so the identity check does not match, and `publish_index` → `checked_index` rejects the zero trailer with `unverified index`.

## Why

The same capture path serves real OpenCode v2 undo snapshots (GH#42714). On hosts with this Git version, snapshot `write-tree` through the guard may be refused, not just the test. No such refusal was found in `~/.aidevops/logs` on the reporting host, so real-world impact is unconfirmed.

## How

Decision needed (trust boundary, `#aidevops:trust-boundary` code): how `checked_index` should treat a Git-written index with a zero trailer when the store config enables skipHash. Options:

1. Accept an all-zero trailer only when the validated store settings imply skipHash, keeping every other structural check (`DIRC`, size, single link, stage identity).
2. Force `-c index.skipHash=false` in `isolated_git` (`.agents/scripts/canonical_git_confinement.py`), so Git always writes a checksum the guard can verify. Check that the published index stays compatible with OpenCode's own reads under `feature.manyFiles`.

Option 2 keeps the verification strict and is the smaller change; confirm it before implementing.

### Files Scope

- .agents/scripts/canonical_git_confinement.py
- .agents/scripts/canonical_git_capture.py
- .agents/scripts/tests/test-canonical-git-capture.py

## Acceptance

1. `test-canonical-git-command-guard.sh` passes with Git 2.54 and on Ubuntu CI.
2. A forged or truncated index is still refused.

## Verification

- `bash .agents/scripts/tests/test-canonical-git-command-guard.sh` on a host with Git 2.54
- PATH portability CI job
