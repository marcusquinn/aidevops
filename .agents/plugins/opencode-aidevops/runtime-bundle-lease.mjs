// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { existsSync, mkdirSync, readFileSync, realpathSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";

// Leases taken by this process, keyed by lease path. OpenCode 2 can dispose
// and recreate plugin instances while the server keeps the module cached, so
// one process may call this repeatedly for the same bundle.
const heldLeases = new Set();

// Process-wide registry shared by every loaded copy of this module (each
// runtime bundle ships its own copy), so a newer bundle can release leases
// taken by an older one. Entries: leasePath -> { bundlesRoot, refs, seq }.
const REGISTRY_KEY = Symbol.for("aidevops.runtimeBundleLeases");
// Safety cap if plugin disposal hooks never fire for a superseded bundle.
const MAX_RETAINED_LEASES = 4;

function leaseRegistry() {
  if (!globalThis[REGISTRY_KEY]) {
    const registry = { entries: new Map(), seq: 0, exitHooked: false };
    globalThis[REGISTRY_KEY] = registry;
  }
  return globalThis[REGISTRY_KEY];
}

function hookExitCleanup(registry) {
  if (registry.exitHooked) return;
  registry.exitHooked = true;
  process.once("exit", () => {
    for (const leasePath of registry.entries.keys()) {
      try {
        rmSync(leasePath, { force: true });
      } catch {
        // Setup reclaims leases of exited processes.
      }
    }
    registry.entries.clear();
  });
}

function removeLeaseUnderLock(bundlesRoot, leasePath) {
  let lockDir = "";
  try {
    lockDir = acquireLeaseLock(bundlesRoot);
    rmSync(leasePath, { force: true });
    try {
      rmdirSync(dirname(leasePath));
    } catch {
      // Other PIDs still lease this bundle.
    }
  } catch {
    // Setup reclaims leases of exited processes; retry on a later call.
    return false;
  } finally {
    if (lockDir) releaseLeaseLock(lockDir);
  }
  return true;
}

/** Drop superseded leases no live plugin instance depends on. */
function pruneSupersededLeases(registry) {
  const entries = [...registry.entries.entries()].sort((a, b) => b[1].seq - a[1].seq);
  entries.forEach(([leasePath, entry], index) => {
    if (index === 0) return;
    if (entry.refs > 0 && index < MAX_RETAINED_LEASES) return;
    if (removeLeaseUnderLock(entry.bundlesRoot, leasePath)) {
      registry.entries.delete(leasePath);
      heldLeases.delete(leasePath);
    }
  });
}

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
  const target = resolveBundleTarget(agentsDir, bundlesDir, pid);
  if (!target) return "";
  const { agents, bundlesRoot, leaseDir, leasePath } = target;
  const registry = leaseRegistry();
  const tracked = pid === process.pid;
  if (tracked ? touchTrackedLease(registry, leasePath) : heldLeases.has(leasePath)) return leasePath;
  writeLeaseWithRetry(bundlesRoot, leaseDir, leasePath, agents);
  heldLeases.add(leasePath);
  if (tracked) registerTrackedLease(registry, bundlesRoot, leasePath);
  return leasePath;
}

/** Resolve the lease location for a managed bundle, or null when not one. */
function resolveBundleTarget(agentsDir, bundlesDir, pid) {
  let agents = "";
  let bundlesRoot = "";
  try {
    agents = realpathSync(agentsDir);
    bundlesRoot = realpathSync(bundlesDir);
  } catch {
    return null;
  }
  const bundle = dirname(agents);
  const managed = basename(agents) === "agents" && !basename(bundle).startsWith(".") && dirname(bundle) === bundlesRoot;
  if (!managed) return null;
  const leaseDir = join(bundlesRoot, ".leases", basename(bundle));
  return { agents, bundlesRoot, leaseDir, leasePath: join(leaseDir, String(pid)) };
}

/** True when this process already holds the lease on disk; marks it newest. */
function touchTrackedLease(registry, leasePath) {
  const entry = registry.entries.get(leasePath);
  if (!entry || !existsSync(leasePath)) return false;
  entry.seq = ++registry.seq;
  pruneSupersededLeases(registry);
  return true;
}

function registerTrackedLease(registry, bundlesRoot, leasePath) {
  const previous = registry.entries.get(leasePath);
  registry.entries.set(leasePath, { bundlesRoot, refs: previous?.refs ?? 0, seq: ++registry.seq });
  hookExitCleanup(registry);
  pruneSupersededLeases(registry);
}

function writeLeaseWithRetry(bundlesRoot, leaseDir, leasePath, agents) {
  try {
    writeLease(bundlesRoot, leaseDir, leasePath, agents);
  } catch (error) {
    // The pruner's sizing pass removes empty lease directories without the
    // lock (agent-deploy-bundle.sh _runtime_bundle_has_live_lease); retry once
    // if it won that race. A pruned bundle fails ENOENT again under the lock.
    if (error?.code !== "ENOENT") throw error;
    writeLease(bundlesRoot, leaseDir, leasePath, agents);
  }
}

/**
 * Release one plugin instance's hold on a bundle lease from retainPluginBundle.
 * A superseded bundle's lease is removed once no instance depends on it; the
 * newest lease stays until process exit.
 * @param {string} leasePath - value returned by retainPluginBundle
 */
export function releasePluginBundle(leasePath) {
  if (!leasePath) return;
  const registry = leaseRegistry();
  const entry = registry.entries.get(leasePath);
  if (!entry) return;
  entry.refs = Math.max(0, entry.refs - 1);
  pruneSupersededLeases(registry);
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
    const leasePath = leasePluginBundle(agentsDir, opts);
    const entry = leasePath ? leaseRegistry().entries.get(leasePath) : undefined;
    if (entry) entry.refs += 1;
    return leasePath;
  } catch (error) {
    warn(`Could not retain the OpenCode plugin bundle (${error?.code || "unknown error"}).`);
    return "";
  }
}

/**
 * One idempotent bundle-lease hold for a plugin instance.
 * @returns {() => void} release function
 */
export function retainPluginBundleHandle(agentsDir, opts) {
  const leasePath = retainPluginBundle(agentsDir, opts);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    releasePluginBundle(leasePath);
  };
}
