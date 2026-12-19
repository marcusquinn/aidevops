// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { prepareRuntimePayload } from "../../scripts/runtime-events.mjs";

export function validHttpStatus(raw) {
  const value = Number(raw);
  return Number.isInteger(value) && value >= 100 && value <= 599 ? value : null;
}

export function errorTypeFrom(error) {
  return error?.name || error?.type || null;
}

export function safeErrorMessage(error) {
  const raw = error?.data?.message || error?.message;
  if (typeof raw !== "string" || !raw.trim()) return null;
  const trimmed = raw.trim().slice(0, 512);
  return prepareRuntimePayload({ reason: trimmed }, { redactPaths: true, strictTopLevel: true }).value.reason || null;
}

export function retryObservation(properties, providerError, errorType) {
  const attempt = Number.isInteger(properties.attempt) ? properties.attempt : null;
  const at = Number.isFinite(properties.at) ? properties.at : null;
  if (attempt === null && at === null) return null;
  const created = Number.isFinite(properties.created) ? properties.created : null;
  const delayMs = at !== null && created !== null ? Math.max(0, Math.round(at - created)) : null;
  return {
    attempt,
    scheduled_at: at !== null ? new Date(at).toISOString() : null,
    delay_ms: delayMs,
    status_code: providerError?.status_code ?? null,
    error_type: errorType,
  };
}

export function claimRuntimeEventId(recordedSet, dbPath, properties) {
  const eventId = typeof properties.eventID === "string" && properties.eventID.trim()
    ? properties.eventID.trim() : undefined;
  if (!eventId) return { eventId: undefined, duplicate: false };
  const dedupeKey = `${dbPath}:${eventId}`;
  if (recordedSet.has(dedupeKey)) return { eventId, duplicate: true };
  recordedSet.add(dedupeKey);
  if (recordedSet.size > 10000) {
    Array.from(recordedSet).slice(0, 5000).forEach((id) => recordedSet.delete(id));
  }
  return { eventId, duplicate: false };
}

export function attachRuntimeObservations(payload, additionalPayload, providerError, retryObs) {
  if (!providerError && !retryObs) return;
  payload.observation = {
    ...(additionalPayload.observation || {}),
    ...(providerError && { provider_error: providerError }),
    ...(retryObs && { retry: retryObs }),
  };
}

export function splitRouteModel(routeValue) {
  const route = String(routeValue || "");
  const sep = route.indexOf("/");
  return {
    routeProvider: sep > 0 ? route.slice(0, sep) : null,
    routeModel: sep > 0 ? route.slice(sep + 1) : route || null,
  };
}

function requestIdentityFromBody(body) {
  if (typeof body !== "string" || !body.trim().startsWith("{")) return {};
  try {
    const parsed = JSON.parse(body);
    const candidate = parsed?.request_id || parsed?.requestId || parsed?.error?.request_id;
    if (typeof candidate === "string" && /^[A-Za-z0-9._:-]{1,256}$/.test(candidate.trim())) {
      return { request_id: candidate.trim(), request_id_source: "response_body" };
    }
  } catch { /* ignore non-JSON */ }
  return {};
}

function classifyV2Error(status, bodyKind, message, errorType) {
  let classification = "provider_error";
  if (status === 403 && (bodyKind === "html" || /gateway|proxy/.test(message))) {
    classification = "gateway_denied";
  } else if (status === 403) {
    classification = "access_denied";
  } else if (status === 401 || errorType === "provider.auth") {
    classification = "authentication_failed";
  } else if (status === 429 || /^provider\..*limit$/.test(errorType)) {
    classification = "rate_limited";
  } else if (errorType === "provider.content-filter") {
    classification = "content_filtered";
  } else if (status !== null && status >= 500) {
    classification = "provider_unavailable";
  }
  return classification;
}

/** Normalize OpenCode V2 Session.StructuredError into provider-neutral diagnostics. */
export function normalizeV2ProviderError(error, { responseBodyKind, requestIdentity, endpointOrigin }) {
  if (typeof error?.type !== "string" || !error.type) return null;
  const status = validHttpStatus(error.status ?? error.statusCode);
  if (!error.type.startsWith("provider.") && status === null) return null;
  const rawBody = error.response?.body ?? error.responseBody;
  const bodyKind = responseBodyKind(rawBody);
  const message = String(error.message || "").toLowerCase();
  const headerIdentity = requestIdentity(error.responseHeaders);
  const identity = Object.keys(headerIdentity).length > 0 ? headerIdentity : requestIdentityFromBody(rawBody);
  const isRetryable = error.isRetryable === true || Number.isFinite(error.retryAfterMs)
    || status === 429 || (status !== null && status >= 500);
  return {
    classification: classifyV2Error(status, bodyKind, message, error.type),
    status_code: status,
    response_body_kind: bodyKind,
    is_retryable: isRetryable,
    endpoint_origin: endpointOrigin(error.metadata),
    ...(Number.isFinite(error.retryAfterMs) && { retry_after_ms: Math.round(error.retryAfterMs) }),
    ...identity,
  };
}
