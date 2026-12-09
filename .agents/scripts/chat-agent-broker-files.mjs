// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-files.mjs — audience-scoped, read-only access to a desktop-synced
// Nextcloud tree for chat-agent-broker.mjs. Paths are relative to files.localRoot, which mirrors
// the sync account's Nextcloud files root. A path is readable only when it lies under one
// access root of every audience member (provisioner `access` map; "" = the whole tree).

import { readdirSync, statSync, realpathSync, createReadStream } from "node:fs";
import { join, relative, sep } from "node:path";
import { extractText } from "./chat-agent-broker-extract.mjs";
import { BrokerError, under } from "./chat-agent-broker-paths.mjs";

export { BrokerError, cleanRel, under, scopeRoots } from "./chat-agent-broker-paths.mjs";

const DEFAULT_READ_CHARS = 100000;
const MAX_READ_CHARS = 400000;
const MAX_RAW_BYTES = 50 * 1024 * 1024;
const FIND_VISIT_LIMIT = 50000;

const nameMatches = (name, terms) => {
  const lower = name.toLowerCase();
  return terms.every((t) => lower.includes(t));
};
const searchFull = (s) => s.results.length >= s.limit || s.visited > FIND_VISIT_LIMIT;

export class FileScope {
  constructor(filesCfg) {
    this.root = filesCfg.localRoot;
    this.realRoot = realpathSync(this.root);
    this.showHidden = Boolean(filesCfg.showHidden);
  }

  /** {local, rel} after confirming the real (symlink-resolved) path is still in scope. */
  resolve(rel, roots) {
    if (!roots.some((r) => under(rel, r))) throw new BrokerError(403, "not visible to everyone in this channel");
    const local = join(this.root, rel);
    let real;
    try {
      real = realpathSync(local);
    } catch {
      throw new BrokerError(404, "not found");
    }
    const realRel = relative(this.realRoot, real).split(sep).join("/");
    if (realRel.startsWith("..") || !roots.some((r) => under(realRel, r))) throw new BrokerError(403, "link target is outside this channel's scope");
    return { local: real, rel };
  }

  visible(name) {
    return this.showHidden || !name.startsWith(".");
  }

  entry(dirLocal, name, relPath) {
    try {
      const st = statSync(join(dirLocal, name));
      return { name, path: relPath, type: st.isDirectory() ? "dir" : "file", size: st.isDirectory() ? undefined : st.size, modified: st.mtime.toISOString() };
    } catch {
      return null;
    }
  }

  /** Children of rel: all of them inside a root; only in-scope branches above the roots. */
  list(rel, roots) {
    const inside = roots.some((r) => under(rel, r));
    const above = !inside && roots.some((r) => under(r, rel));
    if (!inside && !above) throw new BrokerError(403, "not visible to everyone in this channel");
    const dirLocal = inside ? this.resolve(rel, roots).local : join(this.root, rel);
    let names;
    try {
      names = readdirSync(dirLocal);
    } catch {
      throw new BrokerError(404, "not a folder");
    }
    const out = [];
    for (const name of names.sort()) {
      if (!this.visible(name)) continue;
      const childRel = rel ? `${rel}/${name}` : name;
      if (!inside && !roots.some((r) => under(childRel, r) || under(r, childRel))) continue;
      const e = this.entry(dirLocal, name, childRel);
      if (e) out.push(e);
    }
    return { path: rel, entries: out };
  }

  /** Case-insensitive name search: every whitespace-separated term must appear. */
  find(query, rel, roots, limit) {
    const terms = String(query || "").toLowerCase().split(/\s+/).filter(Boolean);
    if (!terms.length) throw new BrokerError(400, "q is required");
    const search = { terms, roots, limit, results: [], visited: 0 };
    for (const start of rel ? [rel] : roots) {
      if (start === "" || roots.some((r) => under(start, r) || under(r, start))) this.walk(start, search);
      this.matchRoot(start, search);
    }
    return { query, results: search.results.slice(0, limit), truncated: search.visited > FIND_VISIT_LIMIT };
  }

  /** Depth-first name search below dirRel, bounded by the result and visit limits. */
  walk(dirRel, search) {
    if (searchFull(search)) return;
    let listing;
    try {
      listing = this.list(dirRel, search.roots).entries;
    } catch {
      return;
    }
    for (const e of listing) {
      search.visited++;
      if (searchFull(search)) return;
      if (search.roots.some((r) => under(e.path, r)) && nameMatches(e.name, search.terms)) search.results.push(e);
      if (e.type === "dir") this.walk(e.path, search);
    }
  }

  /** A root itself may match by name too (walk only reports its children). */
  matchRoot(path, search) {
    if (!path || !search.roots.includes(path)) return;
    const leaf = path.split("/").pop();
    if (!nameMatches(leaf, search.terms) || search.results.some((r) => r.path === path)) return;
    const parent = path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "";
    const e = this.entry(join(this.root, parent), leaf, path);
    if (e) search.results.push(e);
  }

  async read(rel, roots, offset, limit) {
    const { local } = this.resolve(rel, roots);
    if (statSync(local).isDirectory()) throw new BrokerError(400, "a folder: use /v1/files/list");
    let text;
    try {
      text = await extractText(local);
    } catch (err) {
      throw new BrokerError(422, `could not extract text (${err.code || err.message}); try /v1/files/raw`);
    }
    if (text === null) throw new BrokerError(415, "binary file: download it with /v1/files/raw and inspect it locally");
    text = String(text);
    const start = Math.max(0, Number(offset) || 0);
    const size = Math.min(MAX_READ_CHARS, Math.max(1, Number(limit) || DEFAULT_READ_CHARS));
    return { text: text.slice(start, start + size), total: text.length, offset: start };
  }

  raw(rel, roots) {
    const { local } = this.resolve(rel, roots);
    const st = statSync(local);
    if (st.isDirectory()) throw new BrokerError(400, "a folder: use /v1/files/list");
    if (st.size > MAX_RAW_BYTES) throw new BrokerError(413, `larger than ${MAX_RAW_BYTES} bytes`);
    return { stream: createReadStream(local), size: st.size };
  }
}
