// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  nextRoutingTier,
  routingCandidateIndex,
  routingModelIdentity,
  selectConnectedRoutingCandidate,
} from "./model-routing.mjs";
import { namedModelMetadata } from "./named-model-review.mjs";
import { ON_DEMAND_TOOL } from "./on-demand-tools.mjs";
import { failoverTask as entitlementFailover } from "./subagent-entitlement-failover.mjs";
import { SubagentLifecycleTracker } from "./subagent-lifecycle-tracker.mjs";
import {
  ESCALATION_PROMPT,
  SIDE_EFFECT_SKIP,
  capabilityEscalationEvidence,
  responseError,
  responseText,
  terminalToolFailure,
  toolFailed,
} from "./subagent-escalation-text.mjs";
import { classifySideEffect, safeToolName } from "./subagent-side-effect-classifier.mjs";

export { appendCapabilityEscalationContract, capabilityEscalationEvidence } from "./subagent-escalation-text.mjs";

const TASK_TOOLS = new Set(["task", "mcp_task"]);
const MAX_TRACKED_SESSIONS = 64;

function capMap(map) {
  while (map.size > MAX_TRACKED_SESSIONS) map.delete(map.keys().next().value);
}

class InteractiveSubagentEscalator {
  constructor(context, options = {}) {
    this.context = context;
    this.isHeadless = options.isHeadless || (() => false);
    this.qualityLog = options.qualityLog;
    this.lifecycle = new SubagentLifecycleTracker();
    this.sideEffects = new Map();
  }

  enabled() {
    return !this.isHeadless()
      && Boolean(this.context.modelRouting)
      && typeof this.context.client?.session?.prompt === "function";
  }

  safeLog(level, message) {
    try {
      this.qualityLog?.(level, message);
    } catch {
      // Escalation remains fail-open when diagnostic logging is unavailable.
    }
  }

  trackingEnabled() {
    return this.enabled() || typeof this.context.onSubagentOutcome === "function";
  }

  recordOutcome(evidence) {
    try {
      const result = this.context.onSubagentOutcome?.(evidence);
      result?.catch?.(() => {});
    } catch {
      // Outcome observability remains fail-open.
    }
  }

  beforeTool(input, output) {
    const tool = safeToolName(input?.tool);
    const sessionID = String(input?.sessionID || "");
    const callID = String(input?.callID || "");
    if (TASK_TOOLS.has(tool)) {
      if (!this.trackingEnabled()) return;
      this.lifecycle.beforeTask(callID, sessionID);
      this.recordOutcome({
        stage: "dispatch_requested",
        callID,
        parentSessionID: sessionID,
        status: "requested",
      });
      return;
    }

    if (!this.enabled()) return;

    const effect = classifySideEffect(tool, output?.args || input?.args || {});
    if (sessionID && effect) {
      this.sideEffects.set(sessionID, true);
      capMap(this.sideEffects);
    }
  }

  handleEvent(input) {
    if (!this.trackingEnabled()) return;
    this.lifecycle.handleEvent(input?.event || input || {});
  }

  recordHostOutcome(input, output, identity) {
    const terminalEvidence = identity.childID
      ? this.lifecycle.terminalEvidence(identity.childID)
      : "";
    const failed = toolFailed(output) || terminalToolFailure(terminalEvidence);
    const status = String(output?.metadata?.status || output?.status || terminalEvidence || "completed")
      .toLowerCase();
    this.recordOutcome({
      stage: "host_outcome",
      callID: identity.callID,
      parentSessionID: String(input?.sessionID || ""),
      childSessionID: identity.childID,
      childSessionObserved: identity.childID
        ? this.lifecycle.observedSession(identity.childID)
        : false,
      identityReason: identity.reason,
      terminalEvidence,
      outcomeCategory: failed ? "host_failed" : "host_completed",
      status,
      success: !failed,
    });
  }

  appendObjectiveReceiptReminder(output, input, identity, objective) {
    if (!identity.childID || this.context.policies.get(identity.childID)?.pinned) return;
    const receipt = [
      "[AIDEvOps parent receipt]",
      `${ON_DEMAND_TOOL} tool=aidevops_objective_receipt args: parent_session_id=${String(input?.sessionID || "")} objective_id=${objective.objectiveID} run_id=${objective.runID} contribution_id=opencode-child:${identity.childID}; record an explicit outcome after review.`,
    ].join("\n");
    output.output = [String(output.output || "").trim(), receipt].filter(Boolean).join("\n\n");
  }

  /** GH#40771: report the resolved named model and variant so the parent can say who reviewed. */
  annotateNamedModel(output, identity) {
    const named = identity.childID ? namedModelMetadata(this.context.policies.get(identity.childID)) : null;
    if (!named) return;
    output.metadata = { ...output.metadata, aidevopsNamedModel: { childSessionID: identity.childID, ...named } };
    const label = `[AIDEvOps named model: model=${named.model} variant=${named.variant || "provider-default"}]`;
    output.output = [label, String(output.output || "").trim()].filter(Boolean).join("\n\n");
  }

  prepareRoute(policy, tier, model) {
    policy.effort = tier;
    policy.attempt = Math.max(1, Number(policy.attempt) || 1) + 1;
    policy.reason = "capability_escalation";
    policy.escalated = true;
    policy.routedModel = model;
    policy.candidateIndex = routingCandidateIndex(policy.armRouting || this.context.modelRouting, tier, model);
    policy.awaitingEscalationPrompt = true;
    policy.createdAt = Date.now();
  }

  async promptNextTier(childID, childSession, model, prompt = ESCALATION_PROMPT) {
    const body = {
      model: routingModelIdentity(model),
      parts: [{ type: "text", text: prompt, synthetic: true }],
    };
    if (childSession?.agent) body.agent = childSession.agent;
    return this.context.client.session.prompt({ path: { id: childID }, body });
  }

  skippedForSideEffects(output) {
    output.output = [
      String(output.output || "").trim(),
      SIDE_EFFECT_SKIP,
    ].filter(Boolean).join("\n\n");
  }

  initialEscalationState(output, childID) {
    const evidence = capabilityEscalationEvidence(output?.output);
    const policy = this.context.policies.get(childID);
    if (!evidence || !policy || policy.pinned || toolFailed(output)) return null;
    if (this.sideEffects.get(childID)) {
      this.skippedForSideEffects(output);
      return null;
    }

    return {
      evidence,
      finalText: String(output.output || "").trim(),
      policy,
      route: [policy.effort],
    };
  }

  async loadChildSession(childID) {
    try {
      const session = await this.context.getSession(this.context.client, childID);
      return { available: true, session };
    } catch {
      return { available: false, session: null };
    }
  }

  async nextEscalationCandidate(policy) {
    const routing = policy.armRouting || this.context.modelRouting;
    const tier = nextRoutingTier(routing, policy.effort);
    if (!tier) return null;
    const providerState = await this.context.resolveProviderState();
    if (!providerState) return null;
    const model = selectConnectedRoutingCandidate(
      routing,
      tier,
      providerState,
      undefined,
      this.availability(),
    );
    return model ? { model, tier } : null;
  }

  async requestEscalation(childID, childSession, policy, candidate) {
    this.prepareRoute(policy, candidate.tier, candidate.model);
    try {
      const response = await this.promptNextTier(childID, childSession, candidate.model);
      if (responseError(response)) return "";
      return responseText(response);
    } catch (error) {
      this.safeLog("WARN", `[subagent-routing] capability escalation request failed: ${error?.name || "Error"}`);
      return "";
    } finally {
      policy.awaitingEscalationPrompt = false;
    }
  }

  recordEscalationResponse(state, candidate, text, childID) {
    state.route.push(candidate.tier);
    state.finalText = text;
    state.evidence = capabilityEscalationEvidence(text);
    if (state.evidence && this.sideEffects.get(childID)) {
      state.finalText = [state.finalText, SIDE_EFFECT_SKIP].join("\n\n");
      state.evidence = "";
    }
  }

  completeEscalation(output, state) {
    if (state.route.length === 1) return null;
    output.output = `[AIDEvOps capability escalation: ${state.route.join(" → ")}]\n\n${state.finalText}`;
    output.metadata = {
      ...output.metadata,
      aidevopsRoutingEscalation: {
        attempts: state.route.length,
        route: state.route,
      },
    };
    return output.metadata.aidevopsRoutingEscalation;
  }

  async escalateTask(output, childID) {
    const state = this.initialEscalationState(output, childID);
    if (!state) return null;
    const child = await this.loadChildSession(childID);
    if (!child.available) return null;

    while (state.evidence) {
      const candidate = await this.nextEscalationCandidate(state.policy);
      if (!candidate) break;
      const text = await this.requestEscalation(
        childID,
        child.session,
        state.policy,
        candidate,
      );
      if (!text) break;
      this.recordEscalationResponse(state, candidate, text, childID);
    }

    return this.completeEscalation(output, state);
  }

  availability() {
    return this.context.resolveAvailability?.() || {};
  }

  /** GH#36698: same-tier entitlement failover; see subagent-entitlement-failover.mjs. */
  failoverTask(output, childID) {
    return entitlementFailover(this, output, childID);
  }

  async afterTool(input, output) {
    if (!TASK_TOOLS.has(safeToolName(input?.tool)) || !this.trackingEnabled()) return null;
    const identity = this.lifecycle.takeChildIdentity(input, output);
    this.annotateNamedModel(output, identity);
    const objective = this.context.onSubagentOutcome?.objectiveContext?.(input?.sessionID);
    if (objective && identity.childID) {
      output.metadata = {
        ...output.metadata,
        aidevopsObjective: {
          childSessionID: identity.childID,
          contributionID: `opencode-child:${identity.childID}`,
          objectiveID: objective.objectiveID,
          runID: objective.runID,
        },
      };
      this.appendObjectiveReceiptReminder(output, input, identity, objective);
    }
    if (this.enabled() && !identity.childID) {
      output.metadata = {
        ...output.metadata,
        aidevopsRoutingIdentity: { reason: identity.reason },
      };
    }
    try {
      if (!this.enabled()) return null;
      const failover = await this.failoverTask(output, identity.childID);
      return failover || await this.escalateTask(output, identity.childID);
    } finally {
      this.recordHostOutcome(input, output, identity);
      if (identity.childID) this.sideEffects.delete(identity.childID);
    }
  }
}

/** Retry capability-only interactive child failures at the next configured tier. */
export function createInteractiveSubagentEscalator(context, options = {}) {
  const escalator = new InteractiveSubagentEscalator(context, options);
  return {
    afterTool: escalator.afterTool.bind(escalator),
    beforeTool: escalator.beforeTool.bind(escalator),
    handleEvent: escalator.handleEvent.bind(escalator),
  };
}
