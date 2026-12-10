// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#42481: local-file toast bridge between the headless OpenCode V2 server
// plugin (`v2.mjs`) and the V2 TUI plugin (`v2-plugin/tui.mjs`). Mirrors the
// zero-round-trip local spool pattern used by `session-bus-store.mjs` and
// `tui-messages.mjs` because V2 server plugins have no `client.tui` RPC.

import { randomBytes } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export const TOAST_POLL_MS = 1000;
export const TOAST_TTL_MS = 120_000;
export const MAX_SPOOL_ENTRIES = 40;
const MAX_SEEN_IDS = 200;
const MAX_TITLE_CHARS = 160;
const MAX_MESSAGE_CHARS = 1000;
const SPOOL_FILENAME = "toasts.jsonl";
const VALID_VARIANTS = new Set(["info", "success", "warning", "error"]);

export function toastSpoolDir(env = process.env) {
  return env.AIDEVOPS_V2_TOAST_DIR
    || join(homedir(), ".aidevops", ".agent-workspace", "state", "v2-tui-toasts");
}

function sanitizeToastText(value, maxChars) {
  if (typeof value !== "string") return "";
  const cleaned = value
    .replace(/\r\n?/g, "\n")
    .replace(/[\u0000-\u0008\u000B-\u001F\u007F-\u009F]/g, "")
    .trim();
  return cleaned.length > maxChars ? `${cleaned.slice(0, maxChars - 1)}…` : cleaned;
}

function normalizeDuration(value) {
  const numeric = Number(value);
  return Number.isFinite(numeric) && numeric > 0 ? Math.min(Math.round(numeric), 60_000) : undefined;
}

export function normalizeToastPayload(input) {
  if (!input || typeof input !== "object") return null;
  const body = input.body && typeof input.body === "object" ? input.body : input;
  const title = sanitizeToastText(body.title, MAX_TITLE_CHARS);
  const message = sanitizeToastText(body.message, MAX_MESSAGE_CHARS);
  if (!title && !message) return null;
  const rawVariant = typeof body.variant === "string" ? body.variant.trim().toLowerCase() : "info";
  const variant = VALID_VARIANTS.has(rawVariant) ? rawVariant : "info";
  const duration = normalizeDuration(body.duration);
  const rawSession = input.sessionID ?? body.sessionID ?? "";
  const sessionID = typeof rawSession === "string" ? sanitizeToastText(rawSession, 160) : "";
  const toast = { message: message || title, variant };
  if (title) toast.title = title;
  if (duration !== undefined) toast.duration = duration;
  return { sessionID, toast };
}

function readSpoolEntries(spoolPath, cutoffMs) {
  if (!existsSync(spoolPath)) return [];
  const entries = [];
  for (const line of readFileSync(spoolPath, "utf8").split("\n")) {
    if (!line.trim()) continue;
    try {
      const parsed = JSON.parse(line);
      if (parsed && typeof parsed.id === "string" && Number(parsed.ts) >= cutoffMs && parsed.toast) {
        entries.push(parsed);
      }
    } catch { /* skip malformed lines */ }
  }
  return entries;
}

function writeSpoolAtomic(dir, spoolPath, entries) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tempPath = join(dir, `.toasts.${process.pid}.${randomBytes(4).toString("hex")}.tmp`);
  const content = entries.map((entry) => JSON.stringify(entry)).join("\n") + (entries.length ? "\n" : "");
  writeFileSync(tempPath, content, { encoding: "utf8", mode: 0o600 });
  try { chmodSync(tempPath, 0o600); } catch { /* best-effort */ }
  renameSync(tempPath, spoolPath);
}

export function enqueueV2TuiToast(input, {
  dir,
  env = process.env,
  now = Date.now,
  ttlMs = TOAST_TTL_MS,
  maxEntries = MAX_SPOOL_ENTRIES,
  randomId = () => randomBytes(8).toString("hex"),
} = {}) {
  const normalized = normalizeToastPayload(input);
  if (!normalized) return false;
  const targetDir = dir || toastSpoolDir(env);
  const spoolPath = join(targetDir, SPOOL_FILENAME);
  const ts = now();
  try {
    const existing = readSpoolEntries(spoolPath, ts - ttlMs);
    existing.push({ id: randomId(), ts, sessionID: normalized.sessionID, toast: normalized.toast });
    const bounded = existing.length > maxEntries ? existing.slice(-maxEntries) : existing;
    writeSpoolAtomic(targetDir, spoolPath, bounded);
    return true;
  } catch {
    return false;
  }
}

function matchesSessionScope(entrySessionID, activeSessionIDs) {
  if (!entrySessionID) return true;
  if (!activeSessionIDs || activeSessionIDs.size === 0) return false;
  return activeSessionIDs.has(entrySessionID);
}

function rememberSeen(seen, id) {
  seen.add(id);
  while (seen.size > MAX_SEEN_IDS) {
    seen.delete(seen.values().next().value);
  }
}

export function readPendingV2TuiToasts({
  dir,
  env = process.env,
  now = Date.now,
  ttlMs = TOAST_TTL_MS,
  seen = new Set(),
  activeSessionIDs = new Set(),
} = {}) {
  const spoolPath = join(dir || toastSpoolDir(env), SPOOL_FILENAME);
  let entries;
  try {
    entries = readSpoolEntries(spoolPath, now() - ttlMs);
  } catch {
    return [];
  }
  const pending = [];
  for (const entry of entries) {
    if (seen.has(entry.id) || !matchesSessionScope(entry.sessionID, activeSessionIDs)) continue;
    const normalized = normalizeToastPayload({ sessionID: entry.sessionID, body: entry.toast });
    if (!normalized) continue;
    rememberSeen(seen, entry.id);
    pending.push(normalized.toast);
  }
  return pending;
}

export function createV2TuiToastClient({ isHeadless = () => false, dir, env = process.env, now = Date.now } = {}) {
  return {
    async showToast(input) {
      if (typeof isHeadless === "function" && isHeadless()) return false;
      return enqueueV2TuiToast(input, { dir, env, now });
    },
  };
}
