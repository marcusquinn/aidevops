// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
//
// TTSR system.transform contract for OpenCode 1 and 2 (GH#32444).
//   node --test .agents/plugins/opencode-aidevops/tests/test-ttsr-system-transform.mjs

import { test, describe } from "node:test";
import assert from "node:assert/strict";

import { CLAUDE_CODE_IDENTITY, createTtsrHooks, isPluginGreetingEnabled } from "../ttsr.mjs";
import { isAcpServer } from "../proxy-lifecycle.mjs";
import { createRootSessionGreetingGate } from "../root-session-greeting-gate.mjs";

function hooks(overrides = {}) {
  return createTtsrHooks({
    agentsDir: "/nonexistent/agents",
    scriptsDir: "/nonexistent/scripts",
    readIfExists: () => null,
    qualityLog: () => {},
    run: () => "",
    intentField: "agent__intent",
    shouldInjectGreeting: async () => true,
    readGreetingCache: () => null,
    ...overrides,
  });
}

function wrapper(name) {
  return `<skill>\n<name>aidevops-${name}</name>\n<description>Run the aidevops ${name} workflow when explicitly requested.</description>\n<location>/skills/aidevops-${name}/SKILL.md</location>\n</skill>`;
}

describe("TTSR system transform", () => {
  test("version-only roots keep execution guidance without a spoken greeting", async () => {
    const system = [];
    await hooks({ versionOnly: true, runtimeVersion: "2.4.6" }).systemTransformHook({ sessionID: "root" }, { system });
    assert.match(system.at(-1), /OpenCode v2\.4\.6/);
    assert.match(system.at(-1), /SAME assistant turn/);
    assert.doesNotMatch(system.at(-1), /Hi!|What would you like/);
    assert.match(system.join("\n"), /workers explicitly dispatched into a pre-created linked worktree/);
  });

  test("detects the ACP subcommand without matching executable or project paths", () => {
    assert.equal(isAcpServer(["bun", "/$bunfs/root/src/index.js", "acp"]), true);
    assert.equal(isAcpServer(["opencode", "/app/index.js", "acp", "--port", "3000"]), true);
    for (const argv of [["opencode", "/app/index.js"], ["bun", "/acp/index.js", "/projects/acp"], ["bun", "acp"], ["opencode", "/app/index.js", "run", "acp"]]) {
      assert.equal(isAcpServer(argv), false);
    }
  });

  test("skips only the ACP greeting, logging once per session and preserving explicit overrides", async () => {
    for (const acp of [false, true]) {
      for (const override of [undefined, "0", "1"]) {
        const env = override === undefined ? {} : { AIDEVOPS_PLUGIN_SESSION_GREETING: override };
        const logs = [];
        const shouldInjectGreeting = createRootSessionGreetingGate({
          getSession: async (sessionID) => ({ parentID: sessionID === "child" ? "root" : undefined }),
          isAcpServer: () => acp,
          env,
          log: (level, message) => logs.push([level, message]),
        });
        const { systemTransformHook } = hooks({
          shouldInjectGreeting,
          greetingEnabled: () => isPluginGreetingEnabled(env),
        });
        for (let request = 0; request < 2; request++) {
          const system = ["Agent prompt."];
          await systemTransformHook({ sessionID: "root", model: { providerID: "openai" } }, { system });
          assert.equal(system.some((text) => text.includes("Session-start greeting order")),
            override !== "0" && (!acp || override === "1"));
          assert.ok(system.some((text) => text.startsWith("## Intent Tracing")));
          assert.ok(system.some((text) => text.startsWith("## aidevops Quality Rules")));
        }
        assert.deepEqual(logs, acp && override === undefined
          ? [["INFO", "Session greeting skipped for root: acp-server"]] : []);
        assert.equal(await shouldInjectGreeting({ sessionID: "child" }), false, "override never enables child greetings");
      }
    }
    const headless = createRootSessionGreetingGate({
      isHeadless: () => true,
      isAcpServer: () => true,
      env: { AIDEVOPS_PLUGIN_SESSION_GREETING: "1" },
    });
    assert.equal(await headless({ sessionID: "root" }), false, "override never enables headless greetings");
  });

  test("mutates the runtime-owned system array in place (OpenCode 1 ignores reassignment)", async () => {
    const { systemTransformHook } = hooks({ greetingEnabled: () => false });
    const catalogue = `Agent prompt.\n<available_skills>\n${["seo", "review", "release"].map(wrapper).join("\n")}\n</available_skills>`;
    const system = [catalogue];
    const output = { system };

    await systemTransformHook({ sessionID: "ses_1", model: { providerID: "openai" } }, output);

    assert.equal(output.system, system, "the original array reference must carry the result");
    assert.ok(!system[0].includes("<location>"), "catalogue compaction must reach the runtime array");
    assert.match(system[0], /aidevops-seo/);
    assert.ok(system.some((text) => text.startsWith("## Intent Tracing (observability)")));
    assert.ok(system.some((text) => text.startsWith("## aidevops Quality Rules (enforced)")));
  });

  test("keeps the exact Anthropic identity shape for both runtimes and none for other providers", async () => {
    const { systemTransformHook } = hooks({ greetingEnabled: () => false });
    const system = ["Agent prompt."];

    await systemTransformHook({ sessionID: "ses_1", model: { providerID: "anthropic" } }, { system });

    assert.equal(system[0], CLAUDE_CODE_IDENTITY, "identity must be its own first block");
    assert.equal(system[1], `${CLAUDE_CODE_IDENTITY}\n\nAgent prompt.`);

    const openai = ["Agent prompt."];
    await systemTransformHook({ sessionID: "ses_1", model: { providerID: "openai" } }, { system: openai });
    assert.equal(openai[0], "Agent prompt.");
    assert.ok(!openai.some((text) => text.includes(CLAUDE_CODE_IDENTITY)));
  });

  test("enables the plugin greeting by default and appends it after durable guidance", async () => {
    // Both runtimes default on (GH#32592); the env override still wins.
    assert.equal(isPluginGreetingEnabled({}), true);
    assert.equal(isPluginGreetingEnabled({ AIDEVOPS_PLUGIN_SESSION_GREETING: "1" }, false), true);
    assert.equal(isPluginGreetingEnabled({}, false), false);
    assert.equal(isPluginGreetingEnabled({ AIDEVOPS_PLUGIN_SESSION_GREETING: "0" }), false);

    const off = ["Agent prompt."];
    await hooks({ greetingEnabled: () => false }).systemTransformHook(
      { sessionID: "ses_1", model: { providerID: "anthropic" } },
      { system: off },
    );
    assert.ok(!off.some((text) => text.includes("Session-start greeting order")));

    for (const providerID of ["anthropic", "openai"]) {
      const on = ["Agent prompt."];
      await hooks({ greetingEnabled: () => true }).systemTransformHook(
        { sessionID: "ses_2", model: { providerID } },
        { system: on },
      );
      assert.ok(on.at(-2).startsWith("## aidevops Quality Rules") || on.at(-2).startsWith("## Intent Tracing"));
      assert.match(on.at(-1), /^## Session-start greeting order/);
    }
  });

  test("replaces the delimited AGENTS.md greeting fallback only while the plugin greeting is on", async () => {
    const fallback = [
      "Instructions from: /cfg/AGENTS.md",
      "Add the framework guide.",
      "",
      "<!-- aidevops:greeting-fallback:start -->",
      "## aidevops Framework Status",
      "Read VERSION first, then greet.",
      "<!-- aidevops:greeting-fallback:end -->",
      "",
      "## Pre-Edit Git Check",
    ].join("\n");
    const joined = `Agent prompt.\n${fallback}\nInstructions from: /repo/AGENTS.md\nRepo guide.`;

    const root = [joined];
    await hooks({ greetingEnabled: () => true }).systemTransformHook(
      { sessionID: "root", model: { providerID: "anthropic" } },
      { system: root },
    );
    assert.ok(!root.some((text) => text.includes("aidevops:greeting-fallback")));
    assert.ok(!root.some((text) => text.includes("Read VERSION first")));
    assert.match(root[1], /Add the framework guide\.\n\n## Pre-Edit Git Check\nInstructions from: \/repo\/AGENTS\.md/);
    assert.match(root.at(-1), /^## Session-start greeting order/);

    // Child/headless sessions get neither the fallback nor the plugin block.
    const child = [joined];
    await hooks({ greetingEnabled: () => true, shouldInjectGreeting: async () => false }).systemTransformHook(
      { sessionID: "child", model: { providerID: "openai" } },
      { system: child },
    );
    assert.ok(!child.some((text) => text.includes("Read VERSION first") || text.includes("Session-start greeting order")));

    // Disabled plugin greeting: the fallback remains the only greeting source.
    const off = [joined];
    await hooks({ greetingEnabled: () => false }).systemTransformHook(
      { sessionID: "root", model: { providerID: "openai" } },
      { system: off },
    );
    assert.equal(off[0], joined);
  });

  test("pins the greeting per session so a mid-session deploy keeps the cached prefix (GH#32744)", async () => {
    let version = "3.37.11";
    const { systemTransformHook } = hooks({
      greetingEnabled: () => true,
      readIfExists: (path) => (path.endsWith("VERSION") ? `${version}\n` : null),
    });
    const greetingFor = async (sessionID) => {
      const system = ["Agent prompt."];
      await systemTransformHook({ sessionID, model: { providerID: "anthropic" } }, { system });
      return system.at(-1);
    };

    const first = await greetingFor("ses_long");
    assert.match(first, /aidevops v3\.37\.11/);
    version = "3.37.12";
    assert.equal(await greetingFor("ses_long"), first, "an open session must replay identical bytes");
    assert.match(await greetingFor("ses_new"), /aidevops v3\.37\.12/, "new sessions resolve the deployed version");
  });
});
