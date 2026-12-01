// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { readFileSync } from "node:fs";
import { join } from "node:path";
import { isReadOnlyRequestWithin, resolveReal } from "./permission-broker-read-only-root.mjs";

// Absolute checkout paths registered in repos.json (`initialized_repos[].path`).
// An unreadable or malformed file yields no roots, so callers keep the ask.
export function registeredRepositoryPaths(reposFile, home) {
  let config;
  try {
    config = JSON.parse(readFileSync(reposFile, "utf8"));
  } catch {
    return [];
  }
  const entries = Array.isArray(config?.initialized_repos) ? config.initialized_repos : [];
  return entries
    .map((entry) => (typeof entry?.path === "string" ? entry.path.replace(/^~(?=\/|$)/, home) : ""))
    .filter((path) => path.startsWith("/"));
}

// Registered roots resolve fully: the owner declared the checkout, wherever
// it lives. The filesystem root and unresolvable paths never become roots.
function registeredRootSet(paths) {
  const rootSet = { roots: [], realRoots: [] };
  for (const path of paths) {
    const root = path.replaceAll("\\", "/").replace(/\/+$/, "");
    const real = root && !root.split("/").includes("..") ? resolveReal(root) : "";
    if (!real) continue;
    rootSet.roots.push(root);
    rootSet.realRoots.push(real);
  }
  return rootSet;
}

// GH#40866 #aidevops:trust-boundary: a remote-interactive (Buzz) session may
// read, never write, inside registered checkouts. Git internals stay gated
// (remote URLs can embed tokens), and so does everything the broker forbids.
// grep stays gated: a directory search returns content from descendants
// (e.g. a checkout's .env) that the path checks never see.
export function isRegisteredRepositoryRead(context, raw, forbiddenPattern, repositoryPaths) {
  const callID = raw?.tool?.callID || raw?.callID || "";
  if (context.toolCalls.get(callID)?.tool === "grep") return false;
  const forbidden = { test: (value) => forbiddenPattern.test(value) || value.split("/").includes(".git") };
  return isReadOnlyRequestWithin(context, raw, forbidden, registeredRootSet(repositoryPaths));
}

function reposFileFor(context) {
  return context.reposFile || process.env.AIDEVOPS_REPOS_JSON || join(context.home, ".config", "aidevops", "repos.json");
}

// The only allowance for remote-interactive (Buzz) sessions, which nobody at
// the computer can answer. Every other ask goes to the broker's own handler
// (`fallback`); for remote sessions the Buzz plugin declines and reports it.
export function createRemoteRepositoryAllowance({ forbiddenPattern, reply, recordAllow }) {
  const allowed = (context, request) => !context.isHeadless()
    && context.isRemoteInteractive()
    && isRegisteredRepositoryRead(context, request, forbiddenPattern,
      registeredRepositoryPaths(reposFileFor(context), context.home));
  return {
    // V1: answer permission.asked before the Buzz plugin's delayed decline.
    async handleEvent(context, input, fallback) {
      const request = input?.event?.type === "permission.asked" ? input.event.properties : null;
      if (!request || !allowed(context, request)) return fallback(context, input);
      if (await reply(context.client, request, "once")) recordAllow(context, request);
    },
    // V2: permission/evaluate.
    permissionAsk(context, input, output, fallback) {
      if (!allowed(context, input)) return fallback(context, input, output);
      output.status = "allow";
      recordAllow(context, input);
    },
  };
}
