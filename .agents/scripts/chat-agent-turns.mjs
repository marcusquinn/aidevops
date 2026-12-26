// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-turns.mjs — turn lifecycle for chat-agent-bridge.mjs. A turn sends a channel's
// queued mention(s) and the messages its session has not seen yet (chat-agent-prompt.mjs), then
// ends with the answer or a failure notice posted to the channel. Turns that fail to start keep
// their mentions and retry with backoff.

import { PromptBuilder } from "./chat-agent-prompt.mjs";
import { short, sleep } from "./chat-agent-context.mjs";
import { turnUserIndex } from "./chat-agent-text.mjs";

const EYES = "👀";
const DONE = "✅";
const FAIL = "❌";
const MAX_POST_FAILURES = 10;

export class Turns {
  constructor(ctx) {
    this.ctx = ctx;
    this.prompt = new PromptBuilder(ctx);
    this.submitting = new Set();
    this.schedule = this.schedule.bind(this);
  }

  /** Start turns for channels with queued mentions, oldest first, up to maxConcurrent. */
  schedule() {
    const { cfg, state } = this.ctx;
    const now = Date.now();
    const ready = Object.entries(state.queue)
      .filter(([token, q]) => q.length && !state.turns[token] && !this.submitting.has(token) && !(state.retry[token]?.at > now))
      .sort((a, b) => a[1][0].at - b[1][0].at)
      .slice(0, Math.max(0, cfg.maxConcurrent - Object.keys(state.turns).length));
    for (const [token] of ready) {
      this.start(token).then(() => this.clearRetry(token)).catch((err) => this.startFailed(token, err));
    }
  }

  clearRetry(token) {
    if (!this.ctx.state.retry[token]) return;
    delete this.ctx.state.retry[token];
    this.ctx.save();
  }

  // A turn that failed before its prompt was accepted (e.g. the OpenCode server was
  // restarting) must not lose its mentions: put them back and retry with backoff.
  startFailed(token, err) {
    const { state } = this.ctx;
    const turn = err.turn || state.turns[token];
    if (state.turns[token] !== turn) {
      this.ctx.log(`turn start ${short(token)} failed after stop or replacement: ${err.message}`);
      return; // stopped (!stop cleared it) or a replacement turn owns this channel now
    }
    delete state.turns[token];
    const r = (state.retry[token] ||= { n: 0, at: 0 });
    r.n++;
    r.at = Date.now() + Math.min(30_000 * 2 ** (r.n - 1), 600_000);
    this.ctx.log(`turn start ${short(token)} failed (attempt ${r.n}): ${err.message}`);
    if (turn && !turn.promptedAt) this.requeue(turn, r.n === 3);
    this.ctx.save();
  }

  requeue(turn, notify) {
    const { state } = this.ctx;
    state.queue[turn.token] = [...turn.mentions, ...(state.queue[turn.token] || [])];
    if (!notify) return;
    this.ctx.post(turn.token, "I can't reach my AI session right now; I'll keep retrying and answer as soon as it's back.", { replyTo: turn.mentions.at(-1)?.id })
      .catch((e) => this.ctx.log(`notice post failed: ${e.message}`));
  }

  async ensureSession(token) {
    const { ctx } = this;
    const rs = ctx.roomState(token);
    if (rs.sessionId && (await ctx.oc.getSession(rs.sessionId))) return rs.sessionId;
    if (rs.sessionId) ctx.log(`session for ${short(token)} vanished; bootstrapping a new one`);
    const s = await ctx.oc.createSession({ title: ctx.cfg.sessionTitlePrefix + (rs.name || token), permission: ctx.permissionRuleset, agent: ctx.agent, model: ctx.model });
    Object.assign(rs, { sessionId: s.id, deliveredId: 0 });
    ctx.save();
    return s.id;
  }

  async submit(turn, text, system) {
    const { oc, state, agent, model, variant } = this.ctx;
    const ownsTurn = () => state.turns[turn.token] === turn && !turn.cancelRequested;
    // V2 interrupts are session-wide. Don't start a replacement until cleanup finishes.
    if (oc.v2) this.submitting.add(turn.token);
    try {
      await oc.promptAsync(turn.sessionId, { text, system, agent, model, variant, ownsTurn });
    } finally {
      this.submitting.delete(turn.token);
    }
  }

  async start(token) {
    const { ctx } = this;
    const { state } = ctx;
    const mentions = state.queue[token] || [];
    if (!mentions.length) return;
    const rs = ctx.roomState(token);
    const turn = state.turns[token] = {
      id: `${Date.now().toString(36)}${(++state.turnSeq).toString(36)}`, token, mentions: mentions.slice(), sessionId: null,
      startedAt: Date.now(), promptedAt: 0, resumes: 0, fp: "", progressAt: Date.now(), noticed: false,
    };
    state.queue[token] = [];
    ctx.save();

    try {
      turn.sessionId = await this.ensureSession(token);
      if (state.turns[token] !== turn) return; // expired and replaced while preparing
      const uptoId = Math.max(rs.seenId, ...turn.mentions.map((m) => m.id));
      const bootstrap = !rs.deliveredId;
      const msgs = await this.prompt.undelivered(token, rs.deliveredId || 0, uptoId);
      const text = this.prompt.text(turn, msgs, bootstrap);
      const system = await this.prompt.system(token, turn);
      if (state.turns[token] !== turn) return;
      turn.uptoId = uptoId; // persisted before sending so a crash can reconcile with the session
      ctx.save();
      await this.submit(turn, text, system);
      if (state.turns[token] !== turn || turn.cancelRequested) return;
      Object.assign(turn, { promptedAt: Date.now(), progressAt: Date.now() });
      rs.deliveredId = uptoId;
      ctx.save();
      ctx.log(`turn ${turn.id} started ${short(token)} (${msgs.length} msgs${bootstrap ? ", bootstrap" : ""})`);
    } catch (err) {
      err.turn = turn; // lets startFailed ignore a turn that was already replaced
      throw err;
    }
  }

  async resume(turn, reason) {
    const { ctx } = this;
    turn.resumes += 1;
    if (turn.resumes > ctx.cfg.maxResumes) {
      await this.finish(turn, null, `I couldn't finish this request (${reason}; tried ${ctx.cfg.maxResumes} restarts). Mention me again to retry, or use !reset.`);
      return;
    }
    ctx.log(`turn ${turn.id} resume ${turn.resumes}: ${reason}`);
    await ctx.oc.abort(turn.sessionId).catch((err) => ctx.log(`abort before resume failed: ${err.message}`));
    await sleep(1500);
    if (ctx.state.turns[turn.token] !== turn || turn.cancelRequested) return; // stopped or replaced during the wait
    const text = `[chat-agent turn:${turn.id} resume:${turn.resumes}] Your previous run on this request stopped before finishing (${reason}). Continue from where you left off, then give your final reply for the channel.`;
    await this.submit(turn, text);
    if (ctx.state.turns[turn.token] !== turn || turn.cancelRequested) return;
    Object.assign(turn, { promptedAt: Date.now(), progressAt: Date.now() });
    ctx.save();
  }

  /** The prompt may have been accepted just before a crash: adopt it instead of resending. */
  async promptAccepted(turn) {
    const { ctx } = this;
    const msgs = await ctx.oc.messages(turn.sessionId, 200); // a failure propagates: never requeue on uncertainty
    if (turnUserIndex(msgs, turn.id) < 0) return false;
    Object.assign(turn, { promptedAt: Date.now(), progressAt: Date.now() });
    if (turn.uptoId) {
      const rs = ctx.roomState(turn.token);
      rs.deliveredId = Math.max(rs.deliveredId || 0, turn.uptoId);
    }
    ctx.save();
    ctx.log(`turn ${turn.id} prompt was already accepted; adopting it`);
    return true;
  }

  /** Honour a !stop whose abort failed: retry the abort, then release the turn. */
  async cancel(turn) {
    const { ctx } = this;
    try {
      await ctx.oc.abort(turn.sessionId);
    } catch (err) {
      if (err.status !== 404) throw err;
    }
    for (const m of turn.mentions) ctx.nc.unreact(turn.token, m.id, EYES);
    if (ctx.state.turns[turn.token] === turn) delete ctx.state.turns[turn.token];
    ctx.save();
    this.schedule();
  }

  /** Never prompted: re-queue the mentions and start over; otherwise resume the run. */
  async resumeOrRestart(turn, reason) {
    if (turn.sessionId && turn.promptedAt) {
      await this.resume(turn, reason);
      return;
    }
    if (turn.sessionId && (await this.promptAccepted(turn))) return;
    if (this.ctx.state.turns[turn.token] !== turn || turn.cancelRequested) return; // stopped or replaced during the history read
    this.requeue(turn, false);
    delete this.ctx.state.turns[turn.token];
    this.ctx.save();
    this.ctx.log(`turn ${turn.id} restarted: ${reason}`);
    this.schedule();
  }

  async finish(turn, answer, failure) {
    const { ctx } = this;
    const token = turn.token;
    let delivered = false;
    try {
      await ctx.post(token, answer || failure, { replyTo: turn.mentions.at(-1)?.id });
      delivered = true;
    } catch (err) {
      ctx.log(`turn ${turn.id} post failed: ${err.message}`);
      turn.postFailures = (turn.postFailures || 0) + 1;
      const terminal = [401, 403, 404].includes(err.status);
      if (answer && !terminal && turn.postFailures < MAX_POST_FAILURES) {
        turn.pendingAnswer = answer; // the next watchdog tick retries the post
        ctx.save();
        return;
      }
      if (answer) ctx.log(`turn ${turn.id} answer undeliverable (${terminal ? "terminal error" : "retries exhausted"}); releasing its slot`);
    }
    const answered = Boolean(answer) && delivered; // an undeliverable answer is a failure to the requester
    for (const m of turn.mentions) {
      ctx.nc.unreact(token, m.id, EYES);
      ctx.nc.react(token, m.id, answered ? DONE : FAIL);
    }
    delete ctx.state.turns[token];
    ctx.save();
    ctx.log(`turn ${turn.id} ${answered ? "answered" : "failed"} after ${Math.round((Date.now() - turn.startedAt) / 1000)}s`);
    this.schedule();
  }
}
