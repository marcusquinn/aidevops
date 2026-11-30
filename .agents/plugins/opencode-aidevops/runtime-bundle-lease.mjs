// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { existsSync, mkdirSync, readFileSync, realpathSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";

// Leases taken by this process, keyed by lease path. OpenCode 2 can dispose
// and recreate plugin instances while the server keeps the module cached, so
// one process may call this repeatedly for the same bundle.
const heldLeases = new Set();

// Same contract as aidevops_runtime_bundle_lease_lock_acquire in
// runtime-bundle-lease.sh: lock dir beside the per-bundle lease dirs, owner
// PID file, dead-owner reclaim, missing-PID reclaim after 10 polls of 100 ms.
const LOCK_POLL_MS = 100;
const LOCK_MAX_POLLS = 30;
const LOCK_MISSING_PID_POLLS = 10;
const sleepCell = new Int32Array(new SharedArrayBuffer(4));

function defaultBundlesDir(env = process.env) {
  return env.AIDEVOPS_RUNTIME_BUNDLES_DIR || join(homedir(), ".aidevops", "runtime-bundles");
}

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
function acquireLeaseLock(bundlesRoot) {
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

function releaseLeaseLock(lockDir) {
  if (readLockOwner(lockDir) === process.pid) dropLock(lockDir);
}

/**
 * Write the lease under the lock. A bundle the pruner already removed gets no
 * lease (ENOENT), so no orphan lease can outlive its bundle.
 */
function writeLease(bundlesRoot, leaseDir, leasePath, agents) {
  const lockDir = acquireLeaseLock(bundlesRoot);
  try {
    if (!existsSync(agents)) {
      throw Object.assign(new Error("runtime bundle was pruned"), { code: "ENOENT" });
    }
    mkdirSync(leaseDir, { recursive: true, mode: 0o700 });
    writeFileSync(leasePath, `${agents}\n`, { mode: 0o600 });
  } finally {
    releaseLeaseLock(lockDir);
  }
}

/**
 * Register a PID lease for the runtime bundle that contains `agentsDir`, using
 * the same layout as runtime-bundle-lease.sh (`<bundles>/.leases/<id>/<pid>`).
 * Setup's pruner keeps any bundle with a live lease and reclaims leases whose
 * process has exited. The lease is removed on process exit, never on plugin
 * instance disposal. A directory outside the managed bundles root is ignored.
 * @param {string} agentsDir - the `agents` directory the plugin was loaded from
 * @param {object} [opts] - `bundlesDir` (default AIDEVOPS_RUNTIME_BUNDLES_DIR or
 *   ~/.aidevops/runtime-bundles) and `pid` (default process.pid)
 * @returns {string} the lease path, or "" when the directory is not a bundle
 */
export function leasePluginBundle(agentsDir, { bundlesDir = defaultBundlesDir(), pid = process.pid } = {}) {
  let agents = "";
  let bundlesRoot = "";
  try {
    agents = realpathSync(agentsDir);
    bundlesRoot = realpathSync(bundlesDir);
  } catch {
    return "";
  }
  const bundle = dirname(agents);
  if (basename(agents) !== "agents" || basename(bundle).startsWith(".")) return "";
  if (dirname(bundle) !== bundlesRoot) return "";
  const leaseDir = join(bundlesRoot, ".leases", basename(bundle));
  const leasePath = join(leaseDir, String(pid));
  if (heldLeases.has(leasePath)) return leasePath;
  try {
    writeLease(bundlesRoot, leaseDir, leasePath, agents);
  } catch (error) {
    // The pruner's sizing pass removes empty lease directories without the
    // lock (agent-deploy-bundle.sh _runtime_bundle_has_live_lease); retry once
    // if it won that race. A pruned bundle fails ENOENT again under the lock.
    if (error?.code !== "ENOENT") throw error;
    writeLease(bundlesRoot, leaseDir, leasePath, agents);
  }
  heldLeases.add(leasePath);
  if (pid === process.pid) {
    process.once("exit", () => {
      try {
        rmSync(leasePath, { force: true });
      } catch {
        // Setup reclaims leases of exited processes.
      }
    });
  }
  return leasePath;
}

/**
 * Plugin-load form of leasePluginBundle: never throws. An unleased bundle
 * still gets setup's age floor, so a failure is only reported.
 * @param {string} agentsDir
 * @param {object} [opts] - leasePluginBundle options plus `warn(message)`
 * @returns {string} the lease path, or "" when none was taken
 */
export function retainPluginBundle(agentsDir, { warn = (message) => console.warn(message), ...opts } = {}) {
  try {
    return leasePluginBundle(agentsDir, opts);
  } catch (error) {
    warn(`Could not retain the OpenCode plugin bundle (${error?.code || "unknown error"}).`);
    return "";
  }
}
