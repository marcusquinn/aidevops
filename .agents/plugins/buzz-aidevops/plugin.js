// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
//
// aidevops for Buzz Desktop (t18883).
// - Phase 0: a Settings card that shows `aidevops buzz status`.
// - Phase 1 (GH#37233): an "aidevops" agent type. Each agent runs one
//   `aidevops buzz acp` process (aidevops OpenCode over ACP, in the agent's
//   own worktree) and gets the Buzz side of each turn from the app's harness
//   kit (`ctx.agents.harness`): which messages it may act on, Buzz's prompts,
//   its Buzz tools over MCP, and its replies.
// Plugin API v1: one ES module, no imports, React from ctx.react.

export const inject = ["react", "settingsCards", "host", "agents"];

// Bump only when plugin files change; Buzz revisions are content hashes.
const PLUGIN_VERSION = "1.11.2";
const TYPE_ID = "aidevops";
/** An empty project folder means the aidevops repository registered on this
 * computer: the launcher resolves it from `repos.json`. Agents for a project
 * name that project's folder instead. */
const DEFAULT_PROJECT_LABEL = "the aidevops repository";
/** Prefilled for new agents, including drafts other agents request: the
 * standard aidevops checkout. Clearing it falls back to the registered one. */
const DEFAULT_PROJECT = "~/Git/aidevops";
/** The MCP server name each session declares; Buzz tools arrive as `buzz_*`. */
const TOOL_SERVER = "buzz";
/** Buzz tools that answer where people see it, so no fallback reply is due. */
const ANSWERS = new Set(["send", "reply_in_subthread", "edit", "react"]);
/** Background trigger types that yield to queued owner messages (GH#42185). */
const BACKGROUND_TRIGGER_TYPES = new Set(["attention", "plugin"]);
/** Covers the launcher: roster, worktree, overlay and OpenCode start-up. Also
 * bounds a new process's first session open or resume: OpenCode V2 answers
 * `initialize` at once and boots the project inside the first session request,
 * which can take more than a minute (GH#43458). */
const START_TIMEOUT_MS = 180_000;
const REQUEST_TIMEOUT_MS = 60_000;
/** Shown while a turn waits for a new OpenCode process (GH#43458). */
const COLD_START_STEP = "Starting aidevops";
const STOP_TIMEOUT_MS = 5_000;
/** An agent's OpenCode process stops after this long without a turn. */
const IDLE_STOP_MS = 30 * 60_000;
/** Recycle long-lived ACP processes between turns so runtime bundles roll over (GH#42087). */
const MAX_ACP_LIFETIME_MS = 12 * 60 * 60_000;
const RESTART_REQUIRED_CODE = -32001;
/** Maximum age and size of saved ACP session resume points (GH#42181). */
const SESSION_RESUME_TTL_MS = 7 * 24 * 60 * 60_000;
const SESSION_RESUME_MAX_ENTRIES = 200;
const SESSION_RESUME_STORAGE_KEY = "buzz-aidevops:session-resume:v1";
/** Maximum concurrent per-repo ACP processes kept warm per Buzz agent (GH#42097). */
const MAX_ACP_POOL_PER_AGENT = 4;
const REPOS_CONFIG_PATH = "~/.config/aidevops/repos.json";
const REPO_SELECTOR_RE = /(?:^|\s)repo:([A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)?)(?=$|\s|[,.;:!?)\]])/g;
/** The longest turn, also declared to Buzz as the agent type's `timeoutMs`.
 * The plugin enforces it itself (GH#40087): a stalled model request would
 * otherwise hold the agent's queue until a system process guard kills it. */
const TURN_TIMEOUT_MS = 30 * 60_000;
/** How long OpenCode gets to end an overdue turn after `session/cancel`. */
const CANCEL_GRACE_MS = 60_000;
/** Lets the aidevops plugin inside OpenCode answer a prompt it allows first. */
const PERMISSION_GRACE_MS = 1_000;
/** Blocked actions listed in one reply. */
const DECLINED_LIMIT = 5;
/** Private Pulse-to-Buzz milestone callback outbox polled via host.readFile (GH#42091). */
const MILESTONE_OUTBOX_PATH = "~/.aidevops/.agent-workspace/state/buzz-issue-watches/outbox.jsonl";
const MILESTONE_POLL_MS = 30_000;
const MILESTONE_REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const MILESTONE_URL_RE = /^https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/(issues|pull)\/[1-9][0-9]*$/;
const MILESTONE_LABEL_RE = /^[a-z0-9:_-]{1,40}$/;
const MILESTONE_ROUTINE_RE = /^r(?:[A-Za-z0-9][A-Za-z0-9_-]*|-[A-Za-z0-9][A-Za-z0-9_-]*)$/;
const MILESTONE_PATH_RE = /^[~A-Za-z0-9_./-]{1,300}$/;
const STDERR_LIMIT = 4_000;
const WRITTEN_LIMIT = 64_000;
const REPLY_LIMIT = 16_000;
/** Terminal colour codes in OpenCode's stderr (ESC [ … m). */
const ANSI_SGR = new RegExp(`${String.fromCharCode(27)}\\[[0-9;]*m`, "g");
/** Never inherited by the launcher: no Buzz identity, and none of the
 * OpenCode overrides the aidevops remote-interactive launcher refuses. */
const ENV = {
  BUZZ_PRIVATE_KEY: null,
  BUZZ_AUTH_TAG: null,
  BUZZ_RELAY_URL: null,
  OPENCODE_CONFIG: null,
  OPENCODE_CONFIG_CONTENT: null,
  OPENCODE_CONFIG_DIR: null,
  OPENCODE_DISABLE_AUTOCOMPACT: null,
  OPENCODE_DISABLE_DEFAULT_PLUGINS: null,
  OPENCODE_DISABLE_PROJECT_CONFIG: null,
  OPENCODE_MODEL: null,
  OPENCODE_PURE: null,
  AIDEVOPS_REMOTE_RUNTIME_ANCHOR: null,
  AIDEVOPS_REMOTE_PROJECT_ROOT: null,
  AIDEVOPS_TEAM_INTERFACE_OVERLAY: null,
};

function errorMessage(error) {
  if (error instanceof Error) return error.message;
  if (error && typeof error === "object" && "message" in error)
    return String(error.message);
  return String(error);
}

function isRestartRequired(error) {
  return error?.data?.restartRequired === true || error?.code === RESTART_REQUIRED_CODE;
}

/** Whether an ACP request ran out of time; `Acp.request` then kills the process. */
function isRequestTimeout(error) {
  return error?.timedOut === true;
}

/** The agent's settings, with defaults for anything missing or invalid. */
function settings(raw) {
  const value = raw && typeof raw === "object" ? raw : {};
  const text = (field) =>
    typeof value[field] === "string" ? value[field].trim() : "";
  return {
    member: text("member"),
    project: text("project"),
    scope: value.scope === "channel" ? "channel" : "thread",
  };
}

function projectProblem(project) {
  if (!project) return "";
  if (!project.startsWith("/") && !project.startsWith("~/"))
    return "The project folder must be a full path, or start with ~/.";
  return "";
}

function basename(path) {
  const parts = path.replace(/\/+$/, "").split("/");
  return parts[parts.length - 1] || path;
}

function resolvePathSegments(body, allowLeadingDotDot) {
  const parts = [];
  for (const part of body.split("/")) {
    if (!part || part === ".") continue;
    if (part !== "..") {
      parts.push(part);
      continue;
    }
    if (parts.length > 0 && parts[parts.length - 1] !== "..") parts.pop();
    else if (allowLeadingDotDot) parts.push("..");
  }
  return parts.join("/");
}

function normalizeFsPath(rawPath) {
  if (typeof rawPath !== "string") return "";
  const trimmed = rawPath.trim();
  if (!trimmed) return "";
  const isHome = trimmed === "~" || trimmed.startsWith("~/");
  const isAbs = trimmed.startsWith("/");
  const joined = resolvePathSegments(isHome ? trimmed.slice(2) : trimmed, !isAbs && !isHome);
  if (isHome) return joined ? `~/${joined}` : "~";
  if (isAbs) return joined ? `/${joined}` : "/";
  return joined;
}

function homeRelativeSuffix(normPath) {
  if (normPath === "~") return "";
  if (normPath.startsWith("~/")) return normPath.slice(2);
  const match = normPath.match(/^\/(?:Users|home)\/[^/]+(?:\/(.*))?$/);
  return match ? match[1] || "" : null;
}

function sameProjectPath(pathA, pathB) {
  const normA = normalizeFsPath(pathA);
  const normB = normalizeFsPath(pathB);
  if (!normA || !normB) return false;
  if (normA === normB) return true;
  if (normA.startsWith("~/") === normB.startsWith("~/")) return false;
  const relA = homeRelativeSuffix(normA);
  const relB = homeRelativeSuffix(normB);
  return relA !== null && relA === relB;
}

function isHomePathInside(normCandidate, normRoot) {
  if (normCandidate.startsWith("~/") === normRoot.startsWith("~/")) return false;
  const relCandidate = homeRelativeSuffix(normCandidate);
  const relRoot = homeRelativeSuffix(normRoot);
  if (relCandidate === null || relRoot === null) return false;
  return relCandidate === relRoot || !relRoot || relCandidate.startsWith(`${relRoot}/`);
}

function isPathInsideRoot(candidatePath, rootPath) {
  const normCandidate = normalizeFsPath(candidatePath);
  const normRoot = normalizeFsPath(rootPath);
  if (!normCandidate || !normRoot) return false;
  if (normCandidate === normRoot) return true;
  const prefix = normRoot === "/" ? "/" : `${normRoot}/`;
  return normCandidate.startsWith(prefix) || isHomePathInside(normCandidate, normRoot);
}

function matchRepoByPath(rawPath, repos) {
  if (!Array.isArray(repos) || !repos.length) return null;
  let best = null;
  let bestLen = -1;
  for (const entry of repos) {
    if (!entry?.path || !isPathInsideRoot(rawPath, entry.path)) continue;
    const normRoot = normalizeFsPath(entry.path);
    if (normRoot.length > bestLen) {
      best = entry;
      bestLen = normRoot.length;
    }
  }
  return best;
}

/** The agent's reply when it wrote one instead of calling a Buzz tool: the
 * last `<buzz-reply>` block when the aidevops runtime used one, else all. An
 * empty last block is an intentional no-reply (README "How a turn runs"). */
function replyText(written) {
  const tagged = [...written.matchAll(/<buzz-reply>([\s\S]*?)<\/buzz-reply>/g)];
  const text = tagged.length ? tagged[tagged.length - 1][1] : written;
  return text.trim().slice(0, REPLY_LIMIT);
}

/** Declines a permission prompt: nobody at the computer can answer it from
 * Buzz, and a chat message is never an approval. Unlike Buzz's bundled
 * harnesses, which allow, this keeps those gates. The aidevops plugin inside
 * OpenCode allows reads in registered repositories itself (GH#40866); the
 * same prompt also reaches Buzz, so the decline waits PERMISSION_GRACE_MS and
 * OpenCode ignores it once that allowance has answered. */
function deny(params) {
  const options = Array.isArray(params?.options) ? params.options : [];
  const option = options.find((item) => item?.kind === "reject_once");
  return option && typeof option.optionId === "string"
    ? { outcome: "selected", optionId: option.optionId }
    : { outcome: "cancelled" };
}

/** One `aidevops buzz acp` process, driven over line-delimited JSON-RPC. */
class Acp {
  constructor(process, onUpdate, onDecline) {
    this.process = process;
    this.onUpdate = onUpdate;
    this.onDecline = onDecline;
    this.calls = new Map();
    this.requests = 0;
    this.buffer = "";
    this.stderr = "";
    this.alive = true;
    this.startedAt = Date.now();
    /** Set once this process has opened or resumed a session (GH#43458). */
    this.sessionReady = false;
    this.capabilities = {};
    this.exited = process.exited.then((code) => {
      this.alive = false;
      const error = new Error(this.lastError() || `aidevops exited (${code ?? "signal"})`);
      for (const call of this.calls.values()) call.reject(error);
      this.calls.clear();
      return code;
    });
  }

  static async start(spawn, args, onUpdate, onDecline) {
    // Output can arrive before the client exists; keep it until then.
    const early = { acp: undefined, out: [], errors: [] };
    const process = await spawn("acp", {
      args,
      env: ENV,
      onStdout: (data) => (early.acp ? early.acp.read(data) : early.out.push(data)),
      onStderr: (data) => (early.acp ? early.acp.readError(data) : early.errors.push(data)),
    }).catch((error) => {
      throw /os error 2|no such file|not found/i.test(errorMessage(error))
        ? new Error(
            "aidevops is not installed or not on your PATH. Install it, then run `aidevops update`.",
          )
        : error;
    });
    const acp = new Acp(process, onUpdate, onDecline);
    early.acp = acp;
    for (const data of early.errors) acp.readError(data);
    for (const data of early.out) acp.read(data);
    let init;
    try {
      init = await acp.request(
        "initialize",
        {
          protocolVersion: 1,
          clientCapabilities: {},
          clientInfo: { name: "buzz-aidevops", version: "1" },
        },
        START_TIMEOUT_MS,
      );
    } catch (error) {
      await acp.stop();
      throw new Error(acp.lastError() || errorMessage(error));
    }
    acp.capabilities = init?.agentCapabilities ?? {};
    if (acp.capabilities.mcpCapabilities?.http !== true) {
      await acp.stop();
      throw new Error("This OpenCode cannot reach Buzz tools (no HTTP MCP support)");
    }
    return acp;
  }

  /** Whether `initialize` advertised `sessionCapabilities[name]`. */
  advertises(name) {
    const value = this.capabilities.sessionCapabilities?.[name];
    return typeof value === "object" && value !== null;
  }

  /** The bound for opening or resuming a session: the start-up bound until
   * this process has opened one, then the ordinary request bound. */
  sessionTimeout() {
    return this.sessionReady ? REQUEST_TIMEOUT_MS : START_TIMEOUT_MS;
  }

  lastError() {
    const lines = this.stderr.trim().split("\n");
    return lines[lines.length - 1].replace(ANSI_SGR, "").trim();
  }

  request(method, params, timeout) {
    if (!this.alive) return Promise.reject(new Error("aidevops is not running"));
    const id = ++this.requests;
    const answer = new Promise((resolve, reject) => {
      let timer;
      if (timeout !== undefined)
        timer = setTimeout(() => {
          this.calls.delete(id);
          const error = new Error(
            `aidevops did not answer ${method} in ${Math.round(timeout / 1000)}s`,
          );
          error.timedOut = true;
          reject(error);
          void this.process.kill();
        }, timeout);
      this.calls.set(id, {
        resolve: (result) => {
          clearTimeout(timer);
          resolve(result);
        },
        reject: (error) => {
          clearTimeout(timer);
          reject(error);
        },
      });
    });
    this.write({ jsonrpc: "2.0", id, method, params }).catch((error) => {
      this.calls.get(id)?.reject(new Error(errorMessage(error)));
      this.calls.delete(id);
    });
    return answer;
  }

  notify(method, params) {
    void this.write({ jsonrpc: "2.0", method, params }).catch(() => undefined);
  }

  /** Stops the process; resolves once it exited or the time limit passed. */
  async stop() {
    let timer;
    await Promise.race([
      this.process
        .kill()
        .catch(() => undefined)
        .then(() => this.exited),
      new Promise((resolve) => {
        timer = setTimeout(resolve, STOP_TIMEOUT_MS);
      }),
    ]).finally(() => clearTimeout(timer));
  }

  write(message) {
    return this.process.write(`${JSON.stringify(message)}\n`);
  }

  readError(data) {
    this.stderr = (this.stderr + data).slice(-STDERR_LIMIT);
  }

  read(data) {
    this.buffer += data;
    let newline = this.buffer.indexOf("\n");
    while (newline >= 0) {
      const line = this.buffer.slice(0, newline).trim();
      this.buffer = this.buffer.slice(newline + 1);
      newline = this.buffer.indexOf("\n");
      if (!line) continue;
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        continue;
      }
      this.handle(message);
    }
  }

  handle(message) {
    const { id, method } = message;
    if (method === undefined) {
      const call = this.calls.get(id);
      this.calls.delete(id);
      if (message.error) {
        const err = new Error(errorMessage(message.error));
        if (typeof message.error === "object" && message.error !== null) {
          err.code = message.error.code;
          err.data = message.error.data;
        }
        call?.reject(err);
      } else {
        call?.resolve(message.result);
      }
      return;
    }
    if (id === undefined || id === null) {
      if (method === "session/update") this.onUpdate(message.params ?? {});
      return;
    }
    if (method === "session/request_permission") {
      const params = message.params ?? {};
      this.onDecline(params);
      setTimeout(() => {
        if (!this.alive) return;
        void this.write({ jsonrpc: "2.0", id, result: { outcome: deny(params) } }).catch(
          () => undefined,
        );
      }, PERMISSION_GRACE_MS);
      return;
    }
    void this.write({
      jsonrpc: "2.0",
      id,
      error: { code: -32601, message: `Buzz does not handle ${method}` },
    }).catch(() => undefined);
  }
}

// ---- Phase 1: aidevops agent runtime ----------------------------------------

function newRuntime(key, agentKey = key) {
  return {
    key,
    agentKey,
    launch: "",
    acp: undefined,
    server: undefined,
    sessions: new Map(),
    byId: new Map(),
    lastSilentBlock: new Map(),
    active: undefined,
    handle: undefined,
    pending: [],
    running: undefined,
    idle: undefined,
    lastUsedAt: 0,
  };
}

function deliveryPriority(delivery) {
  const type = String(delivery?.trigger?.type ?? "").trim().toLowerCase();
  return BACKGROUND_TRIGGER_TYPES.has(type) ? "background" : "owner";
}

function formatElapsedMinutes(startedAt) {
  const elapsedMin = Math.max(0, Math.floor((Date.now() - startedAt) / 60_000));
  return elapsedMin < 1 ? "started <1 min ago" : `started ${elapsedMin} min ago`;
}

function formatQueueNotice(runtime, aheadCount) {
  const started = runtime.running?.startedAt
    ? ` (${formatElapsedMinutes(runtime.running.startedAt)})`
    : "";
  const position =
    aheadCount === 0
      ? "you are next."
      : `${aheadCount} owner message${aheadCount === 1 ? "" : "s"} ahead of you.`;
  return `Queued behind the current turn${started}; ${position}`;
}

function insertPendingEntry(pending, entry) {
  if (entry.priority === "background") {
    const existing = pending.find(
      (item) =>
        item.priority === "background" &&
        item.job.conversation.key === entry.job.conversation.key,
    );
    if (existing) {
      existing.coalesced.push(entry.resolve);
      return { coalesced: true, aheadCount: -1 };
    }
    pending.push(entry);
    return { coalesced: false, aheadCount: pending.length - 1 };
  }
  const firstBackground = pending.findIndex((item) => item.priority === "background");
  const insertAt = firstBackground >= 0 ? firstBackground : pending.length;
  pending.splice(insertAt, 0, entry);
  return { coalesced: false, aheadCount: insertAt };
}

function cancelPendingEntry(runtime, entry) {
  const idx = runtime.pending.indexOf(entry);
  if (idx < 0) return;
  runtime.pending.splice(idx, 1);
  const stopped = { ok: true, stopped: true };
  entry.resolve(stopped);
  for (const resolveCoalesced of entry.coalesced) resolveCoalesced(stopped);
}

function forgetSessions(runtime) {
  runtime.sessions.clear();
  runtime.byId.clear();
}

function scheduleIdleStop(runtime) {
  clearTimeout(runtime.idle);
  runtime.idle = setTimeout(() => {
    const acp = runtime.acp;
    if (!acp || runtime.active || runtime.running) return;
    runtime.acp = undefined;
    forgetSessions(runtime);
    void acp.stop();
  }, IDLE_STOP_MS);
  runtime.idle?.unref?.();
}

function deliveryMessageText(delivery) {
  for (const candidate of [
    delivery?.event?.content,
    delivery?.message?.content,
    delivery?.content,
    delivery?.text,
  ]) {
    if (typeof candidate === "string" && candidate.trim()) return candidate;
  }
  return "";
}

function parseRepoSelectors(text) {
  if (!text) return [];
  const found = [];
  const seen = new Set();
  for (const match of text.matchAll(REPO_SELECTOR_RE)) {
    const token = match[1];
    const norm = token.toLowerCase();
    if (!seen.has(norm)) {
      seen.add(norm);
      found.push(token);
    }
  }
  return found;
}

function isMaintainedRepoEntry(entry) {
  if (entry.role !== "maintainer") return false;
  return entry.maintenance !== false && entry.local_only !== true && entry.contributed !== true;
}

// #aidevops:trust-boundary — explicit per-repo setting always wins; registry-wide
// buzz.cross_repo_default applies only to maintained repositories.
function isEffectiveBuzzCrossRepo(entry, crossRepoDefault) {
  if (entry.buzz_cross_repo === true) return true;
  if (entry.buzz_cross_repo === false || crossRepoDefault !== true) return false;
  return isMaintainedRepoEntry(entry);
}

function shellQuoteArg(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

function normalizeRepoEntries(rawText) {
  let parsed;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    return [];
  }
  const crossRepoDefault = parsed?.buzz?.cross_repo_default === true;
  const entries = Array.isArray(parsed?.initialized_repos) ? parsed.initialized_repos : [];
  return entries
    .filter((entry) => entry && typeof entry === "object" && typeof entry.path === "string" && entry.path.trim())
    .map((entry) => {
      const repoPath = entry.path.trim();
      const slug = typeof entry.slug === "string" ? entry.slug.trim() : "";
      const channels = Array.isArray(entry.buzz_channels)
        ? entry.buzz_channels.filter((ch) => typeof ch === "string" && ch.trim()).map((ch) => ch.trim())
        : [];
      return {
        path: repoPath,
        slug,
        name: slug.includes("/") ? slug.split("/").pop() : basename(repoPath),
        buzzCrossRepo: isEffectiveBuzzCrossRepo(entry, crossRepoDefault),
        buzzNameRouting: entry.buzz_name_routing !== false,
        canInheritCrossRepoDefault: entry.buzz_cross_repo !== false && isMaintainedRepoEntry(entry),
        buzzChannels: channels,
      };
    });
}

function formatCrossRepoRefusal(target) {
  const targetName = target.slug || basename(target.path);
  const cliTarget = target.slug || shellQuoteArg(target.path);
  const defaultHint = target.canInheritCrossRepoDefault
    ? " (or `aidevops repos buzz-cross-repo default on` for maintained repos)"
    : "";
  return `\`${targetName}\` is read-only for cross-repo Buzz sessions (\`buzz_cross_repo\` is not enabled). Enable it with \`aidevops repos buzz-cross-repo ${cliTarget} on\`${defaultHint}, or use a dedicated Buzz agent for that project.`;
}

function matchRepoBySelector(selector, repos) {
  const lower = selector.toLowerCase();
  const matches = selector.includes("/")
    ? repos.filter((entry) => entry.slug && entry.slug.toLowerCase() === lower)
    : repos.filter(
        (entry) =>
          (entry.name && entry.name.toLowerCase() === lower) ||
          basename(entry.path).toLowerCase() === lower,
      );
  if (matches.length === 0) {
    return {
      status: "refused",
      message: `No registered repository in \`~/.config/aidevops/repos.json\` matches \`repo:${selector}\`. Register the checkout and enable routing with \`aidevops repos buzz-cross-repo <owner/repo> on\` (or \`aidevops repos buzz-cross-repo default on\` for maintained repos).`,
    };
  }
  if (matches.length > 1) {
    const choices = matches.map((entry) => `\`repo:${entry.slug || entry.path}\``).join(", ");
    return {
      status: "ambiguous",
      message: `\`repo:${selector}\` matches multiple registered repositories (${choices}). Specify the exact \`repo:<owner/repo>\`.`,
    };
  }
  const target = matches[0];
  if (!target.buzzCrossRepo) {
    return {
      status: "refused",
      message: formatCrossRepoRefusal(target),
    };
  }
  return { status: "routed", project: target.path, slug: target.slug || target.name };
}

function matchRepoByChannel(channel, repos) {
  if (!channel) return { status: "default" };
  const matches = repos.filter(
    (entry) => entry.buzzCrossRepo && entry.buzzChannels.includes(channel),
  );
  if (matches.length > 1) {
    const choices = matches.map((entry) => `\`repo:${entry.slug || entry.path}\``).join(", ");
    return {
      status: "ambiguous",
      message: `Channel \`${channel}\` is mapped to multiple cross-repo targets (${choices}). Specify \`repo:<owner/repo>\` explicitly or keep one repository per channel.`,
    };
  }
  if (matches.length === 1) {
    return { status: "routed", project: matches[0].path, slug: matches[0].slug || matches[0].name };
  }
  return { status: "default" };
}

const FENCED_CODE_RE = /```[\s\S]*?```/g;
const INLINE_CODE_RE = /`[^`]*`/g;
const URL_SPAN_RE = /\b(?:https?:\/\/|www\.)\S+/gi;
const EMAIL_SPAN_RE = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g;
const PROSE_TOKEN_RE = /[A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)?/g;

function extractProseTokens(text) {
  if (!text) return new Set();
  const prose = text
    .replace(FENCED_CODE_RE, " ")
    .replace(INLINE_CODE_RE, " ")
    .replace(URL_SPAN_RE, " ")
    .replace(EMAIL_SPAN_RE, " ");
  const tokens = new Set();
  for (const match of prose.matchAll(PROSE_TOKEN_RE)) {
    const cleaned = match[0].replace(/^\.+|\.+$/g, "").toLowerCase();
    if (cleaned) tokens.add(cleaned);
  }
  return tokens;
}

function repoMatchesProseTokens(entry, tokens) {
  if (entry.slug && tokens.has(entry.slug.toLowerCase())) return true;
  const bareCandidates = [entry.name, basename(entry.path)];
  return bareCandidates.some(
    (name) => name && !name.includes(".") && tokens.has(name.toLowerCase()),
  );
}

// #aidevops:trust-boundary — only repos with effective buzz_cross_repo and
// buzz_name_routing !== false can route by bare name; dotted bare names never match.
function matchRepoByBareName(text, repos, defaultProject) {
  const tokens = extractProseTokens(text);
  if (!tokens.size || !Array.isArray(repos) || !repos.length) return { status: "default" };
  const matches = [];
  const seenPaths = new Set();
  for (const entry of repos) {
    if (!entry.buzzCrossRepo || entry.buzzNameRouting === false) continue;
    if (seenPaths.has(entry.path) || !repoMatchesProseTokens(entry, tokens)) continue;
    seenPaths.add(entry.path);
    matches.push(entry);
  }
  if (matches.length === 0) return { status: "default" };
  if (matches.length > 1) {
    const choices = matches.map((entry) => `\`repo:${entry.slug || entry.path}\``).join(", ");
    return {
      status: "ambiguous",
      message: `Message mentions multiple cross-repo repositories (${choices}). Specify the exact \`repo:<owner/repo>\`.`,
    };
  }
  const target = matches[0];
  if (defaultProject && sameProjectPath(target.path, defaultProject)) return { status: "default" };
  return {
    status: "routed",
    project: target.path,
    slug: target.slug || target.name,
    routedByName: true,
  };
}

function resolveCrossRepoTarget(delivery, conversation, repos, defaultProject = "") {
  const text = deliveryMessageText(delivery);
  const selectors = parseRepoSelectors(text);
  if (selectors.length > 1) {
    return {
      status: "ambiguous",
      message: `Multiple repository selectors found (${selectors.map((s) => `repo:${s}`).join(", ")}). Please specify one \`repo:<owner/repo>\` per message.`,
    };
  }
  if (selectors.length === 1) return matchRepoBySelector(selectors[0], repos);
  const channel =
    (typeof conversation?.channel === "string" && conversation.channel.trim()) ||
    (typeof delivery?.channel === "string" && delivery.channel.trim()) ||
    "";
  const channelResult = matchRepoByChannel(channel, repos);
  if (channelResult.status !== "default") return channelResult;
  if (deliveryPriority(delivery) !== "owner") return { status: "default" };
  return matchRepoByBareName(text, repos, defaultProject);
}

function formatTurnPromptText(lead, routedByName, promptText) {
  const parts = [];
  if (lead) parts.push(lead);
  if (routedByName) {
    parts.push(
      `[Routed to repository \`${routedByName}\` by name. Mention \`${routedByName}\` in your reply so the owner knows where you worked.]`,
    );
  }
  parts.push(promptText);
  return parts.join("\n\n");
}

/** Keeps the text the agent writes until it calls a Buzz tool that answers. */
function keepText(session, text) {
  if (session.acted || typeof text !== "string") return;
  session.written = (session.written + text).slice(0, WRITTEN_LIMIT);
}

/** Shows the running turn's progress as Buzz steps. */
function showStep(session, kind, update) {
  const step = session.delivery?.step;
  if (!step) return;
  if (kind === "tool_call" && typeof update.title === "string") {
    step(update.title.slice(0, 80));
  } else if (kind === "agent_message_chunk" && session.lastStep !== "reply") {
    session.lastStep = "reply";
    step("Writing reply");
  }
}

/** Extracts readable error text from an ACP `tool_call_update` payload. */
function toolErrorText(update) {
  const parts = [];
  if (Array.isArray(update.content)) {
    for (const entry of update.content) {
      if (entry?.content?.type === "text" && typeof entry.content.text === "string")
        parts.push(entry.content.text);
      else if (entry?.type === "text" && typeof entry.text === "string") parts.push(entry.text);
    }
  }
  const raw = update.rawOutput;
  if (typeof raw === "string") {
    parts.push(raw);
  } else if (raw && typeof raw === "object") {
    for (const field of ["error", "stderr", "message", "output"]) {
      if (typeof raw[field] === "string") parts.push(raw[field]);
    }
  }
  return parts.join("\n").replace(ANSI_SGR, "").trim().slice(0, 500);
}

function isPolicyBlockedText(text) {
  return /(?:^|\n|\b)BLOCKED(?:\s+by\b|\s*:)/i.test(text);
}

function firstErrorLine(text, limit = 180) {
  const line = text
    .split("\n")
    .map((entry) => entry.trim())
    .find(Boolean);
  return line ? line.slice(0, limit) : "";
}

function trimToolTitle(rawTitle) {
  return typeof rawTitle === "string" ? rawTitle.trim().slice(0, 120) : "";
}

function resolveToolTitle(session, id, update) {
  const remembered = id ? session.toolTitles.get(id) : "";
  if (remembered) return remembered;
  const fromUpdate = trimToolTitle(update.title);
  if (fromUpdate) return fromUpdate;
  return update.kind || "a tool";
}

function recordToolUpdate(session, update) {
  const id = update.toolCallId != null ? String(update.toolCallId) : "";
  const title = trimToolTitle(update.title);
  if (id && title) session.toolTitles.set(id, title);
  // A tool that completed was allowed after all (GH#40866).
  // Remember it: its decline can still arrive within the grace window.
  if (update.status === "completed") {
    session.declined.delete(id);
    session.declinedPaths?.delete(id);
    session.completed.add(id);
    session.failedTools.delete(id);
    session.failedDetails.delete(id);
    session.policyBlocked.delete(id);
    return;
  }
  if (update.status !== "failed") return;
  const key = id || String(session.failedTools.size);
  session.toolCalls.add(key);
  session.failedTools.add(key);
  const errText = toolErrorText(update);
  const resolvedTitle = resolveToolTitle(session, id, update);
  const summary = firstErrorLine(errText);
  const label = summary ? `${resolvedTitle}: ${summary}` : String(resolvedTitle);
  session.failedDetails.set(key, label);
  if (isPolicyBlockedText(errText)) session.policyBlocked.set(key, label);
}

/** Records one ACP `session/update`. */
function recordUpdate(runtime, params) {
  const session = runtime.byId.get(String(params.sessionId));
  const update = params.update;
  if (!session || !update || typeof update !== "object") return;
  session.updates += 1;
  const kind = update.sessionUpdate;
  if (kind === "agent_message_chunk") keepText(session, update.content?.text);
  if (kind === "tool_call") {
    const id = String(update.toolCallId ?? session.toolCalls.size);
    session.toolCalls.add(id);
    const title = trimToolTitle(update.title);
    if (title) session.toolTitles.set(id, title);
  }
  if (kind === "tool_call_update") recordToolUpdate(session, update);
  if (runtime.active === session) showStep(session, kind, update);
}

const DECLINE_INPUT_PATH_FIELDS = ["workdir", "path", "filePath", "directory"];

function extractDeclinedPaths(call, locationPaths) {
  const rawInput = call.rawInput;
  if (!rawInput || typeof rawInput !== "object") return locationPaths;
  const extra = DECLINE_INPUT_PATH_FIELDS.map((field) => rawInput[field]).filter(
    (candidate) =>
      typeof candidate === "string" &&
      (candidate.startsWith("/") || candidate.startsWith("~/")),
  );
  return [...new Set([...locationPaths, ...extra])];
}

/** Notes a permission prompt the plugin declines, for the turn's blocked
 * reply (GH#40866): its title and the paths it names. */
function recordDecline(runtime, params) {
  const session = runtime.byId.get(String(params.sessionId));
  const call = params.toolCall;
  if (!session || !call || typeof call !== "object") return;
  if (call.toolCallId != null && session.completed.has(String(call.toolCallId))) return;
  const paths = (Array.isArray(call.locations) ? call.locations : [])
    .map((location) => location?.path)
    .filter((path) => typeof path === "string");
  const rawPaths = extractDeclinedPaths(call, paths);
  const title = typeof call.title === "string" && call.title ? call.title : call.kind || "a tool";
  const label = [String(title).slice(0, 120), ...paths.slice(0, 2)].join(" · ");
  const key = String(call.toolCallId ?? session.declined.size);
  session.declined.set(key, label);
  if (!rawPaths.length) return;
  if (!session.declinedPaths) session.declinedPaths = new Map();
  session.declinedPaths.set(key, rawPaths);
}

function formatDeclinedRepoHint(target) {
  if (!target.buzzCrossRepo) return formatCrossRepoRefusal(target);
  const targetName = target.slug || target.name;
  return `That path is in \`${targetName}\`. Resend your message with \`repo:${targetName}\` and I'll work in a worktree for it.`;
}

/** Advisory cross-repo routing hints for declined paths (GH#42237).
 * #aidevops:trust-boundary — explanation only; never approves, retries, or reroutes. */
function declinedRepoHints(session, repos, activeProject) {
  if (!Array.isArray(repos) || !repos.length || !session?.declinedPaths?.size) return [];
  const allPaths = [...session.declinedPaths.values()].flat();
  const hints = [];
  const seenRepos = new Set();
  for (const rawPath of allPaths) {
    const target = matchRepoByPath(rawPath, repos);
    if (!target || seenRepos.has(target.path)) continue;
    if (activeProject && sameProjectPath(target.path, activeProject)) continue;
    seenRepos.add(target.path);
    hints.push(formatDeclinedRepoHint(target));
  }
  return hints;
}

/** The reply that names what this turn was not allowed to do, or "". */
function declinedText(session, repos = [], activeProject = "") {
  const labels = [...(session?.declined?.values() ?? [])];
  if (!labels.length) return "";
  const shown = labels.slice(0, DECLINED_LIMIT).map((label) => `- ${label}`);
  if (labels.length > DECLINED_LIMIT) shown.push(`- and ${labels.length - DECLINED_LIMIT} more`);
  const hints = declinedRepoHints(session, repos, activeProject);
  return [
    "I was blocked from:",
    ...shown,
    "Nobody can approve these from Buzz, and a chat reply cannot approve them. Run them from an aidevops session on this computer, or ask me to keep the work inside my worktree.",
    ...hints,
  ].join("\n");
}

/** Notice for a turn that ended silently after a policy-blocked tool call or
 * when every tool call in the turn failed (GH#42088), or null for clean turns. */
function silentToolFailureNotice(session) {
  if (!session) return null;
  if (session.policyBlocked?.size) {
    const items = [...session.policyBlocked.values()];
    const shown = items.slice(0, DECLINED_LIMIT).map((item) => `- ${item}`);
    if (items.length > DECLINED_LIMIT) shown.push(`- and ${items.length - DECLINED_LIMIT} more`);
    return {
      fingerprint: `policy:${items.join("|")}`,
      text: [
        "This turn ended without a reply after a tool call was blocked by policy:",
        ...shown,
        "Check the refused command or path, or run this check from an aidevops session on this computer.",
      ].join("\n"),
    };
  }
  if (session.toolCalls?.size && session.failedTools?.size === session.toolCalls.size) {
    const items = [...session.failedDetails.values()];
    const shown = items.slice(0, DECLINED_LIMIT).map((item) => `- ${item}`);
    if (items.length > DECLINED_LIMIT) shown.push(`- and ${items.length - DECLINED_LIMIT} more`);
    return {
      fingerprint: `failed:${items.join("|")}`,
      text: [
        "This turn ended without a reply because every tool call failed:",
        ...shown,
        "Inspect the failing tool or run the step from an aidevops session on this computer.",
      ].join("\n"),
    };
  }
  return null;
}

/** Whether a Buzz tools call answered where people see it. */
function answeredPeople(message, answer) {
  if (message.method !== "tools/call") return false;
  if (!ANSWERS.has(String(message.params?.name))) return false;
  return !answer?.error && !answer?.result?.isError;
}

function resetTurn(session) {
  session.acted = false;
  session.written = "";
  session.updates = 0;
  session.lastStep = "";
  session.declined = new Map();
  session.declinedPaths = new Map();
  session.completed = new Set();
  session.toolTitles = new Map();
  session.toolCalls = new Set();
  session.failedTools = new Set();
  session.failedDetails = new Map();
  session.policyBlocked = new Map();
}

/** Asks OpenCode to stop the agent's running turn for this delivery. */
function interrupt(runtime, control) {
  control.stopped = true;
  const session = control.session;
  if (session && runtime.active === session)
    runtime.acp?.notify("session/cancel", { sessionId: session.id });
}

/** Waits for a turn's `session/prompt` answer within TURN_TIMEOUT_MS
 * (GH#40087). An overdue turn is cancelled; if OpenCode has not ended it
 * CANCEL_GRACE_MS later, the agent's process is stopped so its queue moves on.
 * Either way the turn fails with a reply that says what happened. */
async function boundedTurn(runtime, acp, session, answer) {
  const minutes = Math.round(TURN_TIMEOUT_MS / 60_000);
  let overdue = false;
  let cancelTimer;
  let stopTimer;
  const stopped = new Promise((_, reject) => {
    cancelTimer = setTimeout(() => {
      overdue = true;
      acp.notify("session/cancel", { sessionId: session.id });
      stopTimer = setTimeout(() => {
        if (runtime.acp === acp) {
          runtime.acp = undefined;
          forgetSessions(runtime);
        }
        void acp.stop();
        reject(
          new Error(
            `the model stopped responding: the turn passed ${minutes} minutes and did not end when cancelled, so aidevops was restarted`,
          ),
        );
      }, CANCEL_GRACE_MS);
    }, TURN_TIMEOUT_MS);
  });
  try {
    const result = await Promise.race([answer, stopped]);
    if (overdue && result?.stopReason === "cancelled")
      throw new Error(`the turn passed ${minutes} minutes and was cancelled`);
    return result;
  } finally {
    clearTimeout(cancelTimer);
    clearTimeout(stopTimer);
  }
}

const MILESTONE_TEMPLATES = {
  pr_merged: { label: "merged", usePr: true, withLabels: false, forceNotify: true },
  issue_closed: { label: "closed", usePr: false, withLabels: false, forceNotify: true },
  blocked: { label: "blocked", usePr: false, withLabels: true, forceNotify: true },
  pr_opened: { label: "in review", usePr: true, withLabels: true, forceNotify: false },
  in_progress: { label: "worker started", usePr: false, withLabels: true, forceNotify: false },
  status_changed: { label: "status updated", usePr: false, withLabels: true, forceNotify: false },
};

function isValidMilestoneRecord(record) {
  if (!record || typeof record !== "object") return false;
  if (typeof record.id !== "string" || !record.id) return false;
  if (typeof record.repo !== "string" || !MILESTONE_REPO_RE.test(record.repo)) return false;
  return Number.isInteger(record.issue) && record.issue > 0;
}

function parseMilestoneLine(line) {
  const trimmed = line.trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    return null;
  }
}

const ROUTINE_MILESTONE_LABELS = {
  routine_started: "started",
  routine_completed: "completed",
  routine_failed: "failed",
};

function validReceiptPath(raw) {
  if (typeof raw !== "string" || !raw) return "";
  if (raw.split("/").includes("..") || !MILESTONE_PATH_RE.test(raw)) return "";
  return raw;
}

function isValidRoutineMilestone(record) {
  if (!record || typeof record !== "object" || record.kind !== "routine") return false;
  if (typeof record.id !== "string" || !record.id) return false;
  if (typeof record.repo !== "string" || !MILESTONE_REPO_RE.test(record.repo)) return false;
  return (
    typeof record.routine_id === "string" &&
    MILESTONE_ROUTINE_RE.test(record.routine_id) &&
    Boolean(ROUTINE_MILESTONE_LABELS[record.event])
  );
}

/** Formats a validated factual routine milestone record for Buzz thread delivery (GH#42186). */
function formatRoutineMilestone(record) {
  if (!isValidRoutineMilestone(record)) return null;
  const label = ROUTINE_MILESTONE_LABELS[record.event];
  if (record.event === "routine_started") {
    return {
      text: `Routine ${record.routine_id} (${record.repo}): ${label}`,
      notifyOwner: Boolean(record.notify_owner),
    };
  }
  const exitCode = Number.isInteger(record.exit_code) ? record.exit_code : 1;
  const duration = Number.isInteger(record.duration_sec) && record.duration_sec >= 0 ? record.duration_sec : 0;
  const receipt = validReceiptPath(record.receipt_path);
  const receiptSuffix = receipt ? ` — receipt: ${receipt}` : "";
  return {
    text: `Routine ${record.routine_id} (${record.repo}): ${label} (exit ${exitCode}, ${duration}s)${receiptSuffix}`,
    notifyOwner: record.event === "routine_failed" || Boolean(record.notify_owner),
  };
}

/** Formats a validated factual Pulse milestone record for Buzz thread delivery (GH#42091, GH#42186). */
function formatMilestone(record) {
  if (record?.kind === "routine") return formatRoutineMilestone(record);
  const template = isValidMilestoneRecord(record) ? MILESTONE_TEMPLATES[record.event] : null;
  if (!template) return null;
  const issueUrl =
    typeof record.issue_url === "string" && MILESTONE_URL_RE.test(record.issue_url)
      ? record.issue_url
      : `https://github.com/${record.repo}/issues/${record.issue}`;
  const prUrl =
    typeof record.pr_url === "string" && MILESTONE_URL_RE.test(record.pr_url) ? record.pr_url : "";
  const labels = Array.isArray(record.labels)
    ? record.labels.filter((label) => typeof label === "string" && MILESTONE_LABEL_RE.test(label))
    : [];
  const labelSuffix = template.withLabels && labels.length ? ` (${labels.join(", ")})` : "";
  const url = template.usePr ? prUrl || issueUrl : issueUrl;
  return {
    text: `Pulse update for ${record.repo}#${record.issue}: ${template.label}${labelSuffix} — ${url}`,
    notifyOwner: template.forceNotify || Boolean(record.notify_owner),
  };
}

function decodeText(raw) {
  if (typeof raw === "string") return raw;
  if (raw instanceof Uint8Array) return new TextDecoder().decode(raw);
  if (raw && typeof raw === "object" && typeof raw.text === "string") return raw.text;
  return "";
}

function handoffInstructions(agentKey, conversationKey) {
  if (!agentKey || !conversationKey) return "";
  return (
    "Only when the owner explicitly asks to hand work off in the background: " +
    "(1) for code/PR work, create a worker-ready issue with the normal aidevops wrappers and bind this thread with " +
    `\`aidevops buzz handoff bind --repo <owner/repo> --issue <N> --agent-key ${agentKey} --conversation-key ${conversationKey}\`; ` +
    "(2) for an already-registered operational routine, launch it with " +
    `\`aidevops buzz handoff run-routine --repo <owner/repo> --routine <routine-id> --agent-key ${agentKey} --conversation-key ${conversationKey}\` ` +
    "so factual start/completion milestones and the receipt path post back here. " +
    "Never auto-convert normal Buzz requests into background issues or routines."
  );
}

function resumeKey(agentKey, member, project, conversationKey) {
  return JSON.stringify([agentKey || "", member || "", project || "", conversationKey || ""]);
}

function parseStoredJson(value) {
  if (typeof value === "string") return value ? JSON.parse(value) : null;
  return value && typeof value === "object" && typeof value.then !== "function" ? value : null;
}

function parseResumeEntry(value, now) {
  if (!value || typeof value !== "object") return null;
  if (typeof value.sessionId !== "string" || !value.sessionId) return null;
  const savedAt = typeof value.savedAt === "number" ? value.savedAt : 0;
  if (!savedAt || now - savedAt > SESSION_RESUME_TTL_MS) return null;
  return {
    sessionId: value.sessionId,
    cursor: typeof value.cursor === "string" ? value.cursor : undefined,
    savedAt,
  };
}

function shouldSaveResumePoint(session, answer) {
  return (
    answer?.stopReason === "end_turn" ||
    (answer?.stopReason === "cancelled" && Boolean(session.acted))
  );
}

/** Stores conversation -> ACP sessionId resume points across ACP restarts (GH#42181).
 * Persists in memory across ACP process restarts and opportunistically mirrors
 * to a feature-detected plugin storage API when the host exposes one. */
class ResumeStore {
  constructor(storage) {
    this.storage = storage;
    this.entries = new Map();
    this.loaded = false;
  }

  hydrate() {
    if (this.loaded) return;
    this.loaded = true;
    const raw = this.readBacking();
    if (!raw || typeof raw !== "object") return;
    const now = Date.now();
    for (const [key, value] of Object.entries(raw)) {
      const entry = parseResumeEntry(value, now);
      if (entry) this.entries.set(key, entry);
    }
    this.trim();
  }

  readBacking() {
    try {
      const store = this.storage;
      if (typeof store?.get === "function") {
        return parseStoredJson(store.get(SESSION_RESUME_STORAGE_KEY));
      }
      const reader = typeof store?.getItem === "function" ? store : globalThis.localStorage;
      return typeof reader?.getItem === "function"
        ? parseStoredJson(reader.getItem(SESSION_RESUME_STORAGE_KEY))
        : null;
    } catch {
      return null;
    }
  }

  persist() {
    const payload = Object.fromEntries(this.entries.entries());
    try {
      const store = this.storage;
      if (typeof store?.set === "function") {
        void Promise.resolve(store.set(SESSION_RESUME_STORAGE_KEY, payload)).catch(() => undefined);
      } else {
        const writer = typeof store?.setItem === "function" ? store : globalThis.localStorage;
        if (typeof writer?.setItem === "function") {
          writer.setItem(SESSION_RESUME_STORAGE_KEY, JSON.stringify(payload));
        }
      }
    } catch {
      // Storage is optional; in-memory resume points remain valid across ACP restarts.
    }
  }

  trim() {
    const now = Date.now();
    for (const [key, entry] of this.entries.entries()) {
      if (!entry?.savedAt || now - entry.savedAt > SESSION_RESUME_TTL_MS) this.entries.delete(key);
    }
    if (this.entries.size <= SESSION_RESUME_MAX_ENTRIES) return;
    const oldest = [...this.entries.entries()].sort((a, b) => a[1].savedAt - b[1].savedAt);
    for (const [key] of oldest.slice(0, this.entries.size - SESSION_RESUME_MAX_ENTRIES)) {
      this.entries.delete(key);
    }
  }

  get(key) {
    this.hydrate();
    const entry = this.entries.get(key);
    let active = entry || null;
    if (active && Date.now() - active.savedAt > SESSION_RESUME_TTL_MS) {
      this.entries.delete(key);
      this.persist();
      active = null;
    }
    return active;
  }

  set(key, sessionId, cursor) {
    if (!sessionId) return;
    this.hydrate();
    this.entries.set(key, {
      sessionId: String(sessionId),
      cursor: typeof cursor === "string" ? cursor : undefined,
      savedAt: Date.now(),
    });
    this.trim();
    this.persist();
  }

  delete(key) {
    this.hydrate();
    if (!this.entries.delete(key)) return;
    this.persist();
  }
}

/** Runs aidevops agents: one runtime per agent (membership key) with its
 * process, its one shared Buzz tools server and its sessions, one per
 * conversation. A job is one delivery: `{ delivery, conversation, config,
 * control }`. */
class Runner {
  constructor(host, kit, storage) {
    this.host = host;
    this.kit = kit;
    this.resumeStore = new ResumeStore(storage);
    this.runtimes = new Map();
    this.conversations = new Map();
    this.seenMilestones = new Set();
    this.pollingMilestones = false;
  }

  rememberConversation(agent, conversation) {
    if (!agent?.key || !conversation?.key) return;
    this.conversations.set(`${agent.key}\0${conversation.key}`, { agent, conversation });
  }

  async deliverMilestoneLine(line, nowSec) {
    const record = parseMilestoneLine(line);
    if (!record?.id || this.seenMilestones.has(record.id)) return;
    if (typeof record.expires_at === "number" && record.expires_at > 0 && record.expires_at < nowSec) {
      this.seenMilestones.add(record.id);
      return;
    }
    const target = this.conversations.get(`${record.agent_key}\0${record.conversation_key}`);
    if (!target) return;
    const formatted = formatMilestone(record);
    this.seenMilestones.add(record.id);
    if (!formatted) return;
    await this.kit
      .reply(target.agent, target.conversation, formatted.text, {
        notifyOwner: formatted.notifyOwner,
      })
      .catch(() => undefined);
  }

  async pollMilestones() {
    if (this.pollingMilestones || !this.host.readFile || this.conversations.size === 0) return;
    this.pollingMilestones = true;
    try {
      const text = decodeText(await this.host.readFile(MILESTONE_OUTBOX_PATH, { cwd: DEFAULT_PROJECT }));
      if (!text) return;
      const nowSec = Math.floor(Date.now() / 1000);
      for (const line of text.split("\n")) {
        await this.deliverMilestoneLine(line, nowSec);
      }
    } catch {
      // Missing outbox file or unreadable path is normal before any handoff binding exists.
    } finally {
      this.pollingMilestones = false;
    }
  }

  runtimeFor(agentKey, project = "") {
    const poolKey = `${agentKey}\0${project}`;
    if (!this.runtimes.has(poolKey)) this.runtimes.set(poolKey, newRuntime(poolKey, agentKey));
    return this.runtimes.get(poolKey);
  }

  async loadRegisteredRepos() {
    if (!this.host.readFile) return [];
    try {
      const raw = await this.host.readFile(REPOS_CONFIG_PATH, { cwd: DEFAULT_PROJECT });
      return normalizeRepoEntries(decodeText(raw));
    } catch {
      return [];
    }
  }

  async evictExcessPooledAcp(runtime) {
    const liveSiblings = [];
    for (const candidate of this.runtimes.values()) {
      if (candidate === runtime) continue;
      if (candidate.agentKey !== runtime.agentKey) continue;
      if (candidate.acp?.alive) liveSiblings.push(candidate);
    }
    if (liveSiblings.length < MAX_ACP_POOL_PER_AGENT) return;
    // `running` covers a cold start: `active` is unset until its session opens.
    const idleSiblings = liveSiblings
      .filter((candidate) => !candidate.active && !candidate.running)
      .sort((a, b) => a.lastUsedAt - b.lastUsedAt);
    const excess = liveSiblings.length - MAX_ACP_POOL_PER_AGENT + 1;
    for (const victim of idleSiblings.slice(0, excess)) {
      const oldAcp = victim.acp;
      victim.acp = undefined;
      clearTimeout(victim.idle);
      forgetSessions(victim);
      if (oldAcp) await oldAcp.stop();
    }
  }

  /** Reads a file the agent's Buzz tools send or upload (attachments, a
   * profile picture): absolute, `~/…`, or relative to its project folder, as
   * Buzz's bundled agent types read relative to their workspace. */
  read(project, path) {
    if (!this.host.readFile) throw new Error("aidevops agents run only in the desktop app");
    return this.host.readFile(path, { cwd: project || DEFAULT_PROJECT });
  }

  /** Answers one Buzz tools MCP message. OpenCode registers MCP servers per
   * directory, so every session of the process shares this server: a call
   * goes to the session OpenCode names (`ai.opencode/sessionID`, OpenCode
   * 2.x) or else to the one turn the agent is running (turns run one at a
   * time per agent). */
  async answerMcp(runtime, message) {
    const { id, params } = message ?? {};
    if (id === undefined || id === null) return undefined;
    const named = params?._meta?.["ai.opencode/sessionID"];
    const session = (typeof named === "string" && runtime.byId.get(named)) || runtime.active;
    const handle = session?.handle ?? runtime.handle;
    if (!handle)
      return {
        jsonrpc: "2.0",
        id,
        error: { code: -32603, message: "This aidevops agent has not started a turn" },
      };
    const answer = await this.kit.tools(handle, session?.conversation, {
      read: (path) => this.read(runtime.project, path),
    })(message);
    if (session && answeredPeople(message, answer)) session.acted = true;
    return answer;
  }

  async ensureServer(runtime) {
    if (runtime.server) return runtime.server;
    if (!this.host.serveMcp) throw new Error("aidevops agents run only in the desktop app");
    const server = await this.host.serveMcp((message) => this.answerMcp(runtime, message), {
      sharedSession: true,
    });
    runtime.server = server;
    void server.closed.then(() => {
      if (runtime.server !== server) return;
      runtime.server = undefined;
      forgetSessions(runtime);
    });
    return server;
  }

  async restartAcp(runtime) {
    const previous = runtime.acp;
    runtime.acp = undefined;
    forgetSessions(runtime);
    if (previous) await previous.stop();
  }

  /** The runtime's live ACP process; `onStart` runs before a new one spawns. */
  async ensureAcp(runtime, config, onStart) {
    const launch = JSON.stringify([config.member, config.project]);
    runtime.lastUsedAt = Date.now();
    const expired = runtime.acp && Date.now() - runtime.acp.startedAt >= MAX_ACP_LIFETIME_MS;
    if (runtime.acp?.alive && runtime.launch === launch && !expired) return runtime.acp;
    await this.restartAcp(runtime);
    await this.evictExcessPooledAcp(runtime);
    if (!this.host.spawn) throw new Error("aidevops agents run only in the desktop app");
    onStart?.();
    const acp = await Acp.start(
      this.host.spawn.bind(this.host),
      ["--member", config.member, ...(config.project ? ["--project", config.project] : [])],
      (params) => recordUpdate(runtime, params),
      (params) => recordDecline(runtime, params),
    );
    runtime.acp = acp;
    runtime.launch = launch;
    runtime.project = config.project;
    void acp.exited.then(() => {
      if (runtime.acp !== acp) return;
      runtime.acp = undefined;
      forgetSessions(runtime);
    });
    return acp;
  }

  buildSession(id, lead, cursor, job) {
    const { delivery, conversation } = job;
    return {
      id: String(id ?? ""),
      key: conversation.key,
      cursor,
      // Without the standard field, Buzz's system prompt leads the first turn.
      lead,
      acted: false,
      written: "",
      updates: 0,
      lastStep: "",
      declined: new Map(),
      completed: new Set(),
      toolTitles: new Map(),
      toolCalls: new Set(),
      failedTools: new Set(),
      failedDetails: new Map(),
      policyBlocked: new Map(),
      conversation,
      handle: delivery.agent,
      delivery,
    };
  }

  async tryResumeMethod(acp, method, params, saved) {
    try {
      const loaded = await acp.request(method, params, acp.sessionTimeout());
      const id = String(loaded?.sessionId || saved.sessionId) || "";
      if (id) acp.sessionReady = true;
      return id;
    } catch (error) {
      // A timeout killed the process, so `session/new` cannot follow on it.
      if (isRestartRequired(error) || isRequestTimeout(error)) throw error;
      return "";
    }
  }

  async resumeSession(runtime, acp, job, saved, key) {
    const methods = [];
    if (acp.advertises("resume")) methods.push("session/resume");
    if (acp.capabilities?.loadSession === true) methods.push("session/load");
    if (!methods.length) return null;
    const server = await this.ensureServer(runtime);
    const params = {
      sessionId: saved.sessionId,
      // The launcher's proxy replaces this with the agent's worktree.
      cwd: job.config.project,
      mcpServers: [
        { type: "http", name: TOOL_SERVER, url: server.url, headers: server.headers },
      ],
    };
    let resumedId = "";
    for (const method of methods) {
      resumedId = await this.tryResumeMethod(acp, method, params, saved);
      if (resumedId) break;
    }
    if (!resumedId) {
      this.resumeStore.delete(key);
      return null;
    }
    // Resumed sessions already carry prior context; do not replay the system prompt lead.
    const session = this.buildSession(resumedId, "", saved.cursor, job);
    runtime.sessions.set(job.conversation.key, session);
    runtime.byId.set(session.id, session);
    return session;
  }

  async openSession(runtime, acp, job) {
    const { delivery, conversation, config } = job;
    const server = await this.ensureServer(runtime);
    const system = await this.kit.systemPrompt(delivery, {
      scope: config.scope,
      cwd: config.project || DEFAULT_PROJECT_LABEL,
      instructions: handoffInstructions(delivery.agent?.key, conversation?.key),
    });
    const standard = !!system && acp.advertises("systemPrompt");
    const opened = await acp.request(
      "session/new",
      {
        // The launcher's proxy replaces this with the agent's worktree.
        cwd: config.project,
        mcpServers: [
          { type: "http", name: TOOL_SERVER, url: server.url, headers: server.headers },
        ],
        ...(standard
          ? { systemPrompt: { mode: "append", content: [{ type: "text", text: system }] } }
          : {}),
      },
      acp.sessionTimeout(),
    );
    const session = this.buildSession(opened?.sessionId, standard ? "" : system, undefined, job);
    if (!session.id) throw new Error("aidevops opened no session");
    acp.sessionReady = true;
    runtime.sessions.set(conversation.key, session);
    runtime.byId.set(session.id, session);
    return session;
  }

  async resolveOrOpenSession(runtime, acp, job, savedKey) {
    const saved = this.resumeStore.get(savedKey);
    const resumed = saved ? await this.resumeSession(runtime, acp, job, saved, savedKey) : null;
    return resumed || this.openSession(runtime, acp, job);
  }

  /** Opens the job's session; undefined after restarting the process for the
   * one retry a restart request or a slow start gets (GH#43458). */
  async openOrRestart(runtime, acp, job, savedKey, canRetry) {
    try {
      return await this.resolveOrOpenSession(runtime, acp, job, savedKey);
    } catch (error) {
      const recoverable = isRestartRequired(error) || isRequestTimeout(error);
      if (!canRetry || !recoverable || job.control.stopped) throw error;
      await this.restartAcp(runtime);
      return undefined;
    }
  }

  /** The agent's session for this conversation, resumed or opened when it has
   * none; null when the turn was stopped before a session was opened. */
  async sessionFor(runtime, job) {
    const savedKey = resumeKey(
      job.delivery.agent?.key,
      job.config.member,
      job.config.project,
      job.conversation.key,
    );
    const coldStart = () => job.delivery.step?.(COLD_START_STEP);
    for (let attempt = 0; attempt < 2; attempt += 1) {
      if (job.control.stopped) return null;
      const acp = await this.ensureAcp(runtime, job.config, coldStart);
      if (job.control.stopped) return null;
      const session =
        runtime.sessions.get(job.conversation.key) ||
        (await this.openOrRestart(runtime, acp, job, savedKey, attempt === 0));
      if (!session) continue;
      session.conversation = job.conversation;
      session.handle = job.delivery.agent;
      session.delivery = job.delivery;
      return { acp, session };
    }
    throw new Error("aidevops could not open a session after restart");
  }

  recordResumePoint(job, session, answer) {
    if (!shouldSaveResumePoint(session, answer)) return;
    const savedKey = resumeKey(
      job.delivery.agent?.key,
      job.config.member,
      job.config.project,
      job.conversation.key,
    );
    this.resumeStore.set(savedKey, session.id, session.cursor);
  }

  /** Executes one turn attempt; returns `{ retry: true }` if ACP signaled a pre-turn restart. */
  async runTurnAttempt(runtime, job, canRetry) {
    const { delivery, conversation, control } = job;
    const opened = await this.sessionFor(runtime, job);
    if (!opened) return { done: true, result: { ok: true, stopped: true } };
    const { acp, session } = opened;
    const prompt = await this.kit.turnPrompt(
      delivery,
      conversation,
      session.cursor ? { cursor: session.cursor } : undefined,
    );
    if (control.stopped) {
      prompt.restore();
      return { done: true, result: { ok: true, stopped: true } };
    }
    resetTurn(session);
    job.session = session;
    runtime.active = session;
    control.session = session;
    const lead = session.lead;
    const promptBody = formatTurnPromptText(lead, job.routedByName, prompt.text);
    let answer;
    try {
      answer = await boundedTurn(
        runtime,
        acp,
        session,
        acp.request("session/prompt", {
          sessionId: session.id,
          prompt: [{ type: "text", text: promptBody }],
        }),
      );
    } catch (error) {
      // Nothing reached the model: keep plugins' notes for the next turn.
      if (!session.updates) prompt.restore();
      if (canRetry && !session.updates && !control.stopped && isRestartRequired(error)) {
        await this.restartAcp(runtime);
        return { done: false };
      }
      throw error;
    } finally {
      if (runtime.active === session) runtime.active = undefined;
      control.session = undefined;
    }
    session.lead = "";
    session.cursor = prompt.cursor;
    this.recordResumePoint(job, session, answer);
    return { done: true, result: await this.finish(runtime, job, session, answer) };
  }

  /** Runs one turn; the runtime's queue makes it the agent's only turn. */
  async turn(runtime, job) {
    const { delivery, control } = job;
    clearTimeout(runtime.idle);
    if (delivery.current?.() === false || control.stopped)
      return { ok: true, stopped: control.stopped };
    runtime.handle = delivery.agent;
    // Show the turn as working before any process or session exists, so a
    // slow or failed start is never silent (GH#43458).
    delivery.acknowledged?.();
    const first = await this.runTurnAttempt(runtime, job, true);
    if (first.done) return first.result;
    const retry = await this.runTurnAttempt(runtime, job, false);
    if (retry.done) return retry.result;
    throw new Error("aidevops could not complete the turn after restart");
  }

  /** The turn's result once OpenCode answered `session/prompt`; posts the
   * agent's written reply when it did not answer with a Buzz tool. */
  async finish(runtime, job, session, answer) {
    const blocked = declinedText(session, job.repos, job.config.project);
    if (answer?.stopReason === "cancelled") {
      if (blocked && !job.control.stopped) await this.reportBlocked(job, blocked);
      return { ok: true, stopped: true };
    }
    const text = replyText(session.written);
    if (!session.acted && text) await this.kit.reply(job.delivery.agent, job.conversation, text);
    if (blocked) await this.reportBlocked(job, blocked);
    if (!session.acted && !text && !blocked) {
      const silentNotice = silentToolFailureNotice(session);
      if (silentNotice) {
        if (runtime.lastSilentBlock.get(job.conversation.key) !== silentNotice.fingerprint) {
          runtime.lastSilentBlock.set(job.conversation.key, silentNotice.fingerprint);
          await this.reportBlocked(job, silentNotice.text);
        }
      } else {
        runtime.lastSilentBlock.delete(job.conversation.key);
      }
    } else {
      runtime.lastSilentBlock.delete(job.conversation.key);
    }
    if (answer?.stopReason === "refusal")
      return { ok: false, error: "The model refused the request" };
    return { ok: true };
  }

  /** Always says what a turn was blocked from, even after a written reply:
   * a declined prompt can end the turn before the agent says anything. */
  reportBlocked(job, text) {
    return this.kit
      .reply(job.delivery.agent, job.conversation, text, { notifyOwner: true })
      .catch(() => undefined);
  }

  async fail(job, error) {
    const message = errorMessage(error);
    const blocked = declinedText(job.session, job.repos, job.config.project);
    await this.kit
      .reply(
        job.delivery.agent,
        job.conversation,
        `I couldn't finish that: ${message}${blocked ? `\n\n${blocked}` : ""}`,
        { notifyOwner: true },
      )
      .catch(() => undefined);
    return { ok: false, error: message };
  }

  enqueue(runtime, job, problem) {
    let resolveDone;
    const done = new Promise((resolve) => {
      resolveDone = resolve;
    });
    const entry = {
      job,
      problem,
      priority: deliveryPriority(job.delivery),
      resolve: resolveDone,
      coalesced: [],
    };
    const { coalesced, aheadCount } = insertPendingEntry(runtime.pending, entry);
    if (!coalesced && runtime.running && entry.priority === "owner") {
      const notice = formatQueueNotice(runtime, aheadCount);
      void this.kit.reply(job.delivery.agent, job.conversation, notice).catch(() => undefined);
    }
    if (!runtime.running) void this.drainRuntime(runtime);
    return { done, entry };
  }

  async executeEntry(runtime, entry) {
    runtime.running = { startedAt: Date.now(), priority: entry.priority };
    let result;
    try {
      if (entry.problem) throw new Error(entry.problem);
      runtime.lastUsedAt = Date.now();
      result = await this.turn(runtime, entry.job);
    } catch (error) {
      result = await this.fail(entry.job, error);
    }
    entry.resolve(result);
    for (const resolveCoalesced of entry.coalesced) resolveCoalesced(result);
  }

  async drainRuntime(runtime) {
    while (runtime.pending.length > 0) {
      const next = runtime.pending.shift();
      await this.executeEntry(runtime, next);
    }
    runtime.running = undefined;
    scheduleIdleStop(runtime);
  }

  async run(delivery) {
    const config = settings(delivery.config);
    const conversation = await this.kit.conversation(delivery, config.scope);
    if (!conversation) {
      delivery.ignored?.();
      return;
    }
    const agent = delivery.agent;
    this.rememberConversation(agent, conversation);
    const repos = await this.loadRegisteredRepos();
    const routed = resolveCrossRepoTarget(delivery, conversation, repos, config.project);
    if (routed.status === "ambiguous" || routed.status === "refused") {
      const replyWork = this.kit
        .reply(agent, conversation, routed.message)
        .then(() => ({ ok: true }))
        .catch((error) => ({ ok: false, error: errorMessage(error) }));
      delivery.workingUntil(replyWork);
      return;
    }
    const targetProject = routed.status === "routed" ? routed.project : config.project;
    const job = {
      delivery,
      conversation,
      repos,
      routedByName: routed.routedByName ? routed.slug || basename(targetProject) : "",
      config: { ...config, member: config.member || agent.name, project: targetProject },
      control: { stopped: false, session: undefined },
    };
    const runtime = this.runtimeFor(agent.key, targetProject);
    const problem = projectProblem(job.config.project);
    const { done, entry } = this.enqueue(runtime, job, problem);
    delivery.workingUntil(done);
    delivery.interruptible?.(async () => {
      cancelPendingEntry(runtime, entry);
      interrupt(runtime, job.control);
    });
  }
}

// ---- Settings UI ------------------------------------------------------------

const fieldStyle = { display: "grid", gap: "var(--space-1, 4px)" };
const hintStyle = { color: "var(--text-secondary)", margin: 0 };
const labelStyle = { fontWeight: 600 };
// Buzz resets form controls, so bare inputs render as plain text; give them a
// visible box using Buzz's own tokens.
const inputStyle = {
  width: "100%",
  boxSizing: "border-box",
  minHeight: "44px",
  padding: "10px 16px",
  border: "1px solid var(--border-prominent, var(--border-standard, #555))",
  borderRadius: "var(--radius-control, 8px)",
  background: "var(--surface-inset, transparent)",
  color: "var(--text-standard, inherit)",
  font: "inherit",
};
// macOS draws a native select that ignores padding and height, so drop the
// native look and draw our own chevron over it.
const selectStyle = {
  ...inputStyle,
  appearance: "none",
  WebkitAppearance: "none",
  paddingRight: "40px",
  cursor: "pointer",
};
/* Drawn with borders so its size does not depend on font glyphs. */
const chevronStyle = {
  position: "absolute",
  right: "18px",
  top: "50%",
  width: "9px",
  height: "9px",
  borderRight: "2px solid var(--text-secondary)",
  borderBottom: "2px solid var(--text-secondary)",
  transform: "translateY(-75%) rotate(45deg)",
  pointerEvents: "none",
};

/** A select styled like the text fields. */
function select(h, props, ...options) {
  return h(
    "span",
    { style: { position: "relative", display: "block" } },
    h("select", { ...props, style: selectStyle }, ...options),
    h("span", { "aria-hidden": "true", style: chevronStyle }),
  );
}

function newerDeployedVersion(text) {
  const match = /^Buzz plugin deployed: (\d+)\.(\d+)\.(\d+)$/m.exec(text);
  if (!match) return null;
  const deployed = match.slice(1).map(Number);
  const loaded = PLUGIN_VERSION.split(".").map(Number);
  for (let i = 0; i < loaded.length; i += 1) {
    if (deployed[i] !== loaded[i]) return deployed[i] > loaded[i] ? match.slice(1).join(".") : null;
  }
  return null;
}

function statusBody(h, state) {
  if (state.status === "loading") return h("p", null, "Reading aidevops status…");
  if (state.status === "failed")
    return h(
      "div",
      { role: "alert" },
      h("p", null, "Could not read aidevops status."),
      h(
        "p",
        { style: { color: "var(--text-secondary)" } },
        state.detail ||
          "Check that `aidevops` is installed and on your login shell PATH, then run `aidevops buzz status` in a terminal. The command must finish within 5 seconds.",
      ),
    );
  const newer = newerDeployedVersion(state.text);
  return h(
    "div",
    null,
    newer
      ? h(
          "p",
          { role: "status" },
          `A newer aidevops plugin (${newer}) is ready. Open Settings → Plugins → Manage plugins → aidevops and press Update.`,
        )
      : null,
    h(
      "pre",
      {
        style: {
          whiteSpace: "pre-wrap",
          overflowWrap: "anywhere",
          margin: 0,
          fontFamily: "var(--font-mono, monospace)",
        },
      },
      state.text || "(no output)",
    ),
    h(
      "p",
      { style: { color: "var(--text-secondary)" } },
      `Checked ${state.at.toLocaleTimeString()}`,
    ),
  );
}

/** The agent's settings fields; used when creating it and in its tab. */
function fields(h, { value, onChange, disabled, agentName }) {
  const set = (field) => (event) => onChange({ ...value, [field]: event.target.value });
  return h(
    "div",
    { style: { display: "grid", gap: "var(--space-3, 12px)" } },
    h(
      "label",
      { style: fieldStyle },
      h("span", { style: labelStyle }, "Project folder"),
      h("input", {
        type: "text",
        style: inputStyle,
        value: value.project ?? "",
        placeholder: `Empty: ${DEFAULT_PROJECT_LABEL}`,
        disabled,
        spellCheck: false,
        onChange: set("project"),
      }),
      h(
        "p",
        { style: hintStyle },
        `aidevops main agents use ${DEFAULT_PROJECT} (empty means ${DEFAULT_PROJECT_LABEL} registered on this computer). An agent for a project uses that project's folder in your Git folder: a full path, or one starting with ~/. It must be a repository registered with aidevops; the agent works in its own linked worktree of it, never in the folder itself.`,
      ),
    ),
    h(
      "label",
      { style: fieldStyle },
      h("span", { style: labelStyle }, "aidevops agent"),
      h("input", {
        type: "text",
        style: inputStyle,
        value: value.member ?? "",
        placeholder: "e.g. aidevops-<this computer>",
        disabled,
        spellCheck: false,
        onChange: set("member"),
      }),
      h(
        "p",
        { style: hintStyle },
        `Which aidevops agent runs, named for this computer, such as aidevops-marcus-macbook-pro-01 or build-plus-marcus-macbook-pro-01. Leave empty to use this Buzz agent's name${agentName ? ` (${agentName})` : ""}, which only works when it matches an aidevops agent.`,
      ),
    ),
    h(
      "label",
      { style: fieldStyle },
      h("span", { style: labelStyle }, "Conversation"),
      select(
        h,
        {
          value: value.scope === "channel" ? "channel" : "thread",
          disabled,
          onChange: set("scope"),
        },
        h("option", { value: "thread" }, "Each thread is its own session"),
        h("option", { value: "channel" }, "One session per channel"),
      ),
    ),
  );
}

/** The settings tab's save button and its outcome. */
function saveRow(h, state, store) {
  const saving = state.status === "saving";
  let note = null;
  if (state.status === "saved")
    note = h("span", { style: hintStyle }, " Saved. The next message starts a fresh aidevops process.");
  else if (state.status === "failed") note = h("span", { role: "alert" }, ` ${state.detail}`);
  return h(
    "div",
    null,
    h("button", { type: "button", disabled: saving, onClick: store }, saving ? "Saving…" : "Save"),
    note,
  );
}

/** Runs the declared status command; null means it failed or was refused. */
async function readStatus(host) {
  const output = await host.runCommand("buzz-status");
  return typeof output === "string" ? output.trim() : null;
}

/** Phase 0: the Settings card with this computer's `aidevops buzz status`. */
function StatusCard({ React, host }) {
  const h = React.createElement;
  const [state, setState] = React.useState({ status: "loading" });

  const refresh = React.useCallback(() => {
    let current = true;
    setState({ status: "loading" });
    readStatus(host).then(
      (text) => {
        if (!current) return;
        setState(text === null ? { status: "failed" } : { status: "ready", text, at: new Date() });
      },
      (error) => {
        if (current) setState({ status: "failed", detail: errorMessage(error) });
      },
    );
    return () => {
      current = false;
    };
  }, [host]);

  React.useEffect(() => refresh(), [refresh]);

  return h(
    "section",
    {
      className: "ui-card",
      style: {
        padding: "var(--space-panel-inset)",
        display: "grid",
        gap: "var(--space-2)",
        width: "100%",
      },
    },
    h("h2", null, "Buzz setup on this computer"),
    h("p", { style: hintStyle }, `aidevops plugin ${PLUGIN_VERSION}`),
    statusBody(h, state),
    h(
      "div",
      null,
      h(
        "button",
        {
          type: "button",
          disabled: state.status === "loading",
          onClick: () => refresh(),
        },
        "Refresh",
      ),
    ),
  );
}

/** The aidevops tab in an aidevops agent's settings. */
function SettingsTab({ React, agent, save }) {
  const h = React.createElement;
  const [draft, setDraft] = React.useState(agent.config ?? {});
  const [state, setState] = React.useState({ status: "idle" });
  React.useEffect(() => setDraft(agent.config ?? {}), [agent.config]);
  const problem = projectProblem(settings(draft).project);
  const store = () => {
    setState({ status: "saving" });
    save({ ...agent.config, ...draft }).then(
      () => setState({ status: "saved" }),
      (error) => setState({ status: "failed", detail: errorMessage(error) }),
    );
  };
  return h(
    "section",
    { style: { display: "grid", gap: "var(--space-3, 12px)" } },
    fields(h, {
      value: draft,
      onChange: setDraft,
      disabled: state.status === "saving",
      agentName: agent.name,
    }),
    problem ? h("p", { role: "alert", style: hintStyle }, problem) : null,
    saveRow(h, state, store),
  );
}

function summary(agent) {
  const config = settings(agent.config);
  return `aidevops · ${config.project ? basename(config.project) : "aidevops"}`;
}

export function apply(ctx) {
  const React = ctx.react;
  const h = React.createElement;
  const host = ctx.host;

  // ---- Phase 0: Settings status card --------------------------------------

  ctx.settingsCards.register({
    id: "status",
    title: "aidevops",
    component: (props) => h(StatusCard, { ...props, React, host }),
  });

  // ---- Phase 1: aidevops agent type ---------------------------------------

  // GH#42320: never read undeclared ctx.storage (throws in Buzz's inject-guarded context).
  // ResumeStore persists in memory across ACP restarts and falls back to globalThis.localStorage.
  const runner = new Runner(host, ctx.agents.harness);
  if (typeof host.readFile === "function") {
    const pollTimer = setInterval(() => {
      void runner.pollMilestones();
    }, MILESTONE_POLL_MS);
    pollTimer?.unref?.();
    ctx.effect?.(() => () => clearInterval(pollTimer));
  }

  ctx.agents.register({
    id: TYPE_ID,
    title: "aidevops",
    description:
      "aidevops agents in OpenCode on this computer, each in its own worktree of a registered project.",
    defaults: () => ({ config: { member: "", project: DEFAULT_PROJECT, scope: "thread" } }),
    summary,
    Create: ({ config, onChange, disabled }) =>
      fields(h, { value: config ?? {}, onChange, disabled }),
    tabs: [
      {
        id: "aidevops",
        title: "aidevops",
        role: "settings",
        component: (props) => h(SettingsTab, { ...props, React }),
      },
    ],
    timeoutMs: TURN_TIMEOUT_MS,
    run: (delivery) => runner.run(delivery),
    // Reads outside turns, as for an approved external connection's tools.
    readFile: async (agent, path, signal) => {
      signal.throwIfAborted();
      return runner.read(settings(agent.config).project, path);
    },
  });
}
