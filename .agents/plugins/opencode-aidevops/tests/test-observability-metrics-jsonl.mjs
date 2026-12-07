// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  appendMetricsRecord,
  buildMetricsRecord,
  clearGitMetadataCache,
  normalizeProjectName,
  parseRepoSlugFromRemoteUrl,
  resolveGitMetadata,
} from "../observability-metrics-jsonl.mjs";

const SAMPLE_MSG = {
  providerID: "anthropic",
  modelID: "claude-sonnet-4-6",
  sessionID: "ses-obs-test",
  id: "msg-1",
  finish: "stop",
  tokens: { input: 100, output: 50, cache: { read: 20, write: 10 } },
};

const SAMPLE_COSTS = { total: 0.01, input: 0.004, output: 0.006 };

function createCanonicalAndWorktreeFixture(root) {
  const canonical = join(root, "sample-app");
  const gitDir = join(canonical, ".git");
  const wtGitDir = join(gitDir, "worktrees", "sample-app-feature-demo");
  const worktree = join(root, "_worktrees", "sample-app-sample-app-feature-auto-20261207-gh123");
  const worktreeSubdir = join(worktree, "apps", "web");

  mkdirSync(wtGitDir, { recursive: true });
  mkdirSync(worktreeSubdir, { recursive: true });

  writeFileSync(join(gitDir, "HEAD"), "ref: refs/heads/main\n");
  writeFileSync(
    join(gitDir, "config"),
    '[core]\n\trepositoryformatversion = 0\n[remote "origin"]\n\turl = git@github.com:acme/sample-app.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n',
  );

  writeFileSync(join(wtGitDir, "HEAD"), "ref: refs/heads/feature/auto-gh123\n");
  writeFileSync(join(wtGitDir, "commondir"), "../..\n");
  writeFileSync(join(worktree, ".git"), `gitdir: ${wtGitDir}\n`);

  return { canonical, worktree, worktreeSubdir, wtGitDir };
}

test("resolves canonical project, live branch, and repo_slug for canonical repo and linked worktree", () => {
  clearGitMetadataCache();
  const root = mkdtempSync(join(tmpdir(), "aidevops-metrics-jsonl-"));
  try {
    const { canonical, worktree, worktreeSubdir, wtGitDir } = createCanonicalAndWorktreeFixture(root);

    const canonicalRec = buildMetricsRecord(SAMPLE_MSG, SAMPLE_COSTS, canonical);
    assert.equal(canonicalRec.project, "sample-app");
    assert.equal(canonicalRec.repo_slug, "acme/sample-app");
    assert.equal(canonicalRec.git_branch, "main");

    const wtRec = buildMetricsRecord(SAMPLE_MSG, SAMPLE_COSTS, worktree);
    assert.equal(wtRec.project, "sample-app");
    assert.equal(wtRec.repo_slug, "acme/sample-app");
    assert.equal(wtRec.git_branch, "feature/auto-gh123");

    const subRec = buildMetricsRecord(SAMPLE_MSG, SAMPLE_COSTS, worktreeSubdir);
    assert.equal(subRec.project, "sample-app");
    assert.equal(subRec.repo_slug, "acme/sample-app");
    assert.equal(subRec.git_branch, "feature/auto-gh123");

    // Branch switches in an already-cached worktree must reflect live HEAD immediately.
    writeFileSync(join(wtGitDir, "HEAD"), "0123456789abcdef0123456789abcdef01234567\n");
    const detachedRec = buildMetricsRecord(SAMPLE_MSG, SAMPLE_COSTS, worktree);
    assert.equal(detachedRec.project, "sample-app");
    assert.equal(detachedRec.git_branch, "0123456789ab");
  } finally {
    clearGitMetadataCache();
    rmSync(root, { recursive: true, force: true });
  }
});

test("falls back cleanly when path is deleted, non-git, or null", () => {
  clearGitMetadataCache();
  const root = mkdtempSync(join(tmpdir(), "aidevops-metrics-nongit-"));
  try {
    const nonGitDir = join(root, "plain-project");
    mkdirSync(nonGitDir, { recursive: true });
    assert.deepEqual(resolveGitMetadata(nonGitDir), {
      project: "plain-project",
      gitBranch: null,
      repoSlug: null,
    });

    assert.equal(
      normalizeProjectName("/work/_worktrees/myrepo-myrepo-feature-auto-20261206-gh999"),
      "myrepo",
    );
    assert.equal(
      normalizeProjectName("/work/_worktrees/aidevops-bugfix-observability-fix"),
      "aidevops",
    );
    assert.equal(normalizeProjectName("/work/foo-foo"), "foo-foo");
    assert.deepEqual(resolveGitMetadata(null), {
      project: null,
      gitBranch: null,
      repoSlug: null,
    });
  } finally {
    clearGitMetadataCache();
    rmSync(root, { recursive: true, force: true });
  }
});

test("parseRepoSlugFromRemoteUrl handles SSH, HTTPS, credentials, quoted config values, nested groups, and ignores local paths", () => {
  assert.equal(parseRepoSlugFromRemoteUrl("git@github.com:acme/widget.git"), "acme/widget");
  assert.equal(parseRepoSlugFromRemoteUrl("https://github.com/acme/widget.git"), "acme/widget");
  const credUrl = ["https://", "user", ":", "placeholder", "@github.com/acme/widget.git"].join("");
  assert.equal(parseRepoSlugFromRemoteUrl(credUrl), "acme/widget");
  assert.equal(parseRepoSlugFromRemoteUrl(`"${credUrl}"`), "acme/widget");
  assert.equal(parseRepoSlugFromRemoteUrl('"https://github.com/acme/widget.git" # comment'), "acme/widget");
  assert.equal(
    parseRepoSlugFromRemoteUrl("ssh://git@gitlab.example.com:2222/group/sub/widget.git"),
    "group/sub/widget",
  );
  assert.equal(parseRepoSlugFromRemoteUrl("/srv/git/widget.git"), null);
  assert.equal(parseRepoSlugFromRemoteUrl("file:///srv/git/widget.git"), null);
  assert.equal(parseRepoSlugFromRemoteUrl(""), null);
});

test("handles deep subdirectories, missing paths under ancestor repos, separate git dirs, bare vs non-bare .git names, and quoted origin config", () => {
  clearGitMetadataCache();
  const root = mkdtempSync(join(tmpdir(), "aidevops-metrics-edge-"));
  try {
    // 1. Deep (>17 levels) subdirectory inside canonical repo with quoted origin URL
    const hostRepo = join(root, "host");
    const hostGit = join(hostRepo, ".git");
    mkdirSync(hostGit, { recursive: true });
    writeFileSync(join(hostGit, "HEAD"), "ref: refs/heads/develop\n");
    const quotedCredUrl = ['"', "https://", "user", ":", "placeholder", "@github.com/acme/host.git", '"'].join("");
    writeFileSync(join(hostGit, "config"), `[remote "origin"]\n\turl = ${quotedCredUrl}\n`);
    const deepSubdir = join(hostRepo, ...Array.from({ length: 18 }, (_, i) => `d${i}`));
    mkdirSync(deepSubdir, { recursive: true });
    assert.deepEqual(resolveGitMetadata(deepSubdir), {
      project: "host",
      gitBranch: "develop",
      repoSlug: "acme/host",
    });

    // 2. Missing path nested under an ancestor Git repo must fall back, not inherit ancestor repo
    const missingNested = join(hostRepo, "_worktrees", "widget-feature-demo");
    assert.deepEqual(resolveGitMetadata(missingNested), {
      project: "widget",
      gitBranch: null,
      repoSlug: null,
    });

    // 3. Separate git dir / submodule without commondir uses checkout directory name
    const separateCheckout = join(root, "widget");
    const separateStore = join(root, "metadata", "store");
    mkdirSync(separateCheckout, { recursive: true });
    mkdirSync(separateStore, { recursive: true });
    writeFileSync(join(separateStore, "HEAD"), "ref: refs/heads/main\n");
    writeFileSync(join(separateStore, "config"), '[remote "origin"]\n\turl = git@github.com:acme/widget.git\n');
    writeFileSync(join(separateCheckout, ".git"), `gitdir: ${separateStore}\n`);
    assert.deepEqual(resolveGitMetadata(separateCheckout), {
      project: "widget",
      gitBranch: "main",
      repoSlug: "acme/widget",
    });

    // 4. Non-bare checkout named `widget.git` keeps `.git`, while bare canonical repo strips `.git`
    const nonBareDotGit = join(root, "widget.git");
    mkdirSync(join(nonBareDotGit, ".git"), { recursive: true });
    writeFileSync(join(nonBareDotGit, ".git", "HEAD"), "ref: refs/heads/main\n");
    assert.equal(resolveGitMetadata(nonBareDotGit).project, "widget.git");

    const bareRepo = join(root, "bare-app.git");
    const bareWtGit = join(bareRepo, "worktrees", "wt1");
    const bareWt = join(root, "wt1");
    mkdirSync(bareWtGit, { recursive: true });
    mkdirSync(bareWt, { recursive: true });
    writeFileSync(join(bareWtGit, "HEAD"), "ref: refs/heads/feat/x\n");
    writeFileSync(join(bareWtGit, "commondir"), "../..\n");
    writeFileSync(join(bareWt, ".git"), `gitdir: ${bareWtGit}\n`);
    assert.equal(resolveGitMetadata(bareWt).project, "bare-app");
  } finally {
    clearGitMetadataCache();
    rmSync(root, { recursive: true, force: true });
  }
});

test("appendMetricsRecord writes valid JSONL with normalized git metadata", () => {
  clearGitMetadataCache();
  const root = mkdtempSync(join(tmpdir(), "aidevops-metrics-append-"));
  try {
    const { worktree } = createCanonicalAndWorktreeFixture(root);
    const obsDir = join(root, "obs");
    const rec = buildMetricsRecord(SAMPLE_MSG, SAMPLE_COSTS, worktree);
    assert.equal(appendMetricsRecord(obsDir, rec), true);
    const lines = readFileSync(join(obsDir, "metrics.jsonl"), "utf8").trim().split("\n");
    assert.equal(lines.length, 1);
    const parsed = JSON.parse(lines[0]);
    assert.equal(parsed.project, "sample-app");
    assert.equal(parsed.repo_slug, "acme/sample-app");
    assert.equal(parsed.git_branch, "feature/auto-gh123");
    assert.equal(parsed.cost_total, 0.01);
  } finally {
    clearGitMetadataCache();
    rmSync(root, { recursive: true, force: true });
  }
});
