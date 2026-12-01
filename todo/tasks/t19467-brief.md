## What

Add a short "Cross-filesystem verification" convention to `.agents/reference/testing.md`. It should give a disposable recipe for exercising cross-device code paths (`EXDEV`, hard-link or rename fallback) with no root, no real disks and nothing left behind.

## Why

While verifying GH#40967 (hard-linked dirty-worktree backup payloads, PR #40975), the session had to invent a way to place the newest backup on a different filesystem so it could prove the copy fallback. Same-filesystem fixtures can't reach that path. The working recipe on macOS was:

```bash
hdiutil create -size 128m -fs APFS -volname <name> -o "$WORK/x.dmg" -quiet
hdiutil attach "$WORK/x.dmg" -mountpoint "$WORK/mnt" -nobrowse -quiet
# move the candidate onto "$WORK/mnt" and symlink it back, then compare st_dev
hdiutil detach "$WORK/mnt" -quiet   # in an EXIT trap
```

Other helpers also have cross-device branches, for example the repo-layout migration refuses cross-device moves (`.agents/reference/repo-organization.md`). The next session working on any of them would otherwise rebuild this from scratch.

## How

- Under `## General conventions`, add one bullet or a short sub-section (no more than about 10 lines):
  - macOS: the `hdiutil` APFS image recipe above, with `detach` in the `trap`. Check devices with `python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_dev)'` (portable; avoids `stat -f`/`-c` differences).
  - Linux: a rootless option, if one exists on the runner (for example an existing tmpfs such as `/dev/shm` when it differs from the tmpdir's device). Otherwise say that the test should skip with a printed reason rather than need root.
  - This is a runtime-verification recipe for scratch fixtures under `${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}`. It is not a new required CI gate.
- Doc-only. Don't add a test harness, library or CI job.

## Acceptance

- `.agents/reference/testing.md` contains the recipe, with detach/cleanup and the device check.
- `markdownlint-cli2 .agents/reference/testing.md` (or the repo's markdown lint path in `linters-local.sh`) is clean.

### Files Scope

- `.agents/reference/testing.md`
