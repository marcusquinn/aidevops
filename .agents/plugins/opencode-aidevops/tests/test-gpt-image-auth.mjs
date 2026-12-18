// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { describe, test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";

import {
  attachOAuthReauthHint,
  imageApiSecretName,
  isOAuthImageAuthFailure,
  markOAuthImageAuthFailure,
  normalizeImageAccountAlias,
  readImageApiKey,
  refreshOAuthImageAccount,
  resolveGptImageAuth,
} from "../gpt-image-auth.mjs";

describe("GPT image authentication", () => {
  test("maps explicit API account aliases to isolated secret names", () => {
    assert.equal(normalizeImageAccountAlias("personal_2"), "PERSONAL_2");
    assert.equal(imageApiSecretName("work", {}), "OPENAI_IMAGE_API_KEY_WORK");
    assert.throws(() => normalizeImageAccountAlias("work-main"), /letters, numbers, or underscores/);
    assert.throws(() => imageApiSecretName("", {}), /explicit account alias/);
  });

  test("uses only the requested environment secret without invoking a subprocess", () => {
    let called = false;
    const value = readImageApiKey("OPENAI_IMAGE_API_KEY_WORK", {
      env: { OPENAI_IMAGE_API_KEY_WORK: "unit-test-credential-value" },
      execFile: () => {
        called = true;
        return "";
      },
    });
    assert.equal(value, "unit-test-credential-value");
    assert.equal(called, false);
  });

  test("keeps OAuth selection pinned when an account is requested", async () => {
    let requested;
    const auth = await resolveGptImageAuth({ auth: "oauth", account: "person@example.test" }, {
      resolveOAuthAccount: async (email) => {
        requested = email;
        return { email, access: "oauth-test-token", accountId: "account-test" };
      },
    });
    assert.equal(requested, "person@example.test");
    assert.equal(auth.pinned, true);
    assert.equal(auth.mode, "oauth");
  });

  test("points an empty OAuth pool to the supported account-add flow", async () => {
    await assert.rejects(
      resolveGptImageAuth({ auth: "oauth" }, { resolveOAuthAccount: async () => null }),
      /aidevops model-accounts-pool add openai/,
    );
  });

  test("classifies 401 and auth-marker 403 responses without misclassifying usage limits", () => {
    assert.equal(isOAuthImageAuthFailure({ response: { status: 401 }, error: { code: "token_expired" } }), true);
    assert.equal(isOAuthImageAuthFailure({ response: { status: 403 }, error: { code: "invalid_token" } }), true);
    assert.equal(isOAuthImageAuthFailure({ response: { status: 403 }, error: { code: "usage_limit_reached", message: "token_expired" } }), false);
    assert.equal(isOAuthImageAuthFailure({ response: { status: 429 }, error: { code: "rate_limit_exceeded" } }), false);
  });

  test("refreshes OAuth image auth while preserving pinned status and attaches re-login hint once", async () => {
    const auth = {
      mode: "oauth",
      accessToken: "old-token",
      accountId: "acct-1",
      account: { email: "person@example.test", access: "old-token", accountId: "acct-1" },
      pinned: true,
    };
    const refreshed = await refreshOAuthImageAccount(auth, {
      refreshOAuthAccount: async () => "new-token",
    });
    assert.equal(refreshed.accessToken, "new-token");
    assert.equal(refreshed.accountId, "acct-1");
    assert.equal(refreshed.pinned, true);

    const err = new Error("OpenAI oauth image request failed (401): token_expired.");
    attachOAuthReauthHint(err);
    attachOAuthReauthHint(err);
    assert.equal(err.message.match(/model-accounts-pool add openai/g)?.length, 1);
  });

  test("marks rejected OAuth token as auth-error in pool unless replaced in flight", () => {
    const dir = mkdtempSync(join(tmpdir(), "aidevops-gpt-image-auth-"));
    const poolFile = join(dir, "oauth-pool.json");
    const previousPoolFile = process.env.AIDEVOPS_OAUTH_POOL_FILE;
    process.env.AIDEVOPS_OAUTH_POOL_FILE = poolFile;
    try {
      const writePool = (access) => writeFileSync(poolFile, JSON.stringify({
        openai: [{ email: "person@example.test", access, refresh: "ref-1", expires: Date.now() + 3_600_000, status: "idle", cooldownUntil: null }],
      }));
      writePool("newer-token");
      markOAuthImageAuthFailure({
        mode: "oauth",
        accessToken: "stale-token",
        account: { email: "person@example.test", access: "stale-token" },
      });
      assert.equal(JSON.parse(readFileSync(poolFile, "utf8")).openai[0].status, "idle");

      writePool("stale-token");
      markOAuthImageAuthFailure({
        mode: "oauth",
        accessToken: "stale-token",
        account: { email: "person@example.test", access: "stale-token" },
      });
      const updated = JSON.parse(readFileSync(poolFile, "utf8")).openai[0];
      assert.equal(updated.status, "auth-error");
      assert.ok(updated.cooldownUntil > Date.now());
    } finally {
      if (previousPoolFile === undefined) delete process.env.AIDEVOPS_OAUTH_POOL_FILE;
      else process.env.AIDEVOPS_OAUTH_POOL_FILE = previousPoolFile;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
