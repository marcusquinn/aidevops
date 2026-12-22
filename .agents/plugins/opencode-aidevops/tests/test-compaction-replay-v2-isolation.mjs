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
