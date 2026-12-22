// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { resolvedRiskTargets } from "./permission-broker-read-only-root.mjs";

const BROAD_ROOT_PATTERN = /^(?:~(?:\/(?:\*{1,2})?)?|\/(?:\*{1,2})?)$/;
const BROAD_ROOT_MESSAGE = "Broad home or filesystem root external_directory access is denied and never grantable; keep workdir inside the worktree and pass explicit AIDEVOPS_TEMP_DIR or worktree paths.";
const PATTERN_CAPABLE_PERMISSIONS = new Set(["bash", "shell", "external_directory"]);

function isBroadRootCandidate(value, home = "") {
  if (typeof value !== "string" || !value) return false;
  let normalized = value.replaceAll("\\", "/").trim();
  const cleanHome = typeof home === "string" ? home.replaceAll("\\", "/").replace(/\/+$/, "") : "";
  if (cleanHome && (normalized === cleanHome || normalized.startsWith(`${cleanHome}/`))) {
    normalized = `~${normalized.slice(cleanHome.length)}`;
  }
  return BROAD_ROOT_PATTERN.test(normalized);
}

export function classifyNonGrantableRisk(permission, patterns, targets, forbidden, home = "") {
  if (!PATTERN_CAPABLE_PERMISSIONS.has(permission)) {
    return { level: "critical", grantable: false, reason: "permission cannot be represented as an exact OpenCode pattern rule" };
  }
  if (patterns.length === 0) {
    return { level: "critical", grantable: false, reason: "request omitted an exact permission pattern" };
  }
  if ([...patterns, ...targets].some((pattern) => forbidden.test(pattern))) {
    return { level: "critical", grantable: false, reason: "sensitive credential or signing-key location" };
  }
  if (permission === "external_directory" && [...patterns, ...targets].some((pattern) => isBroadRootCandidate(pattern, home))) {
    return { level: "critical", grantable: false, reason: "broad home or filesystem root wildcard cannot be granted safely" };
  }
  return null;
}

// GH#42048: Reject pure broad home/root wildcards (~/*, ~/**, /*, /**) in-session
// instead of capturing an unapprovable needs-maintainer-permissions hold. Credential
// targets keep normal capture so non-grantable security attempts remain audited.
export function broadRootExternalRequest(context, raw, forbidden, normalizePatterns) {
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
  return BROAD_ROOT_MESSAGE;
}

// GH#42048: Deliver the in-session corrective message on the current runtime
// before permission.asked fires (OpenCode's permission reply API only takes
// { response: "reject" } with no message field).
export function rejectBroadRootToolCall(context, input, forbidden) {
  if (!context.isHeadless()) return;
  const call = context.toolCalls.get(input?.callID || input?.callId);
  const candidate = (call?.tool === "bash" || call?.tool === "shell") ? call?.workdir : (["glob", "grep", "list"].includes(call?.tool) ? call?.target : "");
  if (candidate && !forbidden.test(candidate) && isBroadRootCandidate(candidate, context.home)) {
    throw new Error(BROAD_ROOT_MESSAGE);
  }
}
