// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { afterEach, describe, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { access, mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";

import { createGptImageTool } from "../gpt-image-tool.mjs";

const PNG_BYTES = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
  "base64",
);
const PNG_BASE64 = PNG_BYTES.toString("base64");
const WEBP_BASE64 = Buffer.from([
  0x52, 0x49, 0x46, 0x46, 0x12, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
  0x56, 0x50, 0x38, 0x4c, 0x05, 0x00, 0x00, 0x00, 0x2f, 0x00, 0x00, 0x00, 0x00, 0x00,
]).toString("base64");
const roots = [];
const schemaNode = { _zod: {}, optional() { return this; }, describe() { return this; } };
const z = {
  array: () => schemaNode,
  enum: () => schemaNode,
  string: () => schemaNode,
};

function git(cwd, args) {
  return execFileSync("git", ["-C", cwd, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
}

async function gitProject() {
  const root = await projectRoot();
  const canonical = join(root, "canonical");
  const linked = join(root, "linked");
  await mkdir(canonical);
  git(canonical, ["init", "--initial-branch=main"]);
  git(canonical, ["config", "user.email", "test@example.invalid"]);
  git(canonical, ["config", "user.name", "Test"]);
  git(canonical, ["config", "commit.gpgsign", "false"]);
  await writeFile(join(canonical, "README.md"), "fixture\n");
  git(canonical, ["add", "README.md"]);
  git(canonical, ["commit", "--no-gpg-sign", "-m", "fixture"]);
  git(canonical, ["worktree", "add", "-b", "feature/image-fixture", linked]);
  return { canonical, linked };
}

async function projectRoot() {
  const root = await realpath(
    await mkdtemp(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "aidevops-gpt-tool-")),
  );
  roots.push(root);
  return root;
}

function oauthSuccess(base64 = PNG_BASE64) {
  const event = `data: ${JSON.stringify({
    type: "response.output_item.done",
    item: { type: "image_generation_call", result: base64 },
  })}\n\n`;
  return new Response(event, { status: 200, headers: { "Content-Type": "text/event-stream" } });
}

function createTool(options) {
  return createGptImageTool((definition) => definition, z, {
    markOAuthAuthFailure: () => {},
    markOAuthRateLimit: () => {},
    markOAuthSuccess: () => {},
    refreshOAuthAccount: async () => null,
    ...options,
  });
}

afterEach(async () => {
  await Promise.all(roots.splice(0).map((root) => rm(root, { recursive: true, force: true })));
});

describe("GPT image OpenCode tool", () => {
  test("uses OAuth by default and writes a generated PNG", async () => {
    const root = await projectRoot();
    let calls = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "oauth-test-token" }),
      fetchImpl: async () => {
        calls += 1;
        return oauthSuccess();
      },
    });
    const output = await tool.execute({ prompt: "draw a test", out: "generated/test.png", quality: "low" });
    assert.equal(calls, 1);
    assert.match(output, /ChatGPT subscription OAuth/);
    assert.match(output, /OAuth router model: gpt-6-sol/);
    assert.match(output, /generated\/test\.png/);
    assert.match(output, /Requested size: auto; native dimensions: 1x1/);
    assert.match(output, /OAuth router model: gpt-6-sol/);
    assert.match(output, /Requested image model: provider-managed; provider-confirmed image model: unknown/);
    assert.doesNotMatch(output, new RegExp(root.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")));
  });

  test("surfaces classified HTTP 200 SSE errors without saving or marking success", async () => {
    const root = await projectRoot();
    let successes = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "test" }),
      markOAuthSuccess: () => { successes += 1; },
      fetchImpl: async () => new Response(`data: ${JSON.stringify({
        type: "response.failed",
        response: { error: { message: "Tool choice 'image_generation' not found in 'tools' parameter" } },
      })}\n\n`),
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "generated/test.png" }),
      { code: "no_compatible_image_model" },
    );
    assert.equal(successes, 0);
    await assert.rejects(access(join(root, "generated/test.png")), { code: "ENOENT" });
  });

  test("routes outputs and references into a validated session-owned linked worktree", async () => {
    const { canonical, linked } = await gitProject();
    await mkdir(join(linked, "refs"));
    await writeFile(join(linked, "refs", "source.png"), PNG_BYTES);
    let ownershipChecks = 0;
    let requestBody;
    const tool = createTool({
      projectRoot: canonical,
      verifyWorktreeOwnership: async ({ root, sessionID }) => {
        ownershipChecks += 1;
        assert.equal(root, linked);
        assert.equal(sessionID, "ses_image_fixture");
      },
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "oauth-test-token" }),
      fetchImpl: async (_url, init) => {
        requestBody = JSON.parse(init.body);
        return oauthSuccess();
      },
    });
    const args = {
      prompt: "edit the reference",
      out: "generated/test.png",
      images: ["refs/source.png"],
      workdir: linked,
    };
    const context = { sessionID: "ses_image_fixture" };
    const first = await tool.execute(args, context);
    const second = await tool.execute(args, context);

    assert.equal(ownershipChecks, 2);
    assert.match(first, /generated\/test\.png in the validated session-owned linked worktree/);
    assert.match(second, /versioned filename/);
    assert.equal(requestBody.input[0].content[1].type, "input_image");
    assert.deepEqual(await readFile(join(linked, "generated", "test.png")), PNG_BYTES);
    assert.deepEqual(await readFile(join(linked, "generated", "test-v2.png")), PNG_BYTES);
    await assert.rejects(access(join(canonical, "generated", "test.png")), /ENOENT/);
    assert.equal(git(canonical, ["status", "--porcelain"]), "");
  });

  test("rejects unsafe, unrelated, and incorrectly owned worktree roots", async () => {
    const first = await gitProject();
    const second = await gitProject();
    const alias = join(first.canonical, "linked-alias");
    await symlink(first.linked, alias, "dir");
    let calls = 0;
    const tool = createTool({
      projectRoot: first.canonical,
      verifyWorktreeOwnership: async ({ sessionID }) => {
        if (sessionID !== "ses_image_fixture") throw new Error("wrong session");
      },
      fetchImpl: async () => {
        calls += 1;
        return oauthSuccess();
      },
    });
    const args = { prompt: "draw", out: "generated/test.png" };
    await assert.rejects(tool.execute({ ...args, workdir: first.linked }, { sessionID: "ses_other" }), /wrong session/);
    await assert.rejects(tool.execute({ ...args, workdir: second.linked }, { sessionID: "ses_image_fixture" }), /unrelated Git repository/);
    await assert.rejects(tool.execute({ ...args, workdir: alias }, { sessionID: "ses_image_fixture" }), /unavailable or unsafe/);
    await assert.rejects(tool.execute({ ...args, workdir: first.linked }, {}), /current OpenCode session identity/);
    await assert.rejects(
      tool.execute({ ...args, out: "../escape.png", workdir: first.linked }, { sessionID: "ses_image_fixture" }),
      /parent traversal/,
    );
    assert.equal(calls, 0);
  });

  test("saves native OAuth output with a size warning but rejects API size mismatches", async () => {
    const root = await projectRoot();
    let requestSize;
    const oauthTool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "oauth-test-token" }),
      fetchImpl: async (_url, init) => {
        requestSize = JSON.parse(init.body).tools[0].size;
        return oauthSuccess(WEBP_BASE64);
      },
    });
    const output = await oauthTool.execute({ prompt: "draw", out: "oauth.webp", format: "webp", size: "1456x1088" });
    assert.equal(requestSize, "1456x1088");
    assert.match(output, /Requested size: 1456x1088; native dimensions: 1x1/);
    assert.match(output, /Warning: OAuth size is best-effort; the provider returned 1x1 rather than 1456x1088/);
    assert.match(output, /Saved native output without resizing/);
    assert.deepEqual(await readFile(join(root, "oauth.webp")), Buffer.from(WEBP_BASE64, "base64"));

    const apiTool = createTool({
      projectRoot: root,
      readSecret: () => "unit-test-credential-value",
      fetchImpl: async () => Response.json({ data: [{ b64_json: PNG_BASE64 }] }),
    });
    await assert.rejects(
      apiTool.execute({ prompt: "draw", out: "api.png", size: "1024x1024", auth: "api", account: "work" }),
      /returned 1x1 PNG for requested 1024x1024; no artifact was written/,
    );
    await assert.rejects(access(join(root, "api.png")), /ENOENT/);
  });

  test("writes a PNG through the explicit OpenRouter route and rejects references", async () => {
    const root = await projectRoot();
    let captured;
    const tool = createTool({
      projectRoot: root,
      readSecret: (name) => {
        assert.equal(name, "OPENROUTER_API_KEY");
        return "unit-test-credential-value";
      },
      fetchImpl: async (url, init) => {
        captured = { url, auth: init.headers.Authorization };
        return Response.json({ data: [{ b64_json: PNG_BASE64 }] });
      },
    });
    const output = await tool.execute({ prompt: "draw", out: "or.png", auth: "openrouter" });
    assert.match(output, /Billing route: OpenRouter API/);
    assert.equal(captured.url, "https://openrouter.ai/api/v1/images");
    assert.deepEqual(await readFile(join(root, "or.png")), Buffer.from(PNG_BASE64, "base64"));
    await assert.rejects(
      tool.execute({ prompt: "draw", out: "or2.png", auth: "openrouter", images: ["or.png"] }),
      /does not support reference images/,
    );
  });

  test("still rejects invalid native OAuth raster data with best-effort sizing", async () => {
    const root = await projectRoot();
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "oauth-test-token" }),
      fetchImpl: async () => oauthSuccess(PNG_BASE64),
    });
    await assert.rejects(
      tool.execute({ prompt: "draw", out: "invalid.webp", format: "webp", size: "1456x1088" }),
      /invalid WebP/,
    );
    await assert.rejects(access(join(root, "invalid.webp")), /ENOENT/);
  });

  test("requests and writes a selected native WebP", async () => {
    const root = await projectRoot();
    let requestBody;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "person@example.test", access: "oauth-test-token" }),
      fetchImpl: async (_url, init) => {
        requestBody = JSON.parse(init.body);
        return oauthSuccess(WEBP_BASE64);
      },
    });
    const output = await tool.execute({ prompt: "draw a test", out: "generated/test.webp", format: "webp" });
    assert.equal(requestBody.tools[0].output_format, "webp");
    assert.match(output, /generated\/test\.webp/);
    assert.doesNotMatch(output, /Warning:/);
  });

  test("explains unaligned dimensions before authentication or network access", async () => {
    const tool = createTool({
      resolveOAuthAccount: async () => assert.fail("must validate size before authentication"),
      fetchImpl: async () => assert.fail("must validate size before generation"),
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "test.webp", format: "webp", size: "1448x1086" }),
      /width and height must be multiples of 16/,
    );
  });

  test("rejects format and extension mismatches before network access", async () => {
    const root = await projectRoot();
    let calls = 0;
    const tool = createTool({
      projectRoot: root,
      fetchImpl: async () => {
        calls += 1;
        return oauthSuccess();
      },
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "generated/test.png", format: "jpeg" }),
      /extension must match jpeg/,
    );
    assert.equal(calls, 0);
  });

  test("rotates once after an unpinned OAuth 429", async () => {
    const root = await projectRoot();
    let calls = 0;
    let rotations = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "first@example.test", access: "first-oauth-token" }),
      rotateOAuthAccount: async () => {
        rotations += 1;
        return { email: "second@example.test", access: "second-oauth-token" };
      },
      fetchImpl: async () => {
        calls += 1;
        return calls === 1
          ? Response.json({ error: { code: "rate_limit_exceeded" } }, { status: 429 })
          : oauthSuccess();
      },
    });
    await tool.execute({ prompt: "draw a test", out: "rotated.png" });
    assert.equal(calls, 2);
    assert.equal(rotations, 1);
  });

  test("never rotates an explicitly pinned OAuth account", async () => {
    const root = await projectRoot();
    let rotations = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async (email) => ({ email, access: "pinned-oauth-token" }),
      rotateOAuthAccount: async () => {
        rotations += 1;
        return null;
      },
      fetchImpl: async () => Response.json({ error: { code: "rate_limit_exceeded" } }, { status: 429 }),
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "pinned.png", account: "person@example.test" }),
      /failed \(429\)/,
    );
    assert.equal(rotations, 0);
  });

  test("refreshes and retries once after an OAuth 401 token_expired", async () => {
    const root = await projectRoot();
    const seenHeaders = [];
    let refreshes = 0;
    let authFailures = 0;
    let rotations = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "first@example.test", access: "stale-oauth-token" }),
      refreshOAuthAccount: async (account) => {
        refreshes += 1;
        assert.equal(account.email, "first@example.test");
        return "fresh-oauth-token";
      },
      markOAuthAuthFailure: () => { authFailures += 1; },
      rotateOAuthAccount: async () => {
        rotations += 1;
        return null;
      },
      fetchImpl: async (_url, init) => {
        seenHeaders.push(init.headers.Authorization);
        return seenHeaders.length === 1
          ? Response.json({ error: { code: "token_expired", message: "Your authentication token has expired." } }, { status: 401 })
          : oauthSuccess();
      },
    });
    await tool.execute({ prompt: "draw a test", out: "refreshed.png" });
    assert.deepEqual(seenHeaders, ["Bearer stale-oauth-token", "Bearer fresh-oauth-token"]);
    assert.equal(refreshes, 1);
    assert.equal(authFailures, 0);
    assert.equal(rotations, 0);
  });

  test("marks auth-error and rotates once when refreshed OAuth token still returns 401", async () => {
    const root = await projectRoot();
    const seenHeaders = [];
    const failedAccounts = [];
    let refreshes = 0;
    let rotations = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "first@example.test", access: "stale-token" }),
      refreshOAuthAccount: async () => {
        refreshes += 1;
        return "refreshed-bad-token";
      },
      markOAuthAuthFailure: (account) => { failedAccounts.push(account.email); },
      rotateOAuthAccount: async (skipEmail) => {
        rotations += 1;
        assert.equal(skipEmail, "first@example.test");
        return { email: "second@example.test", access: "second-oauth-token" };
      },
      fetchImpl: async (_url, init) => {
        seenHeaders.push(init.headers.Authorization);
        return seenHeaders.length <= 2
          ? Response.json({ error: { code: "token_expired" } }, { status: 401 })
          : oauthSuccess();
      },
    });
    await tool.execute({ prompt: "draw a test", out: "rotated-after-401.png" });
    assert.deepEqual(seenHeaders, ["Bearer stale-token", "Bearer refreshed-bad-token", "Bearer second-oauth-token"]);
    assert.equal(refreshes, 1);
    assert.deepEqual(failedAccounts, ["first@example.test"]);
    assert.equal(rotations, 1);
  });

  test("routes a post-refresh 429 through rate-limit handling and rotation", async () => {
    const root = await projectRoot();
    const seenHeaders = [];
    const rateLimited = [];
    let rotations = 0;
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async () => ({ email: "first@example.test", access: "stale-token" }),
      refreshOAuthAccount: async () => "fresh-token",
      markOAuthRateLimit: (auth) => { rateLimited.push(auth.account.email); },
      rotateOAuthAccount: async () => {
        rotations += 1;
        return { email: "second@example.test", access: "second-token" };
      },
      fetchImpl: async (_url, init) => {
        seenHeaders.push(init.headers.Authorization);
        if (seenHeaders.length === 1) return Response.json({ error: { code: "token_expired" } }, { status: 401 });
        if (seenHeaders.length === 2) return Response.json({ error: { code: "usage_limit_reached" } }, { status: 429 });
        return oauthSuccess();
      },
    });
    await tool.execute({ prompt: "draw a test", out: "refresh-then-429.png" });
    assert.deepEqual(seenHeaders, ["Bearer stale-token", "Bearer fresh-token", "Bearer second-token"]);
    assert.deepEqual(rateLimited, ["first@example.test"]);
    assert.equal(rotations, 1);
  });

  test("refreshes a pinned OAuth account on 401 without rotating, and names re-login on failure", async () => {
    const root = await projectRoot();
    let rotations = 0;
    let refreshes = 0;
    const failedAccounts = [];
    const tool = createTool({
      projectRoot: root,
      resolveOAuthAccount: async (email) => ({ email, access: "pinned-stale-token" }),
      refreshOAuthAccount: async () => {
        refreshes += 1;
        return null;
      },
      markOAuthAuthFailure: (account) => { failedAccounts.push(account.email); },
      rotateOAuthAccount: async () => {
        rotations += 1;
        return { email: "other@example.test", access: "other-token" };
      },
      fetchImpl: async () => Response.json({ error: { code: "token_expired", message: "Expired" } }, { status: 401 }),
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "pinned-401.png", account: "person@example.test" }),
      /failed \(401\).*aidevops model-accounts-pool add openai/,
    );
    assert.equal(refreshes, 1);
    assert.equal(rotations, 0);
    assert.deepEqual(failedAccounts, ["person@example.test"]);
  });

  test("uses a named API secret and never retries API failures", async () => {
    const root = await projectRoot();
    let requestedSecret = "";
    let calls = 0;
    const tool = createTool({
      projectRoot: root,
      readSecret: (name) => {
        requestedSecret = name;
        return "unit-test-credential-value";
      },
      fetchImpl: async () => {
        calls += 1;
        return Response.json({ error: { code: "rate_limit_exceeded" } }, { status: 429 });
      },
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "api.png", auth: "api", account: "work" }),
      /api image request failed \(429\)/,
    );
    assert.equal(requestedSecret, "OPENAI_IMAGE_API_KEY_WORK");
    assert.equal(calls, 1);
  });

  test("fails before network access when API account selection is absent", async () => {
    const root = await projectRoot();
    let calls = 0;
    const tool = createTool({
      projectRoot: root,
      env: {},
      fetchImpl: async () => {
        calls += 1;
        return Response.json({});
      },
    });
    await assert.rejects(
      tool.execute({ prompt: "draw a test", out: "api.png", auth: "api" }),
      /explicit account alias/,
    );
    assert.equal(calls, 0);
  });

  test("selects verified API image models and reports requested and provider-confirmed provenance", async () => {
    const root = await projectRoot();
    let requestBody;
    const tool = createTool({
      projectRoot: root,
      readSecret: (_secretName) => "unit-test-credential-value",
      fetchImpl: async (_url, init) => {
        requestBody = JSON.parse(init.body);
        return Response.json({ model: "gpt-image-2.5-sunburst", data: [{ b64_json: PNG_BASE64 }] });
      },
    });
    const output = await tool.execute({
      prompt: "draw a test",
      out: "api-model.png",
      auth: "api",
      account: "work",
      model: "gpt-image-2.5-sunburst",
    });
    assert.equal(requestBody.model, "gpt-image-2.5-sunburst");
    assert.match(output, /Requested image model: gpt-image-2\.5-sunburst/);
    assert.match(output, /provider-confirmed image model: gpt-image-2\.5-sunburst/);
  });

  test("rejects unavailable and OAuth image-model selection before network access", async () => {
    const root = await projectRoot();
    let calls = 0;
    const tool = createTool({
      projectRoot: root,
      fetchImpl: async () => {
        calls += 1;
        return oauthSuccess();
      },
    });
    await assert.rejects(
      tool.execute({ prompt: "draw", out: "unsupported.png", auth: "api", account: "work", model: "future-image" }),
      /Unsupported API image model/,
    );
    await assert.rejects(
      tool.execute({ prompt: "draw", out: "oauth-model.png", model: "gpt-image-2.5-flare" }),
      /requires explicit auth=api/,
    );
    assert.equal(calls, 0);
  });

  test("passes 2.6 complexity and transparent background and rejects unsupported combinations", async () => {
    const root = await projectRoot();
    let calls = 0;
    let requestBody;
    const tool = createTool({
      projectRoot: root,
      readSecret: (_secretName) => "unit-test-credential-value",
      fetchImpl: async (_url, init) => {
        calls += 1;
        requestBody = JSON.parse(init.body);
        return Response.json({ model: "gpt-image-2.6-sunburst", data: [{ b64_json: PNG_BASE64 }] });
      },
    });
    const base = { prompt: "cutout", auth: "api", account: "work", model: "gpt-image-2.6-sunburst" };
    await tool.execute({ ...base, out: "cutout.png", complexity: "high", background: "transparent" });
    assert.equal(calls, 1);
    assert.equal(requestBody.model, "gpt-image-2.6-sunburst");
    assert.equal(requestBody.complexity, "high");
    assert.equal(requestBody.background, "transparent");
    await assert.rejects(
      tool.execute({ ...base, out: "a.jpg", format: "jpeg", background: "transparent" }),
      /requires format png or webp/,
    );
    await assert.rejects(
      tool.execute({ ...base, out: "b.png", model: "gpt-image-2.5-flare", complexity: "high" }),
      /require explicit auth=api with model/,
    );
    await assert.rejects(
      tool.execute({ prompt: "x", out: "c.png", background: "transparent" }),
      /require explicit auth=api with model/,
    );
    await assert.rejects(
      tool.execute({ ...base, out: "d.png", complexity: "extreme" }),
      /Unsupported image complexity/,
    );
    assert.equal(calls, 1);
  });
});
