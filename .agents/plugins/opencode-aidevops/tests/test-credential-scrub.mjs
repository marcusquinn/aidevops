// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Regression tests for the OpenCode plugin credential transcript scrubber.
// ---------------------------------------------------------------------------
// The JS hook must mirror the Python and shell scrubbers' boundary invariant:
// credential prefixes embedded mid-word are not credentials, but credentials
// at start-of-string or after non-identifier boundaries are redacted.
//
//   node --test .agents/plugins/opencode-aidevops/tests/test-credential-scrub.mjs
// ---------------------------------------------------------------------------

import { describe, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHmac } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { createQualityHooks, scrubCredentials } from "../quality-hooks.mjs";
import { DISPLAY_REDACTION_NOTE_PREFIX } from "../quality-hooks-output-scrub.mjs";
import { scrubBackgroundResults } from "../background-result-scrub.mjs";
import { createSecretValueRedactor } from "../registered-value-redaction.mjs";
import { RegisteredValueSources } from "../registered-value-sources.mjs";

const REDACTION_TOKEN = "[redacted-credential]";
const PEM_REDACTION_TOKEN = "[redacted-private-key]";

test("opaque bearer diffs are scrubbed in tool and synthetic background output", () => {
  const value = "fixture-only.part+value/opaque==";
  const text = `<background-result>+ 'Bearer \x1b[31m${value}\x1b[0m'</background-result>`;
  assertScrub(text, `<background-result>+ 'Bearer ${REDACTION_TOKEN}'</background-result>`, 1);
  const human = { type: "text", text };
  const completion = { ...human, synthetic: true, text: `${text} opaque-fixture` };
  const redactor = { redactText: (input) => ({ text: input.replace("opaque-fixture", REDACTION_TOKEN) }) };
  scrubBackgroundResults({ messages: [{ info: { role: "user" }, parts: [human, completion] }] }, redactor);
  assert.ok(!completion.text.includes(value));
  assert.ok(!completion.text.includes("opaque-fixture"));
  assert.equal(human.text, text);
});

function assertScrub(input, expected, expectedCount) {
  const { scrubbed, count } = scrubCredentials(input);
  assert.equal(scrubbed, expected);
  assert.equal(count, expectedCount);
}

/** Hook output must carry the GH#37382 display-filter note; return the content before it. */
function withoutDisplayNote(text) {
  const index = text.indexOf(`\n\n${DISPLAY_REDACTION_NOTE_PREFIX}`);
  assert.ok(index >= 0, "redacted hook output carries the display-filter note");
  return text.slice(0, index);
}

describe("Google API keys (AIza prefix, keyString field)", () => {
  const key = "AI" + "za" + "x".repeat(35);

  test("redacts AIza keys at boundaries but not mid-word", () => {
    assertScrub(`key ${key} end`, `key ${REDACTION_TOKEN} end`, 1);
    assertScrub(`x${key}`, `x${key}`, 0);
  });

  test("redacts gcloud keyString JSON field", () => {
    assertScrub('{"keyString": "plain-value-123"}', `{"keyString":"${REDACTION_TOKEN}"}`, 1);
  });
});

describe("code and prose after sensitive labels (GH#37382)", () => {
  const unchanged = [
    "The secret: keep the originals of anything legally important",
    "Tip - password: keep the originals",
    "if token == expected: return",
    "if (token === expected) return",
    "password != expected",
    "password: str = field(default=None)",
    "secret: Optional[str] = None",
    "token: string;",
    "const namedSecret = registeredNames.has(name) || fallback;",
    "const SECRET_VALUE_REDACTION_TOKEN = REDACTION_TOKEN;",
    "const token = process.env.GITHUB_TOKEN;",
    "const token = await fetchToken();",
    "const getToken = () => cached;",
    "redacted_credential: True,",
    "**Password:** keep the originals",
  ];
  for (const input of unchanged) {
    test(`keeps ${JSON.stringify(input)}`, () => assertScrub(input, input, 0));
  }

  test("literal values under sensitive names remain redacted", () => {
    assertScrub("password: hunter2value", `password: ${REDACTION_TOKEN}`, 1);
    assertScrub("export SECRET=plainword", `export SECRET=${REDACTION_TOKEN}`, 1);
    assertScrub("password=hunter2value # note", `password=${REDACTION_TOKEN} # note`, 1);
    assertScrub("PASSWORD=PROD_PASSWORD_2024", `PASSWORD=${REDACTION_TOKEN}`, 1);
    assertScrub("Password: Hunter2value", `Password: ${REDACTION_TOKEN}`, 1);
    assertScrub("token: abcdefgh expires soon", `token: ${REDACTION_TOKEN} expires soon`, 1);
    assertScrub("secret: abcd efgh ijkl mnop", `secret: ${REDACTION_TOKEN} efgh ijkl mnop`, 1);
  });

  test("unspaced dotenv/shell values and commented labels are never exempt", () => {
    const cases = [
      "PASSWORD=Secret(123)",
      "export API_KEY=ABCD_1234_EFGH;",
      "token=process.env.X",
      "password: hunter # the dev one",
      "password: hunter // for the box",
    ];
    for (const text of cases) {
      const { scrubbed, count } = scrubCredentials(text);
      assert.equal(count, 1, text);
      assert.ok(scrubbed.includes(REDACTION_TOKEN), text);
    }
  });

  test("walrus and hash-arrow assignments redact the literal, not the operator", () => {
    assertScrub('password := "hunter2value"', `password := "${REDACTION_TOKEN}"`, 1);
    assertScrub('{ token => "hunter2value" }', `{ token => "${REDACTION_TOKEN}" }`, 1);
  });

  test("toolExecuteAfter marks display redactions and leaves clean prose alone", async () => {
    const root = mkdtempSync(join(tmpdir(), "aidevops-display-note-"));
    try {
      const redactor = createSecretValueRedactor({ configDir: join(root, "none"), registryDir: join(root, "none"), env: {} });
      const hooks = createQualityHooks({ scriptsDir: root, logsDir: root, secretRedactor: redactor });
      const prose = { output: "The secret: keep the originals of anything legally important\n" };
      await hooks.toolExecuteAfter({ tool: "read", callID: "" }, prose);
      assert.equal(prose.output, "The secret: keep the originals of anything legally important\n");
      const assigned = { output: "API_KEY=abcdefgh" };
      await hooks.toolExecuteAfter({ tool: "bash", callID: "" }, assigned);
      assert.equal(withoutDisplayNote(assigned.output), `API_KEY=${REDACTION_TOKEN}`);
      assert.ok(!assigned.output.slice(assigned.output.indexOf(DISPLAY_REDACTION_NOTE_PREFIX)).includes(REDACTION_TOKEN));
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("Cloudron addon log shapes", () => {
  test("redacts non-http URL userinfo passwords and keeps host", () => {
    assertScrub(
      '"value":"postgres:/' + '/appuser:s3cretPw@postgresql/appdb" mongodb+srv:/' + '/u:p4ss@cluster/db',
      `"value":"postgres://appuser:${REDACTION_TOKEN}@postgresql/appdb" mongodb+srv://u:${REDACTION_TOKEN}@cluster/db`,
      2,
    );
  });

  test("redacts sibling name/value pairs in plain log lines only for secret names", () => {
    assertScrub(
      'env [{"name":"CLOUDRON_POSTGRESQL_PASSWORD","value":"abcdef0123"},{"name":"CLOUDRON_POSTGRESQL_HOST","value":"postgresql"}] done',
      `env [{"name":"CLOUDRON_POSTGRESQL_PASSWORD","value":"${REDACTION_TOKEN}"},{"name":"CLOUDRON_POSTGRESQL_HOST","value":"postgresql"}] done`,
      1,
    );
  });
});

describe("credential transcript scrub boundary", () => {
  test("registered repo identifiers survive bare output and stale digests, not sensitive assignments (GH#36456)", async () => {
    const root = mkdtempSync(join(tmpdir(), "aidevops-repo-identifiers-"));
    const configDir = join(root, ".config", "aidevops");
    const registryDir = join(root, "registry");
    const identifiers = ["example-owner", "examplerepo", "example-owner/examplerepo", "checkout-alias", "12345678"];
    try {
      mkdirSync(configDir, { recursive: true });
      mkdirSync(registryDir);
      writeFileSync(join(configDir, "repos.json"), JSON.stringify({
        initialized_repos: [
          { slug: identifiers[2], path: "/synthetic/checkout-alias/" },
          { path: "/synthetic/dot-path-secret/." },
          { slug: `example-owner/${identifiers[4]}` },
        ],
      }));
      writeFileSync(join(configDir, "credentials.sh"), identifiers.map((value, index) =>
        `export FOO_DB_NAME_${index}="${value}"`).join("\n"));
      const key = Buffer.alloc(32, 1);
      writeFileSync(join(registryDir, "key"), key.toString("hex"));
      writeFileSync(join(registryDir, "digests"), identifiers.map((value) =>
        `${value.length} ${createHmac("sha256", key).update(value).digest("hex")}`).join("\n"));
      const redactor = createSecretValueRedactor({ configDir, registryDir, env: { SYNTHETIC_TOKEN: identifiers[0] } });
      const hooks = createQualityHooks({ scriptsDir: root, logsDir: root, secretRedactor: redactor });
      for (const tool of ["read", "bash"]) {
        for (const value of identifiers) {
          const output = {
            output: `bare ${value} FOO_TOKEN=${value} FOO_SECRET=${value} FOO_PASSWORD=${value}`,
            metadata: { ordinary: value, pair: { name: "FOO_TOKEN", value } },
          };
          await hooks.toolExecuteAfter({ tool, callID: "" }, output);
          assert.equal(withoutDisplayNote(output.output), `bare ${value} FOO_TOKEN=${REDACTION_TOKEN} FOO_SECRET=${REDACTION_TOKEN} FOO_PASSWORD=${REDACTION_TOKEN}`);
          assert.deepEqual(output.metadata, { ordinary: value, pair: { name: "FOO_TOKEN", value: REDACTION_TOKEN } });
          const escaped = { output: String.raw`{\"password\":\"${value}\",\"repo\":\"${value}\"}` };
          await hooks.toolExecuteAfter({ tool, callID: "" }, escaped);
          assert.equal(withoutDisplayNote(escaped.output), String.raw`{\"password\":\"${REDACTION_TOKEN}\",\"repo\":\"${value}\"}`);
          for (const sensitiveValue of [
            String.raw`[\"${value}\"]`,
            String.raw`[\"${value}\",{\"nested\":[\"${value}\",\"bracket ] comma ,\"]}]`,
            String.raw`{\"nested\":[\"${value}\"]}`,
            ...(value === identifiers[4] ? [value] : []),
          ]) {
            const record = { output: String.raw`log {\"credentials\":${sensitiveValue},\"repo\":${sensitiveValue}} done` };
            await hooks.toolExecuteAfter({ tool, callID: "" }, record);
            assert.equal(withoutDisplayNote(record.output), String.raw`log {\"credentials\":\"${REDACTION_TOKEN}\",\"repo\":${sensitiveValue}} done`);
          }
        }
      }
      const helper = new URL("../../../scripts/redaction-digest-registry.py", import.meta.url);
      const writerDir = join(root, "writer-registry");
      const longer = `${identifiers[1]}-synthetic-credential`;
      execFileSync("python3", [fileURLToPath(helper), "register"], {
        input: [...identifiers, longer, "dot-path-secret"].map((value) => `FOO_DB_NAME=${value}\0`).join(""),
        env: { ...process.env, HOME: root, AIDEVOPS_SECRET_REDACTION_DIR: writerDir },
      });
      assert.equal(readFileSync(join(writerDir, "digests"), "utf8").trim().split("\n").length, 2);
      const digestRedactor = createSecretValueRedactor({ configDir, registryDir: writerDir, env: {} });
      assert.equal(digestRedactor.redactText(`${identifiers.join(" ")} ${longer} dot-path-secret`).text,
        `${identifiers.join(" ")} ${REDACTION_TOKEN} ${REDACTION_TOKEN}`);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("escaped container scan caches malformed suffixes without skipping complete values", () => {
    const prefix = String.raw`\"password\":[`.repeat(6000);
    const suffix = String.raw`\"credentials\":{\"nested\":[123]},\"token\":456`;
    const expected = String.raw`\"credentials\":\"${REDACTION_TOKEN}\",\"token\":\"${REDACTION_TOKEN}\"`;
    const start = performance.now();
    assertScrub(prefix + suffix, prefix + expected, 2);
    assert.ok(performance.now() - start < 1000, "84 KB malformed suffix scan exceeded one second");
    assertScrub(
      String.raw`\"password\":[\"credentials\":{\"nested\":[123]}},\"token\":[456]`,
      String.raw`\"password\":[\"credentials\":\"${REDACTION_TOKEN}\"},\"token\":\"${REDACTION_TOKEN}\"`,
      2,
    );
  });

  test("repo identifier cache follows configuration changes and fails closed on invalid config", () => {
    const root = mkdtempSync(join(tmpdir(), "aidevops-repo-identifier-cache-"));
    try {
      const path = join(root, "repos.json");
      const sources = new RegisteredValueSources({ configDir: root, env: { SYNTHETIC_TOKEN: "examplerepo" } });
      assert.deepEqual(sources.plaintextValues(), ["examplerepo"]);
      writeFileSync(path, JSON.stringify({ initialized_repos: [null, {}, { slug: "example-owner/examplerepo" }] }));
      const cached = sources.publicIdentifiers();
      assert.equal(sources.publicIdentifiers(), cached);
      assert.deepEqual(sources.plaintextValues(), []);
      writeFileSync(path, JSON.stringify({ initialized_repos: [{ slug: "another-owner/another-repository" }] }));
      assert.deepEqual(sources.plaintextValues(), ["examplerepo"]);
      for (const invalid of ["{", "null", '{"initialized_repos":{}}', '{"initialized_repos":[{"slug":"bad/slug/extra"}]}']) {
        writeFileSync(path, invalid);
        assert.deepEqual(sources.plaintextValues(), ["examplerepo"]);
      }
      rmSync(path);
      assert.equal(sources.publicIdentifiers().size, 0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("does not redact credential prefix embedded mid-word", () => {
    assertScrub("module task-syntheticfixture", "module task-syntheticfixture", 0);
  });

  test("does not redact embedded prefix with long suffix past token length gate", () => {
    assertScrub(
      "url https://example.invalid/vendor-ghp_syntheticIdentifierSuffix",
      "url https://example.invalid/vendor-ghp_syntheticIdentifierSuffix",
      0,
    );
  });

  test("redacts credential after whitespace boundary", () => {
    assertScrub(`API key sk-${"a".repeat(10)} invalid`, `API key ${REDACTION_TOKEN} invalid`, 1);
  });

  test("redacts credential at start of string", () => {
    assertScrub(`ghp_${"b".repeat(10)}`, REDACTION_TOKEN, 1);
  });

  test("redacts credential after colon boundary", () => {
    assertScrub(`token:glpat-${"c".repeat(10)}`, `token:${REDACTION_TOKEN}`, 1);
  });

  test("redacts credential after equals boundary", () => {
    assertScrub(`token=xoxb-${"d".repeat(10)}`, `token=${REDACTION_TOKEN}`, 1);
  });

  test("redacts credential after parenthesis boundary", () => {
    assertScrub(`(${"xoxp-"}${"e".repeat(10)})`, `(${REDACTION_TOKEN})`, 1);
  });

  test("redacts Google OAuth client secret after equals boundary", () => {
    const secret = `GOCSPX-${"f".repeat(28)}`;
    assertScrub(`client_secret=${secret}`, `client_secret=${REDACTION_TOKEN}`, 1);
  });

  test("redacts unknown-format values assigned to sensitive field names", () => {
    assertScrub(
      "RESEND_API_KEY=synthetic_unknown_format_1234567890",
      `RESEND_API_KEY=${REDACTION_TOKEN}`,
      1,
    );
  });

  test("redacts quoted sensitive fields in colon-delimited output", () => {
    assertScrub(
      '"RECRAFT_API_KEY": "synthetic_unknown_format_1234567890"',
      `"RECRAFT_API_KEY": "${REDACTION_TOKEN}"`,
      1,
    );
  });

  test("redacts exact and camel-case sensitive field names", () => {
    assertScrub("TOKEN=opaque-value", `TOKEN=${REDACTION_TOKEN}`, 1);
    assertScrub("apiKey: opaque-value", `apiKey: ${REDACTION_TOKEN}`, 1);
    assertScrub("clientSecret='opaque-value'", `clientSecret='${REDACTION_TOKEN}'`, 1);
    assertScrub("userPassword=opaque-value", `userPassword=${REDACTION_TOKEN}`, 1);
    assertScrub("SECRET_KEY=opaque-value", `SECRET_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("SSH_PRIVATE_KEY=opaque-value", `SSH_PRIVATE_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("AWS_SECRET_ACCESS_KEY=opaque-value", `AWS_SECRET_ACCESS_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("AWS_ACCESS_KEY_ID=opaque-value", `AWS_ACCESS_KEY_ID=${REDACTION_TOKEN}`, 1);
    assertScrub("AccessKeyId=opaque-value", `AccessKeyId=${REDACTION_TOKEN}`, 1);
    assertScrub("ARTIFACT_SIGNING_KEY=opaque-value", `ARTIFACT_SIGNING_KEY=${REDACTION_TOKEN}`, 1);
  });

  test("preserves delimiters around unquoted sensitive assignments", () => {
    assertScrub(`(RESEND-API-KEY=opaque-value)`, `(RESEND-API-KEY=${REDACTION_TOKEN})`, 1);
    assertScrub(`API_KEY=opaque-value&other=value`, `API_KEY=${REDACTION_TOKEN}&other=value`, 1);
    assertScrub(`TOKEN=opaque-value|other`, `TOKEN=${REDACTION_TOKEN}|other`, 1);
    assertScrub(`PASSWORD=opaque-value>file`, `PASSWORD=${REDACTION_TOKEN}>file`, 1);
    assertScrub(`(API_KEY=not set)`, `(API_KEY=not set)`, 0);
    assertScrub(`API_KEY=(opaque-value)`, `API_KEY=(${REDACTION_TOKEN})`, 1);
  });

  test("redacts quoted and unquoted sensitive names containing spaces", () => {
    assertScrub(`API KEY=opaque-value`, `API KEY=${REDACTION_TOKEN}`, 1);
    assertScrub(`"PRIVATE KEY": opaque-value`, `"PRIVATE KEY": ${REDACTION_TOKEN}`, 1);
  });

  test("preserves empty and explicit placeholder values", () => {
    assertScrub('API_KEY=""', 'API_KEY=""', 0);
    assertScrub("ACCESS_TOKEN=null", "ACCESS_TOKEN=null", 0);
    assertScrub("CLIENT_SECRET=[redacted]", "CLIENT_SECRET=[redacted]", 0);
    assertScrub("CLIENT_SECRET=[REDACTED]", "CLIENT_SECRET=[REDACTED]", 0);
    assertScrub("CLIENT_SECRET=not set", "CLIENT_SECRET=not set", 0);
    assertScrub("CLIENT_SECRET=(not set)", "CLIENT_SECRET=(not set)", 0);
    assertScrub("PRIVATE_KEY=[redacted-private-key]", "PRIVATE_KEY=[redacted-private-key]", 0);
    assertScrub("API_KEY=[redacted]opaque", `API_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("API_KEY=<redacted>opaque", `API_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub('API_KEY=""opaque', `API_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("API_KEY=(not set)opaque", `API_KEY=${REDACTION_TOKEN}`, 1);
    assertScrub("API_KEY=(redacted)opaque", `API_KEY=${REDACTION_TOKEN}`, 1);
  });

  test("does not redact non-sensitive field-name substrings", () => {
    assertScrub("TOKEN_COUNT=3", "TOKEN_COUNT=3", 0);
    assertScrub("PASSWORD_POLICY=strict", "PASSWORD_POLICY=strict", 0);
    assertScrub("MONKEY_TOKENIZER=enabled", "MONKEY_TOKENIZER=enabled", 0);
  });

  test("redacts sibling credential records in structured JSON and NDJSON", () => {
    const record = { key: "SYNTHETIC_API_KEY", value: "opaque-synthetic-value-1234567890", enabled: true };
    assertScrub(JSON.stringify(record), JSON.stringify({ ...record, value: REDACTION_TOKEN }), 1);
    assertScrub(
      `${JSON.stringify(record)}\n${JSON.stringify({ key: "REGION", value: "eu-west" })}`,
      `${JSON.stringify({ ...record, value: REDACTION_TOKEN })}\n${JSON.stringify({ key: "REGION", value: "eu-west" })}`,
      1,
    );
    assertScrub(
      `malformed-before\r\n${JSON.stringify(record)}\r\nmalformed-after`,
      `malformed-before\r\n${JSON.stringify({ ...record, value: REDACTION_TOKEN })}\r\nmalformed-after`,
      1,
    );
  });

  test("toolExecuteAfter redacts sibling credential records without cross-record bleed", async () => {
    const tempDir = mkdtempSync(join(tmpdir(), "aidevops-sibling-credential-scrub-"));
    const output = {
      output: {
        stdout: JSON.stringify([
          { name: "SYNTHETIC_API_KEY", value: "opaque-synthetic-value-1234567890" },
          { variable: "REGION", value: "eu-west" },
          { key: "API_TOKEN", value: "[redacted-credential]" },
        ]),
      },
      metadata: {},
    };

    try {
      const hooks = createQualityHooks({ scriptsDir: tempDir, logsDir: tempDir });
      await hooks.toolExecuteAfter({ tool: "test", callID: "" }, output);
      assert.deepEqual(JSON.parse(output.output.stdout), [
        { name: "SYNTHETIC_API_KEY", value: REDACTION_TOKEN },
        { variable: "REGION", value: "eu-west" },
        { key: "API_TOKEN", value: "[redacted-credential]" },
      ]);
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
  });

  test("scans adversarial 10KB named-field input within the performance budget", () => {
    const input = "A ".repeat(5_000);
    const runsPerBatch = 20;
    const batchAverages = [];
    scrubCredentials(input);
    for (let batch = 0; batch < 5; batch++) {
      const start = process.hrtime.bigint();
      for (let run = 0; run < runsPerBatch; run++) scrubCredentials(input);
      batchAverages.push(Number(process.hrtime.bigint() - start) / runsPerBatch / 1_000_000);
    }
    const fastestAverageMs = Math.min(...batchAverages);
    assert.ok(
      fastestAverageMs < 50,
      `named-field scan fastest batch averaged ${fastestAverageMs.toFixed(3)}ms per 10KB`,
    );
  });

  test("redacts sensitive field names longer than 128 characters", () => {
    const name = `${"A".repeat(129)}_API_KEY`;
    assertScrub(`${name}=opaque-value`, `${name}=${REDACTION_TOKEN}`, 1);
  });

  test("redacts standalone PEM private keys", () => {
    const privateKey = [
      "-----BEGIN OPENSSH PRIVATE KEY-----",
      "synthetic-material",
      "-----END OPENSSH PRIVATE KEY-----",
    ].join("\n");
    assertScrub(privateKey, PEM_REDACTION_TOKEN, 1);
  });

  test("scans unmatched PEM headers within the performance budget", () => {
    const input = "-----BEGIN OPENSSH PRIVATE KEY-----\n".repeat(250);
    const runsPerBatch = 20;
    const batchAverages = [];
    scrubCredentials(input);
    for (let batch = 0; batch < 5; batch++) {
      const start = process.hrtime.bigint();
      for (let run = 0; run < runsPerBatch; run++) scrubCredentials(input);
      batchAverages.push(Number(process.hrtime.bigint() - start) / runsPerBatch / 1_000_000);
    }
    const fastestAverageMs = Math.min(...batchAverages);
    assert.ok(
      fastestAverageMs < 50,
      `PEM scan fastest batch averaged ${fastestAverageMs.toFixed(3)}ms per 10KB`,
    );
  });

  test("does not redact Google OAuth prefix embedded mid-word", () => {
    const embedded = `vendor-GOCSPX-${"g".repeat(28)}`;
    assertScrub(embedded, embedded, 0);
  });

  test("toolExecuteAfter scrubs Google OAuth secrets before returning output", async () => {
    const tempDir = mkdtempSync(join(tmpdir(), "aidevops-google-oauth-scrub-"));
    const secret = `GOCSPX-${"h".repeat(28)}`;
    const output = {
      output: { stdout: `client_secret=${secret}`, exitCode: 0 },
      metadata: {},
    };

    try {
      const hooks = createQualityHooks({ scriptsDir: tempDir, logsDir: tempDir });
      await hooks.toolExecuteAfter({ tool: "grep", callID: "" }, output);
      assert.deepEqual(output.output, {
        stdout: `client_secret=${REDACTION_TOKEN}`,
        exitCode: 0,
      });
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
  });

  test("toolExecuteAfter scrubs named credential values in structured output", async () => {
    const tempDir = mkdtempSync(join(tmpdir(), "aidevops-named-credential-scrub-"));
    const output = {
      output: {
        environment: {
          RESEND_API_KEY: "synthetic_unknown_format_1234567890",
          TOKEN: 1234567890,
          PRIVATE_KEY: { material: "synthetic_unknown_format_1234567890" },
          SECRET_KEY: null,
        },
      },
      metadata: {},
    };

    try {
      const hooks = createQualityHooks({ scriptsDir: tempDir, logsDir: tempDir });
      await hooks.toolExecuteAfter({ tool: "grep", callID: "" }, output);
      assert.deepEqual(output.output, {
        environment: {
          RESEND_API_KEY: REDACTION_TOKEN,
          TOKEN: REDACTION_TOKEN,
          PRIVATE_KEY: REDACTION_TOKEN,
          SECRET_KEY: null,
        },
      });
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
  });

  test("shell env-var references are preserved but literal defaults are redacted", async () => {
    const { scrubCredentials } = await import("../quality-hooks-output-scrub.mjs");
    for (const line of [
      'local api_key="${GOOGLE_API_KEY:-}"',
      "local api_key=${GOOGLE_API_KEY}",
      "API_KEY=$GOOGLE_API_KEY",
    ]) {
      assert.equal(scrubCredentials(line).scrubbed, line);
    }
    const literal = scrubCredentials('local api_key="${GOOGLE_API_KEY:-hunter2value}"');
    assert.ok(!literal.scrubbed.includes("hunter2value"));
    assert.ok(!scrubCredentials('api_key="hunter2value"').scrubbed.includes("hunter2value"));
  });

  test("structured output preserves sensitive placeholders", async () => {
    const tempDir = mkdtempSync(join(tmpdir(), "aidevops-placeholder-scrub-"));
    const output = {
      output: { environment: { RESEND_API_KEY: "[redacted]", API_TOKEN: "" } },
      metadata: {},
    };

    try {
      const hooks = createQualityHooks({ scriptsDir: tempDir, logsDir: tempDir });
      await hooks.toolExecuteAfter({ tool: "grep", callID: "" }, output);
      assert.deepEqual(output.output, {
        environment: { RESEND_API_KEY: "[redacted]", API_TOKEN: "" },
      });
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
  });
});
