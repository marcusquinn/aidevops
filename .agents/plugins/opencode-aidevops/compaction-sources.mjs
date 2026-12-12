// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { execFileSync } from "node:child_process";
import { readFileSync, statSync } from "node:fs";

// Supplemental sources are optional: an absent file or failed helper must
// not break host compaction. Never split a structured record. Active loop
// state has no size limit; user replay and media never pass through here.
export function readIfExists(filepath, maxBytes = Infinity) {
  try {
    const stat = statSync(filepath);
    if (!stat.isFile()) return "";
    if (stat.size > maxBytes) {
      return `Historical snapshot omitted (${stat.size} bytes). Retrieve relevant sections if needed: ${filepath}`;
    }
    return readFileSync(filepath, "utf-8").trim();
  } catch {
    return "";
  }
}

// Keep directory names out of the shell, including during unattended recovery.
export function readCommand(cmd, args) {
  try {
    return execFileSync(cmd, args, {
      encoding: "utf-8",
      timeout: 5000,
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "";
  }
}
