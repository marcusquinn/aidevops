// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-server.mjs — OpenCode server supervision for chat-agent-bridge.mjs: reconnects
// while the server is down, runs the profile's restartCommand after serverDownRestartSeconds,
// and answers permission/question prompts that a headless session would otherwise wait on.

import { execFile } from "node:child_process";

/** Authenticated transport shared by health checks and the session client. */
export class OpenCodeServer {
  constructor({ url, username = "opencode", password = "", directory = "", runtime = "v2" }) {
    if (!["v1", "v2"].includes(runtime)) throw new Error("Unknown OpenCode runtime");
    this.v2 = runtime === "v2";
    this.url = url.replace(/\/+$/, "");
    this.auth = password ? "Basic " + Buffer.from(`${username}:${password}`).toString("base64") : "";
    this.directory = directory;
  }

  sessionPath(id) {
    return `${this.v2 ? "/api" : ""}/session/${encodeURIComponent(id)}`;
  }

  async call(method, path, { body, query, timeoutMs = 30000 } = {}) {
    const url = new URL(this.url + path);
    url.search = new URLSearchParams(query).toString();
    if (!this.v2 && this.directory) url.searchParams.set("directory", this.directory);
    const headers = { Accept: "application/json" };
    if (this.auth) headers.Authorization = this.auth;
    if (body !== undefined) headers["Content-Type"] = "application/json";
    const res = await fetch(url, {
      method, headers, body: JSON.stringify(body), signal: AbortSignal.timeout(timeoutMs),
    });
    const text = await res.text();
    if (!res.ok) {
      const err = new Error(`opencode ${method} ${path}: HTTP ${res.status} ${text.slice(0, 200)}`);
      err.status = res.status;
      throw err;
    }
    if (!text) return null;
    try { return JSON.parse(text); } catch { return text; }
  }

  async healthy() {
    try {
      const h = await this.call("GET", this.v2 ? "/api/info" : "/global/health", { timeoutMs: 5000 });
      return this.v2 ? /^v?2\./.test(h?.version) : h?.healthy === true;
    } catch {
      return false;
    }
  }
}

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
