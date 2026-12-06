// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-commands.mjs — channel !commands for chat-agent-bridge.mjs. Each takes the channel
// token and returns the reply text: !status, !stop, !reset, !help.

import { MINUTE } from "./chat-agent-context.mjs";

const EYES = "👀";

class ChannelCommands {
  constructor(ctx) {
    this.ctx = ctx;
  }

  status(token) {
    const { cfg, state } = this.ctx;
    const rs = this.ctx.roomState(token);
    const turn = state.turns[token];
    const working = turn
      ? `Working on #${turn.mentions.map((m) => m.id).join(", #")} for ${Math.round((Date.now() - turn.startedAt) / MINUTE)} min (resumes: ${turn.resumes}).`
      : "Idle.";
    return [
      `Session: ${rs.sessionId || "none yet"}; delivered through #${rs.deliveredId || 0}.`,
      working,
      `Queued here: ${(state.queue[token] || []).length}. Active channels: ${Object.keys(state.turns).length}/${cfg.maxConcurrent}.`,
    ].join("\n");
  }

  async stop(token) {
    const { state, nc } = this.ctx;
    const turn = state.turns[token];
    state.queue[token] = [];
    if (!turn) return "Nothing running.";
    turn.cancelRequested = Date.now(); // the watchdog must not resume this turn; it retries the abort
    this.ctx.save();
    try {
      await this.ctx.oc.abort(turn.sessionId);
    } catch (err) {
      return `Could not stop the running request (${err.message}); it is still tracked. Try !stop again.`;
    }
    for (const m of turn.mentions) nc.unreact(token, m.id, EYES);
    delete state.turns[token];
    return "Stopped.";
  }

  reset(token) {
    if (this.ctx.state.turns[token]) return "A request is still running; use !stop first.";
    Object.assign(this.ctx.roomState(token), { sessionId: null, deliveredId: 0 });
    return "Session reset: my next turn starts a new session with the full channel history.";
  }

  help() {
    return "Mention me with a request. Commands: !status, !stop (abort the current request), !reset (start a fresh session), !help.";
  }
}

/** Map of command name -> (token) => reply text (Promise or string). */
export function channelCommands(ctx) {
  const c = new ChannelCommands(ctx);
  return new Map(["status", "stop", "reset", "help"].map((name) => [name, (token) => c[name](token)]));
}
