// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { lstatSync } from "node:fs";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { resolvedRiskTargets } from "./permission-broker-read-only-root.mjs";

const BROAD_ROOT_PATTERN = /^(?:~(?:\/(?:\*{1,2})?)?|\/(?:\*{1,2})?)$/;
const PATTERN_CAPABLE_PERMISSIONS = new Set(["bash", "external_directory"]);

export function classifyNonGrantableRisk(permission, patterns, targets, forbidden) {
  if (!PATTERN_CAPABLE_PERMISSIONS.has(permission)) {
    return { level: "critical", grantable: false, reason: "permission cannot be represented as an exact OpenCode pattern rule" };
  }
  if (patterns.length === 0) {
    return { level: "critical", grantable: false, reason: "request omitted an exact permission pattern" };
  }
  if ([...patterns, ...targets].some((pattern) => forbidden.test(pattern))) {
    return { level: "critical", grantable: false, reason: "sensitive credential or signing-key location" };
  }
  if (permission === "external_directory" && patterns.some((pattern) => BROAD_ROOT_PATTERN.test(pattern))) {
    return { level: "critical", grantable: false, reason: "broad home or filesystem root wildcard cannot be granted safely" };
  }
  return null;
}

export function hasBoundedReadTarget(raw, target, forbidden) {
  if (typeof target !== "string" || !isAbsolute(target)) return false;
  if (/[*?\[\]{}\u0000]/.test(target) || forbidden.test(target)) return false;
  if (target.split(/[\\/]+/).includes("..")) return false;
  const source = raw?.patterns ?? raw?.pattern ?? [];
  const patterns = Array.isArray(source) ? source : [source];
  const bounded = [target, `${dirname(target)}/*`, `${dirname(target)}/**`];
  return patterns.length > 0 && patterns.every((pattern) =>
    !forbidden.test(String(pattern)) && bounded.includes(pattern));
}

function missingTargetAncestor(target) {
  let ancestor = resolve(target);
  try {
    lstatSync(ancestor);
    return "";
  } catch (err) {
    if (err.code !== "ENOENT") return "";
  }
  while (true) {
    const parent = dirname(ancestor);
    if (parent === ancestor) return "";
    ancestor = parent;
    try {
      lstatSync(ancestor);
      return ancestor;
    } catch (err) {
      if (err.code !== "ENOENT") return "";
    }
  }
}

function hasSymlinkAncestor(ancestor) {
  // Checking only the nearest directory misses symlinks above it.
  let component = ancestor;
  try {
    while (true) {
      if (lstatSync(component).isSymbolicLink()) return true;
      const parent = dirname(component);
      if (parent === component) break;
      component = parent;
    }
  } catch {
    return true;
  }
  return false;
}

export function isWithin(root, target) {
  const within = relative(resolve(root), target);
  if (within === ".." || within.startsWith(`..${sep}`)) return false;
  return !isAbsolute(within);
}

function isMissingOutsideManaged(context, target) {
  const ancestor = missingTargetAncestor(target);
  if (!ancestor || hasSymlinkAncestor(ancestor)) return false;
  const managed = [join(context.home, ".aidevops"),
    join(context.dataHome, "opencode", "tool-output"), process.env.WORKER_WORKTREE_PATH].filter(Boolean);
  return !managed.some((root) => isWithin(root, ancestor));
}

// Exact absent read-only targets fail, never auto-allow. Ambiguous filesystem
// errors, symlinks, unbounded patterns and credentials keep the normal gate.
export function impossibleExternalRead(context, raw, forbidden) {
  if ((raw?.permission || raw?.type) !== "external_directory") return "";
  const call = context.toolCalls.get(raw?.tool?.callID || raw?.callID || "");
  const tool = call?.tool || raw?.metadata?.tool;
  if (!["read", "glob", "grep", "list"].includes(tool)) return "";
  const target = call?.target || raw?.metadata?.filepath || raw?.metadata?.path;
  if (!hasBoundedReadTarget(raw, target, forbidden)) return "";
  if (!isMissingOutsideManaged(context, target)) return "";
  const hint = target.includes("/.aidevops/.agent-workspace/")
    ? ` Resolve MCP artifacts from the session output directory under ${join(context.home, ".aidevops", ".agent-workspace")}.`
    : " Check the tool's artifact path and working directory.";
  return `External read target does not exist; no permission approval can make this read succeed.${hint}`;
}

// GH#42048: Reject pure broad home/root wildcards (~/*, ~/**, /*, /**) in-session
// instead of capturing an unapprovable needs-maintainer-permissions hold. Credential
// targets keep normal capture so non-grantable security attempts remain audited.
function broadRootExternalRequest(context, raw, forbidden, normalizePatterns) {
  if ((raw?.permission || raw?.type) !== "external_directory") return "";
  const callID = raw?.tool?.callID || raw?.callID || "";
  const toolContext = context.toolCalls.get(callID) || {};
  const targets = resolvedRiskTargets(raw, toolContext.target);
  if (targets.some((target) => forbidden.test(target))) return "";
  const patterns = normalizePatterns(raw?.patterns ?? raw?.pattern, {
    home: context.home,
    workDir: process.env.WORKER_WORKTREE_PATH || "",
  });
  if (patterns.length === 0 || !patterns.every((pattern) => BROAD_ROOT_PATTERN.test(pattern))) return "";
  return "Broad home or filesystem root external_directory access is denied and never grantable; keep workdir inside the worktree and pass explicit AIDEVOPS_TEMP_DIR or worktree paths.";
}

export function impossibleExternalRequest(context, raw, forbidden, normalizePatterns) {
  return impossibleExternalRead(context, raw, forbidden)
    || broadRootExternalRequest(context, raw, forbidden, normalizePatterns);
}

export function rejectImpossibleToolRead(context, input, forbidden) {
  if (!context.isHeadless()) return;
  const callID = input?.callID || input?.callId;
  const target = context.toolCalls.get(callID)?.target;
  const message = impossibleExternalRead(context, {
    permission: "external_directory", callID, patterns: target ? [target] : [],
  }, forbidden);
  if (message) throw new Error(message);
}
