// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Pure settings and predicates for reasoning-length-continue.mjs (GH#41002).

const DEFAULT_MAX_PER_HOUR = 3;
const MAX_PER_HOUR_LIMIT = 20;
const DISABLED_VALUES = new Set(["0", "false", "off", "no"]);

/** Skips where the session is still stopped and nothing else will resume it. */
export const UNRESOLVED_SKIP_REASONS = new Set([
  "identity_unknown", "lookup_failed", "messages_unavailable", "prompt_failed", "status_unknown",
]);

export const LENGTH_CONTINUE_TEXT = [
  "AIDEVOPS OUTPUT-BUDGET CONTINUE.",
  "Your previous step used its whole output budget on reasoning and produced no text or tool call, so the turn stopped.",
  "Continue the task now: take the next concrete step with a tool call, and keep reasoning brief.",
  "Do not repeat side effects that already completed; check current state first if unsure.",
].join("\n");

/** Resolve settings from the environment on every use. */
export function lengthContinueSettings(env = process.env) {
  const flag = String(env?.AIDEVOPS_LENGTH_CONTINUE ?? "").trim().toLowerCase();
  const parsed = Number.parseInt(String(env?.AIDEVOPS_LENGTH_CONTINUE_MAX_PER_HOUR ?? ""), 10);
  const maxPerHour = Number.isSafeInteger(parsed) && parsed > 0 ? Math.min(parsed, MAX_PER_HOUR_LIMIT) : DEFAULT_MAX_PER_HOUR;
  return { enabled: !DISABLED_VALUES.has(flag), maxPerHour };
}

/** True when this runtime continues reasoning-exhausted steps itself. */
export function lengthContinueEnabled(env = process.env) {
  return lengthContinueSettings(env).enabled;
}

/** Session ID carried by a session or message event, or "". */
export function sessionIDFrom(event) {
  const properties = event?.properties || {};
  return String([properties.sessionID, properties.info?.sessionID, properties.info?.id].find(Boolean) || "");
}

/** True when a stored message's parts hold no visible text and no completed tool. */
export function isEmptyOutput(parts) {
  if (!Array.isArray(parts)) return false;
  return !parts.some((part) => {
    if (part?.type === "text") return part.synthetic !== true && Boolean(String(part.text || "").trim());
    return part?.type === "tool" && part.state?.status === "completed";
  });
}

// Compaction summaries have their own overflow handling.
function isCompactionMessage(info) {
  return info.summary === true || info.mode === "compaction" || info.agent === "compaction";
}

function finishedByLength(info) {
  return info?.role === "assistant" && info.finish === "length";
}

/** True for a completed, error-free, non-compaction assistant message that hit the output limit. */
export function isLengthStop(info) {
  if (!finishedByLength(info) || info.error || !info.time?.completed) return false;
  return !isCompactionMessage(info);
}

/** Why the latest stored message rules out a continuation, or "" when it allows one. */
export function latestMessageSkipReason(messages, messageID) {
  if (!Array.isArray(messages)) return "messages_unavailable";
  const last = messages.at(-1);
  if (last?.info?.id !== messageID) return "superseded";
  return isEmptyOutput(last.parts) ? "" : "has_output";
}
