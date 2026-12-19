// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { join } from "node:path";
import { retryFailedRequest } from "./observability-sqlite.mjs";

// ctx.event.subscribe is server-wide, but setup and all its consumers
// (including accounting, recovery and the bus) are location-scoped. Keep
// global and legacy events with no location, not other projects' sessions.
function ownsV2Event(location, event) {
  const source = event?.location;
  if (!location || !source) return true;
  if ((location.workspaceID ?? "") !== (source.workspaceID ?? "")) return false;
  return !source.directory || !location.directory || source.directory === location.directory;
}

export async function startEventLoop(ctx, handler) {
  let stopped = false;
  const subscription = await ctx.event.subscribe();
  const iterable = subscription?.stream || subscription;
  if (!iterable?.[Symbol.asyncIterator]) return async () => {};
  const iterator = iterable[Symbol.asyncIterator]();
  const loop = (async () => {
    while (!stopped) {
      const next = await iterator.next();
      if (next.done) break;
      try {
        const event = next.value?.event || next.value;
        if (ownsV2Event(ctx.location, event)) await handler({ event });
      } catch (error) {
        if (process.env.AIDEVOPS_PLUGIN_DEBUG === "1") {
          console.error(`[aidevops] V2 event handler failed: ${error.message}`);
        }
      }
    }
  })().catch((error) => {
    if (!stopped && process.env.AIDEVOPS_PLUGIN_DEBUG === "1") {
      console.error(`[aidevops] V2 event subscription failed: ${error.message}`);
    }
  });
  return async () => {
    stopped = true;
    await iterator.return?.().catch(() => {});
    await loop;
  };
}

// V2 reports disjoint counters, usually without V1's total.
function completionTokens(tokens) {
  const { input, output, reasoning, cache, total } = tokens;
  const measured = [input, output, reasoning, cache?.read, cache?.write]
    .reduce((sum, count) => sum + (Number.isFinite(count) ? count : 0), 0);
  return { ...tokens, total: total ?? measured };
}

/** Consume captured V2 step metadata into the existing OC1 recording contract. */
export function consumeV2Completion(event, started, key) {
  const begin = started.get(key);
  const data = event?.data;
  const recordable = [event?.type === "session.step.ended", begin?.data?.model,
    data?.sessionID, data?.assistantMessageID, data?.tokens,
    Number.isFinite(begin?.created), Number.isFinite(event?.created)].every(Boolean);
  if (!recordable) return null;
  started.delete(key);
  return { type: "message.updated", observedRouting: begin.observedRouting, properties: { info: {
    id: data.assistantMessageID, sessionID: data.sessionID, role: "assistant",
    providerID: begin.data.model.providerID, modelID: begin.data.model.id,
    agent: begin.data.agent, variant: begin.data.model.variant,
    tokens: completionTokens(data.tokens), cost: data.cost, finish: data.finish,
    time: { created: begin.created, completed: event.created },
  } } };
}

// OpenCode 2.0.3 public SessionEvent.Step uses data + envelope.created, not
// message.updated (or the unreleased session.next.* shape in PR #33024).
export function createV2CompletionNormalizer() {
  const started = new Map();
  return (event, observedRouting) => {
    if (event?.type !== "session.step.started" && event?.type !== "session.step.ended") return null;
    const data = event.data;
    const key = `${data?.sessionID}/${data?.assistantMessageID}`;
    if (started.size > 1000) started.delete(started.keys().next().value);
    if (event.type === "session.step.started") {
      // Bind lineage to the same start/end identity as tokens and model.
      // Replayed or unfinished starts cannot bleed into the next message.
      started.set(key, { data, created: event.created, observedRouting });
      return null;
    }
    return consumeV2Completion(event, started, key);
  };
}

// Project only identified lifecycle and completion evidence. Catalogue changes
// and stream fragments still reach the original permission, recovery and bus hooks.
export function createV2Observer({ childLineage, handleEvent, resolveSessionModel, cacheMonitor }) {
  const normalizeCompletion = createV2CompletionNormalizer();
  const context = { resolveSessionModel };
  return (event) => {
    const sessionID = event?.data?.sessionID;
    const completed = normalizeCompletion(event, childLineage(event));
    if (completed) return handleEvent({ event: completed }, {
      ...context, observedRouting: completed.observedRouting,
      cachePrefix: cacheMonitor?.complete(completed.properties.info),
    });
    // An end-only redelivery no longer has a start to normalize. Retry just
    // the original transaction if the transport reported a write failure.
    if (event?.type === "session.step.ended") return retryFailedRequest(`${sessionID}/${event.data?.assistantMessageID}`);
    if (!sessionID || !/^session\.(?:created|deleted|execution\.|compaction\.|error|.*\.(?:failed|cancelled|retry))/.test(event.type)) return;
    cacheMonitor?.lifecycle(event);
    return handleEvent({ event: { type: event.type, properties: { sessionID } } }, context);
  };
}

export function isWorkerRecoveryRead(event, env = process.env) {
  if (event.tool !== "read" || event.status !== "completed") return false;
  const dir = env.AIDEVOPS_HEADLESS_PROMPT_DIR;
  if (!dir || env.AIDEVOPS_WORKER_RECOVERY_EFFECTIVE !== "staged") return false;
  return (event.input?.path ?? event.input?.filePath) === join(dir, "worker-recovery.md");
}
