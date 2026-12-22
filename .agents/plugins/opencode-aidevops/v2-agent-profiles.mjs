// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import {
  configuredExternalDirectoryDenyRoots,
  configuredExternalDirectoryRepoAllows,
  isolatedExternalDirectoryDenies,
  isWithinAnyRoot,
  managedExternalDirectories,
  resolveExternalReadIsolation,
} from "./config-safety-guards.mjs";

const SOURCE = /^([A-Za-z0-9 +.-]+),([a-z0-9-]+\.md),([^\n]*?),((?:simple|standard|thinking))(?:,|$)/;
// Host releases differ (shell/bash, subagent/task); rules for unused aliases never match.
const ACTIONS = { bash: ["shell", "bash"], task: ["subagent", "task"], write: ["edit"], patch: ["edit"] };

function toolLines(frontmatter) {
  const lines = [];
  let tools = false;
  for (const line of frontmatter.split("\n")) {
    if (line === "tools:") { tools = true; continue; }
    if (tools && !line.startsWith("  ")) tools = false;
    if (tools) lines.push(line);
  }
  return lines;
}

function deniedTools(source) {
  const frontmatter = /^---\n([\s\S]*?)\n---/.exec(source)?.[1];
  if (!frontmatter) return null;
  const denied = [];
  for (const line of toolLines(frontmatter)) {
    const match = /^  ([a-z][a-z0-9_-]*): (true|false)$/.exec(line);
    if (!match) return null; // Never silently drop a restrictive tool rule.
    if (match[2] === "false") {
      for (const action of ACTIONS[match[1]] || [match[1]]) denied.push({ action, resource: "*", effect: "deny" });
    }
  }
  return denied;
}

function primaryFromRow(root, row, names) {
  const match = SOURCE.exec(row.trim());
  if (!match || names.has(match[1])) return null;
  const [, name, file, description] = match;
  const path = join(root, file);
  if (realpathSync(path) !== path) return null;
  const source = readFileSync(path, "utf8").trim();
  const denied = deniedTools(source);
  // Parse permissions from the original. Only the coordinator has a known
  // metadata-only header; never strip operator or specialist instructions.
  const system = name === "Build+" && file === "build-plus.md"
    ? source.replace(/^---\nname: build-plus\n[\s\S]*?\n---\n+(?=<!-- SPDX-License-Identifier: MIT -->)/, "")
    : source;
  return denied && system && description ? { name, description, system, denied } : null;
}

/** Derive V2 primaries from the same audited index and source files used by V1. */
export function loadV2PrimaryProfiles(agentsDir) {
  try {
    const root = realpathSync(agentsDir);
    const index = readFileSync(join(root, "subagent-index.toon"), "utf8");
    const block = /<!--TOON:agents\[\d+\]\{name,file,purpose,model_tier,triggers\}:\n([\s\S]*?)-->/.exec(index)?.[1];
    if (!block) return [];
    const entries = [];
    const names = new Set();
    for (const row of block.trim().split("\n")) {
      const profile = primaryFromRow(root, row, names);
      if (!profile) return [];
      entries.push(profile);
      names.add(profile.name);
    }
    const coordinator = entries.find(({ name }) => name === "Build+");
    if (!coordinator) return [];
    const specialists = [...names].filter((name) => name !== coordinator.name);
    if (specialists.length) {
      coordinator.system += `\n\nSpecialist guides (subagent-index.toon): ${specialists.join(", ")}. ` +
        "Read the matching guide on demand; only runtime-listed subagents are callable.";
    }
    return entries;
  } catch {
    return []; // No canonical source means keep the host Build fallback.
  }
}

function readSpecialistVisibilitySetting(settingsFile) {
  try {
    const parsed = JSON.parse(readFileSync(settingsFile, "utf8"));
    return parsed?.runtime?.opencode?.specialist_visibility;
  } catch {
    // Missing or unreadable settings keep the Build+-only default.
    return undefined;
  }
}

/**
 * Precedence (reference/settings.md): explicit AIDEVOPS_SPECIALIST_VISIBILITY
 * env var > runtime.opencode.specialist_visibility in settings.json > "hide".
 */
export function resolveSpecialistVisibility(env = process.env, home = homedir(), options = {}) {
  const override = typeof env?.AIDEVOPS_SPECIALIST_VISIBILITY === "string"
    ? env.AIDEVOPS_SPECIALIST_VISIBILITY.trim()
    : "";
  if (override) return override === "show";
  const settingsFile = options.settingsFile || env?.AIDEVOPS_SETTINGS_FILE ||
    join(home, ".config", "aidevops", "settings.json");
  return readSpecialistVisibilitySetting(settingsFile) === "show";
}

export function registerV2PrimaryProfiles(editor, profiles, env = process.env, home = homedir(), options = {}) {
  if (!profiles.some((profile) => profile.name === "Build+")) return false;
  const showSpecialists = resolveSpecialistVisibility(env, home, options);
  for (const profile of profiles) {
    if (editor.get(profile.name)) continue; // Operator/project profiles take precedence.
    editor.update(profile.name, (agent) => {
      agent.name = profile.name;
      agent.description = profile.description;
      agent.system = profile.system;
      // Selector visibility is not permission or worker eligibility. Direct
      // --agent runs require primary mode even for a specialist.
      agent.mode = "primary";
      agent.hidden = profile.name !== "Build+" && !showSpecialists;
      agent.permissions.push(...profile.denied);
    });
  }
  const primary = editor.get("Build+");
  if (!primary || primary.mode !== "primary" || primary.hidden) return false;
  editor.default("Build+");
  editor.remove("build");
  return true;
}

function hasWildcardExternalDirectoryDeny(agent) {
  return (agent?.permissions || []).some(
    (rule) => rule?.effect === "deny" && rule?.resource === "*"
      && (rule?.action === "external_directory" || rule?.action === "*"),
  );
}

/**
 * V2 counterpart of V1 registerManagedDirectoryPermissions: allow the same
 * managed external directories (deployed agents, aidevops config, worktree
 * base, temp) on every agent. Rules are appended because V2 uses the last
 * matching rule. Optional configured denies (GH#43530) precede the managed
 * allows and matched repository allows so worktree bases and registered repos
 * on denied volumes keep working, while collision denies (GH#41159) stay last
 * and wildcard-denied agents (such as research-only) are not widened.
 * Hosts that ask for external_directory by default would otherwise send every
 * headless read of deployed workflows to the broker (GH#35170).
 * Read/edit/write fencing remains per-action.
 */
export function registerV2ManagedDirectoryPermissions(editor, env = process.env, home = homedir(), options = {}) {
  const isolation = options.isolation !== undefined
    ? options.isolation
    : resolveExternalReadIsolation(options.repositoryDir, env, home);
  const expand = (path) => (path === "~" || path.startsWith("~/") ? `${home}${path.slice(1)}` : path);
  const toRule = (effect) => (path) => ({ action: "external_directory", resource: expand(path), effect });
  const deniedRoots = configuredExternalDirectoryDenyRoots(env, home, options);
  const configuredDenies = deniedRoots.flatMap((root) => [root, `${root}/**`]).map(toRule("deny"));
  const managedAllows = managedExternalDirectories(env, isolation, home).map(toRule("allow"));
  // Managed allows outside denied roots precede configured denies (so denying a
  // subpath under a broad allow like tmpdir still takes effect); managed allows
  // inside a denied root (such as a worktree base on /Volumes/<name>) follow so
  // they stay accessible.
  const outerManagedAllows = deniedRoots.length
    ? managedAllows.filter((rule) => !isWithinAnyRoot(rule.resource, deniedRoots))
    : managedAllows;
  const innerManagedAllows = deniedRoots.length
    ? managedAllows.filter((rule) => isWithinAnyRoot(rule.resource, deniedRoots))
    : [];
  const repoAllows = configuredExternalDirectoryRepoAllows(
    deniedRoots,
    options.repositoryDir,
    isolation,
    env,
    home,
  ).map(toRule("allow"));
  // GH#41159: collision denies follow all allows (last matching rule wins).
  const collisionDenies = isolatedExternalDirectoryDenies(env, isolation, home).map(toRule("deny"));
  const restrictedRules = [...outerManagedAllows, ...configuredDenies, ...innerManagedAllows, ...collisionDenies];
  const standardRules = [...outerManagedAllows, ...configuredDenies, ...innerManagedAllows, ...repoAllows, ...collisionDenies];
  let updated = 0;
  for (const agent of editor.list()) {
    const selected = hasWildcardExternalDirectoryDeny(agent) ? restrictedRules : standardRules;
    editor.update(agent.id, (draft) => draft.permissions.push(...selected.map((rule) => ({ ...rule }))));
    updated++;
  }
  return updated;
}
