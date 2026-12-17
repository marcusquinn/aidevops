// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43224: OpenCode 2's built-in `opencode.tools` plugin tells the model to
// `tools.opencode.session.move` into any worktree it creates outside the
// current directory. aidevops worktrees always live outside the repository and
// are deleted after merge, so a moved session ends up rooted in a vanished
// directory and the client asks for a new one; work requested next would also
// start from the old PR branch instead of the repository root.
//
// Keep sessions at their launch directory (worktrees are targeted by absolute
// path and `workdir`), and return a root interactive session to the canonical
// repository root when its linked worktree has been removed anyway.

import { execFileSync } from "node:child_process";
import { existsSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";

export const SESSION_MOVE_TOOLS = new Set(["opencode_session_move", "opencode.session.move"]);
const RECOVERY_TOOLS = new Set(["shell", "bash", "opencode_worktree_remove", "opencode.worktree_remove"]);

// Matches both the Code Mode and the direct-tool wording of the runtime hint.
const RUNTIME_MOVE_HINT = /When you create a worktree outside the current working directory and intend to use it as your primary working directory, consider (?:using `execute` to call `tools\.opencode\.session\.move` and make|calling `opencode_session_move` to make) the worktree the session's working directory\./g;

export const SESSION_ROOT_RULE = "Linked worktrees (aidevops): keep this session at its launch directory. "
  + "Target a worktree with absolute file paths and the shell or apply_patch `workdir`; never move the session into it, "
  + "because cleanup deletes the worktree after merge and later work must start from the repository root.";

const GIT_ENV_OVERRIDES = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX"];

function gitEnv() {
  const env = { ...process.env };
  for (const name of GIT_ENV_OVERRIDES) delete env[name];
  return env;
}

export function runGit(directory, args) {
  try {
    return execFileSync("git", ["-C", directory, ...args], {
      encoding: "utf8", timeout: 3000, stdio: ["ignore", "pipe", "ignore"], env: gitEnv(),
    }).trim();
  } catch {
    return "";
  }
}

function realPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

/** Top-level, git dir and common dir for `directory`, or null outside Git. */
function checkoutLayout(directory, git) {
  if (!directory || !existsSync(directory)) return null;
  const [root, gitDir, commonDir] = git(directory, [
    "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir",
  ]).split("\n");
  return root && gitDir && commonDir ? { root, gitDir, commonDir } : null;
}

/**
 * Describe the linked worktree containing `directory`, or null when it is a
 * main checkout, a submodule, outside Git, or missing.
 * @returns {{ root: string, canonical: string } | null}
 */
export function linkedWorktreeInfo(directory, { git = runGit } = {}) {
  const layout = checkoutLayout(directory, git);
  if (!layout || layout.gitDir === layout.commonDir) return null;
  // A bare common directory has no checkout to return to.
  const canonical = basename(layout.commonDir) === ".git" ? dirname(layout.commonDir) : "";
  return { root: layout.root, canonical };
}

/** True only for the top level of a main (non-linked) checkout. */
export function isCanonicalCheckout(directory, { git = runGit } = {}) {
  const layout = checkoutLayout(directory, git);
  return Boolean(layout) && layout.gitDir === layout.commonDir
    && realPath(layout.root) === realPath(directory);
}

/** Resolve a `session.move` directory the way the runtime does (relative to the session, `~` expanded). */
export function resolveMoveDestination(requested, baseDirectory) {
  const raw = String(requested ?? "").trim();
  if (!raw) return "";
  const expanded = raw === "~" ? homedir() : raw.startsWith("~/") ? join(homedir(), raw.slice(2)) : raw;
  if (isAbsolute(expanded)) return resolve(expanded);
  return baseDirectory ? resolve(baseDirectory, expanded) : "";
}

export function sessionDirectory(info) {
  return String(info?.directory || info?.location?.directory || "");
}

/**
 * Replace the runtime's move-into-worktree hint in place and return the number
 * of hints found. Array length and untouched strings are preserved because
 * callers map the strings back onto typed system parts by index.
 */
export function rewriteSessionMoveHint(system) {
  if (!Array.isArray(system)) return 0;
  let found = 0;
  for (let index = 0; index < system.length; index += 1) {
    const text = system[index];
    if (typeof text !== "string") continue;
    let matched = false;
    const rewritten = text.replace(RUNTIME_MOVE_HINT, () => {
      matched = true;
      found += 1;
      return found === 1 ? SESSION_ROOT_RULE : "";
    });
    if (matched) system[index] = rewritten.trim() || SESSION_ROOT_RULE;
  }
  return found;
}

export function sessionMoveBlockMessage(worktreeRoot) {
  return `aidevops blocked moving this session into the linked worktree ${worktreeRoot}. `
    + "Keep the session at its launch directory: use absolute file paths and pass the worktree as `workdir` "
    + "to shell and apply_patch (reference/session.md). Cleanup deletes the worktree after merge, which would strand "
    + "the session, and new work from it would start inside an old PR branch instead of the repository root.";
}

/**
 * tool.execute.before guard: reject `session.move` into a linked worktree
 * unless the session already lives inside that same worktree (a session
 * launched there may still change subdirectory).
 */
export async function assertSessionMoveAllowed(event, { getSession, fallbackDirectory = "", git = runGit } = {}) {
  if (!SESSION_MOVE_TOOLS.has(event?.tool)) return;
  const input = event.input && typeof event.input === "object" ? event.input : {};
  let current = "";
  try {
    current = sessionDirectory(await getSession?.(input.sessionID || event.sessionID));
  } catch { /* fall back to the plugin location */ }
  const destination = resolveMoveDestination(input.directory, current || fallbackDirectory);
  const target = linkedWorktreeInfo(destination, { git });
  if (!target) return;
  if (linkedWorktreeInfo(current, { git })?.root === target.root) return;
  throw new Error(sessionMoveBlockMessage(target.root));
}

/**
 * Return a root interactive session to its canonical checkout once its
 * linked worktree directory has disappeared. The canonical root is remembered
 * while the directory still exists; the plugin's project directory is the
 * fallback after a restart. Headless workers are skipped: their retry path
 * rebinds sessions to a replacement worktree and must never land in a
 * canonical checkout.
 */
export function createSessionRootRecovery({
  getSession, moveSession, projectDirectory = "", isHeadless = () => false, log = () => {}, git = runGit,
} = {}) {
  const remembered = new Map();
  const attempted = new Set();

  async function returnToRoot(sessionID, directory, reason) {
    const key = `${sessionID}\u0000${directory}`;
    if (attempted.has(key)) return false;
    attempted.add(key);
    const cached = remembered.get(sessionID);
    const candidates = [cached?.directory === directory ? cached.canonical : "", projectDirectory];
    const target = candidates.find((candidate) => candidate && candidate !== directory
      && isCanonicalCheckout(candidate, { git }));
    if (!target) {
      log("WARN", `Session ${sessionID} directory ${directory} was removed; no canonical checkout found to return to`);
      return false;
    }
    try {
      await moveSession({ sessionID, directory: target, delivery: "steer" });
    } catch (error) {
      log("WARN", `Session ${sessionID} could not return to ${target}: ${error?.message || error}`);
      return false;
    }
    remembered.set(sessionID, { directory: target, canonical: "" });
    log("INFO", `Session ${sessionID} returned to ${target} after ${directory} was removed (${reason})`);
    return true;
  }

  /** Remember a live directory's canonical root, or recover from a removed one. */
  async function sync(sessionID, reason) {
    if (!sessionID || isHeadless()) return false;
    let info;
    try {
      info = await getSession(sessionID);
    } catch {
      return false;
    }
    if (!info || info.parentID || info.location?.workspaceID) return false;
    const directory = sessionDirectory(info);
    if (!directory) return false;
    if (!existsSync(directory)) return returnToRoot(sessionID, directory, reason);
    if (remembered.get(sessionID)?.directory !== directory) {
      remembered.set(sessionID, { directory, canonical: linkedWorktreeInfo(directory, { git })?.canonical || "" });
    }
    return false;
  }

  return {
    sync,
    async toolBefore(event) {
      if (RECOVERY_TOOLS.has(event?.tool)) await sync(event.sessionID, event.tool);
    },
    async toolAfter(event) {
      if (RECOVERY_TOOLS.has(event?.tool)) await sync(event.sessionID, event.tool);
    },
    async prompt(event) {
      await sync(event?.sessionID, "prompt");
    },
  };
}
