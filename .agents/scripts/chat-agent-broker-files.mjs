// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-files.mjs — audience-scoped, read-only access to a desktop-synced
// Nextcloud tree for chat-agent-broker.mjs. Paths are relative to files.localRoot, which mirrors
// the sync account's Nextcloud files root. A path is readable only when it lies under one
// access root of every audience member (provisioner `access` map; "" = the whole tree).

import { readdirSync, statSync, realpathSync, readFileSync, createReadStream } from "node:fs";
import { join, relative, extname, sep } from "node:path";
import { execFile } from "node:child_process";

const DEFAULT_READ_CHARS = 100000;
const MAX_READ_CHARS = 400000;
const MAX_RAW_BYTES = 50 * 1024 * 1024;
const FIND_VISIT_LIMIT = 50000;
const TEXT_EXT = new Set([".txt", ".md", ".markdown", ".csv", ".tsv", ".json", ".yaml", ".yml", ".xml", ".html", ".htm", ".log", ".ini", ".toml", ".sql", ".js", ".mjs", ".ts", ".tsx", ".css", ".svg", ".vtt", ".srt"]);
const TEXTUTIL_EXT = new Set([".docx", ".doc", ".rtf", ".odt", ".rtfd", ".webarchive", ".wordml"]);
const SHEET_EXT = new Set([".xlsx", ".xlsm"]);

// Minimal .xlsx reader (stdlib only): one TSV block per sheet, shared strings resolved.
const XLSX_PY = String.raw`
import sys, zipfile, re, xml.etree.ElementTree as ET
ns = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
z = zipfile.ZipFile(sys.argv[1])
shared = []
if "xl/sharedStrings.xml" in z.namelist():
    for si in ET.fromstring(z.read("xl/sharedStrings.xml")).findall("m:si", ns):
        shared.append("".join(t.text or "" for t in si.iter("{%s}t" % ns["m"])))
wb = ET.fromstring(z.read("xl/workbook.xml"))
names = [s.get("name") for s in wb.find("m:sheets", ns)]
sheets = sorted((n for n in z.namelist() if re.match(r"xl/worksheets/sheet\d+\.xml$", n)), key=lambda n: int(re.findall(r"\d+", n)[-1]))
for i, n in enumerate(sheets):
    print("## Sheet: %s" % (names[i] if i < len(names) else n))
    for row in ET.fromstring(z.read(n)).iter("{%s}row" % ns["m"]):
        cells = []
        for c in row.findall("m:c", ns):
            v = c.find("m:v", ns)
            t = c.get("t")
            if t == "s" and v is not None:
                cells.append(shared[int(v.text)])
            elif t == "inlineStr":
                cells.append("".join(x.text or "" for x in c.iter("{%s}t" % ns["m"])))
            else:
                cells.append(v.text if v is not None and v.text else "")
        if any(cells):
            print("\t".join(x.replace("\t", " ").replace("\n", " ") for x in cells))
    print()
`;

export class BrokerError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/** Normalised relative path ("" = root); rejects traversal and odd segments. */
export function cleanRel(input) {
  const raw = String(input ?? "").replace(/\\/g, "/");
  if (raw.includes("\0")) throw new BrokerError(400, "invalid path");
  const parts = raw.split("/").filter((s) => s !== "" && s !== ".");
  if (parts.some((s) => s === "..")) throw new BrokerError(400, "path traversal is not allowed");
  return parts.join("/");
}

export const under = (path, root) => root === "" || path === root || path.startsWith(root + "/");

/** Roots readable by every user: the deeper of each nested pair, minimised. */
export function scopeRoots(users, access) {
  if (!users.length) return [];
  const lists = users.map((u) => (Array.isArray(access?.[u]) ? access[u].map(cleanRel) : []));
  if (lists.some((l) => !l.length)) return [];
  const candidates = [...new Set(lists.flat())];
  const ok = candidates.filter((c) => lists.every((l) => l.some((r) => under(c, r))));
  return ok.filter((c) => !ok.some((o) => o !== c && under(c, o))).sort();
}

function run(cmd, args, opts = {}) {
  return new Promise((resolve, reject) => {
    execFile(cmd, args, { maxBuffer: 64 * 1024 * 1024, timeout: 120000, ...opts }, (err, stdout) => {
      if (err) return reject(err);
      resolve(stdout);
    });
  });
}

function looksText(file) {
  const fd = readFileSync(file, { flag: "r" }).subarray(0, 8192);
  return !fd.includes(0);
}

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
    const starts = rel ? [rel] : roots;
    const results = [];
    let visited = 0;
    const walk = (dirRel) => {
      if (results.length >= limit || visited > FIND_VISIT_LIMIT) return;
      let listing;
      try {
        listing = this.list(dirRel, roots).entries;
      } catch {
        return;
      }
      for (const e of listing) {
        visited++;
        if (results.length >= limit || visited > FIND_VISIT_LIMIT) return;
        const name = e.name.toLowerCase();
        if (roots.some((r) => under(e.path, r)) && terms.every((t) => name.includes(t))) results.push(e);
        if (e.type === "dir") walk(e.path);
      }
    };
    for (const s of starts) {
      if (s === "" || roots.some((r) => under(s, r) || under(r, s))) walk(s);
      // A root itself may match by name too.
      const leaf = s.split("/").pop().toLowerCase();
      if (s && roots.includes(s) && terms.every((t) => leaf.includes(t)) && !results.some((r) => r.path === s)) {
        const parent = s.includes("/") ? s.slice(0, s.lastIndexOf("/")) : "";
        const e = this.entry(join(this.root, parent), s.split("/").pop(), s);
        if (e) results.push(e);
      }
    }
    return { query, results: results.slice(0, limit), truncated: visited > FIND_VISIT_LIMIT };
  }

  async extract(local) {
    const ext = extname(local).toLowerCase();
    if (ext === ".pdf") return run("pdftotext", ["-layout", "-q", local, "-"]).catch(() => run("/usr/bin/mdls", ["-raw", "-name", "kMDItemTextContent", local]));
    if (TEXTUTIL_EXT.has(ext)) return run("/usr/bin/textutil", ["-convert", "txt", "-stdout", local]);
    if (SHEET_EXT.has(ext)) return run("python3", ["-c", XLSX_PY, local]);
    if (TEXT_EXT.has(ext) || looksText(local)) return readFileSync(local, "utf8");
    throw new BrokerError(415, "binary file: download it with /v1/files/raw and inspect it locally");
  }

  async read(rel, roots, offset, limit) {
    const { local } = this.resolve(rel, roots);
    if (statSync(local).isDirectory()) throw new BrokerError(400, "a folder: use /v1/files/list");
    let text;
    try {
      text = String(await this.extract(local));
    } catch (err) {
      if (err instanceof BrokerError) throw err;
      throw new BrokerError(422, `could not extract text (${err.code || err.message}); try /v1/files/raw`);
    }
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
