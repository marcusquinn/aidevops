// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {execFileSync} from "node:child_process";
import {existsSync, realpathSync, statSync} from "node:fs";
import {homedir} from "node:os";
import {isAbsolute, join, parse, resolve} from "node:path";

import {
  MAX_MEDIA_ROOTS,
  hasSymlinkComponent,
  isPathWithin,
  validateMediaRootPath,
} from "./team-interface-buzz-media-roots.mjs";
import {readBoundedJson} from "./team-interface-common.mjs";
import {resolveTrustedExecutable} from "./trusted-executable.mjs";

// Caller-owned shims or overrides must not falsify repository metadata.
const GIT_BINARY = resolveTrustedExecutable("git");
const MAX_REPOSITORY_METADATA_BYTES = 1024 * 1024;

export class ProjectRootValidationError extends Error {
  constructor(code, message) {
    super(message);
    this.name = "ProjectRootValidationError";
    this.code = code;
  }
}

function gitProjectMetadata(projectRoot) {
  try {
    const topLevel = realpathSync(execFileSync(
      GIT_BINARY,
      ["-C", projectRoot, "rev-parse", "--show-toplevel"],
      {encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10000},
    ).trim());
    if (topLevel !== projectRoot) return null;
    const commonDirectory = realpathSync(execFileSync(
      GIT_BINARY,
      ["-C", projectRoot, "rev-parse", "--path-format=absolute", "--git-common-dir"],
      {encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10000},
    ).trim());
    return {commonDirectory, topLevel};
  } catch {
    return null;
  }
}

function expandedRegisteredPath(value, homeDirectory) {
  if (typeof value !== "string" || !value) return "";
  const expanded = value === "~"
    ? homeDirectory
    : value.startsWith("~/") ? join(homeDirectory, value.slice(2)) : value;
  if (!isAbsolute(expanded) || !existsSync(expanded)) return "";
  try {
    return realpathSync(expanded);
  } catch {
    return "";
  }
}

function rejectSensitiveProjectRoot(candidate, homeDirectory) {
  const sensitiveRoots = [
    join(homeDirectory, ".aws"),
    join(homeDirectory, ".azure"),
    join(homeDirectory, ".config"),
    join(homeDirectory, ".docker"),
    join(homeDirectory, ".gnupg"),
    join(homeDirectory, ".kube"),
    join(homeDirectory, ".local", "share", "opencode"),
    join(homeDirectory, ".ssh"),
  ].map((sensitiveRoot) => resolve(sensitiveRoot));
  const unsafeRoot = [
    candidate === parse(candidate).root,
    candidate === homeDirectory,
    isPathWithin(candidate, homeDirectory),
    sensitiveRoots.some((sensitiveRoot) => isPathWithin(sensitiveRoot, candidate)),
  ].some(Boolean);
  if (unsafeRoot) {
    throw new ProjectRootValidationError("unsafe_path", "restricted conversation cwd is not a bounded project root");
  }
}

function validateEntryMediaRoots(mediaRoots, homeDirectory, registeredRoots) {
  if (mediaRoots === undefined || mediaRoots === null) return [];
  if (!Array.isArray(mediaRoots) || mediaRoots.length > MAX_MEDIA_ROOTS) {
    throw new ProjectRootValidationError("unsafe_media_root", `buzz_media_roots must be an array of at most ${MAX_MEDIA_ROOTS} paths`);
  }
  return mediaRoots.map((entry) => {
    const result = validateMediaRootPath(entry, homeDirectory, registeredRoots);
    if (!result.ok) {
      throw new ProjectRootValidationError("unsafe_media_root", result.message);
    }
    return result.canonical;
  });
}

function findMatchingRegisteredEntry(candidate, entries, homeDirectory) {
  const exact = entries.find((entry) => expandedRegisteredPath(entry?.path, homeDirectory) === candidate);
  if (exact) return exact;
  const candidateGit = gitProjectMetadata(candidate);
  if (!candidateGit) return null;
  return entries.find((entry) => {
    const registeredRoot = expandedRegisteredPath(entry?.path, homeDirectory);
    if (!registeredRoot) return false;
    const registeredGit = gitProjectMetadata(registeredRoot);
    return registeredGit?.commonDirectory === candidateGit.commonDirectory;
  }) || null;
}

export function validateRegisteredProjectRoot({requestedDirectory, reposPath}) {
  if (!isAbsolute(requestedDirectory) || hasSymlinkComponent(requestedDirectory)) {
    throw new ProjectRootValidationError("unsafe_path", "restricted conversation cwd must be an absolute non-symlink project root");
  }
  const candidate = realpathSync(requestedDirectory);
  if (!statSync(candidate).isDirectory()) {
    throw new ProjectRootValidationError("unsafe_path", "restricted conversation cwd is not a directory");
  }
  const homeDirectory = realpathSync(homedir());
  rejectSensitiveProjectRoot(candidate, homeDirectory);

  const repos = readBoundedJson(resolve(reposPath), MAX_REPOSITORY_METADATA_BYTES, "registered repositories");
  if (!Array.isArray(repos?.initialized_repos)) {
    throw new ProjectRootValidationError("invalid_document", "registered repository metadata is invalid");
  }
  const registeredRoots = repos.initialized_repos
    .map((entry) => expandedRegisteredPath(entry?.path, homeDirectory))
    .filter(Boolean);
  const matchedEntry = findMatchingRegisteredEntry(candidate, repos.initialized_repos, homeDirectory);
  if (matchedEntry) {
    validateEntryMediaRoots(matchedEntry.buzz_media_roots, homeDirectory, registeredRoots);
    return candidate;
  }
  throw new ProjectRootValidationError("unsafe_path", "restricted conversation cwd is not a registered canonical project or linked worktree root");
}
