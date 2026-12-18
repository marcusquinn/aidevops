// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { mkdirSync, readFileSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// Same contract as aidevops_runtime_bundle_lease_lock_acquire in
// runtime-bundle-lease.sh: lock dir beside the per-bundle lease dirs, owner
// PID file, dead-owner reclaim, missing-PID reclaim after 10 polls of 100 ms.
const LOCK_POLL_MS = 100;
const LOCK_MAX_POLLS = 30;
const LOCK_MISSING_PID_POLLS = 10;
const sleepCell = new Int32Array(new SharedArrayBuffer(4));

function pidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === "EPERM";
  }
}

function readLockOwner(lockDir) {
  try {
    const owner = readFileSync(join(lockDir, "pid"), "utf8").trim();
    return /^[0-9]+$/.test(owner) ? Number(owner) : 0;
  } catch {
    return 0;
  }
}

function dropLock(lockDir) {
  rmSync(join(lockDir, "pid"), { force: true });
  try {
    rmdirSync(lockDir);
  } catch {
    // Another process reclaimed or re-took it.
  }
}

/** One atomic attempt; false while another process holds the lock. */
function tryTakeLock(leasesRoot, lockDir) {
  try {
    mkdirSync(leasesRoot, { recursive: true, mode: 0o700 });
    mkdirSync(lockDir);
    writeFileSync(join(lockDir, "pid"), `${process.pid}\n`);
    return true;
  } catch (error) {
    if (error?.code !== "EEXIST" && error?.code !== "ENOENT") throw error;
    return false;
  }
}

/**
 * Reclaim a dead or ownerless lock. Returns -1 when reclaimed, otherwise the
 * updated count of consecutive polls that found no owner PID.
 */
function reclaimStaleLock(lockDir, missingPolls) {
  const owner = readLockOwner(lockDir);
  if (owner && pidAlive(owner)) return 0;
  if (!owner && missingPolls + 1 < LOCK_MISSING_PID_POLLS) return missingPolls + 1;
  dropLock(lockDir);
  return -1;
}

/** Take the lease-publication lock, or throw ETIMEDOUT within ~3 s. */
export function acquireLeaseLock(bundlesRoot) {
  const leasesRoot = join(bundlesRoot, ".leases");
  const lockDir = join(leasesRoot, ".lock.d");
  let missingPolls = 0;
  let waits = 0;
  while (!tryTakeLock(leasesRoot, lockDir)) {
    const next = reclaimStaleLock(lockDir, missingPolls);
    missingPolls = Math.max(next, 0);
    if (next >= 0) {
      if (waits >= LOCK_MAX_POLLS) {
        throw Object.assign(new Error("runtime bundle lease lock busy"), { code: "ETIMEDOUT" });
      }
      waits += 1;
      Atomics.wait(sleepCell, 0, 0, LOCK_POLL_MS);
    }
  }
  return lockDir;
}

export function releaseLeaseLock(lockDir) {
  if (readLockOwner(lockDir) === process.pid) dropLock(lockDir);
}
