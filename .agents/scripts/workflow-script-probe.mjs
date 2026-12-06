// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Replays an actions/github-script step against live issue/PR payloads.
// Reads go through `gh api`; every write is captured and never sent.
// Usage: node workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>
// Target: N or N:fresh (labels cleared). Output: one JSON line per target.
import fs from 'node:fs';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';

const [workflow, slug, event, action, stepArg, ...targets] = process.argv.slice(2);
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

function fail(message) {
  console.error(`workflow-script-probe: ${message}`);
  process.exit(2);
}

const indentOf = line => line.length - line.trimStart().length;

function extractScript(text, stepNumber) {
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  const starts = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/^\s*script:\s*\|[-+]?\s*(?:#.*)?$/.test(lines[i])) continue;
    starts.push(i);
    const indent = indentOf(lines[i]);
    // Do not mistake JavaScript text inside a block for another YAML key.
    while (i + 1 < lines.length &&
      (lines[i + 1].trim() === '' || indentOf(lines[i + 1]) > indent)) i++;
  }
  if (starts.length === 0) fail('no `script: |` step found in workflow');
  if (!Number.isInteger(stepNumber) || stepNumber < 1 || stepNumber > starts.length) {
    fail(`--step ${stepNumber} out of range (workflow has ${starts.length} script step(s))`);
  }
  const at = starts[stepNumber - 1];
  const keyIndent = indentOf(lines[at]);
  // Locate the step start: nearest preceding "- " item at lower indent.
  let begin = at;
  while (begin > 0 && !(/^\s*-\s/.test(lines[begin]) && indentOf(lines[begin]) < keyIndent)) begin--;
  let end = at + 1;
  while (end < lines.length &&
    (lines[end].trim() === '' || indentOf(lines[end]) > indentOf(lines[begin]))) end++;
  const stepIndent = indentOf(lines[begin]);
  const stepLines = lines.slice(begin, end).filter((line, i) =>
    i === 0 || indentOf(line) === stepIndent + 2).join('\n');
  const uses = /^\s*(?:-\s+)?uses:\s*['"]?([^\s'"]+)/m.exec(stepLines);
  if (!uses || !/^actions\/github-script@\S+$/.test(uses[1])) {
    fail(`step ${stepNumber} is not actions/github-script (uses: ${uses ? uses[1] : 'none'})`);
  }
  const body = [];
  for (let i = at + 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim() !== '' && indentOf(line) <= keyIndent) break;
    body.push(line);
  }
  const bodyIndent = Math.min(...body.filter(l => l.trim() !== '').map(indentOf));
  return body.map(l => (l.trim() === '' ? '' : l.slice(bodyIndent))).join('\n');
}

function ghGet(route) {
  if (!/^\/?[A-Za-z0-9][A-Za-z0-9_./%?=&,+~!'()*-]*$/.test(route)) {
    throw new Error('expected a relative GitHub API endpoint, not a URL or option');
  }
  const out = execFileSync('gh', ['api', '-X', 'GET', route.replace(/^\//, '')], {
    encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  });
  return out.trim() === '' ? null : JSON.parse(out);
}

function expandRoute(route, params, ctx) {
  const rest = {...params};
  const path = route.replace(/\{(\w+)\}/g, (_, key) => {
    const value = key === 'owner' ? ctx.owner : key === 'repo' ? ctx.repo : rest[key];
    delete rest[key];
    if (value === undefined) throw new Error(`route ${route} missing param ${key}`);
    return encodeURIComponent(value);
  });
  const query = Object.entries(rest)
    .filter(([, v]) => v !== undefined && v !== null && typeof v !== 'object')
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
  return query ? `${path}${path.includes('?') ? '&' : '?'}${query}` : path;
}

const READ_ROUTES = {
  'issues.get': '/repos/{owner}/{repo}/issues/{issue_number}',
  'issues.getLabel': '/repos/{owner}/{repo}/labels/{name}',
  'issues.listComments': '/repos/{owner}/{repo}/issues/{issue_number}/comments',
  'issues.listLabelsOnIssue': '/repos/{owner}/{repo}/issues/{issue_number}/labels',
  'issues.listForRepo': '/repos/{owner}/{repo}/issues',
  'pulls.get': '/repos/{owner}/{repo}/pulls/{pull_number}',
  'pulls.list': '/repos/{owner}/{repo}/pulls',
  'pulls.listFiles': '/repos/{owner}/{repo}/pulls/{pull_number}/files',
  'pulls.listReviews': '/repos/{owner}/{repo}/pulls/{pull_number}/reviews',
  'repos.get': '/repos/{owner}/{repo}',
  'repos.getCollaboratorPermissionLevel': '/repos/{owner}/{repo}/collaborators/{username}/permission',
};

function digest(text) {
  return createHash('sha256').update(String(text)).digest('hex');
}

function summarise(writes) {
  const out = {labelsAdded: [], labelsRemoved: [], comments: [], assignees: [], other: []};
  for (const {ns, method, request: r} of writes) {
    const id = `${ns}.${method}`;
    if (id === 'issues.addLabels') out.labelsAdded.push(...(r.labels || []));
    else if (id === 'issues.removeLabel') out.labelsRemoved.push(r.name);
    else if (id === 'issues.createComment') {
      const body = String(r.body ?? '');
      out.comments.push({digest: digest(body), length: body.length, preview: body.slice(0, 120)});
    } else if (id === 'issues.addAssignees') out.assignees.push(...(r.assignees || []));
    else out.other.push({call: id, request: r});
  }
  return out;
}

async function probe(target, script) {
  const [numberText, flag] = target.split(':');
  const number = Number(numberText);
  const [owner, repo] = slug.split('/');
  const writes = [];
  const warnings = [];
  const errors = [];
  const failures = [];
  const result = {target, writes: null, warnings, errors};
  try {
    if (!/^[1-9]\d*(?::fresh)?$/.test(target) || !Number.isSafeInteger(number)) {
      throw new Error(`invalid target ${target}`);
    }
    const kind = event === 'pull_request' ? 'pull_request' : 'issue';
    const payloadObject = ghGet(`repos/${slug}/${kind === 'issue' ? 'issues' : 'pulls'}/${number}`);
    if (flag === 'fresh') payloadObject.labels = [];
    const context = {repo: {owner, repo}, eventName: event,
      payload: {action, [kind]: payloadObject}};
    const refused = [];
    const rest = new Proxy({}, {get: (_, ns) => new Proxy({}, {get: (__, method) => async request => {
      if (/^(get|list)/.test(String(method))) {
        const route = READ_ROUTES[`${String(ns)}.${String(method)}`];
        if (!route) throw new Error(`unsupported read github.rest.${String(ns)}.${String(method)}`);
        return {data: ghGet(expandRoute(route, request || {}, context.repo))};
      }
      writes.push({ns: String(ns), method: String(method), request});
      return {data: {}};
    }})});
    const github = {rest, request: async (route, params = {}) => {
      const match = /^(\w+)\s+(\S+)$/.exec(route);
      if (!match) throw new Error(`unsupported github.request route: ${route}`);
      if (match[1] !== 'GET') {
        refused.push(route);
        throw new Error(`refused non-GET github.request: ${route}`);
      }
      return {data: ghGet(expandRoute(match[2], params, context.repo))};
    }};
    const core = {warning: m => warnings.push(String(m)), error: m => errors.push(String(m)),
      info: () => {}, notice: () => {}, debug: () => {}, setFailed: m => {
        errors.push(String(m));
        failures.push(String(m));
      },
      setOutput: () => {}};
    // Workflow logs must not contaminate the JSON-lines evidence stream.
    const quietConsole = {log: () => {}, info: () => {}, debug: () => {},
      warn: core.warning, error: core.error};
    try {
      await new AsyncFunction('context', 'github', 'core', 'console', script)(context, github, core, quietConsole);
    } catch (error) {
      const message = String(error && error.message || error);
      const missing = /(\w+) is not defined/.exec(message);
      const text = missing
        ? `unsupported Actions-only global \`${missing[1]}\` (supported: context, github, core)`
        : message;
      errors.push(text);
      failures.push(text);
    }
    for (const route of refused) {
      const message = `refused non-GET github.request: ${route}`;
      if (!errors.includes(message)) errors.push(message);
      failures.push(message);
    }
    result.writes = summarise(writes);
  } catch (error) {
    const text = String(error && error.message || error).split('\n')[0];
    errors.push(text);
    failures.push(text);
  }
  return {printable: result, failed: failures.length > 0};
}

if (!workflow || !slug || targets.length === 0) fail('missing arguments');
if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(slug)) fail('expected owner/repo');
if (!['issues', 'pull_request'].includes(event)) fail('event must be issues or pull_request');
const script = extractScript(fs.readFileSync(workflow, 'utf8'), Number(stepArg));
let failed = false;
for (const target of targets) {
  const {printable, failed: targetFailed} = await probe(target, script);
  if (targetFailed) failed = true;
  console.log(JSON.stringify(printable));
}
process.exit(failed ? 1 : 0);
