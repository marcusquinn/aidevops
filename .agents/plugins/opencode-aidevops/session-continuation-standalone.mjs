// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
import { correctUserAsk } from "./session-continuation-ask.mjs";

// Shared wording with session_capture_check.py BACK_REF_STEER.
const BACK_REF_RE = /\bfrom earlier\b|\babove\b|\bpreviou(?:s|sly)\b|\bas before\b|\bI (?:gave|mentioned)\b|\bearlier (?:commands?|steps?|options?)\b/i;
const NEEDED_RE = /Needed from you:?[*_]*([\s\S]*?)(?=Left to capture|\*\*Close|$)/gi;

export const STANDALONE_STEERING = "Each What next ask must stand alone: restate the full command(s) in a code block, what each does and what 'done' looks like, instead of pointing to earlier turns (reference/session.md Human Action Steps).";

// A What next "Needed from you" ask must stand alone: a back-reference with no
// code span or URL should be steered once to restate the command in full.
export function isBackReferenceAsk(text) {
  const matches = [...String(text || "").matchAll(NEEDED_RE)];
  const section = matches.length ? matches[matches.length - 1][1].trim().replace(/^[:*_ ]+/, "") : "";
  if (!section || /^(?:none|nothing|n\/a)\b/i.test(section)) return false;
  return BACK_REF_RE.test(section) && !section.includes("`") && !/https?:\/\//.test(section);
}

// Standalone-ask steer first (once per scope), else the regular user-ask correction.
export function correctUserAskStandalone(state, scope, output, queue) {
  if (state.standaloneSteered?.has(scope) || !isBackReferenceAsk(output?.text)) return correctUserAsk(state, scope, output, queue);
  queue("ask-standalone", STANDALONE_STEERING);
  return { corrected: true, standalone: true };
}
