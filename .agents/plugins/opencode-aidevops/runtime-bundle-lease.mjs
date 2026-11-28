// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";

// Use the same PID lease format as runtime-bundle-lease.sh. OpenCode can
// dispose individual plugin instances while the server still has the module
// cached. Leave lease reclamation to the pruner after the process exits.
export function leasePluginBundle(moduleAgentsDir, bundlesDir) {
  const agents = realpathSync(moduleAgentsDir);
  const bundle = dirname(agents);
  if (basename(agents) !== "agents" || basename(bundle).startsWith(".")) return;
  if (dirname(bundle) !== realpathSync(bundlesDir)) return;
  const leases = join(dirname(bundle), ".leases", basename(bundle));
  mkdirSync(leases, { recursive: true, mode: 0o700 });
  try {
    writeFileSync(join(leases, String(process.pid)), `${agents}\n`, { flag: "wx", mode: 0o600 });
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
}
