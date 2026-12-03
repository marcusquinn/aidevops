// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
import { capMap, isUserAskYield, isUserStopRequest } from "./session-continuation-utils.mjs";

// GH#41122: shared wording with session_continuation_stop.py ASK_REASON. The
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

// A user stop request keeps its exemption: drop the steer undelivered.
export function dropAskForUserStop(messages) {
  return isUserStopRequest(latestUserText(messages));
}

// The allowance is consumed only once the steering was actually delivered.
export function markAskDelivered(state, scope) {
  state.askSteered.add(scope);
  capMap(state.askSteered, state.maxScopes);
}
