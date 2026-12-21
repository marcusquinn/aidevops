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
    uiFont: ["Inter", "OpenMono"],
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

function value(settings, key) {
  return key.split(".").reduce((data, field) => data?.[field], settings);
}

async function checkRestorePoint(file, keys, optional = false) {
  if (!keys.length) return;
  let original;
  try {
    original = JSON.parse(await readFile(file, "utf8"));
  } catch (error) {
    if (optional && error.code === "ENOENT") return;
    throw error;
  }
  if (!Array.isArray(original) || !keys.every(key => original.includes(key))) {
    throw new Error("Different Desktop restore point exists. Preserve it before changing this profile.");
  }
}

async function recordChanges(group, dir, file, live, before) {
  const changed = Object.keys(groups[group]).filter(key => {
    const [stock, preferred] = groups[group][key];
    return same(value(before, key), stock) && same(value(live, key), preferred);
  });
  if (changed.length) {
    // Only stock values can be replaced. Store names, never raw preferences.
    await mkdir(dir, { recursive: true, mode: 0o700 });
    try {
      await writeFile(file, JSON.stringify(changed), { flag: "wx", mode: 0o600 });
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
      await checkRestorePoint(file, changed);
    }
  }
  return { patch: {}, changed, skipped: [] };
}

function planField(plan, key, current, source, target) {
  if (same(current, target)) return;
  if (!same(current, source)) {
    plan.skipped.push(key);
    return;
  }
  const [parent, child] = key.split(".");
  if (child) (plan.patch[parent] ??= {})[child] = target;
  else plan.patch[parent] = target;
  plan.changed.push(key);
}

async function preview(fields, live, file, restore) {
  const plan = { patch: {}, changed: [], skipped: [] };
  const saved = restore ? JSON.parse(await readFile(file, "utf8")) : [];
  if (!Array.isArray(saved)) throw new Error("Invalid Desktop restore point.");
  for (const [key, [stock, preferred]] of Object.entries(fields)) {
    if (restore && !saved.includes(key)) continue;
    if (restore) planField(plan, key, value(live, key), preferred, stock);
    else planField(plan, key, value(live, key), stock, preferred);
  }
  // Catch incompatible pre-OpenMono records before offering an unrecordable patch.
  if (!restore) await checkRestorePoint(file, plan.changed, true);
  return plan;
}

export async function profilePlan(action, group, live, dir, before) {
  if (!Object.hasOwn(groups, group) || !["fields", "audit", "record", "restore"].includes(action)) {
    throw new Error("Unknown Desktop profile request");
  }
  // Old records store names only. Keep the former mapping for restore, never audit.
  const restorable = group === "workflow"
    ? { ...groups.workflow, terminalPlacement: ["side", "bottom"] }
    : groups[group];
  if (action === "fields") return { fields: Object.keys(restorable) };
  const file = join(dir, `${group}.json`);
  if (action === "record") return recordChanges(group, dir, file, live, before);
  const restore = action === "restore";
  return preview(restore ? restorable : groups[group], live, file, restore);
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
