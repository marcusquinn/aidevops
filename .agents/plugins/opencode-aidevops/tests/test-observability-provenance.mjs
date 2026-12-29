// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { requestProvenance, runtimeProvenance } from "../observability-provenance.mjs";
import { createPrimaryRefresh, harnessFingerprint } from "../v2-harness.mjs";
import { createHarnessMonitor } from "../v2-harness-monitor.mjs";
import { createV2CompletionNormalizer } from "../v2-events.mjs";
import { sourceStatus } from "../../../scripts/opencode-harness-status.mjs";

test("V2 policy evidence observes native appends without rewriting the prefix or trusting user text", () => {
  const entry = { key: "core/instructions", text: "private guide" };
  const event = {
    system: [{ text: "primary" }, { text: entry.text, metadata: { experimental: { instructions: [entry] } } }],
    messages: [],
  };
  const original = structuredClone(event);
  const first = harnessFingerprint(event, true);
  assert.match(first, /^v2i1:[0-9a-f]{64}:[0-9a-f]{64}$/);
  assert.deepEqual(event, original);
  const text = "The instructions changed:\nprivate edit";
  event.messages.push({ role: "user", content: [{ text }] });
  assert.equal(harnessFingerprint(event, true), first);
  event.messages.push({ role: "system", content: "Code Mode updated" });
  assert.equal(harnessFingerprint(event, true), first);
  for (const notice of [text, "New instructions loaded from:\nInstructions from: example"]) {
    event.messages.push({ role: "system", content: `Code Mode updated\n\n${notice}` });
    assert.notEqual(harnessFingerprint(event, true), first);
    event.messages.pop();
  }
  event.messages.push({ role: "system", content: [{ text }] });
  assert.notEqual(harnessFingerprint(event, true), first);
  const runtime = { adapterVersion: "opencode-v2@1.0.0" };
  const receipt = policyFingerprint => requestProvenance({ policyFingerprint }, {}, {}, runtime).policy_fingerprint;
  assert.equal(receipt(first), first);
  assert.equal(receipt(text), null);
  event.system[1].text = "other";
  assert.equal(harnessFingerprint(event, true), undefined);
  assert.equal(sourceStatus([{ path: import.meta.filename, content: "old" }], Date.now()), "stale");
  assert.equal(sourceStatus([{ path: import.meta.filename, content: "old" }], 0), "pending");
});

test("V2 policy stays with its own step, never an older start, failed request or new context", () => {
  const monitor = createHarnessMonitor();
  const normalize = createV2CompletionNormalizer();
  const model = { providerID: "other", id: "test" };
  const data = { sessionID: "one", assistantMessageID: "a", agent: "a", model, tokens: {} };
  const context = { sessionID: "one", agent: "a", model, messages: [],
    system: [{ text: "guide", metadata: { experimental: { instructions: [{ key: "core/instructions", text: "guide" }] } } }] };
  const step = (stage, created = Date.now()) => ({ type: `session.step.${stage}`, created, data });
  monitor.capture(context, false);
  assert.equal(monitor.observe(step("started", 1)), undefined);
  const start = step("started");
  const value = monitor.observe(start);
  assert.match(value, /^v2i1:[a-f0-9]{64}:-$/);
  normalize(start, null, null, value);
  monitor.capture(context, true);
  assert.equal(normalize(step("ended")).properties.info.policyFingerprint, value);
  assert.equal(normalize(step("ended")), null);
  monitor.observe(step("failed"));
  assert.equal(monitor.observe(step("started")), undefined);
  monitor.capture(context, false);
  monitor.capture(context, true);
  assert.equal(monitor.observe(step("started")), undefined);
  monitor.observe(step("failed"));
  monitor.capture(context, true);
  assert.equal(monitor.observe(step("started")), undefined);
  assert.equal(monitor.observe(step("started")), undefined);
  monitor.capture(context, false);
  assert.equal(monitor.observe(step("started")), value);
});

test("managed primary changes reload once; operator overrides are left alone", async () => {
  let system = "before", count = 0;
  const editor = { get: name => name === "operator" };
  const reload = createPrimaryRefresh(() => ({
    primary: [{ name: "primary", system }], custom: [{ name: "operator", system }],
  }), () => { count++; reload.profiles(editor); });
  reload.profiles(editor);
  await reload.prompt(() => "primary");
  system = "after";
  await reload.prompt(() => "operator");
  assert.equal(count, 0);
  await Promise.all([reload.prompt(() => "primary"), reload.prompt(() => "primary")]);
  await reload.prompt(() => "primary");
  assert.equal(count, 1);
});

test("request provenance prefers supplied runtime identity", () => {
  const previous = process.env.OPENCODE_VERSION;
  process.env.OPENCODE_VERSION = "1.0.0";
  try {
    for (const adapter of ["opencode-v1", "opencode-v2"]) {
      const row = requestProvenance({}, {}, {}, {
        runtimeVersion: "2.0.3",
        adapterVersion: `${adapter}@3.37.7`,
      });
      assert.equal(row.runtime_version, "2.0.3");
      assert.equal(row.adapter_version, `${adapter}@3.37.7`);
    }
  } finally {
    if (previous === undefined) delete process.env.OPENCODE_VERSION;
    else process.env.OPENCODE_VERSION = previous;
  }
});

test("request provenance falls back to environment or null", () => {
  const previous = process.env.OPENCODE_VERSION;
  try {
    process.env.OPENCODE_VERSION = "1.18.32";
    assert.equal(requestProvenance({}, {}, {}).runtime_version, "1.18.32");
    delete process.env.OPENCODE_VERSION;
    const row = requestProvenance({}, {}, {}, { runtimeVersion: null, adapterVersion: null });
    assert.equal(row.runtime_version, null);
    assert.equal(row.adapter_version, null);
  } finally {
    if (previous === undefined) delete process.env.OPENCODE_VERSION;
    else process.env.OPENCODE_VERSION = previous;
  }
});

test("runtime identity normalizes adapter and framework versions", () => {
  assert.deepEqual(runtimeProvenance({
    aidevopsVersion: " v3.37.7 ", runtimeVersion: " 1.18.32 ", adapterId: " opencode-v1 ",
  }), {
    aidevopsVersion: "3.37.7", runtimeVersion: "1.18.32", adapterVersion: "opencode-v1@3.37.7",
  });
  assert.equal(runtimeProvenance({ aidevopsVersion: "unknown", adapterId: "opencode-v1" }).adapterVersion, null);
  assert.equal(runtimeProvenance({ aidevopsVersion: "3.37.7", adapterId: " " }).adapterVersion, null);
});

test("observability persists supplied identities and missing detection stays nullable", async () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-provenance-"));
  const previousDb = process.env.AIDEVOPS_OBS_DB_OVERRIDE;
  const previousVersion = process.env.OPENCODE_VERSION;
  process.env.AIDEVOPS_OBS_DB_OVERRIDE = join(root, "llm-requests.db");
  delete process.env.OPENCODE_VERSION;
  const observability = await import(`../observability.mjs?provenance=${Date.now()}`);
  const sqlite = await import("../../../scripts/sqlite-process.mjs");
  try {
    for (const [id, runtimeVersion, adapterId] of [
      ["oc1", "1.18.32", "opencode-v1"],
      ["oc2", "2.0.3", "opencode-v2"],
      ["undetected", null, null],
    ]) {
      assert.equal(observability.initObservability({
        aidevopsVersion: "3.37.7", runtimeVersion, adapterId,
      }), true);
      observability.handleEvent({ event: {
        type: "message.updated",
        properties: { info: {
          id, sessionID: `provenance-${id}`, role: "assistant",
          providerID: "openai", modelID: "gpt-5.6-luna", finish: "stop",
          time: { created: 1000, completed: 1100 },
          tokens: { input: 10, output: 5, total: 15 },
        } },
      } });
      await new Promise((resolve) => setTimeout(resolve, 100));
      const row = JSON.parse(sqlite.sqliteExecSync(`
        SELECT json_object('runtime', runtime_version, 'adapter', adapter_version)
        FROM llm_requests WHERE message_id = '${id}';
      `));
      assert.deepEqual(row, {
        runtime: runtimeVersion, adapter: adapterId ? `${adapterId}@3.37.7` : null,
      });
    }
  } finally {
    sqlite.shutdownSqlite();
    if (previousDb === undefined) delete process.env.AIDEVOPS_OBS_DB_OVERRIDE;
    else process.env.AIDEVOPS_OBS_DB_OVERRIDE = previousDb;
    if (previousVersion === undefined) delete process.env.OPENCODE_VERSION;
    else process.env.OPENCODE_VERSION = previousVersion;
    rmSync(root, { recursive: true, force: true });
  }
});
