#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only rapid disk-loss diagnosis for `aidevops cleanup diagnose` (GH#43103).

Answers "what is growing on this volume, how fast, and what can I safely do
next?" with bounded probes. One sample by default (rates unknown); with
--interval N a second sample is taken N seconds later, in memory only.

Never deletes, thins, prunes, compacts, escalates privilege, opens databases
or writes state. Scans never follow symlinks or cross mounts. Missing tools,
denied reads, timeouts and unsupported platforms are reported as unknown,
never as zero. Paths are redacted (home -> ~, user name -> <user>); process
names and arguments are never read.
"""


import argparse
import json
import os
import sys
import time
from storage_diagnose_core import Clock, HOME, LIMITS, MAX_PATHS, READ_ONLY_REFUSED, UNKNOWN, platform_info
from storage_diagnose_fs import mount_point, mount_row
from storage_diagnose_report import build_report, human_bytes
from storage_diagnose_sample import take_sample
from storage_diagnose_snap import docker_probe
from storage_diagnose_stores import nested_roots, store_catalogue


def render_store(row, with_rate):
    flags = []
    if row.get("allocation_below_apparent"):
        flags.append(row["allocation_below_apparent"])
    if row.get("partial_reasons"):
        flags.append("partial: " + ",".join(row["partial_reasons"]))
    if row.get("protected"):
        flags.append("protected: " + row["protected"])
    if row.get("same_filesystem") is False:
        flags.append("other filesystem")
    if "worktree_births_24h" in row:
        flags.append("births 24h: %d" % row["worktree_births_24h"])
    size = "%s alloc / %s apparent" % (human_bytes(row.get("allocated_bytes")), human_bytes(row.get("apparent_bytes")))
    if row["state"] not in ("measured", "partial"):
        size = "%s%s" % (row["state"], (" (%s)" % row["reason"]) if row.get("reason") else "")
    lead = "%-12s " % (human_bytes(row["growth"]["rate_bytes_per_second"], True) + "/s") if with_rate else ""
    return "  %s%-20s %s%s" % (lead, row["label"], size, ("  [" + "; ".join(flags) + "]") if flags else "")


def render_human(report):
    cov, fs_info = report["coverage"], report["filesystem"]
    out = ["aidevops cleanup diagnose (read-only): %s, %d sample(s), %.1fs elapsed"
           % (report["platform"]["family"], cov["samples"], cov["elapsed_seconds"])]
    if fs_info.get("state") == "measured":
        out.append("Volume %s (%s): available %s, free %s of %s; inodes used %s%%" % (
            fs_info["mount"], fs_info["fs_type"], human_bytes(fs_info["available_bytes"]),
            human_bytes(fs_info["free_bytes"]), human_bytes(fs_info["total_bytes"]),
            fs_info.get("inodes_used_percent", UNKNOWN)))
    else:
        out.append("Volume: unknown (%s)" % fs_info.get("reason", UNKNOWN))
    rate = fs_info.get("rate", {})
    out.append("Free-space loss rate (negative = space freed): %s" % (
        "%s/s over %.1fs" % (human_bytes(rate["loss_bytes_per_second"], True), rate["elapsed_seconds"])
        if rate.get("state") == "measured" else "unknown (%s)" % rate.get("reason")))
    out.append("Quota: %s" % report["quota"]["state"])
    out.append("Growth ranking (signed allocation change per second; comparable samples only):")
    out.extend([render_store(r, True) for r in report["growth"]] or ["  " + report["growth_state"]])
    out.append("Current size (not a growth signal):")
    out.extend(render_store(r, False) for r in report["stores"])
    res = report["residual"]
    if res.get("state") == "measured":
        out.append("Residual: lost %s, explained %s, unexplained %s (%s)" % (
            human_bytes(res["free_bytes_lost"], True), human_bytes(res["explained_bytes"], True),
            human_bytes(res["unexplained_bytes"], True), res["note"]))
    out.append("Probes: " + "; ".join("%s=%s%s" % (c["probe"], c["state"], ("(%s)" % c["reason"]) if c.get("reason")
                                                   else "") for c in report["capabilities"]))
    out.append("Next read-only steps:")
    out.extend("  - " + step for step in report["next_steps"])
    out.append("Nothing was deleted, thinned, pruned or modified.")
    return "\n".join(out)


def parse_args(argv):
    refused = [a for a in argv if a.split("=", 1)[0] in READ_ONLY_REFUSED]
    if refused:
        sys.stderr.write("diagnose is read-only; %s is not supported (nothing was run)\n" % refused[0])
        sys.exit(2)
    parser = argparse.ArgumentParser(prog="aidevops cleanup diagnose", description=__doc__.split("\n")[0])
    parser.add_argument("--interval", type=int, default=0, help="seconds between two samples (0 = one sample)")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    parser.add_argument("--path", action="append", default=[], help="extra read-only root (max %d)" % MAX_PATHS)
    parser.add_argument("--probe-timeout", type=int, default=10, help="seconds per probe or store scan")
    parser.add_argument("--max-runtime", type=int, default=90, help="total runtime bound in seconds")
    parser.add_argument("--max-entries", type=int, default=200000, help="entries scanned per store per sample")
    args = parser.parse_args(argv)
    for name, (low, high) in LIMITS.items():
        value = getattr(args, name)
        if not low <= value <= high:
            parser.error("--%s must be between %d and %d" % (name.replace("_", "-"), low, high))
    if args.interval and args.interval >= args.max_runtime - 2:
        parser.error("--interval must leave time for two samples within --max-runtime")
    if len(args.path) > MAX_PATHS:
        parser.error("at most %d --path roots" % MAX_PATHS)
    return args


def main(argv):
    args = parse_args(argv)
    started = time.monotonic()
    clock = Clock(args.max_runtime, args.probe_timeout)
    pinfo = platform_info()
    target = HOME if os.path.isdir(HOME) else os.sep
    mount = mount_point(target)
    source, fstype = mount_row(mount, pinfo["family"], clock)
    stores = store_catalogue(pinfo["family"], args.path)
    ctx = {"clock": clock, "platform": pinfo, "family": pinfo["family"], "target": target, "mount": mount,
           "source": source, "fstype": fstype, "target_dev": os.stat(target).st_dev,
           "max_entries": args.max_entries, "skip_roots": nested_roots(stores)}
    # Sampled once: daemon-backed and slow; it overlaps VM image allocation.
    ctx["docker"] = docker_probe(clock)
    budget = (args.max_runtime - args.interval) / 2.0 if args.interval else args.max_runtime
    samples = [take_sample(ctx, stores, started + budget)]
    if args.interval:
        # Rates divide by the measured elapsed time, not by the requested interval.
        time.sleep(max(0.0, min(float(args.interval), clock.remaining())))
        samples.append(take_sample(ctx, stores, clock.deadline))
    report = build_report(args, ctx, stores, samples, started)
    if args.json:
        json.dump(report, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
    else:
        print(render_human(report))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
