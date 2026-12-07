// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { lstatSync, readFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import {
  MAX_MEDIA_ROOTS,
  hasSymlinkComponent,
  isOwnedSafeDirectory,
  normalizeKnownOsTempPrefix,
  validateMediaRootPath,
} from "../../scripts/team-interface-buzz-media-roots.mjs";
import { isReadOnlyRequestWithin } from "./permission-broker-read-only-root.mjs";

const BUZZ_MEDIA_DIRNAME = "buzz-agent-media";
const MAX_REPOS_BYTES = 1024 * 1024;

function normalizeRoot(value) {
  return typeof value === "string" ? value.replaceAll("\\", "/").replace(/\/+$/, "") : "";
}

function worktreeBackPointerMatches(realGitDir, realGitMarker) {
  const backPointer = join(realGitDir, "gitdir");
  if (!lstatSync(backPointer).isFile()) return false;
  const rawTarget = readFileSync(backPointer, "utf8").trim();
  return Boolean(rawTarget) && realpathSync(resolve(realGitDir, rawTarget)) === realGitMarker;
}

// Verify a linked worktree's bidirectional Git back-pointer (<gitdir>/gitdir -> <worktree>/.git)
// so a writable worktree cannot forge `.git` to claim another project's identity (GH#41975).
function readVerifiedWorktreeParent(realProject) {
  const gitMarker = join(realProject, ".git");
  try {
    if (!lstatSync(gitMarker).isFile()) return "";
    const match = /^gitdir:\s*(.+)$/m.exec(readFileSync(gitMarker, "utf8"));
    if (!match) return "";
    const realGitDir = realpathSync(resolve(realProject, match[1].trim()));
    const worktreesDir = dirname(realGitDir);
    const commonGitDir = dirname(worktreesDir);
    const validLayout = basename(worktreesDir) === "worktrees" && basename(commonGitDir) === ".git";
    return validLayout && worktreeBackPointerMatches(realGitDir, realpathSync(gitMarker))
      ? realpathSync(dirname(commonGitDir))
      : "";
  } catch {
    return "";
  }
}

// Resolve a canonical checkout or verified linked worktree to its parent
// canonical root without spawning git inside the permission-broker hot path.
export function resolvePinnedProjectRepoRoot(projectRoot) {
  if (typeof projectRoot !== "string" || !isAbsolute(projectRoot)) return "";
  try {
    const realProject = realpathSync(projectRoot);
    return readVerifiedWorktreeParent(realProject) || realProject;
  } catch {
    return "";
  }
}

function readOwnedReposJson(reposFile) {
  if (!reposFile || hasSymlinkComponent(reposFile)) return null;
  try {
    const meta = lstatSync(reposFile);
    const ownerOk = typeof process.getuid !== "function" || meta.uid === process.getuid();
    const safeFile = meta.isFile() && ownerOk && (meta.mode & 0o002) === 0 && meta.size <= MAX_REPOS_BYTES;
    if (!safeFile) return null;
    const data = JSON.parse(readFileSync(reposFile, "utf8"));
    return Array.isArray(data?.initialized_repos) ? data : null;
  } catch {
    return null;
  }
}

function expandHomePath(raw, realHome) {
  if (typeof raw !== "string" || !raw.trim() || raw !== raw.trim() || raw === "~") return "";
  return raw.startsWith("~/") ? join(realHome, raw.slice(2)) : raw;
}

function resolveRegisteredEntry(reposFile, home, activeRepo) {
  const config = readOwnedReposJson(reposFile);
  if (!config) return { matchedEntry: null, registeredRoots: [] };
  let realHome;
  try { realHome = realpathSync(home); } catch { realHome = resolve(home); }
  const registeredRoots = [];
  let matchedEntry = null;
  for (const entry of config.initialized_repos) {
    const expanded = expandHomePath(entry?.path, realHome);
    const repoRoot = resolvePinnedProjectRepoRoot(expanded);
    if (!repoRoot) continue;
    registeredRoots.push(repoRoot);
    if (matchedEntry === null && repoRoot === activeRepo) matchedEntry = entry;
  }
  return { matchedEntry, registeredRoots };
}

// GH#41975 #aidevops:trust-boundary: load and re-validate active-project
// `buzz_media_roots` from owner-controlled repos.json (never .aidevops.json).
export function activeProjectMediaRoots(reposFile, home, projectRoot, pinnedRepoRoot = "") {
  const activeRepo = pinnedRepoRoot || resolvePinnedProjectRepoRoot(projectRoot);
  if (!activeRepo) return [];
  const { matchedEntry, registeredRoots } = resolveRegisteredEntry(reposFile, home, activeRepo);
  const declared = matchedEntry?.buzz_media_roots;
  if (!Array.isArray(declared) || declared.length === 0 || declared.length > MAX_MEDIA_ROOTS) return [];
  return declared
    .map((rawRoot) => validateMediaRootPath(rawRoot, home, registeredRoots))
    .filter((result) => result.ok)
    .map((result) => result.canonical);
}

// Normalize only macOS OS root temp symlinks (/var -> /private/var, /tmp -> /private/tmp)
// while strictly rejecting any symlink on TMPDIR itself or buzz-agent-media.
export function verifiedBuzzMediaDir(overrideDir) {
  const rawCandidate = overrideDir || join(tmpdir(), BUZZ_MEDIA_DIRNAME);
  const normalized = normalizeKnownOsTempPrefix(rawCandidate);
  const real = isOwnedSafeDirectory(normalized);
  if (!real) return null;
  const realNorm = normalizeRoot(real);
  const lexicalSet = new Set([realNorm, normalizeRoot(rawCandidate)]);
  if (realNorm.startsWith("/private/var/")) lexicalSet.add(realNorm.replace(/^\/private\/var\//, "/var/"));
  if (realNorm.startsWith("/private/tmp/")) lexicalSet.add(realNorm.replace(/^\/private\/tmp\//, "/tmp/"));
  return { lexicalList: [...lexicalSet].filter(Boolean), real: realNorm };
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
    for (const alias of buzzDir.lexicalList) rootSet.roots.push(alias);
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
  const mediaRoots = activeProjectMediaRoots(
    reposFile, context.home, projectRoot, context.pinnedProjectRepoRoot || "",
  );
  const buzzDir = verifiedBuzzMediaDir(context.buzzMediaDir);
  if (mediaRoots.length === 0 && !buzzDir) return false;
  const forbidden = { test: (value) => forbiddenPattern.test(value) || value.split("/").includes(".git") };
  return isReadOnlyRequestWithin(context, raw, forbidden, buildStrictRootSet(mediaRoots, buzzDir));
}
