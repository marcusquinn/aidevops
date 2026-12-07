// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * Append-only JSONL mirror of completed LLM requests (GH#41457).
 *
 * `observability/metrics.jsonl` is read by report-token-use-helper.py,
 * mission-dashboard-helper.sh, dataset-helper.sh and profile-readme-helper.sh.
 * Schema is documented in reference/memory-lookup.md. Writes are best-effort
 * and never throw: SQLite remains the primary store.
 *
 * @module observability-metrics-jsonl
 */

import { appendFileSync, mkdirSync, readFileSync, statSync } from "fs";
import { basename, dirname, join, resolve } from "path";

const WORKTREE_BRANCH_SUFFIX_RE =
  /-(?:feature|bugfix|hotfix|chore|refactor|experiment|release|fix|docs|test|ci|perf|build|style|revert|auto)-.+$/;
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
  if (!projectPath) return null;
  const segment = String(projectPath).split(/[/\\]+/).filter(Boolean).pop() || null;
  if (!segment) return null;
  const stripped = segment.replace(WORKTREE_BRANCH_SUFFIX_RE, "");
  if (stripped === segment) return segment;
  const doubled = stripped.match(/^(.+)-\1$/);
  return doubled ? doubled[1] : stripped || segment;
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
  if (!remoteUrl) return null;
  const trimmed = String(remoteUrl).trim();
  if (!trimmed) return null;

  let rawPath = null;
  if (/^(?:https?|ssh|git):\/\//i.test(trimmed)) {
    try {
      rawPath = new URL(trimmed).pathname;
    } catch {
      return null;
    }
  } else if (!trimmed.startsWith("/") && !trimmed.startsWith(".") && !/^file:/i.test(trimmed)) {
    const scp = trimmed.match(/^(?:[^@/\s]+@)?([^:/\s]{2,}):(.+)$/);
    if (scp) rawPath = scp[2];
  }

  if (!rawPath) return null;
  const cleaned = rawPath.replace(/^\/+|\/+$/g, "").replace(/\.git$/i, "");
  const segments = cleaned.split("/").filter(Boolean);
  if (segments.length < 2 || segments.some((s) => s === "." || s === "..")) {
    return null;
  }
  return segments.join("/");
}

function findGitMarker(startPath) {
  let current = resolve(startPath);
  for (let depth = 0; depth <= MAX_GIT_WALK_DEPTH; depth += 1) {
    const dotGit = join(current, ".git");
    try {
      const st = statSync(dotGit);
      if (st.isDirectory() || st.isFile()) {
        return { rootDir: current, dotGitPath: dotGit, isDirectory: st.isDirectory() };
      }
    } catch {
      // Not present at this level; walk to parent.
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
  let rawPointer = "";
  try {
    rawPointer = readFileSync(marker.dotGitPath, "utf8");
  } catch {
    return null;
  }
  const match = rawPointer.match(/^gitdir:\s*(.+)$/m);
  if (!match) return null;

  const gitDir = resolve(marker.rootDir, match[1].trim());
  let commonDir = gitDir;
  try {
    const commonRef = readFileSync(join(gitDir, "commondir"), "utf8").trim();
    if (commonRef) commonDir = resolve(gitDir, commonRef);
  } catch {
    // Non-worktree gitfile (e.g. submodule) has no commondir; fall back to gitDir.
  }
  const canonicalRoot = basename(commonDir) === ".git" ? dirname(commonDir) : commonDir;
  return { gitDir, commonDir, canonicalRoot };
}

function readOriginUrl(configPath) {
  let content = "";
  try {
    content = readFileSync(configPath, "utf8");
  } catch {
    return null;
  }
  let inOrigin = false;
  for (const line of content.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed.startsWith("[")) {
      inOrigin = /^\[remote\s+"origin"\]$/i.test(trimmed);
      continue;
    }
    if (!inOrigin) continue;
    const urlMatch = trimmed.match(/^url\s*=\s*(.+)$/);
    if (urlMatch) return urlMatch[1].trim();
  }
  return null;
}

function readGitBranch(gitDir) {
  if (!gitDir) return null;
  let head = "";
  try {
    head = readFileSync(join(gitDir, "HEAD"), "utf8").trim();
  } catch {
    return null;
  }
  if (head.startsWith("ref: refs/heads/")) {
    return head.slice("ref: refs/heads/".length) || null;
  }
  if (head.startsWith("ref: refs/")) {
    return head.slice("ref: refs/".length) || null;
  }
  if (/^[0-9a-f]{7,64}$/i.test(head)) {
    return head.slice(0, 12);
  }
  return null;
}

function resolveStaticGitMetadata(projectPath) {
  const cached = gitMetadataCache.get(projectPath);
  if (cached) return cached;

  let entry = { project: normalizeProjectName(projectPath), repoSlug: null, gitDir: null };
  try {
    const marker = findGitMarker(projectPath);
    const dirs = marker ? resolveGitDirs(marker) : null;
    if (dirs) {
      const rootName = basename(dirs.canonicalRoot).replace(/\.git$/i, "");
      entry = {
        project: rootName || entry.project,
        repoSlug: parseRepoSlugFromRemoteUrl(readOriginUrl(join(dirs.commonDir, "config"))),
        gitDir: dirs.gitDir,
      };
    }
  } catch {
    // Best-effort only: preserve fallback project name.
  }

  if (gitMetadataCache.size >= MAX_METADATA_CACHE_ENTRIES) {
    const oldestKey = gitMetadataCache.keys().next().value;
    if (oldestKey !== undefined) gitMetadataCache.delete(oldestKey);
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
  const key = String(projectPath);
  const staticMeta = resolveStaticGitMetadata(key);
  return {
    project: staticMeta.project,
    gitBranch: readGitBranch(staticMeta.gitDir),
    repoSlug: staticMeta.repoSlug,
  };
}

/**
 * Build the JSONL record for a completed assistant message.
 *
 * @param {object} msg - Completed assistant message
 * @param {{ total: number, input: number, output: number }} costs
 * @param {string | null} project
 * @returns {object}
 */
export function buildMetricsRecord(msg, costs, project) {
  const gitMeta = resolveGitMetadata(project);
  return {
    provider: msg.providerID || null,
    model: msg.modelID || null,
    session_id: msg.sessionID || null,
    request_id: msg.id || null,
    project: gitMeta.project,
    repo_slug: gitMeta.repoSlug,
    input_tokens: msg.tokens?.input || 0,
    output_tokens: msg.tokens?.output || 0,
    cache_read_tokens: msg.tokens?.cache?.read || 0,
    cache_write_tokens: msg.tokens?.cache?.write || 0,
    cost_input: costs.input,
    cost_output: costs.output,
    cost_total: costs.total,
    stop_reason: msg.finish || null,
    git_branch: gitMeta.gitBranch,
    recorded_at: new Date().toISOString(),
  };
}

/**
 * Append one record to <obsDir>/metrics.jsonl. Best-effort; returns success.
 *
 * @param {string} obsDir
 * @param {object} record
 * @returns {boolean}
 */
export function appendMetricsRecord(obsDir, record) {
  try {
    mkdirSync(obsDir, { recursive: true });
    appendFileSync(join(obsDir, "metrics.jsonl"), `${JSON.stringify(record)}\n`, { mode: 0o600 });
    return true;
  } catch {
    return false;
  }
}
