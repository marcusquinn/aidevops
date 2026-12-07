// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * Synchronous, zero-subprocess Git repository metadata resolution for
 * observability JSONL records. Walks `.git` files and `commondir` pointers to
 * recover the canonical project name, live branch, and origin `owner/repo` slug
 * from canonical checkouts, linked worktrees, and subdirectories.
 *
 * @module observability-git-metadata
 */

import { readFileSync, statSync } from "fs";
import { basename, dirname, join, resolve } from "path";

const WORKTREE_BRANCH_SUFFIX_RE =
  /-(?:feature|bugfix|hotfix|chore|refactor|experiment|release|fix|docs|test|ci|perf|build|style|revert|auto)-.+$/;
const ORIGIN_SECTION_URL_RE = /\[remote\s+"origin"\][^\[]*?^\s*url\s*=\s*([^\r\n]+)$/im;
const SCP_REMOTE_RE = /^(?:[^@/\s]+@)?([^:/\s]{2,}):(.+)$/;
const HEAD_REF_RE = /^ref:\s*refs\/(?:heads\/)?(.+)$/;
const DETACHED_SHA_RE = /^([0-9a-f]{12})[0-9a-f]{0,52}$/i;
const MAX_GIT_WALK_DEPTH = 16;
const MAX_METADATA_CACHE_ENTRIES = 256;

/** @type {Map<string, { project: string | null, repoSlug: string | null, gitDir: string | null }>} */
const gitMetadataCache = new Map();

/**
 * Clear the cached per-path Git metadata (primarily for tests).
 */
export function clearGitMetadataCache() {
  gitMetadataCache.clear();
}

/**
 * Fallback normalization when a path does not exist on disk or is not a Git
 * repository: take the final path segment and strip linked-worktree branch
 * suffixes (including duplicated `<repo>-<repo>-<type>-...` prefixes).
 *
 * @param {string | null | undefined} projectPath
 * @returns {string | null}
 */
export function normalizeProjectName(projectPath) {
  const segment = projectPath ? String(projectPath).split(/[/\\]+/).filter(Boolean).pop() || null : null;
  if (!segment) return null;
  const stripped = segment.replace(WORKTREE_BRANCH_SUFFIX_RE, "");
  const doubled = stripped !== segment ? stripped.match(/^(.+)-\1$/) : null;
  return doubled ? doubled[1] : stripped || segment;
}

function extractRawRemotePath(trimmed) {
  if (/^(?:https?|ssh|git):\/\//i.test(trimmed)) {
    try {
      return new URL(trimmed).pathname;
    } catch {
      return null;
    }
  }
  const isLocal = /^[/.\s]|^file:/i.test(trimmed);
  const scp = isLocal ? null : trimmed.match(SCP_REMOTE_RE);
  return scp ? scp[2] : null;
}

/**
 * Parse a Git remote URL into a canonical `owner/repo` (or nested group) slug.
 * Strips credentials, ports, query/fragment, and `.git` suffix. Returns `null`
 * for local filesystem or `file://` remotes.
 *
 * @param {string | null | undefined} remoteUrl
 * @returns {string | null}
 */
export function parseRepoSlugFromRemoteUrl(remoteUrl) {
  const trimmed = remoteUrl ? String(remoteUrl).trim() : "";
  const rawPath = trimmed ? extractRawRemotePath(trimmed) : null;
  const segments = rawPath
    ? rawPath.replace(/^\/+|\/+$/g, "").replace(/\.git$/i, "").split("/").filter(Boolean)
    : [];
  const valid = segments.length >= 2 && !segments.some((s) => s === "." || s === "..");
  return valid ? segments.join("/") : null;
}

function readTextSafe(filePath) {
  try {
    return readFileSync(filePath, "utf8");
  } catch {
    return "";
  }
}

function statSafe(filePath) {
  try {
    return statSync(filePath);
  } catch {
    return null;
  }
}

function findGitMarker(startPath) {
  let current = resolve(startPath);
  for (let depth = 0; depth <= MAX_GIT_WALK_DEPTH; depth += 1) {
    const dotGit = join(current, ".git");
    const st = statSafe(dotGit);
    if (st && (st.isDirectory() || st.isFile())) {
      return { rootDir: current, dotGitPath: dotGit, isDirectory: st.isDirectory() };
    }
    const parent = dirname(current);
    if (parent === current) break;
    current = parent;
  }
  return null;
}

function resolveGitDirs(marker) {
  if (marker.isDirectory) {
    return { gitDir: marker.dotGitPath, commonDir: marker.dotGitPath, canonicalRoot: marker.rootDir };
  }
  const match = readTextSafe(marker.dotGitPath).match(/^gitdir:\s*(.+)$/m);
  if (!match) return null;

  const gitDir = resolve(marker.rootDir, match[1].trim());
  const commonRef = readTextSafe(join(gitDir, "commondir")).trim();
  const commonDir = commonRef ? resolve(gitDir, commonRef) : gitDir;
  const canonicalRoot = basename(commonDir) === ".git" ? dirname(commonDir) : commonDir;
  return { gitDir, commonDir, canonicalRoot };
}

function readGitBranch(gitDir) {
  const head = gitDir ? readTextSafe(join(gitDir, "HEAD")).trim() : "";
  const refMatch = head.match(HEAD_REF_RE);
  if (refMatch) return refMatch[1].trim() || null;
  const shaMatch = head.match(DETACHED_SHA_RE);
  return shaMatch ? shaMatch[1] : null;
}

function resolveStaticGitMetadata(projectPath) {
  const cached = gitMetadataCache.get(projectPath);
  if (cached) return cached;

  let entry = { project: normalizeProjectName(projectPath), repoSlug: null, gitDir: null };
  const marker = findGitMarker(projectPath);
  const dirs = marker ? resolveGitDirs(marker) : null;
  if (dirs) {
    const rootName = basename(dirs.canonicalRoot).replace(/\.git$/i, "");
    const originMatch = readTextSafe(join(dirs.commonDir, "config")).match(ORIGIN_SECTION_URL_RE);
    entry = {
      project: rootName || entry.project,
      repoSlug: parseRepoSlugFromRemoteUrl(originMatch ? originMatch[1].trim() : null),
      gitDir: dirs.gitDir,
    };
  }

  if (gitMetadataCache.size >= MAX_METADATA_CACHE_ENTRIES) {
    gitMetadataCache.delete(gitMetadataCache.keys().next().value);
  }
  gitMetadataCache.set(projectPath, entry);
  return entry;
}

/**
 * Resolve canonical project name, live Git branch, and origin `owner/repo`
 * slug from a working directory or linked worktree path without spawning Git.
 *
 * @param {string | null | undefined} projectPath
 * @returns {{ project: string | null, gitBranch: string | null, repoSlug: string | null }}
 */
export function resolveGitMetadata(projectPath) {
  if (!projectPath) return { project: null, gitBranch: null, repoSlug: null };
  const staticMeta = resolveStaticGitMetadata(String(projectPath));
  return {
    project: staticMeta.project,
    gitBranch: readGitBranch(staticMeta.gitDir),
    repoSlug: staticMeta.repoSlug,
  };
}
