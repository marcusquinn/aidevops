---
description: Choose read-only CPU and I/O measurements for macOS, Linux, WSL or native Windows
agent: Build+
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# CPU efficiency measurements

Use with `tools/terminal/optimise-cpu.md` for the investigation, report and approval boundaries. If entering here directly, load that agent first. The commands below collect evidence only. Do not interpolate user arguments, install missing utilities, change privileges or start a service.

For recurring generated-file or storage growth, start with `aidevops cleanup report --efficiency` (opt-in, read-only; it samples briefly and reports unknowns), then return here for a longer window. Reducing repeated work at its source comes before deleting files.

## Choose the observation boundary

Identify the actual runtime, OS and shell from session context and read-only OS information. In a Unix shell check `uname -s`; on Linux check `/proc/sys/kernel/osrelease` for WSL indicators and the current cgroup for limits. In PowerShell check `[Environment]::OSVersion.Platform` (`Win32NT` for Windows). Git Bash/MSYS/Cygwin on Windows is not Linux; PowerShell on Linux is not Windows. Treat a remote session, VM or container as a separate system. Report uncertainty instead of guessing.

Use only the relevant section. In `repo` scope use existing task timings and counters for identified project processes only, not a system-wide process inventory. For example, compare two `ps -p PID -o pid=,ppid=,lstart=,time=` samples for a verified numeric PID on Unix. With no shell access, use existing reports or request a redacted sample.

## macOS and Linux, including WSL

For a host audit with Bash, compatible `ps` and `jq`, run the installed read-only reporter. Sample again during representative activity. Keep raw JSON local; it can include session and repository details.

```bash
~/.aidevops/agents/scripts/resource-hotspots-helper.sh report --seconds 10 --top 10 --json |
  jq -e '{os, window_seconds, cpu_note, app_groups, processes,
          host: (.host | del(.spotlight_external_volumes)),
          agent_sessions: [.agent_sessions[] | {pid, exe, kind, cpu_pct, mem_mb, registered}]}'
```

Use `app_groups` to prioritise, `processes` and `agent_sessions` to investigate, and `host` for context. Grouping by executable is not proof of common ownership; check parentage. Session matching covers OpenCode and Claude, not every harness. A label is a lead, not permission to stop anything. If the report fails or is empty, compare cumulative process CPU time across samples by PID and start time (`ps -axo pid=,ppid=,lstart=,time=,comm=` where supported). Do not rely on lifetime averages. Use native monitors or existing job timings when counters are unavailable.

- **macOS:** Activity Monitor's CPU Time, Disk and Memory Pressure help separate compute from paging and writes. [Distinguish volume indexing, app search, iCloud and Photos](../tools/terminal/optimise-macos-indexing-backups.md#distinguish-apple-background-work). Compare FSEvents consumers, Time Machine and backup clients with the generating workload. The `macos spotlight` and `macos churn` reports measure search visibility and recent uploads respectively, not CPU.
- **Linux:** where available use `pidstat -u -d -r 2 5`, pressure stalls in `/proc/pressure/` and deltas of `usage_usec` and `throttled_usec` in the current cgroup v2 `cpu.stat`. Resolve the group via `/proc/self/cgroup` and its mount; check `cpu.max` and `cpuset.cpus.effective`. A container may expose host totals in `/proc/stat` or lack pressure counters; prefer scoped counters and do not attribute aggregate usage to a process. Inspect observed inotify consumers, polling fallbacks, timers, indexers and backup jobs. See `tools/terminal/optimise-linux-indexing-backups.md`.
- **WSL:** report the Linux distribution separately. Check whether tools traverse mounted Windows paths or duplicate host watchers. Use Linux guidance inside WSL; only use the Windows section in an authorised host context. Never add VM host CPU to guest CPU or infer Windows inactivity from guest counters.

## Native Windows

Use Task Manager (Details → CPU time), Resource Monitor (CPU and Disk) or the following read-only PowerShell sample for a host audit. This does not require Bash, administrator privileges or a change to execution policy. For a repository audit use the identified PIDs with `Get-Process -Id` instead of enumerating all processes. If access is denied, report the gap. Full aidevops operation remains a WSL2 workflow.

```powershell
& {
    $before = @{}
    $skipped = 0
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Get-Process | Where-Object Id -gt 0 | ForEach-Object {
        try {
            $start = $_.StartTime.ToUniversalTime().Ticks
            $before["$($_.Id):$start"] = @{ Cpu = $_.TotalProcessorTime.TotalSeconds
                At = $timer.Elapsed.TotalSeconds }
        } catch { $skipped++ }
    }
    Start-Sleep -Seconds 10
    Get-Process | Where-Object Id -gt 0 | ForEach-Object {
        try {
            $start = $_.StartTime.ToUniversalTime().Ticks
            $old = $before["$($_.Id):$start"]
            $now = $_.TotalProcessorTime.TotalSeconds
            if ($null -eq $old -or $null -eq $old.Cpu -or $null -eq $now) {
                $skipped++
            } elseif ($now -gt $old.Cpu) {
                $elapsed = $timer.Elapsed.TotalSeconds - $old.At
                $delta = $now - $old.Cpu
                [pscustomobject]@{ Name = $_.ProcessName; Id = $_.Id
                    CpuSeconds = [math]::Round($delta, 2)
                    CorePercent = [math]::Round(100 * $delta / $elapsed, 1) }
            }
        } catch { $skipped++ }
    } | Sort-Object CpuSeconds -Descending | Select-Object -First 10
    if ($skipped) { Write-Warning "$skipped unreadable or unmatched observations" }
}
```

Correlate SearchIndexer, sync clients, scheduled tasks, IDE subprocesses and generated-file churn. See `tools/terminal/optimise-windows-indexing-backups.md` for Windows Search, File History and OneDrive recommendations. Do not change Defender exclusions, services, registry, scheduled tasks or sync configuration.

## Optional OpenCode v2 incident window

Only after the ordinary process sample, when investigating an identified v2
service incident, optionally run this standard-library Python reporter. The
default CPU audit never scans logs. On macOS, Linux or WSL with Python 3:

```bash
python3 -B ~/.aidevops/agents/scripts/opencode_v2_incident_report.py \
  --log "/identified/v2/data/log/opencode.log" \
  --start "2026-12-11T12:00:00Z" --end "2026-12-11T12:05:00Z" \
  --max-bytes 8388608
```

Replace the example path and UTC interval with the authorised local log and
incident window. `--data-root` instead selects an isolated v2 application data
root (reads only `log/opencode.log`); without either option the reporter honours
`XDG_DATA_HOME`, then `~/.local/share/opencode`. Verify that this is the v2 profile,
not v1. On native Windows with an available Python 3 profile use `py -3 -B` and
the installed script's Windows path in PowerShell, with the same arguments on
one line. WSL paths and data roots belong to the distribution, not the host.
No live service, registration file, credentials or session database is needed.

Output is aggregate JSON with fixed fields: requested inclusive/exclusive UTC
bounds, observed first/last record timestamps, bounded-tail/changed-snapshot
indicators, skipped records, subscribe calls, native starts/stops, exact-target
same-run/type reopens within one second, watcher types and peak stop minute.
Client disconnections/stalls and service invocation attempts are separate;
multiple stalled clients do not prove multiple outages, and candidate starts
do not confirm service replacement. Detached server/client joins and complete
coverage remain unknown. Counts are observed lower bounds, not full-window
totals; null means unavailable, and zero means no supported observation only.
The parser supports v2 key/value records, not v1 or Rust interpolated messages.
It cannot establish that a watch belongs to skills from its target alone.

Compare the same UTC window with measured process CPU deltas and existing guard
timestamps. `entries` is non-recursive; subscribe volume is not native watcher
turnover, CPU usage or a proven stall cause. A bounded tail may miss the window;
use an already available regular-file snapshot or a larger explicit bound (up
to 64 MiB), without polling. If Python, the format or coverage is unavailable,
report partial evidence and fall back to process CPU samples/native monitors.
Never stop live sessions, disable skills or change flags based on this report.

### Simultaneous stall bursts and service replacement (GH#42835)

`disconnect_sequences` groups client disconnections at most one second apart
across two or more runs into bursts. It reports isolated (normal reconnect)
disconnections, bursts, whether each burst began with an `Event stream stalled`
record (`stall_first_bursts`) or another transport error (`reset_first_bursts`),
peak runs per burst and service start attempts within 30 seconds after a burst.
These are log-order observations: the log has no process identity, so a start
attempt is not a replacement and order is not cause. Confirm a replacement only
from independent evidence (registered PID/start time before and after, OS
exit-handler records) and compare host load for the same UTC window.

Boundary: the client stall detector and the service's own exit are upstream
OpenCode behaviour. The only local automation that restarts the shared service is
`_restart_opencode_v2_service_after_deploy` in
`.agents/scripts/setup/modules/agent-deploy.sh`, which defers on busy-session
heartbeats or established client connections; it never signals the service that
hosts the running setup. Its evidence is fail-open: with no heartbeat directory, no
`lsof`/`ss` or no port in `service.json` the counts read as zero. Rule it out for an
incident by checking that the updater logged a deferral or did not run in the window;
`opencode-launcher-helper.sh` only starts clients and loopback server shards. When a
stall burst precedes a PID change with no updater restart, no process-guard kill and
high host load, treat it as upstream and report it with the aggregate JSON (no raw
logs) and the burst timing. Mitigation: avoid running setup/update during active
sessions, set `AIDEVOPS_SKIP_OPENCODE_V2_SERVICE_RESTART=1` to stop automatic
restarts, and reduce host load. Unknowns remain: the sender of any signal and whether
load caused the stall or followed it.

## Compare like with like

Use at least three short windows before calling a problem sustained. For matched processes, `100 × ΔCPU seconds / elapsed seconds` is percent of **one logical core** and can exceed 100. Task Manager may instead normalise across the whole host. Record units, logical CPUs and effective limits. A snapshot misses short-lived children and may miss restricted processes or PID reuse; use job-level counters or existing stage timings to corroborate. Do not sum overlapping group and child totals. Use the subagent's reporting format and approval rules; do not chain indexing commands or their apply flags automatically.
