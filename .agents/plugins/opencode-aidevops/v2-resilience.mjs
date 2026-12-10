// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

/**
 * OpenCode 2 server-plugin resilience parity helpers (GH#35902):
 * - Compaction effort normalization via session.hook("compaction")
 * - Adaptive reasoning output-token headroom via session.hook("context")
 * - Bounded provider-overload retry extension via session.hook("retry")
 */

import { applyCompactionEffort } from "./compaction-effort.mjs";
import { isProviderOverloadError, overloadRetrySettings, sessionHash } from "./provider-overload-policy.mjs";

const HOST_BASE_RETRIES = 5;

function modelKey(ref) {
  const providerID = ref?.providerID || "";
  const id = ref?.id || ref?.modelID || "";
  return providerID && id ? `${providerID}/${id}` : "";
}

function recordCatalogModel(models, providerID, model) {
  if (!model?.id) return 0;
  models.set(`${providerID}/${model.id}`, {
    limit: model.limit ? { ...model.limit } : undefined,
    variants: model.variants && typeof model.variants === "object" ? model.variants : undefined,
  });
  return 1;
}

function captureProviderRecord(models, record) {
  const providerID = record?.provider?.id || "";
  if (!providerID || !record?.models) return 0;
  let count = 0;
  for (const model of record.models.values()) {
    count += recordCatalogModel(models, providerID, model);
  }
  return count;
}

function captureCatalog(models, editor) {
  if (typeof editor?.provider?.list !== "function") return 0;
  let count = 0;
  for (const record of editor.provider.list()) {
    count += captureProviderRecord(models, record);
  }
  return count;
}

function enrichCatalogModel(models, ref) {
  if (!ref || typeof ref !== "object") return ref;
  const cached = models.get(modelKey(ref));
  return {
    ...cached,
    ...ref,
    id: ref.id || ref.modelID || "",
    modelID: ref.modelID || ref.id || "",
    limit: ref.limit || cached?.limit,
    variants: ref.variants || cached?.variants,
  };
}

/** Lightweight snapshot of provider model limits and variants from catalog.transform. */
export function createV2CatalogSnapshot() {
  const models = new Map();
  return {
    capture: (editor) => captureCatalog(models, editor),
    enrichModel: (ref) => enrichCatalogModel(models, ref),
  };
}

/** Apply configured compaction effort to a V2 compaction hook event's options. */
export function applyV2CompactionEffort(event, routing, catalog, { env = process.env, log } = {}) {
  if (!event?.options || typeof event.options !== "object") return null;
  const model = catalog ? catalog.enrichModel(event.model) : event.model;
  return applyCompactionEffort(
    { agent: "compaction", model },
    { options: event.options },
    routing,
    { env, log },
  );
}

/** Apply adaptive high-effort reasoning output headroom to a V2 context event. */
export function applyV2ReasoningOutputBudget(event, budgetGuard, catalog) {
  if (!budgetGuard || !event?.options || typeof event.options !== "object") return null;
  const model = catalog ? catalog.enrichModel(event.model) : event.model;
  const output = {
    options: event.options,
    get maxOutputTokens() {
      return event.options.maxOutputTokens;
    },
    set maxOutputTokens(value) {
      event.options.maxOutputTokens = value;
    },
  };
  return budgetGuard.apply(
    { agent: event.agent, model, sessionID: event.sessionID },
    output,
  );
}

/** Normalize V2 SessionError shapes into the V1 error contract used by overload policy. */
export function normalizeV2RetryError(error) {
  if (!error || typeof error !== "object") return null;
  const rawName = String(error.name || error._tag || "");
  const name = rawName === "APIError" || rawName === "UnknownError"
    ? rawName
    : (error.statusCode !== undefined || error.data?.statusCode !== undefined ? "APIError" : "UnknownError");
  const data = error.data && typeof error.data === "object"
    ? error.data
    : {
        statusCode: error.statusCode ?? error.status,
        message: error.message,
        responseBody: error.responseBody ?? error.body,
      };
  return { name, data };
}

function isValidRetryAttempt(attempt, maxTotal) {
  return Number.isSafeInteger(attempt) && attempt >= 1 && attempt <= maxTotal;
}

function isEligibleOverloadRetry(event, isHeadless, settings, maxTotal) {
  if (!settings.enabled || event?.decision?.retry !== false) return false;
  if (typeof isHeadless === "function" && isHeadless()) return false;
  if (!isValidRetryAttempt(Number(event?.attempt || 0), maxTotal)) return false;
  return isProviderOverloadError(normalizeV2RetryError(event.error));
}

function emitOverloadToast(client, sessionID, title, message, variant) {
  void client?.tui?.showToast?.({ sessionID, body: { title, message, variant, duration: 10000 } });
}

/**
 * Extend retries in V2's native session.hook("retry") when the host stops
 * retrying a transient provider overload (HTTP 529 / overloaded_error) in an
 * interactive session.
 */
export function applyV2OverloadRetry(event, { isHeadless = () => false, env = process.env, log, client } = {}) {
  const settings = overloadRetrySettings(env);
  const maxTotal = HOST_BASE_RETRIES + settings.maxAttempts;
  const attempt = Number(event?.attempt || 0);
  if (!isEligibleOverloadRetry(event, isHeadless, settings, maxTotal)) {
    if (
      settings.enabled
      && event?.decision?.retry === false
      && !(typeof isHeadless === "function" && isHeadless())
      && attempt > maxTotal
      && isProviderOverloadError(normalizeV2RetryError(event.error))
    ) {
      emitOverloadToast(client, event.sessionID, "Provider overloaded", `Overload retry limit reached (${maxTotal} attempts).`, "error");
    }
    return false;
  }
  event.decision = { retry: true, delay: settings.delayMs };
  const delaySec = Math.round(settings.delayMs / 1000);
  const sid = sessionHash(event.sessionID || "");
  log?.("INFO", `[provider-overload-retry] V2 retry ${attempt}/${maxTotal} in ${delaySec}s (${sid})`);
  emitOverloadToast(client, event.sessionID, "Provider overloaded", `Retrying attempt ${attempt}/${maxTotal} in ${delaySec}s.`, "warning");
  return true;
}
