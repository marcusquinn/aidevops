import { existsSync } from "fs";
import { join } from "path";
import { createHookStatusTool } from "./hook-status-tool.mjs";
import { createAgyConsultTool } from "./agy-consult-tool.mjs";
import { createGptImageTool } from "./gpt-image-tool.mjs";
import { createMcpActivationTool } from "./mcp-activation-tool.mjs";
import { getOnDemandMcpAgents } from "./mcp-registry.mjs";
import { createPreEditCheckTool } from "./pre-edit-check-tool.mjs";
import { BoundedInteractiveOperationManager } from "./bounded-interactive-operation.mjs";
import { createOutputSandboxReader, createOutputSandboxRecorder } from "./bounded-operation-output.mjs";
import { createBoundedInteractiveOperationTool } from "./bounded-operation-tool.mjs";
import { scrubCredentials } from "./quality-hooks-output-scrub.mjs";
import { loadV1ToolHelper, tool } from "./tool-schema.mjs";

export { loadV1ToolHelper, tool };

const z = tool.schema;

/**
 * Escape a string for safe interpolation into a shell command.
 * Wraps in single quotes and escapes any internal single quotes.
 * @param {string} str
 * @returns {string}
 */
function shellEscape(str) {
  return "'" + String(str).replace(/'/g, "'\\''") + "'";
}

/**
 * Validate that a CLI command string contains only safe characters.
 * Allows alphanumeric, spaces, hyphens, underscores, dots, forward slashes,
 * colons, hash signs (#), and at-signs (@) — sufficient for all aidevops subcommands and file path arguments.
 * Rejects shell metacharacters ($, `, ;, |, &, (, ), etc.).
 * @param {string} command
 * @returns {boolean}
 */
function isSafeCommand(command) {
  return /^[a-zA-Z0-9 _\-./:#@]+$/.test(command);
}

const ANSI_ESCAPE_PATTERN = new RegExp(`${String.fromCharCode(27)}\\[[0-9;?]*[ -/]*[@-~]`, "g");

function cleanProcessStream(value) {
  if (value == null) return "";
  const raw = Buffer.isBuffer(value) ? value.toString("utf8") : String(value);
  return scrubCredentials(raw.replace(ANSI_ESCAPE_PATTERN, "").trim()).scrubbed.slice(0, 4096);
}

function aidevopsFailureReason(error) {
  if (error?.code === "ETIMEDOUT") return "timed out";
  if (Number.isInteger(error?.status)) return `exit ${error.status}`;
  if (error?.signal) return `signal ${error.signal}`;
  return "execution error";
}

function aidevopsFailureDetail(error) {
  return cleanProcessStream(error?.stderr);
}

function executeAidevopsCommand(run, rawCommand) {
  const rawCmd = String(rawCommand);
  if (!isSafeCommand(rawCmd)) {
    return "Error: command contains disallowed characters. Only alphanumeric, spaces, hyphens, underscores, dots, slashes, colons, # and @ are permitted.";
  }
  const cmd = `aidevops ${rawCmd}`;
  try {
    return run(cmd, 15000) || `Command completed: ${cmd}`;
  } catch (error) {
    const detail = aidevopsFailureDetail(error);
    throw new Error(`aidevops command failed (${aidevopsFailureReason(error)})${detail ? `: ${detail}` : ""}`);
  }
}

/**
 * Validate memory tool arguments before invoking the shell helper.
 * @param {object} args
 * @returns {string}
 */
function getMemoryArgsError(args) {
  const action = String(args.action || "recall");
  const query = typeof args.query === "string" ? args.query.trim() : "";
  const content = typeof args.content === "string" ? args.content.trim() : "";
  let error = "";

  if (!args.action && !query && !content) {
    error = 'Error: aidevops_memory requires a complete payload. Use {action:"recall", query:"<keywords>", limit:"5"} or {action:"store", content:"<lesson>", confidence:"medium"}; do not use empty calls as placeholders.';
  } else if (action === "recall" && !query) {
    error = 'Error: query is required for memory recall. Use {action:"recall", query:"<keywords>", limit:"5"}.';
  } else if (action === "store" && !content) {
    error = 'Error: content is required to store a memory. Use {action:"store", content:"<lesson>", confidence:"medium"}; do not store placeholders.';
  } else if (action === "feedback") {
    if (!/^mem_\d{14}_[a-f0-9]{8}$/.test(query) || !["cited", "reused", "dead_end"].includes(args.signal)) {
      error = "Error: feedback requires an exact recalled mem_ ID in query and a cited, reused or dead_end signal.";
    }
  } else if (action !== "recall" && action !== "store") {
    error = `Unknown action: ${action}. Use "recall", "store" or "feedback".`;
  }

  return error;
}

/**
 * Create the aidevops CLI tool.
 * @param {function} run - Shell command runner
 * @returns {object} Tool definition
 */
function createAidevopsTool(run) {
  return tool({
    description:
      'Run aidevops CLI commands (status, repos, features, secret, etc.). Pass command as string e.g. "status", "repos", "features"',
    args: {
      command: z.string().describe('aidevops command and arguments, e.g. "status" or "repos"'),
    },
    async execute(args) {
      return executeAidevopsCommand(run, args.command || args);
    },
  });
}

function memoryFailureDetail(err) {
  const stderr = cleanProcessStream(err?.stderr);
  const stdout = cleanProcessStream(err?.stdout);
  const message = cleanProcessStream(err?.message);
  let detail;
  if (stderr && err?.code !== "ETIMEDOUT") {
    detail = stderr;
  } else {
    const reason =
      err?.code === "ETIMEDOUT" || Number.isInteger(err?.status) || err?.signal
        ? aidevopsFailureReason(err)
        : message || "unknown error";
    const extra = stderr || stdout;
    detail = extra && extra !== reason ? `${reason} (${stderr ? "stderr" : "stdout"}: ${extra})` : reason;
  }
  const hint = /VAULT_LOCKED/.test(detail) ? " — run aidevops vault unlock" : "";
  return `${detail}${hint}`;
}

function storeMemory(scriptsDir, memoryHelper, args, run) {
  const content = args.content.trim();
  const confidence = args.confidence || "medium";
  const cmd = `bash "${memoryHelper}" store --content ${shellEscape(content)} --confidence ${shellEscape(confidence)}`;
  let result;
  try {
    result = run(cmd, 10000) || "Memory stored successfully.";
  } catch (err) {
    return `Memory NOT stored: ${memoryFailureDetail(err)}`;
  }
  const frameworkHelper = join(scriptsDir, "framework-issue-helper.sh");
  let hint = "";

  if (existsSync(frameworkHelper)) {
    try {
      run(`bash "${frameworkHelper}" detect ${shellEscape(content)}`, 10000);
      hint = "\n\nThis appears to be a framework lesson. Local memory does not reach other users; update the narrowest shared reference or file a worker-ready issue with framework-issue-helper.sh log.";
    } catch {
      // A non-framework classification is expected and does not affect storage.
    }
  }

  return `${result}${hint}`;
}

function recallMemory(memoryHelper, args, run) {
  const query = args.query.trim();
  const limit = String(args.limit ?? "").trim() || "5";
  const feedback = args.action === "feedback";
  const cmd = feedback
    ? `bash "${memoryHelper}" feedback ${shellEscape(query)} --signal ${shellEscape(args.signal)}`
    : `bash "${memoryHelper}" recall --query ${shellEscape(query)} --limit ${shellEscape(limit)}`;
  try {
    return run(cmd, 10000) || (feedback ? "No feedback receipt returned." : "No memories found for this query.");
  } catch (err) {
    return `Memory ${feedback ? "feedback" : "recall"} failed: ${memoryFailureDetail(err)}`;
  }
}

/**
 * Create the unified memory tool (recall and store in one tool).
 *
 * Consolidates the former aidevops_memory_recall and aidevops_memory_store tools.
 * Both operations share the same helper script and execution pattern — a single
 * tool with an action discriminator is cleaner for the LLM and reduces tool count.
 *
 * @param {string} scriptsDir - Path to scripts directory
 * @param {function} run - Shell command runner
 * @returns {object} Tool definition
 */
function createMemoryTool(scriptsDir, run) {
  return tool({
    description:
      'Personal memory. Use {action:"recall",query:"...",limit:"5"}; complete mem_... or obs_... IDs use exact lookup only. ' +
      'Store personal lessons with {action:"store",content:"...",confidence:"medium"}; shared fixes belong in the owning reference. ' +
      'For evidenced outcomes only: {action:"feedback",query:"mem_...",signal:"reused"}. Never reward access alone or send empty calls.',
    args: {
      action: z.enum(["recall", "store", "feedback"]).optional().describe('Defaults to "recall"'),
      query: z.string().optional().describe("Search query or exact mem_.../obs_... ID for memory recall"),
      signal: z.enum(["cited", "reused", "dead_end"]).optional().describe("Observed result for feedback only"),
      limit: z.union([z.string(), z.number()]).optional().describe('Maximum recall results; defaults to "5"'),
      content: z.string().optional().describe("Memory content to store"),
      confidence: z.enum(["low", "medium", "high"]).optional().describe('Stored memory confidence; defaults to "medium"'),
    },
    async execute(args) {
      args = args && typeof args === "object" ? args : {};
      const memoryHelper = join(scriptsDir, "memory-helper.sh");
      if (!existsSync(memoryHelper)) {
        return "Memory system not available (memory-helper.sh not found)";
      }

      const validationError = getMemoryArgsError(args);
      if (validationError) {
        return validationError;
      }

      const action = String(args.action || "recall");

      return action === "store"
        ? storeMemory(scriptsDir, memoryHelper, args, run)
        : recallMemory(memoryHelper, args, run);
    },
  });
}

/**
 * Create all tool definitions for the plugin.
 *
 * Tools (8 total):
 *   - aidevops              — aidevops CLI runner
 *   - aidevops_memory       — unified recall/store (merged from former recall + store pair)
 *   - aidevops_pre_edit_check — git safety check before file edits
 *   - aidevops_hook_status — bounded Git hook marker inspection
 *   - aidevops_bounded_operation — primary-owned bounded interactive process lifecycle
 *   - aidevops_mcp        — registry-allowlisted on-demand MCP lifecycle
 *   - gpt_image_generate  — OAuth-first GPT Image 2 generation and reference editing
 *   - model-accounts-pool   — OAuth account pool management (added in index.mjs)
 *
 * OpenCode 1 (index.mjs) then moves gpt_image_generate, model-accounts-pool and
 * aidevops_objective_receipt behind aidevops_on_demand (on-demand-tools.mjs);
 * OpenCode 2 registers them directly because Code Mode already defers them.
 *
 * NOTE: aidevops_quality_check was removed. Quality checks run automatically
 * via the tool.execute.before hook on every Write/Edit operation — an explicit
 * LLM-callable tool is redundant and adds unnecessary context overhead.
 *
 * NOTE: aidevops_install_hooks was removed. Hook installation is a one-time
 * setup operation best done via Bash: `bash ~/.aidevops/agents/scripts/install-hooks-helper.sh install`
 * or `aidevops security posture`. A dedicated plugin tool adds ~90 lines of
 * code for a task the LLM can perform directly via the Bash tool.
 *
 * NOTE: opencode 1.1.56+ uses Zod v4 to validate tool args schemas.
 * Use `tool.schema` from `@opencode-ai/plugin` for args definitions; plain
 * JSON schema objects are not valid here because OpenCode expects Zod objects.
 *
 * @param {string} scriptsDir - Path to scripts directory
 * @param {function} run - Shell command runner
 * @param {{aidevopsRun?: function, preEditTimeoutMs?: number, workerWorktree?: string, sessionOrigin?: string, poolToolFactory?: function, mcpClient?: object, mcpDirectory?: string, managedMcpNames?: string[], managedMcpWorkspaces?: object, boundedOperationManager?: object}} [options] - Tool-specific test/runtime overrides
 * @returns {Record<string, object>}
 */
export function createTools(scriptsDir, run, options = {}) {
  if (options.sessionOrigin === "triage") return {};
  const boundedOperationManager = options.boundedOperationManager || new BoundedInteractiveOperationManager({
    projectRoot: options.projectRoot || process.cwd(),
    scriptsDir,
    recordOutput: createOutputSandboxRecorder(join(scriptsDir, "output-sandbox-helper.sh")),
    readOutput: createOutputSandboxReader(join(scriptsDir, "output-sandbox-helper.sh")),
  });

  const tools = {
    aidevops: createAidevopsTool(options.aidevopsRun || run),
    aidevops_agy_consult: createAgyConsultTool(tool, z, {
      scriptsDir,
      env: options.env,
      execFile: options.agyExecFile,
      execFileAsync: options.agyExecFileAsync,
      projectRoot: options.projectRoot,
    }),
    gpt_image_generate: createGptImageTool(tool, z, {
      scriptsDir,
      env: options.env,
      execFile: options.imageExecFile,
      fetchImpl: options.imageFetch,
      projectRoot: options.projectRoot,
      markOAuthRateLimit: options.imageOAuthRateLimitMarker,
      markOAuthSuccess: options.imageOAuthSuccessMarker,
      readSecret: options.imageSecretReader,
      resolveOAuthAccount: options.imageOAuthAccountResolver,
      rotateOAuthAccount: options.imageOAuthAccountRotator,
    }),
    aidevops_memory: createMemoryTool(scriptsDir, options.memoryRun || run),
    aidevops_pre_edit_check: createPreEditCheckTool(tool, z, scriptsDir, options.preEditTimeoutMs, {
      getSession: options.getSession,
    }),
    aidevops_hook_status: createHookStatusTool(tool, z, { workerWorktree: options.workerWorktree }),
    aidevops_bounded_operation: createBoundedInteractiveOperationTool(tool, z, boundedOperationManager),
  };
  if (typeof options.poolToolFactory === "function") {
    tools["model-accounts-pool"] = options.poolToolFactory();
  }
  if (options.mcpClient && options.managedMcpNames?.length) {
    tools.aidevops_mcp = createMcpActivationTool(tool, z, {
      client: options.mcpClient,
      directory: options.mcpDirectory,
      allowedNames: options.managedMcpNames,
      activationAgents: Object.fromEntries(getOnDemandMcpAgents().map(({ name, agentName }) => [name, agentName])),
      // GH#40958: user-configured MCPs captured by the V1 config hook.
      ...(options.userMcps ? { userMcps: options.userMcps } : {}),
      managedWorkspaces: options.managedMcpWorkspaces,
    });
  }
  return tools;
}
