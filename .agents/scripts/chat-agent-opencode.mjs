// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-opencode.mjs — minimal OpenCode server (`opencode serve`) HTTP client for
// chat-agent-bridge.mjs. Adapt V2 envelopes to the bridge's chronological message format.

function bridgeMessage({ id, type, time, text, content, outcome, error }) {
  const info = { id, role: type, time };
  if (type === "idle" && outcome === "failed") {
    info.role = "assistant";
    info.error = error || { name: "failed" };
  }
  return { info, parts: type === "user" ? [{ type: "text", text }] : content || [] };
}

export class OpenCodeClient {
  constructor({ url, username = "opencode", password = "", directory = "", runtime = "v2" }) {
    if (!["v1", "v2"].includes(runtime)) throw new Error("Unknown OpenCode runtime");
    this.v2 = runtime === "v2";
    this.url = url.replace(/\/+$/, "");
    this.auth = password ? "Basic " + Buffer.from(`${username}:${password}`).toString("base64") : "";
    this.directory = directory;
  }

  async call(method, path, { body, query, timeoutMs = 30000 } = {}) {
    const q = { ...query };
    if (!this.v2 && this.directory) q.directory = this.directory;
    const qs = Object.keys(q).length ? "?" + new URLSearchParams(q).toString() : "";
    const res = await fetch(this.url + path + qs, {
      method,
      headers: {
        Accept: "application/json",
        ...(this.auth ? { Authorization: this.auth } : {}),
        ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(timeoutMs),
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

  async createSession({ title, permission, agent, model }) {
    const body = { title };
    if (agent) body.agent = agent;
    if (model) body.model = { providerID: model.providerID, id: model.modelID };
    if (this.v2) {
      if (this.directory) body.location = { directory: this.directory };
      if (permission) body.permissions = permission.map((rule) => rule.effect ? rule : {
        action: rule.permission, resource: rule.pattern, effect: rule.action,
      });
      return (await this.call("POST", "/api/session", { body })).data;
    }
    if (permission) body.permission = permission;
    try {
      return await this.call("POST", "/session", { body });
    } catch (err) {
      // Older servers reject agent/model on create; they are also sent per prompt.
      if (err.status !== 400) throw err;
      return this.call("POST", "/session", { body: { title, ...(permission ? { permission } : {}) } });
    }
  }

  sessionPath(id) {
    return `${this.v2 ? "/api" : ""}/session/${encodeURIComponent(id)}`;
  }

  async getSession(id) {
    try {
      const result = await this.call("GET", this.sessionPath(id));
      return this.v2 ? result.data : result;
    } catch (err) {
      if (err.status === 404) return null;
      throw err;
    }
  }

  async renameSession(id, title) {
    await this.call("PATCH", this.sessionPath(id), { body: { title } }).catch(() => {});
  }

  /** Queue a prompt; returns immediately. `text` is the user turn, `system` an extra system prompt. */
  async promptAsync(id, { text, system, agent, model, variant }) {
    if (this.v2) {
      const path = this.sessionPath(id);
      if (agent) await this.call("POST", `${path}/agent`, { body: { agent } });
      if (model) await this.call("POST", `${path}/model`, {
        body: { model: { providerID: model.providerID, id: model.modelID, variant } },
      });
      // V2 has no per-prompt system field. Keep trusted context before the chat text.
      await this.call("POST", `${path}/prompt`, {
        body: { text: system ? `${system}\n\n${text}` : text, delivery: "queue" }, timeoutMs: 60000,
      });
      return;
    }
    const body = { parts: [{ type: "text", text }] };
    if (system) body.system = system;
    if (agent) body.agent = agent;
    if (model) body.model = { providerID: model.providerID, modelID: model.modelID };
    if (variant) body.variant = variant;
    await this.call("POST", `/session/${id}/prompt_async`, { body, timeoutMs: 60000 });
  }

  async abort(id) {
    await this.call("POST", `${this.sessionPath(id)}/${this.v2 ? "interrupt" : "abort"}`);
  }

  /** Map of sessionID -> {type: idle|busy|retry, ...}; sessions absent from the map are idle. */
  async statuses() {
    if (this.v2) {
      const { data } = await this.call("GET", "/api/session/active");
      return Object.fromEntries(Object.keys(data).map((id) => [id, { type: "busy" }]));
    }
    return (await this.call("GET", "/session/status")) || {};
  }

  async messages(id, limit = 30) {
    const query = { limit: String(limit) };
    if (this.v2) query.order = "desc";
    const page = await this.call("GET", `${this.sessionPath(id)}/message`, { query, timeoutMs: 60000 });
    return this.v2 ? page.data.reverse().map(bridgeMessage) : page || [];
  }

  async pending(path) {
    const query = this.directory ? { "location[directory]": this.directory } : {};
    return (await this.call("GET", path, { query })).data;
  }

  async pendingPermissions() {
    if (this.v2) return this.pending("/api/permission/request");
    return (await this.call("GET", "/permission").catch(() => [])) || [];
  }

  async replyPermission(requestId, reply, message, sessionId) {
    if (this.v2) {
      await this.call("POST", `${this.sessionPath(sessionId)}/permission/${encodeURIComponent(requestId)}/reply`,
        { body: { decision: reply, message } });
      return;
    }
    await this.call("POST", `/permission/${requestId}/reply`, { body: { reply, ...(message ? { message } : {}) } });
  }

  async pendingQuestions() {
    if (this.v2) return this.pending("/api/form");
    return (await this.call("GET", "/question").catch(() => [])) || [];
  }

  async rejectQuestion(requestId, sessionId) {
    if (this.v2) {
      await this.call("DELETE", `${this.sessionPath(sessionId)}/form/${encodeURIComponent(requestId)}`);
      return;
    }
    await this.call("POST", `/question/${requestId}/reject`).catch(() => {});
  }
}

export function parseModel(spec) {
  if (!spec) return null;
  const i = spec.indexOf("/");
  if (i <= 0) return null;
  return { providerID: spec.slice(0, i), modelID: spec.slice(i + 1) };
}

/** Text of a message's text parts (excluding synthetic/ignored parts). */
export function messageText(msg) {
  return (msg?.parts || [])
    .filter((p) => p.type === "text" && !p.synthetic && !p.ignored && typeof p.text === "string")
    .map((p) => p.text)
    .join("\n")
    .trim();
}

/**
 * Progress fingerprint of the newest messages: changes whenever the model streams text,
 * starts/finishes a tool, or a new message appears. Used by the stall watchdog.
 */
export function progressFingerprint(messages) {
  const tail = messages.slice(-3);
  return JSON.stringify(tail.map((m) => [
    m.info?.id,
    m.info?.time?.completed || 0,
    (m.parts || []).length,
    (m.parts || []).map((p) => `${p.id}:${p.state?.status || ""}:${(p.text || "").length}:${p.time?.end || ""}`).join(","),
  ]));
}

/** True when the newest part is a tool call still running (long renders etc. get a longer leash). */
export function toolRunning(messages) {
  const last = messages[messages.length - 1];
  const parts = last?.parts || [];
  return parts.some((p) => p.type === "tool" && (p.state?.status === "running" || p.state?.status === "pending"));
}
