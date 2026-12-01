// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

// GH#36698: process-scoped record of definite model-entitlement rejections,
// keyed by `provider/model` plus an opaque auth signature. A re-login or token
// change produces a new signature, so the old record no longer applies at once;
// otherwise the model is tried again after the TTL (a restored subscription
// becomes routable with no config change). Interactive re-probes cost one
// rejected request that same-tier failover absorbs, so this stays shorter than
// the headless 1h model backoff.
const DEFAULT_TTL_MS = 15 * 60 * 1000;
const MAX_RECORDS = 256;
const unavailable = new Map();

/**
 * Derive an opaque signature from an OpenAI OAuth access token. The token is
 * the single source both the request path and routing can read identically;
 * the ChatGPT account ID derives from it, so it adds no identity. Missing
 * credentials yield "", which never records or matches.
 */
export function openAIAuthSignature(access) {
  const token = String(access || "").replace(/^Bearer\s+/i, "").trim();
  return token ? createHash("sha256").update(`openai\n${token}`).digest("hex") : "";
}

/** Derive the auth signature for the credentials used by a request. */
export function authSignatureFromHeaders(headers) {
  const authorization = headers instanceof Headers
    ? headers.get("authorization")
    : headers?.authorization || headers?.Authorization;
  return openAIAuthSignature(authorization);
}

/** Remember a model rejection for one credential signature until its TTL expires. */
export function markModelUnavailable(model, authSignature, { ttlMs = DEFAULT_TTL_MS, now = Date.now() } = {}) {
  const candidate = String(model || "");
  const signature = String(authSignature || "");
  if (!candidate || !signature) return false;
  const key = `${candidate}\0${signature}`;
  unavailable.delete(key);
  unavailable.set(key, now + Math.max(0, Number(ttlMs) || DEFAULT_TTL_MS));
  while (unavailable.size > MAX_RECORDS) unavailable.delete(unavailable.keys().next().value);
  return true;
}

/** Check whether a model is unavailable for exactly this credential signature. */
export function isModelUnavailable(model, authSignature = "", now = Date.now()) {
  const candidate = String(model || "");
  const signature = String(authSignature || "");
  if (!candidate || !signature) return false;
  const key = `${candidate}\0${signature}`;
  const expiresAt = unavailable.get(key);
  if (!expiresAt) return false;
  if (expiresAt <= now) {
    unavailable.delete(key);
    return false;
  }
  return true;
}

// GH#40922: definite rejections are also persisted so a restarted OpenCode
// process does not route compaction to the rejected model again. Records hold
// only `provider/model`, the SHA-256 auth signature and an expiry; no tokens.
function persistedPath() {
  return process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE
    || join(homedir(), ".aidevops", ".agent-workspace", "state", "model-unavailability.json");
}

// One atomic JSON file per model/signature pair avoids a cross-process
// read-modify-write race: rejecting one model cannot erase another record.
function recordPath(model, signature) {
  const key = createHash("sha256").update(`${model}\0${signature}`).digest("hex");
  return join(`${persistedPath()}.d`, `${key}.json`);
}

function persistedExpiry(model, signature) {
  try {
    const parsed = JSON.parse(readFileSync(recordPath(model, signature), "utf8"));
    return parsed?.version === 1 && parsed.model === model && parsed.authSignature === signature
      && Number.isFinite(parsed.expiresAt) ? parsed.expiresAt : 0;
  } catch {
    return 0;
  }
}

/**
 * Persist one rejection (atomic write, best effort). Expired records never match
 * and are replaced on the next rejection of the same model/signature pair.
 * @returns {boolean} whether the record was written
 */
export function persistModelUnavailable(model, authSignature, { ttlMs = DEFAULT_TTL_MS, now = Date.now() } = {}) {
  const candidate = String(model || "");
  const signature = String(authSignature || "");
  if (!candidate || !/^[a-f0-9]{64}$/.test(signature)) return false;
  const path = recordPath(candidate, signature);
  const temp = `${path}.${randomUUID()}.tmp`;
  try {
    const expiresAt = now + Math.max(0, Number(ttlMs) || DEFAULT_TTL_MS);
    if (!Number.isFinite(expiresAt)) return false;
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    writeFileSync(temp, JSON.stringify({ version: 1, model: candidate, authSignature: signature, expiresAt }), { mode: 0o600, flag: "wx" });
    renameSync(temp, path);
    return true;
  } catch {
    try { unlinkSync(temp); } catch { /* temp file may not exist */ }
    return false;
  }
}

/** Check the in-memory and persisted stores for a rejection by this credential signature. */
export function isModelUnavailablePersisted(model, authSignature = "", now = Date.now()) {
  if (isModelUnavailable(model, authSignature, now)) return true;
  const candidate = String(model || "");
  const signature = String(authSignature || "");
  if (!candidate || !/^[a-f0-9]{64}$/.test(signature)) return false;
  return persistedExpiry(candidate, signature) > now;
}

/** Remove one model and credential pair from the unavailability store. */
export function clearModelUnavailable(model, authSignature = "") {
  const candidate = String(model || "");
  const signature = String(authSignature || "");
  return unavailable.delete(`${candidate}\0${signature}`);
}
