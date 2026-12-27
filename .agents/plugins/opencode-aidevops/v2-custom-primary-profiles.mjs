// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { readdirSync, readFileSync, realpathSync } from "node:fs";
import { join, sep } from "node:path";
import { deniedTools } from "./v2-agent-profiles.mjs";

const CUSTOM_FILE = /^[a-z0-9][a-z0-9-]*\.md$/;
const INDEX_ROW = /^[^,\n]+,([a-z0-9-]+\.md),/;

function indexedPrimaryFiles(root) {
  const files = new Set();
  try {
    const index = readFileSync(join(root, "subagent-index.toon"), "utf8");
    const block = /<!--TOON:agents\[\d+\]\{name,file,purpose,model_tier,triggers\}:\n([\s\S]*?)-->/.exec(index)?.[1] || "";
    for (const row of block.trim().split("\n")) {
      const match = INDEX_ROW.exec(row.trim());
      if (match) files.add(match[1]);
    }
  } catch {
    // Missing index leaves only custom-dir containment active.
  }
  return files;
}

function customDisplayName(filename) {
  return filename
    .replace(/\.md$/, "")
    .split("-")
    .map((word) => word[0].toUpperCase() + word.slice(1))
    .join("-");
}

function allowedCustomRoots(root) {
  const roots = [];
  for (const dir of ["custom", "draft"]) {
    try {
      roots.push(realpathSync(join(root, dir)));
    } catch {
      // Optional tier directory absent.
    }
  }
  return roots;
}

function resolveContainedPath(root, file, roots) {
  let real;
  try {
    real = realpathSync(join(root, file));
  } catch {
    return null;
  }
  // #aidevops:trust-boundary — only follow symlinks contained inside custom/ or draft/.
  const withinCustom = roots.some((base) => real.startsWith(`${base}${sep}`));
  return real === join(root, file) || withinCustom ? real : null;
}

function parseCustomPrimary(real, file, name) {
  const source = readFileSync(real, "utf8").trim();
  const frontmatter = /^---\n([\s\S]*?)\n---/.exec(source)?.[1];
  const isPrimary = Boolean(frontmatter && /^mode:[ \t]*primary[ \t]*$/m.test(frontmatter));
  const denied = isPrimary ? deniedTools(source) : null;
  if (!denied) return null;
  const descMatch = /^description:[ \t]*(.+?)[ \t]*$/m.exec(frontmatter);
  const description = descMatch
    ? descMatch[1].replace(/^['"]|['"]$/g, "").trim()
    : `Read ~/.aidevops/agents/${file}`;
  return { name, description, system: source, denied };
}

function customPrimaryFromFile(context, file) {
  const eligible = CUSTOM_FILE.test(file) && !context.coreFiles.has(file);
  const name = eligible ? customDisplayName(file) : "";
  const real = name && !context.reserved.has(name)
    ? resolveContainedPath(context.root, file, context.roots)
    : null;
  return real ? parseCustomPrimary(real, file, name) : null;
}

/** Discover synced custom/draft mode: primary agents from the deployed agents root. */
export function loadV2CustomPrimaryProfiles(agentsDir, reservedProfiles = [], options = {}) {
  if (options.restricted) return [];
  try {
    const root = realpathSync(agentsDir);
    const names = [...reservedProfiles].map((entry) => (typeof entry === "string" ? entry : entry.name));
    const context = {
      root,
      roots: allowedCustomRoots(root),
      coreFiles: indexedPrimaryFiles(root),
      reserved: new Set(names),
    };
    const entries = [];
    for (const file of readdirSync(root).sort()) {
      const profile = customPrimaryFromFile(context, file);
      if (profile) {
        entries.push(profile);
        context.reserved.add(profile.name);
      }
    }
    return entries;
  } catch {
    return [];
  }
}

export function registerV2CustomPrimaryProfiles(editor, profiles) {
  let registered = 0;
  for (const profile of profiles) {
    if (editor.get(profile.name)) continue; // Operator/project/core profiles take precedence.
    editor.update(profile.name, (agent) => {
      agent.name = profile.name;
      agent.description = profile.description;
      agent.system = profile.system;
      agent.mode = "primary";
      agent.hidden = false;
      agent.permissions.push(...profile.denied);
    });
    registered++;
  }
  return registered;
}
