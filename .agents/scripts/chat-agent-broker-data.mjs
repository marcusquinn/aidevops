// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-data.mjs — named, operator-defined data queries for chat-agent-broker.mjs.
// The model never writes a query. An operator-owned adapter (broker.data.command) describes a
// fixed set of named queries and runs them; the broker only chooses which one, with parameters
// it has validated against the adapter's own declaration:
//   <command> describe          → {"queries": {"<name>": {description, visibility, params}}}
//   <command> run <name>        ← validated params as JSON on stdin; → JSON on stdout
// visibility "public": any channel. "team": only when every participant is a known account
// (no guests, e-mail, federated or bot participants). Adapter exit 3 means bad input (stderr is
// the message shown); any other failure is a 502 with no adapter output. The adapter gets a
// minimal environment plus the variables named in broker.data.env, and every run is logged.

import { execFile } from "node:child_process";
import { isAbsolute } from "node:path";
import { BrokerError } from "./chat-agent-broker-paths.mjs";

const CATALOG_CACHE_MS = 10 * 60000;
const NAME_RE = /^[a-z][a-z0-9_]{0,47}$/;
const BASE_ENV = ["PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "SSH_AUTH_SOCK"];
const VISIBILITY = new Set(["public", "team"]);

function run(command, args, { input, timeout, maxBytes, env }) {
  return new Promise((resolve, reject) => {
    const opts = { timeout, maxBuffer: maxBytes, env, killSignal: "SIGKILL" };
    const child = execFile(command[0], [...command.slice(1), ...args], opts, (err, stdout, stderr) => {
      if (err) return reject(Object.assign(err, { stderr: String(stderr || "") }));
      resolve(String(stdout));
    });
    child.stdin.end(input ?? "");
  });
}

/** One validated parameter value, or throws a 400. */
function coerce(name, spec, raw) {
  if (raw === null || raw === undefined || raw === "") {
    if (spec.default !== undefined) return spec.default;
    if (spec.required) throw new BrokerError(400, `parameter ${name} is required`);
    return null;
  }
  if (spec.type === "int") {
    const n = Number(raw);
    if (!Number.isInteger(n)) throw new BrokerError(400, `parameter ${name} must be an integer`);
    if (spec.min !== undefined && n < spec.min) throw new BrokerError(400, `parameter ${name} must be at least ${spec.min}`);
    if (spec.max !== undefined && n > spec.max) throw new BrokerError(400, `parameter ${name} must be at most ${spec.max}`);
    return n;
  }
  const s = String(raw).replace(/[\u0000-\u001f\u007f]/g, " ").trim();
  const max = Math.min(Number(spec.maxLength) || 200, 1000);
  if (s.length > max) throw new BrokerError(400, `parameter ${name} is longer than ${max} characters`);
  if (spec.minLength && s.length < spec.minLength) throw new BrokerError(400, `parameter ${name} needs at least ${spec.minLength} characters`);
  if (spec.pattern && !new RegExp(spec.pattern).test(s)) throw new BrokerError(400, `parameter ${name} has an invalid format`);
  if (Array.isArray(spec.enum) && !spec.enum.includes(s)) throw new BrokerError(400, `parameter ${name} must be one of: ${spec.enum.join(", ")}`);
  return s;
}

/** The adapter's declaration, keeping only well-formed queries and parameters. */
function cleanCatalog(raw) {
  const out = {};
  for (const [name, q] of Object.entries(raw?.queries || {})) {
    if (!NAME_RE.test(name) || !q || typeof q !== "object") continue;
    const visibility = VISIBILITY.has(q.visibility) ? q.visibility : "team";
    const params = {};
    for (const [p, spec] of Object.entries(q.params || {})) {
      if (NAME_RE.test(p) && spec && typeof spec === "object") params[p] = { type: spec.type === "int" ? "int" : "string", ...spec };
    }
    out[name] = { description: String(q.description || "").slice(0, 500), visibility, params };
  }
  return out;
}

export class DataDesk {
  constructor(dataCfg, log) {
    const command = dataCfg.command;
    if (!Array.isArray(command) || !command.length || !command.every((c) => typeof c === "string")) throw new Error("broker.data.command must be a non-empty array of strings");
    if (!isAbsolute(command[0])) throw new Error("broker.data.command[0] must be an absolute path");
    this.command = command;
    this.timeout = Math.min(Math.max(Number(dataCfg.timeoutSeconds) || 30, 5), 120) * 1000;
    this.maxBytes = Math.min(Math.max(Number(dataCfg.maxBytes) || 256 * 1024, 4096), 4 * 1024 * 1024);
    this.envNames = (dataCfg.env || []).filter((n) => /^[A-Z_][A-Z0-9_]*$/.test(n));
    this.log = log;
    this.cache = { at: 0, queries: null };
  }

  env() {
    const env = {};
    for (const n of [...BASE_ENV, ...this.envNames]) if (process.env[n] !== undefined) env[n] = process.env[n];
    return env;
  }

  async catalog() {
    if (this.cache.queries && Date.now() - this.cache.at < CATALOG_CACHE_MS) return this.cache.queries;
    let parsed;
    try {
      parsed = JSON.parse(await run(this.command, ["describe"], { timeout: this.timeout, maxBytes: this.maxBytes, env: this.env() }));
    } catch (err) {
      this.log(`broker data describe failed: ${err.message.split("\n")[0]}`);
      throw new BrokerError(502, "the data adapter is unavailable");
    }
    this.cache = { at: Date.now(), queries: cleanCatalog(parsed) };
    return this.cache.queries;
  }

  async list() {
    return { queries: await this.catalog() };
  }

  /** Run one named query. aud: {users, unknown}; who: requester ids; where: {channel}. */
  async run(name, searchParams, aud, who, where) {
    const queries = await this.catalog();
    const q = NAME_RE.test(String(name || "")) ? queries[name] : null;
    if (!q) throw new BrokerError(404, `unknown query ${name || "(none)"}: GET /v1/data lists them`);
    if (q.visibility === "team" && aud.unknown.length) {
      throw new BrokerError(403, `${name} is team-only and this channel has participants without a known account`);
    }
    const params = {};
    for (const [p, spec] of Object.entries(q.params)) {
      const v = coerce(p, spec, searchParams.get(p));
      if (v !== null) params[p] = v;
    }
    const tag = `data ${name} ${JSON.stringify(params).slice(0, 200)} for ${who.join(",") || "?"} in ${where.channel}`;
    let stdout;
    try {
      stdout = await run(this.command, ["run", name], { input: JSON.stringify(params), timeout: this.timeout, maxBytes: this.maxBytes, env: this.env() });
    } catch (err) {
      if (err.code === 3) {
        this.log(`${tag}: rejected`);
        throw new BrokerError(400, err.stderr.trim().split("\n").at(-1)?.slice(0, 300) || "invalid request");
      }
      this.log(`${tag}: failed (${err.killed ? "timeout" : `exit ${err.code ?? err.signal}`})`);
      throw new BrokerError(502, "the data query failed; try again later or ask a maintainer");
    }
    let result;
    try {
      result = JSON.parse(stdout);
    } catch {
      this.log(`${tag}: adapter returned non-JSON`);
      throw new BrokerError(502, "the data adapter returned an invalid response");
    }
    this.log(`${tag}: ok (${stdout.length} bytes)`);
    return { query: name, params, readAt: new Date().toISOString(), result };
  }
}
