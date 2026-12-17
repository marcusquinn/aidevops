// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43192: recovery, container-marker, and safe GC helpers for managed MCP workspaces.
import { ok as assert } from "node:assert/strict";
import { lstatSync, readdirSync, realpathSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import {
  lstatIfExists,
  pathIsWithin,
  projectedPhysicalPath,
  quarantineAndRemove,
  validateOwnedWorkspace,
  validateWorkspaceBoundary,
} from "./mcp-workspace-boundary.mjs";

const TOOL_GENERATED_ENTRY = ".playwright-mcp";
const TMP_CONTAINER_MARKER = ".aidevops-tmp-container";
const STALE_WORKSPACE_MS = 3 * 24 * 60 * 60 * 1000;
const MAX_TREE_DEPTH = 8;
const MAX_TREE_ENTRIES = 500;

function inspectSafeChild(childPath, state, depth) {
  if (++state.count > MAX_TREE_ENTRIES) return false;
  const stats = lstatSync(childPath);
  if (stats.isSymbolicLink()) return false;
  state.maxMtimeMs = Math.max(state.maxMtimeMs, stats.mtimeMs);
  if (stats.isDirectory()) return walkSafeSubtree(childPath, state, depth + 1);
  return stats.isFile();
}

function walkSafeSubtree(directory, state, depth) {
  if (depth > MAX_TREE_DEPTH) return false;
  const dirStats = lstatSync(directory);
  if (!dirStats.isDirectory() || dirStats.isSymbolicLink()) return false;
  state.maxMtimeMs = Math.max(state.maxMtimeMs, dirStats.mtimeMs);
  return readdirSync(directory).every((entry) => inspectSafeChild(join(directory, entry), state, depth));
}

function inspectSafeSubtree(directory) {
  const state = { maxMtimeMs: 0, count: 0 };
  const safe = walkSafeSubtree(directory, state, 0);
  return { maxMtimeMs: state.maxMtimeMs, safe };
}

export function hasOnlyToolGeneratedEntries(directory) {
  return readdirSync(directory).every((entry) => (
    entry === TOOL_GENERATED_ENTRY && inspectSafeSubtree(join(directory, entry)).safe
  ));
}

function inspectSessionEntry(candidate, entry, markerName) {
  const child = join(candidate, entry);
  if (entry === markerName) {
    const markerStats = lstatSync(child);
    return { safe: markerStats.isFile() && !markerStats.isSymbolicLink(), maxMtimeMs: markerStats.mtimeMs };
  }
  if (entry !== TOOL_GENERATED_ENTRY) return { safe: false, maxMtimeMs: 0 };
  return inspectSafeSubtree(child);
}

function isStaleSessionCandidate(candidate, markerName, nowMs) {
  const rootStats = lstatSync(candidate);
  if (!rootStats.isDirectory() || rootStats.isSymbolicLink()) return false;
  let maxMtimeMs = rootStats.mtimeMs;
  for (const entry of readdirSync(candidate)) {
    const inspected = inspectSessionEntry(candidate, entry, markerName);
    if (!inspected.safe) return false;
    maxMtimeMs = Math.max(maxMtimeMs, inspected.maxMtimeMs);
  }
  return nowMs - maxMtimeMs >= STALE_WORKSPACE_MS;
}

function resolveContainedDirectory(directory, physicalTempRoot, repositoryDir) {
  const stats = lstatIfExists(directory);
  if (!stats || !stats.isDirectory() || stats.isSymbolicLink()) return null;
  const physicalDir = realpathSync(directory);
  if (!pathIsWithin(physicalTempRoot, physicalDir)) return null;
  if (repositoryDir && pathIsWithin(projectedPhysicalPath(repositoryDir), physicalDir)) return null;
  return physicalDir;
}

function markContainerDir(directory, physicalTempRoot, repositoryDir) {
  try {
    const physicalDir = resolveContainedDirectory(directory, physicalTempRoot, repositoryDir);
    if (!physicalDir) return;
    const markerPath = join(physicalDir, TMP_CONTAINER_MARKER);
    if (!lstatIfExists(markerPath)) writeFileSync(markerPath, "", { flag: "wx", mode: 0o600 });
  } catch { /* best effort */ }
}

/** GH#43192 + GH#43190: opt tmp/mcp and tmp/mcp/playwright into child-level retention. */
export function ensureTmpContainerMarkers(workspace) {
  try {
    const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
    const serverDir = dirname(workspace.directory);
    const mcpDir = dirname(serverDir);
    if (basename(mcpDir) !== "mcp") return;
    markContainerDir(mcpDir, physicalTempRoot, workspace.repositoryDir);
    markContainerDir(serverDir, physicalTempRoot, workspace.repositoryDir);
  } catch { /* best effort */ }
}

/** GH#43192: best-effort, descendant-mtime-aware GC of stale sibling session workspaces. */
export function collectStaleWorkspaces(workspace, nowMs = Date.now()) {
  try {
    const parent = dirname(workspace.directory);
    if (basename(parent) !== "playwright") return;
    const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
    const physicalParent = resolveContainedDirectory(parent, physicalTempRoot, workspace.repositoryDir);
    if (!physicalParent) return;
    const self = basename(workspace.directory);
    const markerName = basename(workspace.markerPath);
    for (const entry of readdirSync(physicalParent)) {
      if (!entry.startsWith("session-") || entry === self) continue;
      const candidate = join(physicalParent, entry);
      try {
        if (!isStaleSessionCandidate(candidate, markerName, nowMs)) continue;
        quarantineAndRemove(candidate, "stale", (quarantine) => {
          assert(
            isStaleSessionCandidate(quarantine, markerName, nowMs),
            "stale MCP workspace changed before removal",
          );
        });
      } catch { /* best effort */ }
    }
  } catch { /* best effort */ }
}

/**
 * Claim a workspace lacking an ownership marker when it is empty or holds only
 * safe tool-generated logs (the directory name is unique to this session).
 * Returns true when the marker was newly written.
 */
export function adoptUnmarkedWorkspace(workspace) {
  if (lstatIfExists(workspace.markerPath)) return false;
  if (!hasOnlyToolGeneratedEntries(workspace.directory)) {
    throw new Error("managed MCP workspace is non-empty without an ownership marker");
  }
  writeFileSync(workspace.markerPath, workspace.markerToken, { flag: "wx", mode: 0o600 });
  return true;
}

/**
 * Quarantine-verified, idempotent cleanup for a managed MCP workspace.
 * Tolerates an absent workspace or missing marker with tool-generated-only logs,
 * while refusing symlink escapes and leaving foreign unmarked content untouched.
 */
export function cleanupManagedWorkspace(workspace) {
  const dirStats = lstatIfExists(workspace.directory);
  if (!dirStats) return;
  validateWorkspaceBoundary(workspace);
  assert(
    dirStats.isDirectory() && !dirStats.isSymbolicLink(),
    "managed MCP workspace is not a regular directory",
  );
  const hasMarker = Boolean(lstatIfExists(workspace.markerPath));
  if (hasMarker) {
    validateOwnedWorkspace(workspace);
  } else if (!hasOnlyToolGeneratedEntries(workspace.directory)) {
    return;
  }
  const physicalWorkspace = realpathSync(workspace.directory);
  const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
  assert(
    pathIsWithin(physicalTempRoot, physicalWorkspace),
    "managed MCP workspace physical path escapes its temporary root",
  );
  const markerName = basename(workspace.markerPath);
  quarantineAndRemove(physicalWorkspace, workspace.markerToken, (quarantine) => {
    const quarantinedMarker = join(quarantine, markerName);
    if (hasMarker) {
      validateOwnedWorkspace({ ...workspace, directory: quarantine, markerPath: quarantinedMarker });
      return;
    }
    assert(!lstatIfExists(quarantinedMarker), "unexpected ownership marker in unmarked workspace");
    assert(hasOnlyToolGeneratedEntries(quarantine), "unmarked MCP workspace changed before removal");
  });
}

/** Best-effort teardown helper for plugin exit/dispose paths. */
export function cleanupManagedWorkspacesBestEffort(workspaces) {
  for (const workspace of Object.values(workspaces || {})) {
    try {
      cleanupManagedWorkspace(workspace);
    } catch { /* best effort */ }
  }
}
