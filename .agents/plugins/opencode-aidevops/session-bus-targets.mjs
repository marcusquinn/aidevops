// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t18886/GH#37149: resolve a session-bus `to` argument (session ID, handle,
// #issue, PR#n, worktree, repo, title words, or a t18892 channel binding) to
// one live presence record.
// t18895: matchSessions returns every live record on a target, for `who`.

import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";

import { busRoot, isSafeId } from "./session-bus-files.mjs";
import { readRecentSessions } from "./session-bus-presence-store.mjs";
import {
  CHANNEL_TARGET_PREFIX,
  channelLabel,
  isChannelTarget,
  parseChannelRef,
  readBinding,
} from "./session-bus-bindings.mjs";

const SELF_TARGET = "that target is this session; messages to yourself are rejected";

function expandHome(path) {
  const text = String(path || "");
  return text.startsWith("~/") ? join(homedir(), text.slice(2)) : text;
}

const sameText = (left, right) => String(left || "").toLowerCase() === String(right || "").toLowerCase();

function matchesNumber(pattern, query, value) {
  const match = pattern.exec(query);
  return Boolean(match) && value === Number(match[1]);
}

function matchesWorktree(record, query) {
  const path = expandHome(query).replace(/\/+$/, "");
  return Boolean(path) && (record.worktree === path || basename(String(record.worktree || "")) === path);
}

const repoName = (record) => String(record.repo || "").split("/").pop();

// GH#37630: `@xxxxxx` is the session-ID tail shown in session titles; a bare
// tail of 6+ characters also matches, after the repo and worktree tiers.
const EXPLICIT_ADDRESS = /^@[a-z0-9]{6,}$/i;
function matchesSessionTail(record, tail) {
  return String(record.session_id || "").toLowerCase().endsWith(tail.toLowerCase());
}

// Do not fall back to a title mention, or silently pick the other session
// when an explicit address collides with the sender's own ID.
// GH#43797: when no live session matches `@xxxxxx`, fall back fail-closed to a
// unique recently seen session ID so messages wait in its inbox instead of
// dropping when an idle project unloads.
function addressResult(records, query, selfID, root, now) {
  const tail = query.slice(1);
  const found = records.filter((record) => matchesSessionTail(record, tail));
  if (found.length) return tierResult(found, query, found.length === 1 ? selfID : "");
  const recent = readRecentSessions(root, now === undefined ? {} : { now })
    .filter((record) => matchesSessionTail(record, tail));
  if (!recent.length) return { error: `no live session matches "${query}"; run list to see sessions` };
  const others = recent.filter((record) => record.session_id !== selfID);
  if (others.length === 0) return { error: SELF_TARGET };
  if (others.length === 1) return { record: null, sessionID: others[0].session_id, recent: others[0], offline: true };
  return {
    error: `no live session matches "${query}", and ${others.length} recent offline sessions share that address; use a full session ID`,
    candidates: others,
  };
}

// Exact tiers first; the first tier with any match wins. Several matches in
// that tier are ambiguous: the caller gets the candidates, never a guess.
const TARGET_TIERS = [
  (record, query) => record.session_id === query,
  (record, query) => sameText(record.handle, query),
  (record, query) => matchesNumber(/^(?:issue\s*|gh)?#(\d+)$/i, query, record.issue),
  (record, query) => matchesNumber(/^pr\s*#?(\d+)$/i, query, record.pr),
  matchesWorktree,
  (record, query) => sameText(record.repo, query) || sameText(repoName(record), query),
  (record, query) => /^[a-z0-9]{6,}$/i.test(query) && matchesSessionTail(record, query),
  (record, query) => query.length >= 4 && String(record.title || "").toLowerCase().includes(query.toLowerCase()),
];

function tierResult(found, query, selfID) {
  const others = found.filter((record) => record.session_id !== selfID);
  if (others.length === 0) return { error: SELF_TARGET };
  if (others.length === 1) return { record: others[0] };
  return { error: `target "${query}" matches ${others.length} sessions; use a handle or session ID`, candidates: others };
}

// A session ID with no live record is still addressable: the message waits
// in its inbox until that session resumes.
function offlineResult(query, selfID) {
  if (!isSafeId(query) || (!query.startsWith("ses_") && !query.startsWith("agy_"))) {
    return { error: `no live OpenCode session matches "${query}"; run list to see sessions` };
  }
  if (query === selfID) return { error: SELF_TARGET };
  return { record: null, sessionID: query, offline: true };
}

// t18892: `channel:<app>:<channel>` resolves only through its binding, and
// only to a live session. A dead bound session is an error with code 3
// (`notLive`); it never falls back to another session or to the inbox.
function channelResult(records, query, selfID, root) {
  let chat;
  try {
    chat = parseChannelRef(query.slice(CHANNEL_TARGET_PREFIX.length));
  } catch (error) {
    return { error: `invalid target "${query}": ${error.message}` };
  }
  const label = channelLabel(chat);
  const binding = readBinding(root, chat.app, chat.channel);
  if (!binding) return { error: `${label} is not bound; run: aidevops sessions bind ${chat.app} ${chat.channel} <target>` };
  if (binding.session_id === selfID) return { error: SELF_TARGET };
  const record = records.find((candidate) => candidate.session_id === binding.session_id);
  if (!record) {
    return { error: `${label} is bound to ${binding.session_id}, which is not live; rebind it or launch a new session`, notLive: true, binding };
  }
  return { record, binding };
}

/**
 * Resolve `to` against live presence records. `root` is only read for
 * `channel:` targets (default: the bus root from the environment).
 */
export function resolveTarget(records, to, selfID = "", { root = busRoot(), now } = {}) {
  const query = String(to || "").trim();
  if (!query) return { error: "missing target: pass `to` (session ID, @id, handle, #issue, PR#n, repo, worktree or channel:<app>:<channel>)" };
  if (isChannelTarget(query)) return channelResult(records, query, selfID, root);
  if (EXPLICIT_ADDRESS.test(query)) return addressResult(records, query, selfID, root, now);
  for (const matches of TARGET_TIERS) {
    const found = records.filter((record) => matches(record, query));
    if (found.length > 0) return tierResult(found, query, selfID);
  }
  return offlineResult(query, selfID);
}

// ---------------------------------------------------------------------------
// t18895: every live session on a target, for `who`, pre-work and claim checks
// ---------------------------------------------------------------------------

const looksLikePath = (query) => /^[./~]/.test(query) || query.includes("/");

function normalizePath(query, cwd) {
  return resolve(cwd || process.cwd(), expandHome(query)).replace(/\/+$/, "") || "/";
}

/** A path is inside a session's Git worktree (never its bare directory, which may be a parent like ~/Git). */
function worktreeContains(record, path) {
  const root = String(record.worktree || "").replace(/\/+$/, "");
  return Boolean(root) && (path === root || path.startsWith(`${root}/`));
}

function whoPredicate(query, cwd) {
  if (EXPLICIT_ADDRESS.test(query)) return (record) => matchesSessionTail(record, query.slice(1));
  const checks = [
    (record) => record.session_id === query || sameText(record.handle, query),
    (record) => sameText(record.repo, query) || sameText(repoName(record), query),
  ];
  const issue = /^(?:issue\s*|gh)?#(\d+)$/i.exec(query);
  if (issue) checks.push((record) => record.issue === Number(issue[1]));
  const pr = /^pr\s*#?(\d+)$/i.exec(query);
  if (pr) checks.push((record) => record.pr === Number(pr[1]));
  if (looksLikePath(query)) {
    const path = normalizePath(query, cwd);
    checks.push((record) => worktreeContains(record, path));
  }
  return (record) => checks.some((check) => check(record));
}

/**
 * Every live record working on `target` (#issue, PR#n, repo slug or name,
 * handle, session ID, worktree or file path), excluding the caller. Unlike
 * resolveTarget this never picks one: callers show all of them.
 * @param {object} options - { selfID, cwd (resolves relative paths), repo (only this repo) }
 */
export function matchSessions(records, target, { selfID = "", cwd = "", repo = "" } = {}) {
  const query = String(target || "").trim();
  if (!query) throw new Error("missing target: #issue, PR#n, repo, worktree or file path");
  const matches = whoPredicate(query, cwd);
  const inScope = (record) => !repo || sameText(record.repo, repo);
  return records.filter((record) => record.session_id !== selfID && inScope(record) && matches(record));
}

/**
 * t19157: the bus is local, so a `who` miss on #N or PR#n says nothing about
 * workers on other runners. Returns a hint naming the GitHub read that shows
 * their claim, or "" for non-issue targets.
 */
export function crossRunnerHint(targets, repo = "") {
  const slug = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(String(repo || "")) ? ` --repo ${repo}` : "";
  const reads = [];
  for (const target of targets) {
    const query = String(target || "").trim();
    const issue = /^(?:issue\s*|gh)?#(\d+)$/i.exec(query);
    const pr = /^pr\s*#?(\d+)$/i.exec(query);
    if (issue) reads.push(`gh issue view ${issue[1]}${slug} --json assignees,labels`);
    else if (pr) reads.push(`gh pr view ${pr[1]}${slug} --json author,assignees,labels`);
  }
  if (reads.length === 0) return "";
  return `Workers on other runners are not on this bus; GitHub shows their claim: ${reads.slice(0, 3).join("; ")}`;
}

/** The `who` no-match line for the tool and CLI, with crossRunnerHint when it applies. */
export function noLocalSessionText(targets, repo = "") {
  const hint = crossRunnerHint(targets, repo);
  return `No other live session is working on ${targets.join(", ")}.${hint ? ` ${hint}` : ""}`;
}

/** matchSessions for several targets: each live record once. */
export function matchAnySessions(records, targets, options = {}) {
  if (targets.length === 0) throw new Error("who needs a target: #issue, PR#n, repo, worktree or file path");
  const found = new Map();
  for (const target of targets) {
    for (const record of matchSessions(records, target, options)) found.set(record.session_id, record);
  }
  return [...found.values()];
}
