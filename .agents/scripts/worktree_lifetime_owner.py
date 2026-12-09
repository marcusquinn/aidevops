#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Rootless owner-cgroup observations, not synthetic systemd completion receipts.

PID completion is reconciled separately from containment. Managed invocations
retain their systemd completion contract. Without that contract, a legacy
parent's completion permits removal only after its recorded boot has ended.
An empty, missing or replaced arbitrary cgroup is not descendant evidence.
"""

import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid


MANAGER = "owner-cgroup"
KIND = "owner-cgroup-v1"
ROOT = Path("/sys/fs/cgroup")
SERVICE_PROPERTIES = ("--property=Type=exec", "--property=ExitType=cgroup",
                      "--property=RemainAfterExit=yes", "--property=Restart=no",
                      "--property=KillMode=control-group")


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def inode(path):
    observed = path.stat()
    return f"{observed.st_dev}:{observed.st_ino}"


def boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def unit_snapshot(unit):
    require(re.fullmatch(r"aidevops-worker-[A-Za-z0-9_-]+(?:\.service)?", unit) is not None,
            "invalid worker unit")
    properties = ("Id", "LoadState", "ActiveState", "SubState", "MainPID", "InvocationID",
                  "ControlGroup", "ExitType", "RemainAfterExit", "Restart", "Result", "Job",
                  "ExecMainCode", "ExecMainStatus")
    output = subprocess.check_output(
        ["systemctl", "--user", "show", unit, *[f"--property={p}" for p in properties]],
        text=True, stderr=subprocess.DEVNULL, timeout=10).strip()
    snapshot = dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
    require(snapshot.get("LoadState") == "loaded", "unit evidence unavailable")
    require(snapshot.get("ExitType") == "cgroup" and snapshot.get("RemainAfterExit") == "yes"
            and snapshot.get("Restart") == "no", "unit lifetime contract mismatch")
    return snapshot


BOOT_PATTERN = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
INVOCATION_PATTERN = r"[0-9a-f]{32}"
PREVIOUS_BOOT_GROUP = "previous-boot-ended"


def valid_boot_id(value):
    """Return whether value is a kernel boot UUID."""
    return isinstance(value, str) and re.fullmatch(BOOT_PATTERN, value) is not None


def valid_invocation(value):
    """Return whether value is a systemd invocation ID."""
    return (isinstance(value, str) and
            re.fullmatch(INVOCATION_PATTERN, value) is not None)


def previous_boot_receipt_valid(launch, receipt):
    """
    Validate an ended-boot receipt for one bound unit launch.

    A reboot ends every process of the recorded boot. For a bound invocation
    that is stronger descendant evidence than a unit sample, but only when
    both boot IDs are valid and differ and the invocation matches.
    """
    if not isinstance(receipt, dict):
        return False
    observed_at = receipt.get("observed_at")
    return all((receipt.get("group") == PREVIOUS_BOOT_GROUP,
                valid_boot_id(launch.get("boot_id")),
                valid_boot_id(receipt.get("observed_boot")),
                receipt.get("observed_boot") != launch.get("boot_id"),
                valid_invocation(launch.get("invocation")),
                receipt.get("InvocationID") == launch.get("invocation"),
                type(observed_at) in (int, float)
                and math.isfinite(observed_at)
                and 0 < observed_at <= time.time()))


def drain_previous_boot(launch, current_boot, boot_reader):
    """
    Record that the recorded boot of a bound launch has ended.

    Unit names, invocations and cgroup paths can be reused across boots, so
    this never samples unit or cgroup state. Unbound admissions still refuse.
    """
    require(valid_boot_id(current_boot) and valid_boot_id(launch.get("boot_id")),
            "boot generation unavailable")
    require(valid_invocation(launch.get("invocation")),
            "unresolved previous-boot admission")
    receipt = {"group": PREVIOUS_BOOT_GROUP, "observed_boot": current_boot,
               "InvocationID": launch["invocation"], "observed_at": time.time()}
    require(boot_reader() == current_boot, "boot changed during observation")
    require(previous_boot_receipt_valid(launch, receipt),
            "invalid previous-boot receipt")
    launch["quiescence"] = receipt


DRAINED_STATES = (("active", "exited"), ("failed", "failed"))


def drained_snapshot_valid(snapshot, invocation):
    """The same drained-unit fields that sealed receipts and proofs require."""
    return isinstance(snapshot, dict) and all((
        snapshot.get("InvocationID") == invocation,
        snapshot.get("MainPID") == "0" and not snapshot.get("Job"),
        snapshot.get("ExitType") == "cgroup" and snapshot.get("RemainAfterExit") == "yes"
        and snapshot.get("Restart") == "no",
        (snapshot.get("ActiveState"), snapshot.get("SubState")) in DRAINED_STATES))


def require_cgroup_drained(cgroup):
    require(isinstance(cgroup, str) and cgroup.startswith("/") and ".." not in Path(cgroup).parts,
            "unsafe cgroup")
    directory = ROOT / cgroup.lstrip("/")
    try:
        events = dict(line.split() for line in (directory / "cgroup.events").read_text().splitlines())
        require(events.get("populated") == "0", "cgroup remains populated")
    except FileNotFoundError:
        require(not directory.exists(), "cgroup evidence unavailable")


class UnitNotLoaded(ValueError):
    """Same-boot unit evidence is unreadable and no release receipt applies."""


def drain_unit(launch, boot_reader=boot_id, snapshot_reader=unit_snapshot, presence_reader=None,
               release_reader=None):
    current_boot = boot_reader()
    if launch["boot_id"] != current_boot:
        drain_previous_boot(launch, current_boot, boot_reader)
        return
    try:
        snapshot = snapshot_reader(launch["unit"])
    except (ValueError, subprocess.SubprocessError) as error:
        # GH#39702: a unit released after a durable receipt is no longer loaded.
        from worktree_lifetime_release_receipt import drain_released
        if drain_released(launch, current_boot, boot_reader, presence_reader, release_reader):
            return
        # GH#41144: callers holding a worktree census may still prove quiescence.
        raise UnitNotLoaded(str(error) or "unit evidence unavailable") from error
    require(snapshot.get("InvocationID") == launch["invocation"], "invocation changed")
    require(snapshot.get("MainPID") == "0" and not snapshot.get("Job"), "unit still has work")
    require((snapshot.get("ActiveState"), snapshot.get("SubState")) in DRAINED_STATES,
            "descendants have not drained")
    require_cgroup_drained(launch["cgroup"])
    require(snapshot_reader(launch["unit"]) == snapshot, "unit changed while sampling")
    launch["quiescence"] = snapshot


def identity(path):
    """Same physical identity for every producer and lifetime manager."""
    require(path.is_absolute() and not path.is_symlink(), "unsafe worktree path")
    path = path.resolve(strict=True)
    # One spawn reads both directories; --absolute-git-dir is absolute before
    # the --path-format switch. A newline inside either path fails closed.
    lines = subprocess.check_output(
        ["git", "-C", str(path), "rev-parse", "--absolute-git-dir",
         "--path-format=absolute", "--git-common-dir"],
        stderr=subprocess.DEVNULL, text=True, timeout=10).rstrip("\n").split("\n")
    require(len(lines) == 2, "unexpected Git directory resolution")
    admin = Path(lines[0].strip()).resolve(strict=True)
    common = Path(lines[1].strip()).resolve(strict=True)
    require(admin != common, "canonical repository cannot enroll")
    return {"path": str(path), "source_inode": inode(path), "admin": str(admin),
            "admin_inode": inode(admin), "common": str(common)}


def process_identity(pid):
    proc = Path("/proc") / str(pid)
    require(proc.stat().st_uid == os.getuid(), "owner UID mismatch")
    fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    require(fields[0] not in ("Z", "X"), "owner already exited")
    return fields[19]


def recorded_process_status(launch):
    """Observe one saved process generation, never authorize source removal.

    A dead parent in the current boot says nothing about surviving descendants.
    Reading only the recorded PID avoids global CWD visibility requirements.
    """
    result = {"status": "unknown", "descendants": "unknown"}
    try:
        saved_boot = launch.get("boot_id")
        current_boot = boot_id()
        require(valid_boot_id(saved_boot), "invalid saved boot identity")
        require(valid_boot_id(current_boot), "boot identity unavailable")
        if saved_boot != current_boot:
            # GH#42339: a reboot ends every process of the recorded boot even
            # when owner_start could not be observed at enrollment time.
            require(boot_id() == current_boot, "boot changed during observation")
            return {"status": "previous-boot", "descendants": "previous-boot-ended"}
        pid = launch.get("owner_pid")
        start = launch.get("owner_start")
        require(type(pid) is int and pid > 0 and isinstance(start, str) and start.isdecimal(),
                "invalid saved process identity")
        try:
            observed = process_identity(pid)
            result["status"] = "same-process-alive" if observed == start else "pid-reused"
        except FileNotFoundError:
            # ENOENT reading stat alone can be a race or unavailable procfs.
            # Require the process entry to be absent under a readable proc root.
            require(Path("/proc/self/stat").is_file(), "procfs unavailable")
            require(not os.path.lexists(Path("/proc") / str(pid)), "process identity unavailable")
            result["status"] = "pid-absent"
        require(boot_id() == current_boot, "boot changed during observation")
    except (OSError, ValueError, IndexError, TypeError, AttributeError):
        result = {"status": "unknown", "descendants": "unknown"}
    return result


def observe(pid, session):
    observation = {"kind": KIND, "owner_pid": pid, "owner_session": session,
                   "observed_at": time.time(), "evidence": "unavailable"}
    # GH#42339: record host boot_id before PID/cgroup checks so launches whose
    # cgroup or owner-process evidence is unavailable can still reconcile on
    # a subsequent boot instead of staying unknown indefinitely.
    try:
        current_boot = boot_id()
        if valid_boot_id(current_boot):
            observation["boot_id"] = current_boot
    except OSError:
        pass
    try:
        start = process_identity(pid)
        observation["owner_start"] = start
        namespace = inode(Path("/proc/self/ns/cgroup"))
        require(inode(Path(f"/proc/{pid}/ns/cgroup")) == namespace,
                "owner cgroup namespace mismatch")
        entries = Path(f"/proc/{pid}/cgroup").read_text().splitlines()
        paths = [line[3:] for line in entries if line.startswith("0::")]
        require(len(paths) == 1, "cgroup v2 unavailable")
        name = paths[0]
        require(name.startswith("/") and ".." not in Path(name).parts and name != "/",
                "unbounded owner cgroup")
        group = ROOT / name.lstrip("/")
        require(group.resolve(strict=True) == group, "unsafe cgroup path")
        group_inode = inode(group)
        require("populated 1" in (group / "cgroup.events").read_text().splitlines(),
                "owner cgroup not populated")
        require(process_identity(pid) == start and
                Path(f"/proc/{pid}/cgroup").read_text().splitlines() == entries and
                inode(group) == group_inode, "owner changed during observation")
        observation.update(evidence="observed", boot_id=boot_id(), owner_start=start,
                           cgroup=name, cgroup_inode=group_inode, namespace=namespace)
        unit = Path(name).name
        snapshot = unit_snapshot(unit)
        require(snapshot.get("MainPID") == str(pid) and snapshot.get("ControlGroup") == name,
                "owner is not the managed invocation leader")
        invocation = os.environ.get("INVOCATION_ID", "")
        require(re.fullmatch(r"[0-9a-f]{32}", invocation) is not None and
                snapshot.get("InvocationID") == invocation, "unmanaged creation admission")
        require(process_identity(pid) == start and unit_snapshot(unit) == snapshot,
                "invocation changed during enrollment")
        observation.update(unit=unit, invocation=invocation, completion_evidence="systemd-cgroup-v1")
    except (OSError, ValueError, IndexError, subprocess.SubprocessError):
        observation["reason"] = "owner-descendant-evidence-unavailable"
    return observation


def drain(launch, worktree_identity=None, census_cache=None):
    if launch.get("completion_evidence") is None:
        from worktree_lifetime_reconcile import quiescence
        launch["observation_quiescence"] = quiescence(launch, worktree_identity, census_cache)
        return
    require(launch.get("completion_evidence") == "systemd-cgroup-v1",
            "owner has no managed descendant-completion contract")
    from worktree_lifetime_unloaded import drain_unit_with_census
    drain_unit_with_census(launch, (worktree_identity, census_cache))


def require_admission_observed(record):
    require(type(record.get("admission_epoch")) is int and
            record["admission_epoch"] == record.get("observed_admission_epoch"),
            "ownership changed without process admission evidence")


PULSE_MANAGER = "pulse"
# Generations a replacement creation may supersede. Pulse rows qualify only once
# their worktree is gone; live and unknown managers keep their fence.
SUPERSEDABLE = (MANAGER, PULSE_MANAGER)


class StaleLifetime(ValueError):
    """An absent path's earlier generation cannot be proven complete now.

    The message is fixed and path-free so callers may print it verbatim.
    """

    reason = "stale-lifetime-record"
    remediation = ("stale lifetime record for retired path; no sealed generation and the previous "
                   "owner's completion is unproven. Retry after the previous worker drains, or pass "
                   "an explicit alternate path: worktree-helper.sh add <branch> <new-path>")

    def __init__(self):
        super().__init__(self.remediation)


def retire_absent(connection, record, path):
    """Seal an absent path's earlier generation from present-tense evidence only.

    Workers retire worktrees without sealing, which leaves the row unsealed.
    Sealing uses the same unit/process drain proof as Pulse cleanup, so a live
    or unprovable owner still refuses. A recorded live owner lease refuses even
    for an already sealed row: Pulse proofs never inspect owner leases.
    """
    import worktree_lifetime_idle as idle_policy
    if connection.execute("SELECT 1 FROM sqlite_master WHERE name='worktree_owners'").fetchone():
        idle_policy.owner_clear(connection, path)
    if record.get("state") == "sealed":
        return
    from worktree_lifetime_archive import managed_module
    managed_module().seal(record)


def _reserved_empty_directory(path):
    """True when `path` is an empty directory this caller exclusively reserved.

    GH#41921: reserved-path recovery creates the directory before Git, so the
    pre-creation fence would otherwise see a present path and take the
    sealed-only branch, leaving a dead unsealed generation unrecoverable. Only a
    directory the caller bound in AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH and
    that is still empty qualifies as absent for the retirement decision; the
    drain proof still decides whether the earlier generation may be retired.
    """
    reserved = os.environ.get("AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH", "")
    if not reserved:
        return False
    try:
        if os.path.realpath(reserved) != path:
            return False
        if os.path.islink(path) or not os.path.isdir(path):
            return False
        return not os.listdir(path)
    except OSError:
        return False


def begin_creation(connection, path):
    """Fence old receipts durably BEFORE Git can recreate or reuse any inode."""
    if not connection.execute("SELECT 1 FROM sqlite_master WHERE name='worktree_managed_lifetimes'").fetchone():
        return ""
    row = connection.execute("SELECT record FROM worktree_managed_lifetimes WHERE path=?", (path,)).fetchone()
    if row is None:
        return ""
    record = json.loads(row[0])
    record.pop("creation_pending", None)
    from worktree_lifetime_proof import proof
    absent = not os.path.lexists(path) or _reserved_empty_directory(path)
    if not absent:
        require(record.get("manager") == MANAGER, "different lifetime manager owns this path")
        proof(record, record["identity"]["source_inode"], fresh=True)
    else:
        try:
            require(record.get("manager") in SUPERSEDABLE, "different lifetime manager owns this path")
            retire_absent(connection, record, path)
            proof(record, record["identity"]["source_inode"], fresh=True)
        except (OSError, ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError) as error:
            raise StaleLifetime() from error
    token = uuid.uuid4().hex
    record["creation_pending"] = token
    connection.execute("UPDATE worktree_managed_lifetimes SET record=? WHERE path=?",
                       (json.dumps(record), path))
    return token


def prepare_creation(connection, path):
    """Consume a pre-Git fence atomically with registration; never infer freshness from inode numbers."""
    if not connection.execute("SELECT 1 FROM sqlite_master WHERE name='worktree_managed_lifetimes'").fetchone():
        return
    row = connection.execute("SELECT record FROM worktree_managed_lifetimes WHERE path=?", (path,)).fetchone()
    if row is None:
        return
    record = json.loads(row[0])
    # begin_creation admitted Pulse rows only for absent paths and after proof.
    require(record.get("manager") in SUPERSEDABLE, "different lifetime manager owns this path")
    token = record.pop("creation_pending", None)
    require(bool(token) and token == os.environ.get("AIDEVOPS_WORKTREE_CREATION_TOKEN"),
            "replacement has no matching pre-creation fence")
    from worktree_lifetime_proof import proof
    proof(record, record["identity"]["source_inode"], fresh=False)
    require(re.fullmatch(r"[0-9a-f]{32}", record.get("generation", "")) is not None,
            "missing generation identity")
    connection.execute("""CREATE TABLE IF NOT EXISTS worktree_lifetime_history (
        path TEXT NOT NULL, generation TEXT NOT NULL, record TEXT NOT NULL,
        replaced_at REAL NOT NULL, PRIMARY KEY(path, generation))""")
    connection.execute("INSERT INTO worktree_lifetime_history VALUES (?, ?, ?, ?)",
                       (path, record["generation"], json.dumps(record), time.time()))
    connection.execute("DELETE FROM worktree_managed_lifetimes WHERE path=?", (path,))


def check_admission(connection, path):
    if not connection.execute("SELECT 1 FROM sqlite_master WHERE name='worktree_managed_lifetimes'").fetchone():
        return
    row = connection.execute("SELECT record FROM worktree_managed_lifetimes WHERE path=?", (path,)).fetchone()
    if row:
        record = json.loads(row[0])
        if record.get("manager") == MANAGER:
            require_admission_observed(record)


def initialize_admission(connection):
    # Even a legacy SQL writer cannot silently admit an unobserved new owner.
    # The normal Python ownership transaction observes and acknowledges its own
    # transition before COMMIT. An out-of-band change invalidates future proof.
    for event in ("INSERT", "UPDATE"):
        changed = ("AND (OLD.owner_pid IS NOT NEW.owner_pid OR "
                   "OLD.owner_session IS NOT NEW.owner_session OR "
                   "OLD.owner_process_start IS NOT NEW.owner_process_start)" if event == "UPDATE" else "")
        connection.execute(f"""CREATE TRIGGER IF NOT EXISTS owner_admission_{event.lower()}
            AFTER {event} ON worktree_owners
            WHEN NOT (COALESCE(NEW.task_id, '') = 'worktree-removal'
                AND COALESCE(NEW.owner_session, '') GLOB 'cleanup:[0-9]*'
                AND substr(NEW.owner_session, 9) NOT GLOB '*[^0-9]*')
            {changed}
            BEGIN UPDATE worktree_managed_lifetimes
                SET record=json_set(record, '$.admission_epoch',
                    COALESCE(json_extract(record, '$.admission_epoch'), 0) + 1)
                WHERE path=NEW.worktree_path AND json_extract(record, '$.manager')='owner-cgroup';
            END""")
    connection.execute("""CREATE TRIGGER IF NOT EXISTS owner_admission_path_update
        AFTER UPDATE OF worktree_path ON worktree_owners
        WHEN OLD.worktree_path IS NOT NEW.worktree_path
        BEGIN UPDATE worktree_managed_lifetimes
            SET record=json_set(record, '$.admission_epoch',
                COALESCE(json_extract(record, '$.admission_epoch'), 0) + 1)
            WHERE path IN (OLD.worktree_path, NEW.worktree_path)
                AND json_extract(record, '$.manager')='owner-cgroup';
        END""")


def register(connection, path, pid, session, creating=False):
    """Called inside the ownership transaction, including ownership transfers."""
    connection.execute("CREATE TABLE IF NOT EXISTS worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT NOT NULL)")
    row = connection.execute("SELECT record FROM worktree_managed_lifetimes WHERE path=?", (path,)).fetchone()
    if row is None and not creating:
        return  # Never manufacture provenance for an existing legacy worktree.
    if row is None and (sys.platform == "darwin" or
                        os.environ.get("AIDEVOPS_WORKTREE_MANAGER") == "legacy-guards"):
        # Preserve the existing macOS/legacy guard contract, not a synthetic
        # managed completion receipt. Existing managed rows NEVER take this path.
        connection.execute("CREATE TABLE IF NOT EXISTS worktree_creation_backends (path TEXT PRIMARY KEY, record TEXT NOT NULL)")
        record = {"schema": 1, "backend": "legacy-guards", "identity": identity(Path(path)),
                  "created_at": time.time(), "generation": uuid.uuid4().hex}
        connection.execute("INSERT OR REPLACE INTO worktree_creation_backends VALUES (?, ?)",
                           (path, json.dumps(record, sort_keys=True)))
        return
    initialize_admission(connection)
    if row:
        record = json.loads(row[0])
        if record.get("manager") != MANAGER:
            return  # Pulse's admission and systemd receipt contract stays separate.
        require(record["state"] != "sealed", "worktree admission sealed")
        # GH#41191: re-bind only a reboot-renumbered device; else refuse.
        from worktree_lifetime_rebind import require_identity
        require_identity(record, identity(Path(path)))
    else:
        record = {"schema": 1, "manager": MANAGER, "generation": uuid.uuid4().hex,
                  "identity": identity(Path(path)), "state": "running", "launches": [],
                  "created_at": time.time(), "admission_epoch": 0,
                  "creator_run": os.environ.get("AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT", "")}
    launch = observe(pid, session)
    # Repeated registration is idempotent only for the same observed process
    # generation and containment. Unknown observations must not erase history.
    keys = ("owner_pid", "owner_session", "owner_start", "boot_id", "cgroup", "cgroup_inode", "namespace",
            "unit", "invocation", "completion_evidence")
    if not any(all(old.get(key) == launch.get(key) for key in keys) for old in record["launches"]):
        record["launches"].append(launch)
    record.pop("idle", None)
    record["ownership_epoch"] = record.get("ownership_epoch", 0) + 1
    record["observed_admission_epoch"] = record["admission_epoch"]
    from worktree_lifetime_reconcile import reconcile
    reconcile(record)
    connection.execute("INSERT OR REPLACE INTO worktree_managed_lifetimes VALUES (?, ?)",
                       (path, json.dumps(record, sort_keys=True)))
