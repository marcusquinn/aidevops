// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { readFileSync } from "node:fs";
import { duplicateInstructionReference } from "./context-catalogue.mjs";

// OpenCode 1's Read tool appends a <system-reminder> containing each nearby
// AGENTS.md that is not already a system instruction *by path*. A repository
// copy of the framework guide (for example `.agents/AGENTS.md` in the aidevops
// repo) is byte-identical to the loaded `~/.aidevops/agents/AGENTS.md`, so the
// same ~24K characters were stored again in the conversation (GH#32444).
//
// Only an exact `Instructions from: <path>\n<file body>` document whose body is
// byte-identical to an instruction file already in this session's system prompt
// becomes a pointer. The rewrite happens once in tool.execute.after, before the
// tool result is stored, so later requests replay identical bytes and the prompt
// cache prefix stays stable. Differing, unreadable or unmatched content is kept.
//
// V2 supplies synthetic messages separately. Only project the current request:
// never change persisted messages, replay data, or user-authored lookalikes.

function systemDocuments(parts) {
  const documents = new Map();
  for (const part of parts) {
    const text = typeof part === "string" ? part : part?.text;
    if (typeof text !== "string") continue;
    const entries = part?.metadata?.experimental?.instructions;
    const sources = Array.isArray(entries) ? entries.map((entry) => entry?.text) : [];
    for (const source of [text, ...sources]) {
      if (typeof source !== "string" || !text.includes(source)) continue;
      const match = /^Instructions from: (\/[^\r\n]+\/AGENTS\.md)\n([\s\S]+)$/.exec(source);
      if (match && !match[2].includes("\nInstructions from: ")) documents.set(match[2], match[1]);
    }
  }
  return documents;
}

// OpenCode 2.4.6 SessionRequestMessage.metadata is stored message metadata,
// distinct from providerMetadata. Older hosts may omit it; keep all text then.
export function compactV2Reminders(system, messages) {
  if (!Array.isArray(system) || !Array.isArray(messages)) return messages;
  let documents;
  return messages.map((message) => {
    const paths = message?.metadata?.instruction?.paths;
    if (message?.role !== "user" || !Array.isArray(paths) || paths.length !== 1) return message;
    const source = paths[0];
    if (typeof source !== "string" || !/^\/[^\r\n]+\/AGENTS\.md$/.test(source)) return message;
    const content = message.content;
    const part = Array.isArray(content) && content.length === 1 ? content[0] : null;
    const text = part?.type === "text" ? part.text : content;
    const header = `Instructions from: ${source}\n`;
    if (typeof text !== "string" || !text.startsWith(header)) return message;
    documents ??= systemDocuments(system);
    const loaded = documents.get(text.slice(header.length));
    if (!loaded || loaded === source) return message;
    const pointer = duplicateInstructionReference(source, loaded);
    if (pointer.length >= text.length) return message;
    return { ...message, content: part ? [{ ...part, text: pointer }] : pointer };
  });
}

const MAX_SESSIONS = 200;
const INSTRUCTION_HEADER = /(?:^|\n)Instructions from: ([^\n]+)\n/g;

function readText(path, readFile) {
  try {
    return readFile(path);
  } catch {
    return null;
  }
}

/** Collect `Instructions from:` sources from separate or joined system strings. */
export function extractInstructionSources(system) {
  const sources = new Set();
  for (const text of Array.isArray(system) ? system : []) {
    if (typeof text !== "string") continue;
    for (const match of text.matchAll(INSTRUCTION_HEADER)) sources.add(match[1]);
  }
  return sources;
}

/** Remember one session's system instruction sources (bounded LRU). */
function rememberSessionSources(sessions, sessionID, system) {
  if (!sessionID) return;
  const sources = extractInstructionSources(system);
  if (sources.size === 0) return;
  sessions.delete(sessionID);
  sessions.set(sessionID, sources);
  while (sessions.size > MAX_SESSIONS) sessions.delete(sessions.keys().next().value);
}

/** Return a different loaded source whose body is byte-identical, or null. */
function findLoadedCopy(sources, path, body, readFile) {
  for (const source of sources) {
    if (source !== path && readText(source, readFile) === body) return source;
  }
  return null;
}

/** System sources for an OpenCode 1 Read result that appended instruction reminders. */
function readReminderSources(sessions, input, output) {
  const isReadText = input?.tool === "read" && typeof output?.output === "string";
  const loaded = isReadText ? output.metadata?.loaded : undefined;
  if (!Array.isArray(loaded) || loaded.length === 0) return null;
  return sessions.get(input.sessionID) ?? null;
}

/** Replace one appended reminder document with a pointer; returns 1 when replaced. */
function compactLoadedDocument(output, path, sources, readFile) {
  const body = typeof path === "string" ? readText(path, readFile) : null;
  const document = body ? `Instructions from: ${path}\n${body}` : null;
  const loadedCopy = document && output.output.includes(document)
    ? findLoadedCopy(sources, path, body, readFile)
    : null;
  if (!loadedCopy) return 0;
  output.output = output.output.replace(document, () => duplicateInstructionReference(path, loadedCopy));
  return 1;
}

/** @returns {number} count of reminder documents replaced by pointers */
function compactReadOutput(sessions, readFile, input, output) {
  const sources = readReminderSources(sessions, input, output);
  if (!sources) return 0;
  let replaced = 0;
  for (const path of output.metadata.loaded) replaced += compactLoadedDocument(output, path, sources, readFile);
  return replaced;
}

/**
 * @param {{ readFile?: (path: string) => string }} [options]
 */
export function createInstructionReminderCompactor(options = {}) {
  const readFile = options.readFile ?? ((path) => readFileSync(path, "utf8"));
  const sessions = new Map();
  return {
    rememberSystem: (sessionID, system) => rememberSessionSources(sessions, sessionID, system),
    compactReadOutput: (input, output) => compactReadOutput(sessions, readFile, input, output),
  };
}
