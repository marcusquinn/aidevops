// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-extract.mjs — text extraction for chat-agent-broker-files.mjs.
// PDF via pdftotext (Spotlight text as fallback), Word/RTF/ODT via macOS textutil,
// .xlsx via a stdlib-only Python reader, and plain text as-is. Fixed executables, argv only.

import { readFileSync } from "node:fs";
import { extname } from "node:path";
import { execFile } from "node:child_process";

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

function run(cmd, args) {
  return new Promise((resolve, reject) => {
    execFile(cmd, args, { maxBuffer: 64 * 1024 * 1024, timeout: 120000 }, (err, stdout) => (err ? reject(err) : resolve(stdout)));
  });
}

function looksText(file) {
  return !readFileSync(file).subarray(0, 8192).includes(0);
}

/** Extracted text of a local file, or null for binary files without an extractor. */
export async function extractText(local) {
  const ext = extname(local).toLowerCase();
  if (ext === ".pdf") return run("pdftotext", ["-layout", "-q", local, "-"]).catch(() => run("/usr/bin/mdls", ["-raw", "-name", "kMDItemTextContent", local]));
  if (TEXTUTIL_EXT.has(ext)) return run("/usr/bin/textutil", ["-convert", "txt", "-stdout", local]);
  if (SHEET_EXT.has(ext)) return run("python3", ["-c", XLSX_PY, local]);
  if (TEXT_EXT.has(ext) || looksText(local)) return readFileSync(local, "utf8");
  return null;
}
