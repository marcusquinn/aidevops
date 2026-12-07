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

import { appendFileSync, mkdirSync } from "fs";
import { join } from "path";
import { clearGitMetadataCache, inspectGitPath } from "./observability-git-metadata.mjs";

export { clearGitMetadataCache };

const WORKTREE_BRANCH_SUFFIX_RE =
  /-(?:feature|bugfix|hotfix|chore|refactor|experiment|release|fix|docs|test|ci|perf|build|style|revert|auto)-.+$/;
const SCP_REMOTE_RE = /^(?:[^@/\s"'<>]+@)?([A-Za-z0-9._-]{2,}):([^/\s"'][^"'\s]*)$/;
const GIT_ESCAPES = { '"': '"', "\\": "\\", n: "\n", t: "\t", b: "\b" };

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

/**
 * Decode a single-line Git config value per git-config(1) quoting/comment rules.
 *
 * @param {string | null | undefined} rawValue
 * @returns {string}
 */
export function decodeGitConfigValue(rawValue) {
  const src = String(rawValue || "").trim();
  let out = "";
  let inQuotes = false;
  for (let i = 0; i < src.length; i += 1) {
    const ch = src[i];
    if (!inQuotes && (ch === "#" || ch === ";")) break;
    if (ch === '"') {
      inQuotes = !inQuotes;
    } else if (ch === "\\" && i + 1 < src.length) {
      i += 1;
      out += GIT_ESCAPES[src[i]] ?? src[i];
    } else {
      out += ch;
    }
  }
  return out.trim();
}

function extractRawRemotePath(trimmed) {
  if (/^(?:https?|ssh|git):\/\//i.test(trimmed)) {
    try {
      return new URL(trimmed).pathname;
    } catch {
      return null;
    }
  }
  const isLocal = /^[/.\s"']|^file:|\/\//i.test(trimmed);
  const scp = isLocal ? null : trimmed.match(SCP_REMOTE_RE);
  return scp && !scp[2].includes("@") ? scp[2] : null;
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
  const trimmed = decodeGitConfigValue(remoteUrl);
  const rawPath = trimmed ? extractRawRemotePath(trimmed) : null;
  const segments = rawPath
    ? rawPath.replace(/^\/+|\/+$/g, "").replace(/\.git$/i, "").split("/").filter(Boolean)
    : [];
  const valid = segments.length >= 2 && !segments.some((s) => s === "." || s === "..");
  return valid ? segments.join("/") : null;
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
  const gitInfo = inspectGitPath(projectPath);
  return {
    project: gitInfo.project || normalizeProjectName(projectPath),
    gitBranch: gitInfo.gitBranch,
    repoSlug: parseRepoSlugFromRemoteUrl(gitInfo.originUrl),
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
