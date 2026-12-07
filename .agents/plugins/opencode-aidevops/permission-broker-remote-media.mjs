// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { lstatSync, readFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import {
  MAX_MEDIA_ROOTS,
  isOwnedSafeDirectory,
  validateMediaRootPath,
} from "../../scripts/team-interface-buzz-media-roots.mjs";
import { isReadOnlyRequestWithin } from "./permission-broker-read-only-root.mjs";

const BUZZ_MEDIA_DIRNAME = "buzz-agent-media";

function normalizeRoot(value) {
  return typeof value === "string" ? value.replaceAll("\\", "/").replace(/\/+$/, "") : "";
}

function readLinkedWorktreeParent(realProject) {
  const gitMarker = join(realProject, ".git");
  try {
    if (!lstatSync(gitMarker).isFile()) return "";
    const match = /^gitdir:\s*(.+)$/m.exec(readFileSync(gitMarker, "utf8"));
    if (!match) return "";
    const realGitDir = realpathSync(resolve(realProject, match[1].trim()));
    const parent = dirname(realGitDir);
    if (!parent.endsWith(`${sep}worktrees`) && !parent.endsWith("/worktrees")) return "";
    return realpathSync(dirname(dirname(parent)));
  } catch {
    return "";
  }
}

// Resolve a canonical checkout or linked worktree to its parent canonical root
// without spawning git inside the permission-broker hot path.
function canonicalRepositoryRoot(projectRoot) {
  if (typeof projectRoot !== "string" || !isAbsolute(projectRoot)) return "";
  try {
    const realProject = realpathSync(projectRoot);
    return readLinkedWorktreeParent(realProject) || realProject;
  } catch {
    return "";
  }
}

function expandHomePath(raw, home) {
  if (typeof raw !== "string" || !raw.trim() || raw !== raw.trim() || raw === "~") return "";
  return raw.startsWith("~/") ? join(home, raw.slice(2)) : raw;
}

function resolveRegisteredEntry(reposFile, home, activeRepo) {
  let config;
  try {
    config = JSON.parse(readFileSync(reposFile, "utf8"));
  } catch {
    return { matchedEntry: null, registeredRoots: [] };
  }
  const entries = Array.isArray(config?.initialized_repos) ? config.initialized_repos : [];
  const registeredRoots = [];
  let matchedEntry = null;
  for (const entry of entries) {
    const expanded = expandHomePath(entry?.path, home);
    if (!expanded || !isAbsolute(expanded)) continue;
    try {
      const realEntry = realpathSync(expanded);
      registeredRoots.push(realEntry);
      if (realEntry === activeRepo) matchedEntry = entry;
    } catch {
      // Skip missing registered repositories while scanning siblings.
    }
  }
  return { matchedEntry, registeredRoots };
}

// GH#41975 #aidevops:trust-boundary: load and re-validate active-project
// `buzz_media_roots` from owner-controlled repos.json (never .aidevops.json).
export function activeProjectMediaRoots(reposFile, home, projectRoot) {
  const activeRepo = canonicalRepositoryRoot(projectRoot);
  if (!activeRepo) return [];
  const { matchedEntry, registeredRoots } = resolveRegisteredEntry(reposFile, home, activeRepo);
  const declared = matchedEntry?.buzz_media_roots;
  if (!Array.isArray(declared) || declared.length === 0 || declared.length > MAX_MEDIA_ROOTS) return [];
  return declared
    .map((rawRoot) => validateMediaRootPath(rawRoot, home, registeredRoots))
    .filter((result) => result.ok)
    .map((result) => result.canonical);
}

// Resolve only the OS temp-dir prefix (e.g. macOS /var -> /private/var) while
// strictly rejecting any symlink on buzz-agent-media itself.
export function verifiedBuzzMediaDir(overrideDir) {
  if (overrideDir) {
    const real = isOwnedSafeDirectory(overrideDir);
    return real ? { lexical: normalizeRoot(overrideDir), real: normalizeRoot(real) } : null;
  }
  try {
    const rawTmp = tmpdir();
    const realTmp = realpathSync(rawTmp);
    const real = isOwnedSafeDirectory(join(realTmp, BUZZ_MEDIA_DIRNAME));
    if (!real) return null;
    return {
      lexical: normalizeRoot(join(rawTmp, BUZZ_MEDIA_DIRNAME)),
      real: normalizeRoot(real),
    };
  } catch {
    return null;
  }
}

function buildStrictRootSet(mediaRoots, buzzDir) {
  const rootSet = { roots: [], realRoots: [] };
  for (const item of mediaRoots) {
    const normalized = normalizeRoot(item);
    if (!normalized) continue;
    rootSet.roots.push(normalized);
    rootSet.realRoots.push(normalized);
  }
  if (buzzDir?.real) {
    rootSet.realRoots.push(buzzDir.real);
    rootSet.roots.push(buzzDir.real);
    if (buzzDir.lexical && buzzDir.lexical !== buzzDir.real) {
      rootSet.roots.push(buzzDir.lexical);
    }
  }
  return rootSet;
}

// GH#41975 #aidevops:trust-boundary: remote-interactive sessions may read
// (read/glob/list only, never grep/write/edit/bash) inside the active
// project's validated buzz_media_roots and the verified Buzz attachment dir.
export function isRemoteMediaRead(context, raw, forbiddenPattern, reposFile) {
  const callID = raw?.tool?.callID || raw?.callID || "";
  if (context.toolCalls.get(callID)?.tool === "grep") return false;
  const projectRoot = context.projectRoot || process.env.AIDEVOPS_REMOTE_PROJECT_ROOT || "";
  const mediaRoots = activeProjectMediaRoots(reposFile, context.home, projectRoot);
  const buzzDir = verifiedBuzzMediaDir(context.buzzMediaDir);
  if (mediaRoots.length === 0 && !buzzDir) return false;
  const forbidden = { test: (value) => forbiddenPattern.test(value) || value.split("/").includes(".git") };
  return isReadOnlyRequestWithin(context, raw, forbidden, buildStrictRootSet(mediaRoots, buzzDir));
}
