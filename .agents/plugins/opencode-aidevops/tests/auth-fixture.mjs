// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// First import in provider tests, including individual node --test runs.
// Module-level path snapshots and nested node -e probes must see fixtures only.
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after } from "node:test";
import "../../../scripts/validator-deny-auth-network.mjs";

const root = mkdtempSync(join(tmpdir(), "auth-fixture-"));
after(() => rmSync(root, { recursive: true, force: true }));
const bin = join(root, "bin");
mkdirSync(bin);
// Explicit fixture curl stubs can still prepend their bin directory.
writeFileSync(join(bin, "curl"), "#!/bin/sh\nexit 77\n", { mode: 0o700 });
const allowed = new Set(["PATH", "LANG", "CI", "NODE_TEST_CONTEXT"]);
for (const key of Object.keys(process.env)) {
  if (!allowed.has(key)) delete process.env[key];
}
Object.assign(process.env, {
  HOME: root,
  TMPDIR: root,
  AIDEVOPS_VALIDATION_ROOT: root,
  PATH: `${bin}:${process.env.PATH}`,
  NODE_OPTIONS: `--import=${new URL("../../../scripts/validator-deny-auth-network.mjs", import.meta.url).href}`,
});
