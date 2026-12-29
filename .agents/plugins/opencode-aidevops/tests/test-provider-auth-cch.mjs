// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Tests for Anthropic OAuth provider CCH billing-header finalisation.
// ---------------------------------------------------------------------------
// Runs under the built-in `node:test` runner. No external deps.
//
//   node --test .agents/plugins/opencode-aidevops/tests/test-provider-auth-cch.mjs

import "./auth-fixture.mjs";
import { test, describe } from "node:test";
import assert from "node:assert/strict";

import {
  ALLOWED_FEATURE_BETAS,
  DEPRECATED_BETAS,
  REQUIRED_BETAS,
  buildRequestHeaders,
  mergeBetaHeaders,
  transformRequestBody,
} from "../provider-auth-request.mjs";
import { anthropicRequest } from "../v2-provider-request.mjs";
import { computeBodyHash, CCH_PLACEHOLDER } from "../provider-auth-cch.mjs";

function minimalMessagesBody() {
  return JSON.stringify({
    model: "claude-sonnet-4-6",
    messages: [{ role: "user", content: [{ type: "text", text: "Say hi." }] }],
    system: [{ type: "text", text: "You are helpful." }],
    max_tokens: 16,
    stream: true,
  });
}

const EPHEMERAL = Object.freeze({ type: "ephemeral" });
const HEADER_PREFIX = '"system":[{"type":"text","text":"x-anthropic-billing-header:';

/** Rebuild the hash input: placeholder at the billing header position only. */
function headerPlaceholderBody(transformed) {
  const headerStart = transformed.indexOf(HEADER_PREFIX);
  assert.ok(headerStart >= 0, "billing header must be the first system block");
  const cchIndex = transformed.indexOf("cch=", headerStart);
  return transformed.slice(0, cchIndex) + CCH_PLACEHOLDER + transformed.slice(cchIndex + CCH_PLACEHOLDER.length);
}

function countCacheMarkers(parsed) {
  const blocks = [
    ...(parsed.tools ?? []),
    ...(parsed.system ?? []),
    ...parsed.messages.flatMap((message) => (Array.isArray(message.content) ? message.content : [])),
  ];
  return blocks.filter((block) => block.cache_control).length;
}

function historyWithPlaceholderBody() {
  return JSON.stringify({
    model: "claude-opus-4-6",
    messages: [
      { role: "user", content: [{ type: "text", text: "Read the capture." }] },
      { role: "assistant", content: [{ type: "tool_use", id: "toolu_1", name: "read", input: { filePath: "capture.txt" } }] },
      {
        role: "user",
        content: [{
          type: "tool_result",
          tool_use_id: "toolu_1",
          content: `captured: x-anthropic-billing-header: cc_version=2.1.92.abc; cc_entrypoint=cli; ${CCH_PLACEHOLDER}`,
        }],
      },
    ],
    system: [{ type: "text", text: "You are helpful." }],
    max_tokens: 16,
    stream: true,
  });
}

describe("Anthropic CCH billing header", () => {
  test("replaces the cch placeholder with the xxHash64 body hash", () => {
    const transformed = transformRequestBody(minimalMessagesBody());
    const parsed = JSON.parse(transformed);
    const billingHeader = parsed.system[0].text;
    const match = billingHeader.match(/cch=([0-9a-f]{5});/);

    assert.ok(match, "billing header must contain a 5-char cch value");
    assert.notEqual(match[1], "00000", "placeholder cch value must not be sent to Anthropic");

    const placeholderBody = transformed.replace(/cch=[0-9a-f]{5};/, CCH_PLACEHOLDER);
    assert.equal(
      match[1],
      computeBodyHash(placeholderBody),
      "final cch value must hash the serialized body with the placeholder header",
    );
  });

  test("signs only the header when history already contains the placeholder text (GH#32444)", () => {
    const input = historyWithPlaceholderBody();
    const first = transformRequestBody(input);
    const second = transformRequestBody(input);
    const toolResult = (body) => JSON.parse(body).messages[2].content[0].content;

    assert.ok(toolResult(first).endsWith(CCH_PLACEHOLDER), "history bytes must not be signed");
    assert.equal(toolResult(first), toolResult(second));
    assert.equal(
      first.slice(0, first.indexOf(HEADER_PREFIX)),
      second.slice(0, second.indexOf(HEADER_PREFIX)),
      "serialized messages must be byte-identical across requests so the prompt cache can hit",
    );

    const header = JSON.parse(first).system[0].text;
    const match = header.match(/cch=([0-9a-f]{5});$/);
    assert.ok(match, "billing header must end with a signed 5-char cch value");
    assert.ok(!header.endsWith(CCH_PLACEHOLDER), "billing header must not ship unsigned");
    assert.ok(!header.includes("AIDEVOPS_CCH_"), "sentinel must never reach the wire");
    assert.equal(match[1], computeBodyHash(headerPlaceholderBody(first)));
  });

  test("keeps a cache breakpoint on redistributed system text (GH#32444)", () => {
    const transformed = transformRequestBody(JSON.stringify({
      model: "claude-sonnet-4-6",
      messages: [{ role: "user", content: [{ type: "text", text: "Say hi.", cache_control: EPHEMERAL }] }],
      system: [
        { type: "text", text: "Framework prompt.", cache_control: EPHEMERAL },
        { type: "text", text: "Project instructions.", cache_control: EPHEMERAL },
      ],
      max_tokens: 16,
      stream: true,
    }));
    const parsed = JSON.parse(transformed);

    assert.equal(parsed.system.length, 1, "only the billing header stays in system");
    assert.equal(parsed.messages[0].content[0].text, "Framework prompt.\n\nProject instructions.");
    assert.deepEqual(parsed.messages[0].content[0].cache_control, EPHEMERAL);
    assert.deepEqual(parsed.messages[0].content[1].cache_control, EPHEMERAL);
    assert.equal(countCacheMarkers(parsed), 2);
  });

  test("never exceeds four cache breakpoints when carrying the system marker", () => {
    const transformed = transformRequestBody(JSON.stringify({
      model: "claude-sonnet-4-6",
      messages: [
        { role: "user", content: [{ type: "text", text: "One.", cache_control: EPHEMERAL }] },
        { role: "assistant", content: [{ type: "text", text: "Two.", cache_control: EPHEMERAL }] },
        { role: "user", content: [{ type: "text", text: "Three.", cache_control: EPHEMERAL }] },
      ],
      system: [{ type: "text", text: "Framework prompt.", cache_control: EPHEMERAL }],
      tools: [{ name: "read", input_schema: { type: "object", properties: {} }, cache_control: EPHEMERAL }],
      max_tokens: 16,
      stream: true,
    }));
    const parsed = JSON.parse(transformed);

    assert.equal(parsed.messages[0].content[0].text, "Framework prompt.");
    assert.equal(parsed.messages[0].content[0].cache_control, undefined);
    assert.equal(countCacheMarkers(parsed), 4);
  });

  test("moves framework system prompts to the first user message", () => {
    const transformed = transformRequestBody(JSON.stringify({
      model: "claude-sonnet-4-6",
      messages: [{ role: "user", content: [{ type: "text", text: "Say hi." }] }],
      system: [
        { type: "text", text: "## aidevops Quality Rules\nUse OpenCode-specific instructions." },
        { type: "text", text: "You are Claude Code, Anthropic's official CLI for Claude." },
      ],
      max_tokens: 16,
      stream: true,
    }));
    const parsed = JSON.parse(transformed);

    assert.equal(parsed.system.length, 2, "only billing and official Claude Code prompt stay in system");
    assert.match(parsed.system[0].text, /^x-anthropic-billing-header:/);
    assert.equal(parsed.system[1].text, "You are Claude Code, Anthropic's official CLI for Claude.");
    assert.match(parsed.messages[0].content[0].text, /aidevops Quality Rules/);
    assert.equal(parsed.messages[0].content[1].text, "Say hi.");
  });

  test("drops unsupported adaptive metadata while preserving effort and tool calls", () => {
    const transformed = transformRequestBody(JSON.stringify({
      model: "claude-opus-5-5",
      messages: [{ role: "user", content: [{ type: "text", text: "Read README.md." }] }],
      thinking: { type: "adaptive", block_binding: "upstream-metadata" },
      output_config: { effort: "medium" },
      tools: [{ name: "read", input_schema: { type: "object", properties: {} } }],
      max_tokens: 64,
      stream: true,
    }));
    const parsed = JSON.parse(transformed);

    assert.deepEqual(parsed.thinking, { type: "adaptive" });
    assert.deepEqual(parsed.output_config, { effort: "medium" });
    assert.equal(parsed.tools[0].name, "Read");
    assert.ok(parsed.tools[0].input_schema.properties.agent__intent);
    assert.ok(!transformed.includes("block_binding"));
  });
});

describe("Anthropic OAuth anthropic-beta header merging (GH#43358)", () => {
  test("returns exact REQUIRED_BETAS when no incoming anthropic-beta is present", () => {
    const expected = REQUIRED_BETAS.join(",");
    assert.equal(mergeBetaHeaders(), expected);
    assert.equal(mergeBetaHeaders(new Headers()), expected);

    const headers = buildRequestHeaders("https://api.anthropic.com/v1/messages", {}, "dummy-token");
    assert.equal(headers.get("anthropic-beta"), expected);
  });

  test("preserves allowlisted body-driven betas from Request headers while dropping unlisted and deprecated betas", () => {
    const incoming = [
      "interleaved-thinking-2025-05-14",
      "mid-conversation-output-config-2026-07-01",
      "compact-2026-01-12",
      "inline-tools-2026-09-15",
      "fast-mode-2026-02-01",
      "mid-conversation-output-config-2026-07-01",
      "thinking-binding-controls-2026-08-01",
      "fine-grained-tool-streaming-2025-05-14",
      ...DEPRECATED_BETAS,
    ].join(", ");
    const request = new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "anthropic-beta": incoming },
    });

    const headers = buildRequestHeaders(request, {}, "dummy-token");
    const betas = headers.get("anthropic-beta").split(",");

    assert.deepEqual(betas, [
      ...REQUIRED_BETAS,
      "mid-conversation-output-config-2026-07-01",
      "compact-2026-01-12",
      "inline-tools-2026-09-15",
      "fast-mode-2026-02-01",
    ]);
    assert.ok(!betas.includes("thinking-binding-controls-2026-08-01"));
    assert.ok(!betas.includes("fine-grained-tool-streaming-2025-05-14"));
    for (const deprecated of DEPRECATED_BETAS) {
      assert.ok(!betas.includes(deprecated), `deprecated beta ${deprecated} must be filtered`);
    }
    for (const feature of ALLOWED_FEATURE_BETAS) {
      assert.ok(betas.includes(feature), `allowlisted beta ${feature} must be preserved`);
    }
  });

  test("preserves allowlisted betas passed via init.headers (V1 fetch path)", () => {
    const headers = buildRequestHeaders(
      "https://api.anthropic.com/v1/messages",
      {
        headers: {
          "Anthropic-Beta": "mid-conversation-output-config-2026-07-01, unlisted-custom-beta-2026-01-01, code-execution-2025-01-24",
        },
      },
      "dummy-token",
    );

    assert.deepEqual(headers.get("anthropic-beta").split(","), [
      ...REQUIRED_BETAS,
      "mid-conversation-output-config-2026-07-01",
    ]);
  });

  test("V2 anthropicRequest preserves mid-conversation effort beta alongside transformed body", async () => {
    const rawBody = JSON.stringify({
      model: "claude-opus-5-5",
      messages: [
        { role: "user", content: [{ type: "text", text: "Reply with just ok." }] },
        { role: "assistant", content: [{ type: "text", text: "ok" }] },
        { role: "system", content: [], output_config: { effort: "medium" } },
        { role: "user", content: [{ type: "text", text: "Reply ok2." }] },
      ],
      system: [{ type: "text", text: "You are helpful." }],
      thinking: { type: "adaptive", block_binding: "upstream-metadata" },
      output_config: { effort: "medium" },
      max_tokens: 64,
      stream: true,
    });
    const hostRequest = new Request("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-api-key": "aidevops-oauth-pool",
        "anthropic-beta": "interleaved-thinking-2025-05-14,mid-conversation-output-config-2026-07-01,thinking-binding-controls-2026-08-01",
      },
      body: rawBody,
    });

    const transformed = transformRequestBody(rawBody);
    const outgoing = anthropicRequest(hostRequest, "dummy-token", transformed);
    const outgoingBody = await outgoing.json();

    assert.equal(outgoing.url, "https://api.anthropic.com/v1/messages?beta=true");
    assert.equal(outgoing.headers.get("authorization"), "Bearer dummy-token");
    assert.equal(outgoing.headers.get("x-api-key"), null);
    assert.deepEqual(outgoing.headers.get("anthropic-beta").split(","), [
      ...REQUIRED_BETAS,
      "mid-conversation-output-config-2026-07-01",
    ]);
    assert.deepEqual(outgoingBody.messages[2], { role: "system", content: [], output_config: { effort: "medium" } });
    assert.deepEqual(outgoingBody.thinking, { type: "adaptive" });
  });
});
