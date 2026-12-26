// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-server.mjs — OpenCode server supervision for chat-agent-bridge.mjs: reconnects
// while the server is down, runs the profile's restartCommand after serverDownRestartSeconds,
// and answers permission/question prompts that a headless session would otherwise wait on.

import { execFile } from "node:child_process";

export class ServerSupervisor {
  constructor(ctx) {
    this.ctx = ctx;
    this.downSince = 0;
  }

  /** True when the server is healthy and there are active turns to watch. */
  async check(activeTurns) {
    const { ctx } = this;
    if (!(await ctx.oc.healthy())) {
      this.down();
      return false;
    }
    if (this.downSince) ctx.log("opencode server healthy again");
    this.downSince = 0;
    if (!activeTurns.length) return false;
    await this.answerPending(new Set(activeTurns.map((t) => t.sessionId)));
    return true;
  }

  down() {
    const { cfg, log } = this.ctx;
    this.downSince ||= Date.now();
    this.ctx.reconnect(); // the server may come back with a new password
    const restart = cfg.opencode.restartCommand;
    if (restart && Date.now() - this.downSince > cfg.serverDownRestartSeconds * 1000) {
      log("opencode server unhealthy; requesting restart");
      execFile(restart[0], restart.slice(1), () => {});
      this.downSince = Date.now();
    }
  }

  // Headless: there is nobody to click "allow". The ruleset already allows everything the
  // sandbox permits, so anything still asking is answered once and logged. Questions are
  // rejected (the question tool is disabled) so the run continues.
  async answerPending(sessions) {
    const { oc, log } = this.ctx;
    for (const p of (await oc.pendingPermissions()).filter((x) => sessions.has(x.sessionID))) {
      log(`auto-approving permission ${p.permission || p.action || p.type || "?"} for ${p.sessionID}`);
      await oc.replyPermission(p.id, "once", undefined, p.sessionID).catch((e) => log(`permission reply failed: ${e.message}`));
    }
    for (const q of (await oc.pendingQuestions()).filter((x) => sessions.has(x.sessionID))) {
      await oc.rejectQuestion(q.id, q.sessionID);
    }
  }
}
