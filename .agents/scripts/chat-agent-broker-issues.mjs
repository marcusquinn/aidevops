// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-issues.mjs — review-held GitHub issue filing for chat-agent-broker.mjs.
// The bridge, not the model, decides the repository, the labels and the requester: issues
// carry `hold-for-review` (never a dispatch label) plus one requester label per person whose
// mention started the turn, and a footer naming the channel and message. The one exception:
// when every requester is a configured maintainer (Talk user IDs and groups resolved by the
// server, never by the model), the hold is replaced by `maintainerLabels`, unless the request
// asks to keep it. Creation goes through gh-write-helper.sh so label normalisation and the
// signature apply.

import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { BrokerError } from "./chat-agent-broker-paths.mjs";

const HOLD = "hold-for-review";
const ORIGIN = "origin:interactive";
const FORBIDDEN = new Set(["auto-dispatch", "force-dispatch", "status:available", "status:queued"]);
const LABEL_CACHE_MS = 10 * 60000;
const WRITE_HELPER = fileURLToPath(new URL("./gh-write-helper.sh", import.meta.url));

function gh(args, { input, timeout = 120000, env } = {}) {
  return new Promise((resolve, reject) => {
    const opts = { maxBuffer: 16 * 1024 * 1024, timeout, ...(env ? { env: { ...process.env, ...env } } : {}) };
    const child = execFile(args[0], args.slice(1), opts, (err, stdout, stderr) => {
      if (err) return reject(new Error(`${String(stderr || err.message).trim().split("\n").slice(-3).join(" ")}`));
      resolve(String(stdout));
    });
    if (input !== undefined) {
      child.stdin.end(input);
    }
  });
}

/** Label-safe requester id: lower case, [a-z0-9._-], at most 40 characters. */
export function requesterLabel(prefix, actorId) {
  const id = String(actorId).toLowerCase().replace(/[^a-z0-9._-]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 40);
  return id ? `${prefix}${id}` : "";
}

/** Footer naming who asked, where, and whether the issue is held for review. */
function issueFooter(people, where, agentName, held) {
  const asked = people.map((p) => `${p.name || p.actorId} (@${p.actorId})`).join(", ");
  const by = agentName ? ` · filed by ${agentName}` : "";
  const status = held
    ? `**Held for maintainer review** (\`${HOLD}\`): a maintainer confirms, clarifies, declines or asks for more information before any work is dispatched.`
    : "**Filed by a maintainer**: confirmed in chat, so not held for review.";
  return ["", "---", `Requested in team chat by ${asked} · channel [${where.channel}](${where.url}) · message #${where.messageId}${by}.`, "", status].join("\n");
}

export class IssueDesk {
  constructor(issuesCfg, log) {
    if (!/^[\w.-]+\/[\w.-]+$/.test(issuesCfg.repo || "")) throw new Error("broker.issues.repo must be owner/repo");
    this.cfg = {
      labels: [], typeLabels: { bug: "bug", request: "enhancement" }, requesterLabelPrefix: "requester:", maxPerTurn: 3,
      maintainers: [], maintainerGroups: [], maintainerLabels: ["auto-dispatch"],
      ...issuesCfg,
    };
    this.repo = this.cfg.repo;
    this.marker = this.cfg.markerLabel || "";
    this.maintainers = new Set(this.cfg.maintainers);
    this.maintainerGroups = new Set(this.cfg.maintainerGroups);
    this.log = log;
    this.labels = { at: 0, names: new Set() };
  }

  /** True when the turn has requesters and every one is a configured maintainer. */
  maintainerTurn(turn) {
    const isMaintainer = (m) => this.maintainers.has(m.actorId) || (m.groups || []).some((g) => this.maintainerGroups.has(g));
    return turn.mentions.length > 0 && turn.mentions.every(isMaintainer);
  }

  /** Labels before type and requester labels; held issues never carry a dispatch label. */
  baseLabels(held) {
    const set = new Set(this.cfg.labels);
    if (this.marker) set.add(this.marker);
    for (const l of set) if (FORBIDDEN.has(l)) set.delete(l);
    for (const l of held ? [HOLD] : this.cfg.maintainerLabels) set.add(l);
    return set;
  }

  async ensureLabels(names) {
    if (Date.now() - this.labels.at > LABEL_CACHE_MS) {
      const out = await gh(["gh", "label", "list", "--repo", this.repo, "--limit", "1000", "--json", "name", "--jq", ".[].name"]);
      this.labels = { at: Date.now(), names: new Set(out.split("\n").filter(Boolean)) };
    }
    for (const name of names) {
      if (this.labels.names.has(name)) continue;
      const desc = name.startsWith(this.cfg.requesterLabelPrefix) ? "Requested via team chat by this person" : "Created by the chat agent broker";
      await gh(["gh", "label", "create", name, "--repo", this.repo, "--color", "c5def5", "--description", desc])
        .catch((err) => { if (!/already exists/i.test(err.message)) throw err; });
      this.labels.names.add(name);
    }
  }

  /** {kind, title, text} of a valid request, or a 4xx naming what is wrong. */
  validate({ type, title, body }, turn) {
    const kind = String(type || "").toLowerCase();
    if (!this.cfg.typeLabels[kind]) throw new BrokerError(400, `type must be one of: ${Object.keys(this.cfg.typeLabels).join(", ")}`);
    const cleanTitle = String(title || "").replace(/\s+/g, " ").trim().slice(0, 200);
    if (cleanTitle.length < 8) throw new BrokerError(400, "title is required (at least 8 characters)");
    const text = String(body || "").trim();
    if (text.length < 20) throw new BrokerError(400, "body is required: the clarified request, context and acceptance criteria");
    if (text.length > 60000) throw new BrokerError(413, "body is too long (60000 characters at most)");
    turn.issuesFiled ||= [];
    if (turn.issuesFiled.length >= this.cfg.maxPerTurn) throw new BrokerError(429, `at most ${this.cfg.maxPerTurn} issues per request`);
    return { kind, title: cleanTitle, text };
  }

  /** {number, url} of the created issue. who: [{actorId, name}], where: {channel, url, messageId}. */
  async create(request, turn, where, agentName) {
    const { kind, title: cleanTitle, text } = this.validate(request, turn);
    const people = [...new Map(turn.mentions.map((m) => [m.actorId, m])).values()];
    const held = request.hold === true || !this.maintainerTurn(turn);
    const labels = this.baseLabels(held);
    labels.add(this.cfg.typeLabels[kind]);
    for (const p of people) {
      const l = requesterLabel(this.cfg.requesterLabelPrefix, p.actorId);
      if (l) labels.add(l);
    }
    await this.ensureLabels(labels);
    const footer = issueFooter(people, where, agentName, held);
    // A person asked for it, so origin:interactive (the bridge runs headless and would otherwise
    // be detected as a worker). No self-assignment: the maintainer triages, nobody owns it yet.
    labels.add(ORIGIN);
    const args = [WRITE_HELPER, "issue", "create", "--repo", this.repo, "--title", cleanTitle, "--body-file", "-", "--label", [...labels].join(",")];
    const out = await gh(args, { input: text + "\n" + footer + "\n", timeout: 180000, env: { AIDEVOPS_GH_SKIP_AUTO_ASSIGNMENT: "1" } });
    const url = out.split("\n").map((s) => s.trim()).find((s) => /^https:\/\/github\.com\/.+\/issues\/\d+$/.test(s));
    if (!url) throw new BrokerError(502, "issue creation returned no URL");
    const number = Number(url.split("/").pop());
    turn.issuesFiled.push(number);
    this.log(`issue #${number} filed on ${this.repo} for ${people.map((p) => p.actorId).join(",")}${held ? "" : " (maintainer, not held)"}`);
    return { number, url, held, labels: [...labels] };
  }

  /** Duplicate check. Limited to chat-filed (marker) issues unless issues.searchAll is set. */
  async search(q) {
    const query = String(q || "").slice(0, 200);
    if (!query.trim()) throw new BrokerError(400, "q is required");
    if (!this.marker && !this.cfg.searchAll) throw new BrokerError(404, "issue search is not enabled (broker.issues.markerLabel)");
    const args = ["gh", "issue", "list", "--repo", this.repo, "--state", "all", "--limit", "15", "--search", query];
    if (!this.cfg.searchAll) args.push("--label", this.marker);
    const out = await gh([...args, "--json", "number,title,state,url,labels",
      "--jq", "[.[] | {number, title, state, url, labels: [.labels[].name]}]"]);
    return { results: JSON.parse(out || "[]") };
  }

  /** Only issues carrying the marker label (filed from chat) are viewable from chat. */
  async view(number) {
    if (!this.marker) throw new BrokerError(404, "issue viewing is not enabled (broker.issues.markerLabel)");
    const n = Number(number);
    if (!Number.isInteger(n) || n < 1) throw new BrokerError(400, "number is required");
    const out = await gh(["gh", "issue", "view", String(n), "--repo", this.repo, "--json", "number,title,state,url,labels,body,comments,closedAt,createdAt"]);
    const issue = JSON.parse(out);
    const labels = issue.labels.map((l) => l.name);
    if (!labels.includes(this.marker)) throw new BrokerError(403, `only issues labelled ${this.marker} can be viewed from chat`);
    return {
      number: issue.number, title: issue.title, state: issue.state, url: issue.url, labels, createdAt: issue.createdAt, closedAt: issue.closedAt,
      body: issue.body, comments: issue.comments.map((c) => ({ author: c.author?.login, createdAt: c.createdAt, body: c.body })),
    };
  }
}
