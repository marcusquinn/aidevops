// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Extracts the body of the Nth `script: |` step from a workflow file.
// Used by workflow-script-probe.mjs. Throws Error on invalid selection.

const indentOf = line => line.length - line.trimStart().length;
const isBlank = line => line.trim() === '';
const SCRIPT_KEY = /^\s*script:\s*\|[-+]?\s*(?:#.*)?$/;

// Index of the last line belonging to the block that starts at `from`.
function blockEnd(lines, from, indent) {
  let i = from;
  while (i + 1 < lines.length && (isBlank(lines[i + 1]) || indentOf(lines[i + 1]) > indent)) i++;
  return i;
}

function findScriptStarts(lines) {
  const starts = [];
  for (let i = 0; i < lines.length; i++) {
    if (!SCRIPT_KEY.test(lines[i])) continue;
    starts.push(i);
    // Do not mistake JavaScript text inside a block for another YAML key.
    i = blockEnd(lines, i, indentOf(lines[i]));
  }
  return starts;
}

function selectStart(starts, stepNumber) {
  if (starts.length === 0) throw new Error('no `script: |` step found in workflow');
  if (!Number.isInteger(stepNumber) || stepNumber < 1 || stepNumber > starts.length) {
    throw new Error(`--step ${stepNumber} out of range (workflow has ${starts.length} script step(s))`);
  }
  return starts[stepNumber - 1];
}

function stepUses(lines, at) {
  const keyIndent = indentOf(lines[at]);
  // Locate the step start: nearest preceding "- " item at lower indent.
  let begin = at;
  while (begin > 0 && !(/^\s*-\s/.test(lines[begin]) && indentOf(lines[begin]) < keyIndent)) begin--;
  const stepIndent = indentOf(lines[begin]);
  let end = at + 1;
  while (end < lines.length && (isBlank(lines[end]) || indentOf(lines[end]) > stepIndent)) end++;
  const stepText = lines.slice(begin, end)
    .filter((line, i) => i === 0 || indentOf(line) === stepIndent + 2).join('\n');
  const match = /^\s*(?:-\s+)?uses:\s*['"]?([^\s'"]+)/m.exec(stepText);
  return match ? match[1] : null;
}

function readBody(lines, at) {
  const keyIndent = indentOf(lines[at]);
  const body = [];
  for (let i = at + 1; i < lines.length; i++) {
    if (!isBlank(lines[i]) && indentOf(lines[i]) <= keyIndent) break;
    body.push(lines[i]);
  }
  const bodyIndent = Math.min(...body.filter(l => !isBlank(l)).map(indentOf));
  return body.map(l => (isBlank(l) ? '' : l.slice(bodyIndent))).join('\n');
}

export function extractScript(text, stepNumber) {
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  const at = selectStart(findScriptStarts(lines), stepNumber);
  const uses = stepUses(lines, at);
  if (!uses || !/^actions\/github-script@\S+$/.test(uses)) {
    throw new Error(`step ${stepNumber} is not actions/github-script (uses: ${uses || 'none'})`);
  }
  return readBody(lines, at);
}
