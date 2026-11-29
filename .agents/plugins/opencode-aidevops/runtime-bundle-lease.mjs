// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";

// Leases taken by this process, keyed by lease path. OpenCode 2 can dispose
// and recreate plugin instances while the server keeps the module cached, so
// one process may call this repeatedly for the same bundle.
const heldLeases = new Set();

function defaultBundlesDir(env = process.env) {
  return env.AIDEVOPS_RUNTIME_BUNDLES_DIR || join(homedir(), ".aidevops", "runtime-bundles");
}

function writeLease(leaseDir, leasePath, agents) {
  mkdirSync(leaseDir, { recursive: true, mode: 0o700 });
  writeFileSync(leasePath, `${agents}\n`, { mode: 0o600 });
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
    writeLease(leaseDir, leasePath, agents);
  } catch (error) {
    // The pruner removes empty lease directories (agent-deploy-bundle.sh
    // _runtime_bundle_has_live_lease); recreate once if it won that race.
    if (error?.code !== "ENOENT") throw error;
    writeLease(leaseDir, leasePath, agents);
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
