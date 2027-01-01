// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Offline checks: no Blood Browser install, Docker or network required.
// Run: node --test .agents/scripts/tests/test-blood-browser-helper.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  assertHardened, buildPageRequest, checkJit, dockerRunArgs, image, launchConfig, parseUtility, safeOutputPath,
} from "../blood-browser-helper.mjs";

const helper = fileURLToPath(new URL("../blood-browser-helper.mjs", import.meta.url));
const base = mkdtempSync(join(process.env.AIDEVOPS_TEMP_DIR || tmpdir(), "blood-browser-test-"));
const cwd = join(base, "work");
const tempDir = join(base, "temp");
const outside = join(base, "outside");
for (const dir of [cwd, tempDir, outside]) mkdirSync(dir);
const context = { cwd, tempDir, env: {}, platform: "linux-x64" };
const build = (command, args) => buildPageRequest(command, args, context);
after(() => rmSync(base, { recursive: true, force: true }));

test("page jobs pin origin, block private networks and keep actions ordered", () => {
  const { args } = build("extract", ["https://example.com/a?q=1", "--fill", "#q", "tea", "--click", "button",
    "--wait-for", "#done", "--spec", '{"row":"#result"}']);
  assert.deepEqual(args.slice(0, 2), ["extract", "https://example.com/a?q=1"]);
  assert.equal(args[args.indexOf("--actions") + 1], JSON.stringify([{ fill: "#q", value: "tea" }, { click: "button" }, { wait_for: "#done" }]));
  assert.equal(args[args.indexOf("--allow-origin") + 1], "https://example.com");
  assert.ok(args.includes("--block-private-networks"));
  assert.throws(() => build("extract", ["https://example.com"]), /--spec/);
  const clear = build("text", ["https://example.com", "--fill", "#q", ""]).args;
  assert.deepEqual(JSON.parse(clear[clear.indexOf("--actions") + 1]), [{ fill: "#q", value: "" }]);
  assert.throws(() => build("text", ["https://example.com", "--fill", "", ""]), /CSS selector/);
});

test("extraction tuning flags are validated and forwarded", () => {
  const { args } = build("markdown", ["https://example.com", "--wait-until", "networkidle2", "--settle-ms", "800",
    "--delay-ms", "50", "--main-only", "--prefer-markdown", "--no-js", "--viewport", "800x600",
    "--block", "image,font", "--block", "media", "--block", "image", "--json", "--timings"]);
  for (const part of ["--main-only", "--prefer-markdown", "--no-javascript", "--json", "--timings"]) assert.ok(args.includes(part), part);
  assert.equal(args[args.indexOf("--block") + 1], "image,font,media");
  assert.equal(args[args.indexOf("--settle-ms") + 1], "800");
  assert.throws(() => build("markdown", ["https://example.com", "--block", "video"]), /--block/);
  assert.throws(() => build("markdown", ["https://example.com", "--wait-until", "never"]), /--wait-until/);
  assert.throws(() => build("markdown", ["https://example.com", "--settle-ms", "99999"]), /--settle-ms/);
  assert.throws(() => build("markdown", ["https://example.com", "--viewport", "1x1"]), /--viewport/);
  assert.throws(() => build("text", ["https://example.com", "--prefer-markdown"]), /Unsupported option/);
  assert.throws(() => build("text", ["https://example.com", "--main-only", "--main-only"]), /only appear once/);
});

test("metadata, tables and render map to single-visit upstream commands", () => {
  assert.deepEqual(build("metadata", ["https://example.com"]).args.slice(0, 2), ["metadata", "https://example.com/"]);
  const tables = build("tables", ["https://example.com", "--format", "csv"]).args;
  assert.equal(tables[tables.indexOf("--format") + 1], "csv");
  assert.throws(() => build("tables", ["https://example.com", "--format", "xml"]), /tables --format/);
  const render = build("render", ["https://example.com", "--outputs", "markdown,text,markdown"]).args;
  assert.equal(render[render.indexOf("--outputs") + 1], "markdown,text");
  assert.throws(() => build("render", ["https://example.com"]), /--outputs/);
  assert.throws(() => build("render", ["https://example.com", "--outputs", "screenshot"]), /--outputs/);
});

test("batches are bounded, ordered and never mix loopback with public targets", () => {
  const urls = ["https://a.example", "https://b.example", "https://c.example"];
  const request = build("text", [...urls, "-j", "4"]);
  assert.equal(request.args[request.args.indexOf("-j") + 1], "3");
  const origins = request.args.flatMap((value, index, all) => (all[index - 1] === "--allow-origin" ? [value] : []));
  assert.deepEqual(origins, urls);
  assert.throws(() => build("text", ["https://a.example", "-j", "9"]), /--concurrency/);
  assert.throws(() => build("text", Array.from({ length: 17 }, (_, n) => `https://example.com/${n}`)), /1 to 16/);
  assert.throws(() => build("text", ["http://127.0.0.1:8080/", "https://example.com"]), /mix loopback/);
  const local = build("text", ["http://127.0.0.1:8080/", "http://localhost:8080/"]).args;
  assert.ok(!local.includes("--block-private-networks"));
});

test("URLs and extra origins reject credentials, plain HTTP and paths", () => {
  const credentialed = new URL("https://example.com");
  credentialed.username = "user";
  credentialed.password = "fixture";
  assert.throws(() => build("text", [credentialed.href]), /without credentials/);
  assert.throws(() => build("text", ["http://example.com"]), /HTTPS or loopback/);
  assert.throws(() => build("text", ["file:///etc/passwd"]), /HTTPS or loopback/);
  assert.throws(() => build("text", ["example.com"]), /absolute URL/);
  const ok = build("text", ["https://example.com", "--allow-origin", "https://cdn.example"]).args;
  assert.ok(ok.includes("https://cdn.example"));
  for (const bad of ["https://cdn.example/lib.js", "http://cdn.example", "https://u:p@cdn.example", "http://127.0.0.1:9"]) {
    assert.throws(() => build("text", ["https://example.com", "--allow-origin", bad]), /--allow-origin/, bad);
  }
});

test("arbitrary upstream flags are rejected without echoing values", () => {
  const rejected = ["--cookie", "-b", "--cookie-file", "--header", "-H", "--proxy", "--insecure", "--html",
    "--actions", "--script", "--urls-file", "--user-agent", "--cookie-jar", "--remote-debugging-port", "--serve"];
  for (const option of rejected) {
    assert.throws(() => build("text", ["https://example.com", option, "x"]), /Unsupported option/, option);
  }
  for (const token of ["--cookie=session-secret", "-bsession-secret", "-HAuthorization: session-secret"]) {
    const result = spawnSync(process.execPath, [helper, "text", "https://example.com", token], { encoding: "utf8" });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Unsupported option for text/);
    assert.doesNotMatch(result.stderr, /session-secret/);
  }
});

test("media outputs stay inside allowed directories and never overwrite", () => {
  mkdirSync(join(cwd, "..cache"));
  assert.equal(safeOutputPath("..cache/shot.png", "screenshot", context).path, join(cwd, "..cache", "shot.png"));
  assert.throws(() => safeOutputPath("../shot.png", "screenshot", context), /Output must be under/);
  const shot = build("screenshot", ["https://example.com", "-o", "shot.jpg", "--full-page", "--selector", "main"]);
  assert.deepEqual(shot.output, { path: join(cwd, "shot.jpg"), format: "jpeg" });
  assert.deepEqual(shot.args.slice(-9, -5), ["--format", "jpeg", "-o", "-"]);
  assert.equal(safeOutputPath(join(tempDir, "page.pdf"), "pdf", context).path, join(tempDir, "page.pdf"));
  const pdf = build("pdf", ["https://example.com", "-o", "page.pdf", "--paper", "A4", "--margin", "12pt 1in",
    "--landscape", "--print-background", "--tagged-pdf"]).args;
  assert.ok(pdf.includes("--tagged-pdf") && pdf.includes("A4"));
  assert.throws(() => build("pdf", ["https://example.com", "-o", "page.pdf", "--margin", "1em; x"]), /--margin/);
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "../outside/x.png"]), /current directory/);
  assert.throws(() => build("screenshot", ["https://example.com", "-o", join(outside, "x.png")]), /current directory/);
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "x.gif"]), /must end in/);
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "missing/x.png"]), /does not exist/);
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "x.png", "--format", "jpeg"]), /match/);
  assert.throws(() => build("screenshot", ["https://example.com"]), /requires -o/);
  assert.throws(() => build("pdf", ["https://a.example", "https://b.example", "-o", "x.pdf"]), /one URL/);
  writeFileSync(join(cwd, "exists.png"), "");
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "exists.png"]), /already exists/);
  symlinkSync(outside, join(cwd, "linked"));
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "linked/x.png"]), /current directory/);
  symlinkSync(join(outside, "target.png"), join(cwd, "dangling.png"));
  assert.throws(() => build("screenshot", ["https://example.com", "-o", "dangling.png"]), /already exists/);
});

test("docker sandbox argv is hardened, pinned and leaks no host mounts or env", () => {
  assert.match(image, /^ghcr\.io\/context-dot-dev\/blood-browser@sha256:[0-9a-f]{64}$/);
  const request = build("text", ["https://example.com", "--sandbox", "docker"]);
  assert.equal(request.sandbox, "docker");
  assert.ok(request.args.includes("--block-private-networks"));
  const argv = dockerRunArgs(request.args, { name: "aidevops-blood-0123456789ab" });
  assert.ok(assertHardened(argv));
  for (const part of ["--rm", "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges", "--memory=512m",
    "--pull=never", "/tmp:rw,noexec,nosuid,size=64m"]) assert.ok(argv.includes(part), part);
  assert.deepEqual(argv.filter((_, index) => argv[index - 1] === "--env"), ["BLOOD_BROWSER_NO_UPDATE_NOTIFIER=1", "BLOOD_JS_JIT=0"]);
  assert.ok(!argv.some((part) => /^(-v|--volume|--mount|--env-file|--privileged|--cap-add|-p|--publish)/.test(part)));
  const jit = dockerRunArgs(request.args, { jit: true, name: "aidevops-blood-0123456789ab" });
  assert.ok(assertHardened(jit) && !jit.includes("BLOOD_JS_JIT=0"));
  const at = argv.indexOf(image);
  const tamper = (extra) => [...argv.slice(0, at), ...extra, ...argv.slice(at)];
  for (const extra of [["-v", "/:/host"], ["--mount", "type=bind,src=/,dst=/h"], ["--env", "GITHUB_TOKEN=x"],
    ["--env-file", ".env"], ["--privileged", "x"], ["--network", "host"]]) {
    assert.throws(() => assertHardened(tamper(extra)), /Sandbox arguments/, extra[0]);
  }
  assert.throws(() => assertHardened(argv.filter((part) => part !== "--read-only")), /hardening/);
  assert.throws(() => assertHardened(argv.map((part) => (part === image ? "ghcr.io/context-dot-dev/blood-browser:latest" : part))), /pinned image/);
  assert.throws(() => build("text", ["http://127.0.0.1:8080/", "--sandbox", "docker"]), /public HTTPS/);
  assert.throws(() => build("text", ["https://example.com", "--sandbox", "podman"]), /--sandbox/);
});

test("JIT is opt-in: sandbox or disposable Linux x86-64 CI only", () => {
  assert.throws(() => build("text", ["https://example.com", "--jit"]), /--jit needs/);
  assert.equal(build("text", ["https://example.com", "--jit", "--sandbox", "docker"]).jit, true);
  assert.doesNotThrow(() => checkJit({ jit: true }, { env: { CI: "true" }, platform: "linux-x64" }));
  assert.throws(() => checkJit({ jit: true }, { env: { CI: "true" }, platform: "darwin-arm64" }), /--jit needs/);
});

test("path emits only allowlisted pipe-launch args and no DevTools port", () => {
  const state = parseUtility("path", ["--json", "--disable-frame-rate-limit", "--settle-ms", "900", "--process-per-page"], context);
  assert.deepEqual(launchConfig(state, "/opt/bb"), {
    executablePath: "/opt/bb",
    args: ["--disable-frame-rate-limit", "--settle-ms=900", "--process-per-page"],
    env: { BLOOD_BROWSER_NO_UPDATE_NOTIFIER: "1", BLOOD_JS_JIT: "0" },
  });
  for (const bad of [["--remote-debugging-port", "9222"], ["--remote-debugging-address", "0.0.0.0"],
    ["--user-data-dir", "everyday-profile"], ["--page-memory-mb", "512"], ["--sandbox", "docker"], ["https://example.com"]]) {
    assert.throws(() => parseUtility("path", bad, context), /Unsupported option|takes no URL/, bad[0]);
  }
  assert.throws(() => parseUtility("serve", [], context), /Unsupported command/);
  assert.throws(() => parseUtility("reference", ["--sandbox", "docker"], context), /Unsupported option/);
});

test("CLI rejects unsafe input before touching any runtime", () => {
  const run = (...args) => spawnSync(process.execPath, [helper, ...args], { encoding: "utf8", env: { PATH: "" } });
  for (const args of [["text", "https://u:p@example.com"], ["text", "https://example.com", "--insecure"],
    ["serve", "--cdp"], ["mcp"], ["eval", "https://example.com"], ["run", "x.js"]]) {
    const result = run(...args);
    assert.equal(result.status, 1, args.join(" "));
    assert.match(result.stderr, /^blood-browser: /);
  }
  assert.match(run("help").stdout, /--sandbox docker/);
});
