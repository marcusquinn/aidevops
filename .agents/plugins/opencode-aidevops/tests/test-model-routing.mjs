// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { test } from "node:test";
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { promisify } from "node:util";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  candidateRateLimitedUntil,
  loadModelRouting,
  mergeModelRouting,
  nextRoutingTier,
  routingProfile,
  routingTierForModel,
  selectConnectedRoutingCandidate,
} from "../model-routing.mjs";
import { withUnambiguousProviderFallbacks } from "../model-routing-reasoning.mjs";
import {
  applyAgentRoutingProfile,
  registerAgentRoutingIntent,
} from "../config-agent-profiles.mjs";
import { applyCompactionEffort } from "../compaction-effort.mjs";
import {
  applyCompactionRouting,
  createCompactionCredentialCheck,
  createCompactionResidencyWarning,
  rerouteCompactionAfterRejection,
  rerouteCompactionOffProvider,
} from "../compaction-routing.mjs";
import { isHeadlessWorkerSandbox } from "../compaction-worker-pin.mjs";
import { authSignatureFromHeaders, clearModelUnavailable, isModelUnavailable, markModelUnavailable } from "../model-unavailability.mjs";
import { poolRateLimitedUntil, rateLimitedProviders } from "../provider-rate-limits.mjs";
import { bindV2RoutePolicy, createV2RemoteRouteGuard } from "../v2-route-policy.mjs";

test("V2 route restrictions match whole provider and model identities, including children", () => {
  const direct = {providerID: "openai", id: "example"};
  const proxy = {providerID: "openrouter", id: "openai/example"};
  const defaults = bindV2RoutePolicy({}, false);
  defaults(direct);
  assert.throws(() => defaults(proxy), /not allowed/);
  assert.throws(() => defaults({providerID: "opencode", id: "free"}), /not allowed/);
  const env = {AIDEVOPS_MODEL_ALLOWLIST: "openrouter/openai/example", AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST: "openai"};
  bindV2RoutePolicy(env, false)(proxy);
  assert.throws(() => bindV2RoutePolicy(env, true)(proxy), /not allowed/);
  assert.throws(() => bindV2RoutePolicy(env, false)(direct), /not allowed/);
});

test("V2 remote ACP route guard blocks root drift while allowing compaction and children (GH#42863)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "aidevops-v2-remote-route-"));
  try {
    const healthFile = join(dir, "health.json");
    const routeFile = join(dir, "route.json");
    const nonce = "nonce-gh42863-remote-route-0123456789";
    writeFileSync(healthFile, JSON.stringify({ nonce }), { mode: 0o600 });
    writeFileSync(routeFile, JSON.stringify({ nonce, agent: "Build+", model: "openai/gpt-5.4" }), { mode: 0o600 });
    const env = {
      AIDEVOPS_TEMP_DIR: dir,
      AIDEVOPS_REMOTE_INTERFACE: "1",
      AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE: healthFile,
      AIDEVOPS_PLUGIN_HEALTH_PROBE_NONCE: nonce,
    };
    const assertRoute = bindV2RoutePolicy(env, false);
    assert.deepEqual(assertRoute.remoteRoute, { agent: "Build+", model: "openai/gpt-5.4" });
    const sessions = {
      ses_root: { id: "ses_root", parentID: "" },
      ses_child_cold: { id: "ses_child_cold", parentID: "ses_root" },
    };
    const guard = createV2RemoteRouteGuard({
      assertRoute,
      remoteInteractive: true,
      ctx: { session: { async get({ sessionID }) { return sessions[sessionID]; } } },
    });
    const configured = { providerID: "openai", id: "gpt-5.4" };
    const stale = { providerID: "anthropic", id: "claude-opus-4-7" };
    await guard.assertEvent({ sessionID: "ses_root", agent: "Build+", model: configured });
    await assert.rejects(
      () => guard.assertEvent({ sessionID: "ses_root", agent: "Build+", model: stale }),
      /V2 remote ACP route mismatch/,
    );
    await assert.rejects(
      () => guard.assertEvent({ sessionID: "ses_root", agent: "SEO", model: configured }),
      /V2 remote ACP agent mismatch/,
    );
    // Compaction and non-primary helper turns are not forced onto the primary model.
    await guard.assertEvent({ sessionID: "ses_root", agent: "compaction", model: stale }, { compaction: true });
    await guard.assertEvent({ sessionID: "ses_root", kind: "compaction", agent: "Build+", model: stale });
    await guard.assertEvent({ sessionID: "ses_root", kind: "title", agent: "Build+", model: stale });
    // Child subagents (both cold-lookup and event-tracked) keep their tier route.
    await guard.assertEvent({ sessionID: "ses_child_cold", agent: "research-only", model: stale });
    guard.handleEvent({ type: "session.created", data: { sessionID: "ses_child_evt", parentID: "ses_root" } });
    await guard.assertEvent({ sessionID: "ses_child_evt", agent: "explore", model: stale });
    // Standard provider allowlist still applies to children and compaction.
    await assert.rejects(
      () => guard.assertEvent({ sessionID: "ses_child_evt", agent: "explore", model: { providerID: "openrouter", id: "x" } }),
      /not allowed/,
    );
    // Wrong nonce or non-remote process does not bind a remote route.
    assert.equal(bindV2RoutePolicy({ ...env, AIDEVOPS_PLUGIN_HEALTH_PROBE_NONCE: "wrong-nonce-0123456789" }, false).remoteRoute, null);
    assert.equal(bindV2RoutePolicy({ ...env, AIDEVOPS_REMOTE_INTERFACE: "0" }, false).remoteRoute, null);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("custom thinking models replace the default advisor unless explicitly pinned", () => {
  const base = mergeModelRouting(null, {specialist_advisor: {model: "openai/example", variant: "high"}});
  const tiers = {thinking: {models: ["anthropic/example"]}};
  assert.equal(mergeModelRouting(base, {tiers}).specialistAdvisor.model, "anthropic/example");
  assert.equal(mergeModelRouting(base, {tiers, specialist_advisor: base.specialistAdvisor}).specialistAdvisor.model, "openai/example");
});

test("ChatGPT OAuth restrictions survive overlays and do not restrict API keys", () => {
  const shipped = loadModelRouting([new URL("../../../configs/model-routing-table.json", import.meta.url)]);
  const routing = mergeModelRouting(shipped, { tiers: { standard: { models: [
    "openai/gpt-6.1-sol", "anthropic/claude-sonnet-5-5",
  ] } } });
  const providerState = { connected: ["openai", "anthropic"], all: [
    { id: "openai", models: { "gpt-6.1-sol": { id: "gpt-6.1-sol" } } },
    { id: "anthropic", models: { "claude-sonnet-5-5": { id: "claude-sonnet-5-5" } } },
  ] };
  assert.ok(routing.chatgptOAuthUnsupported.includes("gpt-6-astra"));
  assert.equal(selectConnectedRoutingCandidate(routing, "standard", providerState, undefined,
    { openAIAuthType: "oauth" }), "anthropic/claude-sonnet-5-5");
  assert.equal(selectConnectedRoutingCandidate(routing, "standard", providerState, undefined,
    { openAIAuthType: "api" }), "openai/gpt-6.1-sol");
  const openAIOnly = { ...providerState, connected: ["openai"] };
  assert.equal(selectConnectedRoutingCandidate(routing, "standard", openAIOnly, undefined,
    { openAIAuthType: "oauth" }), "");
  const overridden = mergeModelRouting(routing, { chatgpt_oauth_restrictions: { openai_unsupported: [] } });
  assert.equal(selectConnectedRoutingCandidate(overridden, "standard", openAIOnly, undefined,
    { openAIAuthType: "oauth" }), "openai/gpt-6.1-sol");
});

test("a model serving several tiers resolves by observed variant", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-model-routing-"));
  const table = join(root, "table.json");
  try {
    writeFileSync(table, JSON.stringify({
      tiers: {
        standard: { models: ["vendor/shared"], reasoning: { vendor: "low" } },
        thinking: { models: ["vendor/shared"], reasoning: { vendor: "high" } },
      },
      escalation_order: ["simple", "standard", "thinking"],
    }));
    const routing = loadModelRouting([table]);
    assert.equal(routingTierForModel(routing, "vendor/shared"), "standard");
    assert.equal(routingTierForModel(routing, "vendor/shared", "low"), "standard");
    assert.equal(routingTierForModel(routing, "vendor/shared", "medium"), "standard");
    assert.equal(routingTierForModel(routing, "vendor/shared", "high"), "thinking");
    assert.equal(routingTierForModel(routing, "vendor/shared", "xhigh"), "standard");
    assert.equal(routingTierForModel(routing, "vendor/other", "medium"), "");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("partial higher-precedence routing tables inherit unspecified framework tiers", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-model-routing-"));
  const framework = join(root, "framework.json");
  const custom = join(root, "custom.json");
  try {
    writeFileSync(framework, JSON.stringify({
      tiers: {
        simple: { models: ["vendor/simple"], reasoning: { vendor: "low" } },
        standard: { models: ["vendor/standard"], reasoning: { vendor: "medium" } },
        thinking: { models: ["vendor/thinking"], reasoning: { vendor: "high" } },
      },
      escalation_order: ["simple", "standard", "thinking"],
    }));
    writeFileSync(custom, JSON.stringify({
      tiers: {
        standard: { models: ["custom/standard"], reasoning: { custom: "max" } },
      },
    }));

    const routing = loadModelRouting([custom, framework]);
    assert.deepEqual(routingProfile(routing, "simple"), {
      tier: "simple", model: "vendor/simple", variant: "medium",
    });
    assert.deepEqual(routingProfile(routing, "standard"), {
      tier: "standard", model: "custom/standard", variant: "max",
    });
    assert.deepEqual(routingProfile(routing, "thinking"), {
      tier: "thinking", model: "vendor/thinking", variant: "high",
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("an explicit empty model list disables only that tier", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-model-routing-empty-"));
  const framework = join(root, "framework.json");
  const custom = join(root, "custom.json");
  try {
    writeFileSync(framework, JSON.stringify({ tiers: {
      simple: { models: ["vendor/simple"] },
      standard: { models: ["vendor/standard"] },
    } }));
    writeFileSync(custom, JSON.stringify({ tiers: { simple: { models: [] } } }));
    const routing = loadModelRouting([custom, framework]);
    assert.equal(routingProfile(routing, "simple").model, "");
    assert.equal(routingProfile(routing, "standard").model, "vendor/standard");
    assert.equal(nextRoutingTier(routing, "simple"), "standard");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("capability escalation skips an explicitly disabled tier", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-model-routing-skip-"));
  const framework = join(root, "framework.json");
  const custom = join(root, "custom.json");
  try {
    writeFileSync(framework, JSON.stringify({ tiers: {
      simple: { models: ["vendor/simple"] },
      standard: { models: ["vendor/standard"] },
      thinking: { models: ["vendor/thinking"] },
    } }));
    writeFileSync(custom, JSON.stringify({ tiers: { standard: { models: [] } } }));
    const routing = loadModelRouting([custom, framework]);
    assert.equal(nextRoutingTier(routing, "simple"), "thinking");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("an explicit empty reasoning value clears the framework variant", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-model-routing-variant-"));
  const framework = join(root, "framework.json");
  const custom = join(root, "custom.json");
  try {
    writeFileSync(framework, JSON.stringify({ tiers: {
      standard: {
        models: ["vendor/standard"],
        reasoning: { "vendor/standard": "high" },
      },
    } }));
    writeFileSync(custom, JSON.stringify({ tiers: {
      standard: { reasoning: { "vendor/standard": "" } },
    } }));
    const routing = loadModelRouting([custom, framework]);
    assert.equal(routingProfile(routing, "standard").variant, "");

    const routed = { model: "standard" };
    assert.equal(applyAgentRoutingProfile(routed, "standard", routing), true);
    assert.deepEqual(routed, {});

    const pinned = { model: "other/pinned", variant: "native" };
    assert.equal(applyAgentRoutingProfile(pinned, "standard", routing), false);
    assert.deepEqual(pinned, { model: "other/pinned", variant: "native" });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("connected provider state selects the first usable same-tier candidate", () => {
  const routing = {
    tiers: {
      simple: { models: [] },
      standard: { models: ["openai/primary", "anthropic/fallback"] },
      thinking: { models: [] },
    },
  };
  const providerState = {
    connected: ["anthropic"],
    all: [
      { id: "openai", models: { primary: { id: "primary" } } },
      { id: "anthropic", models: { fallback: { id: "fallback" } } },
    ],
  };

  assert.equal(
    selectConnectedRoutingCandidate(routing, "standard", providerState),
    "anthropic/fallback",
  );
});

test("routing skips a model rejected for the active auth signature", () => {
  const routing = {
    tiers: {
      simple: { models: [] },
      standard: { models: ["openai/rejected", "openai/next"] },
      thinking: { models: [] },
    },
  };
  const providerState = {
    connected: ["openai"],
    all: [{ id: "openai", models: { rejected: { id: "rejected" }, next: { id: "next" } } }],
  };
  const signature = authSignatureFromHeaders(new Headers({ authorization: "Bearer synthetic", "chatgpt-account-id": "acct" }));
  const now = Date.now();
  markModelUnavailable("openai/rejected", signature, { ttlMs: 100, now });
  const otherSignature = authSignatureFromHeaders(new Headers({ authorization: "Bearer other", "chatgpt-account-id": "other" }));
  assert.equal(isModelUnavailable("openai/rejected"), false);
  assert.equal(selectConnectedRoutingCandidate(routing, "standard", providerState, undefined, { authSignature: otherSignature }), "openai/rejected");
  assert.equal(isModelUnavailable("openai/rejected", signature, now + 99), true);
  assert.equal(isModelUnavailable("openai/rejected", signature, now + 100), false);
  markModelUnavailable("openai/rejected", signature, { ttlMs: 100, now });
  assert.equal(
    selectConnectedRoutingCandidate(routing, "standard", providerState, undefined, { authSignature: signature }),
    "openai/next",
  );
  clearModelUnavailable("openai/rejected", signature);
  assert.equal(
    selectConnectedRoutingCandidate(routing, "standard", providerState, undefined, { authSignature: signature }),
    "openai/rejected",
  );
});

test("routing skips exhausted provider pools until reset (GH#37649)", () => {
  const routing = { tiers: { standard: { models: ["anthropic/sonnet", "openai/sol"] } } };
  const providerState = { connected: ["anthropic", "openai"], all: [
    { id: "anthropic", models: { sonnet: { id: "sonnet" } } },
    { id: "openai", models: { sol: { id: "sol" } } },
  ] };
  const select = (availability) => selectConnectedRoutingCandidate(routing, "standard", providerState, undefined, availability);
  const now = Date.now();

  assert.equal(select({ rateLimitedProviders: { anthropic: now + 60_000 } }), "openai/sol");
  assert.equal(select({ rateLimitedProviders: { anthropic: now - 1 } }), "anthropic/sonnet", "expired reset recovers");
  assert.equal(select({ rateLimitedProviders: { anthropic: now + 60_000, openai: now + 60_000 } }), "");
  assert.equal(candidateRateLimitedUntil("anthropic/sonnet", { rateLimitedProviders: { anthropic: now + 60_000 } }, now), now + 60_000);
  assert.equal(candidateRateLimitedUntil("openai/sol", { rateLimitedProviders: { anthropic: now + 60_000 } }, now), 0);
});

test("a provider pool is rate limited only when no account can serve and OAuth is active (GH#37649)", () => {
  const now = Date.now();
  const limited = (cooldownUntil) => ({ status: "rate-limited", cooldownUntil });
  assert.equal(poolRateLimitedUntil([], now), 0);
  assert.equal(poolRateLimitedUntil([limited(now + 5_000), { status: "active", cooldownUntil: null }], now), 0);
  assert.equal(poolRateLimitedUntil([limited(now + 5_000), limited(now + 2_000)], now), now + 2_000);
  assert.equal(poolRateLimitedUntil([limited(now + 5_000), { status: "auth-error", cooldownUntil: now + 9_000 }], now), now + 5_000);
  assert.equal(poolRateLimitedUntil([limited(now - 1)], now), 0, "expired cooldowns are routable");
  assert.equal(poolRateLimitedUntil([limited(now - 1), limited(now + 5_000)], now), 0, "one recovered account keeps the provider routable");
  assert.equal(poolRateLimitedUntil([{ status: "auth-error", cooldownUntil: now + 5_000 }], now), 0, "auth failures are a different class");

  const accounts = () => [limited(now + 5_000)];
  assert.deepEqual(rateLimitedProviders({
    now,
    readAuth: (provider) => (provider === "anthropic" ? { type: "oauth" } : { type: "api" }),
    readAccounts: accounts,
  }), { anthropic: now + 5_000 }, "API-key providers do not use the pool");
  assert.deepEqual(rateLimitedProviders({
    now,
    readAuth: () => ({ type: "oauth" }),
    readAccounts: () => { throw new Error("unreadable pool"); },
  }), {}, "an unreadable pool never blocks routing");
});

test("config-only providers without credentials are not routable (GH#35762)", () => {
  const routing = {
    tiers: {
      simple: { models: [] },
      standard: { models: ["openai/primary", "anthropic/fallback"] },
      thinking: { models: [] },
    },
  };
  const models = (id) => ({ [id]: { id } });
  const anthropic = { id: "anthropic", source: "config", key: "set", options: {}, models: models("fallback") };
  const state = (openai) => ({ connected: ["openai", "anthropic"], all: [openai, anthropic] });
  const configOnly = { id: "openai", source: "config", env: ["OPENAI_API_KEY"], options: {}, models: models("primary") };

  assert.equal(selectConnectedRoutingCandidate(routing, "standard", state(configOnly)), "anthropic/fallback");
  for (const credentialed of [
    { ...configOnly, key: "env-key" },
    { ...configOnly, options: { apiKey: "opencode-oauth-dummy-key" } },
    { ...configOnly, options: { baseURL: "http://127.0.0.1:11434/v1" } },
    { ...configOnly, source: "env" },
  ]) {
    assert.equal(selectConnectedRoutingCandidate(routing, "standard", state(credentialed)), "openai/primary");
  }
  assert.equal(
    selectConnectedRoutingCandidate(routing, "standard", { connected: ["openai"], all: [configOnly] }),
    "",
  );
});

test("conversation routing derives only unambiguous provider fallbacks", () => {
  assert.deepEqual(
    withUnambiguousProviderFallbacks({"openai/model-a": "high"}),
    {"openai/model-a": "high", openai: "high"},
  );
  const ambiguous = withUnambiguousProviderFallbacks({
    "openai/model-a": "high",
    "openai/model-b": "max",
  });
  assert.equal(Object.hasOwn(ambiguous, "openai"), false);
});

test("agent routing metadata defers tier selection while preserving explicit model pins", () => {
  const routing = {
    tiers: {
      simple: { models: [] },
      standard: { models: ["vendor/standard"] },
      thinking: { models: [] },
    },
  };
  const state = { tiers: new Map(), pinned: new Set() };
  const routed = { aidevops_model_tier: "standard" };
  assert.equal(registerAgentRoutingIntent(state, "general", routed, "simple", routing), true);
  assert.equal(state.tiers.get("general"), "standard");
  assert.deepEqual(routed, {});

  const pinned = { model: "other/pinned", aidevops_model_tier: "thinking" };
  assert.equal(registerAgentRoutingIntent(state, "custom", pinned, "standard", routing), false);
  assert.equal(state.pinned.has("custom"), true);
  assert.deepEqual(pinned, { model: "other/pinned" });
});

const credentialed = () => true;
// The default reads the real OAuth pool; tests pin it (GH#40921).
const noLimits = () => ({});

test("compaction uses the simple route only when its input budget fits the managed target", () => {
  const routing = { tiers: { simple: { models: ["openai/gpt-6-luna"], reasoning: { openai: "low" } } } };
  const config = { provider: { openai: { models: {
    "gpt-6-luna": { limit: { input: 260000, output: 128000, context: 388000 } },
  } } } };
  assert.equal(applyCompactionRouting(config, routing, { rateLimited: noLimits, hasCredentials: credentialed }), true);
  assert.deepEqual(config.agent.compaction, { model: "openai/gpt-6-luna", variant: "high" });

  const tooSmall = { provider: { openai: { models: {
    "gpt-6-luna": { limit: { input: 239999 } },
  } } } };
  assert.equal(applyCompactionRouting(tooSmall, routing, { rateLimited: noLimits, hasCredentials: credentialed }), false);
  assert.deepEqual(tooSmall.agent.compaction, {});
});

test("compaction skips a too-small first simple candidate for the next that fits (GH#32934)", () => {
  const routing = { tiers: { simple: {
    models: ["anthropic/claude-haiku-4-5", "openai/gpt-6-luna"],
    reasoning: { "anthropic/claude-haiku-4-5": "high", "openai/gpt-6-luna": "medium" },
  } } };
  const config = { provider: {
    anthropic: { models: { "claude-haiku-4-5": { limit: { context: 200000, output: 32000 } } } },
    openai: { models: { "gpt-6-luna": { limit: { input: 260000, output: 128000, context: 388000 } } } },
  } };
  assert.equal(applyCompactionRouting(config, routing, { rateLimited: noLimits, hasCredentials: credentialed }), true);
  assert.equal(config.agent.compaction.model, "openai/gpt-6-luna");
});

test("compaction without OpenAI credentials falls back to catalog Haiku 5.5, then the parent (GH#36169)", () => {
  const routing = { compactionReasoning: "xhigh", tiers: { simple: {
    models: ["openai/gpt-6-luna", "anthropic/claude-haiku-5-5"],
  } } };
  // The plugin always writes OpenAI limits; Haiku 5.5 exists only in the catalog.
  const config = () => ({ provider: { openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } } } });
  const env = {};
  const anthropicOnly = config();
  const check = createCompactionCredentialCheck(anthropicOnly, { env, authProviders: new Set(["anthropic"]), localProviders: [] });
  assert.equal(applyCompactionRouting(anthropicOnly, routing, { rateLimited: noLimits, hasCredentials: check }), true);
  assert.deepEqual(anthropicOnly.agent.compaction, { model: "anthropic/claude-haiku-5-5", variant: "xhigh" });

  const none = config();
  const noCredentials = createCompactionCredentialCheck(none, { env, authProviders: new Set(), localProviders: [] });
  assert.equal(applyCompactionRouting(none, routing, { rateLimited: noLimits, hasCredentials: noCredentials }), false);
  assert.deepEqual(none.agent.compaction, {});

  const keyed = config();
  const envCheck = createCompactionCredentialCheck(keyed, { env: { OPENAI_API_KEY: "x" }, authProviders: new Set(), localProviders: [] });
  assert.equal(applyCompactionRouting(keyed, routing, { rateLimited: noLimits, hasCredentials: envCheck }), true);
  assert.equal(keyed.agent.compaction.model, "openai/gpt-6-luna");

  const disabled = { ...config(), disabled_providers: ["openai"] };
  const disabledCheck = createCompactionCredentialCheck(disabled, { env, authProviders: new Set(["openai", "anthropic"]), localProviders: [] });
  assert.equal(applyCompactionRouting(disabled, routing, { rateLimited: noLimits, hasCredentials: disabledCheck }), true);
  assert.equal(disabled.agent.compaction.model, "anthropic/claude-haiku-5-5");
});

test("GH#43313: settings.compaction_model prefers a compaction-only model while preserving safety checks", () => {
  const root = mkdtempSync(join(tmpdir(), "aidevops-compaction-model-"));
  const framework = join(root, "framework.json");
  const custom = join(root, "custom.json");
  const clear = join(root, "clear.json");
  try {
    writeFileSync(framework, JSON.stringify({
      tiers: { simple: { models: ["openai/gpt-6-luna", "anthropic/claude-haiku-5-5"] } },
      settings: { compaction_reasoning: "high" },
    }));
    writeFileSync(custom, JSON.stringify({
      settings: { compaction_model: "anthropic/claude-haiku-5-5" },
    }));
    writeFileSync(clear, JSON.stringify({
      settings: { compaction_model: null },
    }));

    const baseRouting = loadModelRouting([framework]);
    assert.equal(baseRouting.compactionModel, "");

    const overridden = loadModelRouting([custom, framework]);
    assert.equal(overridden.compactionModel, "anthropic/claude-haiku-5-5");
    assert.deepEqual(overridden.tiers.simple.models, ["openai/gpt-6-luna", "anthropic/claude-haiku-5-5"]);

    // Inherited when an unrelated overlay omits compaction_model, cleared when set to null/"".
    assert.equal(mergeModelRouting(overridden, { settings: { compaction_reasoning: "medium" } }).compactionModel, "anthropic/claude-haiku-5-5");
    assert.equal(loadModelRouting([clear, custom, framework]).compactionModel, "");
    assert.equal(mergeModelRouting(overridden, { settings: { compaction_model: "not-a-model" } }).compactionModel, "");

    const makeConfig = () => ({ provider: { openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } } } });
    const bothCreds = (cfg) => createCompactionCredentialCheck(cfg, {
      env: {},
      authProviders: new Set(["openai", "anthropic"]),
      localProviders: [],
    });

    // Unset: behaviour unchanged (Luna first when credentialed).
    const defaultCfg = makeConfig();
    assert.equal(applyCompactionRouting(defaultCfg, baseRouting, { rateLimited: noLimits, hasCredentials: bothCreds(defaultCfg) }), true);
    assert.equal(defaultCfg.agent.compaction.model, "openai/gpt-6-luna");

    // Set: Haiku wins ahead of credentialed Luna without changing tiers.simple.models.
    const haikuCfg = makeConfig();
    assert.equal(applyCompactionRouting(haikuCfg, overridden, { rateLimited: noLimits, hasCredentials: bothCreds(haikuCfg) }), true);
    assert.deepEqual(haikuCfg.agent.compaction, { model: "anthropic/claude-haiku-5-5", variant: "high" });

    // Explicit opencode.json pin still wins over settings.compaction_model.
    const pinnedCfg = { ...makeConfig(), agent: { compaction: { model: "openai/gpt-6-luna" } } };
    assert.equal(applyCompactionRouting(pinnedCfg, overridden, {
      rateLimited: noLimits,
      hasCredentials: bothCreds(pinnedCfg),
      workerSandbox: false,
    }), false);
    assert.equal(pinnedCfg.agent.compaction.model, "openai/gpt-6-luna");

    // Safety checks still apply: missing Anthropic credentials fall back to credentialed Luna.
    const openAIOnlyCfg = makeConfig();
    const openAIOnly = createCompactionCredentialCheck(openAIOnlyCfg, {
      env: {},
      authProviders: new Set(["openai"]),
      localProviders: [],
    });
    assert.equal(applyCompactionRouting(openAIOnlyCfg, overridden, { rateLimited: noLimits, hasCredentials: openAIOnly }), true);
    assert.equal(openAIOnlyCfg.agent.compaction.model, "openai/gpt-6-luna");

    // Local-only residency still blocks a cloud settings.compaction_model override.
    const localCfg = {
      model: "ollama/llama3",
      provider: {
        ollama: { models: { llama3: { limit: { input: 260000 } } } },
        openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } },
      },
    };
    const localRouting = mergeModelRouting(overridden, {
      tiers: { simple: { models: ["ollama/llama3", "openai/gpt-6-luna"] } },
    });
    assert.equal(applyCompactionRouting(localCfg, localRouting, {
      policy: { bound: true, localProviders: ["ollama"] },
      localProviders: ["ollama"],
      rateLimited: noLimits,
      hasCredentials: credentialed,
    }), true);
    assert.equal(localCfg.agent.compaction.model, "ollama/llama3");

    // Availability / rate-limit / input-limit checks still skip an unusable override.
    const unavailableCfg = makeConfig();
    assert.equal(applyCompactionRouting(unavailableCfg, overridden, {
      rateLimited: noLimits,
      hasCredentials: bothCreds(unavailableCfg),
      isUnavailable: (model) => model === "anthropic/claude-haiku-5-5",
    }), true);
    assert.equal(unavailableCfg.agent.compaction.model, "openai/gpt-6-luna");

    const rateLimitedCfg = makeConfig();
    assert.equal(applyCompactionRouting(rateLimitedCfg, overridden, {
      rateLimited: () => ({ anthropic: Date.now() + 60_000 }),
      hasCredentials: bothCreds(rateLimitedCfg),
    }), true);
    assert.equal(rateLimitedCfg.agent.compaction.model, "openai/gpt-6-luna");

    // Live reroute off settings.compaction_model falls back to Luna on rejection.
    const rerouteCfg = makeConfig();
    assert.equal(applyCompactionRouting(rerouteCfg, overridden, {
      rateLimited: noLimits,
      hasCredentials: bothCreds(rerouteCfg),
      isUnavailable: () => false,
    }), true);
    assert.equal(rerouteCfg.agent.compaction.model, "anthropic/claude-haiku-5-5");
    assert.ok(rerouteCompactionAfterRejection("anthropic/claude-haiku-5-5") >= 1);
    assert.equal(rerouteCfg.agent.compaction.model, "openai/gpt-6-luna");
    assert.equal(haikuCfg.agent.compaction.model, "openai/gpt-6-luna");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("compaction credential check trusts local providers and credential options", () => {
  const config = { provider: { custom: { options: { baseURL: "http://localhost:1/v1" } }, bare: {} } };
  const check = createCompactionCredentialCheck(config, { env: {}, authProviders: new Set(), localProviders: ["ollama"] });
  assert.equal(check("ollama"), true);
  assert.equal(check("custom"), true);
  assert.equal(check("bare"), false);
  assert.equal(check("openai"), false);
});

test("compaction effort is fixed both ways from the model's own variants (GH#36169)", () => {
  const routing = { compactionReasoning: "high", tiers: { simple: { models: ["openai/gpt-6-luna"] } } };
  const lunaVariants = Object.fromEntries(["none", "low", "medium", "high", "xhigh"]
    .map((effort) => [effort, { reasoningEffort: effort, reasoningSummary: "auto" }]));
  const luna = { providerID: "openai", id: "gpt-6-luna", variants: lunaVariants };
  const logs = [];
  const log = (level, message) => logs.push(`${level} ${message}`);

  const low = { options: { reasoningEffort: "low" } };
  assert.deepEqual(applyCompactionEffort({ agent: "compaction", model: luna }, low, routing, { env: {}, log }), { from: "low", to: "high" });
  assert.deepEqual(low.options, { reasoningEffort: "high", reasoningSummary: "auto" });
  assert.deepEqual(logs, ["INFO [compaction] effort low -> high (gpt-6-luna)"]);

  // An Opus parent's `max` has no Luna variant, so OpenCode sent no effort at all.
  const absent = { options: {} };
  assert.deepEqual(applyCompactionEffort({ agent: "compaction", model: luna }, absent, routing, { env: {} }), { from: "default", to: "high" });

  const maxed = { options: { reasoningEffort: "xhigh" } };
  applyCompactionEffort({ agent: "compaction", model: luna }, maxed, { ...routing, compactionReasoning: "max" }, { env: {} });
  assert.equal(maxed.options.reasoningEffort, "xhigh", "max falls back to Luna's highest catalogued variant");

  const opusVariants = { high: { thinking: { type: "adaptive" }, effort: "high" }, max: { thinking: { type: "adaptive" }, effort: "max" } };
  const opus = { providerID: "anthropic", id: "claude-opus-5-5", variants: opusVariants };
  const opusMax = { options: { thinking: { type: "adaptive", display: "summarized" }, effort: "max" } };
  applyCompactionEffort({ agent: "compaction", model: opus }, opusMax, routing, { env: {} });
  assert.deepEqual(opusMax.options, { thinking: { type: "adaptive", display: "summarized" }, effort: "high" });

  const primary = { options: { effort: "max" } };
  assert.equal(applyCompactionEffort({ agent: "build-plus", model: opus }, primary, routing, { env: {} }), null);
  assert.equal(primary.options.effort, "max");

  const envTarget = { options: { reasoningEffort: "high" } };
  applyCompactionEffort({ agent: "compaction", model: luna }, envTarget, routing, { env: { AIDEVOPS_COMPACTION_EFFORT: "xhigh" } });
  assert.equal(envTarget.options.reasoningEffort, "xhigh");
  const capped = { options: { reasoningEffort: "high" } };
  applyCompactionEffort({ agent: "compaction", model: luna }, capped, routing, { env: { AIDEVOPS_COMPACTION_EFFORT: "xhigh", AIDEVOPS_COMPACTION_MAX_EFFORT: "medium" } });
  assert.equal(capped.options.reasoningEffort, "medium");

  // No variant catalogue: existing keys are only clamped down.
  const uncatalogued = { providerID: "vendor", id: "model" };
  const nested = { options: { reasoning: { effort: "max" } } };
  applyCompactionEffort({ agent: "compaction", model: uncatalogued }, nested, routing, { env: {} });
  assert.equal(nested.options.reasoning.effort, "high");
  const lowNested = { options: { reasoning: { effort: "low" } } };
  assert.equal(applyCompactionEffort({ agent: "compaction", model: uncatalogued }, lowNested, routing, { env: {} }), null);
});

test("compaction routing keeps local sessions local (GH#35893)", () => {
  const routing = { tiers: { simple: {
    models: ["openai/gpt-6-luna", "ollama/qwen-big"],
    reasoning: { "openai/gpt-6-luna": "medium" },
  } } };
  const provider = () => ({
    openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } },
    ollama: { models: { "qwen-big": { limit: { input: 262144 } } } },
  });
  const bound = { bound: true, localProviders: ["ollama"] };

  const opts = (extra) => ({ rateLimited: noLimits, hasCredentials: credentialed, ...extra });
  const boundLocal = { provider: provider() };
  assert.equal(applyCompactionRouting(boundLocal, routing, opts({ policy: bound })), true);
  assert.equal(boundLocal.agent.compaction.model, "ollama/qwen-big");

  const boundCloudOnly = { provider: { openai: provider().openai } };
  const cloudRouting = { tiers: { simple: { models: ["openai/gpt-6-luna"] } } };
  assert.equal(applyCompactionRouting(boundCloudOnly, cloudRouting, opts({ policy: bound })), false);
  assert.deepEqual(boundCloudOnly.agent.compaction, {});

  const unbound = { bound: false, localProviders: [] };
  const localDefault = { model: "ollama/qwen-big", provider: provider() };
  assert.equal(applyCompactionRouting(localDefault, routing, opts({ policy: unbound, localProviders: ["ollama"] })), true);
  assert.equal(localDefault.agent.compaction.model, "ollama/qwen-big");

  let reads = 0;
  const cloudDefault = { model: "anthropic/claude-opus-5-5", provider: provider() };
  const thunk = () => { reads += 1; return ["ollama"]; };
  assert.equal(applyCompactionRouting(cloudDefault, routing, opts({ policy: unbound, localProviders: thunk })), true);
  assert.deepEqual(cloudDefault.agent.compaction, { model: "openai/gpt-6-luna", variant: "high" });
  assert.equal(reads, 1);

  const noDefault = { provider: provider() };
  assert.equal(applyCompactionRouting(noDefault, routing, opts({ policy: unbound, localProviders: () => assert.fail("not read") })), true);
  assert.equal(noDefault.agent.compaction.model, "openai/gpt-6-luna");
});

test("compaction residency warning fires once for a local parent on a cloud route (GH#35893)", () => {
  const logs = [];
  const warn = createCompactionResidencyWarning({ localProviders: ["ollama"], log: (level, msg) => logs.push(`${level} ${msg}`) });
  const luna = { agent: "compaction", model: { providerID: "openai", id: "gpt-6-luna" } };
  assert.equal(warn({ agent: "build-plus", model: luna.model }, "ollama/qwen"), false);
  assert.equal(warn(luna, "anthropic/claude-opus-5-5"), false);
  assert.equal(warn({ agent: "compaction", model: { providerID: "ollama", id: "qwen" } }, "ollama/qwen"), false);
  assert.equal(warn(luna, ""), false);
  assert.equal(warn(luna, "ollama/qwen"), true);
  assert.equal(warn(luna, "ollama/qwen"), false);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /^WARN \[compaction\] local provider "ollama" session compacted on non-local provider "openai"/);
});

test("compaction preserves explicit user model and variant pins", () => {
  const routing = { tiers: { simple: { models: ["openai/gpt-6-luna"] } } };
  const config = { agent: { compaction: { model: "anthropic/pinned", variant: "high" } } };
  assert.equal(applyCompactionRouting(config, routing, { workerSandbox: false, hasCredentials: () => false }), false);
  assert.deepEqual(config.agent.compaction, { model: "anthropic/pinned", variant: "high" });
});

test("headless workers re-route a compaction pin whose provider has no credentials (GH#40693)", () => {
  assert.equal(isHeadlessWorkerSandbox({ AIDEVOPS_HEADLESS: "true", AIDEVOPS_SESSION_ORIGIN: "worker" }), true);
  assert.equal(isHeadlessWorkerSandbox({ AIDEVOPS_HEADLESS: "true", AIDEVOPS_SESSION_ORIGIN: "interactive" }), false);
  assert.equal(isHeadlessWorkerSandbox({ AIDEVOPS_SESSION_ORIGIN: "worker" }), false);
  const routing = { tiers: { simple: { models: ["openai/gpt-6-luna", "xai/grok-mini"] } } };
  const provider = { xai: { models: { "grok-mini": { limit: { input: 260000 } } } } };
  const xaiOnly = (id) => id === "xai";
  const logs = [];
  const opts = { policy: null, localProviders: [], rateLimited: noLimits, hasCredentials: xaiOnly, isUnavailable: () => false,
    workerSandbox: true, log: (message) => logs.push(message) };

  const config = { provider, agent: { compaction: { model: "openai/gpt-5.6-sol", variant: "high" } } };
  assert.equal(applyCompactionRouting(config, routing, opts), true);
  assert.equal(config.agent.compaction.model, "xai/grok-mini");
  assert.equal(logs.length, 1);
  assert.match(logs[0], /compaction pin provider "openai" has no credentials in this worker/);

  // No credentialed candidate: compaction stays on the worker's own model.
  const parent = { agent: { compaction: { model: "openai/gpt-5.6-sol" } } };
  assert.equal(applyCompactionRouting(parent, { tiers: { simple: { models: ["openai/gpt-6-luna"] } } }, opts), false);
  assert.deepEqual(parent.agent.compaction, {});

  // A credentialed pin is kept in workers too.
  const usable = { agent: { compaction: { model: "xai/grok-pinned" } } };
  assert.equal(applyCompactionRouting(usable, routing, opts), false);
  assert.equal(usable.agent.compaction.model, "xai/grok-pinned");
  assert.equal(logs.length, 2, "one warning per released pin, none for a usable pin");
});

test("compaction skips a model rejected for the current auth and re-routes live (t18957)", () => {
  // Unique model ID: re-routing tracks every auto-routed config in the process.
  const routing = { tiers: { simple: { models: ["openai/gpt-t18957-a", "anthropic/claude-haiku-5-5"] } } };
  const config = { provider: { openai: { models: { "gpt-t18957-a": { limit: { input: 260000 } } } } } };
  const rejected = new Set();
  const opts = { policy: null, localProviders: [], rateLimited: noLimits, hasCredentials: () => true, isUnavailable: (m) => rejected.has(m) };
  assert.equal(applyCompactionRouting(config, routing, opts), true);
  assert.equal(config.agent.compaction.model, "openai/gpt-t18957-a");
  rejected.add("openai/gpt-t18957-a");
  assert.equal(rerouteCompactionAfterRejection("openai/other"), 0);
  assert.equal(rerouteCompactionAfterRejection("openai/gpt-t18957-a"), 1);
  assert.equal(config.agent.compaction.model, "anthropic/claude-haiku-5-5");
  const fresh = { provider: config.provider };
  assert.equal(applyCompactionRouting(fresh, routing, opts), true);
  assert.equal(fresh.agent.compaction.model, "anthropic/claude-haiku-5-5");
});

test("compaction re-route never overrides pins and keeps the route without an alternative (t18957)", () => {
  const routing = { tiers: { simple: { models: ["openai/gpt-t18957-b"] } } };
  const pinned = { agent: { compaction: { model: "openai/gpt-t18957-b" } } };
  assert.equal(applyCompactionRouting(pinned, routing, { isUnavailable: () => true, workerSandbox: false }), false);
  assert.equal(rerouteCompactionAfterRejection("openai/gpt-t18957-b"), 0);
  assert.equal(pinned.agent.compaction.model, "openai/gpt-t18957-b");
  const config = { provider: { openai: { models: { "gpt-t18957-b": { limit: { input: 260000 } } } } } };
  let down = false;
  const opts = { policy: null, localProviders: [], rateLimited: noLimits, hasCredentials: () => true, isUnavailable: () => down };
  assert.equal(applyCompactionRouting(config, routing, opts), true);
  down = true;
  assert.equal(rerouteCompactionAfterRejection("openai/gpt-t18957-b"), 0);
  assert.equal(config.agent.compaction.model, "openai/gpt-t18957-b");
});

test("provider exhaustion reports the next route, the parent, or no fallback (GH#40921)", () => {
  // Unique provider IDs: re-routing tracks every auto-routed config in the process.
  const limit = { limit: { input: 260000 } };
  const provider = { gh40921: { models: { luna: limit } }, gh40921b: { models: { haiku: limit } } };
  const opts = { policy: null, localProviders: [], rateLimited: noLimits, hasCredentials: () => true, isUnavailable: () => false };
  const both = { tiers: { simple: { models: ["gh40921/luna", "gh40921b/haiku"] } } };
  const routed = { provider };
  assert.equal(applyCompactionRouting(routed, both, opts), true);
  const only = { tiers: { simple: { models: ["gh40921/luna"] } } };
  const parentElsewhere = { provider, model: "gh40921b/sonnet" };
  const stranded = { provider, model: "gh40921/sol" };
  assert.equal(applyCompactionRouting(parentElsewhere, only, opts), true);
  assert.equal(applyCompactionRouting(stranded, only, opts), true);

  const changes = rerouteCompactionOffProvider("gh40921");
  const summary = changes.map(({ from, to, noFallback, running }) => ({ from, to, noFallback, running }));
  assert.deepEqual(summary, [
    { from: "gh40921/luna", to: "gh40921b/haiku", noFallback: false, running: true },
    { from: "gh40921/luna", to: "gh40921b/sonnet", noFallback: false, running: true },
    { from: "gh40921/luna", to: "", noFallback: true, running: true },
  ]);
  assert.equal(routed.agent.compaction.model, "gh40921b/haiku");
  assert.equal(stranded.agent.compaction.model, "gh40921/luna", "no alternative keeps the route");
});

test("persisted entitlement rejection respects auth, TTL and write failures (GH#40922)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "model-unavail-"));
  const previous = process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE;
  process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE = join(dir, "state", "model-unavailability.json");
  try {
    const { persistModelUnavailable, isModelUnavailablePersisted } = await import("../model-unavailability.mjs");
    const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
    const model = "openai/gpt-t40922-luna";
    const signature = authSignatureFromHeaders({ authorization: "Bearer synthetic-auth-a" });
    const otherSignature = authSignatureFromHeaders({ authorization: "Bearer synthetic-auth-b" });
    assert.equal(isModelUnavailablePersisted(model, signature), false);
    assert.equal(persistModelUnavailable(model, "raw-token-must-not-be-saved"), false);
    assert.equal(persistModelUnavailable(model, signature, { now: 1000, ttlMs: 500 }), true);
    // No in-memory record exists, so only the persisted one can apply.
    assert.equal(isModelUnavailablePersisted(model, signature, 1200), true);
    assert.equal(isModelUnavailablePersisted(model, otherSignature, 1200), false, "other auth is unaffected");
    assert.equal(isModelUnavailablePersisted(model, signature, 1600), false, "expired after TTL");
    const records = `${process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE}.d`;
    const record = join(records, readdirSync(records)[0]);
    assert.equal(statSync(record).mode & 0o777, 0o600);
    assert.equal(readFileSync(record, "utf8").includes("synthetic-auth-a"), false);
    writeFileSync(record, "invalid JSON");
    assert.equal(isModelUnavailablePersisted(model, signature, 1200), false, "corrupt state is ignored");
    process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE = join(dir, "blocked");
    writeFileSync(`${process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE}.d`, "not a directory");
    assert.equal(persistModelUnavailable(model, signature), false);
    const toasts = [];
    const client = { tui: { showToast: async (toast) => toasts.push(toast) } };
    const reroute = () => [{ running: true, to: "anthropic/claude-haiku-5-5" }];
    assert.equal(await noteCompactionModelRejected({ client, model, reroute: () => [] }), false);
    assert.equal(await noteCompactionModelRejected({ client, model, reroute }), true);
    assert.equal(await noteCompactionModelRejected({ client, model, reroute }), false);
    assert.equal(toasts.length, 1);
    assert.match(toasts[0].body.message, /Restart OpenCode/);
    assert.equal(await noteCompactionModelRejected({ client, model: `${model}-unsaved`, reroute, persisted: false }), true);
    assert.match(toasts[1].body.message, /recovery could not be saved.*Manually select/);
  } finally {
    if (previous === undefined) delete process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE;
    else process.env.AIDEVOPS_MODEL_UNAVAILABILITY_FILE = previous;
    rmSync(dir, { recursive: true, force: true });
  }
});

test("rejected running compaction with no alternative notifies without overriding pins (GH#40922)", async () => {
  const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
  const model = "openai/gpt-gh40922-no-fallback";
  const routing = { tiers: { simple: { models: [model] } } };
  const opts = { policy: null, localProviders: [], hasCredentials: () => true,
    rateLimited: noLimits, isUnavailable: () => false, workerSandbox: false };
  const config = { model, provider: { openai: { models: { "gpt-gh40922-no-fallback": { limit: { input: 260000 } } } } } };
  const pinned = { agent: { compaction: { model } } };
  assert.equal(applyCompactionRouting(pinned, routing, opts), false);
  const toasts = [];
  const client = { tui: { showToast: async (toast) => toasts.push(toast) } };
  assert.equal(await noteCompactionModelRejected({ client, model }), false, "explicit pin is not tracked");
  assert.equal(applyCompactionRouting(config, routing, opts), true);
  assert.equal(await noteCompactionModelRejected({ client, model }), true);
  assert.equal(await noteCompactionModelRejected({ client, model }), false);
  assert.equal(toasts.length, 1);
  assert.match(toasts[0].body.message, /no other configured model can compact/);
  assert.doesNotMatch(toasts[0].body.message, /Restart OpenCode and reopen/);
  assert.equal(pinned.agent.compaction.model, model);
});

test("rejection notices exclude an earlier rejected parent and retry failed delivery (GH#40922)", async () => {
  const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
  const parent = "openai/gpt-gh40922-parent";
  const model = "openai/gpt-gh40922-second";
  const routing = { tiers: { simple: { models: [parent, model] } } };
  const rejected = new Set([parent]);
  const config = { model: parent, provider: { openai: { models: {
    "gpt-gh40922-parent": { limit: { input: 260000 } },
    "gpt-gh40922-second": { limit: { input: 260000 } },
  } } } };
  assert.equal(applyCompactionRouting(config, routing, { policy: null, localProviders: [],
    hasCredentials: () => true, rateLimited: noLimits, isUnavailable: (candidate) => rejected.has(candidate),
    workerSandbox: false }), true);
  assert.equal(config.agent.compaction.model, model);
  rejected.add(model);
  const failedClient = { tui: { showToast: async () => { throw new Error("transient toast failure"); } } };
  assert.equal(await noteCompactionModelRejected({ client: failedClient, model }), false);
  const toasts = [];
  const client = { tui: { showToast: async (toast) => toasts.push(toast) } };
  assert.equal(await noteCompactionModelRejected({ client, model }), true);
  assert.equal(await noteCompactionModelRejected({ client, model }), false);
  assert.equal(toasts.length, 1);
  assert.match(toasts[0].body.message, /no other configured model can compact/);
  assert.doesNotMatch(toasts[0].body.message, /Restart OpenCode and reopen/);
});

test("an unknown parent fallback requires manual selection before restart (GH#40922)", async () => {
  const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
  const model = "openai/gpt-gh40922-unknown-parent";
  const config = { provider: { openai: { models: {
    "gpt-gh40922-unknown-parent": { limit: { input: 260000 } },
  } } } };
  assert.equal(applyCompactionRouting(config, { tiers: { simple: { models: [model] } } }, {
    policy: null, localProviders: [], hasCredentials: () => true,
    rateLimited: noLimits, isUnavailable: () => false, workerSandbox: false,
  }), true);
  const toasts = [];
  const client = { tui: { showToast: async (toast) => toasts.push(toast) } };
  assert.equal(await noteCompactionModelRejected({ client, model }), true);
  assert.match(toasts[0].body.message, /fallback model is unknown.*Manually select/);
  assert.doesNotMatch(toasts[0].body.message, /Restart OpenCode and reopen/);
});

// @opencode-ai/sdk is a transitive dependency of @opencode-ai/plugin; skip when
// the plugin's node_modules are not installed (clean checkout without npm ci).
const sdkClientModule = await import("@opencode-ai/sdk/client").catch(() => null);

test("resolved SDK toast errors release the claim for retry (GH#40922)", {
  skip: sdkClientModule ? false : "@opencode-ai/sdk not installed (run npm ci in the plugin directory)",
}, async () => {
  const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
  const { createOpencodeClient } = sdkClientModule;
  const model = "openai/gpt-gh40922-toast-sdk-error";
  const reroute = () => [{ running: true, to: "anthropic/claude-haiku-5-5" }];
  let attempts = 0;
  // The fake fetch never accesses this URL; the SDK still requires an absolute base.
  const client = createOpencodeClient({ baseUrl: import.meta.url, fetch: async () => {
    attempts += 1;
    return Response.json(attempts === 1 ? { message: "unavailable" } : true,
      { status: attempts === 1 ? 503 : 200 });
  } });
  assert.equal(await noteCompactionModelRejected({ client, model, reroute }), false);
  assert.equal(await noteCompactionModelRejected({ client, model, reroute }), true);
  assert.equal(await noteCompactionModelRejected({ client, model, reroute }), false);
  assert.equal(attempts, 2);
});

test("an unresponsive rejection toast has a deadline and retains its once-only claim (GH#40922)", { timeout: 5000 }, async () => {
  const { noteCompactionModelRejected } = await import("../compaction-route-notice.mjs");
  const model = "openai/gpt-gh40922-toast-deadline";
  const reroute = () => [{ running: true, to: "anthropic/claude-haiku-5-5" }];
  let signal;
  let attempts = 0;
  const client = { tui: { showToast: (request) => {
    attempts += 1;
    signal = request.signal;
    return new Promise(() => {});
  } } };
  const pending = noteCompactionModelRejected({ client, model, reroute });
  assert.equal(await noteCompactionModelRejected({ client, model, reroute }), false);
  assert.equal(attempts, 1);
  assert.equal(await pending, false, "the timeout releases the rejected-response path");
  assert.equal(signal.aborted, true);
  const toasts = [];
  const recoveredClient = { tui: { showToast: async (toast) => toasts.push(toast) } };
  assert.equal(await noteCompactionModelRejected({ client: recoveredClient, model, reroute }), false);
  assert.equal(toasts.length, 0, "an already published event cannot be retracted on timeout");
});

test("simultaneous processes preserve distinct entitlement rejection records (GH#40922)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "model-unavail-writers-"));
  const file = join(dir, "rejections.json");
  const env = { ...process.env, AIDEVOPS_MODEL_UNAVAILABILITY_FILE: file };
  const cwd = join(import.meta.dirname, "..");
  const run = promisify(execFile);
  try {
    await Promise.all(Array.from({ length: 8 }, (_, index) => run(process.execPath, ["--input-type=module", "--eval", `
      import assert from "node:assert/strict";
      import { persistModelUnavailable, openAIAuthSignature } from "./model-unavailability.mjs";
      assert.equal(persistModelUnavailable("openai/concurrent-${index}", openAIAuthSignature("synthetic-${index}")), true);
    `], { cwd, env })));
    execFileSync(process.execPath, ["--input-type=module", "--eval", `
      import assert from "node:assert/strict";
      import { isModelUnavailablePersisted, openAIAuthSignature } from "./model-unavailability.mjs";
      for (let index = 0; index < 8; index++) {
        assert.equal(isModelUnavailablePersisted("openai/concurrent-" + index, openAIAuthSignature("synthetic-" + index)), true);
      }
    `], { cwd, env, stdio: "pipe" });
    assert.equal(readdirSync(`${file}.d`).length, 8, "no partial temporary files left behind");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("installed 404 rejection toasts once and a fresh process compacts on Haiku (GH#40922)", () => {
  const dir = mkdtempSync(join(tmpdir(), "compaction-entitlement-runtime-"));
  const env = { ...process.env, HOME: dir, XDG_DATA_HOME: dir,
    AIDEVOPS_MODEL_UNAVAILABILITY_FILE: join(dir, "rejections.json") };
  const cwd = join(import.meta.dirname, "..");
  mkdirSync(join(dir, "opencode"));
  writeFileSync(join(dir, "opencode", "auth.json"), JSON.stringify({
    openai: { type: "oauth", access: "synthetic-compaction-auth", expires: Date.now() + 3600000 },
  }));
  const setup = String.raw`
    import assert from "node:assert/strict";
    import { applyCompactionRouting } from "./compaction-routing.mjs";
    const config = { provider: { openai: { models: { "gpt-6-luna": { limit: { input: 260000 } } } } } };
    const routing = { tiers: { simple: { models: ["openai/gpt-6-luna", "anthropic/claude-haiku-5-5"] } } };
    applyCompactionRouting(config, routing, { policy: null, localProviders: [],
      hasCredentials: () => true, rateLimited: () => ({}), workerSandbox: false });
  `;
  try {
    execFileSync(process.execPath, ["--input-type=module", "--eval", setup + String.raw`
      import { installOpenAIProviderFetchRotation } from "./openai-provider-auth.mjs";
      assert.equal(config.agent.compaction.model, "openai/gpt-6-luna");
      const toasts = [];
      globalThis.fetch = async () => new Response(JSON.stringify({ error: { code: "model_not_found" } }), { status: 404 });
      installOpenAIProviderFetchRotation({ tui: { showToast: async (toast) => toasts.push(toast) } });
      for (let index = 0; index < 2; index++) {
        const response = await fetch("https://chatgpt.com/backend-api/codex/responses", {
          method: "POST", headers: { authorization: "Bearer synthetic-compaction-auth" },
          body: JSON.stringify({ model: "gpt-6-luna", input: "synthetic prompt" }),
        });
        assert.equal(response.status, 404);
        assert.equal((await response.json()).error.code, "model_not_found");
      }
      assert.equal(toasts.length, 1);
      assert.match(toasts[0].body.message, /Restart OpenCode/);
      assert.equal(config.agent.compaction.model, "anthropic/claude-haiku-5-5");
    `], { cwd, env, stdio: "pipe" });
    execFileSync(process.execPath, ["--input-type=module", "--eval", setup + String.raw`
      assert.equal(config.agent.compaction.model, "anthropic/claude-haiku-5-5");
    `], { cwd, env, stdio: "pipe" });
    writeFileSync(join(dir, "opencode", "auth.json"), JSON.stringify({
      openai: { type: "oauth", access: "synthetic-replacement-auth" },
    }));
    execFileSync(process.execPath, ["--input-type=module", "--eval", setup + String.raw`
      assert.equal(config.agent.compaction.model, "openai/gpt-6-luna");
    `], { cwd, env, stdio: "pipe" });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
