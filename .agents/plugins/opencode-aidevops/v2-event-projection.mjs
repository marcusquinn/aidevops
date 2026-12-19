// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

export const OBSERVED_LIFECYCLE_RE = /^session\.(?:created|deleted|execution\.|compaction\.|retry\.|error|.*\.(?:failed|cancelled|retry))/;
const EMPTY_TOKENS = Object.freeze({ input: 0, output: 0, reasoning: 0, cache: { read: 0, write: 0 }, total: 0 });

// V2 reports disjoint counters, usually without V1's total.
export function completionTokens(tokens) {
  if (!tokens || typeof tokens !== "object") return { ...EMPTY_TOKENS, cache: { ...EMPTY_TOKENS.cache } };
  const { input, output, reasoning, cache, total } = tokens;
  const measured = [input, output, reasoning, cache?.read, cache?.write]
    .reduce((sum, count) => sum + (Number.isFinite(count) ? count : 0), 0);
  return { ...tokens, total: total ?? measured };
}

function nonEmptyString(value) {
  return typeof value === "string" && value ? value : undefined;
}

function sanitizedErrorStatus(error) {
  const status = Number(error.status ?? error.statusCode ?? error.data?.statusCode);
  return Number.isInteger(status) && status >= 100 && status <= 599 ? status : undefined;
}

function sanitizedErrorCore(error) {
  const out = {};
  const name = nonEmptyString(error.name);
  const type = nonEmptyString(error.type);
  const message = nonEmptyString(error.message)?.trim().slice(0, 512);
  if (name) out.name = name;
  if (type) out.type = type;
  if (message) out.message = message;
  return out;
}

export function sanitizeV2Error(error) {
  if (!error || typeof error !== "object") return undefined;
  const out = sanitizedErrorCore(error);
  const status = sanitizedErrorStatus(error);
  if (status !== undefined) out.status = status;
  if (Number.isFinite(error.retryAfterMs)) out.retryAfterMs = error.retryAfterMs;
  if (error.isRetryable === true) out.isRetryable = true;
  if (typeof error.response?.body === "string") out.response = { body: error.response.body };
  if (error.data && typeof error.data === "object") out.data = error.data;
  return Object.keys(out).length > 0 ? out : undefined;
}

export function sanitizeV2Model(model) {
  if (!model || typeof model !== "object") return undefined;
  const providerID = typeof model.providerID === "string" ? model.providerID : "";
  const id = typeof model.id === "string" ? model.id : (typeof model.modelID === "string" ? model.modelID : "");
  if (!providerID && !id) return undefined;
  return {
    ...(providerID && { providerID }),
    ...(id && { id }),
    ...(typeof model.variant === "string" && model.variant && { variant: model.variant }),
  };
}

export function v2EventId(event) {
  if (typeof event?.id === "string" && event.id.trim()) return `opencode:${event.id.trim()}`;
  if (!Number.isFinite(event?.created)) return undefined;
  const d = event?.data;
  const parts = [event?.type, d?.sessionID, d?.assistantMessageID, d?.attempt, event.created]
    .filter((value) => value !== undefined && value !== null && value !== "");
  return parts.length >= 3 ? `opencode:${parts.join(":")}` : undefined;
}

export function projectV2Properties(event, fallbackModel) {
  const data = event?.data || {};
  const sessionID = data.sessionID;
  const model = sanitizeV2Model(data.model) || fallbackModel;
  const error = sanitizeV2Error(data.error);
  const eventID = v2EventId(event);
  return {
    sessionID,
    ...(data.assistantMessageID && { id: data.assistantMessageID, assistantMessageID: data.assistantMessageID }),
    ...(eventID && { eventID }),
    ...(model && { model }),
    ...(error && { error }),
    ...(typeof data.finish === "string" && data.finish && { finish: data.finish }),
    ...(Number.isInteger(data.attempt) && { attempt: data.attempt }),
    ...(Number.isFinite(data.at) && { at: data.at }),
    ...(Number.isFinite(event?.created) && { created: event.created }),
  };
}

export function consumeV2FailedStep(event, started, key, fallbackModel) {
  const begin = started.get(key);
  started.delete(key);
  const data = event?.data;
  const model = sanitizeV2Model(begin?.data?.model) || sanitizeV2Model(data?.model) || fallbackModel;
  if (!data?.sessionID || !data?.assistantMessageID || !model?.id) return null;
  const completed = Number.isFinite(event?.created) ? event.created : Date.now();
  const created = Number.isFinite(begin?.created) ? begin.created : completed;
  const error = sanitizeV2Error(data.error);
  return {
    type: "message.updated",
    failedStep: true,
    observedRouting: begin?.observedRouting,
    properties: {
      info: {
        id: data.assistantMessageID,
        sessionID: data.sessionID,
        role: "assistant",
        providerID: model.providerID || null,
        modelID: model.id,
        agent: begin?.data?.agent || data.agent || null,
        variant: model.variant || null,
        tokens: completionTokens(data.tokens),
        cost: Number.isFinite(data.cost) ? data.cost : 0,
        finish: data.finish || "error",
        ...(error && { error }),
        time: { created, completed },
      },
    },
  };
}

export function resolveModelFromCallback(resolveSessionModel, sessionID) {
  const route = String(resolveSessionModel?.(sessionID) || "");
  if (!route) return undefined;
  const sep = route.indexOf("/");
  return sep > 0
    ? { providerID: route.slice(0, sep), id: route.slice(sep + 1) }
    : { id: route };
}
