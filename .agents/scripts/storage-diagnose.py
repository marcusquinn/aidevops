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
import platform
import re
import stat
import subprocess  # nosec B404 -- fixed read-only argv only, never a shell.
import sys
import tempfile
import time

SCHEMA = "aidevops-storage-diagnose/v1"
GIB = 1024 ** 3
SPARSE_MIN_APPARENT = GIB
MAX_PATHS = 8
LIMITS = {
    "interval": (0, 60),
    "probe_timeout": (1, 60),
    "max_runtime": (5, 600),
    "max_entries": (100, 2_000_000),
}
READ_ONLY_REFUSED = ("--apply", "--force", "--yes", "--delete", "--prune", "--thin")
UNKNOWN = "unknown"
HOME = os.path.expanduser("~")
USER = os.environ.get("USER") or os.environ.get("USERNAME") or ""


def redact(text):
    """Replace the home directory and user name in any reported string."""
    text = str(text)
    if HOME and HOME != "/":
        text = text.replace(HOME, "~")
    if len(USER) >= 3:
        text = re.sub(r"\b%s\b" % re.escape(USER), "<user>", text)
    return text[:240]


def platform_info():
    system = platform.system()
    release = platform.release().lower()
    wsl = system == "Linux" and ("microsoft" in release or "wsl" in release)
    family = "wsl" if wsl else {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(system, "")
    if not family:
        family = "bsd" if "bsd" in system.lower() else "other"
    return {"system": system, "family": family, "wsl": wsl}


def run_probe(argv, timeout):
    """Bounded read-only command. Returns (stdout or None, reason)."""
    if timeout <= 0:
        return None, "deadline"
    try:
        proc = subprocess.run(  # nosec B603 -- fixed argv list, no shell.
            argv, capture_output=True, text=True, timeout=timeout, check=False,
            stdin=subprocess.DEVNULL)
    except FileNotFoundError:
        return None, "not-installed"
    except PermissionError:
        return None, "permission-denied"
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except OSError as exc:
        return None, "error-%s" % (exc.errno or "os")
    if proc.returncode != 0:
        err = (proc.stderr or "").lower()
        if "permission" in err or "not permitted" in err or "root" in err:
            return None, "permission-denied"
        return None, "failed-rc-%d" % proc.returncode
    return proc.stdout, "ok"


class Clock:
    """Global runtime deadline shared by every probe."""

    def __init__(self, max_runtime, probe_timeout):
        self.start = time.monotonic()
        self.deadline = self.start + max_runtime
        self.probe_timeout = probe_timeout

    def remaining(self):
        return max(0.0, self.deadline - time.monotonic())

    def probe_budget(self, cap=None):
        limit = self.probe_timeout if cap is None else min(cap, self.probe_timeout)
        return min(limit, self.remaining())


# ---------------------------------------------------------------------------
# Filesystem, mounts and quota
# ---------------------------------------------------------------------------

def mount_point(path):
    path = os.path.realpath(path)
    while not os.path.ismount(path):
        parent = os.path.dirname(path)
        if parent == path:
            break
        path = parent
    return path


def linux_mount_row(mount):
    """(source, fstype) for a mount from /proc/self/mounts; last match wins."""
    found = (None, None)
    try:
        with open("/proc/self/mounts", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                parts = line.split()
                if len(parts) >= 3 and parts[1].replace("\\040", " ") == mount:
                    found = (parts[0], parts[2])
    except OSError:
        pass
    return found


def mount_row(mount, family, clock):
    if family in ("linux", "wsl"):
        return linux_mount_row(mount)
    argv = ["mount", "-p"] if family == "bsd" else ["mount"]
    out, _reason = run_probe(argv, clock.probe_budget(5))
    for line in (out or "").splitlines():
        if family == "bsd":
            parts = line.split()
            if len(parts) >= 3 and parts[1] == mount:
                return parts[0], parts[2]
        match = re.match(r"^(\S+) on (.+) \(([^,)]+)", line)
        if match and match.group(2) == mount:
            return match.group(1), match.group(3)
    return None, None


def fs_sample(target):
    try:
        st = os.statvfs(target)
    except (OSError, AttributeError) as exc:
        return {"state": UNKNOWN, "reason": type(exc).__name__}
    return {
        "state": "measured",
        "total_bytes": st.f_blocks * st.f_frsize,
        "free_bytes": st.f_bfree * st.f_frsize,
        "available_bytes": st.f_bavail * st.f_frsize,
        "inodes_total": st.f_files or None,
        "inodes_free": st.f_ffree if st.f_files else None,
    }


def env_int(name):
    value = os.environ.get(name, "")
    return int(value) if value.isdigit() else None


def quota_evidence():
    """Quota state measured once by disk-capacity-lib.sh in the shell wrapper."""
    state = os.environ.get("AIDEVOPS_DIAG_QUOTA_STATE") or UNKNOWN
    result = {"state": state, "source": "disk-capacity-lib.sh", "sampled": "once"}
    if state in ("limited", "exhausted"):
        for key in ("HEADROOM_KB", "LIMIT_KB", "SOFT_EXCEEDED"):
            value = env_int("AIDEVOPS_DIAG_QUOTA_" + key)
            if value is not None:
                name = key.lower().replace("_kb", "_bytes")
                result[name] = value * 1024 if key.endswith("_KB") else value
    return result


# ---------------------------------------------------------------------------
# Bounded store walker
# ---------------------------------------------------------------------------

class Walk:
    """Accumulates one store's bounded scan."""

    def __init__(self, dev, max_entries, deadline):
        self.dev = dev
        self.max_entries = max_entries
        self.deadline = deadline
        self.apparent = 0
        self.allocated = 0
        self.allocation_known = True
        self.entries = 0
        self.db_bytes = 0
        self.wal_bytes = 0
        self.partial = set()
        self.notes = set()

    def add_file(self, name, st, seen):
        if st.st_nlink > 1:
            key = (st.st_dev, st.st_ino)
            if key in seen:
                self.notes.add("hardlinks-counted-once")
                return
            seen.add(key)
        self.apparent += st.st_size
        blocks = getattr(st, "st_blocks", None)
        if blocks is None:
            self.allocation_known = False
        else:
            self.allocated += blocks * 512
        if name.endswith((".db", ".sqlite", ".sqlite3")):
            self.db_bytes += st.st_size
        elif name.endswith(("-wal", "-journal")):
            self.wal_bytes += st.st_size

    def exhausted(self):
        if self.entries >= self.max_entries:
            self.partial.add("entry-limit")
            return True
        if time.monotonic() >= self.deadline:
            self.partial.add("timeout")
            return True
        return False


def walk_dir(walk, root, skip, seen):
    stack = [root]
    while stack:
        if walk.exhausted():
            return
        current = stack.pop()
        try:
            iterator = os.scandir(current)
        except PermissionError:
            walk.partial.add("permission-denied")
            continue
        except OSError:
            walk.partial.add("vanished-or-unreadable")
            continue
        with iterator:
            for entry in iterator:
                walk.entries += 1
                if walk.exhausted():
                    return
                walk_entry(walk, entry, stack, skip, seen)


def walk_entry(walk, entry, stack, skip, seen):
    try:
        st = entry.stat(follow_symlinks=False)
    except OSError:
        walk.partial.add("vanished-or-unreadable")
        return
    if stat.S_ISLNK(st.st_mode):
        walk.notes.add("symlinks-not-followed")
        return
    if st.st_dev != walk.dev:
        walk.notes.add("other-mounts-skipped")
        return
    if stat.S_ISDIR(st.st_mode):
        if entry.path in skip:
            return
        stack.append(entry.path)
    elif stat.S_ISREG(st.st_mode):
        walk.add_file(entry.name, st, seen)


def measure_store(item, ctx, seen):
    """Measure every root of one store. Absent roots are not zero bytes."""
    if item.get("overlaps"):
        return {"state": "overlaps-earlier-store"}
    present = []
    for root in item["roots"]:
        try:
            st = os.stat(root, follow_symlinks=False)
        except FileNotFoundError:
            continue
        except OSError:
            return {"state": UNKNOWN, "reason": "permission-denied"}
        if not stat.S_ISLNK(st.st_mode):
            present.append((root, st))
    if not present:
        return {"state": "absent"}
    started = time.monotonic()
    deadline = min(started + ctx["clock"].probe_budget(), ctx["sample_deadline"])
    walk = Walk(present[0][1].st_dev, ctx["max_entries"], deadline)
    for root, st in present:
        walk.dev = st.st_dev
        if stat.S_ISREG(st.st_mode):
            walk.add_file(os.path.basename(root), st, seen)
        elif stat.S_ISDIR(st.st_mode):
            walk_dir(walk, root, ctx["skip_roots"], seen)
    devs = sorted({st.st_dev for _root, st in present})
    result = {
        "state": "partial" if walk.partial else "measured",
        # Midpoint of the scan, so rates use the elapsed time between scans.
        "measured_at": (started + time.monotonic()) / 2,
        "devs": devs,
        "same_filesystem": devs == [ctx["target_dev"]],
        "apparent_bytes": walk.apparent,
        "allocated_bytes": walk.allocated if walk.allocation_known else None,
        "entries_scanned": walk.entries,
        "partial_reasons": sorted(walk.partial),
        "notes": sorted(walk.notes),
    }
    if walk.db_bytes or walk.wal_bytes:
        result["database_bytes"] = walk.db_bytes
        result["wal_journal_bytes"] = walk.wal_bytes
    if item["category"] == "worktrees":
        result["top_level"] = top_level_names(present)
    return result


def top_level_names(present):
    """Worktree names (kept in memory, never printed) and births in 24h."""
    names, recent, basis = set(), 0, "ctime"
    cutoff = time.time() - 86400
    for root, st in present:
        if not stat.S_ISDIR(st.st_mode):
            continue
        try:
            with os.scandir(root) as iterator:
                for entry in iterator:
                    if entry.name.startswith((".", "_")) or not entry.is_dir(follow_symlinks=False):
                        continue
                    names.add(entry.name)
                    est = entry.stat(follow_symlinks=False)
                    born = getattr(est, "st_birthtime", None)
                    basis = "birthtime" if born is not None else basis
                    recent += 1 if (born if born is not None else est.st_ctime) >= cutoff else 0
        except OSError:
            continue
    return {"names": sorted(names), "recent_24h": recent, "time_basis": basis}


# ---------------------------------------------------------------------------
# Store catalogue
# ---------------------------------------------------------------------------

def store(label, roots, category, protected, next_action):
    return {"label": label, "roots": [os.path.normpath(r) for r in roots if r],
            "category": category, "protected": protected, "next": next_action}


def worktree_bases():
    raw = os.environ.get("AIDEVOPS_DIAG_WORKTREE_BASES", "")
    bases = [b for b in raw.splitlines() if b.strip()]
    if not bases:
        bases = [os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR") or os.path.join(HOME, "Git", "_worktrees")]
    return bases


def retirement_roots(bases):
    roots = []
    for base in bases:
        try:
            with os.scandir(base) as iterator:
                for entry in iterator:
                    if entry.name.startswith((".lifecycle-retire-", ".legacy-retire-")) and \
                            entry.is_dir(follow_symlinks=False):
                        roots.append(entry.path)
        except OSError:
            continue
    return roots


def platform_stores(family):
    lib = os.path.join(HOME, "Library")
    if family == "macos":
        return [
            store("docker-desktop-vm", [os.path.join(lib, "Containers", "com.docker.docker", "Data")],
                  "container-vm", False, "docker system df; aidevops cleanup docker (preview)"),
            store("orbstack-vm", [os.path.join(lib, "Group Containers", "HUBL4Z4JNM.dev.orbstack"),
                                  os.path.join(HOME, ".orbstack")],
                  "container-vm", False, "orb/docker system df; image is sparse, compare allocated"),
            store("user-logs", [os.path.join(lib, "Logs")], "logs", False, "owned by each app"),
            store("user-caches", [os.path.join(lib, "Caches")], "caches", False,
                  "owned by each tool; aidevops does not clean OS/tool caches"),
            store("trash", [os.path.join(HOME, ".Trash")], "trash", False, "aidevops cleanup trash (preview)"),
        ]
    if family in ("linux", "wsl", "bsd"):
        share = os.path.join(HOME, ".local", "share")
        return [
            store("container-storage", [os.path.join(share, "docker"), os.path.join(share, "containers"),
                                        "/var/lib/docker", "/var/lib/containers"],
                  "container-vm", False, "docker system df; aidevops cleanup docker (preview)"),
            store("user-caches", [os.path.join(HOME, ".cache")], "caches", False,
                  "owned by each tool; aidevops does not clean OS/tool caches"),
            store("trash", [os.path.join(share, "Trash")], "trash", False, "aidevops cleanup trash (preview)"),
        ]
    return []


def store_catalogue(family, extra_paths):
    bases = worktree_bases()
    workspace = os.path.join(HOME, ".aidevops", ".agent-workspace")
    stores = [
        store("worktrees", bases, "worktrees", "active work", "aidevops cleanup worktrees (preview)"),
        store("orphan-quarantine", [os.path.join(b, "_orphan") for b in bases], "quarantine",
              "recovery data", "aidevops cleanup trash (preview; buckets expire automatically)"),
        store("retirement-backlog", retirement_roots(bases), "retirement", "grace period",
              "converged by the scheduled worktree cleanup; never delete manually"),
        store("dirty-backups", [os.environ.get("AIDEVOPS_DIRTY_BACKUP_ROOT") or
                                os.path.join(workspace, "tmp", "dirty-main-backups")],
              "backups", "recovery data", "aidevops cleanup dirty-backups (preview)"),
        store("aidevops-tmp", [os.path.join(workspace, "tmp")], "temporary", False,
              "aidevops cleanup tmp (preview)"),
        store("aidevops-recovery", [os.path.join(HOME, ".aidevops", "recovery")], "backups",
              "recovery data", "inspect read-only; no automatic expiry"),
        store("aidevops-logs", [os.path.join(HOME, ".aidevops", "logs")], "logs", False,
              "aidevops cleanup observability (preview)"),
        store("opencode-data", [os.path.join(HOME, ".local", "share", "opencode")], "history-database",
              "session history", "aidevops cleanup opencode (preview); never delete databases"),
        store("system-temp", [tempfile.gettempdir()], "temporary", False, "owned by the OS and each tool"),
    ]
    stores.extend(platform_stores(family))
    for index, path in enumerate(extra_paths, 1):
        stores.append(store("path-%d" % index, [os.path.abspath(path)], "operator-path", False,
                            "inspect read-only"))
    claimed = set()
    for item in stores:
        # A root claimed by an earlier store (TMPDIR inside the workspace, for
        # example) is measured once, so overlapping stores are never summed.
        kept = [r for r in item["roots"] if r not in claimed]
        if item["roots"] and not kept:
            item["overlaps"] = True
        item["roots"] = kept
        claimed.update(kept)
    return stores


def nested_roots(stores):
    """Store roots skipped by other stores' walks so stores never overlap."""
    roots = set()
    for item in stores:
        roots.update(item["roots"])
    return roots


# ---------------------------------------------------------------------------
# Swap, deleted-open files, snapshots, containers
# ---------------------------------------------------------------------------

def swap_probe(family, clock):
    if family == "macos":
        return macos_swap(clock)
    if family in ("linux", "wsl"):
        return linux_swap()
    note = "Windows/WSL: check the host pagefile (System Properties) from Windows" if family == "windows" \
        else "no supported read-only swap probe on this platform"
    return {"state": UNKNOWN, "reason": "unsupported-platform", "manual": note}


def macos_swap(clock):
    result = {"state": UNKNOWN, "kind": "dynamic-swapfiles"}
    out, reason = run_probe(["sysctl", "-n", "vm.swapusage"], clock.probe_budget(5))
    match = re.search(r"total = ([0-9.]+)M\s+used = ([0-9.]+)M", out or "")
    if match:
        result.update(state="measured", total_bytes=int(float(match.group(1)) * 1024 ** 2),
                      used_bytes=int(float(match.group(2)) * 1024 ** 2))
    else:
        result["reason"] = reason if reason != "ok" else "unparseable"
    count, allocated = 0, 0
    try:
        with os.scandir("/private/var/vm") as iterator:
            for entry in iterator:
                if entry.name.startswith("swapfile"):
                    count += 1
                    allocated += getattr(entry.stat(follow_symlinks=False), "st_blocks", 0) * 512
        result.update(swapfiles=count, swapfile_allocated_bytes=allocated)
    except OSError:
        result["swapfiles"] = UNKNOWN
    return result


def linux_swap():
    rows = []
    try:
        with open("/proc/swaps", encoding="utf-8") as handle:
            for line in handle.readlines()[1:]:
                parts = line.split()
                if len(parts) >= 4 and parts[2].isdigit() and parts[3].isdigit():
                    rows.append((parts[1], int(parts[2]) * 1024, int(parts[3]) * 1024))
    except OSError:
        return {"state": UNKNOWN, "reason": "proc-swaps-unreadable"}
    return {
        "state": "measured",
        "kind": "fixed" if rows else "none",
        "devices": len(rows),
        "swap_files": sum(1 for r in rows if r[0] == "file"),
        "total_bytes": sum(r[1] for r in rows),
        "used_bytes": sum(r[2] for r in rows),
        "note": "Linux swap files and partitions are preallocated; they do not grow on demand",
    }


def deleted_open_probe(family, target_dev, clock, max_entries):
    """Own-user processes only: count bytes held by deleted-but-open files."""
    if family not in ("linux", "wsl"):
        return {"state": UNKNOWN, "reason": "unsupported-platform",
                "manual": "lsof +L1 (own processes) lists deleted-open files"}
    deadline = time.monotonic() + clock.probe_budget()
    uid, seen, scanned, partial = os.getuid(), set(), 0, set()
    count, allocated = 0, 0
    try:
        pids = [p for p in os.listdir("/proc") if p.isdigit()]
    except OSError:
        return {"state": UNKNOWN, "reason": "proc-unreadable"}
    for pid in pids:
        if time.monotonic() >= deadline or scanned >= max_entries:
            partial.add("timeout" if scanned < max_entries else "entry-limit")
            break
        fd_dir = "/proc/%s/fd" % pid
        try:
            if os.stat("/proc/" + pid).st_uid != uid:
                continue
            fds = os.listdir(fd_dir)
        except OSError:
            continue
        for fd in fds:
            scanned += 1
            path = os.path.join(fd_dir, fd)
            try:
                if not os.readlink(path).endswith(" (deleted)"):
                    continue
                st = os.stat(path)
            except OSError:
                continue
            if st.st_dev != target_dev or not stat.S_ISREG(st.st_mode) or (st.st_dev, st.st_ino) in seen:
                continue
            seen.add((st.st_dev, st.st_ino))
            count += 1
            allocated += st.st_blocks * 512
    return {"state": "partial" if partial else "measured", "files": count, "allocated_bytes": allocated,
            "scope": "own-user processes only; other users unknown without privilege",
            "partial_reasons": sorted(partial)}


def classify_snapshot_names(lines):
    counts = {"time_machine": 0, "os_update": 0, "other": 0}
    for name in lines:
        if name.startswith("com.apple.TimeMachine."):
            counts["time_machine"] += 1
        elif name.startswith("com.apple.os.update-"):
            counts["os_update"] += 1
        else:
            counts["other"] += 1
    return counts


def macos_snapshots(mount, clock):
    out, reason = run_probe(["diskutil", "apfs", "listSnapshots", mount], clock.probe_budget(10))
    if out is None:
        tm_out, reason = run_probe(["tmutil", "listlocalsnapshots", mount], clock.probe_budget(10))
        if tm_out is None:
            return {"state": UNKNOWN, "reason": reason}
        names = [line.strip() for line in tm_out.splitlines() if line.startswith("com.apple.")]
        return {"state": "measured", "source": "tmutil", "counts": classify_snapshot_names(names)}
    names = [m.group(1).strip() for m in re.finditer(r"Name:\s+(\S+)", out)]
    result = {"state": "measured", "source": "diskutil", "counts": classify_snapshot_names(names)}
    purgeable = env_int("AIDEVOPS_DIAG_IMPORTANT_AVAILABLE_KB")
    result["important_available_bytes"] = purgeable * 1024 if purgeable is not None else UNKNOWN
    return result


def zfs_snapshots(source, clock):
    out, reason = run_probe(["zfs", "get", "-Hp", "-o", "value", "usedbysnapshots", source],
                            clock.probe_budget(10))
    value = (out or "").strip()
    if not value.isdigit():
        return {"state": UNKNOWN, "reason": reason if reason != "ok" else "unparseable", "fs": "zfs"}
    return {"state": "measured", "fs": "zfs", "used_by_snapshots_bytes": int(value),
            "note": "bytes unique to snapshots of this dataset (zfs usedbysnapshots)"}


SNAPSHOT_MANUAL = {
    "btrfs": "sudo btrfs subvolume list -s <mount> (root required; not run)",
    "lvm": "sudo lvs (root required; not run)",
    "wsl": "host: wsl --system df / Optimize-VHD guidance; guest df excludes VHDX growth on the host",
    "windows": "vssadmin list shadowstorage (admin required; not run)",
}


def snapshot_probe(family, mount, source, fstype, clock):
    if family == "macos":
        return macos_snapshots(mount, clock)
    if fstype == "zfs" and source:
        return zfs_snapshots(source, clock)
    if fstype == "btrfs":
        return {"state": UNKNOWN, "reason": "requires-privilege", "fs": "btrfs", "manual": SNAPSHOT_MANUAL["btrfs"]}
    if source and source.startswith("/dev/mapper/"):
        return {"state": UNKNOWN, "reason": "requires-privilege", "fs": fstype, "manual": SNAPSHOT_MANUAL["lvm"]}
    if family in ("wsl", "windows"):
        return {"state": UNKNOWN, "reason": "host-side", "manual": SNAPSHOT_MANUAL[family]}
    if fstype:
        return {"state": "not-applicable", "fs": fstype}
    return {"state": UNKNOWN, "reason": "filesystem-type-unknown"}


def docker_probe(clock):
    out, reason = run_probe(["docker", "system", "df", "--format", "{{json .}}"], clock.probe_budget(15))
    if out is None:
        return {"state": UNKNOWN, "reason": reason}
    rows = []
    for line in out.splitlines()[:8]:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        rows.append({k: str(row.get(k, ""))[:40] for k in ("Type", "TotalCount", "Size", "Reclaimable")})
    return {"state": "measured", "rows": rows,
            "note": "docker-reported; overlaps the VM disk image allocation, never add to it"}


def indexing_health():
    raw = os.environ.get("AIDEVOPS_DIAG_INDEXING_HEALTH", "")
    try:
        data = json.loads(raw) if raw else None
    except ValueError:
        data = None
    if not isinstance(data, dict):
        return {"state": UNKNOWN, "reason": "not-sampled"}
    keep = {k: redact(data.get(k, UNKNOWN))[:120] for k in ("backblaze_health", "fseventsd_health", "backup_memory")}
    keep.update(state="measured", source="optimise-indexing-backups-helper.sh health")
    return keep


# ---------------------------------------------------------------------------
# Sampling and comparison (in memory only; nothing is persisted)
# ---------------------------------------------------------------------------

def take_sample(ctx, stores, deadline):
    ctx["sample_deadline"] = deadline
    clock, seen = ctx["clock"], set()
    sample = {"fs_at": time.monotonic(), "fs": fs_sample(ctx["target"]), "stores": {}}
    for item in stores:
        if time.monotonic() >= deadline:
            sample["stores"][item["label"]] = {"state": UNKNOWN, "reason": "runtime-limit"}
            continue
        sample["stores"][item["label"]] = measure_store(item, ctx, seen)
    sample["fs_end"] = fs_sample(ctx["target"])
    sample["swap"] = swap_probe(ctx["family"], clock)
    sample["deleted_open"] = deleted_open_probe(ctx["family"], ctx["target_dev"], clock, ctx["max_entries"])
    sample["snapshots"] = snapshot_probe(ctx["family"], ctx["mount"], ctx["source"], ctx["fstype"], clock)
    return sample


def store_delta(first, second):
    """Signed allocation delta per second, or (None, reason) when incomparable."""
    if first is None or second is None:
        return None, "single-sample"
    for row in (first, second):
        if row.get("state") != "measured":
            return None, "incomparable-%s" % row.get("state", UNKNOWN)
    if first["devs"] != second["devs"]:
        return None, "incomparable-mount-changed"
    elapsed = second["measured_at"] - first["measured_at"]
    if elapsed <= 0:
        return None, "incomparable-elapsed"
    key = "allocated_bytes" if first["allocated_bytes"] is not None and second["allocated_bytes"] is not None \
        else "apparent_bytes"
    delta = second[key] - first[key]
    return {"basis": key, "delta_bytes": delta, "elapsed_seconds": round(elapsed, 3),
            "rate_bytes_per_second": round(delta / elapsed, 1)}, "measured"


def store_rows(stores, samples):
    rows = []
    first = samples[0]["stores"] if len(samples) > 1 else {}
    last = samples[-1]["stores"]
    for item in stores:
        cur = last.get(item["label"], {})
        row = {"label": item["label"], "category": item["category"], "protected": item["protected"] or False,
               "location": [redact(r) for r in item["roots"][:3]], "state": cur.get("state", UNKNOWN),
               "next": item["next"]}
        for key in ("reason", "apparent_bytes", "allocated_bytes", "entries_scanned", "partial_reasons",
                    "notes", "same_filesystem", "database_bytes", "wal_journal_bytes"):
            if key in cur:
                row[key] = cur[key]
        alloc, apparent = cur.get("allocated_bytes"), cur.get("apparent_bytes") or 0
        if alloc is not None and apparent >= SPARSE_MIN_APPARENT and alloc < apparent / 2:
            row["allocation_below_apparent"] = "sparse-or-compressed"
        if "top_level" in cur:
            row["worktree_births_24h"] = cur["top_level"]["recent_24h"]
            row["birth_time_basis"] = cur["top_level"]["time_basis"]
            prev = first.get(item["label"], {}).get("top_level")
            if prev:
                row["worktrees_added_between_samples"] = len(set(cur["top_level"]["names"]) - set(prev["names"]))
        delta, reason = store_delta(first.get(item["label"]), cur if first else None)
        row["growth"] = delta if delta else {"state": UNKNOWN, "reason": reason}
        rows.append(row)
    return rows


def fs_summary(ctx, samples):
    last = samples[-1]["fs_end"]
    result = {"mount": redact(ctx["mount"]), "fs_type": ctx["fstype"] or UNKNOWN}
    result.update({k: v for k, v in last.items()})
    total, free_inodes = last.get("inodes_total"), last.get("inodes_free")
    if total and free_inodes is not None:
        result["inodes_used_percent"] = round(100.0 * (total - free_inodes) / total, 1)
    if len(samples) < 2 or samples[0]["fs"].get("state") != "measured" or last.get("state") != "measured":
        result["rate"] = {"state": UNKNOWN, "reason": "single-sample" if len(samples) < 2 else "unmeasured"}
        return result
    # Both free-space readings are taken at the start of their sample.
    elapsed = samples[-1]["fs_at"] - samples[0]["fs_at"]
    if samples[-1]["fs"].get("state") != "measured":
        result["rate"] = {"state": UNKNOWN, "reason": "unmeasured"}
        return result
    lost = samples[0]["fs"]["free_bytes"] - samples[-1]["fs"]["free_bytes"]
    result["rate"] = {"state": "measured", "elapsed_seconds": round(elapsed, 3), "free_bytes_lost": lost,
                      "loss_bytes_per_second": round(lost / elapsed, 1) if elapsed > 0 else None}
    if total and samples[0]["fs"].get("inodes_free") is not None:
        result["rate"]["inodes_consumed"] = samples[0]["fs"]["inodes_free"] - samples[-1]["fs"]["inodes_free"]
    return result


def residual(fs_info, rows, samples):
    rate = fs_info.get("rate", {})
    if rate.get("state") != "measured":
        return {"state": UNKNOWN, "reason": rate.get("reason", UNKNOWN)}
    explained, excluded = 0, []
    for row in rows:
        growth = row.get("growth", {})
        if "delta_bytes" in growth and row.get("same_filesystem"):
            explained += growth["delta_bytes"]
        elif row["state"] not in ("absent", "overlaps-earlier-store") and row.get("same_filesystem", True):
            excluded.append(row["label"])
    first, last = samples[0]["deleted_open"], samples[-1]["deleted_open"]
    if first.get("state") == "measured" and last.get("state") == "measured":
        explained += last["allocated_bytes"] - first["allocated_bytes"]
    return {"state": "measured", "free_bytes_lost": rate["free_bytes_lost"], "explained_bytes": explained,
            "unexplained_bytes": rate["free_bytes_lost"] - explained, "incomparable_stores": excluded,
            "note": "not attributed: snapshots, other users, system stores, shared or compressed "
                    "blocks and unscanned paths may account for it"}


# ---------------------------------------------------------------------------
# Report assembly
# ---------------------------------------------------------------------------

def capability_matrix(report):
    probes = [("filesystem", report["filesystem"]), ("quota", report["quota"]), ("swap", report["swap"]),
              ("deleted_open_files", report["deleted_open_files"]), ("snapshots", report["snapshots"]),
              ("containers", report["containers"]), ("indexing_health", report["indexing_health"])]
    matrix = []
    for name, data in probes:
        entry = {"probe": name, "state": data.get("state", UNKNOWN)}
        for key in ("reason", "manual"):
            if key in data:
                entry[key] = data[key]
        matrix.append(entry)
    return matrix


def human_bytes(value, signed=False):
    if value is None:
        return UNKNOWN
    sign = ("+" if value >= 0 else "-") if signed else ("-" if value < 0 else "")
    size = float(abs(value))
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return "%s%.1f %s" % (sign, size, unit)
        size /= 1024
    return UNKNOWN


def next_steps(report):
    steps = []
    if report["coverage"]["samples"] < 2:
        steps.append("Rates are unknown from one sample: rerun with --interval 30 to measure growth.")
    for row in report["growth"][:3]:
        rate = row["growth"]["rate_bytes_per_second"]
        if rate > 0:
            guard = " Protected (%s): preview only, never delete by hand." % row["protected"] if row["protected"] else ""
            steps.append("%s grows %s/s; next: %s.%s" % (row["label"], human_bytes(rate, True), row["next"], guard))
    for row in report["stores"]:
        if row.get("allocation_below_apparent"):
            steps.append("%s: allocated %s vs apparent %s; judge pressure by allocated bytes, not file size."
                         % (row["label"], human_bytes(row.get("allocated_bytes")), human_bytes(row.get("apparent_bytes"))))
    steps.extend(platform_steps(report))
    held = report["deleted_open_files"].get("allocated_bytes") or 0
    if held >= GIB:
        steps.append("Deleted-but-open files hold %s; it is released when the owning process exits "
                     "(not done automatically)." % human_bytes(held))
    if (report["filesystem"].get("inodes_used_percent") or 0) >= 90:
        steps.append("Inode pressure: many small files can exhaust inodes while bytes remain free.")
    if report["quota"]["state"] in ("limited", "exhausted"):
        steps.append("An account quota applies: quota headroom, not df, bounds this account's writes.")
    if report["residual"].get("unexplained_bytes", 0) >= GIB:
        steps.append("Most loss is unexplained by scanned stores; check snapshots and system or other-user "
                     "stores before assuming a cause.")
    return steps[:12]


def platform_steps(report):
    family, steps = report["platform"]["family"], []
    snaps = report["snapshots"]
    if family == "macos":
        counts = snaps.get("counts") or {}
        if counts.get("time_machine"):
            steps.append("Time Machine local snapshots (%d) hold deleted blocks. Thinning is user-initiated "
                         "and can exceed 10 minutes; after a timeout, rerun diagnose to recheck free space "
                         "and snapshot counts before considering any retry." % counts["time_machine"])
        steps.append("Directory backup exclusions do not prevent APFS volume snapshots.")
    elif family == "wsl":
        steps.append("WSL: guest df excludes host VHDX growth; check host free space and ext4.vhdx "
                     "allocation from Windows (read-only).")
    elif family in ("windows", "other"):
        steps.append("Unsupported probes are unknown, not zero: check VSS shadow storage and pagefile "
                     "from the host with read-only tools.")
    if snaps.get("manual"):
        steps.append("Snapshots: %s." % snaps["manual"])
    return steps


def build_report(args, ctx, stores, samples, started):
    rows = store_rows(stores, samples)
    growth = sorted([r for r in rows if "rate_bytes_per_second" in r["growth"]],
                    key=lambda r: r["growth"]["rate_bytes_per_second"], reverse=True)
    sized = sorted(rows, key=lambda r: r.get("allocated_bytes") or r.get("apparent_bytes") or -1, reverse=True)
    fs_info = fs_summary(ctx, samples)
    report = {
        "schema": SCHEMA, "read_only": True, "platform": ctx["platform"],
        "units": {"size": "bytes", "rate": "bytes_per_second", "time": "seconds"},
        "coverage": {
            "samples": len(samples), "interval_requested_seconds": args.interval,
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "runtime_limit_seconds": args.max_runtime, "probe_timeout_seconds": args.probe_timeout,
            "max_entries_per_store": args.max_entries,
            "entries_scanned": sum(r.get("entries_scanned", 0) for r in rows),
            "stores_partial": [r["label"] for r in rows if r["state"] == "partial"],
            "stores_unknown": [r["label"] for r in rows if r["state"] == UNKNOWN],
            "scan_rules": "bounded per store; symlinks not followed; mounts not crossed; stores never overlap",
        },
        "filesystem": fs_info,
        "quota": quota_evidence(),
        "growth": growth,
        "growth_state": "measured" if len(samples) > 1 else "unknown: single-sample",
        "stores": sized,
        "residual": residual(fs_info, rows, samples),
        "swap": samples[-1]["swap"],
        "deleted_open_files": samples[-1]["deleted_open"],
        "snapshots": snapshot_summary(samples),
        "containers": ctx["docker"],
        "indexing_health": indexing_health() if ctx["family"] == "macos" else
        {"state": "not-applicable"},
    }
    report["capabilities"] = capability_matrix(report)
    report["next_steps"] = next_steps(report)
    return report


def snapshot_summary(samples):
    last = dict(samples[-1]["snapshots"])
    first = samples[0]["snapshots"]
    if len(samples) > 1 and first.get("counts") and last.get("counts"):
        last["count_delta"] = {k: last["counts"][k] - first["counts"].get(k, 0) for k in last["counts"]}
    return last


# ---------------------------------------------------------------------------
# Human rendering (from the same report dict as --json)
# ---------------------------------------------------------------------------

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


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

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
