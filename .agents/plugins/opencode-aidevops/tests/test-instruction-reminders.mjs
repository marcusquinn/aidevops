// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
import { test } from "node:test";
import assert from "node:assert/strict";
import { createInstructionReminderCompactor, extractInstructionSources } from "../instruction-reminders.mjs";
import { compactV2Reminders } from "../v2-instruction-reminders.mjs";

const GUIDE = "# Guide\nRule one.\nRule two.\n";
const LOADED = "/home/user/.aidevops/agents/AGENTS.md";
const REPO_COPY = "/repo/.agents/AGENTS.md";
const OTHER = "/repo/.agents/tools/AGENTS.md";

test("V2 factors only native single-document copies still present in this request", () => {
  const body = GUIDE.repeat(20);
  const text = `Instructions from: ${REPO_COPY}\n${body}`;
  const loaded = `Instructions from: ${LOADED}\n${body}`;
  const metadata = { instruction: { paths: [REPO_COPY] } };
  const reminder = { role: "user", metadata, content: [{ type: "text", text }] };
  const joined = { text: `prefix\n${loaded}`, metadata: { experimental: { instructions: [{ text: loaded }] } } };
  const [result] = compactV2Reminders([joined], [reminder]);
  assert.ok(result.content[0].text.includes(LOADED));
  assert.ok(result.content[0].text.includes(REPO_COPY));
  assert.equal(reminder.content[0].text, text);
  assert.equal(compactV2Reminders([], [reminder])[0], reminder);
  for (const other of [
    { ...reminder, metadata: undefined },
    { ...reminder, role: "assistant" },
    { ...reminder, metadata: { instruction: { paths: [OTHER] } } },
    { ...reminder, content: text.trimEnd() },
    { ...reminder, content: [...reminder.content, { type: "text", text: "extra" }] },
  ]) assert.equal(compactV2Reminders([loaded], [other])[0], other);
  assert.equal(compactV2Reminders([{ ...joined, text: "removed" }], [reminder])[0], reminder);
});

test("2.4.6 joins two guides inside a single delivered core instruction entry", () => {
  const body = GUIDE.repeat(20);
  const document = `Instructions from: ${LOADED}\n${body}`;
  const entry = `${document}\n\nInstructions from: /repo/AGENTS.md\nDifferent local rules.\n`;
  const message = { role: "user", metadata: { instruction: { paths: [REPO_COPY] } },
    content: `Instructions from: ${REPO_COPY}\n${body}` };
  function project(source, key = "core/instructions", text = source) {
    const metadata = { experimental: { instructions: [{ key, text: source }] } };
    return compactV2Reminders([{ text: `prefix\n${text}\nsuffix`, metadata }], [message])[0];
  }
  assert.ok(project(entry).content.includes(LOADED));
  assert.equal(project(entry, "another-plugin"), message);
  assert.equal(project(entry, "core/instructions", document), message);
  assert.equal(project(entry.replace("Rule one.", "Rule one. ")), message);
  assert.equal(project(entry.replace("\n\nInstructions", "\nInstructions")), message);
});

function files(map) {
  return (path) => {
    if (!(path in map)) throw new Error(`ENOENT: ${path}`);
    return map[path];
  };
}

// Mirrors OpenCode 1.18 Read output: body, then a reminder with each loaded document.
function readOutput(paths, contents) {
  const documents = paths.map((path) => `Instructions from: ${path}\n${contents[path]}`);
  return `<path>/repo/.agents/x.md</path>\n<content>\n1: hi\n</content>\n\n<system-reminder>\n${documents.join("\n\n")}\n</system-reminder>`;
}

test("extracts instruction sources from separate and joined system strings", () => {
  const sources = extractInstructionSources([
    `Instructions from: ${LOADED}\n${GUIDE}`,
    `prefix\nInstructions from: /a/AGENTS.md\nbody\n\nInstructions from: /b/AGENTS.md\nbody`,
    42,
  ]);
  assert.deepEqual([...sources], [LOADED, "/a/AGENTS.md", "/b/AGENTS.md"]);
});

test("replaces only a byte-identical reminder with a pointer and keeps metadata", () => {
  const contents = { [LOADED]: GUIDE, [REPO_COPY]: GUIDE, [OTHER]: "# Tools only\n" };
  const compactor = createInstructionReminderCompactor({ readFile: files(contents) });
  compactor.rememberSystem("s1", [`Instructions from: ${LOADED}\n${GUIDE}`]);
  const output = { output: readOutput([REPO_COPY, OTHER], contents), metadata: { loaded: [REPO_COPY, OTHER] } };

  assert.equal(compactor.compactReadOutput({ tool: "read", sessionID: "s1" }, output), 1);
  assert.ok(output.output.includes(`Instructions from: ${REPO_COPY}\nThe complete instruction body is byte-identical to the already loaded instructions from: ${LOADED}.`));
  assert.ok(!output.output.includes(`Instructions from: ${REPO_COPY}\n${GUIDE}`));
  assert.ok(output.output.includes(`Instructions from: ${OTHER}\n# Tools only\n`), "different guidance stays verbatim");
  assert.ok(output.output.endsWith("</system-reminder>"));
  assert.deepEqual(output.metadata.loaded, [REPO_COPY, OTHER], "host dedupe metadata is untouched");
});

test("fails open for other tools, unknown sessions, differing bodies and unreadable files", () => {
  const contents = { [LOADED]: GUIDE, [REPO_COPY]: `${GUIDE}local change\n` };
  const compactor = createInstructionReminderCompactor({ readFile: files(contents) });
  compactor.rememberSystem("s1", [`Instructions from: ${LOADED}\n${GUIDE}`]);
  const original = readOutput([REPO_COPY], contents);
  const cases = [
    [{ tool: "bash", sessionID: "s1" }, { output: original, metadata: { loaded: [REPO_COPY] } }],
    [{ tool: "read", sessionID: "other" }, { output: original, metadata: { loaded: [REPO_COPY] } }],
    [{ tool: "read", sessionID: "s1" }, { output: original, metadata: { loaded: [REPO_COPY] } }],
    [{ tool: "read", sessionID: "s1" }, { output: original, metadata: { loaded: ["/missing/AGENTS.md"] } }],
    [{ tool: "read", sessionID: "s1" }, { output: original, metadata: {} }],
  ];
  for (const [input, output] of cases) {
    assert.equal(compactor.compactReadOutput(input, output), 0);
    assert.equal(output.output, original);
  }
});

test("the same input produces identical bytes for stable prompt caching", () => {
  const contents = { [LOADED]: GUIDE, [REPO_COPY]: GUIDE };
  const compactor = createInstructionReminderCompactor({ readFile: files(contents) });
  compactor.rememberSystem("s1", [`Instructions from: ${LOADED}\n${GUIDE}`]);
  const first = { output: readOutput([REPO_COPY], contents), metadata: { loaded: [REPO_COPY] } };
  const second = { output: readOutput([REPO_COPY], contents), metadata: { loaded: [REPO_COPY] } };
  compactor.compactReadOutput({ tool: "read", sessionID: "s1" }, first);
  compactor.compactReadOutput({ tool: "read", sessionID: "s1" }, second);
  assert.equal(first.output, second.output);
});
