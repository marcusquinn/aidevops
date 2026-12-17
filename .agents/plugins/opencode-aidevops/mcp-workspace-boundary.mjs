// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#30822 + GH#43192: physical boundary, ownership marker, and quarantine helpers for managed MCP workspaces.
import { ok as assert } from "node:assert/strict";
import { randomUUID } from "node:crypto";
import {
  existsSync,
  lstatSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
} from "node:fs";
import { basename, dirname, isAbsolute, relative, resolve } from "node:path";

export function lstatIfExists(targetPath) {
  try {
    return lstatSync(targetPath);
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    throw error;
  }
}

export function projectedPhysicalPath(targetPath) {
  const missingSegments = [];
  let cursor = resolve(targetPath);
  while (!existsSync(cursor)) {
    const parent = dirname(cursor);
    if (parent === cursor) break;
    missingSegments.unshift(basename(cursor));
    cursor = parent;
  }
  return resolve(realpathSync(cursor), ...missingSegments);
}

export function pathIsWithin(parentPath, candidatePath) {
  const relativePath = relative(parentPath, candidatePath);
  return relativePath === "" || (!relativePath.startsWith("..") && !isAbsolute(relativePath));
}

export function validateWorkspaceBoundary(workspace) {
  const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
  const physicalWorkspace = projectedPhysicalPath(workspace.directory);
  assert(
    pathIsWithin(physicalTempRoot, physicalWorkspace),
    "managed MCP workspace escapes its temporary root",
  );
  assert(
    !workspace.repositoryDir
      || !pathIsWithin(projectedPhysicalPath(workspace.repositoryDir), physicalWorkspace),
    "managed MCP workspace resolves inside the repository",
  );
}

export function validateOwnedWorkspace(workspace) {
  const stats = lstatSync(workspace.directory);
  assert(
    stats.isDirectory() && !stats.isSymbolicLink(),
    "managed MCP workspace is not a regular directory",
  );
  const markerStats = lstatSync(workspace.markerPath);
  assert(
    markerStats.isFile() && !markerStats.isSymbolicLink(),
    "managed MCP workspace marker is not a regular file",
  );
  assert(
    readFileSync(workspace.markerPath, "utf8") === workspace.markerToken,
    "managed MCP workspace ownership marker does not match",
  );
}

export function quarantineAndRemove(physicalPath, suffix, verifyQuarantined) {
  const safeSuffix = suffix.replace(/[^a-zA-Z0-9._-]/g, "-");
  const quarantine = `${physicalPath}.cleanup-${safeSuffix}-${randomUUID().slice(0, 8)}`;
  assert(!lstatIfExists(quarantine), "managed MCP cleanup quarantine already exists");
  try {
    renameSync(physicalPath, quarantine);
  } catch (error) {
    if (error?.code === "ENOENT") return;
    throw error;
  }
  verifyQuarantined(quarantine);
  rmSync(quarantine, { recursive: true, force: true });
}
