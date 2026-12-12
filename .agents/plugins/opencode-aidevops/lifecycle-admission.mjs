// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { join } from "path";
import { appendFileSync, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { patchTargetPaths } from "./worker-write-fence.mjs";
import { isApplyPatchMutationTool, isDirectFileMutationTool } from "./quality-hooks-git-safety.mjs";
import { parsePolicyPayload, runPolicyHelper, transientPolicyTimeoutError } from "./quality-hooks-policy-runner.mjs";
import { runtimeOwner } from "./runtime-owner.mjs";
import { emitToast } from "./greeting-toast.mjs";

const advisedSessions = new Set();

// Diagnostic evidence only: never changes admission policy or logs tool args.
function recordAdmission(input, outcome, reason = "", status = "") {
  const session = input.sessionID || input.sessionId || input.session?.id || "";
  // Interactive passes are not worker health probes, but every refusal is
  // recorded so a blocked interactive operation (for example database-locked,
  // GH#37900) leaves a trace.
  if (outcome !== "refused" && !/^[1-9][0-9]*$/.test(process.env.WORKER_ISSUE_NUMBER || "")) return;
  if (!/^[A-Za-z0-9_-]+$/.test(session)) return;
  try {
    const directory = join(homedir(), ".aidevops", "logs", "lifecycle-admission");
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    appendFileSync(join(directory, `${new Date().toISOString().slice(0, 10)}.jsonl`),
      JSON.stringify({ schema: 1, ts: Date.now(), session, outcome, reason, status }) + "\n", { mode: 0o600 });
  } catch { /* Missing diagnostic storage must never grant or refuse a tool. */ }
}

function adviseDiagnostic(result, input, client) {
  const sessionID = input.sessionID || input.sessionId || input.session?.id || "";
  if (!result.diagnostic || !sessionID || !client?.tui?.showToast
      || advisedSessions.has(sessionID)) return;
  advisedSessions.add(sessionID);
  // The existing toast path swallows transport failures; advice is never a gate.
  void emitToast(client, {
    title: "Worker lifecycle coverage gap",
    message: "schema-upgrade-required: lifecycle coverage is observe-only until the store is upgraded. No owner admitted or cleanup authorized. This operation is not blocked.",
    variant: "warning", duration: 15000,
  });
}

function ownerWorkingDirectory(args, repositoryDir, bash) {
  return bash
    ? (args.workdir ?? args.cwd ?? process.cwd())
    : (args.workdir || args.cwd || repositoryDir || process.cwd());
}

function mutationPaths(input, args, cwd) {
  const paths = isApplyPatchMutationTool(input.tool)
    ? patchTargetPaths(args.patchText || args.patch_text || "", cwd)
    : [args.filePath || args.file_path || args.path || ""];
  if (!paths.length || paths.some((path) => !path)) {
    throw new Error("BLOCKED: lifecycle ownership requires explicit write targets");
  }
  return paths;
}

// Recovery guidance per safe helper reason; never includes host paths or secrets.
const CAPACITY_GUIDANCE = 'journal admission has insufficient event headroom; no write authorized. Inspect with worker-registry.py --state-dir <state-directory> status; preview recovery with compact, then use compact --apply to archive eligible ended-run evidence. If no evidence is eligible and the stored limit is below 100000, preview raise-capacity --max-events <higher-limit> (at most 100000), then repeat with --apply for a verified backup and guarded increase. A store already at 100000 cannot be raised; retry compact when ended-run evidence is old enough, reviewing --min-age-seconds if needed. Never reset or truncate live state';
const REASON_GUIDANCE = {
  "StoreCapacity": CAPACITY_GUIDANCE,
  "journal-event-limit-reached": CAPACITY_GUIDANCE,
  "runtime-owner-unresolved": "the runtime serving this session has no process generation proof, so no linked-worktree write is authorized. Recovery: open a new OpenCode tab or restart OpenCode; canonical and non-repository targets remain available",
  "git-target-unavailable": "a git -C/--git-dir/--work-tree target in the command is not a readable Git repository. Recovery: use an absolute repository path or the tool workdir",
  "inconsistent-git-target": "the command's Git target resolves to inconsistent repository metadata. Recovery: target the worktree root with an absolute path or the tool workdir",
  "target-classification-unavailable": "a write target could not be classified. Recovery: use an absolute path inside an existing directory",
  "explicit-absolute-context-required": "the working directory must be absolute. Recovery: pass an absolute workdir",
  "invalid-session-identity": "the runtime supplied no valid session identity. Recovery: run the tool from an OpenCode session or open a new tab",
  "session-owner-already-ended": "this session relinquished its ownership of the worktree for removal (GH#37432), so it cannot write there again. Recovery: work in a fresh worktree; canonical and other worktree targets remain available",
  // GH#37827: copied/migrated worktrees keep a marker bound to the old host's inodes.
  "generation-directory-mismatch": "this worktree's lifecycle marker belongs to another installation, path or directory, usually because the folder was copied from another machine or restored from backup. Its files and Git data are intact; no write is authorized here. Recovery: from a workdir outside it, inspect read-only with git -C <worktree> status, then run worktree-rescue-helper.sh export <worktree>, create a fresh worktree at the reported commit and import there (see reference/machine-migration.md). Do not delete markers, reset the registry or bypass the gate",
  // GH#42082: cleanup closed admission and sealed the worktree for retirement.
  "generation-not-open": "this worktree's lifecycle owner admission was closed by cleanup, so it is sealed for retirement and no write is authorized here. Read-only inspection: from another workdir, run git -C <worktree> status. Recovery: for a persistent Buzz agent home, stop the agent and run aidevops buzz worktrees release <worktree> (the next start recreates a fresh generation); for an ordinary worktree, work in a fresh worktree. Do not delete markers or reset the registry",
  "AdmissionClosed": "this worktree's lifecycle owner admission is closed, so it is sealed for retirement and no write is authorized here. Read-only inspection: from another workdir, run git -C <worktree> status. Recovery: for a persistent Buzz agent home, stop the agent and run aidevops buzz worktrees release <worktree>; for an ordinary worktree, work in a fresh worktree",
};

/** Accept only short protocol tokens from the helper, never free-form text. */
function safeReason(value) {
  return typeof value === "string" && /^[A-Za-z][A-Za-z0-9_.-]{0,63}$/.test(value) ? value : "";
}

/** Bounded printable parser text (fixed strings from the command-policy parser). */
function safeText(value) {
  return typeof value === "string" ? value.replace(/[^\x20-\x7e]/g, " ").slice(0, 400) : "";
}

function parseDetail(error) {
  try {
    const payload = parsePolicyPayload(error?.stdout?.toString());
    return { detail: safeText(payload.detail), hint: safeText(payload.hint) };
  } catch { return { detail: "", hint: "" }; }
}

/** GH#42769: an unsupported command shape is a rewrite request, not a permission denial. */
function unsupportedCommandError(error) {
  const { detail, hint } = parseDetail(error);
  const fallback = "drop env/wrapper prefixes and safety-sensitive assignments such as GIT_CONFIG_*, or write a script and run it";
  return new Error(`BLOCKED: command shape is unsupported (${detail || "command could not be parsed"}); this is NOT a permission denial. Rewrite the command and retry: ${hint || fallback}`);
}

function guidedRefusal(reason, error) {
  if (reason === "command-unsupported") return unsupportedCommandError(error);
  if (!REASON_GUIDANCE[reason]) return null;
  return new Error(`BLOCKED: ${reason}; ${REASON_GUIDANCE[reason]}`);
}

function failureReason(error) {
  try {
    const reason = safeReason(parsePolicyPayload(error?.stdout?.toString()).reason);
    if (reason) return reason;
  } catch { /* No JSON payload; fall back to exit evidence. */ }
  if (error?.code === "ETIMEDOUT") return "helper-timeout";
  if (Number.isInteger(error?.status)) return `helper-exit-${error.status}`;
  return safeReason(error?.code) || "helper-unavailable";
}

function ownerArguments(scriptsDir, input, args, context) {
  const { cwd, fileMutation, bash, bounded } = context;
  const paths = fileMutation ? mutationPaths(input, args, cwd) : [];
  const sessionID = input.sessionID || input.sessionId || input.session?.id || "";
  // #aidevops:trust-boundary — these identities come from the runtime, not tool args.
  // An unproven runtime sends an empty PID; the helper still admits non-linked
  // targets and refuses linked ones with runtime-owner-unresolved (GH#36430).
  const owner = runtimeOwner(sessionID);
  const helperArgs = ["-E", "-s", "-B", join(scriptsDir, "worker-lifecycle-session-helper.py"),
    "--cwd", cwd, "--runtime-pid", owner.pid, "--session-id", sessionID];
  for (const path of paths) helperArgs.push("--path", path);
  if (bash && typeof args.command === "string") helperArgs.push("--command", args.command);
  if (bounded && Array.isArray(args.command)) helperArgs.push("--argv-json", JSON.stringify(args.command));
  return helperArgs;
}

export function admitToolOwner({ scriptsDir, repositoryDir, input, output, bash, bounded, client }) {
  // Unsupported hosts cannot run the native cleanup collector either.
  if (!["linux", "darwin"].includes(process.platform)) return;
  const args = output.args || {};
  const fileMutation = isDirectFileMutationTool(input.tool);
  if (!fileMutation && !bash && !(bounded && args.action === "start")) return;
  const helperArgs = ownerArguments(scriptsDir, input, args, {
    cwd: ownerWorkingDirectory(args, repositoryDir, bash), fileMutation, bash, bounded,
  });
  let result;
  try {
    // Admission replay is idempotent, including a retry after a lost acknowledgement.
    result = parsePolicyPayload(runPolicyHelper(helperArgs, { stdio: ["ignore", "pipe", "pipe"] }));
  } catch (error) {
    const reason = failureReason(error);
    recordAdmission(input, "refused", reason);
    const inspectionCommand = 'python3 -E -s -B "$HOME/.aidevops/agents/worker-lifecycle/worker-registry.py" --state-dir <state-directory> status';
    if (["schema-one-with-admission-state", "schema-one-with-generation-marker"].includes(reason)) {
      throw new Error(`BLOCKED: ${reason}; conflicting schema-1 state is outside observe-only compatibility; no write authorized. Inspect read-only with ${inspectionCommand} and coordinate recovery with all clients. Do not reset, downgrade, migrate, or perform an uncoordinated upgrade`);
    }
    if (reason === "explicit-schema-upgrade-required") {
      throw new Error(`BLOCKED: explicit-schema-upgrade-required; schema-1 observe-only compatibility requires an unmarked linked worktree and valid observation store. Inspect with ${inspectionCommand}; coordinate all older clients before any explicit schema upgrade. No production upgrade command is installed; never reset or downgrade live state`);
    }
    // Fail closed (nothing admitted) but report host-load timeouts as transient,
    // matching the other policy gates; the refused call may be read-only.
    if (reason === "helper-timeout") throw transientPolicyTimeoutError("lifecycle owner admission");
    const guided = guidedRefusal(reason, error);
    if (guided) throw guided;
    throw new Error(`BLOCKED: lifecycle owner admission is unavailable (${reason}); no write authorized`);
  }
  if (result.status === "coverage-gap" && result.reason === "schema-upgrade-required"
      && result.cleanup_authorized === false) {
    recordAdmission(input, "passed", "", result.status);
    adviseDiagnostic(result, input, client);
    // Observation is not ownership. Independent command/canonical-write gates
    // remain mandatory; the console router persists this diagnostic off-TUI.
    console.error("[aidevops] [worker-lifecycle] coverage-gap: schema-upgrade-required; observe-only, no owner admitted or cleanup authorized");
    return;
  }
  if (!["admitted", "excluded-unregistered", "not-applicable"].includes(result.status)) {
    recordAdmission(input, "refused", "admission-unconfirmed");
    throw new Error("BLOCKED: lifecycle owner admission was not confirmed");
  }
  recordAdmission(input, "passed", "", result.status);
}
