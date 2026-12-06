// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-talk.mjs — Nextcloud Talk (spreed) OCS adapter for chat-agent-bridge.mjs.
// Zero dependencies (Node >= 22: global fetch + WebSocket). Never logs message content.

const OCS = "/ocs/v2.php";
const SPREED = `${OCS}/apps/spreed/api`;

export class HttpError extends Error {
  constructor(method, path, status, detail) {
    super(`${method} ${path}: HTTP ${status}${detail ? ` ${detail}` : ""}`);
    this.status = status;
  }
}

export class NextcloudClient {
  constructor({ baseUrl, user, password, userAgent = "aidevops-chat-agent/1" }) {
    if (!baseUrl || !user || !password) throw new Error("Nextcloud baseUrl, user and password are required");
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this.user = user;
    this.auth = "Basic " + Buffer.from(`${user}:${password}`).toString("base64");
    this.userAgent = userAgent;
  }

  async request(method, path, { query, body, headers = {}, timeoutMs = 60000, raw = false } = {}) {
    const qs = query ? "?" + new URLSearchParams(Object.entries(query).filter(([, v]) => v !== undefined && v !== null)).toString() : "";
    const res = await fetch(this.baseUrl + path + qs, {
      method,
      headers: {
        Authorization: this.auth,
        "OCS-APIRequest": "true",
        Accept: "application/json",
        "User-Agent": this.userAgent,
        ...(body !== undefined && typeof body !== "string" ? { "Content-Type": "application/json" } : {}),
        ...headers,
      },
      body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (res.status === 304) return { status: 304, data: null, headers: res.headers };
    const text = await res.text();
    if (raw) {
      if (!res.ok) throw new HttpError(method, path, res.status);
      return { status: res.status, text, headers: res.headers };
    }
    let json = null;
    try { json = text ? JSON.parse(text) : null; } catch { /* non-JSON error page */ }
    if (!res.ok) {
      const msg = json?.ocs?.meta?.message || json?.ocs?.data?.error || "";
      throw new HttpError(method, path, res.status, String(msg).slice(0, 200));
    }
    return { status: res.status, data: json?.ocs ? json.ocs.data : json, headers: res.headers };
  }

  async ocs(method, path, opts) {
    return (await this.request(method, path, opts)).data;
  }

  // ---- users / groups -------------------------------------------------------
  async groupMembers(group) {
    const data = await this.ocs("GET", `${OCS}/cloud/groups/${encodeURIComponent(group)}/users`);
    return data?.users || [];
  }

  async capabilities() {
    return (await this.ocs("GET", `${OCS}/cloud/capabilities`))?.capabilities || {};
  }

  async deleteAllNotifications() {
    await this.ocs("DELETE", `${OCS}/apps/notifications/api/v2/notifications`).catch(() => {});
  }

  // ---- files ----------------------------------------------------------------
  /** WebDAV PROPFIND for a path relative to the user's files root; returns {fileid} or null. */
  async fileId(relPath) {
    const enc = relPath.split("/").filter(Boolean).map(encodeURIComponent).join("/");
    const body = '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><oc:fileid/></d:prop></d:propfind>';
    try {
      const { text } = await this.request("PROPFIND", `/remote.php/dav/files/${encodeURIComponent(this.user)}/${enc}`, {
        body, headers: { Depth: "0", "Content-Type": "application/xml" }, raw: true,
      });
      const m = text.match(/<oc:fileid>(\d+)<\/oc:fileid>/);
      return m ? m[1] : null;
    } catch (err) {
      if (err.status === 404) return null;
      throw err;
    }
  }

  // ---- rooms ----------------------------------------------------------------
  async rooms({ modifiedSince } = {}) {
    return (await this.ocs("GET", `${SPREED}/v4/room`, {
      query: { includeStatus: "false", modifiedSince: modifiedSince || undefined },
    })) || [];
  }

  async room(token) {
    return this.ocs("GET", `${SPREED}/v4/room/${token}`);
  }

  async createGroupRoom(name) {
    return this.ocs("POST", `${SPREED}/v4/room`, { body: { roomType: 2, roomName: name } });
  }

  async renameRoom(token, name) {
    await this.ocs("PUT", `${SPREED}/v4/room/${token}`, { body: { roomName: name } });
  }

  async setDescription(token, description) {
    await this.ocs("PUT", `${SPREED}/v4/room/${token}/description`, { body: { description } });
  }

  async setReadOnly(token, readOnly) {
    await this.ocs("PUT", `${SPREED}/v4/room/${token}/read-only`, { body: { state: readOnly ? 1 : 0 } });
  }

  async setArchived(token, archived) {
    await this.ocs(archived ? "POST" : "DELETE", `${SPREED}/v4/room/${token}/archive`);
  }

  async setSensitive(token, sensitive) {
    await this.ocs(sensitive ? "POST" : "DELETE", `${SPREED}/v4/room/${token}/sensitive`);
  }

  async participants(token) {
    return (await this.ocs("GET", `${SPREED}/v4/room/${token}/participants`, { query: { includeStatus: "false" } })) || [];
  }

  async addParticipant(token, id, source = "users") {
    await this.ocs("POST", `${SPREED}/v4/room/${token}/participants`, { body: { newParticipant: id, source } });
  }

  async promoteModerator(token, attendeeId) {
    await this.ocs("POST", `${SPREED}/v4/room/${token}/moderators`, { body: { attendeeId } });
  }

  /** Bots installed on the server with their state in this room (moderators only). */
  async roomBots(token) {
    return (await this.ocs("GET", `${SPREED}/v1/bot/${token}`)) || [];
  }

  async enableBot(token, botId) {
    await this.ocs("POST", `${SPREED}/v1/bot/${token}/${botId}`);
  }

  // ---- chat -----------------------------------------------------------------
  /** Messages strictly after `lastKnownId`, oldest first. Never blocks (timeout=0). */
  async messagesAfter(token, lastKnownId, limit = 200) {
    const r = await this.request("GET", `${SPREED}/v1/chat/${token}`, {
      query: {
        lookIntoFuture: 1, timeout: 0, limit, lastKnownMessageId: lastKnownId, includeLastKnown: 0,
        setReadMarker: 0, markNotificationsAsRead: 0, noStatusUpdate: 1,
      },
    });
    return (r.data || []).slice().sort((a, b) => a.id - b.id);
  }

  /** Messages strictly before `beforeId` (or newest when 0), newest first as returned. */
  async messagesBefore(token, beforeId, limit = 200) {
    const r = await this.request("GET", `${SPREED}/v1/chat/${token}`, {
      query: {
        lookIntoFuture: 0, limit, lastKnownMessageId: beforeId || undefined, includeLastKnown: 0,
        setReadMarker: 0, markNotificationsAsRead: 0, noStatusUpdate: 1,
      },
    });
    return r.data || [];
  }

  /** referenceId (≤ 64 chars) is echoed back on the message, so a sender can recognise its own posts. */
  async send(token, message, { replyTo, silent = false, referenceId } = {}) {
    return this.ocs("POST", `${SPREED}/v1/chat/${token}`, {
      body: { message, replyTo: replyTo || undefined, silent, actorDisplayName: "", referenceId: referenceId || undefined },
    });
  }

  async react(token, messageId, reaction) {
    await this.ocs("POST", `${SPREED}/v1/reaction/${token}/${messageId}`, { body: { reaction } }).catch(() => {});
  }

  async unreact(token, messageId, reaction) {
    await this.ocs("DELETE", `${SPREED}/v1/reaction/${token}/${messageId}`, { body: { reaction } }).catch(() => {});
  }

  async setReadMarker(token, lastReadMessage) {
    await this.ocs("POST", `${SPREED}/v1/chat/${token}/read`, { body: { lastReadMessage } }).catch(() => {});
  }
}

/** Text of a Talk message with {placeholders} replaced: mentions as @Name, files as 📎 name. */
export function renderMessage(msg, { fileLabel } = {}) {
  let text = String(msg.message ?? "");
  const params = msg.messageParameters && typeof msg.messageParameters === "object" ? msg.messageParameters : {};
  for (const [key, p] of Object.entries(params)) {
    if (!p || typeof p !== "object") continue;
    let rep = p.name || key;
    if (p.type === "user" || p.type === "guest" || p.type === "user-group" || p.type === "group") rep = `@${p.name || p.id}`;
    else if (p.type === "call") rep = "@all";
    else if (p.type === "file") rep = fileLabel ? fileLabel(p) : `📎 ${p.name}`;
    text = text.split(`{${key}}`).join(rep);
  }
  return text;
}

export function mentionsUser(msg, uid) {
  const params = msg.messageParameters && typeof msg.messageParameters === "object" ? msg.messageParameters : {};
  return Object.values(params).some((p) => p && typeof p === "object" && p.type === "user" && p.id === uid);
}

/**
 * notify_push listener: authenticates over the websocket from the capabilities endpoint and
 * calls onEvent(type) for every push message (notify_notification, notify_activity, ...).
 * Reconnects with backoff; `connected` reports liveness so the caller can poll faster when down.
 */
export class PushListener {
  constructor({ client, password, onEvent, log = () => {} }) {
    this.client = client;
    this.password = password;
    this.onEvent = onEvent;
    this.log = log;
    this.connected = false;
    this.stopped = false;
    this.backoffMs = 2000;
  }

  async start() {
    let endpoint = null;
    try {
      endpoint = (await this.client.capabilities())?.notify_push?.endpoints?.websocket || null;
    } catch (err) {
      this.log(`push: capabilities failed: ${err.message}`);
    }
    if (!endpoint) {
      this.log("push: notify_push not available; polling only");
      return false;
    }
    this.endpoint = endpoint;
    this.connect();
    return true;
  }

  connect() {
    if (this.stopped) return;
    let ws;
    try {
      ws = new WebSocket(this.endpoint);
    } catch (err) {
      this.log(`push: connect failed: ${err.message}`);
      this.retry();
      return;
    }
    this.ws = ws;
    ws.onopen = () => {
      ws.send(this.client.user);
      ws.send(this.password);
    };
    ws.onmessage = (ev) => {
      const data = String(ev.data);
      if (data === "authenticated") {
        this.connected = true;
        this.backoffMs = 2000;
        this.log("push: authenticated");
        return;
      }
      if (data.startsWith("err:")) {
        this.log(`push: ${data.slice(0, 80)}`);
        return;
      }
      this.onEvent(data.split(" ")[0]);
    };
    ws.onerror = () => {};
    ws.onclose = () => {
      if (this.connected) this.log("push: disconnected");
      this.connected = false;
      this.retry();
    };
  }

  retry() {
    if (this.stopped) return;
    const delay = this.backoffMs;
    this.backoffMs = Math.min(this.backoffMs * 2, 120000);
    setTimeout(() => this.connect(), delay).unref();
  }

  stop() {
    this.stopped = true;
    try { this.ws?.close(); } catch { /* already closed */ }
  }
}
