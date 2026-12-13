// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Regression coverage for the OpenCode aidevops_memory tool args schema.
// OpenCode exposes tools without an `args` schema as no-argument functions,
// preventing the model from passing action/content/query fields.

import { test, describe } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { createTools } from "../tools.mjs";

const SCRIPTS_DIR = "/tmp/aidevops-test-scripts";

async function withMemoryHelper(fn) {
  const dir = mkdtempSync(join(tmpdir(), "aidevops-memory-tool-"));
  writeFileSync(join(dir, "memory-helper.sh"), "#!/usr/bin/env bash\n", { mode: 0o755 });
  try {
    return await fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("aidevops_memory tool schema", () => {
  test("exposes a non-empty Zod args schema", () => {
    const tools = createTools(SCRIPTS_DIR, () => "");
    const schema = tools.aidevops_memory.args;

    assert.ok(schema, "memory tool must expose args");
    assert.ok(schema.action?._zod, "action must be a Zod schema");
    assert.ok(schema.query?._zod, "query must be a Zod schema");
    assert.ok(schema.limit?._zod, "limit must be a Zod schema");
    assert.ok(schema.content?._zod, "content must be a Zod schema");
    assert.ok(schema.confidence?._zod, "confidence must be a Zod schema");
    assert.match(tools.aidevops_memory.description, /mem_\.\.\..*exact lookup/);
  });
});

describe("aidevops_memory execution", () => {
  test("feedback requires a specific recalled learning and explicit observed outcome", async () => {
    await withMemoryHelper(async (scriptsDir) => {
      const calls = [];
      const memory = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "recorded";
      }).aidevops_memory;
      const feedback = { action: "feedback", query: "mem_20260101000000_abcd1234", signal: "reused" };
      for (const item of [{ query: "" }, { query: "topic" }, { signal: null }, { signal: "--value 10" }]) {
        assert.match(await memory.execute({ ...feedback, ...item }), /Error: feedback/);
      }
      assert.equal(await memory.execute(feedback), "recorded");
      assert.equal(calls.length, 1);
      assert.match(calls[0], /feedback 'mem_20260101000000_abcd1234' --signal 'reused'$/);
    });
  });

  test("empty payload returns actionable validation without invoking helper", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "unexpected";
      });

      return tools.aidevops_memory.execute({});
    });

    assert.equal(calls.length, 0);
    assert.match(result, /requires a complete payload/);
    assert.match(result, /do not use empty calls as placeholders/);
  });

  test("store action invokes memory-helper.sh store", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "stored";
      });

      return tools.aidevops_memory.execute({
        action: "store",
        content: "Remember this",
        confidence: "high",
      });
    });

    assert.equal(result, "stored");
    assert.equal(calls.length, 1);
    assert.match(calls[0], /memory-helper\.sh" store --content 'Remember this' --confidence 'high'$/);
  });

  test("framework-classified store succeeds and returns a shared-destination hint", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      writeFileSync(join(scriptsDir, "framework-issue-helper.sh"), "#!/usr/bin/env bash\n", { mode: 0o755 });
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "stored";
      });

      return tools.aidevops_memory.execute({
        action: "store",
        content: "Fix .agents/reference/memory.md guidance",
      });
    });

    assert.equal(calls.length, 2);
    assert.match(calls[1], /framework-issue-helper\.sh" detect 'Fix \.agents\/reference\/memory\.md guidance'$/);
    assert.match(result, /^stored/);
    assert.match(result, /Local memory does not reach other users/);
    assert.match(result, /framework-issue-helper\.sh log/);
  });

  test("recall action invokes memory-helper.sh recall", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "recalled";
      });

      return tools.aidevops_memory.execute({
        action: "recall",
        query: "schema",
        limit: 5,
      });
    });

    assert.equal(result, "recalled");
    assert.equal(calls.length, 1);
    assert.match(calls[0], /memory-helper\.sh" recall --query 'schema' --limit '5'$/);
  });

  test("exact memory ID recall is forwarded once without fallback", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "";
      });

      return tools.aidevops_memory.execute({
        action: "recall",
        query: "mem_missing_fixture",
        limit: 5,
      });
    });

    assert.equal(result, "No memories found for this query.");
    assert.equal(calls.length, 1);
    assert.match(calls[0], /memory-helper\.sh" recall --query 'mem_missing_fixture' --limit '5'$/);
  });

  test("recall action defaults blank limit values", async () => {
    for (const limitValue of [null, "", "   "]) {
      const calls = [];
      const result = await withMemoryHelper(async (scriptsDir) => {
        const tools = createTools(scriptsDir, (cmd) => {
          calls.push(cmd);
          return "recalled";
        });

        return tools.aidevops_memory.execute({
          action: "recall",
          query: "schema",
          limit: limitValue,
        });
      });

      assert.equal(result, "recalled");
      assert.equal(calls.length, 1);
      assert.match(calls[0], /memory-helper\.sh" recall --query 'schema' --limit '5'$/);
    }
  });

  test("recall action without a query returns a validation error", async () => {
    const calls = [];
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, (cmd) => {
        calls.push(cmd);
        return "unexpected";
      });

      return tools.aidevops_memory.execute({ action: "recall", limit: 5 });
    });

    assert.equal(calls.length, 0);
    assert.match(result, /query is required for memory recall/);
  });

  test("failed store and recall surface the helper error", async () => {
    const failing = () => {
      const err = new Error("Command failed");
      err.stderr = "VAULT_LOCKED: memory requires an unlocked aidevops Vault";
      throw err;
    };
    const results = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, () => "", { memoryRun: failing });
      return Promise.all([
        tools.aidevops_memory.execute({ action: "store", content: "lesson" }),
        tools.aidevops_memory.execute({ action: "recall", query: "lesson" }),
      ]);
    });

    assert.match(results[0], /^Memory NOT stored: VAULT_LOCKED/);
    assert.match(results[0], /aidevops vault unlock/);
    assert.doesNotMatch(results[0], /stored successfully/);
    assert.match(results[1], /^Memory recall failed: VAULT_LOCKED/);
    assert.doesNotMatch(results[1], /No memories found/);
  });

  test("timeout or empty-stderr failure surfaces reason instead of bare stdout (GH#42002)", async () => {
    const timedOut = () => {
      const err = new Error("spawnSync /bin/sh ETIMEDOUT");
      err.code = "ETIMEDOUT";
      err.signal = "SIGTERM";
      err.status = null;
      err.stderr = "";
      err.stdout = "\u001b[0;32m[OK]\u001b[0m Entity interaction tables created (t1363.1 part 2)\n";
      throw err;
    };
    const silentExit = () => {
      const err = new Error("Command failed");
      err.status = 1;
      err.stderr = "";
      err.stdout = "[OK] Entity interaction tables created (t1363.1 part 2)\n";
      throw err;
    };
    const results = await withMemoryHelper(async (scriptsDir) => {
      const timeoutTool = createTools(scriptsDir, () => "", { memoryRun: timedOut }).aidevops_memory;
      const exitTool = createTools(scriptsDir, () => "", { memoryRun: silentExit }).aidevops_memory;
      return Promise.all([
        timeoutTool.execute({ action: "store", content: "lesson", confidence: "high" }),
        exitTool.execute({ action: "store", content: "lesson", confidence: "high" }),
      ]);
    });

    assert.match(results[0], /^Memory NOT stored: timed out \(stdout: \[OK\] Entity interaction tables created/);
    assert.equal(results[0].includes("\u001b["), false);
    assert.match(results[1], /^Memory NOT stored: exit 1 \(stdout: \[OK\] Entity interaction tables created/);
  });

  test("V1 and V2 adapters pass the checked runner as memoryRun", () => {
    for (const file of ["../v2.mjs", "../index.mjs"]) {
      const src = readFileSync(new URL(file, import.meta.url), "utf8");
      assert.match(src, /memoryRun:\s*runChecked/, file);
    }
  });

  test("empty store content returns a validation error", async () => {
    const result = await withMemoryHelper(async (scriptsDir) => {
      const tools = createTools(scriptsDir, () => "stored");
      return tools.aidevops_memory.execute({ action: "store", content: "   " });
    });

    assert.match(result, /content is required to store a memory/);
    assert.match(result, /do not store placeholders/);
  });
});
