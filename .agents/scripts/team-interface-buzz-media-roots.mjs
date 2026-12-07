// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {existsSync, lstatSync, realpathSync, statSync} from "node:fs";
import {dirname, isAbsolute, join, parse, relative, resolve, sep} from "node:path";

export const MAX_MEDIA_ROOTS = 5;

export function isPathWithin(base, candidate) {
  const remainder = relative(base, candidate);
  return remainder === ""
    || (!isAbsolute(remainder) && remainder !== ".." && !remainder.startsWith(`..${sep}`));
}

// GH#41975 #aidevops:trust-boundary: reject relative paths or '..' segments
// before lexical resolution so '/dir/symlink/../target' cannot bypass lstat checks.
export function hasSymlinkComponent(filePath) {
  if (typeof filePath !== "string" || !isAbsolute(filePath) || filePath.split(/[\\/]/).includes("..")) {
    return true;
  }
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

// Rewrite only macOS OS root temp symlinks (/var -> /private/var, /tmp -> /private/tmp).
// Never blindly resolve arbitrary caller-controlled symlinks in TMPDIR.
export function normalizeKnownOsTempPrefix(filePath) {
  if (typeof filePath !== "string") return "";
  for (const [linkRoot, realRoot] of [["/var", "/private/var"], ["/tmp", "/private/tmp"]]) {
    if (filePath !== linkRoot && !filePath.startsWith(`${linkRoot}/`)) continue;
    try {
      if (lstatSync(linkRoot).isSymbolicLink() && realpathSync(linkRoot) === realRoot) {
        return `${realRoot}${filePath.slice(linkRoot.length)}`;
      }
    } catch {
      return filePath;
    }
  }
  return filePath;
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

function hasGitAncestor(canonical) {
  let current = canonical;
  while (current) {
    if (existsSync(join(current, ".git"))) return true;
    const parent = dirname(current);
    if (parent === current) break;
    current = parent;
  }
  return false;
}

function expandMediaRootInput(rawRoot, realHome) {
  if (typeof rawRoot !== "string" || !rawRoot.trim() || rawRoot !== rawRoot.trim()) {
    return {ok: false, message: "buzz_media_roots entries must be non-empty strings"};
  }
  if (rawRoot === "~" || rawRoot.includes("\0")) {
    return {ok: false, message: "buzz_media_roots entry must name a specific subdirectory"};
  }
  const expanded = rawRoot.startsWith("~/") ? join(realHome, rawRoot.slice(2)) : rawRoot;
  if (!isAbsolute(expanded) || expanded.split(/[\\/]/).includes("..")) {
    return {ok: false, message: "buzz_media_roots entry must be an absolute path without '..'"};
  }
  return {ok: true, expanded};
}

function checkMediaRootMetadata(expanded) {
  if (!existsSync(expanded) || hasSymlinkComponent(expanded)) {
    return {ok: false, message: "buzz_media_roots directory must exist and must not contain symlinks"};
  }
  try {
    const canonical = realpathSync(expanded);
    const meta = statSync(canonical);
    const ownerOk = typeof process.getuid !== "function" || meta.uid === process.getuid();
    if (!meta.isDirectory() || !ownerOk || (meta.mode & 0o002) !== 0) {
      return {ok: false, message: "buzz_media_roots entry must be a user-owned, non-world-writable directory"};
    }
    return {ok: true, canonical};
  } catch {
    return {ok: false, message: "buzz_media_roots directory metadata could not be verified"};
  }
}

function isMediaRootSafe(canonical, realHome, registeredRoots) {
  const worktreesBase = resolve(join(realHome, "Git", "_worktrees"));
  const sensitive = [...sensitiveMediaRoots(realHome), worktreesBase];
  const overlaps = (roots) => roots.some((root) => isPathWithin(root, canonical) || isPathWithin(canonical, root));
  const forbidden = [
    canonical === parse(canonical).root,
    canonical === realHome,
    isPathWithin(canonical, realHome),
    canonical.split(sep).includes(".git"),
    hasGitAncestor(canonical),
    overlaps(sensitive),
    overlaps(registeredRoots),
  ];
  return !forbidden.some(Boolean);
}

// GH#41975 #aidevops:trust-boundary — validate one owner-declared repos.json
// `buzz_media_roots` entry: existing, user-owned, non-symlink, non-world-writable
// directory outside /, $HOME, sensitive directories, worktrees, and any Git repo.
export function validateMediaRootPath(rawRoot, homeDirectory, registeredRoots) {
  let realHome;
  try {
    realHome = realpathSync(homeDirectory);
  } catch {
    realHome = resolve(homeDirectory);
  }
  const expandedResult = expandMediaRootInput(rawRoot, realHome);
  if (!expandedResult.ok) return expandedResult;
  const metaResult = checkMediaRootMetadata(expandedResult.expanded);
  if (!metaResult.ok) return metaResult;
  if (!isMediaRootSafe(metaResult.canonical, realHome, registeredRoots)) {
    return {ok: false, message: "buzz_media_roots directory overlaps a sensitive path or repository"};
  }
  return {ok: true, canonical: metaResult.canonical};
}
