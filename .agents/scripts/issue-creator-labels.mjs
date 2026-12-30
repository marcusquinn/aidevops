// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Creation evidence only: no ambient session lookup, default model, routing
// labels, worker assignments, issue edits or comments.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";

const aliases = new Map(Object.entries({
  "codex-cli": "codex", "factory-droid": "droid", "github-copilot": "copilot",
  "kilo-code": "kilo", "kimi-cli": "kimi", "qwen-code": "qwen",
}));
const harnesses = new Set([
  "opencode", "opencode-v1", "opencode-v2", "claude-code", "codex", "gemini-cli",
  "antigravity", "antigravity-cli", "antigravity-ide", "cursor", "windsurf",
  "kiro", "continue", "aider", "droid", "augment", "copilot", "cody", "kilo",
  "amp", "goose", "kimi", "qwen", "warp",
]);

function harnessId(display, version) {
  const name = display?.toLowerCase().replaceAll(" ", "-");
  const id = aliases.get(name) || name;
  if (!harnesses.has(id)) return;
  if (id === "opencode" && /^[12]\./.test(version)) return `opencode-v${version[0]}`;
  return id;
}

function modelId(value) {
  const id = value?.toLowerCase();
  if (!id || id === "n/a" || !/^(?:[a-z0-9][a-z0-9_.-]{0,39}\/)?[a-z0-9][a-z0-9_.-]{0,127}$/.test(id)) return;
  // Match the signature's display model, not the provider or an effort alias.
  const model = id.split("/").at(-1);
  if (/^(?:auto|unknown|default|none|null|unspecified|unavailable|n-a)$/.test(model)) return;
  if (model.length <= 36) return model;
  return `${model.slice(0, 25)}-${createHash("sha256").update(model).digest("hex").slice(0, 10)}`;
}

function signatureIdentity(line) {
  if (line.includes("\n")) return {};
  const signature = /^v[\w.+-]+(?: plugin for (?:\[([\w -]+)\]\(https:\/\/[^)\s]+\)|([\w-]+(?: [A-Z][\w-]*)*))(?: v([\w.+-]+))?)?(?: with ([^\s]+))?(?= spent | Overall,| Solved |$)/.exec(line);
  if (!signature) return {};
  return { harness: harnessId(signature[1] || signature[2], signature[3]), model: modelId(signature[4]) };
}

function outsideExamples(body) {
  let fence = "";
  return body.split("\n").map(line => {
    const match = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line);
    if (!fence && !match) return line;
    if (!fence) fence = match[1];
    else if (match && match[1].startsWith(fence) && !match[2].trim()) fence = "";
    return "";
  }).join("\n");
}

function evidence(body, opened) {
  const text = outsideExamples(body.replaceAll("\r\n", "\n")).trimEnd();
  const marker = "<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) ";
  const sections = (`\n${text}`).split(`\n${marker}`);
  if (sections.length === 2) return signatureIdentity(sections[1]);
  // Unsigned web/CLI reports may explicitly self-identify. Never infer a
  // reporter from the tools, models or example commands in the reproducer.
  if (!opened || sections.length !== 1) return {};
  const fields = [...text.matchAll(/^Reporter (harness|model):[ \t]*([^\n]+)$/gim)];
  const unique = key => {
    const matches = fields.filter(m => m[1].toLowerCase() === key);
    return matches.length === 1 ? matches[0][2].trim() : undefined;
  };
  return { harness: harnessId(unique("harness")), model: modelId(unique("model")) };
}

function labels(body, existing, opened) {
  const result = [];
  for (const [field, id] of Object.entries(evidence(body, opened))) {
    const prefix = `creator-${field}:`;
    if (id && !existing.some(name => name.toLowerCase().startsWith(prefix))) result.push(prefix + id);
  }
  return result;
}

// Bounded known model-family version patterns for external triage so newly
// released minor versions (e.g. claude-opus-5-6) label before pricing refreshes,
// without letting untrusted bodies mint arbitrary or unbounded numeric labels.
const knownModelFamilies = [
  /^claude-(?:opus|sonnet|haiku|fable)-[3-9](?:[.-][0-9])?(?:-(?:fast|low|medium|high|xhigh|max))?$/,
  /^gpt-[4-9](?:\.[0-9])?(?:-(?:mini|nano|pro|codex|turbo|sol|luna|terra|astra|fast))?(?:-(?:low|medium|high|xhigh|max|fast))?$/,
  /^o[134](?:-(?:mini|pro))?(?:-(?:low|medium|high|xhigh))?$/,
  /^gemini-(?:[2-9](?:\.[0-9])?-)?(?:pro|flash|ultra|nano|neon|carbon|helium|hydrogen)(?:-(?:lite|preview|low|medium|high|xhigh|max))?$/,
  /^deepseek-(?:r[1-9]|v[1-9](?:\.[0-9])?)(?:-(?:flash|lite|pro))?$/,
  /^grok-[2-9](?:\.[0-9])?(?:-(?:mini|fast|code))?$/,
];

function loadModelCatalog() {
  const catalog = new Set();
  const add = value => { const id = modelId(value); if (id) catalog.add(id); };
  const { models = {} } = JSON.parse(readFileSync(new URL("../configs/model-pricing.json", import.meta.url), "utf8"));
  for (const key of Object.keys(models)) add(key);
  try {
    const routing = JSON.parse(readFileSync(new URL("../configs/model-routing-table.json", import.meta.url), "utf8"));
    for (const tier of Object.values(routing.tiers || {})) {
      for (const entry of tier?.models || []) add(entry);
    }
    add(routing.specialist_advisor?.model);
    for (const entry of routing.chatgpt_oauth_restrictions?.openai_unsupported || []) add(entry);
  } catch { /* older callers may omit model-routing-table.json from sparse checkout */ }
  return catalog;
}

function isKnownModel(id, catalog) {
  if (!id) return false;
  const stripped = id.replace(/-(?:low|medium|high|xhigh|max|fast)$/, "");
  // model-pricing.json Anthropic keys omit the display `claude-` prefix.
  const candidates = [id, stripped];
  if (/^claude-(?:opus|sonnet|haiku|fable)-/.test(id)) candidates.push(id.slice(7), stripped.slice(7));
  if (candidates.some(candidate => catalog.has(candidate))) return true;
  return knownModelFamilies.some(pattern => pattern.test(id));
}

if (process.argv[2] === "--opened") {
  const { action, issue } = JSON.parse(readFileSync(process.env.GITHUB_EVENT_PATH, "utf8"));
  if (action === "opened" && issue && !issue.pull_request) {
    const names = labels(issue.body || "", issue.labels.map(label => label.name), true);
    const catalog = loadModelCatalog();
    // Only trusted authors may introduce arbitrary new model IDs at triage.
    const known = names.filter(n => n.startsWith("creator-harness:") || isKnownModel(n.split(":")[1], catalog));
    console.log(`labels=${names.join(",")}\nknown=${known.join(",")}`);
  }
} else {
  const existing = process.argv.slice(3).flatMap(value => value.split(",").map(label => label.trim()));
  for (const name of labels(readFileSync(0, "utf8"), existing, false)) console.log(name);
}
