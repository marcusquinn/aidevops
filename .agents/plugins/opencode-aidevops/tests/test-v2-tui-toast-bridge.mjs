// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { createVersionDriftNotice } from "../deployed-version.mjs";
import { createProviderErrorHandler } from "../provider-error-diagnostics.mjs";
import { createCompatibilityClient } from "../v2.mjs";
import { createV2SubagentRateLimitFailover } from "../v2-subagent-failover.mjs";
import { createToastBridgeSync, isToastBridgeEnabled, setupToastBridge } from "../v2-plugin/tui.mjs";
import {
  enqueueV2TuiToast,
  normalizeToastPayload,
  readPendingV2TuiToasts,
  TOAST_TTL_MS,
} from "../v2-tui-toast-bridge.mjs";

function fakeTuiApi(route = { type: "session", sessionID: "ses_child" }) {
  const shown = [];
  return {
    shown,
    ui: {
      router: { current: () => route },
      toast: { show: (toast) => shown.push(toast) },
    },
    data: {
      session: {
        root: (id) => (id === "ses_child" ? "ses_root" : id),
        family: (id) => (id === "ses_root" ? ["ses_root", "ses_child"] : [id]),
      },
    },
  };
}

test("V2 toast bridge delivers local-only stop, routing exhausted, and stale-bundle notices end to end", async () => {
  const dir = mkdtempSync(join(tmpdir(), "aidevops-v2-toast-"));
  const versionFile = join(dir, "VERSION");
  writeFileSync(versionFile, "3.39.390\n", "utf8");
  try {
    let clock = 1_000_000;
    const client = createCompatibilityClient({}, {}, { isHeadless: () => false, toastDir: dir });

    // 1. Local-only policy stop via providerErrorHandler (V2 event.data shape)
    const providerErrors = createProviderErrorHandler({
      client,
      policy: { bound: true },
      isHeadless: () => false,
      now: () => clock,
      append: () => true,
    });
    await providerErrors({
      event: {
        type: "session.error",
        data: { sessionID: "ses_root", error: { code: "VAULT_POLICY_DENIED", message: "blocked" } },
      },
    });

    // 2. Stale deployed bundle notice (unscoped broadcast toast)
    const checkDrift = createVersionDriftNotice({
      client,
      isHeadless: () => false,
      loadedVersion: "3.39.388",
      versionFile,
      now: () => clock,
    });
    assert.equal(await checkDrift(), true);

    // 3. Subagent model routing exhausted notice (child session in active family)
    const failover = createV2SubagentRateLimitFailover({
      getSession: async ({ sessionID }) => (sessionID === "ses_child"
        ? { id: "ses_child", parentID: "ses_root", agent: "research" }
        : { id: "ses_root", model: { providerID: "anthropic", id: "claude-sonnet-5-5" } }),
      getAgent: async () => ({ id: "research" }),
      listModels: async () => [{ providerID: "anthropic", id: "claude-sonnet-5-5" }],
      switchModel: async () => {},
      routing: {
        escalationOrder: ["standard"],
        tiers: { standard: { models: ["anthropic/claude-sonnet-5-5"] } },
      },
      resolveAvailability: () => ({
        rateLimitedProviders: { anthropic: clock + 60_000 },
        authSignature: "sig",
      }),
      client,
      isHeadless: () => false,
      now: () => clock,
    });
    assert.equal(await failover({
      sessionID: "ses_child",
      model: { providerID: "anthropic", id: "claude-sonnet-5-5" },
      decision: { retry: true },
    }), false);

    // Unrelated session toast must not leak into this TUI route
    await client.tui.showToast({
      sessionID: "ses_other",
      body: { title: "Other session", message: "Should stay isolated", variant: "info" },
    });

    const api = fakeTuiApi();
    const sync = createToastBridgeSync(api, { dir, now: () => clock });
    assert.equal(sync(), 3);
    assert.deepEqual(
      api.shown.map((t) => t.title),
      ["Local-only operation stopped", "aidevops update deployed", "Model routing exhausted"],
    );
    // Deduplicated on subsequent polls
    assert.equal(sync(), 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("V2 toast bridge stays no-op when headless and sanitizes/expires entries", async () => {
  const dir = mkdtempSync(join(tmpdir(), "aidevops-v2-toast-headless-"));
  const headlessDir = join(dir, "headless");
  const spoolDir = join(dir, "spool");
  try {
    const headlessClient = createCompatibilityClient({}, {}, { isHeadless: () => true, toastDir: headlessDir });
    assert.equal(await headlessClient.tui.showToast({ body: { title: "Ignored", message: "headless" } }), false);
    assert.equal(existsSync(headlessDir), false);

    assert.equal(normalizeToastPayload({ body: { title: "A\u0007B\u001b[31m", message: "M\u0000N" } }).toast.title, "AB[31m");
    assert.equal(normalizeToastPayload({ body: { title: "A", message: "M\u0000N" } }).toast.message, "MN");

    let clock = 500_000;
    assert.equal(enqueueV2TuiToast({ body: { title: "Old", message: "Expired" } }, { dir: spoolDir, now: () => clock }), true);
    clock += TOAST_TTL_MS + 1;
    assert.deepEqual(readPendingV2TuiToasts({ dir: spoolDir, now: () => clock }), []);

    assert.equal(isToastBridgeEnabled({ AIDEVOPS_TUI_TOASTS: "false" }), false);
    assert.equal(isToastBridgeEnabled({}), true);

    const api = fakeTuiApi({ type: "home" });
    let cleared = false;
    let scheduledFn;
    const stop = setupToastBridge(api, {
      dir: spoolDir,
      now: () => clock,
      timers: {
        setInterval: (fn) => { scheduledFn = fn; return { unref() {} }; },
        clearInterval: () => { cleared = true; },
      },
    });
    assert.equal(typeof stop, "function");
    assert.equal(typeof scheduledFn, "function");
    enqueueV2TuiToast({ body: { title: "Global", message: "Shown on home route", variant: "warning" } }, { dir: spoolDir, now: () => clock });
    scheduledFn();
    assert.equal(api.shown.length, 1);
    assert.equal(api.shown[0].title, "Global");
    stop();
    assert.equal(cleared, true);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
