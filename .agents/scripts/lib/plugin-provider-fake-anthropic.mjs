// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Fake Anthropic Messages API (SSE) for plugin-provider-scenario.mjs (GH#41012).
// Each tooled request pops the next scripted step; untooled requests (title
// generation) get a fixed short text. Records are content-free.

import http from "node:http";

function parseJSON(text, fallback) {
  try {
    return JSON.parse(text);
  } catch {
    return fallback;
  }
}

function messageStart(id, model) {
  return ["message_start", { message: { id, type: "message", role: "assistant", model, content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 50, output_tokens: 1 } } }];
}

function finish(stopReason, outputTokens) {
  return [["message_delta", { delta: { stop_reason: stopReason, stop_sequence: null }, usage: { output_tokens: outputTokens } }], ["message_stop", {}]];
}

function textEvents(id, model, text) {
  return [
    messageStart(id, model),
    ["content_block_start", { index: 0, content_block: { type: "text", text: "" } }],
    ["content_block_delta", { index: 0, delta: { type: "text_delta", text } }],
    ["content_block_stop", { index: 0 }],
    ...finish("end_turn", 5),
  ];
}

function lengthEvents(id, model, maxTokens) {
  return [
    messageStart(id, model),
    ["content_block_start", { index: 0, content_block: { type: "thinking", thinking: "", signature: "" } }],
    ["content_block_delta", { index: 0, delta: { type: "thinking_delta", thinking: "Considering the task at length..." } }],
    ["content_block_delta", { index: 0, delta: { type: "signature_delta", signature: "fakesig" } }],
    ["content_block_stop", { index: 0 }],
    ...finish("max_tokens", maxTokens),
  ];
}

function toolEvents(id, model, step) {
  const [, name, ...rest] = step.split(":");
  return [
    messageStart(id, model),
    ["content_block_start", { index: 0, content_block: { type: "tool_use", id: `toolu_${id}`, name, input: {} } }],
    ["content_block_delta", { index: 0, delta: { type: "input_json_delta", partial_json: rest.join(":") || "{}" } }],
    ["content_block_stop", { index: 0 }],
    ...finish("tool_use", 10),
  ];
}

function eventsFor(step, id, model, maxTokens) {
  if (step === "length") return lengthEvents(id, model, maxTokens || 32_000);
  if (step === "overloaded") return [messageStart(id, model), ["error", { error: { type: "overloaded_error", message: "Overloaded" } }]];
  if (step.startsWith("tool:")) return toolEvents(id, model, step);
  return textEvents(id, model, step.slice("text:".length));
}

function writeSSE(res, events) {
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  for (const [type, data] of events) res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
  res.end();
}

function lastUserText(body) {
  const user = [...(body.messages || [])].reverse().find((message) => message.role === "user");
  if (!user) return "";
  if (typeof user.content === "string") return user.content;
  return (user.content || []).map((block) => block.text || "").join("\n");
}

function stepKind(step) {
  return step.startsWith("tool:") ? `tool:${step.split(":")[1]}` : step.split(":")[0];
}

export class FakeProvider {
  constructor(scenario, emit) {
    this.scenario = scenario;
    this.emit = emit;
    this.queue = [];
    this.session = "";
    this.count = 0;
    this.records = [];
  }

  script(session, steps) {
    this.session = session;
    this.queue = [...steps];
  }

  async listen() {
    this.server = http.createServer((req, res) => {
      let raw = "";
      req.on("data", (chunk) => { raw += chunk; });
      req.on("end", () => this.respond(parseJSON(raw || "{}", {}), res));
    });
    await new Promise((resolveListen) => this.server.listen(0, "127.0.0.1", resolveListen));
    return this.server.address().port;
  }

  respond(body, res) {
    this.count += 1;
    const id = `msg_fake_${this.count}`;
    if (!Array.isArray(body.tools) || body.tools.length === 0) return writeSSE(res, textEvents(id, this.scenario.model, "Scenario title"));
    const step = this.queue.shift() || "text:DONE";
    const text = lastUserText(body);
    const record = {
      type: "request",
      session: this.session,
      n: this.count,
      max_tokens: body.max_tokens ?? null,
      thinking: body.thinking?.type ?? null,
      effort: body.output_config?.effort ?? null,
      markers: Object.keys(this.scenario.markers).filter((name) => text.includes(this.scenario.markers[name])),
      step: stepKind(step),
    };
    this.records.push(record);
    this.emit(record);
    return writeSSE(res, eventsFor(step, id, this.scenario.model, body.max_tokens));
  }

  close() {
    this.server?.close();
  }
}
