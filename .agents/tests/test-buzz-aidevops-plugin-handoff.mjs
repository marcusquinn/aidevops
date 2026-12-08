// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply } from "../plugins/buzz-aidevops/plugin.js";

test("Buzz plugin polls private milestone outbox, delivers factual updates once, and cleans up via ctx.effect (GH#42091)", async () => {
  let registered = null;
  let capturedInstructions = "";
  let outboxContent = "";
  let pollFn = null;
  let cleared = false;
  let effectCleanup = null;
  const replies = [];

  const origSetInterval = globalThis.setInterval;
  const origClearInterval = globalThis.clearInterval;
  globalThis.setInterval = (fn) => {
    pollFn = fn;
    return { unref() {} };
  };
  globalThis.clearInterval = () => {
    cleared = true;
  };

  try {
    const host = {
      async readFile(path) {
        if (path.endsWith("outbox.jsonl")) return outboxContent;
        throw new Error("ENOENT");
      },
      async serveMcp() {
        return { url: "http://127.0.0.1:1/mcp", headers: {}, closed: new Promise(() => {}) };
      },
      async spawn(_id, { onStdout }) {
        let resolveExit;
        const exited = new Promise((resolve) => {
          resolveExit = resolve;
        });
        const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
        return {
          exited,
          async kill() {
            resolveExit(0);
          },
          async write(line) {
            const msg = JSON.parse(line);
            if (msg.method === "initialize") {
              emit({
                jsonrpc: "2.0",
                id: msg.id,
                result: {
                  agentCapabilities: {
                    mcpCapabilities: { http: true },
                    sessionCapabilities: { systemPrompt: {} },
                  },
                },
              });
            } else if (msg.method === "session/new") {
              emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "ses_1" } });
            } else if (msg.method === "session/prompt") {
              emit({
                jsonrpc: "2.0",
                method: "session/update",
                params: {
                  sessionId: msg.params.sessionId,
                  update: { sessionUpdate: "agent_message_chunk", content: { text: "Filed #42." } },
                },
              });
              emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
            }
          },
        };
      },
    };

    const harness = {
      async conversation() {
        return { key: "thread:42", channel: "ch:1", root: "evt:root" };
      },
      async systemPrompt(_delivery, options) {
        capturedInstructions = options.instructions || "";
        return "system";
      },
      async turnPrompt() {
        return { text: "hand this off to Pulse", cursor: "c1", restore() {} };
      },
      tools() {
        return async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} });
      },
      async reply(agent, conversation, text, options) {
        replies.push({ agent, conversation, text, options });
      },
    };

    apply({
      react: { createElement: () => null },
      settingsCards: { register() {} },
      host,
      effect(fn) {
        effectCleanup = fn();
      },
      agents: {
        harness,
        register(def) {
          registered = def;
        },
      },
    });

    assert.equal(typeof pollFn, "function", "milestone poller must register");

    let donePromise;
    await registered.run({
      agent: { key: "agent:build", name: "build-plus-test" },
      config: { member: "build-plus-test", project: "", scope: "thread" },
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    await donePromise;
    assert.match(capturedInstructions, /aidevops buzz handoff bind/);
    assert.match(capturedInstructions, /aidevops buzz handoff run-routine/);
    assert.match(capturedInstructions, /Never auto-convert normal Buzz requests/);
    assert.equal(replies.length, 1);

    const future = Math.floor(Date.now() / 1000) + 3600;
    const expired = Math.floor(Date.now() / 1000) - 60;
    outboxContent = [
      JSON.stringify({
        id: "m1",
        repo: "owner/repo",
        issue: 42,
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "in_progress",
        labels: ["status:in-progress"],
        issue_url: "https://github.com/owner/repo/issues/42",
        notify_owner: false,
        expires_at: future,
      }),
      JSON.stringify({
        id: "m2",
        repo: "owner/repo",
        issue: 42,
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "pr_merged",
        pr_number: 88,
        pr_url: "https://github.com/owner/repo/pull/88",
        issue_url: "https://github.com/owner/repo/issues/42",
        notify_owner: true,
        expires_at: future,
      }),
      JSON.stringify({
        id: "m_expired",
        repo: "owner/repo",
        issue: 42,
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "blocked",
        notify_owner: true,
        expires_at: expired,
      }),
      JSON.stringify({
        id: "m_other",
        repo: "owner/repo",
        issue: 99,
        agent_key: "agent:build",
        conversation_key: "thread:unknown",
        event: "issue_closed",
        notify_owner: true,
        expires_at: future,
      }),
      JSON.stringify({
        id: "r1",
        kind: "routine",
        repo: "owner/repo",
        routine_id: "r-weekly-ads",
        run_id: "run-1",
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "routine_started",
        status: "running",
        exit_code: 0,
        duration_sec: 0,
        receipt_path: "",
        notify_owner: false,
        expires_at: future,
      }),
      JSON.stringify({
        id: "r2",
        kind: "routine",
        repo: "owner/repo",
        routine_id: "r-weekly-ads",
        run_id: "run-1",
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "routine_completed",
        status: "success",
        exit_code: 0,
        duration_sec: 12,
        receipt_path: "~/.aidevops/logs/routines/r-weekly-ads.log",
        notify_owner: false,
        expires_at: future,
      }),
      JSON.stringify({
        id: "r3",
        kind: "routine",
        repo: "owner/repo",
        routine_id: "r-weekly-ads",
        run_id: "run-2",
        agent_key: "agent:build",
        conversation_key: "thread:42",
        event: "routine_failed",
        status: "failure",
        exit_code: 1,
        duration_sec: 4,
        receipt_path: "../escape/secret.log",
        notify_owner: true,
        expires_at: future,
      }),
    ].join("\n");

    // Trigger poll twice; each valid milestone for thread:42 delivers exactly once.
    pollFn();
    await new Promise((resolve) => setTimeout(resolve, 20));
    pollFn();
    await new Promise((resolve) => setTimeout(resolve, 20));

    assert.equal(replies.length, 6);
    assert.match(replies[1].text, /Pulse update for owner\/repo#42: worker started/);
    assert.equal(replies[1].options?.notifyOwner, false);
    assert.match(replies[2].text, /Pulse update for owner\/repo#42: merged — https:\/\/github\.com\/owner\/repo\/pull\/88/);
    assert.equal(replies[2].options?.notifyOwner, true);
    assert.equal(replies[3].text, "Routine r-weekly-ads (owner/repo): started");
    assert.equal(replies[3].options?.notifyOwner, false);
    assert.equal(
      replies[4].text,
      "Routine r-weekly-ads (owner/repo): completed (exit 0, 12s) — receipt: ~/.aidevops/logs/routines/r-weekly-ads.log",
    );
    assert.equal(replies[4].options?.notifyOwner, false);
    assert.equal(replies[5].text, "Routine r-weekly-ads (owner/repo): failed (exit 1, 4s)");
    assert.equal(replies[5].options?.notifyOwner, true);

    assert.equal(typeof effectCleanup, "function");
    effectCleanup();
    assert.equal(cleared, true, "ctx.effect cleanup must stop the milestone poller");
  } finally {
    globalThis.setInterval = origSetInterval;
    globalThis.clearInterval = origClearInterval;
  }
});
