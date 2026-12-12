// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-data.mjs — named, operator-defined data queries for chat-agent-broker.mjs.
// The model never writes a query. An operator-owned adapter (broker.data.command) describes a
// fixed set of named queries and runs them; the broker only chooses which one, with parameters
// it has validated against the adapter's own declaration:
//   <command> describe          → {"queries": {"<name>": {description, visibility, groups?, params}}}
//   <command> run <name>        ← validated params as JSON on stdin; → JSON on stdout
// visibility "public": any channel. "team": only when every participant is a known account
// (no guests, e-mail, federated or bot participants). groups (Nextcloud group IDs, optional)
// narrows a query further: every reader must also belong to at least one listed group, judged
// from the reconciled group roles; unknown membership fails closed. Adapter exit 3 means bad input (stderr is
// the message shown); any other failure is a 502 with no adapter output. The adapter gets a
// minimal environment plus the variables named in broker.data.env, and every run is logged.

import { execFile } from "node:child_process";
import { isAbsolute } from "node:path";
import { BrokerError } from "./chat-agent-broker-paths.mjs";

const CATALOG_CACHE_MS = 10 * 60000;
const NAME_RE = /^[a-z][a-z0-9_]{0,47}$/;
const BASE_ENV = ["PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "SSH_AUTH_SOCK"];
const VISIBILITY = new Set(["public", "team"]);
const INPUT_ERROR_EXIT = 3;

const clamp = (value, fallback, lo, hi) => Math.min(Math.max(Number(value) || fallback, lo), hi);
const isObject = (v) => Boolean(v) && typeof v === "object";
const bad = (name, problem) => new BrokerError(400, `parameter ${name} ${problem}`);

function execAdapter(command, args, { input, timeout, maxBytes, env }) {
  return new Promise((resolve, reject) => {
    const opts = { timeout, maxBuffer: maxBytes, env, killSignal: "SIGKILL" };
    const child = execFile(command[0], [...command.slice(1), ...args], opts, (err, stdout, stderr) => {
      if (err) return reject(Object.assign(err, { stderr: String(stderr || "") }));
      resolve(String(stdout));
    });
    child.stdin.end(input ?? "");
  });
}

// Each check returns a problem description, or a falsy value when the value passes.
const INT_CHECKS = [
  (n) => !Number.isInteger(n) && "must be an integer",
  (n, s) => s.min !== undefined && n < s.min && `must be at least ${s.min}`,
  (n, s) => s.max !== undefined && n > s.max && `must be at most ${s.max}`,
];
const maxLength = (s) => clamp(s.maxLength, 200, 1, 1000);
const STRING_CHECKS = [
  (v, s) => v.length > maxLength(s) && `is longer than ${maxLength(s)} characters`,
  (v, s) => v.length < (s.minLength || 0) && `needs at least ${s.minLength} characters`,
  (v, s) => s.pattern && !new RegExp(s.pattern).test(v) && "has an invalid format",
  (v, s) => Array.isArray(s.enum) && !s.enum.includes(v) && `must be one of: ${s.enum.join(", ")}`,
];

function missing(name, spec) {
  if (spec.default !== undefined) return spec.default;
  if (spec.required) throw bad(name, "is required");
  return null;
}

/** One validated parameter value (null when absent and optional), or throws a 400. */
function coerce(name, spec, raw) {
  if (raw === null || raw === "") return missing(name, spec);
  const isInt = spec.type === "int";
  const value = isInt ? Number(raw) : String(raw).replace(/[\u0000-\u001f\u007f]/g, " ").trim();
  const problem = (isInt ? INT_CHECKS : STRING_CHECKS).map((check) => check(value, spec)).find(Boolean);
  if (problem) throw bad(name, problem);
  return value;
}

function cleanParams(params) {
  const entries = Object.entries(isObject(params) ? params : {})
    .filter(([p, spec]) => NAME_RE.test(p) && isObject(spec))
    .map(([p, spec]) => [p, { ...spec, type: spec.type === "int" ? "int" : "string" }]);
  return Object.fromEntries(entries);
}

/** Group IDs as non-empty strings; a malformed list becomes a group nobody is in (fail closed). */
function cleanGroups(groups) {
  if (groups === undefined || groups === null) return [];
  const ok = Array.isArray(groups) ? groups.filter((g) => typeof g === "string" && g.trim()).map((g) => g.trim()) : [];
  return ok.length ? ok.slice(0, 50) : ["\u0000invalid-groups"];
}

/** The adapter's declaration, keeping only well-formed queries and parameters. */
function cleanCatalog(raw) {
  const queries = isObject(raw) && isObject(raw.queries) ? raw.queries : {};
  const entries = Object.entries(queries)
    .filter(([name, q]) => NAME_RE.test(name) && isObject(q))
    .map(([name, q]) => {
      const groups = cleanGroups(q.groups);
      return [name, {
        description: String(q.description || "").slice(0, 500),
        // A group restriction implies team: every reader must be a known account first.
        visibility: !groups.length && VISIBILITY.has(q.visibility) ? q.visibility : "team",
        ...(groups.length ? { groups } : {}),
        params: cleanParams(q.params),
      }];
    });
  return Object.fromEntries(entries);
}

/** {user: [group]} for each reader from the reconciled roles; a missing or non-list entry is []. */
export function userGroups(users, roles) {
  return Object.fromEntries(users.map((u) => [u, Array.isArray(roles[u]) ? roles[u] : []]));
}

/** Why this audience may not run q, or "" when it may. aud: {users, unknown, groups}. */
export function denial(name, q, aud) {
  if (q.visibility === "team" && aud.unknown.length) {
    return `${name} is team-only and this channel has participants without a known account`;
  }
  if (!q.groups) return "";
  const listed = new Set(q.groups);
  const outside = aud.users.filter((u) => !(aud.groups?.[u] || []).some((g) => listed.has(g)));
  if (!aud.users.length || outside.length) {
    return `${name} is limited to members of ${q.groups.join(", ")}; this channel has ${outside.length || "no"} reader(s) outside those groups (ask in a direct message or a channel of those groups)`;
  }
  return "";
}

/** The BrokerError for a failed adapter run; logs why without echoing adapter output. */
function adapterError(err, tag, log) {
  if (err.code === INPUT_ERROR_EXIT) {
    log(`${tag}: rejected`);
    return new BrokerError(400, err.stderr.trim().split("\n").at(-1)?.slice(0, 300) || "invalid request");
  }
  log(`${tag}: failed (${err.killed ? "timeout" : `exit ${err.code ?? err.signal}`})`);
  return new BrokerError(502, "the data query failed; try again later or ask a maintainer");
}

function parseResult(stdout, tag, log) {
  try {
    return JSON.parse(stdout);
  } catch {
    log(`${tag}: adapter returned non-JSON`);
    throw new BrokerError(502, "the data adapter returned an invalid response");
  }
}

export class DataDesk {
  constructor(dataCfg, log) {
    const command = dataCfg.command;
    if (!Array.isArray(command) || !command.every((c) => typeof c === "string") || !isAbsolute(command[0] || "")) {
      throw new Error("broker.data.command must be an array of strings starting with an absolute path");
    }
    this.command = command;
    this.timeout = clamp(dataCfg.timeoutSeconds, 30, 5, 120) * 1000;
    this.maxBytes = clamp(dataCfg.maxBytes, 256 * 1024, 4096, 4 * 1024 * 1024);
    this.envNames = (dataCfg.env || []).filter((n) => /^[A-Z_][A-Z0-9_]*$/.test(n));
    this.log = log;
    this.cache = { at: 0, queries: null };
  }

  exec(args, input) {
    const names = [...BASE_ENV, ...this.envNames].filter((n) => process.env[n] !== undefined);
    const env = Object.fromEntries(names.map((n) => [n, process.env[n]]));
    return execAdapter(this.command, args, { input, timeout: this.timeout, maxBytes: this.maxBytes, env });
  }

  async catalog() {
    if (this.cache.queries && Date.now() - this.cache.at < CATALOG_CACHE_MS) return this.cache.queries;
    const out = await this.exec(["describe"]).catch((err) => {
      this.log(`broker data describe failed: ${err.message.split("\n")[0]}`);
      throw new BrokerError(502, "the data adapter is unavailable");
    });
    this.cache = { at: Date.now(), queries: cleanCatalog(parseResult(out, "data describe", this.log)) };
    return this.cache.queries;
  }

  async list() {
    return { queries: await this.catalog() };
  }

  /** The named query, if it exists and this channel may run it. */
  async query(name, aud) {
    const queries = await this.catalog();
    const q = NAME_RE.test(String(name)) ? queries[name] : null;
    if (!q) throw new BrokerError(404, `unknown query ${name || "(none)"}: GET /v1/data lists them`);
    const why = denial(name, q, aud);
    if (why) throw new BrokerError(403, why);
    return q;
  }

  /** Names of the queries this channel's audience may run; null when the catalog is unavailable. */
  async allowed(aud) {
    const queries = await this.catalog().catch(() => null);
    return queries ? Object.keys(queries).filter((n) => !denial(n, queries[n], aud)) : null;
  }

  /** Run one named query. aud: {users, unknown}; turn: the live turn; where: {channel}. */
  async run(name, searchParams, aud, turn, where) {
    const q = await this.query(name, aud);
    const params = {};
    for (const [p, spec] of Object.entries(q.params)) {
      const v = coerce(p, spec, searchParams.get(p));
      if (v !== null) params[p] = v;
    }
    const who = [...new Set(turn.mentions.map((m) => m.actorId))].join(",");
    const tag = `data ${name} ${JSON.stringify(params).slice(0, 200)} for ${who || "?"} in ${where.channel}`;
    const stdout = await this.exec(["run", name], JSON.stringify(params)).catch((err) => {
      throw adapterError(err, tag, this.log);
    });
    const result = parseResult(stdout, tag, this.log);
    this.log(`${tag}: ok (${stdout.length} bytes)`);
    return { query: name, params, readAt: new Date().toISOString(), result };
  }
}
