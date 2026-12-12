// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { routingCandidates, routingVariant } from "./model-routing.mjs";
import { resolveRoutingAvailability } from "./provider-rate-limits.mjs";
import { clampReasoningVariant } from "./subagent-effort.mjs";
import { selectSameTierFailoverCandidate } from "./v2-subagent-failover.mjs";

const tiers = ["simple", "standard", "thinking"];

function unwrap(result) {
  if (!result || typeof result !== "object" || result.error) return;
  return "data" in result ? result.data : result;
}

// No implicit provider change, promotion to a larger tier, guessed model
// spelling, or rewriting of operator-defined agent settings. A model listed
// by several providers is not evidence that the others are authenticated.
function researchModel({ routing, tier, parent, models, availability, policy }) {
  const key = `${parent?.providerID}/${parent?.id}`;
  if (!tiers.slice(tiers.indexOf(tier)).some((level) => routingCandidates(routing, level).includes(key))) return;
  const available = models.filter((entry) => entry.providerID === parent.providerID);
  const next = selectSameTierFailoverCandidate(routing, tier, { available, availability, policy });
  if (!next?.model.variant) return;
  const { model, candidate } = next;
  // Reasoning labels are comparable only within the same model.
  if (candidate === key) {
    if (!parent.variant || parent.variant === "default") return;
    if (clampReasoningVariant(model.variant, parent.variant) === parent.variant) return;
  }
  return model;
}

function newResearchLaunch(event) {
  return event.tool === "subagent" && event.input?.agent === "research-only" && !event.input.sessionID;
}

// V2's native subagent tool takes a provider/model#variant, not V1's
// chat.message/chat.params hooks. Only the parent can request a new route.
export async function routeV2Research(event, { ctx, routing, policy, assertRoute,
  managed, log, availability = resolveRoutingAvailability, env = process.env }) {
  const args = event.input;
  if (!managed || !newResearchLaunch(event) || args.model != null) return;
  if (policy?.bound || env.AIDEVOPS_V2_RESEARCH_ROUTING === "0") return;
  const tier = /^\s*\[effort:(simple|standard)\](?:\s|$)/i.exec(args.prompt)?.[1].toLowerCase();
  if (!tier) return;
  try {
    const [agent, parent, models] = await Promise.all([
      ctx.agent.get({ agentID: args.agent }), ctx.session.get({ sessionID: event.sessionID }), ctx.model.list(),
    ]).then((values) => values.map(unwrap));
    if (agent?.id !== args.agent || agent.model || parent?.parentID || !Array.isArray(models)) return;
    const model = researchModel({ routing, tier, parent: parent?.model, models, availability: availability(), policy });
    if (!model) return;
    assertRoute(model);
    args.model = `${model.providerID}/${model.id}#${model.variant}`;
  } catch {
    // The native inherited route still goes through the context and HTTP gates.
    log?.("WARN", "V2 research route unavailable; keeping host selection");
  }
}

// V2 returns a running child, not the finished answer. Supply the existing
// receipt tool's identity once, only from native metadata. Never auto-accept.
export function annotateResearchLaunch(event, output, objectiveForLaunch) {
  if (!newResearchLaunch(event) || event.status !== "completed" || output.metadata?.status !== "running") return;
  const parent = event.sessionID;
  const child = output.metadata.sessionID;
  if (parent === child || ![parent, child].every((id) => typeof id === "string" && /^ses_[A-Za-z0-9]+$/.test(id))) return;
  const context = objectiveForLaunch(parent, child);
  if (!context || ![context.objectiveID, context.runID].every((id) => typeof id === "string" && /^[\w:.-]{1,128}$/.test(id))) return;
  const contributionID = `opencode-child:${child}`;
  output.metadata = { ...output.metadata, aidevopsObjective: { ...context, contributionID, childSessionID: child } };
  output.output += `\n\n[AIDEvOps parent receipt] If only waiting, end this response now. After reviewing the background result,`
    + ` aidevops_objective_receipt: parent_session_id=${parent} objective_id=${context.objectiveID}`
    + ` run_id=${context.runID} contribution_id=${contributionID}. Launch is not acceptance.`;
}

// Derive ancestry only from native creation events, never a prompt or a
// coincident timestamp. Do not label explicit model pins as router choices.
export function createChildLineage(routing) {
  const parents = new Map();
  return (event) => {
    const data = event?.data;
    if (!data?.sessionID) return;
    if (event.type === "session.created" && data.parentID) {
      parents.set(data.sessionID, data.parentID);
      if (parents.size > 1024) parents.delete(parents.keys().next().value);
    }
    if (event.type === "session.deleted") parents.delete(data.sessionID);
    const parentSessionID = parents.get(data.sessionID);
    if (event.type !== "session.step.started" || !parentSessionID || !data.model) return;
    const { providerID, id, variant } = data.model;
    const model = `${providerID}/${id}`;
    const matches = tiers.filter((tier) => routingCandidates(routing, tier).includes(model)
      && variant && routingVariant(routing, tier, model) === variant);
    return { parentSessionID, model, variant, reason: "v2_observed_child",
      tier: matches.length === 1 ? matches[0] : "" };
  };
}
