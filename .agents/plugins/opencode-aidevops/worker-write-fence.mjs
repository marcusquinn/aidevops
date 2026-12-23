// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Headless workers read widely but write only inside their own worktree,
// managed temp, and linked worktrees enrolled for their own dispatched issue
// by this runtime (GH#43625). Other sibling worktrees are read-only (GH#35139).

import { execFileSync } from "child_process";
import { lstatSync, realpathSync } from "fs";
import { homedir } from "os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "path";
import { resolveTrustedExecutable } from "../../scripts/trusted-executable.mjs";
import { isHeadless } from "./proxy-lifecycle.mjs";
import { assertWorkerPushTarget } from "./worker-push-fence.mjs";

const PYTHON_BINARY = resolveTrustedExecutable("python3");
// Read-only lookup of the owner rows `worktree-helper.sh add --issue N` writes
// (shared-worktree-registry-owner.py). Any failure exits nonzero: fail closed.
const OWNER_ROWS_SCRIPT = [
  "import json, pathlib, sqlite3, sys",
  "uri = pathlib.Path(sys.argv[1]).resolve().as_uri() + '?mode=ro'",
  "with sqlite3.connect(uri, uri=True, timeout=5) as db:",
  "    rows = db.execute(\"SELECT worktree_path, CAST(owner_pid AS TEXT), COALESCE(owner_session, '') \"",
  "                      \"FROM worktree_owners WHERE task_id = ?\", (sys.argv[2],)).fetchall()",
  "print(json.dumps([[str(path or ''), str(pid or ''), str(session or '')] for path, pid, session in rows]))",
].join("\n");

// Stable prefix; fenceMessage() appends the target and the accepted roots.
export const SIBLING_WORKTREE_MESSAGE =
  "BLOCKED: Sibling worktrees are read-only for workers.";

const MUTATING_GIT_VERBS = new Set([
  "add", "commit", "checkout", "switch", "reset", "restore", "stash", "clean",
  "merge", "rebase", "push", "rm", "mv", "cherry-pick", "revert", "apply", "am",
]);
const MUTATING_WORKTREE_SUBCOMMANDS = new Set(["remove", "move", "prune", "add"]);
// Git options that consume the following token as a value.
const GIT_VALUE_OPTIONS = new Set(["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"]);

function pathIsWithin(candidate, parent) {
  const relation = relative(parent, candidate);
  return relation === "" || (relation !== ".." && !relation.startsWith(`..${sep}`) && !isAbsolute(relation));
}

// Resolve symlinks for the longest existing ancestor, then re-append the rest.
function physicalPath(target) {
  let current = resolve(target);
  const tail = [];
  for (;;) {
    try {
      return join(realpathSync(current), ...tail.reverse());
    } catch {
      const parent = dirname(current);
      if (parent === current) return resolve(target);
      tail.push(current.slice(parent.length).replace(/^[\\/]+/, ""));
      current = parent;
    }
  }
}

function managedTempRoot(env) {
  return physicalPath(env.AIDEVOPS_TEMP_DIR || join(env.HOME || homedir(), ".aidevops", ".agent-workspace", "tmp"));
}

function allowedRoots(env) {
  return [env.WORKER_WORKTREE_PATH && physicalPath(env.WORKER_WORKTREE_PATH), managedTempRoot(env)].filter(Boolean);
}

function workerIssue(env) {
  const issue = String(env.WORKER_ISSUE_NUMBER || "");
  return /^[1-9][0-9]*$/.test(issue) ? issue : "";
}

function registryDatabase(env) {
  return env.WORKTREE_REGISTRY_DB || join(
    env.WORKTREE_REGISTRY_DIR || join(env.HOME || homedir(), ".aidevops", ".agent-workspace"),
    "worktree-registry.db",
  );
}

function isLinkedWorktree(root) {
  try {
    // A linked worktree has a `.git` file; a canonical checkout has a directory.
    return lstatSync(join(root, ".git")).isFile();
  } catch {
    return false;
  }
}

// GH#43625: a linked worktree whose registry owner row records this worker's
// dispatched issue AND this runtime (owner PID, or the runtime's own session)
// is part of the worker's own checkout set, e.g. an issue-scoped data-branch
// checkout from `worktree-helper.sh add <branch> --issue N`. Rows for another
// issue or another owner stay sibling worktrees. Lookup failure fails closed.
// #aidevops:trust-boundary — issue, PID and session come from this runtime's
// environment and process, never from tool arguments or the registry alone.
function ownIssueWorktreeRoots(env) {
  const issue = workerIssue(env);
  if (!issue || !PYTHON_BINARY) return [];
  const ownerPID = String(process.pid);
  const session = String(env.OPENCODE_SESSION_ID || env.AIDEVOPS_OPENCODE_SESSION_ID || "");
  let rows;
  try {
    rows = JSON.parse(execFileSync(PYTHON_BINARY, ["-c", OWNER_ROWS_SCRIPT, registryDatabase(env), issue], {
      encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10000,
    }));
  } catch {
    return [];
  }
  if (!Array.isArray(rows)) return [];
  const workerRoot = env.WORKER_WORKTREE_PATH ? physicalPath(env.WORKER_WORKTREE_PATH) : "";
  return rows
    .filter((row) => Array.isArray(row) && typeof row[0] === "string" && isAbsolute(row[0]))
    .filter(([, pid, owner]) => pid === ownerPID || (Boolean(session) && owner === session))
    .map(([path]) => physicalPath(path))
    // Never widen to an ancestor of the worker's own worktree.
    .filter((root) => isLinkedWorktree(root) && !(workerRoot && pathIsWithin(workerRoot, root)));
}

// Name every accepted root: a block that only pointed at the worktree sent
// private scratch work into Git, where repository tools refuse it (GH#35495).
function fenceMessage(label, target, env) {
  const issue = workerIssue(env);
  const enrolled = issue
    ? `, AIDEVOPS_TEMP_DIR (${managedTempRoot(env)}), or a linked worktree this worker enrolled for issue #${issue} `
      + `(worktree-helper.sh add <branch> --issue ${issue}). `
    : ` or AIDEVOPS_TEMP_DIR (${managedTempRoot(env)}). `;
  return `${SIBLING_WORKTREE_MESSAGE} ${label}: ${target} is outside the worker write roots. `
    + `Workers write only inside their own worktree (${physicalPath(env.WORKER_WORKTREE_PATH)})${enrolled}`
    + "Copy repository files into the worktree; "
    + "put scratch or private artifacts in a new 0700 subdirectory of AIDEVOPS_TEMP_DIR.";
}

function workerFenceActive(env) {
  return isHeadless() && Boolean(env.WORKER_WORKTREE_PATH);
}

function isOutsideWorkerRoots(target, env) {
  const physical = physicalPath(target);
  if (allowedRoots(env).some((root) => pathIsWithin(physical, root))) return false;
  return !ownIssueWorktreeRoots(env).some((root) => pathIsWithin(physical, root));
}

export function assertWorkerWritePaths(paths, env = process.env) {
  if (!workerFenceActive(env)) return;
  for (const target of paths) {
    if (target && isOutsideWorkerRoots(target, env)) {
      throw new Error(fenceMessage("Target", target, env));
    }
  }
}

export function patchTargetPaths(patchText, cwd) {
  const text = typeof patchText === "string" ? patchText : "";
  const paths = [...text.matchAll(/^\*\*\* (?:Update|Delete|Add) File: (.+)$/gm)]
    .map((match) => resolve(cwd, match[1].trim()));
  for (const move of text.matchAll(/^\*\*\* Move to: (.+)$/gm)) paths.push(resolve(cwd, move[1].trim()));
  return paths;
}

function unquote(token) {
  return token.replace(/^(["'])(.*)\1$/, "$2");
}

function segmentGitTarget(tokens, cwd) {
  let dir = cwd;
  let index = 1;
  let verb = "";
  while (index < tokens.length) {
    const token = tokens[index];
    if (GIT_VALUE_OPTIONS.has(token)) {
      if (token === "-C" || token === "--git-dir" || token === "--work-tree") {
        dir = resolve(dir, tokens[index + 1] || "");
      }
      index += 2;
    } else if (/^--(?:git-dir|work-tree)=/.test(token)) {
      dir = resolve(dir, token.split("=").slice(1).join("="));
      index += 1;
    } else if (token.startsWith("-")) {
      index += 1;
    } else {
      verb = token;
      break;
    }
  }
  const rest = tokens.slice(index + 1);
  const mutating = MUTATING_GIT_VERBS.has(verb)
    || (verb === "worktree" && MUTATING_WORKTREE_SUBCOMMANDS.has(rest[0]));
  return { dir, mutating, verb, rest };
}


// GH#36608: push destinations are fenced in worker-push-fence.mjs.
export function assertWorkerGitTargets(command, cwd, env = process.env) {
  if (!workerFenceActive(env) || typeof command !== "string" || !command) return;
  let current = resolve(cwd || process.cwd());
  for (const segment of command.split(/&&|\|\||[;|\n]/)) {
    const tokens = segment.trim().split(/\s+/).filter(Boolean).map(unquote);
    if (tokens[0] === "cd" && tokens[1]) {
      current = resolve(current, tokens[1]);
    } else if (tokens[0] === "git") {
      const { dir, mutating, verb, rest } = segmentGitTarget(tokens, current);
      if (mutating && isOutsideWorkerRoots(dir, env)) {
        throw new Error(fenceMessage("Git target", dir, env));
      }
      if (verb === "push") assertWorkerPushTarget(rest, dir, env);
    }
  }
}
