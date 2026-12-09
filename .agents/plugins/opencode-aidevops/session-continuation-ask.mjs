// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
import { correctFilingPermissionAsk, markFilingDelivered } from "./session-continuation-filing.mjs";
import { capMap, isUserAskYield, isUserStopRequest } from "./session-continuation-utils.mjs";

// GH#41122: shared wording with session_capture_check.py ASK_REASON. The
// steer reaches the model with the user's reply, so it defers to that reply.
const askSteering = (count) => `Your last turn ended on an ask to the user while ${count} todo(s) remained open. If the latest user message answers or redirects it, follow that. Otherwise answer any fact or context ask yourself with available tools, files or accounts, or confirm it needs authority, taste, a secret or a human-only action and name the sources you checked, then stop.`;

// A question is the cheapest legal stop while todos are open, so the first
// such handback per session scope is steered; blocker reports keep their
// exemption and later asks pass.
export function correctOpenTodoAsk(state, scope, output, queue) {
  const active = state.tasks.get(scope) || [];
  if (!state.askSteering || active.length === 0 || state.askSteered.has(scope)) return { corrected: false };
  if (!isUserAskYield(output?.text)) return { corrected: false };
  queue("ask", askSteering(active.length));
  return { corrected: true, ask: true };
}

function latestUserText(messages) {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const message = messages[index];
    if (message?.info?.role !== "user") continue;
    const parts = Array.isArray(message.parts) ? message.parts : [];
    const text = parts.filter((part) => part?.type === "text" && !part.synthetic).map((part) => part.text || "").join("\n");
    if (text.trim()) return text;
  }
  return "";
}

// Closeout asks to the user, in precedence order: a filing-permission ask
// (GH#37979), then any ask while todos are open.
export function correctUserAsk(state, scope, output, queue) {
  const filing = correctFilingPermissionAsk(state, scope, output, queue);
  return filing.corrected ? filing : correctOpenTodoAsk(state, scope, output, queue);
}

// A user stop request keeps its exemption: drop an ask steer undelivered.
export function dropUndeliveredAsk(pending, messages) {
  return (pending.kind === "ask" || pending.kind === "ask-standalone") && isUserStopRequest(latestUserText(messages));
}

// The allowance is consumed only once the steering was actually delivered.
function markAskDelivered(state, scope) {
  state.askSteered.add(scope);
  capMap(state.askSteered, state.maxScopes);
}

function markStandaloneDelivered(state, scope) {
  state.standaloneSteered?.add(scope);
  if (state.standaloneSteered) capMap(state.standaloneSteered, state.maxScopes);
}

// One-shot steering kinds, keyed by queued kind, marked after delivery.
const DELIVERED = { filing: markFilingDelivered, ask: markAskDelivered, "ask-standalone": markStandaloneDelivered };

export function markSteeringDelivered(kind, state, scope) {
  DELIVERED[kind]?.(state, scope);
}
