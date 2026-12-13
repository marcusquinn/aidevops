// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-opencode.mjs — minimal OpenCode server (`opencode serve`) HTTP client for
// chat-agent-bridge.mjs. Uses the stable v1 session routes documented at GET /doc.

export class OpenCodeClient {
  constructor({ url, username = "opencode", password = "", directory = "" }) {
    this.url = url.replace(/\/+$/, "");
    this.auth = password ? "Basic " + Buffer.from(`${username}:${password}`).toString("base64") : "";
    this.directory = directory;
  }

  async call(method, path, { body, query, timeoutMs = 30000 } = {}) {
    const q = { ...query };
    if (this.directory) q.directory = this.directory;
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
      const h = await this.call("GET", "/global/health", { timeoutMs: 5000 });
      return Boolean(h && (h.healthy === undefined || h.healthy));
    } catch {
      return false;
    }
  }

  async createSession({ title, permission, agent, model }) {
    const body = { title };
    if (permission) body.permission = permission;
    if (agent) body.agent = agent;
    if (model) body.model = { providerID: model.providerID, id: model.modelID };
    try {
      return await this.call("POST", "/session", { body });
    } catch (err) {
      // Older servers reject agent/model on create; they are also sent per prompt.
      if (err.status !== 400) throw err;
      return this.call("POST", "/session", { body: { title, ...(permission ? { permission } : {}) } });
    }
  }

  async getSession(id) {
    try {
      return await this.call("GET", `/session/${id}`);
    } catch (err) {
      if (err.status === 404) return null;
      throw err;
    }
  }

  async renameSession(id, title) {
    await this.call("PATCH", `/session/${id}`, { body: { title } }).catch(() => {});
  }

  /** Queue a prompt; returns immediately. `text` is the user turn, `system` an extra system prompt. */
  async promptAsync(id, { text, system, agent, model, variant }) {
    const body = { parts: [{ type: "text", text }] };
    if (system) body.system = system;
    if (agent) body.agent = agent;
    if (model) body.model = { providerID: model.providerID, modelID: model.modelID };
    if (variant) body.variant = variant;
    await this.call("POST", `/session/${id}/prompt_async`, { body, timeoutMs: 60000 });
  }

  async abort(id) {
    await this.call("POST", `/session/${id}/abort`);
  }

  /** Map of sessionID -> {type: idle|busy|retry, ...}; sessions absent from the map are idle. */
  async statuses() {
    return (await this.call("GET", "/session/status")) || {};
  }

  async messages(id, limit = 30) {
    return (await this.call("GET", `/session/${id}/message`, { query: { limit: String(limit) }, timeoutMs: 60000 })) || [];
  }

  async pendingPermissions() {
    return (await this.call("GET", "/permission").catch(() => [])) || [];
  }

  async replyPermission(requestId, reply, message) {
    await this.call("POST", `/permission/${requestId}/reply`, { body: { reply, ...(message ? { message } : {}) } });
  }

  async pendingQuestions() {
    return (await this.call("GET", "/question").catch(() => [])) || [];
  }

  async rejectQuestion(requestId) {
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
