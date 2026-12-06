// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-push.mjs — Nextcloud notify_push websocket listener for chat-agent-bridge.mjs.
// Zero dependencies (Node >= 22: global WebSocket).

/**
 * Authenticates over the websocket advertised by the capabilities endpoint and calls
 * onEvent(type) for every push message (notify_notification, notify_activity, ...).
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
    ws.onmessage = (ev) => this.handle(String(ev.data));
    ws.onerror = () => {};
    ws.onclose = () => {
      if (this.connected) this.log("push: disconnected");
      this.connected = false;
      this.retry();
    };
  }

  handle(data) {
    if (data === "authenticated") {
      this.connected = true;
      this.backoffMs = 2000;
      this.log("push: authenticated");
    } else if (data.startsWith("err:")) {
      this.log(`push: ${data.slice(0, 80)}`);
    } else {
      this.onEvent(data.split(" ")[0]);
    }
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
