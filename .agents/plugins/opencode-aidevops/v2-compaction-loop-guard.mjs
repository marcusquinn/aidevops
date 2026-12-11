// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// ---------------------------------------------------------------------------
// GH#35902: OpenCode 2 compaction loop guard.
//
// Stream: `session.compaction.delta` chunks are checked at the tail with the
// shared repetition detector (compaction-loop-detect.mjs). Interactive loops
// interrupt via `ctx.session.interrupt()`, toast via the V2 TUI toast bridge,
// rerun via `ctx.session.compact()`, and resume automatic compactions via
// `ctx.session.synthetic({ resume: true })` under the completed-child policy.
// Headless runs never interrupt; `repairContext()` collapses repeated summary
// text inside `<conversation-checkpoint>` messages before model requests.
// ---------------------------------------------------------------------------

import { collapseRepetitions, LOOP_DEFAULTS, repetitionAtTail } from "./compaction-loop-detect.mjs";
import { CONTINUE_TEXT, continuationPolicy, RecoveryLedger, sessionHash } from "./compaction-loop-recovery.mjs";
import {
  collapseV2CheckpointRepetitions,
  createV2TextCompletionHandler,
} from "./v2-text-completion.mjs";

export { collapseV2CheckpointRepetitions, createV2TextCompletionHandler };

const CHECK_EVERY_CHARS = 512;
const MAX_TRACKED = 64;
const CONTINUE_TTL_MS = 10 * 60 * 1000;
const IDLE_EVENT_TYPES = new Set([
  "session.execution.interrupted",
  "session.execution.failed",
  "session.execution.succeeded",
  "session.idle",
]);

function capMap(map) {
  while (map.size > MAX_TRACKED) map.delete(map.keys().next().value);
}

function errorText(error) {
  return String(error?.message ?? error).slice(0, 200);
}

async function emitLoopToast(client, sessionID, retry) {
  const message = retry
    ? "The compaction summary started repeating text. It was stopped and compaction is running again."
    : "The compaction summary repeated text again and was stopped. Send /compact to retry, or switch compaction model.";
  try {
    await client?.tui?.showToast?.({
      sessionID,
      body: { title: "Compaction loop stopped", message, variant: retry ? "warning" : "error" },
    });
  } catch {
    // Toasts are advisory; the quality log line is the durable record.
  }
}

class V2CompactionLoopGuard {
  constructor({ ctx, client, isHeadless, qualityLog, shouldContinue, continuation, now, detectOptions }) {
    this.ctx = ctx;
    this.client = client;
    this.isHeadless = isHeadless || (() => false);
    this.log = qualityLog || (() => {});
    this.shouldContinue = shouldContinue || continuationPolicy(continuation);
    this.now = now || Date.now;
    this.detectOptions = { ...LOOP_DEFAULTS, ...detectOptions };
    this.streams = new Map();
    this.activeCompactions = new Map();
    this.pendingContinue = new Map();
    this.recoveries = new RecoveryLedger(this.now, MAX_TRACKED);
  }

  startCompaction(sessionID, data, eventID) {
    const compactionID = String(eventID || data?.inputID || `v2-compaction-${this.now()}`);
    const reason = data?.reason === "manual" ? "manual" : "auto";
    this.streams.set(sessionID, { compactionID, reason, tail: "", length: 0, checkedAt: 0, looped: false });
    this.activeCompactions.set(sessionID, compactionID);
    capMap(this.streams);
    capMap(this.activeCompactions);
  }

  onDelta(sessionID, chunk) {
    if (!chunk) return;
    if (!this.streams.has(sessionID)) this.startCompaction(sessionID, { reason: "auto" }, "");
    const stream = this.streams.get(sessionID);
    stream.length += chunk.length;
    stream.tail = (stream.tail + chunk).slice(-this.detectOptions.window);
    if (stream.looped || stream.length - stream.checkedAt < CHECK_EVERY_CHARS) return;
    stream.checkedAt = stream.length;
    const loop = repetitionAtTail(stream.tail, this.detectOptions);
    if (!loop) return;
    stream.looped = true;
    this.onLoop(sessionID, stream, loop);
  }

  onLoop(sessionID, stream, loop) {
    const detail = `session sha256:${sessionHash(sessionID)} period=${loop.period} repeats=${loop.repeats} chars=${stream.length}`;
    if (this.isHeadless()) {
      this.log("WARN", `[compaction-loop-guard] repetition loop in V2 compaction summary (${detail}); headless: checkpoint summary collapsed on context`);
      return;
    }
    const retry = this.recoveries.reserve(sessionID, stream.compactionID, { reason: stream.reason });
    this.log("WARN", `[compaction-loop-guard] repetition loop in V2 compaction summary (${detail}); interrupting${retry ? " and rerunning compaction" : "; retry limit reached"}`);
    if (!retry) this.pendingContinue.delete(sessionID);
    void this.interruptLoop(sessionID, retry);
  }

  async interruptLoop(sessionID, retry) {
    if (typeof this.ctx?.session?.interrupt !== "function") {
      this.recoveries.cancel(sessionID);
      return;
    }
    try {
      const response = await this.ctx.session.interrupt({ sessionID });
      if (response?.interrupted === false) {
        this.recoveries.cancel(sessionID);
        return;
      }
    } catch (error) {
      this.recoveries.cancel(sessionID);
      this.log("WARN", `[compaction-loop-guard] V2 interrupt failed: ${errorText(error)}`);
      return;
    }
    await emitLoopToast(this.client, sessionID, retry);
  }

  clearActiveStream(sessionID) {
    const stream = this.streams.get(sessionID);
    const compactionID = stream?.compactionID || this.activeCompactions.get(sessionID) || "";
    this.streams.delete(sessionID);
    this.activeCompactions.delete(sessionID);
    return { compactionID, wasLooped: Boolean(stream?.looped) };
  }

  onCompactionFailed(sessionID, data) {
    const { compactionID, wasLooped } = this.clearActiveStream(sessionID);
    if (compactionID) {
      this.recoveries.observe({ sessionID, id: compactionID, error: data?.error || { type: "compaction.failed" } });
    }
    if (!wasLooped) this.pendingContinue.delete(sessionID);
  }

  async onCompactionEnded(sessionID, data) {
    const { compactionID, wasLooped } = this.clearActiveStream(sessionID);
    const collapsed = typeof data?.text === "string" && data.text ? collapseRepetitions(data.text, this.detectOptions) : null;
    if (collapsed?.runs > 0) {
      this.log("WARN", `[compaction-loop-guard] V2 compaction ended with ${collapsed.runs} repeated run(s), ${collapsed.removed} chars (will collapse in context)`);
    }
    if (!wasLooped && compactionID) {
      this.recoveries.observe({ sessionID, id: compactionID, role: "assistant", summary: true, mode: "compaction", finish: "stop" });
    }
    const pending = this.pendingContinue.get(sessionID);
    this.pendingContinue.delete(sessionID);
    if (pending && this.now() - pending.createdAt <= CONTINUE_TTL_MS) await this.maybeContinue(sessionID);
  }

  async maybeContinue(sessionID) {
    if (typeof this.ctx?.session?.synthetic !== "function") return;
    if (this.shouldContinue && !(await this.shouldContinue(sessionID))) return;
    try {
      await this.ctx.session.synthetic({
        sessionID,
        text: CONTINUE_TEXT,
        description: "aidevops compaction loop recovery",
        metadata: { source: "aidevops-compaction-loop-guard" },
        resume: true,
      });
    } catch (error) {
      this.log("WARN", `[compaction-loop-guard] V2 continuation prompt failed: ${errorText(error)}`);
    }
  }

  async maybeRecover(sessionID) {
    const origin = this.recoveries.take(sessionID);
    if (!origin || typeof this.ctx?.session?.compact !== "function") return;
    if (origin.reason === "auto") {
      this.pendingContinue.set(sessionID, { createdAt: this.now() });
      capMap(this.pendingContinue);
    }
    try {
      await this.ctx.session.compact({ sessionID });
      this.log("INFO", `[compaction-loop-guard] V2 compaction rerun queued for session sha256:${sessionHash(sessionID)}`);
    } catch (error) {
      this.pendingContinue.delete(sessionID);
      this.log("WARN", `[compaction-loop-guard] V2 rerun failed: ${errorText(error)}`);
    }
  }

  forget(sessionID) {
    this.clearActiveStream(sessionID);
    this.pendingContinue.delete(sessionID);
    this.recoveries.forget(sessionID);
  }

  async handleEvent(input) {
    const event = input?.event ?? input;
    const sessionID = String(event?.data?.sessionID || "");
    if (!sessionID) return;
    const handlers = {
      "session.compaction.started": () => this.startCompaction(sessionID, event.data, event.id),
      "session.compaction.delta": () => this.onDelta(sessionID, String(event.data?.text || "")),
      "session.compaction.failed": () => this.onCompactionFailed(sessionID, event.data),
      "session.compaction.ended": () => this.onCompactionEnded(sessionID, event.data),
      "session.deleted": () => this.forget(sessionID),
    };
    const handler = handlers[event.type];
    if (handler) await handler();
    else if (IDLE_EVENT_TYPES.has(event.type)) await this.maybeRecover(sessionID);
  }

  repairContext(event) {
    const res = collapseV2CheckpointRepetitions(event?.messages, this.detectOptions);
    if (res.runs > 0) {
      this.log("WARN", `[compaction-loop-guard] collapsed ${res.runs} repeated run(s), ${res.removed} chars, in V2 compaction checkpoint`);
    }
    return res;
  }
}

const DISABLED_V2_GUARD = Object.freeze({
  handleEvent: async () => {},
  repairContext: () => ({ collapsedMessages: 0, runs: 0, removed: 0 }),
});

/** Create the OpenCode 2 compaction loop guard. Every entrypoint fails open. */
export function createV2CompactionLoopGuard(options = {}) {
  const env = options.env || process.env;
  if (String(env.AIDEVOPS_COMPACTION_LOOP_GUARD ?? "").trim() === "0") return DISABLED_V2_GUARD;
  const guard = new V2CompactionLoopGuard(options);
  return {
    handleEvent: async (input) => {
      try {
        await guard.handleEvent(input);
      } catch (error) {
        guard.log("WARN", `[compaction-loop-guard] V2 event skipped: ${errorText(error)}`);
      }
    },
    repairContext: (event) => {
      try {
        return guard.repairContext(event);
      } catch (error) {
        guard.log("WARN", `[compaction-loop-guard] V2 context skipped: ${errorText(error)}`);
        return { collapsedMessages: 0, runs: 0, removed: 0 };
      }
    },
  };
}
