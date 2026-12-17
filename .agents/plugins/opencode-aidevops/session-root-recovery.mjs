// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43224: return a root interactive session to its canonical checkout once
// its linked worktree directory has been removed (merged PR cleanup), so the
// client never has to ask for a new working directory and new work starts
// from the repository root. The canonical root is remembered while the
// directory still exists; the plugin's project directory is the fallback
// after a restart. Headless workers are skipped: their retry path rebinds
// sessions to a replacement worktree and must never land in a canonical
// checkout.

import { existsSync } from "node:fs";
import { isCanonicalCheckout, linkedWorktreeInfo, runGit, sessionDirectory } from "./session-move-guard.mjs";

const RECOVERY_TOOLS = new Set(["shell", "bash", "opencode_worktree_remove", "opencode.worktree_remove"]);

function isRootSession(info) {
  return Boolean(info) && !info.parentID && !info.location?.workspaceID;
}

/** Run an operation that may throw synchronously or reject; resolve to its error, if any. */
async function settle(operation) {
  try {
    await operation();
  } catch (error) {
    return error || new Error("unknown failure");
  }
  return null;
}

export class SessionRootRecovery {
  #remembered = new Map();
  #attempted = new Set();

  constructor(options = {}) {
    this.options = { projectDirectory: "", isHeadless: () => false, log: () => {}, git: runGit, ...options };
  }

  /** Directory of a root interactive session, or "" when recovery does not apply. */
  async #rootDirectory(sessionID) {
    if (!sessionID || this.options.isHeadless()) return "";
    let info = null;
    await settle(async () => { info = await this.options.getSession(sessionID); });
    return isRootSession(info) ? sessionDirectory(info) : "";
  }

  #remember(sessionID, directory) {
    if (this.#remembered.get(sessionID)?.directory === directory) return;
    const canonical = linkedWorktreeInfo(directory, { git: this.options.git })?.canonical || "";
    this.#remembered.set(sessionID, { directory, canonical });
  }

  /** Attempt each removed directory once, so a failed move is not retried every tool call. */
  #firstAttempt(sessionID, directory) {
    const key = `${sessionID}\u0000${directory}`;
    const first = !this.#attempted.has(key);
    this.#attempted.add(key);
    return first;
  }

  #canonicalTarget(sessionID, directory) {
    const cached = this.#remembered.get(sessionID);
    const candidates = [cached?.directory === directory ? cached.canonical : "", this.options.projectDirectory];
    return candidates.find((candidate) => candidate && candidate !== directory
      && isCanonicalCheckout(candidate, { git: this.options.git })) || "";
  }

  async #returnToRoot(sessionID, directory, reason) {
    const { log, moveSession } = this.options;
    const target = this.#canonicalTarget(sessionID, directory);
    const error = target ? await settle(() => moveSession({ sessionID, directory: target, delivery: "steer" })) : null;
    if (!target) {
      log("WARN", `Session ${sessionID} directory ${directory} was removed; no canonical checkout found to return to`);
    } else if (error) {
      log("WARN", `Session ${sessionID} could not return to ${target}: ${error.message || error}`);
    } else {
      this.#remembered.set(sessionID, { directory: target, canonical: "" });
      log("INFO", `Session ${sessionID} returned to ${target} after ${directory} was removed (${reason})`);
    }
    return Boolean(target) && !error;
  }

  /** Remember a live directory's canonical root, or recover from a removed one. */
  async sync(sessionID, reason) {
    const directory = await this.#rootDirectory(sessionID);
    if (directory && existsSync(directory)) {
      this.#remember(sessionID, directory);
    } else if (directory && this.#firstAttempt(sessionID, directory)) {
      return this.#returnToRoot(sessionID, directory, reason);
    }
    return false;
  }

  async toolBefore(event) {
    if (RECOVERY_TOOLS.has(event?.tool)) await this.sync(event.sessionID, event.tool);
  }

  async toolAfter(event) {
    if (RECOVERY_TOOLS.has(event?.tool)) await this.sync(event.sessionID, event.tool);
  }

  async prompt(event) {
    await this.sync(event?.sessionID, "prompt");
  }
}

export function createSessionRootRecovery(options) {
  return new SessionRootRecovery(options);
}
