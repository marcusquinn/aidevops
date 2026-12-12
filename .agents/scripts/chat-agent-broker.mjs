// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker.mjs — per-turn capability broker for chat-agent-bridge.mjs.
//
// One sandboxed `opencode serve` runs every channel of a profile, so the sandbox cannot tell
// channels apart. The bridge can: it runs outside the sandbox and knows each channel's
// participants and each turn's requesters. This loopback HTTP service lets a session
//   - read files of a desktop-synced Nextcloud tree, limited to what everyone in the channel
//     may see (chat-agent-broker-files.mjs), and
//   - file review-held GitHub issues on one repository (chat-agent-broker-issues.mjs), and
//   - run named, operator-defined read-only data queries (chat-agent-broker-data.mjs),
// using a capability the bridge puts in that turn's system prompt. A capability is
// `<turnId>.<hmac>` and is valid only while that turn is live, so it never works from another
// channel or after the turn has ended. The HMAC key lives outside the sandbox.

import { createServer } from "node:http";
import { createHmac, timingSafeEqual } from "node:crypto";
import { join } from "node:path";
import { homedir } from "node:os";
import { NextcloudClient } from "./chat-agent-talk.mjs";
import { FileScope } from "./chat-agent-broker-files.mjs";
import { BrokerError, cleanRel, scopeRoots } from "./chat-agent-broker-paths.mjs";
import { loadKey, send, readBody } from "./chat-agent-broker-http.mjs";
import { IssueDesk } from "./chat-agent-broker-issues.mjs";
import { DataDesk } from "./chat-agent-broker-data.mjs";
import { brokerPromptSection } from "./chat-agent-broker-prompt.mjs";

const AUDIENCE_CACHE_MS = 60000;
const MAX_LINKS = 25;

/** Nextcloud users a Talk participant stands for, or null when it is not a known account. */
function participantUsers(p, roles) {
  if (p.actorType === "users") return [p.actorId];
  // Talk also lists each group member as a user participant; expand from roles as well.
  if (p.actorType === "groups") return Object.keys(roles).filter((u) => (roles[u] || []).includes(p.actorId));
  return null;
}

const findLimit = (value) => Math.min(200, Math.max(1, Number(value) || 50));
const FEATURES = { files: "file access", issues: "issue filing", data: "data querying" };

// Handlers return {status?, body, headers?} or {stream, size}. Every route needs a live capability.
const ROUTES = {
  "GET /v1/scope": (b, c) => b.scopeInfo(c.turn),
  "GET /v1/files/list": async (b, c) => ({ body: b.need("files").list(c.path(), await c.roots()) }),
  "GET /v1/files/find": async (b, c) => ({ body: b.need("files").find(c.q.get("q"), c.path(), await c.roots(), findLimit(c.q.get("limit"))) }),
  "GET /v1/files/read": async (b, c) => {
    const r = await b.need("files").read(c.path(), await c.roots(), c.q.get("offset"), c.q.get("limit"));
    return { body: r.text, headers: { "X-Total-Chars": String(r.total), "X-Offset": String(r.offset) } };
  },
  "GET /v1/files/raw": async (b, c) => b.need("files").raw(c.path(), await c.roots()),
  "GET /v1/files/link": async (b, c) => ({ body: await b.links(c.q.getAll("path"), await c.roots()) }),
  "POST /v1/issues": (b, c) => b.fileIssue(c.turn, c.req),
  "GET /v1/issues/search": async (b, c) => ({ body: await b.need("issues").search(c.q.get("q")) }),
  "GET /v1/issues/view": async (b, c) => ({ body: await b.need("issues").view(c.q.get("number")) }),
  "GET /v1/data": async (b) => ({ body: await b.need("data").list() }),
  "GET /v1/data/run": async (b, c) => ({
    body: await b.need("data").run(c.q.get("name"), c.q, await b.audience(c.turn.token), c.turn, b.where(c.turn)),
  }),
};


export class Broker {
  constructor(ctx) {
    this.ctx = ctx;
    const { cfg } = ctx;
    this.cfg = cfg.broker;
    if (!Number.isInteger(this.cfg.port)) throw new Error("broker.port is required");
    this.key = loadKey(this.cfg.keyFile || join(homedir(), ".config", "aidevops", "chat-agent", `${cfg.profile}.broker-key`));
    this.files = this.cfg.files?.localRoot ? new FileScope(this.cfg.files) : null;
    this.issues = this.cfg.issues?.repo ? new IssueDesk(this.cfg.issues, ctx.log) : null;
    this.data = this.cfg.data?.command ? new DataDesk(this.cfg.data, ctx.log) : null;
    const f = this.cfg.files || {};
    this.dav = f.davUserEnv && process.env[f.davUserEnv] && process.env[f.davPasswordEnv]
      ? new NextcloudClient({ baseUrl: cfg.nextcloud.url, user: process.env[f.davUserEnv], password: process.env[f.davPasswordEnv] })
      : null;
    this.audiences = new Map();
    this.url = `http://127.0.0.1:${this.cfg.port}`;
  }

  sign(token, turnId) {
    return createHmac("sha256", this.key).update(`${this.ctx.cfg.profile}:${token}:${turnId}`).digest("hex").slice(0, 40);
  }

  capability(turn) {
    return `${turn.id}.${this.sign(turn.token, turn.id)}`;
  }

  /** The live turn a capability belongs to, or a 401. */
  verify(header) {
    const cap = String(header || "").replace(/^Bearer\s+/i, "").trim();
    const [turnId, mac] = cap.split(".");
    if (!turnId || !mac) throw new BrokerError(401, "missing capability (Authorization: Bearer <capability>)");
    const turn = Object.values(this.ctx.state.turns).find((t) => t.id === turnId);
    if (!turn) throw new BrokerError(401, "capability expired: it is valid only during the turn it was issued for");
    const want = Buffer.from(this.sign(turn.token, turn.id));
    const got = Buffer.from(mac);
    if (want.length !== got.length || !timingSafeEqual(want, got)) throw new BrokerError(401, "invalid capability");
    return turn;
  }

  /**
   * {users, unknown, groups}: everyone who reads this channel, and each user's Nextcloud groups
   * from the reconciled roles (missing → []). Unknown participants fail file scope closed.
   */
  async audience(token) {
    const hit = this.audiences.get(token);
    if (hit && Date.now() - hit.at < AUDIENCE_CACHE_MS) return hit.value;
    const { nc, uid, state, cfg } = this.ctx;
    const users = new Set();
    const unknown = [];
    const roles = { ...cfg.users, ...state.roles };
    for (const p of await nc.participants(token)) {
      const found = participantUsers(p, roles);
      if (!found) unknown.push(`${p.actorType}:${p.displayName || p.actorId}`);
      for (const u of found || []) if (u !== uid) users.add(u);
    }
    const sorted = [...users].sort();
    const groups = Object.fromEntries(sorted.map((u) => [u, Array.isArray(roles[u]) ? roles[u] : []]));
    const value = { users: sorted, unknown, groups };
    this.audiences.set(token, { at: Date.now(), value });
    return value;
  }

  /** {aud, roots, reason}: roots is empty (fail closed) for unknown participants or a stale access map. */
  async roots(token) {
    const aud = await this.audience(token);
    if (aud.unknown.length) return { aud, roots: [], reason: "the channel has participants without a known Nextcloud account" };
    const { access, accessAt } = this.ctx.state;
    const maxAge = (this.cfg.files?.maxAccessAgeMinutes || 60) * 60000;
    if (!access || !accessAt || Date.now() - accessAt > maxAge) return { aud, roots: [], reason: "the access map is missing or stale (provisioner not run recently)" };
    return { aud, roots: scopeRoots(aud.users, access), reason: "" };
  }

  /** The configured feature (files, issues or data), or a 404 naming what is missing. */
  need(feature) {
    if (!this[feature]) throw new BrokerError(404, `${FEATURES[feature]} is not configured for this agent`);
    return this[feature];
  }

  async links(paths, roots) {
    if (!this.dav) throw new BrokerError(404, "file links are not configured (broker.files.davUserEnv)");
    const prefix = cleanRel(this.cfg.files.remoteRoot || "");
    const out = [];
    for (const p of paths.slice(0, MAX_LINKS)) {
      const rel = cleanRel(p);
      this.files.resolve(rel, roots);
      const id = await this.dav.fileId(prefix ? `${prefix}/${rel}` : rel);
      out.push({ path: rel, url: id ? `${this.ctx.cfg.nextcloud.url}/f/${id}` : null });
    }
    return { links: out };
  }

  where(turn) {
    const rs = this.ctx.roomState(turn.token);
    return { channel: rs.name || turn.token, url: `${this.ctx.cfg.nextcloud.url}/call/${turn.token}`, messageId: turn.mentions.at(-1)?.id };
  }

  async scopeInfo(turn) {
    const { aud, roots, reason } = await this.roots(turn.token);
    const body = {
      channel: this.where(turn).channel,
      requesters: [...new Set(turn.mentions.map((m) => m.actorId))],
      audience: aud.users,
      unknownParticipants: aud.unknown,
      fileRoots: this.files ? roots : null,
      issues: this.issues ? { repo: this.issues.repo, filedThisTurn: turn.issuesFiled || [], held: !this.issues.maintainerTurn(turn) } : null,
      data: this.data ? { teamQueries: aud.unknown.length === 0, queriesHere: await this.data.allowed(aud) } : null,
    };
    if (this.files && reason) body.fileScopeClosed = reason;
    return { body };
  }

  async fileIssue(turn, req) {
    const desk = this.need("issues");
    const created = await desk.create(await readBody(req), turn, this.where(turn), this.ctx.cfg.displayName);
    this.ctx.save();
    return { status: 201, body: created };
  }

  async route(req, res) {
    const url = new URL(req.url, this.url);
    const turn = this.verify(req.headers.authorization);
    const key = `${req.method} ${url.pathname}`;
    const handler = ROUTES[key];
    if (!handler) throw new BrokerError(404, `unknown endpoint ${key}`);
    const call = { turn, req, q: url.searchParams, path: () => cleanRel(url.searchParams.get("path")), roots: async () => (await this.roots(turn.token)).roots };
    const out = await handler(this, call);
    if (out.stream) {
      res.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": String(out.size) });
      out.stream.pipe(res);
      return;
    }
    send(res, out.status || 200, out.body, out.headers);
  }

  start() {
    this.server = createServer((req, res) => {
      this.route(req, res).catch((err) => {
        const status = err instanceof BrokerError ? err.status : 500;
        if (status >= 500) this.ctx.log(`broker ${req.method} ${req.url?.split("?")[0]} failed: ${err.message}`);
        if (!res.headersSent) send(res, status, { error: err.message });
        else res.destroy();
      });
    });
    return new Promise((resolve, reject) => {
      this.server.once("error", reject);
      this.server.listen(this.cfg.port, "127.0.0.1", () => {
        this.ctx.log(`broker listening on ${this.url} (files: ${this.files ? "on" : "off"}, issues: ${this.issues ? this.issues.repo : "off"}, data: ${this.data ? "on" : "off"})`);
        resolve();
      });
    });
  }

  /** System prompt section for one turn: the capability and how to use it. */
  promptSection(turn) {
    return brokerPromptSection(this, this.capability(turn), turn);
  }
}

export function startBroker(ctx) {
  if (!ctx.cfg.broker) return Promise.resolve(null);
  const broker = new Broker(ctx);
  ctx.broker = broker;
  return broker.start().then(() => broker, (err) => {
    ctx.log(`broker failed to start: ${err.message}`);
    throw err;
  });
}
