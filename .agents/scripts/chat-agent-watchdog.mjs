// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-watchdog.mjs — keeps every request moving to an answer: posts finished answers
// and resumes runs that stalled, errored or ended without a reply. Server health and headless
// prompts are handled by chat-agent-server.mjs before each pass.

import { progressFingerprint, toolRunning } from "./chat-agent-opencode.mjs";
import { turnUserIndex, idleOutcome } from "./chat-agent-text.mjs";
import { MINUTE } from "./chat-agent-context.mjs";
import { ServerSupervisor } from "./chat-agent-server.mjs";

const IDLE_WINDOW = 200; // the documented per-request message cap

// An abort the bridge itself just sent (stop/resume) shows briefly as MessageAbortedError.
function abortJustRequested(turn, name, waited) {
  return name === "MessageAbortedError" && !turn.resumes && waited < 30000;
}

export class Watchdog {
  /** turns: Turns from chat-agent-turns.mjs */
  constructor(ctx, turns) {
    this.ctx = ctx;
    this.turns = turns;
    this.server = new ServerSupervisor(ctx);
    this.tick = this.tick.bind(this);
  }

  async tick() {
    if (this.running) return; // serialize passes: a slow pass must not overlap the next
    this.running = true;
    try {
      const active = Object.values(this.ctx.state.turns);
      if (!(await this.server.check(active))) return;
      const statuses = await this.ctx.oc.statuses();
      for (const turn of active) await this.watch(turn, statuses).catch((e) => this.ctx.log(`watch ${turn.id} failed: ${e.message}`));
    } catch (err) {
      this.ctx.log(`watchdog error: ${err.message}`);
    } finally {
      this.running = false;
    }
  }

  async watch(turn, statuses) {
    if (this.ctx.state.turns[turn.token] !== turn) return; // finished or replaced earlier in this pass
    if (turn.cancelRequested) {
      await this.turns.cancel(turn); // a !stop whose abort failed: retry it, never resume
    } else if (turn.pendingAnswer) {
      const answer = turn.pendingAnswer;
      delete turn.pendingAnswer;
      await this.turns.finish(turn, answer);
    } else if (!turn.sessionId || !turn.promptedAt) {
      if (Date.now() - turn.startedAt > 5 * MINUTE) await this.turns.resumeOrRestart(turn, "turn never started");
    } else {
      const status = statuses[turn.sessionId]?.type || "idle";
      const msgs = await this.ctx.oc.messages(turn.sessionId, status === "idle" ? IDLE_WINDOW : 40);
      await (status === "idle" ? this.idle(turn, msgs) : this.busy(turn, status, msgs));
    }
  }

  /** Idle session: post the answer, or resume when the run ended without one. */
  async idle(turn, msgs) {
    const idx = turnUserIndex(msgs, turn.id);
    const waited = Date.now() - turn.promptedAt;
    // A full window without the marker means the turn wrote more than the window: all of it follows the prompt.
    if (idx < 0 && msgs.length < IDLE_WINDOW) {
      if (waited > MINUTE) await this.turns.resumeOrRestart(turn, "prompt was not received");
      return;
    }
    const out = idleOutcome(msgs, idx);
    if (out.kind === "answer") await this.turns.finish(turn, out.text);
    else if (out.kind === "none" && waited > MINUTE) await this.turns.resume(turn, "no response was produced");
    else if (out.kind === "empty") await this.turns.resume(turn, "the run ended without a reply");
    else if (out.kind === "error" && !abortJustRequested(turn, out.name, waited)) await this.turns.resume(turn, `the model returned ${out.name}`);
  }

  /** Busy/retrying session: stall detection and a one-off progress notice. */
  async busy(turn, status, msgs) {
    const { cfg } = this.ctx;
    const now = Date.now();
    const fp = progressFingerprint(msgs);
    if (fp !== turn.fp) {
      Object.assign(turn, { fp, progressAt: now });
      this.ctx.save();
    }
    const limitMin = this.stallLimit(status, msgs);
    if (now - turn.progressAt > limitMin * MINUTE) {
      await this.turns.resume(turn, `no progress for ${limitMin} minutes`);
    } else if (!turn.noticed && now - turn.startedAt > cfg.progressNoticeMinutes * MINUTE) {
      turn.noticed = true;
      this.ctx.save();
      await this.ctx.post(turn.token, "Still working on this — I'll post the result here when done.", { replyTo: turn.mentions[0]?.id, silent: true }).catch(() => {});
    }
  }

  stallLimit(status, msgs) {
    const { cfg } = this.ctx;
    if (status === "retry") return cfg.retryStallMinutes;
    return toolRunning(msgs) ? cfg.toolStallMinutes : cfg.stallMinutes;
  }
}
