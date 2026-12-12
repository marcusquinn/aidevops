// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { duplicateInstructionReference } from "./context-catalogue.mjs";

// The host may join system parts. Metadata is not proof of delivery unless
// the document is also present in this request's actual text.
function deliveredSources(part) {
  const text = typeof part === "string" ? part : part?.text;
  if (typeof text !== "string") return [];
  const entries = part?.metadata?.experimental?.instructions;
  if (!Array.isArray(entries)) return [text];
  const delivered = [];
  for (const entry of entries) {
    const source = entry?.text;
    if (typeof source !== "string" || !text.includes(source)) continue;
    // 2.4.6 joins the global and project guides in ONE core metadata
    // entry. Split only at its native separator, never trim a body or
    // search arbitrary system prose for something resembling a guide.
    if (typeof entry.key === "string" && entry.key.startsWith("core/instruction") && source.startsWith("Instructions from: ")) {
      delivered.push(...source.split(/\n\n(?=Instructions from: \/[^\r\n]+\/AGENTS\.md\n)/));
    } else {
      delivered.push(source);
    }
  }
  return [text, ...delivered];
}

function systemDocuments(parts) {
  const documents = new Map();
  for (const source of parts.flatMap(deliveredSources)) {
    const match = /^Instructions from: (\/[^\r\n]+\/AGENTS\.md)\n([\s\S]+)$/.exec(source);
    if (match && !match[2].includes("\nInstructions from: ")) documents.set(match[2], match[1]);
  }
  return documents;
}

// OpenCode 2.4.6 SessionRequestMessage.metadata is stored message metadata,
// distinct from providerMetadata. Older hosts may omit it; keep all text then.
function nativeReminder(message) {
  const paths = message?.metadata?.instruction?.paths;
  if (message?.role !== "user" || !Array.isArray(paths) || paths.length !== 1) return null;
  const source = paths[0];
  if (typeof source !== "string" || !/^\/[^\r\n]+\/AGENTS\.md$/.test(source)) return null;
  const content = message.content;
  const part = Array.isArray(content) && content.length === 1 ? content[0] : null;
  const text = part?.type === "text" ? part.text : content;
  const header = `Instructions from: ${source}\n`;
  if (typeof text !== "string" || !text.startsWith(header)) return null;
  return { source, part, text, body: text.slice(header.length) };
}

// Only project the current request. Never edit stored messages or replay data.
export function compactV2Reminders(system, messages) {
  if (!Array.isArray(system) || !Array.isArray(messages)) return messages;
  let documents;
  return messages.map((message) => {
    const reminder = nativeReminder(message);
    if (!reminder) return message;
    const { source, part, text, body } = reminder;
    documents ??= systemDocuments(system);
    const loaded = documents.get(body);
    if (!loaded || loaded === source) return message;
    const pointer = duplicateInstructionReference(source, loaded);
    if (pointer.length >= text.length) return message;
    return { ...message, content: part ? [{ ...part, text: pointer }] : pointer };
  });
}
