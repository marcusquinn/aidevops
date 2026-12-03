// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#41159: per-repository external-read isolation for linked worktrees.
// This is a tool-permission boundary, not an OS sandbox.

import { readFileSync, realpathSync } from "fs";
import { homedir } from "os";
import { basename, dirname, join } from "path";
import { execFileSync } from "child_process";

const SAFE_WORKTREE_NAME = /^[a-z0-9][a-z0-9._-]*$/;

function expandHome(path, home) {
  if (path === "~") return home;
  return path.startsWith("~/") ? join(home, path.slice(2)) : path;
}

function resolvedPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return path.replace(/\/+$/, "");
  }
}

// Mirrors aidevops_repo_worktree_name (.agents/scripts/worktree-paths.sh):
// `<owner>-<repo>` for an owner-nested clone under a Git parent directory,
// otherwise the checkout basename; always lowercase.
export function repoWorktreeName(canonicalRoot, reposConfig, home = homedir()) {
  const parents = [
    ...(Array.isArray(reposConfig?.git_parent_dirs) ? reposConfig.git_parent_dirs : []),
    join(home, "Git"),
  ].filter((parent) => typeof parent === "string" && parent);
  const parentDir = parents
    .map((parent) => expandHome(parent, home).replace(/\/+$/, ""))
    .find((dir) => canonicalRoot.startsWith(`${dir}/`));
  const segments = parentDir ? canonicalRoot.slice(parentDir.length + 1).split("/") : [];
  const name = segments.length === 2 ? segments.join("-") : basename(canonicalRoot);
  return name.toLowerCase();
}

function canonicalRootFor(repositoryDir) {
  if (typeof repositoryDir !== "string" || !repositoryDir) return "";
  try {
    const commonDir = execFileSync(
      "git",
      ["-C", repositoryDir, "rev-parse", "--path-format=absolute", "--git-common-dir"],
      { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000 },
    ).trim();
    return commonDir ? resolvedPath(dirname(commonDir)) : "";
  } catch {
    return "";
  }
}

// Registered repositories with resolved roots; null when the registry is
// missing or unreadable.
function readRegistry(env, home) {
  const reposFile = env.AIDEVOPS_REPOS_JSON || join(home, ".config", "aidevops", "repos.json");
  try {
    const reposConfig = JSON.parse(readFileSync(reposFile, "utf8"));
    const entries = Array.isArray(reposConfig?.initialized_repos)
      ? reposConfig.initialized_repos.filter((entry) => typeof entry?.path === "string" && entry.path)
      : [];
    const registered = entries.map((entry) => ({ entry, root: resolvedPath(expandHome(entry.path, home)) }));
    return { reposConfig, registered };
  } catch {
    return null;
  }
}

// GH#41159: opt-in per repository via repos.json `initialized_repos[]`
// `isolate_external_reads: true` (a registry a worktree cannot edit). Returns
// null, keeping the default all-worktrees allow, whenever the session's
// repository, its registration or the flag cannot be resolved.
export function resolveExternalReadIsolation(repositoryDir, env = process.env, home = homedir()) {
  const canonicalRoot = canonicalRootFor(repositoryDir);
  const registry = canonicalRoot ? readRegistry(env, home) : null;
  const own = registry?.registered.find(({ root }) => root === canonicalRoot);
  const worktreeName = own?.entry.isolate_external_reads === true
    ? repoWorktreeName(canonicalRoot, registry.reposConfig, home)
    : "";
  if (!SAFE_WORKTREE_NAME.test(worktreeName)) return null;
  const collidingNames = [...new Set(registry.registered
    .filter(({ root }) => root !== canonicalRoot)
    .map(({ root }) => repoWorktreeName(root, registry.reposConfig, home))
    .filter((name) => SAFE_WORKTREE_NAME.test(name) && name.startsWith(`${worktreeName}-`)))].sort();
  return { worktreeName, collidingNames };
}
