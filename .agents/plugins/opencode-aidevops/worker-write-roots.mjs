// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { execFileSync } from "child_process";
import { lstatSync, realpathSync } from "fs";
import { homedir } from "os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "path";
import { resolveTrustedExecutable } from "../../scripts/trusted-executable.mjs";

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

function pathIsWithin(candidate, parent) {
  const relation = relative(parent, candidate);
  return relation === "" || (relation !== ".." && !relation.startsWith(`..${sep}`) && !isAbsolute(relation));
}

// Resolve symlinks for the longest existing ancestor, then re-append the rest.
export function physicalPath(target) {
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

export function managedTempRoot(env) {
  return physicalPath(env.AIDEVOPS_TEMP_DIR || join(env.HOME || homedir(), ".aidevops", ".agent-workspace", "tmp"));
}

function allowedRoots(env) {
  return [env.WORKER_WORKTREE_PATH && physicalPath(env.WORKER_WORKTREE_PATH), managedTempRoot(env)].filter(Boolean);
}

export function workerIssue(env) {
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

export function isOutsideWorkerRoots(target, env) {
  const physical = physicalPath(target);
  if (allowedRoots(env).some((root) => pathIsWithin(physical, root))) return false;
  return !ownIssueWorktreeRoots(env).some((root) => pathIsWithin(physical, root));
}
