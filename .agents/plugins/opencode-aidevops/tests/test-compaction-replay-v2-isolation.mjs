// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { createV2CompactionReplay } from "../compaction-replay-v2.mjs";

test("V2 replay for an unchanged checkpoint is stable when another session records a prompt", () => {
  const dir = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "replay-iso-"));
  try {
    const adapter = createV2CompactionReplay({ storeDir: dir });
    adapter.recordPrompt({ sessionID: "A", messageID: "a0", prompt: { text: "first hidden prompt" } });
    const render = (tail = [], active = adapter) => {
      const messages = [{ id: "cp", role: "user", content: "<conversation-checkpoint>\nsummary" }, ...tail];
      assert.equal(active.inject({ sessionID: "A", messages }).injected, true);
      return JSON.stringify(messages[0]);
    };
    const first = render();
    assert.equal(render(), first);
    for (let index = 0; index < 3; index++) {
      adapter.recordPrompt({ sessionID: "B", messageID: `b${index}`, prompt: { text: "other" } });
      assert.equal(render(), first);
    }
    adapter.recordPrompt({ sessionID: "A", messageID: "a1", prompt: { text: "second hidden prompt" } });
    const visible = [{ id: "a1", role: "user", content: "second hidden prompt" }];
    assert.equal(render(visible), first);
    assert.equal(render(visible, createV2CompactionReplay({ storeDir: dir })), first);
    const changed = render();
    assert.notEqual(changed, first);
    assert.ok(changed.includes("second hidden prompt"));
    const nonce = (text) => /Replay boundary nonce: ([a-f0-9]{32})/.exec(text)[1];
    assert.notEqual(nonce(changed), nonce(first));
    assert.equal(render(visible), first);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("identical hidden turns and inline media survive a new anchor and same-location reload", (t) => {
  const storeDir = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "replay-reload-"));
  t.after(() => rmSync(storeDir, { recursive: true, force: true }));
  class Asset {
    constructor({ source }) { this.source = source; }
    inline() { return { mime: this.source.mediaType, base64: this.source.data }; }
  }
  const options = { storeDir, hostVersion: "2.6.7", directory: "location" };
  const sessionID = "media";
  const adapter = createV2CompactionReplay(options);
  adapter.recordPrompt({ sessionID, messageID: "one", prompt: { text: "original aim" } });
  adapter.recordPrompt({ sessionID, messageID: "two", prompt: { text: "later correction" } });
  const media = new Asset({ source: { type: "base64", mediaType: "image/png", data: "AA==" } });
  adapter.inject({ sessionID, messages: [{ role: "user", id: "one", content: [{ type: "media", media }] }] });
  const render = (active, id) => {
    const messages = [{ id, role: "user", content: `<conversation-checkpoint>\n${id}` }];
    assert.ok(active.inject({ sessionID, messages }).injected);
    assert.equal(messages[0].content.at(-1).text, `<conversation-checkpoint>\n${id}`);
    return messages[0].content.slice(0, -1);
  };
  const before = render(adapter, "first");
  assert.ok(before.some((part) => part.media instanceof Asset));
  assert.deepEqual(render(createV2CompactionReplay(options), "second"), before);
  const isolated = render(createV2CompactionReplay({ ...options, directory: "elsewhere" }), "third");
  assert.ok(!isolated.some((part) => part.media));
  const messages = [{ role: "user", native: { checkpoint: true }, content: [] }];
  assert.equal(adapter.inject({ sessionID, messages }).reason, "no_compaction");
  assert.deepEqual(messages[0].content, []);
});
