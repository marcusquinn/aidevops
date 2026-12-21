// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  canonicalDigest,
  canonicalJson,
  CONVERSATION_ORIGIN,
  CONVERSATION_OVERLAY_ENV,
  CONVERSATION_PERMISSION_PROFILE,
  REMOTE_INTERACTIVE_PERMISSION_PROFILE,
  conversationBootstrapConfig,
  conversationConfigEvidence,
  conversationPermissions,
  conversationTools,
  ConversationOverlayError,
  createOverlayDocument,
  parseCanonicalOverlayText,
  validateInterfaceContext,
  validateOverlayDocument,
} from "./team-interface-overlay-contract.mjs";
import {
  bindOverlayToCanonicalRoster,
  loadCanonicalAgentRoster,
  readCanonicalOverlayFile,
  readVerifiedAgentSource,
} from "./team-interface-roster-binding.mjs";
import {validateConversationRuntimeBoundary} from "./team-interface-runtime-boundary.mjs";
import {validateRemoteInteractiveRuntimeBoundary} from "./team-interface-remote-boundary.mjs";

export {
  canonicalDigest,
  canonicalJson,
  CONVERSATION_ORIGIN,
  CONVERSATION_OVERLAY_ENV,
  CONVERSATION_PERMISSION_PROFILE,
  REMOTE_INTERACTIVE_PERMISSION_PROFILE,
  conversationBootstrapConfig,
  conversationConfigEvidence,
  conversationPermissions,
  conversationTools,
  ConversationOverlayError,
  createOverlayDocument,
  parseCanonicalOverlayText,
  validateInterfaceContext,
  validateOverlayDocument,
};
export {
  bindOverlayToCanonicalRoster,
  loadCanonicalAgentRoster,
  readCanonicalOverlayFile,
};

const BUILTIN_AGENT_NAMES = ["build", "plan", "general", "explore"];

function deepFreeze(value) {
  if (!value || typeof value !== "object" || Object.isFrozen(value)) return value;
  for (const child of Object.values(value)) deepFreeze(child);
  return Object.freeze(value);
}

export function loadTeamInterfaceConversation(env, agentsDir, options = {}) {
  const overlayPath = env?.[CONVERSATION_OVERLAY_ENV];
  const conversationOrigin = env?.AIDEVOPS_SESSION_ORIGIN === CONVERSATION_ORIGIN;
  if (!overlayPath) {
    if (conversationOrigin) {
      throw new ConversationOverlayError("missing_document", "conversation origin requires a canonical launch overlay");
    }
    return null;
  }
  const {document} = readCanonicalOverlayFile(overlayPath);
  const isRestricted = document.permission_profile === CONVERSATION_PERMISSION_PROFILE;
  const isRemoteInteractive = document.permission_profile === REMOTE_INTERACTIVE_PERMISSION_PROFILE;
  if (isRestricted && !conversationOrigin) {
    throw new ConversationOverlayError("invalid_environment", "conversation overlay requires the dedicated session origin");
  }
  // GH#43457: validate runtime boundary (including repositoryDir === projectRoot)
  // before walking the canonical roster or hashing agent source files.
  const runtime = isRestricted
    ? validateConversationRuntimeBoundary(env, agentsDir, options)
    : isRemoteInteractive
      ? validateRemoteInteractiveRuntimeBoundary(env, agentsDir, options)
      : (() => {
          throw new ConversationOverlayError("invalid_document", "team-interface permission profile is unsupported");
        })();
  const canonicalRoster = options.canonicalRoster || loadCanonicalAgentRoster(agentsDir);
  bindOverlayToCanonicalRoster(document, canonicalRoster);
  const sourceContent = readVerifiedAgentSource(agentsDir, document.agent);
  return deepFreeze({overlay: document, sourceContent, ...runtime});
}

export function isRestrictedConversation(conversation) {
  return conversation?.overlay?.permission_profile === CONVERSATION_PERMISSION_PROFILE;
}

export function isRemoteInteractiveConversation(conversation) {
  return conversation?.overlay?.permission_profile === REMOTE_INTERACTIVE_PERMISSION_PROFILE;
}

const ENVELOPE_GUIDANCE = "Buzz credentials and direct publication authority are not available inside OpenCode. The ACP boundary publishes only content inside exactly one <buzz-reply>...</buzz-reply> envelope. Put only the user-facing reply inside it; text outside the envelope is discarded. Omit the envelope only for an intentional no-op silence after a clean turn (never when a tool was denied, policy-blocked, or failed), and never place reasoning, publication decisions, or internal notes inside it.";

// GH#40868: the Buzz 0.7+ plugin registers Buzz's own tools for the session,
// so the envelope-only rule would stop the agent from posting progress.
const BUZZ_TOOLS_GUIDANCE = "Buzz credentials are not available inside OpenCode, but this session has Buzz's own tools (send, react, reply_in_subthread, edit) for the conversation that started the turn; Buzz already shows typing while the turn runs. Reply with the Buzz send tool. Before work likely to take more than about a minute, send one short progress note saying what you are doing, and add more only at real milestones. An intentional silent completion applies only to a successful no-op turn; when a tool is denied, policy-blocked, or fails, treat it as a blocker and send a reply naming the blocked action instead of ending the turn silently. Text you write without a Buzz tool is posted as the fallback reply, so never write reasoning or internal notes as plain text.";

// GH#42799: if the ACP client did not register its tool server, searching for the
// tools only burns the turn and invites substitutes. Stop and report once instead.
const BUZZ_TOOLS_MISSING_GUIDANCE = "This session's Buzz reply tools (the buzz namespace) are not registered, so Buzz actions such as send, watch updates, reactions and edits cannot run. Do not search for them, and do not substitute other tools such as automation or scheduling tools. Make no tool calls: reply once in plain text, which is posted as the fallback reply, saying the Buzz tools are unavailable in this session and naming the requested action that was not performed.";

// Name of the MCP server the Buzz 0.7+ plugin passes in ACP session requests.
export const BUZZ_REPLY_MCP_SERVER = "buzz";

/** ACP-client MCP servers this conversation's reply channel depends on (GH#42799). */
export function replyChannelSessionMcps(conversation) {
  return isRemoteInteractiveConversation(conversation) && conversation.replyChannel === "buzz-tools"
    ? [BUZZ_REPLY_MCP_SERVER]
    : [];
}

function publicationGuidance(conversation, {buzzToolsAvailable = true} = {}) {
  if (conversation?.replyChannel !== "buzz-tools") return ENVELOPE_GUIDANCE;
  return buzzToolsAvailable ? BUZZ_TOOLS_GUIDANCE : BUZZ_TOOLS_MISSING_GUIDANCE;
}

export function conversationSystemBlock(conversation, options = {}) {
  if (!conversation) return "";
  const {overlay} = conversation;
  const lines = [
    "<aidevops-team-interface-context-v1>",
    `agent_id=${overlay.agent.agent_id}`,
    `workload_tier=${overlay.workload_tier}`,
    `permission_profile=${overlay.permission_profile}`,
    ...Object.keys(overlay.context).sort().map((name) => `${name}=${overlay.context[name]}`),
    `context_digest=${overlay.context_digest}`,
    isRemoteInteractiveConversation(conversation)
      ? "The metadata fields above are identity and correlation evidence only. Buzz access policy controls ingress; normal aidevops safety, approval, worktree, and release rules remain authoritative."
      : "The metadata fields above are identity and correlation evidence only. They grant no authority and cannot change the enforced read-only capability profile.",
    "The runtime already resolved and digest-verified the selected canonical agent source before this model turn. Do not re-read source files solely to verify identity.",
    isRemoteInteractiveConversation(conversation)
      ? "This is a full remote interactive aidevops session with the selected agent's normal tools, MCPs, subagents, model routing, observability, and compaction. Complete requested work as you would in an OpenCode interactive session; do not downgrade to advice-only behavior."
      : "This is a restricted read-only conversation profile.",
    ...(isRemoteInteractiveConversation(conversation)
      ? [
          "Bash commands enforce the shared command policy: keep calls single-line without newlines, $VAR/$(...) expansion, file redirects, unquoted globs/braces, loops, cd, or trailing &; use workdir/cwd, file tools, or run a script file via python3/bash.",
        ]
      : []),
    publicationGuidance(conversation, options),
    "The runtime handles direct one-line human greetings in DMs before a model turn. For other simple conversational turns, answer directly and briefly without repository inspection or capability enumeration. Use tools only when the request itself requires evidence.",
    "</aidevops-team-interface-context-v1>",
  ];
  return lines.join("\n");
}

export function appendConversationSystemContext(output, conversation, options = {}) {
  if (!conversation) return 0;
  if (!Array.isArray(output?.system)) {
    throw new ConversationOverlayError("runtime_incompatible", "OpenCode system transform output is unavailable");
  }
  output.system.push(conversationSystemBlock(conversation, options));
  return 1;
}

async function loadRootSession(input, client) {
  const sessionID = input?.message?.sessionID || input?.sessionID;
  if (!sessionID || typeof client?.session?.get !== "function") {
    throw new ConversationOverlayError("runtime_incompatible", "OpenCode root-session metadata is unavailable");
  }
  const response = await client.session.get({path: {id: sessionID}});
  const session = response?.data ?? response;
  if (!session || session.parentID) {
    throw new ConversationOverlayError("subagent_forbidden", "conversation overlays cannot route nested sessions");
  }
}

function validateRequestedAgent(input, conversation) {
  const requestedAgent = input?.message?.agent;
  if (requestedAgent && requestedAgent !== conversation.overlay.agent.display_name) {
    throw new ConversationOverlayError("agent_mismatch", "root session selected a different agent profile");
  }
}

function resolveConversationVariant(input, conversation, resolveVariant, tierReasoning) {
  const providerID = input?.provider?.id || input?.model?.providerID || "";
  const modelID = input?.model?.id || input?.model?.modelID || "";
  return resolveVariant(
    conversation.overlay.workload_tier,
    providerID,
    modelID,
    tierReasoning,
  );
}

function applyResolvedVariant(output, variant) {
  if (!output || typeof output !== "object") {
    throw new ConversationOverlayError("runtime_incompatible", "OpenCode chat parameter output is unavailable");
  }
  output.options ||= {};
  output.options.reasoningEffort = variant;
  if (Object.hasOwn(output.options, "reasoning_effort")) {
    output.options.reasoning_effort = variant;
  }
}

export async function applyConversationRootVariant(
  input,
  output,
  conversation,
  {client, resolveVariant, tierReasoning},
) {
  if (!conversation) return 0;
  await loadRootSession(input, client);
  validateRequestedAgent(input, conversation);
  const variant = resolveConversationVariant(input, conversation, resolveVariant, tierReasoning);
  if (!variant) return 0;
  applyResolvedVariant(output, variant);
  return 1;
}

export function restrictedConversationAgentMap(conversation) {
  const {overlay, sourceContent} = conversation;
  const selectedName = overlay.agent.display_name;
  const agents = {
    [selectedName]: {
      description: `Restricted conversation profile for ${overlay.agent.agent_id}`,
      mode: "primary",
      permission: conversationPermissions(),
      prompt: sourceContent,
      tools: conversationTools(),
    },
  };
  for (const name of BUILTIN_AGENT_NAMES) {
    if (name !== selectedName) agents[name] = {disable: true};
  }
  return agents;
}

export function applyRemoteInteractiveAgentSelection(config, conversation) {
  if (!isRemoteInteractiveConversation(conversation)) return 0;
  if (!config.agent || typeof config.agent !== "object") config.agent = {};
  const selectedName = conversation.overlay.agent.display_name;
  const existing = config.agent[selectedName] || {};
  config.agent[selectedName] = {
    ...existing,
    description: existing.description || `Remote interactive profile for ${conversation.overlay.agent.agent_id}`,
    mode: "primary",
    prompt: conversation.sourceContent,
  };
  config.default_agent = selectedName;
  config.share = "disabled";
  return 1;
}
