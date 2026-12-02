// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

/**
 * Scripted-provider runtime scenarios for OpenCode plugin verification (GH#41012).
 *
 * Starts a fake Anthropic Messages API whose tooled responses follow a trusted
 * scenario file, runs a real `opencode serve` that loads exactly one aidevops
 * plugin (a worktree head or the deployed baseline) in isolated XDG dirs, drives
 * sessions over HTTP, and writes a content-free JSONL report. Entry point:
 * plugin-provider-scenario-helper.sh (run with --help).
 *
 * Steps: "length" (thinking only, stop_reason max_tokens), "text:<s>" (end_turn),
 * "overloaded" (streamed overloaded_error), "tool:<name>:<json input>" (tool_use).
 * Untooled requests (title generation) always get a fixed short text.
 */

import { spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

import { FakeProvider } from "./plugin-provider-fake-anthropic.mjs";

const SELF_CHECK_SCENARIO = join(dirname(fileURLToPath(import.meta.url)), "plugin-provider-scenarios", "gh41002-length-continue.json");
const PROVIDER_ID = "fakeanthropic";
const START_TIMEOUT_MS = 60_000;
// Plugin-initiated prompts can arrive several seconds after the session goes
// idle (GH#41002's continuation lands ~7 s after the stop); override per session.
const QUIET_MS = 10_000;
const SESSION_TIMEOUT_MS = 60_000;
const STEP_PATTERN = /^(length|overloaded|text:.+|tool:[A-Za-z0-9_-]+:.*)$/;
const ENV_DROP_PREFIXES = ["WORKER_", "DISPATCH_", "AIDEVOPS_FULL_LOOP_", "AIDEVOPS_ATTEMPT_", "AIDEVOPS_SESSION_", "AIDEVOPS_OPENCODE_SESSION_", "OPENCODE_"];
const ENV_DROP_KEYS = ["FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "GITHUB_ACTIONS", "AIDEVOPS_SESSION_ORIGIN", "AIDEVOPS_WORKER_ID"];
const USAGE = `Usage: plugin-provider-scenario-helper.sh (--worktree <path> | --baseline) (--scenario <file.json> | --self-check) [--out <new-dir>]

Runs a real \`opencode serve\` with only the selected aidevops plugin against a fake
Anthropic provider scripted by the scenario. Prints and saves report.jsonl:
per-request max_tokens, thinking type, effort, matched marker names and served
step kind; per-session message roles, finish reasons and part counts; one
record per expectation. No prompt or response text is reported except scripted
text steps. Exit 0 when every expectation passes, 1 on failure, 2 on usage.
--self-check runs the GH#41002 scenario (reasoning-exhausted auto-continue).
OpenCode reuses the user package cache for the @ai-sdk/anthropic provider.`;

class HarnessError extends Error {}

const sleep = (milliseconds) => new Promise((resolveSleep) => setTimeout(resolveSleep, milliseconds));

function usageError(message) {
  process.stderr.write(`plugin-provider-scenario-helper.sh: ${message}\n\n${USAGE}\n`);
  process.exit(2);
}

function parseJSON(text, fallback) {
  try {
    return JSON.parse(text);
  } catch {
    return fallback;
  }
}

function validateSession(session, index) {
  if (!session || typeof session.name !== "string" || !session.name) usageError(`session ${index} needs a name`);
  if (!Array.isArray(session.steps) || !session.steps.every((step) => STEP_PATTERN.test(String(step)))) {
    usageError(`session ${session.name}: steps must be length, overloaded, text:<s> or tool:<name>:<json>`);
  }
}

function loadScenario(path) {
  if (!existsSync(path)) usageError(`scenario file not found: ${path}`);
  const scenario = parseJSON(readFileSync(path, "utf8"), null);
  if (!scenario || !Array.isArray(scenario.sessions) || scenario.sessions.length === 0) usageError("scenario needs a non-empty sessions array");
  scenario.sessions.forEach(validateSession);
  return { model: "claude-fable-5-2", agent: "build", markers: {}, env: {}, limits: { context: 1_000_000, output: 128_000 }, ...scenario };
}

function parseCli(argv) {
  const { values } = parseArgs({
    args: argv,
    options: {
      worktree: { type: "string" },
      baseline: { type: "boolean" },
      scenario: { type: "string" },
      "self-check": { type: "boolean" },
      out: { type: "string" },
      help: { type: "boolean", short: "h" },
    },
  });
  if (values.help) {
    process.stdout.write(`${USAGE}\n`);
    process.exit(0);
  }
  if (Boolean(values.worktree) === Boolean(values.baseline)) usageError("choose exactly one of --worktree <path> or --baseline");
  const scenarioPath = values["self-check"] ? SELF_CHECK_SCENARIO : values.scenario;
  if (!scenarioPath) usageError("--scenario <file.json> or --self-check is required");
  const plugin = values.baseline
    ? join(homedir(), ".aidevops/agents/plugins/opencode-aidevops/index.mjs")
    : join(resolve(values.worktree), ".agents/plugins/opencode-aidevops/index.mjs");
  if (!existsSync(plugin)) usageError(`plugin entry not found: ${plugin}`);
  return { plugin, mode: values.baseline ? "baseline" : "head", scenario: loadScenario(scenarioPath), out: values.out };
}

// ---- isolated OpenCode runtime ----

function writeRuntimeConfig(root, options, port) {
  const { scenario } = options;
  const configDir = join(root, "cfg/opencode");
  mkdirSync(configDir, { recursive: true });
  mkdirSync(join(root, "project"));
  const model = { name: "Scripted model", reasoning: true, tool_call: true, attachment: false, temperature: true, limit: scenario.limits };
  writeFileSync(join(configDir, "opencode.json"), JSON.stringify({
    $schema: "https://opencode.ai/config.json",
    plugin: [pathToFileURL(options.plugin).href],
    enabled_providers: [PROVIDER_ID],
    model: `${PROVIDER_ID}/${scenario.model}`,
    small_model: `${PROVIDER_ID}/${scenario.model}`,
    autoupdate: false,
    share: "disabled",
    provider: {
      [PROVIDER_ID]: {
        npm: "@ai-sdk/anthropic",
        name: "Scripted Anthropic",
        options: { baseURL: `http://127.0.0.1:${port}/v1`, apiKey: "scripted-provider-placeholder" },
        models: { [scenario.model]: model },
      },
    },
  }, null, 2));
}

function serverEnv(root, scenario) {
  const env = { ...process.env };
  for (const key of Object.keys(env)) {
    if (ENV_DROP_PREFIXES.some((prefix) => key.startsWith(prefix)) || ENV_DROP_KEYS.includes(key)) delete env[key];
  }
  return {
    ...env,
    XDG_CONFIG_HOME: join(root, "cfg"),
    XDG_DATA_HOME: join(root, "data"),
    XDG_STATE_HOME: join(root, "state"),
    OPENCODE_DISABLE_PROJECT_CONFIG: "1",
    OPENCODE_DISABLE_AUTOUPDATE: "1",
    AIDEVOPS_OAUTH_POOL_FILE: join(root, "oauth-pool.json"),
    OPENCODE_DB_ACTIVITY_DIR: join(root, "activity"),
    AIDEVOPS_SESSION_BUS_DIR: join(root, "session-bus"),
    AIDEVOPS_WORK_DIR: join(root, "work"),
    ...Object.fromEntries(Object.entries(scenario.env).map(([key, value]) => [key, String(value)])),
  };
}

function killGroup(child) {
  if (!child?.pid) return;
  try {
    process.kill(-child.pid, "SIGKILL");
  } catch {
    // The group already exited.
  }
}

function startServe(root, env) {
  // detached: own process group, so cleanup reaches plugin and MCP descendants.
  const child = spawn("opencode", ["serve", "--hostname", "127.0.0.1", "--port", "0"], {
    cwd: join(root, "project"), env, stdio: ["ignore", "pipe", "pipe"], detached: true,
  });
  return new Promise((resolveStart, rejectStart) => {
    let output = "";
    const timer = setTimeout(() => rejectStart(new HarnessError("opencode serve did not start within 60 s")), START_TIMEOUT_MS);
    const onData = (chunk) => {
      output = (output + chunk).slice(-4_096);
      const match = /listening on (http:\/\/\S+)/.exec(output);
      if (!match) return;
      clearTimeout(timer);
      resolveStart({ child, base: match[1].replace(/\/$/, "") });
    };
    child.stdout.on("data", onData);
    child.stderr.on("data", onData);
    child.on("error", () => rejectStart(new HarnessError("opencode executable unavailable")));
    child.on("exit", (code) => rejectStart(new HarnessError(`opencode serve exited early (code ${code})`)));
  });
}

class ServeClient {
  constructor(base, project, scenario) {
    this.base = base;
    this.project = project;
    this.scenario = scenario;
  }

  async call(method, path, body) {
    const separator = path.includes("?") ? "&" : "?";
    const response = await fetch(`${this.base}${path}${separator}directory=${encodeURIComponent(this.project)}`, {
      method,
      headers: { "content-type": "application/json" },
      body: body ? JSON.stringify(body) : undefined,
    });
    const text = await response.text();
    if (!response.ok) throw new HarnessError(`${method} ${path.split("?")[0]} returned HTTP ${response.status}`);
    return text ? JSON.parse(text) : null;
  }

  prompt(sessionID, text) {
    const body = { parts: [{ type: "text", text }], model: { providerID: PROVIDER_ID, modelID: this.scenario.model }, agent: this.scenario.agent };
    if (this.scenario.variant) body.variant = this.scenario.variant;
    return this.call("POST", `/session/${sessionID}/prompt_async`, body);
  }

  async isIdle(sessionID) {
    const status = await this.call("GET", "/session/status");
    return !status?.[sessionID] || status[sessionID].type === "idle";
  }
}

async function waitFor(predicate, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return true;
    await sleep(50);
  }
  return false;
}

// Idle with no new provider request for QUIET_MS, so delayed plugin prompts land first.
async function waitQuiet(api, provider, sessionID, quietMs) {
  let seen = provider.records.length;
  let since = Date.now();
  return waitFor(async () => {
    if (provider.records.length !== seen || !await api.isIdle(sessionID)) {
      seen = provider.records.length;
      since = Date.now();
    }
    return Date.now() - since >= quietMs;
  }, SESSION_TIMEOUT_MS);
}

function summarizeMessage(message, scriptedTexts) {
  const parts = message.parts || [];
  const texts = parts.filter((part) => part.type === "text");
  const scripted = texts.map((part) => String(part.text)).find((text) => scriptedTexts.has(text));
  return {
    role: message.info?.role,
    finish: message.info?.finish ?? null,
    text_parts: texts.length,
    synthetic_parts: texts.filter((part) => part.synthetic === true).length,
    tool_parts: parts.filter((part) => part.type === "tool").length,
    ...(scripted ? { scripted_text: scripted } : {}),
  };
}

function checkExpectations(spec, requests, messages) {
  const expect = spec.expect || {};
  const lastScripted = messages.filter((message) => message.role === "assistant").at(-1)?.scripted_text ?? null;
  const checks = [];
  if (expect.requests !== undefined) checks.push(["requests", expect.requests, requests.length]);
  if (expect.max_tokens !== undefined) checks.push(["max_tokens", expect.max_tokens, requests[0]?.max_tokens ?? null]);
  if (expect.last_text !== undefined) checks.push(["last_text", expect.last_text, lastScripted]);
  for (const [name, count] of Object.entries(expect.markers || {})) {
    checks.push([`markers.${name}`, count, requests.filter((request) => request.markers.includes(name)).length]);
  }
  return checks.map(([check, expected, observed]) => ({ type: "expectation", session: spec.name, check, expected, observed, pass: expected === observed }));
}

async function runSession({ api, provider, emit }, spec) {
  provider.script(spec.name, spec.steps);
  const start = provider.records.length;
  const session = await api.call("POST", "/session", {});
  await api.prompt(session.id, spec.prompt || `Scripted scenario ${spec.name}.`);
  for (const followup of spec.followups || []) {
    await waitFor(() => provider.records.length > start, SESSION_TIMEOUT_MS);
    await sleep(followup.after_first_request_ms ?? 500);
    await api.prompt(session.id, followup.text);
  }
  await waitFor(() => provider.records.length > start, SESSION_TIMEOUT_MS);
  await waitQuiet(api, provider, session.id, spec.quiet_ms ?? QUIET_MS);
  const scriptedTexts = new Set(spec.steps.filter((step) => step.startsWith("text:")).map((step) => step.slice("text:".length)));
  const messages = (await api.call("GET", `/session/${session.id}/message`)).map((message) => summarizeMessage(message, scriptedTexts));
  emit({ type: "session", session: spec.name, messages });
  const results = checkExpectations(spec, provider.records.slice(start), messages);
  results.forEach(emit);
  return results.filter((result) => !result.pass).length;
}

// ---- report and lifecycle ----

function makeRoot(out) {
  if (out) {
    const root = resolve(out);
    mkdirSync(root, { mode: 0o700 }); // Never reuse a caller-owned directory.
    return root;
  }
  const parent = process.env.AIDEVOPS_TEMP_DIR || join(homedir(), ".aidevops/.agent-workspace/tmp");
  mkdirSync(parent, { recursive: true });
  return mkdtempSync(join(parent, "plugin-provider-scenario-"));
}

function pruneRoot(root) {
  for (const entry of readdirSync(root)) {
    if (entry !== "report.jsonl") rmSync(join(root, entry), { recursive: true, force: true });
  }
}

async function main() {
  const options = parseCli(process.argv.slice(2));
  const root = makeRoot(options.out);
  const emit = (record) => {
    const line = JSON.stringify(record);
    appendFileSync(join(root, "report.jsonl"), `${line}\n`);
    process.stdout.write(`${line}\n`);
  };
  const provider = new FakeProvider(options.scenario, emit);
  let serve = null;
  const cleanup = () => {
    killGroup(serve?.child);
    provider.close();
  };
  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.once(signal, () => {
      cleanup();
      pruneRoot(root);
      process.exit(130);
    });
  }
  let failures = 1;
  let status = "failed";
  try {
    const port = await provider.listen();
    emit({ type: "harness", mode: options.mode, plugin_count: 1, report: join(root, "report.jsonl") });
    writeRuntimeConfig(root, options, port);
    serve = await startServe(root, serverEnv(root, options.scenario));
    const context = { api: new ServeClient(serve.base, join(root, "project"), options.scenario), provider, emit };
    failures = 0;
    for (const spec of options.scenario.sessions) failures += await runSession(context, spec);
    status = failures === 0 ? "complete" : "expectations_failed";
  } catch (error) {
    failures = Math.max(failures, 1);
    emit({ type: "harness", status: "error", reason: error instanceof HarnessError ? error.message : error?.name || "Error" });
  } finally {
    cleanup();
    pruneRoot(root);
  }
  emit({ type: "harness", status, failures });
  process.exit(failures === 0 ? 0 : 1);
}

await main();
