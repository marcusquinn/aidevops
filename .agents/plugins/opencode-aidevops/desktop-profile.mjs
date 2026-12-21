// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Rune owns preferences. Never open its private store, or return a whole settings tree.
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

// [stock 2.6.6, recommendation]. Unknown and user-customised values are left alone.
const groups = {
  workflow: {
    theme: ["oc-2", "amoled"],
    terminalPlacement: ["side", "bottom"],
    wrapCodeBlocks: [false, true],
    fileLinks: ["side-panel", "file-manager"],
    "notifications.agent": [false, true],
    "newNavigation.mode": ["tabs", "sessions"],
    "newNavigation.groupBy": ["none", "project"],
    "newNavigation.rowActions": [[], ["pin", "hideUntilReply"]],
    "newNavigation.hideAction": ["ask", "forever"],
  },
  experimental: Object.fromEntries([
    "readability", "timelineTiles", "transcriptMedia", "modelRoles",
    "snoozeTabs", "sources", "developer.rewind",
  ].map(key => [key, [false, true]])),
};

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

export async function profilePlan(action, group, live, dir, before) {
  if (!Object.hasOwn(groups, group) || !["fields", "audit", "record", "restore"].includes(action)) {
    throw new Error("Unknown Desktop profile request");
  }
  if (action === "fields") return { fields: Object.keys(groups[group]) };
  const file = join(dir, `${group}.json`);
  const patch = {};
  const skipped = [];
  const changed = [];
  const saved = action === "restore" ? JSON.parse(await readFile(file, "utf8")) : [];
  for (const [key, [stock, preferred]] of Object.entries(groups[group])) {
    const [parent, child] = key.split(".");
    const current = child ? live[parent]?.[child] : live[parent];
    if (action === "record") {
      const old = child ? before[parent]?.[child] : before[parent];
      if (same(old, stock) && same(current, preferred)) changed.push(key);
      continue;
    }
    const restore = action === "restore";
    if (restore && !saved.includes(key)) continue;
    if (same(current, restore ? stock : preferred)) continue;
    if (!same(current, restore ? preferred : stock)) {
      skipped.push(key);
      continue;
    }
    const target = child ? (patch[parent] ??= {}) : patch;
    target[child ?? parent] = restore ? stock : preferred;
    changed.push(key);
  }
  if (action === "record" && changed.length) {
    // The only possible originals are the documented stock values. Save keys,
    // never caller-supplied values, server scopes, credentials or permissions.
    await mkdir(dir, { recursive: true, mode: 0o700 });
    try {
      await writeFile(file, JSON.stringify(changed), { flag: "wx", mode: 0o600 });
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
      const original = JSON.parse(await readFile(file, "utf8"));
      if (!changed.every(key => original.includes(key))) {
        throw new Error("Different Desktop restore point exists. Preserve it before changing this profile.");
      }
    }
  }
  return { patch, changed, skipped };
}

export function desktopProfileTool(tool) {
  const z = tool.schema;
  return tool({
    description: "Desktop 2.6.6. Get fields first. Within Code Mode project rune.settings_get().settings to ONLY those keys (retain nesting); pass JSON string as live. Preview audit or restore. After consent apply only patch via rune.settings_set. After successful apply use record with before and read-back live to save verified rollback keys. Never log raw settings.",
    args: {
      action: z.enum(["fields", "audit", "record", "restore"]),
      group: z.enum(["workflow", "experimental"]),
      live: z.string().optional(),
      before: z.string().optional(),
    },
    async execute({ action, group, live = "{}", before = "{}" }) {
      return JSON.stringify(await profilePlan(action, group, JSON.parse(live),
        join(homedir(), ".aidevops", "desktop-profiles", "2.6.6"), JSON.parse(before)));
    },
  });
}
