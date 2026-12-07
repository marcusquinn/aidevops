// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {existsSync, lstatSync, realpathSync, statSync} from "node:fs";
import {isAbsolute, join, parse, relative, resolve, sep} from "node:path";

export const MAX_MEDIA_ROOTS = 5;

export function isPathWithin(base, candidate) {
  const remainder = relative(base, candidate);
  return remainder === ""
    || (!isAbsolute(remainder) && remainder !== ".." && !remainder.startsWith(`..${sep}`));
}

export function hasSymlinkComponent(filePath) {
  const absolutePath = resolve(filePath);
  const root = parse(absolutePath).root;
  let current = root;
  for (const part of absolutePath.slice(root.length).split(sep).filter(Boolean)) {
    current = join(current, part);
    try {
      if (lstatSync(current).isSymbolicLink()) return true;
    } catch {
      return true;
    }
  }
  return false;
}

export function isOwnedSafeDirectory(candidatePath) {
  if (!isAbsolute(candidatePath) || !existsSync(candidatePath) || hasSymlinkComponent(candidatePath)) {
    return "";
  }
  try {
    const canonical = realpathSync(candidatePath);
    const meta = statSync(canonical);
    const ownerOk = typeof process.getuid !== "function" || meta.uid === process.getuid();
    return meta.isDirectory() && ownerOk && (meta.mode & 0o002) === 0 ? canonical : "";
  } catch {
    return "";
  }
}

export function sensitiveMediaRoots(homeDirectory) {
  return [
    ".aidevops", ".aws", ".azure", ".config", ".docker", ".gnupg", ".kube",
    join(".local", "share", "opencode"), ".ssh",
  ].map((entry) => resolve(join(homeDirectory, entry)));
}

function expandMediaRootInput(rawRoot, homeDirectory) {
  if (typeof rawRoot !== "string" || !rawRoot.trim() || rawRoot !== rawRoot.trim()) {
    return {ok: false, message: "buzz_media_roots entries must be non-empty strings"};
  }
  if (rawRoot === "~" || rawRoot.includes("\0")) {
    return {ok: false, message: "buzz_media_roots entry must name a specific subdirectory"};
  }
  const expanded = rawRoot.startsWith("~/") ? join(homeDirectory, rawRoot.slice(2)) : rawRoot;
  if (!isAbsolute(expanded) || expanded.split(/[\\/]/).includes("..")) {
    return {ok: false, message: "buzz_media_roots entry must be an absolute path without '..'"};
  }
  return {ok: true, expanded};
}

function checkMediaRootMetadata(expanded) {
  if (!existsSync(expanded) || hasSymlinkComponent(expanded)) {
    return {ok: false, message: "buzz_media_roots directory must exist and must not contain symlinks"};
  }
  const canonical = realpathSync(expanded);
  const meta = statSync(canonical);
  const ownerOk = typeof process.getuid !== "function" || meta.uid === process.getuid();
  if (!meta.isDirectory() || !ownerOk || (meta.mode & 0o002) !== 0) {
    return {ok: false, message: "buzz_media_roots entry must be a user-owned, non-world-writable directory"};
  }
  return {ok: true, canonical};
}

function isMediaRootSafe(canonical, homeDirectory, registeredRoots) {
  const realHome = (() => {
    try { return realpathSync(homeDirectory); } catch { return resolve(homeDirectory); }
  })();
  const sensitive = sensitiveMediaRoots(realHome);
  const overlaps = (roots) => roots.some((root) => isPathWithin(root, canonical) || isPathWithin(canonical, root));
  return canonical !== parse(canonical).root
    && canonical !== realHome
    && !isPathWithin(canonical, realHome)
    && !canonical.split(sep).includes(".git")
    && !existsSync(join(canonical, ".git"))
    && !overlaps(sensitive)
    && !overlaps(registeredRoots);
}

// GH#41975 #aidevops:trust-boundary — validate one owner-declared repos.json
// `buzz_media_roots` entry: existing, user-owned, non-symlink, non-world-writable
// directory outside /, $HOME, sensitive directories, and all registered repos.
export function validateMediaRootPath(rawRoot, homeDirectory, registeredRoots) {
  const expandedResult = expandMediaRootInput(rawRoot, homeDirectory);
  if (!expandedResult.ok) return expandedResult;
  const metaResult = checkMediaRootMetadata(expandedResult.expanded);
  if (!metaResult.ok) return metaResult;
  if (!isMediaRootSafe(metaResult.canonical, homeDirectory, registeredRoots)) {
    return {ok: false, message: "buzz_media_roots directory overlaps a sensitive path or repository"};
  }
  return {ok: true, canonical: metaResult.canonical};
}
