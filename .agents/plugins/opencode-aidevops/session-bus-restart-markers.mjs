// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Settings precedence, exclusive dedup markers, and marker retention
// for OpenCode V2 post-restart session recovery.

import { createHash } from "node:crypto";
import { lstatSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

import { ensureDir, listDir, pruneTemp } from "./session-bus-files.mjs";

const MARKER_DIRNAME = "restart-recovery";
const TRUE_VALUES = new Set(["1", "true", "yes", "on"]);
const FALSE_VALUES = new Set(["0", "false", "no", "off"]);

export function readRegularJson(path) {
  // #aidevops:trust-boundary: never follow symlinks for state or settings files.
  try {
    if (!lstatSync(path).isFile()) return null;
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && typeof parsed === "object" ? parsed : null;
  } catch {
    return null;
  }
}

function parseBoolEnv(raw) {
  if (typeof raw !== "string") return null;
  const normalized = raw.trim().toLowerCase();
  if (TRUE_VALUES.has(normalized)) return true;
  if (FALSE_VALUES.has(normalized)) return false;
  return null;
}

/**
 * Precedence: AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED > settings.json
 * `runtime.opencode.auto_resume_interrupted` > false (default).
 */
export function isAutoResumeInterruptedEnabled(env = process.env, home = homedir(), options = {}) {
  const fromEnv = parseBoolEnv(env?.AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED);
  if (fromEnv !== null) return fromEnv;
  const settingsFile = options.settingsFile || env?.AIDEVOPS_SETTINGS_FILE
    || join(home, ".config", "aidevops", "settings.json");
  return readRegularJson(settingsFile)?.runtime?.opencode?.auto_resume_interrupted === true;
}

function markerPath(root, restartId, sessionID) {
  const digest = createHash("sha256").update(`${restartId}\0${sessionID}`).digest("hex").slice(0, 32);
  return join(root, MARKER_DIRNAME, `${digest}.json`);
}

export function claimRecoveryMarker(root, restartId, sessionID, now) {
  const dir = join(root, MARKER_DIRNAME);
  try {
    if (lstatSync(dir).isSymbolicLink()) return false;
  } catch { /* directory does not exist yet */ }
  ensureDir(dir);
  const file = markerPath(root, restartId, sessionID);
  try {
    writeFileSync(
      file,
      `${JSON.stringify({ v: 1, restart_id: restartId, session_id: sessionID, created_ms: now })}\n`,
      { flag: "wx", mode: 0o600 },
    );
    return true;
  } catch {
    return false;
  }
}

/** Release an uncommitted recovery marker so a failed send stays retryable. */
export function releaseRecoveryMarker(root, restartId, sessionID) {
  const file = markerPath(root, restartId, sessionID);
  try {
    if (lstatSync(file).isFile()) rmSync(file, { force: true });
  } catch { /* already absent */ }
}

/** Remove restart-recovery dedup markers past the bus retention cutoff. */
export function pruneRestartRecoveryMarkers(root, cutoff) {
  let removed = 0;
  const dir = join(root, MARKER_DIRNAME);
  for (const name of listDir(dir)) {
    const file = join(dir, name);
    try {
      if (name.endsWith(".tmp")) pruneTemp(file);
      else if (statSync(file).mtimeMs < cutoff) {
        rmSync(file, { force: true });
        removed += 1;
      }
    } catch { /* removed concurrently */ }
  }
  return removed;
}
