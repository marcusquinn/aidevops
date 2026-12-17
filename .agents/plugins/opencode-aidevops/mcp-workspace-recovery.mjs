// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43192: recovery helpers for managed MCP workspaces left by failed disconnects.
import { existsSync, lstatSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const TOOL_GENERATED_ENTRY = ".playwright-mcp";
const STALE_WORKSPACE_MS = 3 * 24 * 60 * 60 * 1000;

export function hasOnlyToolGeneratedEntries(directory) {
  return readdirSync(directory).every((entry) => {
    if (entry !== TOOL_GENERATED_ENTRY) return false;
    const stats = lstatSync(join(directory, entry));
    return stats.isDirectory() && !stats.isSymbolicLink();
  });
}

/** GH#43192: best-effort removal of old sibling session workspaces. */
export function collectStaleWorkspaces(workspace) {
  try {
    const parent = dirname(workspace.directory);
    const self = basename(workspace.directory);
    if (basename(parent) !== "playwright") return;
    for (const entry of readdirSync(parent)) {
      if (!entry.startsWith("session-") || entry === self) continue;
      const candidate = join(parent, entry);
      try {
        const stats = lstatSync(candidate);
        if (!stats.isDirectory() || stats.isSymbolicLink()) continue;
        if (Date.now() - stats.mtimeMs < STALE_WORKSPACE_MS) continue;
        rmSync(candidate, { recursive: true, force: true });
      } catch { /* best effort */ }
    }
  } catch { /* best effort */ }
}

/** Remove a workspace holding only tool-generated logs; leave anything else alone. */
export function discardLogOnlyWorkspace(directory) {
  const stats = lstatSync(directory);
  if (!stats.isDirectory() || stats.isSymbolicLink()) return;
  if (hasOnlyToolGeneratedEntries(directory)) rmSync(directory, { recursive: true, force: true });
}

/** Cleanup helper: true when the marker was missing and the workspace was handled. */
export function discardUnmarkedWorkspace(workspace) {
  if (existsSync(workspace.markerPath)) return false;
  discardLogOnlyWorkspace(workspace.directory);
  return true;
}

/**
 * Claim a workspace lacking an ownership marker when it is empty or holds only
 * tool-generated logs (the directory name is unique to this session).
 * Returns true when the marker was newly written.
 */
export function adoptUnmarkedWorkspace(workspace) {
  if (existsSync(workspace.markerPath)) return false;
  if (!hasOnlyToolGeneratedEntries(workspace.directory)) {
    throw new Error("managed MCP workspace is non-empty without an ownership marker");
  }
  writeFileSync(workspace.markerPath, workspace.markerToken, { flag: "wx", mode: 0o600 });
  return true;
}
