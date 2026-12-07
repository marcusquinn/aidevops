// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { createHash } from "crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "fs";
import { dirname, join } from "path";
import { homedir } from "os";
import { recordPermissionBlocker } from "./permission-broker-blocker-log.mjs";
import { isUnauditedRuntimeRead, recordedDeviceTargets } from "./permission-broker-runtime-read.mjs";
import { impossibleExternalRead as classifyImpossibleRead, rejectImpossibleToolRead } from "./permission-broker-read-target.mjs";
import { isReadOnlyRootRead, resolvedRiskTargets } from "./permission-broker-read-only-root.mjs";
import { createRemoteRepositoryAllowance } from "./permission-broker-registered-repo.mjs";
import { resolvePinnedProjectRepoRoot } from "./permission-broker-remote-media.mjs";
import { isDesignedPollDoomLoop, recordDesignedPollAllow } from "./permission-broker-designed-poll.mjs";

const REQUEST_SCHEMA = "aidevops-permission-capture/v1";
const MAX_PATTERN_LENGTH = 500;
const MAX_INTENT_LENGTH = 500;
const MAX_REQUESTS = 20;
const PATTERN_CAPABLE_PERMISSIONS = new Set(["bash", "external_directory"]);
const FORBIDDEN_PATTERN = /(?:approval-keys\/private|\/(?:\.ssh|\.gnupg|\.aws|\.azure|\.kube)(?:\/|$)|\/(?:\.config\/(?:gh|gcloud|glab-cli|hub)|\.docker)(?:\/|$)|\/(?:\.netrc|\.npmrc|\.pypirc|\.git-credentials)(?:$|\*)|\/etc\/npmrc(?:$|\*)|auth\.json(?:$|\*)|credentials?(?:\.|\/|$)|(?:^|\/)\.env(?:\.|$|\/))/i;
const BROAD_ROOT_PATTERN = /^(?:~(?:\/(?:\*{1,2})?)?|\/(?:\*{1,2})?)$/;
const HIGH_RISK_PATTERN = /(?:\.config\/opencode|node_modules\/@opencode-ai\/plugin|(?:^|\/)\.git(?:\/|$))/i;

function redactSecrets(value) {
  return value
    .replace(/((?:api[_-]?key|token|secret|password|authorization)\s*[:=]\s*)[^\s,;]+/gi, "$1[REDACTED]")
    .replace(/\b(?:sk|ghp|github_pat|sntryu)_[A-Za-z0-9_-]{12,}\b/g, "[REDACTED]");
}

export function sanitizePermissionText(value, options = {}) {
  if (typeof value !== "string") return "";
  const home = options.home || homedir();
  const workDir = options.workDir || process.env.WORKER_WORKTREE_PATH || "";
  let sanitized = value.replace(/[\u0000-\u001f\u007f]/g, " ").trim();
  sanitized = redactSecrets(sanitized);
  sanitized = sanitized.replace(/~~~/g, "~ ~ ~");
  if (home && sanitized.includes(home)) sanitized = sanitized.split(home).join("~");
  if (workDir && sanitized.includes(workDir)) sanitized = sanitized.split(workDir).join("$WORKTREE");
  return sanitized.slice(0, options.maxLength || MAX_PATTERN_LENGTH);
}

function classifyRisk(permission, patterns, tool, targets = []) {
  const combined = patterns.join("\n");
  let risk;
  if (!PATTERN_CAPABLE_PERMISSIONS.has(permission)) {
    risk = { level: "critical", grantable: false, reason: "permission cannot be represented as an exact OpenCode pattern rule" };
  } else if (patterns.length === 0) {
    risk = { level: "critical", grantable: false, reason: "request omitted an exact permission pattern" };
  } else if ([...patterns, ...targets].some((pattern) => FORBIDDEN_PATTERN.test(pattern))) {
    risk = { level: "critical", grantable: false, reason: "sensitive credential or signing-key location" };
  } else if (permission === "external_directory" && patterns.some((pattern) => BROAD_ROOT_PATTERN.test(pattern))) {
    risk = { level: "critical", grantable: false, reason: "broad home or filesystem root wildcard cannot be granted safely" };
  } else if (["bash", "edit", "write"].includes(tool) || ["bash", "edit"].includes(permission)) {
    risk = { level: "high", grantable: true, reason: "capability can modify or execute content" };
  } else if (HIGH_RISK_PATTERN.test(combined)) {
    risk = { level: "high", grantable: true, reason: "shared runtime or OpenCode configuration path" };
  } else if (permission === "external_directory") {
    risk = { level: "medium", grantable: true, reason: "access crosses the worker project boundary" };
  } else {
    risk = { level: "low", grantable: true, reason: "bounded non-destructive capability" };
  }
  return risk;
}

function stableRequestID(request) {
  const canonical = JSON.stringify({
    issue: request.issue,
    repo: request.repo,
    permission: request.permission,
    patterns: [...request.patterns].sort(),
    tool: request.tool,
    intent: request.intent,
    concrete_device_targets: request.concrete_device_targets,
  });
  return `perm-${createHash("sha256").update(canonical).digest("hex").slice(0, 16)}`;
}

function readCaptureFile(path) {
  if (!path || !existsSync(path)) return null;
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed?.schema === REQUEST_SCHEMA ? parsed : null;
  } catch {
    return null;
  }
}

function writeCaptureFile(path, capture) {
  let written = false;
  if (path) {
    const temporary = `${path}.${process.pid}.tmp`;
    try {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(temporary, `${JSON.stringify(capture, null, 2)}\n`, { mode: 0o600 });
      renameSync(temporary, path);
      written = true;
    } catch {
      try {
        rmSync(temporary, { force: true });
      } catch {
        // Capturing is best effort and must not crash the runtime.
      }
    }
  }
  return written;
}

function normalizePatterns(input, options) {
  const source = Array.isArray(input) ? input : input == null ? [] : [input];
  return [...new Set(source
    .map((value) => sanitizePermissionText(String(value), options))
    .filter(Boolean))].slice(0, 20);
}

function recordPermissionToolCall(toolCalls, isBrokered, home, input, output) {
  if (!isBrokered()) return;
  const callID = input?.callID || input?.callId;
  if (!callID) return;
  const args = output?.args || input?.args || {};
  toolCalls.set(callID, {
    tool: sanitizePermissionText(input?.tool || input?.name || "unknown", { home, maxLength: 100 }),
    intent: sanitizePermissionText(args?.agent__intent || "", { home, maxLength: MAX_INTENT_LENGTH }),
    target: args.filePath || args.path || "",
    // Retained only in this bounded in-memory map, never in persisted captures.
    command: String(args.command ?? ""),
  });
  while (toolCalls.size > 100) toolCalls.delete(toolCalls.keys().next().value);
}

function impossibleExternalRead(context, raw) {
  return classifyImpossibleRead(context, raw, FORBIDDEN_PATTERN);
}

// GH#42048: Reject pure broad home/root wildcards (~/*, ~/**, /*, /**) in-session
// instead of capturing an unapprovable needs-maintainer-permissions hold. Credential
// targets keep normal capture so non-grantable security attempts remain audited.
function broadRootExternalRequest(context, raw) {
  if ((raw?.permission || raw?.type) !== "external_directory") return "";
  const callID = raw?.tool?.callID || raw?.callID || "";
  const toolContext = context.toolCalls.get(callID) || {};
  const targets = resolvedRiskTargets(raw, toolContext.target);
  if (targets.some((target) => FORBIDDEN_PATTERN.test(target))) return "";
  const patterns = normalizePatterns(raw?.patterns ?? raw?.pattern, {
    home: context.home,
    workDir: process.env.WORKER_WORKTREE_PATH || "",
  });
  if (patterns.length === 0 || !patterns.every((pattern) => BROAD_ROOT_PATTERN.test(pattern))) return "";
  return "Broad home or filesystem root external_directory access is denied and never grantable; keep workdir inside the worktree and pass explicit AIDEVOPS_TEMP_DIR or worktree paths.";
}

function recordReadOnlyRootAllow(context, raw, reason = "read_only_root") {
  const patterns = normalizePatterns(raw?.patterns ?? raw?.pattern, { home: context.home });
  const callID = raw?.tool?.callID || raw?.callID || "";
  recordPermissionBlocker({
    loggedEvents: context.loggedEvents,
    home: context.home,
    blockerLogPath: context.blockerLogPath,
    capture: null,
    request: {
      request_id: `${reason.replaceAll("_", "-")}-${createHash("sha256").update(`${callID}\n${patterns.join("\n")}`).digest("hex").slice(0, 16)}`,
      permission: "external_directory",
      tool: context.toolCalls.get(callID)?.tool || "",
      risk: { level: "low", grantable: true },
    },
    event: `permission_${reason}_allowed`,
    reason,
    detail: `Auto-allowed read-only access: ${patterns.join(", ").slice(0, 200)}`,
    status: "allowed",
    blocking: false,
  });
}

function capturePermissionRequest(toolCalls, loggedEvents, home, blockerLogPath, raw) {
  const requestFile = process.env.AIDEVOPS_PERMISSION_REQUEST_FILE || "";
  const callID = raw?.tool?.callID || raw?.callID || "";
  const toolContext = toolCalls.get(callID) || {};
  const options = { home, workDir: process.env.WORKER_WORKTREE_PATH || "" };
  const permission = sanitizePermissionText(raw?.permission || raw?.type || "unknown", { ...options, maxLength: 100 });
  const patterns = normalizePatterns(raw?.patterns ?? raw?.pattern, options);
  const tool = sanitizePermissionText(toolContext.tool || raw?.metadata?.tool || permission, { ...options, maxLength: 100 });
  const request = {
    request_id: "",
    permission,
    patterns,
    tool,
    concrete_device_targets: recordedDeviceTargets(toolContext),
    intent: sanitizePermissionText(toolContext.intent || raw?.metadata?.description || raw?.title || "", { ...options, maxLength: MAX_INTENT_LENGTH }),
    risk: classifyRisk(permission, patterns, tool, resolvedRiskTargets(raw, toolContext.target)),
    opencode: {
      request_id: sanitizePermissionText(raw?.id || "", { ...options, maxLength: 100 }),
      session_id: sanitizePermissionText(raw?.sessionID || "", { ...options, maxLength: 100 }),
      message_id: sanitizePermissionText(raw?.tool?.messageID || raw?.messageID || "", { ...options, maxLength: 100 }),
      call_id: sanitizePermissionText(callID, { ...options, maxLength: 100 }),
    },
    captured_at: new Date().toISOString(),
  };
  const capture = readCaptureFile(requestFile) || {
    schema: REQUEST_SCHEMA,
    issue: sanitizePermissionText(process.env.WORKER_ISSUE_NUMBER || "", { ...options, maxLength: 30 }),
    repo: sanitizePermissionText(process.env.WORKER_REPO_SLUG || process.env.DISPATCH_REPO_SLUG || "", { ...options, maxLength: 200 }),
    worker_session: sanitizePermissionText(process.env.WORKER_SESSION_KEY || "", { ...options, maxLength: 200 }),
    requests: [],
  };
  request.request_id = stableRequestID({ ...request, issue: capture.issue, repo: capture.repo });
  if (!requestFile) {
    recordPermissionBlocker({
      loggedEvents, home, blockerLogPath, capture, request, event: "permission_capture_failed",
      reason: "request_file_unset", detail: "Headless permission request capture path was unavailable",
    });
    return request;
  }
  const existingIndex = capture.requests.findIndex((item) => item.request_id === request.request_id);
  if (existingIndex >= 0) capture.requests[existingIndex] = request;
  else capture.requests.push(request);
  capture.requests = capture.requests.slice(-MAX_REQUESTS);
  const written = writeCaptureFile(requestFile, capture);
  if (!written) {
    recordPermissionBlocker({
      loggedEvents, home, blockerLogPath, capture, request, event: "permission_capture_failed",
      reason: "capture_file_write_failed", detail: "Permission request could not be persisted",
    });
  } else if (request.risk.grantable) {
    recordPermissionBlocker({
      loggedEvents, home, blockerLogPath, capture, request, event: "permission_request_captured",
      reason: "permission_required", detail: request.risk.reason,
    });
  } else {
    recordPermissionBlocker({
      loggedEvents, home, blockerLogPath, capture, request, event: "permission_request_non_grantable",
      reason: "permission_non_grantable", detail: request.risk.reason,
    });
  }
  return request;
}

async function replyPermissionRequest(client, request, response) {
  if (!request?.id || !request?.sessionID || !client?.postSessionIdPermissionsPermissionId) return false;
  try {
    const result = await client.postSessionIdPermissionsPermissionId({
      path: { id: request.sessionID, permissionID: request.id },
      body: { response },
      throwOnError: true,
    });
    return !result?.error && (!result?.response || result.response.ok !== false);
  } catch {
    return false;
  }
}

// Requests a headless worker may allow once, checked after impossible reads.
// Returns the post-allow audit hook for an allowed request, otherwise null.
function onceAllowance(context, request) {
  if (isDesignedPollDoomLoop(request)) return () => recordDesignedPollAllow(context, request, sanitizePermissionText);
  if (isUnauditedRuntimeRead(context, request, FORBIDDEN_PATTERN)) return () => {};
  if (isReadOnlyRootRead(context, request, FORBIDDEN_PATTERN)) return () => recordReadOnlyRootAllow(context, request);
  return null;
}

// GH#40866 + GH#41975 #aidevops:trust-boundary: read-only allowances for
// remote-interactive (Buzz) sessions (registered checkouts + active-project
// declared buzz_media_roots + verified buzz-agent-media).
const remoteRepository = createRemoteRepositoryAllowance({
  forbiddenPattern: FORBIDDEN_PATTERN,
  reply: replyPermissionRequest,
  recordAllow: (context, request, reason = "remote_repository_read") => recordReadOnlyRootAllow(context, request, reason),
});

async function handlePermissionEvent(context, input) {
  const { client, isHeadless, toolCalls, loggedEvents, home, blockerLogPath } = context;
  const event = input?.event;
  if (!isHeadless() || event?.type !== "permission.asked") return;
  const request = event.properties || {};
  if (impossibleExternalRead(context, request) || broadRootExternalRequest(context, request)) {
    await replyPermissionRequest(client, request, "reject");
    return;
  }
  const recordAllow = onceAllowance(context, request);
  if (recordAllow && await replyPermissionRequest(client, request, "once")) {
    recordAllow();
    return;
  }
  capturePermissionRequest(toolCalls, loggedEvents, home, blockerLogPath, request);
  await replyPermissionRequest(client, request, "reject");
}

function handlePermissionAsk(context, input, output) {
  const { isHeadless, toolCalls, loggedEvents, home, blockerLogPath } = context;
  if (!isHeadless()) return;
  const impossible = impossibleExternalRead(context, input) || broadRootExternalRequest(context, input);
  if (impossible) {
    output.status = "deny";
    output.message = impossible;
    return;
  }
  const recordAllow = onceAllowance(context, input);
  if (recordAllow) {
    output.status = "allow";
    recordAllow();
    return;
  }
  capturePermissionRequest(toolCalls, loggedEvents, home, blockerLogPath, input || {});
  output.status = "deny";
}

export function createPermissionBroker({
  client,
  isHeadless,
  isRemoteInteractive = () => false,
  home = homedir(),
  dataHome = process.env.XDG_DATA_HOME || "",
  reposFile = "",
  projectRoot = "",
  buzzMediaDir = "",
  blockerLogPath = undefined,
}) {
  const toolCalls = new Map();
  const loggedEvents = new Set();
  const effectiveProjectRoot = projectRoot || process.env.AIDEVOPS_REMOTE_PROJECT_ROOT || "";
  const pinnedProjectRepoRoot = resolvePinnedProjectRepoRoot(effectiveProjectRoot);
  const context = {
    client,
    isHeadless,
    isRemoteInteractive,
    toolCalls,
    loggedEvents,
    home,
    dataHome: dataHome || join(home, ".local", "share"),
    reposFile,
    projectRoot,
    pinnedProjectRepoRoot,
    buzzMediaDir,
    blockerLogPath,
  };
  const isBrokered = () => isHeadless() || isRemoteInteractive();
  return {
    recordToolCall: (input, output) => {
      recordPermissionToolCall(toolCalls, isBrokered, home, input, output);
      rejectImpossibleToolRead(context, input, FORBIDDEN_PATTERN);
    },
    handleEvent: (input) => remoteRepository.handleEvent(context, input, handlePermissionEvent),
    permissionAsk: (input, output) => remoteRepository.permissionAsk(context, input, output, handlePermissionAsk),
  };
}
