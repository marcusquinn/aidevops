// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { OpenCodeClient, messageText, toolRunning } from "../scripts/chat-agent-opencode.mjs";
import { generation } from "../scripts/chat-agent-generation.mjs";
import { decision, evidenceStart } from "../scripts/chat-agent-monitor.mjs";
import { idle, planUpgrade, serializedUpgrade, serverIdle } from "../scripts/chat-agent-upgrade.mjs";

async function fixture(t, routes) {
  const calls = [];
  const server = createServer(async (req, res) => {
    let text = "";
    for await (const chunk of req) text += chunk;
    const key = `${req.method} ${req.url}`;
    calls.push({ key, body: text ? JSON.parse(text) : null, auth: req.headers.authorization });
    if (!Object.hasOwn(routes, key)) res.statusCode = 404;
    res.end(JSON.stringify(routes[key]));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const port = server.address().port;
  return { calls, port, url: `http://127.0.0.1:${port}` };
}

test("V2 queues turns and adapts newest-first messages and session-scoped decisions", async (t) => {
  const session = { id: "ses_a" };
  const routes = {
    "GET /api/info": { version: "2.6.7" },
    "POST /api/session": { data: session },
    "GET /api/session/ses_a": { data: session },
    "PATCH /api/session/ses_a": null,
    "POST /api/session/ses_a/agent": null,
    "POST /api/session/ses_a/model": null,
    "POST /api/session/ses_a/prompt": { data: {} },
    "GET /api/session/active": { data: { ses_a: { type: "running" } } },
    "GET /api/session/ses_a/message?limit=30&order=desc": { data: [
      { type: "assistant", content: [{ type: "text", text: "answer" }, { type: "tool", state: { status: "running" } }] },
      { type: "user", text: "turn" },
    ] },
    "POST /api/session/ses_a/interrupt": {},
    "GET /api/permission/request?location%5Bdirectory%5D=%2Fwork": { data: [{ id: "p", sessionID: session.id }] },
    "POST /api/session/ses_a/permission/p/reply": null,
    "GET /api/form?location%5Bdirectory%5D=%2Fwork": { data: [{ id: "q", sessionID: session.id }] },
    "DELETE /api/session/ses_a/form/q": null,
  };
  const { url, calls } = await fixture(t, routes);
  const client = new OpenCodeClient({ url, directory: "/work", password: "fixture" });
  assert.ok(await client.healthy());
  const permission = [{ permission: "question", pattern: "*", action: "deny" }];
  const { id } = await client.createSession({ title: "room", permission });
  assert.deepEqual(await client.getSession(id), session);
  await client.renameSession(id, "new");
  await client.promptAsync(id, { text: "turn", system: "context", agent: "Build+",
    model: { providerID: "test", modelID: "example" }, variant: "high" });
  assert.deepEqual(await client.statuses(), { ses_a: { type: "busy" } });
  const messages = await client.messages(id);
  assert.deepEqual(messages.map(messageText), ["turn", "answer"]);
  assert.deepEqual(messages.map((m) => m.info.role), ["user", "assistant"]);
  assert.ok(toolRunning(messages));
  await client.abort(id);
  const [p] = await client.pendingPermissions();
  await client.replyPermission(p.id, "once", undefined, p.sessionID);
  const [q] = await client.pendingQuestions();
  await client.rejectQuestion(q.id, q.sessionID);
  assert.deepEqual(calls.map((c) => c.key), Object.keys(routes));
  assert.ok(calls.every((c) => c.auth === `Basic ${Buffer.from("opencode:fixture").toString("base64")}`));
  assert.deepEqual(calls[1].body, { title: "room", location: { directory: "/work" },
    permissions: [{ action: "question", resource: "*", effect: "deny" }] });
  assert.deepEqual(calls[3].body, { title: "new" });
  assert.deepEqual(calls[5].body.model, { providerID: "test", id: "example", variant: "high" });
  assert.deepEqual(calls[6].body, { text: "context\n\nturn", delivery: "queue" });
  assert.deepEqual(calls[11].body, { decision: "once" });
  assert.equal(await client.getSession("missing"), null);
  assert.equal(await serverIdle(client), false);
  routes["GET /api/session/active"] = { data: [] };
  assert.equal(await serverIdle(client), false);
  routes["GET /api/session/active"] = { data: {} };
  assert.equal(await serverIdle(client), true);
});

test("role identity ignores release churn and isolates prompt, sandbox and plugin changes", () => {
  const code = { launcher: "helper", modules: "bridge", version: "1.2.3", plugin: "old" };
  const profile = { opencode: { port: 8010, model: "model" } };
  const loaded = generation(code, profile, "v2", "prompt");
  const plan = (change, config, prompt, adapter) =>
    planUpgrade(loaded, loaded, generation({ ...code, ...change }, config || profile, "v2", prompt || "prompt"), adapter);
  const noop = { bridge: false, server: false };
  assert.deepEqual(plan({ version: "1.2.4" }), noop);
  assert.deepEqual(plan({ modules: "new" }), { ...noop, bridge: true });
  assert.deepEqual(plan({}, profile, "changed"), { ...noop, bridge: true });
  assert.deepEqual(plan({}, { ...profile, sandbox: { enabled: true } }), { ...noop, server: true });
  assert.deepEqual(plan({}, { opencode: { port: 8011 } }), { manual: true });
  assert.deepEqual(plan({ plugin: "new" }, profile, "prompt", "pending"), noop);
  assert.deepEqual(plan({ plugin: "new" }, profile, "prompt", "verified"), noop);
  assert.deepEqual(plan({ plugin: "new" }, profile, "prompt", "stale"), { ...noop, server: true });
  assert.deepEqual(plan({ launcher: "new" }), { bridge: true, server: true });
  const nextLaunch = generation(code, profile, "v1", "prompt");
  assert.deepEqual(planUpgrade(loaded, loaded, nextLaunch), { manual: true });
  const prior = { target: code.version, plugin: "old", since: 1 };
  assert.equal(evidenceStart(code, prior), 1);
  assert.ok(evidenceStart({ ...code, plugin: "new" }, prior) > 1);
});

test("maintenance never consumes a turn or queue and does not hand off after failed server health", async (t) => {
  const directory = await mkdtemp(`${process.env.AIDEVOPS_TEMP_DIR || tmpdir()}/chat-roll-`);
  t.after(() => rm(directory, { recursive: true, force: true }));
  const { url } = await fixture(t, { "GET /api/info": { version: "2.6.7" }, "GET /api/session/active": { data: {} } });
  const state = { rooms: { room: { sessionId: "ses_a", deliveredId: 29 } }, turns: { room: {} }, queue: { room: [{}] } };
  const events = [];
  const host = {
    client: new OpenCodeClient({ url }), ready: () => idle(state), current: () => true,
    pause: (value) => events.push(value ? "pause" : "resume"), save: () => events.push("saved"),
    beforeRestart: () => events.push("attempted"), replaceServer: async () => false,
  };
  const both = { server: true, bridge: true };
  const roll = () => serializedUpgrade(directory, host, both);
  assert.equal(await roll(), "deferred:busy");
  delete state.turns.room;
  assert.equal(await roll(), "deferred:busy");
  assert.deepEqual(events, []);
  state.queue.room = [];
  assert.equal(await roll(), "failed:server");
  assert.deepEqual(events, ["pause", "saved", "attempted", "resume"]);
  assert.equal(decision(both, "v2", { key: "v1" }), "pending:stable");
  assert.equal(decision(both, "v2", { key: "v2", attempt: "v2" }), "failed:server");
  const previous = { key: "v2", bridgeAttempt: "v2" };
  assert.equal(decision({ bridge: true }, "v2", previous), "failed:bridge");
  assert.equal(decision({ bridge: false }, "v2", previous), "current");
  host.replaceServer = async () => {
    assert.equal(await roll(), "deferred:other-profile");
    return true;
  };
  assert.equal(await roll(), "replacing:bridge");
  assert.deepEqual(state.rooms.room, { sessionId: "ses_a", deliveredId: 29 });
});

test("V2 terminal events prevent partial text being delivered as a successful answer", async (t) => {
  const { url } = await fixture(t, {
    "GET /api/session/ses_a/message?limit=30&order=desc": { data: [
      { type: "idle", outcome: "interrupted" },
      { type: "idle", outcome: "failed", error: { type: "ProviderError", message: "failed" } },
      { type: "idle", outcome: "succeeded" },
    ] },
  });
  const messages = await new OpenCodeClient({ url }).messages("ses_a");
  assert.deepEqual(messages.map((m) => m.info.error?.name), [undefined, "ProviderError", "interrupted"]);
  assert.deepEqual(messages.map((m) => m.info.role), ["idle", "assistant", "assistant"]);
});

test("explicit V1 uses legacy routes and never silently switches protocols", async (t) => {
  const routes = {
    "GET /global/health": { healthy: true },
    "POST /session": { id: "old" },
    "POST /session/old/prompt_async": null,
    "GET /session/status": {},
    "GET /session/old/message?limit=30": [],
    "POST /session/old/abort": null,
    "POST /permission/p/reply": null,
    "POST /question/q/reject": null,
  };
  const { url, calls } = await fixture(t, routes);
  const client = new OpenCodeClient({ url, runtime: "v1" });
  assert.ok(await client.healthy());
  const { id } = await client.createSession({ title: "old" });
  await client.promptAsync(id, { text: "turn", system: "context" });
  await client.statuses();
  await client.messages(id);
  await client.abort(id);
  await client.replyPermission("p", "once");
  await client.rejectQuestion("q");
  assert.deepEqual(calls.map((c) => c.key), Object.keys(routes));
  assert.equal(calls[2].body.system, "context");
  assert.equal(await new OpenCodeClient({ url }).healthy(), false);
});

test("helper selects managed V2 over PATH, reports matching health and honors V1 pin", async (t) => {
  const { port } = await fixture(t, {
    "GET /api/info": { version: "2.6.7" },
    "GET /global/health": { healthy: true, version: "1.19.6" },
  });
  const home = await mkdtemp(`${process.env.AIDEVOPS_TEMP_DIR || tmpdir()}/chat-agent-`);
  t.after(() => rm(home, { recursive: true, force: true }));
  const config = `${home}/.config/aidevops/chat-agent`;
  const bin = `${home}/.local/bin`;
  await mkdir(config, { recursive: true });
  await mkdir(bin, { recursive: true });
  for (const file of ["chat-agent-helper.sh", "opencode-runtime-profile.py"]) {
    await symlink(fileURLToPath(new URL(`../scripts/${file}`, import.meta.url)), `${home}/${file}`);
  }
  await writeFile(`${home}/shared-constants.sh`, 'source "$TEST_CONSTANTS"\n');
  const stub = (path, output) => writeFile(path, `#!/bin/sh\necho ${output}\n`, { mode: 0o700 });
  await stub(`${home}/secret-helper.sh`, "200");
  await stub(`${home}/opencode2`, "wrong");
  await stub(`${bin}/opencode2`, "managed");
  await stub(`${bin}/opencode`, "2.6.7");
  await writeFile(`${bin}/opencode1`, '#!/bin/sh\nif [ "$1" = --version ]; then echo 1.19.6; else echo legacy; fi\n', { mode: 0o700 });
  const env = { HOME: home, PATH: `${home}:${process.env.PATH}`, AIDEVOPS_OPENCODE_PROFILE: "v2",
    TEST_CONSTANTS: fileURLToPath(new URL("../scripts/shared-constants.sh", import.meta.url)),
    AIDEVOPS_OPENCODE_PROFILE_FILE: fileURLToPath(new URL("../configs/opencode-runtime-profiles.json", import.meta.url)) };
  const run = async (command) => {
    const { stdout, stderr } = await promisify(execFile)("bash", [`${home}/chat-agent-helper.sh`, command, "team"],
      { env, timeout: 10000 });
    return command === "doctor" ? stdout + stderr : stdout;
  };
  for (const [runtime, binary, version] of [[undefined, "managed", "v2.6.7"], ["v1", "legacy", "v1.19.6"]]) {
    await writeFile(`${config}/team.json`, JSON.stringify({ opencode: { workdir: home, port, runtime } }));
    assert.equal((await run("run-server")).trim(), binary);
    assert.ok((await run("status")).includes(`opencode: ${version}`));
    assert.ok((await run("doctor")).includes(`server responding: ${version}`));
    assert.equal((await run("sandbox-profile")).includes("opencode-v2/config"), !runtime);
  }
});
