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
import {
  clearGitMetadataCache,
  normalizeProjectName,
  parseRepoSlugFromRemoteUrl,
  resolveGitMetadata,
} from "./observability-git-metadata.mjs";

export {
  clearGitMetadataCache,
  normalizeProjectName,
  parseRepoSlugFromRemoteUrl,
  resolveGitMetadata,
};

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
