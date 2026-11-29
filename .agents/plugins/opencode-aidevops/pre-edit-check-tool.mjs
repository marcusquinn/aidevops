// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { execFileSync } from "child_process";
import { existsSync, realpathSync, statSync } from "fs";
import { isAbsolute, join, relative, resolve, sep } from "path";
import { runPreEditCheck } from "./pre-edit-check-process.mjs";
import { admitToolOwner } from "./lifecycle-admission.mjs";
import { formatPreEditCheckResult } from "./pre-edit-check-result.mjs";
import { delegatedChildResponse } from "./pre-edit-delegated-child.mjs";

const MAX_TARGET_PATHS = 32;
const CANONICAL_RUNTIME_ALLOWED = "allowlisted-ignored-runtime-path";
const EXTERNAL_TARGET_RESPONSE =
  "Git isolation not applicable: all explicit targetPaths resolve outside Git worktrees.\n"
  + "This result does not authorize file writes; runtime path, secret, destructive-operation, and managed-directory policies still apply.";
const NON_WORKTREE_REMEDY =
  "Do not retry with this workdir. workdir names the target Git worktree; to check writes outside Git, "
  + "omit workdir (the session project directory is used) and pass absolute targetPaths.";

class PreEditRequestError extends Error {}

function pathIsWithin(candidate, parent) {
  const relation = relative(parent, candidate);
  return relation === "" || (relation !== ".." && !relation.startsWith(`..${sep}`) && !isAbsolute(relation));
}

function parsePolicyPayload(raw) {
  const payload = JSON.parse(raw);
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new TypeError("policy returned a non-object payload");
  }
  return payload;
}

function validateTargetPaths(targetPaths) {
  if (!Array.isArray(targetPaths) || targetPaths.length > MAX_TARGET_PATHS) {
    throw new TypeError(`targetPaths must contain 1-${MAX_TARGET_PATHS} non-empty strings`);
  }
  if (targetPaths.some((targetPath) => typeof targetPath !== "string" || !targetPath.trim())) {
    throw new TypeError(`targetPaths must contain 1-${MAX_TARGET_PATHS} non-empty strings`);
  }
  if (targetPaths.some((targetPath) => targetPath.split(/[\\/]+/).includes(".."))) {
    throw new TypeError("targetPaths containing parent traversal are ambiguous and must be normalized by the caller");
  }
}

function classifyExplicitTarget(helper, targetPath, workdir) {
  const raw = execFileSync(
    "python3",
    [helper, "check-write", "--cwd", workdir, "--path", targetPath],
    {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10000,
    },
  );
  const policy = parsePolicyPayload(raw);
  const repoRoot = policy.context?.repo_root;
  const lexicalTarget = resolve(workdir, targetPath);
  const lexicallyRepositoryLocal = typeof repoRoot === "string"
    && repoRoot !== ""
    && pathIsWithin(lexicalTarget, repoRoot);
  return { policy, targetPath, lexicalTarget, lexicallyRepositoryLocal };
}

function classifyExplicitTargets(targetPaths, scriptsDir, workdir) {
  validateTargetPaths(targetPaths);
  const helper = join(scriptsDir, "canonical-write-policy-helper.py");
  if (!existsSync(helper)) {
    throw new Error("required canonical-write policy helper is missing");
  }
  return targetPaths.map((targetPath) => classifyExplicitTarget(helper, targetPath, workdir));
}

function explicitTargetFailure(error) {
  const detail = error?.stderr?.toString().trim() || error?.message || "target classification failed";
  return `Pre-edit check exit 1: explicit target path classification failed closed\n${detail}`;
}

function targetIsUnsafe({ policy, lexicallyRepositoryLocal }) {
  if (policy.decision === "allow") return false;
  const sameCanonicalRepository = policy.context?.classification === "canonical"
    && policy.target?.classification === "canonical"
    && policy.context?.common_dir === policy.target?.common_dir
    && lexicallyRepositoryLocal;
  return !sameCanonicalRepository;
}

function targetIsExternal({ policy, lexicallyRepositoryLocal }) {
  return policy.decision === "allow"
    && policy.target?.classification === "outside"
    && !lexicallyRepositoryLocal;
}

function targetIsRepositoryLocal({ policy, lexicallyRepositoryLocal }) {
  return lexicallyRepositoryLocal || ["canonical", "linked"].includes(policy.target?.classification);
}

function resolveRepositoryTargetScope(classifications) {
  const repositoryTargets = classifications.filter(targetIsRepositoryLocal);
  const targetWorkdir = repositoryTargets[0]?.policy.target?.repo_root;
  if (typeof targetWorkdir !== "string" || !targetWorkdir) {
    throw new Error("target repository root is missing or indeterminate");
  }
  if (repositoryTargets.some(({ policy }) => policy.target?.repo_root !== targetWorkdir)) {
    throw new Error("explicit repository targets span multiple worktrees");
  }
  // GH#39573: pre-edit-check.sh exempts an allowlisted canonical runtime
  // target, so pass a target without that exemption when one exists. The
  // script runs from the repository root, so hand it the absolute lexical
  // path resolved against the caller's workdir (symlinks left unresolved).
  const representative = repositoryTargets.find(
    ({ policy }) => policy.canonical_runtime_allow !== CANONICAL_RUNTIME_ALLOWED,
  ) ?? repositoryTargets[0];
  return {
    repositoryTarget: representative.lexicalTarget,
    targetWorkdir,
    terminalResponse: "",
  };
}

function resolveExplicitTargetScope(targetPaths, scriptsDir, targetWorkdir) {
  const classifications = classifyExplicitTargets(targetPaths, scriptsDir, targetWorkdir);
  const deniedTarget = classifications.find(targetIsUnsafe);
  if (deniedTarget) {
    throw new Error(deniedTarget.policy.reason || "unsafe explicit target");
  }
  if (classifications.every(targetIsExternal)) {
    return { repositoryTarget: "", targetWorkdir, terminalResponse: EXTERNAL_TARGET_RESPONSE };
  }
  if (!classifications.some(targetIsRepositoryLocal)) {
    throw new Error("target scope is mixed or indeterminate");
  }
  return resolveRepositoryTargetScope(classifications);
}

function requirePreEditScript(scriptsDir) {
  const script = join(scriptsDir, "pre-edit-check.sh");
  if (!existsSync(script)) {
    throw new PreEditRequestError("pre-edit-check.sh not found — cannot verify git safety");
  }
  return script;
}

function requireTargetWorktree(requestedWorkdir) {
  const targetWorkdir = resolveGitWorktree(requestedWorkdir);
  if (!targetWorkdir) {
    throw new PreEditRequestError(
      `Pre-edit check exit 1: target workdir must resolve to an existing Git worktree\n${requestedWorkdir}\n${NON_WORKTREE_REMEDY}`,
    );
  }
  return targetWorkdir;
}

function normalizeTargetPaths(targetPaths) {
  if (!Array.isArray(targetPaths)) {
    throw new PreEditRequestError(explicitTargetFailure(new TypeError("targetPaths must be an array")));
  }
  return targetPaths;
}

function preparePreEditInvocation(args, scriptsDir) {
  const script = requirePreEditScript(scriptsDir);
  const requestedWorkdir = args.workdir || process.cwd();
  const targetWorkdir = requireTargetWorktree(requestedWorkdir);
  const targetPaths = normalizeTargetPaths(args.targetPaths === undefined ? [] : args.targetPaths);
  let targetScope = { repositoryTarget: "", targetWorkdir, terminalResponse: "" };
  try {
    if (targetPaths.length > 0) {
      targetScope = resolveExplicitTargetScope(targetPaths, scriptsDir, targetWorkdir);
    }
  } catch (error) {
    throw new PreEditRequestError(explicitTargetFailure(error));
  }
  return { script, ...targetScope };
}

/**
 * Resolve and validate a requested Git worktree path.
 * @param {string} requestedWorkdir
 * @returns {string}
 */
export function resolveGitWorktree(requestedWorkdir) {
  let targetWorkdir = "";
  try {
    const resolvedWorkdir = realpathSync(requestedWorkdir);
    if (statSync(resolvedWorkdir).isDirectory()) {
      const insideWorktree = execFileSync(
        "git",
        ["-C", resolvedWorkdir, "rev-parse", "--is-inside-work-tree"],
        {
          encoding: "utf-8",
          timeout: 5000,
          stdio: ["ignore", "pipe", "ignore"],
        },
      ).trim();
      if (insideWorktree === "true") targetWorkdir = resolvedWorkdir;
    }
  } catch {
    targetWorkdir = "";
  }
  return targetWorkdir;
}

/**
 * Create the pre-edit check tool.
 * @param {function} tool - OpenCode tool factory
 * @param {object} z - OpenCode tool schema helpers
 * @param {string} scriptsDir - Path to scripts directory
 * @param {number} [timeoutMs=120000] - Maximum check runtime
 * @param {object} [options]
 * @param {(sessionID: string) => Promise<{ parentID?: string } | undefined>} [options.getSession]
 *   Runtime session lookup used only to word an ownership refusal for a
 *   delegated child of the owning session (GH#40688); it never admits a write.
 * @returns {object} Tool definition
 */
export function createPreEditCheckTool(tool, z, scriptsDir, timeoutMs = 120000, options = {}) {
  return tool({
    description:
      'Run the pre-edit git safety check before modifying files. Returns exit code and guidance. Args: task (optional string for loop mode), workdir (optional target Git worktree), targetPaths (optional intended write paths)',
    args: {
      task: z.string().optional().describe('Optional task description for loop-mode worktree guidance'),
      workdir: z.string().optional().describe('Optional target Git worktree to validate'),
      targetPaths: z.array(z.string()).optional().describe('Optional intended write paths, resolved relative to workdir'),
    },
    async execute(args, context) {
      const normalizedArgs = args && typeof args === "object" ? args : {};
      let invocation;
      try {
        invocation = preparePreEditInvocation(normalizedArgs, scriptsDir);
      } catch (error) {
        return error instanceof PreEditRequestError ? error.message : explicitTargetFailure(error);
      }
      if (invocation.terminalResponse) return invocation.terminalResponse;
      const { script, targetWorkdir, repositoryTarget } = invocation;
      const taskArgs = repositoryTarget
        ? [...(normalizedArgs.task ? ["--loop-mode"] : []), "--file", repositoryTarget]
        : (normalizedArgs.task ? ["--loop-mode", "--task", normalizedArgs.task] : []);
      const result = await runPreEditCheck(script, taskArgs, targetWorkdir, timeoutMs, context);
      if (result.code === 0 && !result.timedOut && !result.error) {
        try {
          admitToolOwner({
            scriptsDir, input: { tool: "aidevops_pre_edit_check", sessionID: context?.sessionID || "" },
            output: { args: { cwd: targetWorkdir } }, bash: true,
          });
        } catch (error) {
          return `Pre-edit check exit 1: ${error.message}`;
        }
      }
      // GH#40688: the script's create_worktree/retry guidance is wrong for a
      // delegated child of the owner; the refusal itself stays unchanged.
      const childRefusal = await delegatedChildResponse(result, context, options.getSession);
      return childRefusal || formatPreEditCheckResult(result, timeoutMs);
    },
  });
}
