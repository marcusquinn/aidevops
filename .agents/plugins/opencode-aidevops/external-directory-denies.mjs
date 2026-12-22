// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43530: opt-in OpenCode V2 managed deny list for external directories
// (for example /Volumes on macOS, /media and /mnt on Linux).
// This is a tool-permission boundary, not an OS sandbox.

import { readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { canonicalRootFor, readRegistry } from "./external-read-isolation.mjs";

const ENV_KEY = "AIDEVOPS_OPENCODE_DENIED_EXTERNAL_DIRECTORIES";

function expandHome(value, home) {
  if (value === "~") return home;
  return value.startsWith("~/") ? join(home, value.slice(2)) : value;
}

function resolvedPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return path.replace(/\/+$/, "");
  }
}

function parseEnvList(raw) {
  const trimmed = raw.trim();
  if (!trimmed) return [];
  if (trimmed.startsWith("[")) {
    try {
      const parsed = JSON.parse(trimmed);
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return [];
    }
  }
  return trimmed.split(",").map((entry) => entry.trim()).filter(Boolean);
}

function readDeniedDirectoriesSetting(settingsFile) {
  try {
    const parsed = JSON.parse(readFileSync(settingsFile, "utf8"));
    const value = parsed?.runtime?.opencode?.denied_external_directories;
    return Array.isArray(value) ? value : [];
  } catch {
    return [];
  }
}

function rawConfiguredEntries(env, home, options) {
  if (Array.isArray(options?.deniedDirectories)) return options.deniedDirectories;
  if (env && Object.hasOwn(env, ENV_KEY) && typeof env[ENV_KEY] === "string") {
    return parseEnvList(env[ENV_KEY]);
  }
  const settingsFile = options?.settingsFile || env?.AIDEVOPS_SETTINGS_FILE ||
    join(home, ".config", "aidevops", "settings.json");
  return readDeniedDirectoriesSetting(settingsFile);
}

function stripTrailingGlob(value) {
  let cleaned = value.trim().replace(/\/+$/, "");
  if (cleaned.endsWith("/**")) cleaned = cleaned.slice(0, -3);
  else if (cleaned.endsWith("/*")) cleaned = cleaned.slice(0, -2);
  return cleaned.replace(/\/+$/, "");
}

function isUnsafePath(path, homes) {
  if (!path || path === "/" || /[*?\n\r\0]/.test(path)) return true;
  return homes.some((home) => home === path || home.startsWith(`${path}/`));
}

function pathAliases(value, home, homes) {
  if (typeof value !== "string") return [];
  const cleaned = stripTrailingGlob(value);
  if (!cleaned || cleaned.split("/").includes("..")) return [];
  const withHome = expandHome(cleaned, home);
  if (!withHome.startsWith("/") || /[*?\n\r\0]/.test(withHome)) return [];
  const expanded = resolve(withHome);
  const physical = resolvedPath(expanded);
  if (isUnsafePath(expanded, homes) || isUnsafePath(physical, homes)) return [];
  return physical === expanded ? [expanded] : [expanded, physical];
}

export function isWithinAnyRoot(candidate, roots) {
  const base = candidate.endsWith("/**") ? candidate.slice(0, -3) : candidate;
  return roots.some((root) => base === root || base.startsWith(`${root}/`));
}

function expandRootPair(root) {
  return [root, `${root}/**`];
}

/**
 * Resolve normalized, validated denied external-directory root paths.
 * Empty when unset, empty, or malformed.
 */
export function configuredExternalDirectoryDenyRoots(env = process.env, home = homedir(), options = {}) {
  const homes = [resolve(home), resolvedPath(home)];
  const roots = new Set();
  for (const entry of rawConfiguredEntries(env, home, options)) {
    for (const alias of pathAliases(entry, home, homes)) roots.add(alias);
  }
  return [...roots];
}

/**
 * Return `<root>` and `<root>/**` deny patterns for configured external directories.
 */
export function configuredExternalDirectoryDenies(env = process.env, home = homedir(), options = {}) {
  return configuredExternalDirectoryDenyRoots(env, home, options).flatMap(expandRootPair);
}

/**
 * Return `<repo>` and `<repo>/**` allow patterns for repositories that sit
 * beneath a configured denied root, so the session's own project/canonical repo
 * (and, when `isolate_external_reads` is off, other registered repos) keep
 * working on denied volumes. Empty whenever no deny roots are configured.
 */
export function configuredExternalDirectoryRepoAllows(
  deniedRoots,
  repositoryDir,
  isolation = null,
  env = process.env,
  home = homedir(),
) {
  if (!Array.isArray(deniedRoots) || !deniedRoots.length) return [];
  const homes = [resolve(home), resolvedPath(home)];
  const allowed = new Set();
  const addIfDenied = (candidate) => {
    for (const alias of pathAliases(candidate, home, homes)) {
      if (isWithinAnyRoot(alias, deniedRoots)) allowed.add(alias);
    }
  };
  if (typeof repositoryDir === "string" && repositoryDir) {
    addIfDenied(repositoryDir);
    const canonical = canonicalRootFor(repositoryDir);
    if (canonical) addIfDenied(canonical);
  }
  if (!isolation) {
    const registry = readRegistry(env, home);
    for (const { entry, root } of registry?.registered || []) {
      addIfDenied(entry.path);
      addIfDenied(root);
    }
  }
  return [...allowed].sort().flatMap(expandRootPair);
}

export function hasWildcardExternalDirectoryDeny(agent) {
  return (agent?.permissions || []).some(
    (rule) => rule?.effect === "deny" && rule?.resource === "*"
      && (rule?.action === "external_directory" || rule?.action === "*"),
  );
}

export function buildV2ExternalDirectoryRuleSets({
  managedAllows,
  collisionDenies,
  env = process.env,
  home = homedir(),
  isolation = null,
  options = {},
}) {
  const toRule = (effect) => (path) => ({
    action: "external_directory",
    resource: expandHome(path, home),
    effect,
  });
  const deniedRoots = configuredExternalDirectoryDenyRoots(env, home, options);
  const configuredDenies = deniedRoots.flatMap(expandRootPair).map(toRule("deny"));
  const allows = managedAllows.map(toRule("allow"));
  const outerAllows = deniedRoots.length
    ? allows.filter((rule) => !isWithinAnyRoot(rule.resource, deniedRoots))
    : allows;
  const innerAllows = deniedRoots.length
    ? allows.filter((rule) => isWithinAnyRoot(rule.resource, deniedRoots))
    : [];
  const repoAllows = configuredExternalDirectoryRepoAllows(
    deniedRoots,
    options.repositoryDir,
    isolation,
    env,
    home,
  ).map(toRule("allow"));
  const denies = collisionDenies.map(toRule("deny"));
  return {
    restricted: [...outerAllows, ...configuredDenies, ...innerAllows, ...denies],
    standard: [...outerAllows, ...configuredDenies, ...innerAllows, ...repoAllows, ...denies],
  };
}
