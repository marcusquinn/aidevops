// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Only the sanitized side of this pipe may be persisted. Drain even oversized
// output so the producer's exit status remains meaningful. Never split tokens
// at chunk boundaries or store a partial failure report for baseline matching.
import { stripVTControlCharacters } from "node:util";
import { scrubCredentials } from "../plugins/opencode-aidevops/quality-hooks-output-scrub.mjs";

const limit = 8 * 1024 * 1024;
const chunks = [];
let size = 0;
for await (const chunk of process.stdin) {
  size += chunk.length;
  if (size <= limit) chunks.push(chunk);
}

// Values can span many lines. After a value starts, emit only structural
// runner records needed to attribute failures, never arbitrary continuation
// text. Do not resume on an empty line or an apparent closing quote.
function diagnostics(text) {
  const records = [];
  let withholding = false;
  for (const line of text.split(/\r?\n/)) {
    if (/AssertionError|^\s*[+-]\s+['"`]|["']?\b(?:actual|expected|access|refresh|authorization|x-api-key)["']?\s*[:=]/i.test(line)) {
      if (!withholding) records.push("[assertion or credential value withheld]");
      withholding = true;
    } else if (!withholding || /^(?:test at |[✖✔ℹ] |not ok \d+ |# (?:pass|fail|tests) \d+)/.test(line)) {
      records.push(line);
    }
  }
  return records.join("\n");
}

if (size > limit) {
  console.log("[validator output withheld: size limit]");
} else {
  const raw = stripVTControlCharacters(Buffer.concat(chunks).toString("utf8"));
  const safe = scrubCredentials(raw).scrubbed;
  process.stdout.write(diagnostics(safe));
}
