// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * Synchronous, zero-subprocess Git filesystem inspection for observability
 * JSONL records. Walks `.git` files and `commondir` pointers to recover the
 * canonical project name, live branch, and origin remote URL from canonical
 * checkouts, linked worktrees, separate Git dirs, and subdirectories.
 *
 * @module observability-git-metadata
 */

import { readFileSync, statSync } from "fs";
import { basename, dirname, join, resolve } from "path";

const ORIGIN_SECTION_URL_RE = /\[remote\s+"origin"\][^\[]*?^\s*url\s*=\s*([^\r\n]+)$/im;
const HEAD_REF_RE = /^ref:\s*refs\/(?:heads\/)?(.+)$/;
const DETACHED_SHA_RE = /^([0-9a-f]{12})[0-9a-f]{0,52}$/i;
const MAX_METADATA_CACHE_ENTRIES = 256;

/** @type {Map<string, { project: string | null, originUrl: string | null, gitDir: string | null }>} */
const gitMetadataCache = new Map();

/**
 * Clear the cached per-path Git metadata (primarily for tests).
 */
export function clearGitMetadataCache() {
  gitMetadataCache.clear();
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
  if (!statSafe(current)) return null;
  while (true) {
    const dotGit = join(current, ".git");
    const st = statSafe(dotGit);
    if (st && (st.isDirectory() || st.isFile())) {
      return { rootDir: current, dotGitPath: dotGit, isDirectory: st.isDirectory() };
    }
    const parent = dirname(current);
    if (parent === current) return null;
    current = parent;
  }
}

function resolveGitDirs(marker) {
  if (marker.isDirectory) {
    return { gitDir: marker.dotGitPath, commonDir: marker.dotGitPath, canonicalRoot: marker.rootDir, isBare: false };
  }
  const match = readTextSafe(marker.dotGitPath).match(/^gitdir:\s*(.+)$/m);
  if (!match) return null;

  const gitDir = resolve(marker.rootDir, match[1].trim());
  const commonRef = readTextSafe(join(gitDir, "commondir")).trim();
  if (!commonRef) {
    return { gitDir, commonDir: gitDir, canonicalRoot: marker.rootDir, isBare: false };
  }
  const commonDir = resolve(gitDir, commonRef);
  const isBare = basename(commonDir) !== ".git";
  const canonicalRoot = isBare ? commonDir : dirname(commonDir);
  return { gitDir, commonDir, canonicalRoot, isBare };
}

function readGitBranch(gitDir) {
  const head = gitDir ? readTextSafe(join(gitDir, "HEAD")).trim() : "";
  const refMatch = head.match(HEAD_REF_RE);
  if (refMatch) return refMatch[1].trim() || null;
  const shaMatch = head.match(DETACHED_SHA_RE);
  return shaMatch ? shaMatch[1] : null;
}

function inspectStaticGitPath(projectPath) {
  const cached = gitMetadataCache.get(projectPath);
  if (cached) return cached;

  let entry = { project: null, originUrl: null, gitDir: null };
  const marker = findGitMarker(projectPath);
  const dirs = marker ? resolveGitDirs(marker) : null;
  if (dirs) {
    const canonicalName = basename(dirs.canonicalRoot);
    const rootName = dirs.isBare ? canonicalName.replace(/\.git$/i, "") : canonicalName;
    const originMatch = readTextSafe(join(dirs.commonDir, "config")).match(ORIGIN_SECTION_URL_RE);
    entry = {
      project: rootName || null,
      originUrl: originMatch ? originMatch[1] : null,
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
 * Inspect a filesystem path for Git repository metadata without spawning `git`.
 *
 * @param {string | null | undefined} projectPath
 * @returns {{ project: string | null, gitBranch: string | null, originUrl: string | null }}
 */
export function inspectGitPath(projectPath) {
  if (!projectPath) return { project: null, gitBranch: null, originUrl: null };
  const staticMeta = inspectStaticGitPath(String(projectPath));
  return {
    project: staticMeta.project,
    gitBranch: readGitBranch(staticMeta.gitDir),
    originUrl: staticMeta.originUrl,
  };
}
