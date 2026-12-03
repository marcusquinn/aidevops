// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Interactive shells must not retain stale worker-origin or ownership values.
const HEADLESS_ENV_VARS = [
  "FULL_LOOP_HEADLESS",
  "AIDEVOPS_HEADLESS",
  "OPENCODE_HEADLESS",
  "GITHUB_ACTIONS",
];

const WORKTREE_OWNER_ENV_VARS = [
  "AIDEVOPS_HEADLESS",
  "AIDEVOPS_WORKTREE_OWNER_PID",
  "AIDEVOPS_WORKTREE_OWNER_SESSION",
  "AIDEVOPS_WORKTREE_OWNER_TASK",
  "AIDEVOPS_WORKTREE_OWNER_PATH",
];

const WORKER_LINEAGE_ENV_VARS = [
  "AIDEVOPS_WORKER_ID",
  "AIDEVOPS_PARENT_WORKER_ID",
  "AIDEVOPS_ROOT_WORKER_ID",
  "AIDEVOPS_CORRELATION_ID",
  "AIDEVOPS_CAUSATION_ID",
  "AIDEVOPS_PARENT_EVENT_ID",
  "AIDEVOPS_ROOT_EVENT_ID",
];

function isTruthyEnv(value) {
  return !!value && value !== "0" && value !== "false";
}

/** Determine the origin label intent for shell subprocesses. */
export function shellSessionOrigin(env) {
  const headless = HEADLESS_ENV_VARS.some((key) =>
    isTruthyEnv(env?.[key]) || isTruthyEnv(process.env[key]),
  );
  return headless ? "worker" : "interactive";
}

export function projectWorkerLineage(env) {
  const sessionOrigin = shellSessionOrigin(env);
  env.AIDEVOPS_SESSION_ORIGIN = sessionOrigin;
  // OpenCode's login-shell snapshot can omit the wrapper's ownership proof.
  // Use only the runtime's tuple, never stale shell values or inferred identity.
  // pre-edit-check still validates the registry row and live wrapper ancestry.
  for (const key of WORKTREE_OWNER_ENV_VARS) {
    if (sessionOrigin === "worker" && process.env[key]) {
      env[key] = process.env[key];
    } else {
      delete env[key];
    }
  }
  for (const key of WORKER_LINEAGE_ENV_VARS) {
    if (sessionOrigin !== "worker") {
      delete env[key];
    } else if (!env[key] && process.env[key]) {
      env[key] = process.env[key];
    }
  }
}
