// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#41002: room for adaptive thinking at high effort.
//
// OpenCode clamps every request to 32K output tokens (ProviderTransform
// OUTPUT_TOKEN_MAX). Budget-style thinking variants add their budget on top,
// but adaptive variants (`thinking: {type: "adaptive"}` + effort) do not, so
// thinking and the visible reply share 32K. Claude Fable 5.2 at `xhigh` can
// spend all of it on thinking; the step ends with finish "length", no text and
// no tool call, and the session goes idle until someone types "continue".
//
// This raises `maxOutputTokens` in the chat.params hook for those requests
// only. It does not use OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX, which also
// moves compaction thresholds. Compaction requests are left alone, and the
// raise never exceeds the window space above the compaction input ceiling, so
// input plus output still fits the model's context window.
//
// Settings: AIDEVOPS_REASONING_OUTPUT_TOKENS (default 64000; 0 disables).

import { compactionAgent } from "./compaction-routing.mjs";
import { physicalInputLimit } from "./model-limits.mjs";

export const DEFAULT_REASONING_OUTPUT_TOKENS = 64000;
const MAX_REASONING_OUTPUT_TOKENS = 1_000_000;
const HIGH_EFFORTS = new Set(["high", "xhigh", "max"]);
const ADAPTIVE_KEYS = ["thinking", "reasoningConfig"];
const MAX_LOGGED_SESSIONS = 256;

/** Configured output budget for high-effort adaptive thinking; 0 when disabled. */
export function reasoningOutputTokens(env = process.env) {
  const raw = String(env?.AIDEVOPS_REASONING_OUTPUT_TOKENS ?? "").trim();
  if (!raw) return DEFAULT_REASONING_OUTPUT_TOKENS;
  const parsed = Number.parseInt(raw, 10);
  if (!Number.isSafeInteger(parsed) || parsed <= 0) return 0;
  return Math.min(parsed, MAX_REASONING_OUTPUT_TOKENS);
}

function adaptiveConfig(options) {
  for (const key of ADAPTIVE_KEYS) {
    if (options?.[key]?.type === "adaptive") return options[key];
  }
  return null;
}

function requestEffort(options, adaptive) {
  const candidates = [
    options?.effort,
    options?.output_config?.effort,
    adaptive?.effort,
    adaptive?.maxReasoningEffort,
  ];
  return String(candidates.find((value) => typeof value === "string") || "").toLowerCase();
}

function positiveInt(value) {
  const number = Number(value);
  return Number.isSafeInteger(number) && number > 0 ? number : 0;
}

// Window space left above the input OpenCode allows before compacting.
function windowHeadroom(limit) {
  const context = positiveInt(limit?.context);
  const output = positiveInt(limit?.output);
  if (!context || !output) return 0;
  const input = positiveInt(limit.input) || physicalInputLimit({ context, output });
  return Math.max(0, context - input);
}

/**
 * Raise the request output cap for a high-effort adaptive-thinking request.
 * @param {object} input - chat.params input (`agent`, `model`, `sessionID`)
 * @param {object} output - chat.params output (`options`, `maxOutputTokens`)
 * @param {{env?: object, log?: Function, logged?: Set<string>}} [opts]
 * @returns {{from: number, to: number}|null} the applied change
 */
export function applyReasoningOutputBudget(input, output, { env = process.env, log, logged } = {}) {
  if (!output || compactionAgent(input) === "compaction") return null;
  const adaptive = adaptiveConfig(output.options);
  if (!adaptive || !HIGH_EFFORTS.has(requestEffort(output.options, adaptive))) return null;
  const budget = reasoningOutputTokens(env);
  const from = positiveInt(output.maxOutputTokens);
  if (!budget || !from) return null;
  const limit = input?.model?.limit;
  const to = Math.min(budget, positiveInt(limit?.output), windowHeadroom(limit));
  if (to <= from) return null;
  output.maxOutputTokens = to;
  const sessionID = String(input?.sessionID || "");
  if (log && !logged?.has(sessionID)) {
    logged?.add(sessionID);
    if (logged && logged.size > MAX_LOGGED_SESSIONS) logged.delete(logged.values().next().value);
    const model = input?.model?.id ?? input?.model?.modelID ?? "unknown model";
    log("INFO", `[reasoning-output-budget] maxOutputTokens ${from} -> ${to} (${model})`);
  }
  return { from, to };
}

/** Stateful wrapper that logs once per session and never blocks a request. */
export function createReasoningOutputBudget({ env = process.env, log } = {}) {
  const logged = new Set();
  return {
    apply(input, output) {
      try {
        return applyReasoningOutputBudget(input, output, { env, log, logged });
      } catch (error) {
        log?.("WARN", `[reasoning-output-budget] skipped: ${error?.name || "Error"}`);
        return null;
      }
    },
  };
}
