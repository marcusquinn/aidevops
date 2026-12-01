// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// ---------------------------------------------------------------------------
// Live re-routing of auto-selected compaction models (t18957, GH#40921).
//
// compaction-routing.mjs records every config whose compaction model it chose
// (explicit pins are never recorded) together with the routing inputs and the
// `apply` function that chose it. When a model is rejected for the current
// auth, or its provider's OAuth pool is usage-exhausted, those configs are
// re-routed onto the next fitting candidate.
//
// OpenCode 1.x copies agent.compaction.model into its per-instance Agent
// state once (agent.ts), so a re-route reaches only a new instance.
// `effective` is the first model routed for a config: what the running window
// actually compacts on.
// ---------------------------------------------------------------------------

import { routingModelIdentity } from "./model-routing.mjs";

const autoRouted = new Map();
const MAX_TRACKED_CONFIGS = 8;

/**
 * Record an auto-selected compaction route.
 * @param {object} config - OpenCode Config object
 * @param {{ routing: object, opts: object, model: string,
 *   apply: (config: object, routing: object, opts: object) => boolean }} state
 */
export function trackAutoRouted(config, state) {
  const effective = autoRouted.get(config)?.effective || state.model;
  autoRouted.delete(config);
  autoRouted.set(config, { ...state, effective });
  while (autoRouted.size > MAX_TRACKED_CONFIGS) autoRouted.delete(autoRouted.keys().next().value);
}

/**
 * After a definite entitlement rejection of `model`, re-route any config whose
 * auto-selected compaction model it was onto the next fitting candidate.
 * Explicit pins are never tracked, so they are untouched.
 * @returns {number} configs re-routed
 */
export function rerouteCompactionAfterRejection(model) {
  return rerouteMatching((candidate) => candidate === model).filter((change) => change.rerouted).length;
}

/**
 * GH#40921: after a usage limit leaves no pooled account of `providerID` able
 * to serve, re-route every auto-selected compaction model on that provider.
 * The re-route reaches only a new OpenCode instance; `running` marks configs
 * whose window still compacts on the exhausted provider.
 * @returns {Array<{ from: string, to: string, rerouted: boolean, running: boolean }>}
 *   `from` is the window's effective model; `to` is the route a new instance
 *   gets ("" when none fits, so compaction would use the parent model)
 */
export function rerouteCompactionOffProvider(providerID) {
  if (!providerID) return [];
  return rerouteMatching((candidate) => routingModelIdentity(candidate).providerID === providerID);
}

// A config needs attention when its window compacts on an affected model, or
// its still-unchanged auto route is affected.
function needsReroute(state, current, affected) {
  if (affected(state.effective)) return true;
  return current === state.model && affected(current);
}

function rerouteMatching(affected) {
  const changes = [];
  // Snapshot: re-routing re-inserts entries, which a live Map iterator would revisit.
  for (const [config, state] of Array.from(autoRouted.entries())) {
    const current = config.agent?.compaction?.model;
    if (!needsReroute(state, current, affected)) continue;
    const routable = current === state.model && affected(current);
    const rerouted = routable && rerouteOne(config, state, affected);
    const next = String(config.agent?.compaction?.model || "");
    changes.push({ from: state.effective, to: affected(next) ? "" : next, rerouted, running: affected(state.effective) });
  }
  return changes;
}

function rerouteOne(config, state, affected) {
  const compaction = config.agent.compaction;
  const previous = { ...compaction };
  delete compaction.model;
  delete compaction.variant;
  // The failed request is authoritative even if the stored auth signature or
  // pool state cannot be read back identically.
  const isUnavailable = (candidate) => affected(candidate) || state.opts.isUnavailable(candidate);
  if (state.apply(config, state.routing, { ...state.opts, isUnavailable })) return true;
  // No fitting alternative: keep the previous route rather than none.
  Object.assign(compaction, previous);
  autoRouted.set(config, state);
  return false;
}
