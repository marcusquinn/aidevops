// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// ---------------------------------------------------------------------------
// GH#35902: OpenCode 2 text-completion bridge, checkpoint repetition collapse,
// and V2 message-shape adapters shared by v2.mjs and v2-compaction-loop-guard.
// ---------------------------------------------------------------------------

import { collapseRepetitions, LOOP_DEFAULTS } from "./compaction-loop-detect.mjs";
import { CHECKPOINT_PREFIX } from "./compaction-replay-v2.mjs";

const SUMMARY_OPEN = "<summary>";
const SUMMARY_CLOSE = "</summary>";

function errorText(error) {
  return String(error?.message ?? error).slice(0, 200);
}

function isCheckpointText(text) {
  return typeof text === "string" && text.trimStart().startsWith(CHECKPOINT_PREFIX);
}

function collapseCheckpointText(text, detectOptions) {
  if (!isCheckpointText(text)) return null;
  const openIdx = text.indexOf(SUMMARY_OPEN);
  const bodyStart = openIdx >= 0 ? openIdx + SUMMARY_OPEN.length : -1;
  const closeIdx = bodyStart >= 0 ? text.indexOf(SUMMARY_CLOSE, bodyStart) : -1;
  const target = closeIdx > bodyStart ? text.slice(bodyStart, closeIdx) : text;
  const collapsed = collapseRepetitions(target, detectOptions);
  if (!collapsed.runs) return null;
  const nextText = closeIdx > bodyStart
    ? `${text.slice(0, bodyStart)}${collapsed.text}${text.slice(closeIdx)}`
    : collapsed.text;
  return { text: nextText, runs: collapsed.runs, removed: collapsed.removed };
}

function collapseMessageParts(message, detectOptions) {
  if (typeof message?.content === "string") {
    const res = collapseCheckpointText(message.content, detectOptions);
    if (!res) return { changed: false, runs: 0, removed: 0 };
    message.content = res.text;
    return { changed: true, runs: res.runs, removed: res.removed };
  }
  if (!Array.isArray(message?.content)) return { changed: false, runs: 0, removed: 0 };
  let runs = 0;
  let removed = 0;
  for (const part of message.content) {
    if (part?.type !== "text") continue;
    const res = collapseCheckpointText(part.text, detectOptions);
    if (!res) continue;
    part.text = res.text;
    runs += res.runs;
    removed += res.removed;
  }
  return { changed: runs > 0, runs, removed };
}

/**
 * Collapse repeated summarizer runs inside V2 `<conversation-checkpoint>`
 * messages in place before a model request is sent.
 */
export function collapseV2CheckpointRepetitions(messages, detectOptions = LOOP_DEFAULTS) {
  const totals = { collapsedMessages: 0, runs: 0, removed: 0 };
  if (!Array.isArray(messages)) return totals;
  for (const message of messages) {
    if (message?.role !== "user") continue;
    const res = collapseMessageParts(message, detectOptions);
    if (!res.changed) continue;
    totals.collapsedMessages += 1;
    totals.runs += res.runs;
    totals.removed += res.removed;
  }
  return totals;
}

/**
 * Map V2 `ctx.session.context()` rows onto V1-compatible assistant entries for
 * `compaction-lifecycle.mjs`.
 */
export function normalizeV2ContextMessages(sessionID, messages) {
  if (!Array.isArray(messages)) return [];
  return messages.map((entry) => {
    if (entry?.info || entry?.type !== "assistant") return entry;
    return { info: { id: entry.id, sessionID, role: "assistant", finish: entry.finish || "" } };
  });
}

/** Attach V1-compatible `session.messages()` when V2 `ctx.session.context` exists. */
export function attachV2ContextMessages(session, ctx) {
  if (typeof ctx?.session?.context !== "function") return session;
  session.messages = async (input) => ({
    data: normalizeV2ContextMessages(input.path.id, await ctx.session.context({ sessionID: input.path.id })),
  });
  return session;
}

async function runFailOpen(label, log, fn) {
  try {
    await fn();
  } catch (error) {
    log("WARN", `[${label}] V2 text completion skipped: ${errorText(error)}`);
  }
}

/**
 * Apply V2 message-transform TTSR and continuation steering only for primary
 * context requests (never during compaction, which must not steal one-shot
 * steering or receive TTSR prompts).
 */
export async function applyV2ContextSteering({
  includeSteering,
  input,
  legacy,
  messagesTransformHook,
  continuationGuard,
  qualityLog,
}) {
  if (!includeSteering) return;
  await messagesTransformHook(input, legacy).catch((error) => qualityLog("WARN", `V2 message transform skipped: ${error.message}`));
  continuationGuard.injectSteering(input, legacy);
}

/**
 * Bridge V2 `session.text.ended` events into TTSR completion observation and
 * session continuation steering (GH#35902). Both consumers fail open.
 */
export function createV2TextCompletionHandler({ textCompleteHook, continuationGuard, qualityLog = () => {} } = {}) {
  return async (input) => {
    const event = input?.event ?? input;
    const data = event?.type === "session.text.ended" ? event.data : null;
    if (!data || typeof data.text !== "string" || !data.text) return;
    const hookInput = {
      sessionID: String(data.sessionID || ""),
      messageID: String(data.assistantMessageID || ""),
      partID: String(data.ordinal ?? 0),
    };
    const hookOutput = { text: data.text };
    if (typeof textCompleteHook === "function") {
      await runFailOpen("ttsr", qualityLog, () => textCompleteHook(hookInput, hookOutput));
    }
    if (typeof continuationGuard?.completeText === "function") {
      await runFailOpen("session-continuation", qualityLog, () => continuationGuard.completeText(hookInput, hookOutput));
    }
  };
}
