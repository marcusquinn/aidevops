<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Linux keyring runtime probe (GH#40782)

Parked research artifact, kept so the next Linux keyring or Secret Service change
can reuse it in minutes instead of rebuilding it. It is not maintained, not
deployed and not a CI gate (decision: GH#40806). Expect drift: sections B3-B5
drive `pulse-wrapper.sh` internals and log strings that may have changed.

## What it does

Runs the framework's real entry points against a real gnome-keyring 46.1, gh and
session D-Bus in an Ubuntu 24.04 container. `dbus-monitor` counts
`Secret.Prompt`, `Service.Unlock` and secret reads per section. The gh token is
a fake placeholder stored with go-keyring attributes; no host credential, gh
config or host D-Bus is mounted.

| Section | Scenario | Expected at v3.39.300 |
|---------|----------|-----------------------|
| A | Locked collection, unguarded `gh api` | Prompt=1 Unlock=1 (bug baseline) |
| B, B2 | `pulse-merge-routine.sh`, locked; rerun in backoff | rc=1, 1 WARN then 0, Prompt=0 |
| B3 | Full `pulse-wrapper.sh` cycle, locked | 1 WARN, cycle outcome `blocked/keyring-locked`, Prompt=0 |
| B4 | Idle backoff active, locked | availability gh probe skipped, Prompt=0 |
| B5 | Busy instance lock, locked | no routines pass, relay not started, Prompt=0 |
| C, C2 | Unlocked, 5 gh calls without/with token-once | 5 reads vs 1; no token in child env |
| D | Daemon stopped but activatable | gate rc=1, no auto-start, Prompt=0 |
| E, E2 | No bus; stale bus address | gate passes |
| F | File-backed token, locked collection | gate passes |
| G | gnome-keyring < 51 advisory | written; removed for file-backed token |
| H | Leak growth and memory monitor | ~12 MB RSS per 1500 reads; warns at 64 MB |

## Run

From a worktree root (placeholders in angle brackets):

```bash
docker build -t aidevops-linux-keyring-probe todo/research/gh40782-linux-keyring-probe
docker run --rm \
  -v "<worktree-path>:/src:ro" \
  -v "<worktree-path>/todo/research/gh40782-linux-keyring-probe/probe.sh:/probe.sh:ro" \
  aidevops-linux-keyring-probe dbus-run-session -- bash /probe.sh
```

Compare each section's `dbus counts` and result lines with the table. Record
the output in the PR's `## Runtime Testing` section bound to the tested head.
