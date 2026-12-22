// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply } from "../plugins/buzz-aidevops/plugin.js";

function createCrossRepoHost(reposJson, spawns, kills, beforeSession) {
  return {
    async readFile(path) {
      if (path.endsWith("repos.json")) return JSON.stringify(reposJson);
      throw new Error("ENOENT");
    },
    serveMcp: async () => ({
      url: "http://127.0.0.1:1/mcp",
      headers: {},
      closed: new Promise(() => {}),
    }),
    async spawn(_id, { args, onStdout }) {
      const projectIndex = args.indexOf("--project");
      const project = projectIndex >= 0 ? args[projectIndex + 1] : "";
      spawns.push({ args, project });
      let resolveExit;
      const exited = new Promise((resolve) => {
        resolveExit = resolve;
      });
      const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
      return {
        exited,
        kill: async () => {
          kills.push(project);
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
            await beforeSession?.(project);
            emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${project}` } });
          } else if (msg.method === "session/prompt") {
            emit({
              jsonrpc: "2.0",
              method: "session/update",
              params: {
                sessionId: msg.params.sessionId,
                update: {
                  sessionUpdate: "agent_message_chunk",
                  content: { text: `Handled in ${project || "default"}` },
                },
              },
            });
            emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
          }
        },
      };
    },
  };
}

function createCrossRepoKit(replies) {
  return {
    conversation: async (delivery) => ({
      key: delivery.conversationKey || "conv:1",
      channel: delivery.channel || "",
    }),
    systemPrompt: async () => "system",
    turnPrompt: async () => ({ text: "do work", cursor: "c1", restore() {} }),
    tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} }),
    reply: async (_agent, _conversation, text, options) => {
      replies.push({ text, options });
    },
  };
}

function createCrossRepoHarness(reposJson, beforeSession) {
  let registered = null;
  const spawns = [];
  const kills = [];
  const replies = [];
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: createCrossRepoHost(reposJson, spawns, kills, beforeSession),
    agents: {
      harness: createCrossRepoKit(replies),
      register(def) {
        registered = def;
      },
    },
  });

  async function send({ text = "", channel = "", conversationKey = "conv:1" } = {}) {
    let donePromise;
    await registered.run({
      agent: { key: "agent:main", name: "build-plus-test" },
      config: { member: "build-plus-test", project: "~/Git/aidevops", scope: "thread" },
      event: { content: text },
      channel,
      conversationKey,
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    return donePromise;
  }

  return { spawns, kills, replies, send };
}

test("deterministic repo router enforces buzz_cross_repo opt-in, ambiguity refusal, and channel routing (GH#42097)", async () => {
  const h = createCrossRepoHarness({
    initialized_repos: [
      { path: "/srv/git/aidevops", slug: "org/aidevops", buzz_cross_repo: true },
      { path: "/srv/git/app-a", slug: "org/app-a", buzz_cross_repo: true, buzz_channels: ["ch-app-a"] },
      { path: "/srv/git/readonly", slug: "org/readonly" },
      { path: "/srv/git/org1/shared", slug: "org1/shared", buzz_cross_repo: true },
      { path: "/srv/git/org2/shared", slug: "org2/shared", buzz_cross_repo: true },
    ],
  });

  // 1. Default turn without selector uses agent config.project.
  await h.send({ text: "status check" });
  assert.equal(h.spawns.length, 1);
  assert.equal(h.spawns[0].project, "~/Git/aidevops");

  // 2. Opted-in explicit selector routes to its own ACP process.
  await h.send({ text: "repo:org/app-a fix tests" });
  assert.equal(h.spawns.length, 2);
  assert.equal(h.spawns[1].project, "/srv/git/app-a");
  assert.match(h.replies.at(-1).text, /Handled in \/srv\/git\/app-a/);

  // 3. Non-opted-in repository refuses without spawning ACP.
  await h.send({ text: "repo:org/readonly edit file" });
  assert.equal(h.spawns.length, 2);
  assert.match(h.replies.at(-1).text, /read-only for cross-repo Buzz sessions/);
  assert.match(h.replies.at(-1).text, /aidevops repos buzz-cross-repo/);

  // 4. Ambiguous bare selector asks for owner/repo without spawning ACP.
  await h.send({ text: "repo:shared run lint" });
  assert.equal(h.spawns.length, 2);
  assert.match(h.replies.at(-1).text, /matches multiple registered repositories/);
  assert.match(h.replies.at(-1).text, /org1\/shared/);
  assert.match(h.replies.at(-1).text, /org2\/shared/);

  // 5. Unknown selector refuses cleanly.
  await h.send({ text: "repo:org/missing check" });
  assert.equal(h.spawns.length, 2);
  assert.match(h.replies.at(-1).text, /No registered repository/);

  // 6. Channel mapping routes cleanly without repeating repo: selector.
  await h.send({ text: "check build", channel: "ch-app-a" });
  assert.equal(h.spawns.length, 2, "reuses warm ACP process for app-a");
  assert.match(h.replies.at(-1).text, /Handled in \/srv\/git\/app-a/);
});

test("registry buzz.cross_repo_default applies only to maintained repos and per-repo false always wins (GH#42170)", async () => {
  const h = createCrossRepoHarness({
    buzz: { cross_repo_default: true },
    initialized_repos: [
      { path: "/srv/git/maint-ok", slug: "org/maint-ok", role: "maintainer" },
      { path: "/srv/git/maint-optout", slug: "org/maint-optout", role: "maintainer", buzz_cross_repo: false },
      { path: "/srv/git/contrib-deny", slug: "org/contrib-deny", role: "contributor" },
      { path: "/srv/git/contrib-optin", slug: "org/contrib-optin", role: "contributor", buzz_cross_repo: true },
      { path: "/srv/git/missing-role", slug: "org/missing-role" },
      { path: "/srv/git/agent-src", slug: "org/agent-src", role: "agent-source" },
      { path: "/srv/git/dormant", slug: "org/dormant", role: "maintainer", maintenance: false },
      { path: "/srv/git/local", slug: "org/local", role: "maintainer", local_only: true },
      { path: "/srv/git/contributed", slug: "org/contributed", role: "maintainer", contributed: true },
    ],
  });

  // Maintained repo inherits default=true.
  await h.send({ text: "repo:org/maint-ok status" });
  assert.equal(h.spawns.length, 1);
  assert.equal(h.spawns[0].project, "/srv/git/maint-ok");

  // Explicit buzz_cross_repo: true still opts in a contributor repo.
  await h.send({ text: "repo:org/contrib-optin status" });
  assert.equal(h.spawns.length, 2);
  assert.equal(h.spawns[1].project, "/srv/git/contrib-optin");

  // Every ineligible or explicitly opted-out repo stays fail-closed without spawning ACP.
  for (const denied of [
    "org/maint-optout",
    "org/contrib-deny",
    "org/missing-role",
    "org/agent-src",
    "org/dormant",
    "org/local",
    "org/contributed",
  ]) {
    await h.send({ text: `repo:${denied} status` });
    assert.equal(h.spawns.length, 2, `${denied} must remain refused`);
    assert.match(h.replies.at(-1).text, /read-only for cross-repo Buzz sessions/);
    assert.doesNotMatch(
      h.replies.at(-1).text,
      /buzz-cross-repo default on/,
      `${denied} cannot inherit default on`,
    );
  }

  // Non-boolean buzz.cross_repo_default (e.g. string "true") stays fail-closed,
  // and a no-origin maintained repo suggests its quoted path plus default on.
  const nonBool = createCrossRepoHarness({
    buzz: { cross_repo_default: "true" },
    initialized_repos: [
      { path: "/srv/git/maint-str", slug: "org/maint-str", role: "maintainer" },
      { path: "/srv/git/no-origin", role: "maintainer" },
    ],
  });
  await nonBool.send({ text: "repo:org/maint-str status" });
  assert.equal(nonBool.spawns.length, 0);
  assert.match(nonBool.replies.at(-1).text, /read-only for cross-repo Buzz sessions/);
  assert.match(nonBool.replies.at(-1).text, /buzz-cross-repo default on/);
  await nonBool.send({ text: "repo:no-origin status" });
  assert.equal(nonBool.spawns.length, 0);
  assert.match(nonBool.replies.at(-1).text, /aidevops repos buzz-cross-repo '\/srv\/git\/no-origin' on/);
  assert.match(nonBool.replies.at(-1).text, /buzz-cross-repo default on/);
});

test("bounded per-repo ACP pool evicts least-recently-used idle process above 4 repos (GH#42097)", async () => {
  const repos = [1, 2, 3, 4, 5].map((n) => ({
    path: `/srv/git/repo-${n}`,
    slug: `org/repo-${n}`,
    buzz_cross_repo: true,
  }));
  const h = createCrossRepoHarness({ initialized_repos: repos });

  for (const n of [1, 2, 3, 4]) {
    await h.send({ text: `repo:org/repo-${n} hi`, conversationKey: `conv:${n}` });
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(h.spawns.length, 4);
  assert.equal(h.kills.length, 0);

  // Touch repo-1 so repo-2 becomes least-recently-used.
  await h.send({ text: "repo:org/repo-1 touch", conversationKey: "conv:1" });
  await new Promise((resolve) => setTimeout(resolve, 5));

  // Routing to a 5th repo must evict repo-2 (LRU) before spawning repo-5.
  await h.send({ text: "repo:org/repo-5 start", conversationKey: "conv:5" });
  assert.equal(h.spawns.length, 5);
  assert.deepEqual(h.kills, ["/srv/git/repo-2"]);
});

test("pool eviction skips a sibling that is still cold-starting its session (GH#43458)", async () => {
  const repos = [1, 2, 3, 4, 5].map((n) => ({
    path: `/srv/git/repo-${n}`,
    slug: `org/repo-${n}`,
    buzz_cross_repo: true,
  }));
  let release;
  const held = new Promise((resolve) => {
    release = resolve;
  });
  const h = createCrossRepoHarness({ initialized_repos: repos }, (project) =>
    project === "/srv/git/repo-1" ? held : undefined,
  );

  // repo-1 is least recently used, but its first session/new is still pending.
  const cold = h.send({ text: "repo:org/repo-1 hi", conversationKey: "conv:1" });
  await new Promise((resolve) => setTimeout(resolve, 5));
  for (const n of [2, 3, 4]) {
    await h.send({ text: `repo:org/repo-${n} hi`, conversationKey: `conv:${n}` });
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  await h.send({ text: "repo:org/repo-5 start", conversationKey: "conv:5" });
  assert.deepEqual(h.kills, ["/srv/git/repo-2"]);

  release();
  assert.deepEqual(await cold, { ok: true });
});
