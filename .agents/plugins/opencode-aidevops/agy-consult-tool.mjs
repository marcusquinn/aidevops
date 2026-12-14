// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t19627/GH#42116: Quota-aware, read-only Antigravity (agy) consultant subagent
// tool for OpenCode V1 (behind aidevops_on_demand) and V2 (Code Mode deferred).

import { execFile as nodeExecFile } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { assertLocalOnlyToolDestination } from "./local-only-policy.mjs";
import { scrubCredentials } from "./quality-hooks-output-scrub.mjs";

const BUNDLED_HELPER = fileURLToPath(new URL("../../scripts/agy_consultant.py", import.meta.url));

const VALID_ACTIONS = ["status", "consult"];
const VALID_TIERS = ["simple", "standard", "thinking"];
const VALID_EFFORTS = ["low", "medium", "high", "xhigh", "max"];
const VALID_MODES = ["consult", "image"];
const VALID_PROVIDER_GROUPS = ["gemini", "third_party", "auto"];
const SAFE_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const DEFAULT_TIMEOUT_SECONDS = 180;
const MAX_OUTPUT_CHARS = 16_000;

function cleanStream(value) {
  if (value == null) return "";
  const raw = Buffer.isBuffer(value) ? value.toString("utf8") : String(value);
  return scrubCredentials(raw.trim()).scrubbed;
}

function resolveAction(rawArgs) {
  if (rawArgs.action) return String(rawArgs.action);
  return rawArgs.prompt ? "consult" : "status";
}

function boolSchema(z) {
  return typeof z?.boolean === "function" ? z.boolean() : z.enum(["true", "false"]);
}

function intSchema(z) {
  const num = z.number();
  return typeof num?.int === "function" ? num.int() : num;
}

function isTruthyFlag(value) {
  return value === true || String(value || "").toLowerCase() === "true";
}

function buildStatusArgv(entry, args) {
  const argv = [entry, "status"];
  if (isTruthyFlag(args.refresh)) argv.push("--refresh");
  return argv;
}

function resolveWorkdir(args, context, options) {
  const candidates = [args.workdir, context?.directory, context?.worktree, options.projectRoot, process.cwd()];
  return String(candidates.find((value) => typeof value === "string" && value.trim()) || process.cwd());
}

function assertAllowedValue(label, raw, fallback, allowed) {
  const value = String(raw || fallback);
  if (!allowed.includes(value)) {
    throw new Error(`Invalid ${label} '${value}'; expected one of ${allowed.join(", ")}.`);
  }
  return value;
}

function validateOptionalStrings(args) {
  const effort = args.effort ? String(args.effort) : "";
  if (effort && !VALID_EFFORTS.includes(effort)) {
    throw new Error(`Invalid effort '${effort}'; expected one of ${VALID_EFFORTS.join(", ")}.`);
  }
  const resume = args.resume ? String(args.resume).trim() : "";
  if (resume && !SAFE_ID_RE.test(resume)) {
    throw new Error("Invalid resume conversation_id.");
  }
  const outputDir = args.output_dir ? String(args.output_dir).trim() : "";
  if (outputDir.includes("\0")) {
    throw new Error("Invalid output_dir.");
  }
  return { effort, resume, outputDir };
}

function validateConsultParams(args, context, options) {
  const prompt = String(args.prompt || "").trim();
  if (!prompt) {
    throw new Error("aidevops_agy_consult requires a non-empty prompt when action is 'consult'.");
  }
  const tier = assertAllowedValue("tier", args.tier, "standard", VALID_TIERS);
  const mode = assertAllowedValue("mode", args.mode, "consult", VALID_MODES);
  const providerGroup = assertAllowedValue(
    "provider_group",
    args.provider_group,
    "gemini",
    VALID_PROVIDER_GROUPS,
  );
  const { effort, resume, outputDir } = validateOptionalStrings(args);
  const defaultAgent = isTruthyFlag(args.default_agent);
  const agent = String(args.agent || context?.agent || "Build+").trim() || "Build+";
  const workdir = resolveWorkdir(args, context, options);
  const timeoutSeconds = Number.isInteger(args.timeout_seconds)
    ? Math.max(10, Math.min(600, args.timeout_seconds))
    : DEFAULT_TIMEOUT_SECONDS;
  return { prompt, tier, mode, providerGroup, defaultAgent, outputDir, effort, resume, agent, workdir, timeoutSeconds };
}

function appendOptionalConsultFlags(argv, args, extras) {
  const { mode, providerGroup, defaultAgent, outputDir, effort, resume } = extras;
  if (mode !== "consult") argv.push("--mode", mode);
  if (providerGroup !== "gemini") argv.push("--provider-group", providerGroup);
  if (defaultAgent) argv.push("--default-agent");
  if (outputDir) argv.push("--output-dir", outputDir);
  if (args.model) argv.push("--model", String(args.model).trim());
  if (effort) argv.push("--effort", effort);
  if (resume) argv.push("--resume", resume);
  if (Number.isInteger(args.max_output_chars)) {
    argv.push("--max-output-chars", String(Math.max(500, Math.min(100_000, args.max_output_chars))));
  }
  if (isTruthyFlag(args.force)) argv.push("--force");
}

function buildConsultArgv(entry, args, context, options) {
  const params = validateConsultParams(args, context, options);
  const argv = [
    entry,
    "consult",
    "--prompt",
    "-",
    "--tier",
    params.tier,
    "--agent",
    params.agent,
    "--cwd",
    params.workdir,
    "--timeout",
    String(params.timeoutSeconds),
  ];
  appendOptionalConsultFlags(argv, args, params);
  return { argv, prompt: params.prompt, timeoutMs: (params.timeoutSeconds + 20) * 1000 };
}

function runPythonHelper(execFileImpl, argv, { input = "", timeoutMs = 30_000, env }) {
  return new Promise((resolve, reject) => {
    const child = execFileImpl(
      "python3",
      argv,
      {
        env,
        timeout: timeoutMs,
        maxBuffer: 4 * 1024 * 1024,
      },
      (error, stdout, stderr) => {
        if (error) {
          resolve({ ok: false, error, stdout, stderr });
          return;
        }
        resolve({ ok: true, stdout, stderr });
      },
    );
    if (child?.stdin) {
      if (input) child.stdin.write(input);
      child.stdin.end();
    }
  });
}

async function executeAgyConsult(rawArgs, context, options) {
  // #aidevops:trust-boundary — agy invokes cloud models; deny in local-only sessions.
  assertLocalOnlyToolDestination(false);
  const args = rawArgs && typeof rawArgs === "object" ? rawArgs : {};
  const action = resolveAction(args);
  if (!VALID_ACTIONS.includes(action)) {
    throw new Error(`Invalid action '${action}'; expected 'status' or 'consult'.`);
  }

  const configuredEntry = join(options.scriptsDir, "agy_consultant.py");
  const entry = existsSync(configuredEntry) || options.execFile || options.execFileAsync
    ? configuredEntry
    : BUNDLED_HELPER;
  if (!options.execFile && !options.execFileAsync && !existsSync(entry)) {
    return `agy consultant unavailable (${configuredEntry} not found). Run aidevops update.`;
  }

  const execFileImpl = options.execFile || nodeExecFile;
  const childEnv = { ...(options.env || process.env) };
  delete childEnv.AIDEVOPS_OPENCODE_SESSION_ID;
  delete childEnv.OPENCODE_SESSION_ID;

  let argv;
  let prompt = "";
  let timeoutMs = 30_000;
  if (action === "status") {
    argv = buildStatusArgv(entry, args);
  } else {
    ({ argv, prompt, timeoutMs } = buildConsultArgv(entry, args, context, options));
  }

  const result = options.execFileAsync
    ? await options.execFileAsync("python3", argv, { input: prompt, timeoutMs, env: childEnv })
    : await runPythonHelper(execFileImpl, argv, { input: prompt, timeoutMs, env: childEnv });

  const stdout = cleanStream(result.stdout);
  const stderr = cleanStream(result.stderr);
  if (result.ok) {
    return (stdout || "agy consultation completed with empty output.").slice(0, MAX_OUTPUT_CHARS);
  }
  const combined = stdout || stderr || cleanStream(result.error?.message) || "agy consultant execution failed";
  return combined.slice(0, MAX_OUTPUT_CHARS);
}

/**
 * Create the quota-aware Antigravity (agy) consultant subagent tool.
 *
 * Placed behind aidevops_on_demand in V1 for minimal per-turn schema overhead
 * and deferred natively by OpenCode V2 Code Mode.
 */
export function createAgyConsultTool(tool, z, options = {}) {
  const execOptions = {
    scriptsDir: options.scriptsDir,
    projectRoot: options.projectRoot || process.cwd(),
    env: options.env,
    execFile: options.execFile,
    execFileAsync: options.execFileAsync,
  };
  return tool({
    description:
      "Consult Antigravity (agy) subagent with live dual-pool quota routing (Gemini + 3P Claude/GPT), model council debates (--resume), " +
      'and Nano Banana image generation (mode:"image"). Use action:"status" to inspect 5h/weekly remaining quotas and live tier models, ' +
      'or action:"consult" with prompt, tier (simple|standard|thinking), and optional provider_group (gemini|third_party|auto).',
    args: {
      action: z.enum(VALID_ACTIONS).optional().describe('Operation: "status" or "consult" (defaults to consult when prompt is set).'),
      prompt: z.string().optional().describe("Advisory prompt or Nano Banana image brief for the agy subagent."),
      tier: z.enum(VALID_TIERS).optional().describe("Canonical workload tier: simple, standard (default), or thinking."),
      mode: z.enum(VALID_MODES).optional().describe('Capability mode: "consult" (read-only, default) or "image" (Nano Banana image-generator).'),
      provider_group: z.enum(VALID_PROVIDER_GROUPS).optional().describe('Quota pool: "gemini" (default), "third_party" (Claude/GPT), or "auto" (healthier pool).'),
      agent: z.string().optional().describe("OpenCode main agent name/domain slug; defaults to active session agent."),
      default_agent: boolSchema(z).optional().describe("Use Antigravity default agent so built-in research/image-generator subagents are accessible."),
      output_dir: z.string().optional().describe('Optional output directory when mode is "image".'),
      model: z.string().optional().describe("Optional explicit agy model slug override from status output."),
      effort: z.enum(VALID_EFFORTS).optional().describe("Optional explicit reasoning effort override."),
      resume: z.string().optional().describe("Existing agy conversation_id for a follow-up turn without re-sending seed context."),
      workdir: z.string().optional().describe("Workspace or linked worktree directory; defaults to active session directory."),
      timeout_seconds: intSchema(z).optional().describe("Execution timeout in seconds (10-600; default 180)."),
      max_output_chars: intSchema(z).optional().describe("Response truncation cap in characters (default 12000)."),
      refresh: boolSchema(z).optional().describe("Bypass cached status probe (status action)."),
      force: boolSchema(z).optional().describe("Override minimum quota floor guard (consult action)."),
    },
    async execute(args, context) {
      return executeAgyConsult(args, context, execOptions);
    },
  });
}
