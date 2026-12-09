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
//   - file review-held GitHub issues on one repository (chat-agent-broker-issues.mjs),
// using a capability the bridge puts in that turn's system prompt. A capability is
// `<turnId>.<hmac>` and is valid only while that turn is live, so it never works from another
// channel or after the turn has ended. The HMAC key lives outside the sandbox.

import { createServer } from "node:http";
import { createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { readFileSync, writeFileSync, existsSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { NextcloudClient } from "./chat-agent-talk.mjs";
import { FileScope, BrokerError, cleanRel, scopeRoots } from "./chat-agent-broker-files.mjs";
import { IssueDesk } from "./chat-agent-broker-issues.mjs";

const AUDIENCE_CACHE_MS = 60000;
const MAX_BODY = 256 * 1024;
const MAX_LINKS = 25;

function loadKey(file) {
  if (!existsSync(file)) {
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, randomBytes(32).toString("hex"), { mode: 0o600 });
  }
  const key = readFileSync(file, "utf8").trim();
  if (key.length < 32) throw new Error(`broker key ${file} is too short`);
  return key;
}

function send(res, status, body, headers = {}) {
  const json = typeof body === "string" ? body : JSON.stringify(body, null, 1);
  res.writeHead(status, { "Content-Type": typeof body === "string" ? "text/plain; charset=utf-8" : "application/json", ...headers });
  res.end(json);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (c) => {
      size += c.length;
      if (size > MAX_BODY) {
        reject(new BrokerError(413, "request body too large"));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => {
      try {
        resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : {});
      } catch {
        reject(new BrokerError(400, "body must be JSON"));
      }
    });
    req.on("error", reject);
  });
}

export class Broker {
  constructor(ctx) {
    this.ctx = ctx;
    const { cfg } = ctx;
    this.cfg = cfg.broker;
    if (!Number.isInteger(this.cfg.port)) throw new Error("broker.port is required");
    this.key = loadKey(this.cfg.keyFile || join(homedir(), ".config", "aidevops", "chat-agent", `${cfg.profile}.broker-key`));
    this.files = this.cfg.files?.localRoot ? new FileScope(this.cfg.files) : null;
    this.issues = this.cfg.issues?.repo ? new IssueDesk(this.cfg.issues, ctx.log) : null;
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

  /** {users, unknown}: everyone who reads this channel. Unknown participants fail file scope closed. */
  async audience(token) {
    const hit = this.audiences.get(token);
    if (hit && Date.now() - hit.at < AUDIENCE_CACHE_MS) return hit.value;
    const { nc, uid, state, cfg } = this.ctx;
    const users = new Set();
    const unknown = [];
    const roles = { ...(cfg.users || {}), ...(state.roles || {}) };
    for (const p of await nc.participants(token)) {
      if (p.actorType === "users") {
        if (p.actorId !== uid) users.add(p.actorId);
      } else if (p.actorType === "groups") {
        // Talk also lists each group member as a user participant; expand from roles as well.
        for (const [u, groups] of Object.entries(roles)) if (u !== uid && (groups || []).includes(p.actorId)) users.add(u);
      } else {
        unknown.push(`${p.actorType}:${p.displayName || p.actorId}`);
      }
    }
    const value = { users: [...users].sort(), unknown };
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

  requireFiles() {
    if (!this.files) throw new BrokerError(404, "file access is not configured for this agent");
    return this.files;
  }

  requireIssues() {
    if (!this.issues) throw new BrokerError(404, "issue filing is not configured for this agent");
    return this.issues;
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

  async route(req, res) {
    const url = new URL(req.url, this.url);
    const q = url.searchParams;
    const turn = this.verify(req.headers.authorization);
    const scope = () => this.roots(turn.token);
    const route = `${req.method} ${url.pathname}`;
    switch (route) {
      case "GET /v1/scope": {
        const { aud, roots, reason } = await scope();
        return send(res, 200, {
          ...(this.files && reason ? { fileScopeClosed: reason } : {}),
          channel: this.where(turn).channel,
          requesters: [...new Set(turn.mentions.map((m) => m.actorId))],
          audience: aud.users,
          unknownParticipants: aud.unknown,
          fileRoots: this.files ? roots : null,
          issues: this.issues ? { repo: this.issues.repo, filedThisTurn: turn.issuesFiled || [] } : null,
        });
      }
      case "GET /v1/files/list": return send(res, 200, this.requireFiles().list(cleanRel(q.get("path")), (await scope()).roots));
      case "GET /v1/files/find": {
        const limit = Math.min(200, Math.max(1, Number(q.get("limit")) || 50));
        return send(res, 200, this.requireFiles().find(q.get("q"), cleanRel(q.get("path")), (await scope()).roots, limit));
      }
      case "GET /v1/files/read": {
        const r = await this.requireFiles().read(cleanRel(q.get("path")), (await scope()).roots, q.get("offset"), q.get("limit"));
        return send(res, 200, r.text, { "X-Total-Chars": String(r.total), "X-Offset": String(r.offset) });
      }
      case "GET /v1/files/raw": {
        const { stream, size } = this.requireFiles().raw(cleanRel(q.get("path")), (await scope()).roots);
        res.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": String(size) });
        stream.pipe(res);
        return undefined;
      }
      case "GET /v1/files/link": return send(res, 200, await this.links(q.getAll("path"), (await scope()).roots));
      case "POST /v1/issues": {
        const desk = this.requireIssues();
        const body = await readBody(req);
        const created = await desk.create(body, turn, this.where(turn), this.ctx.cfg.displayName);
        this.ctx.save();
        return send(res, 201, created);
      }
      case "GET /v1/issues/search": return send(res, 200, await this.requireIssues().search(q.get("q")));
      case "GET /v1/issues/view": return send(res, 200, await this.requireIssues().view(q.get("number")));
      default: throw new BrokerError(404, `unknown endpoint ${route}`);
    }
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
        this.ctx.log(`broker listening on ${this.url} (files: ${this.files ? "on" : "off"}, issues: ${this.issues ? this.issues.repo : "off"})`);
        resolve();
      });
    });
  }

  /** System prompt section for one turn: the capability and how to use it. */
  promptSection(turn) {
    const cap = this.capability(turn);
    const h = `-H "Authorization: Bearer ${cap}"`;
    const lines = [
      "## Broker (files and issues)",
      `This turn's capability (valid until you reply; never post it in the channel): \`${cap}\``,
      `Base URL ${this.url}. Every request needs ${h}. Paths are relative to the shared Nextcloud files root; percent-encode them in the quoted URL (\`'${this.url}/v1/files/list?path=Brand%20Assets'\`, \`/\` as %2F). Do not use \`curl -G --data-urlencode\`: the command policy blocks it.`,
      `- \`curl -s ${h} ${this.url}/v1/scope\`: who is in this channel, the requesters, and the folders you may use here.`,
    ];
    if (this.files) {
      lines.push(
        `- \`/v1/files/list?path=\`, \`/v1/files/find?q=&path=\`, \`/v1/files/read?path=&offset=&limit=\` (text; PDF, Word and Excel are extracted), \`/v1/files/raw?path=\` (bytes; save under your scratch folder, delete afterwards)${this.dav ? ", `/v1/files/link?path=` (repeatable: clickable /f/ links; give one for every file you mention)" : ""}.`,
        "- File access is limited to what every person in this channel can see in Nextcloud. A 403 means someone here cannot see it: say so and suggest a direct message or a channel with the right people; never work around it.",
      );
    }
    if (this.issues) {
      lines.push(
        `- Issues on ${this.issues.repo}: \`/v1/issues/search?q=\` (check for duplicates first; ${this.issues.cfg.searchAll ? "titles of all issues" : `only issues labelled ${this.issues.marker}`}), \`/v1/issues/view?number=\`${this.issues.marker ? ` (issues labelled ${this.issues.marker})` : ""}, and \`curl -s ${h} -H 'Content-Type: application/json' -X POST ${this.url}/v1/issues --data @issue.json\` with {"type": "${Object.keys(this.issues.cfg.typeLabels).join("\"|\"")}", "title", "body"}.`,
        "- The broker adds the review hold, the requester labels and a footer naming who asked, here; you cannot change them. File only after the requester has confirmed your summary, and reply with the issue link.",
      );
    }
    return lines.join("\n");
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
