// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// workflow-script-probe.mjs - replay an actions/github-script step against live
// issue/PR payloads. Reads go through `gh api`; every write is captured and
// never sent. Emits one JSON line per target.
//
// Usage: node workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>
//   target = N or N:fresh (labels cleared before replay)
import fs from 'node:fs';
import crypto from 'node:crypto';
import {execFileSync} from 'node:child_process';

const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

// Read-only REST methods the replay can resolve: ns.method -> [path template, per-page default].
const READ_ROUTES = {
  'issues.get': '/repos/{owner}/{repo}/issues/{issue_number}',
  'issues.listComments': '/repos/{owner}/{repo}/issues/{issue_number}/comments',
  'issues.listLabelsOnIssue': '/repos/{owner}/{repo}/issues/{issue_number}/labels',
  'issues.listEvents': '/repos/{owner}/{repo}/issues/{issue_number}/events',
  'issues.listForRepo': '/repos/{owner}/{repo}/issues',
  'issues.getLabel': '/repos/{owner}/{repo}/labels/{name}',
  'issues.listLabelsForRepo': '/repos/{owner}/{repo}/labels',
  'pulls.get': '/repos/{owner}/{repo}/pulls/{pull_number}',
  'pulls.list': '/repos/{owner}/{repo}/pulls',
  'pulls.listFiles': '/repos/{owner}/{repo}/pulls/{pull_number}/files',
  'pulls.listReviews': '/repos/{owner}/{repo}/pulls/{pull_number}/reviews',
  'pulls.listCommits': '/repos/{owner}/{repo}/pulls/{pull_number}/commits',
  'repos.get': '/repos/{owner}/{repo}',
  'repos.getCollaboratorPermissionLevel': '/repos/{owner}/{repo}/collaborators/{username}/permission',
  'repos.getContent': '/repos/{owner}/{repo}/contents/{path}',
  'users.getByUsername': '/users/{username}',
};

function fail(message) {
  console.error(`workflow-script-probe: ${message}`);
  process.exit(2);
}

function indentOf(line) {
  return line.length - line.trimStart().length;
}

// Locate the Nth `script: |` block, verify it belongs to actions/github-script
// and return the de-indented body.
function extractScript(workflowPath, step) {
  const lines = fs.readFileSync(workflowPath, 'utf8').split('\n');
  const scriptLines = [];
  lines.forEach((line, index) => {
    if (/^\s+script:\s*[|>][+-]?\s*$/.test(line)) scriptLines.push(index);
  });
  if (scriptLines.length === 0) fail(`no 'script: |' step found in ${workflowPath}`);
  if (step < 1 || step > scriptLines.length) {
    fail(`--step ${step} out of range: ${scriptLines.length} script step(s) in ${workflowPath}`);
  }
  const start = scriptLines[step - 1];
  const scriptIndent = indentOf(lines[start]);

  // Step boundary: nearest previous `- ` item below the `with:` key level.
  let first = start;
  while (first > 0 && !(/^\s*- /.test(lines[first]) && indentOf(lines[first]) < scriptIndent - 2)) first--;
  let uses = '';
  for (let i = first; i < start; i++) {
    const match = lines[i].match(/^\s*(?:- )?uses:\s*(\S+)/);
    if (match) uses = match[1];
  }
  if (!uses.startsWith('actions/github-script')) {
    fail(`step ${step} is not actions/github-script (uses: ${uses || 'none'})`);
  }

  const bodyIndent = scriptIndent + 2;
  const body = [];
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim() !== '' && indentOf(line) < bodyIndent) break;
    body.push(line.startsWith(' '.repeat(bodyIndent)) ? line.slice(bodyIndent) : line.trimStart() === '' ? '' : line);
  }
  return body.join('\n');
}

function ghRead(route, params) {
  const args = ['api', '-X', 'GET', route];
  for (const [key, value] of Object.entries(params)) {
    if (value === undefined || value === null) continue;
    args.push('-f', `${key}=${value}`);
  }
  const output = execFileSync('gh', args, {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']});
  return output.trim() === '' ? null : JSON.parse(output);
}

// Expand {placeholders} from params; leftovers become query parameters.
function expandRoute(template, params, defaults) {
  const merged = {...defaults, ...params};
  const used = new Set();
  const path = template.replace(/\{(\w+)\}/g, (_, key) => {
    if (merged[key] === undefined) throw new Error(`route placeholder {${key}} has no value`);
    used.add(key);
    return encodeURIComponent(String(merged[key])).replace(/%2F/g, '/');
  });
  const query = {};
  for (const [key, value] of Object.entries(params)) if (!used.has(key)) query[key] = value;
  return {path, query};
}

function digest(text) {
  return crypto.createHash('sha256').update(String(text)).digest('hex').slice(0, 12);
}

function buildClient(owner, repo, record) {
  const defaults = {owner, repo};
  const read = (route, params) => {
    const {path, query} = expandRoute(route, params || {}, defaults);
    return {data: ghRead(path, query)};
  };
  const isRead = method => /^(get|list)/.test(method);
  const namespace = ns => new Proxy({}, {
    get: (_, method) => {
      if (typeof method !== 'string') return undefined;
      const key = `${ns}.${method}`;
      const fn = async params => {
        if (isRead(method)) {
          const route = READ_ROUTES[key];
          if (!route) throw new Error(`github.rest.${key}: read route not supported by the probe`);
          return read(route, params);
        }
        record.writes.push({ns, method, request: params || {}});
        return {data: {}};
      };
      fn.__probeKey = key;
      return fn;
    },
  });
  const rest = new Proxy({}, {get: (_, ns) => (typeof ns === 'string' ? namespace(ns) : undefined)});
  const request = async (route, params = {}) => {
    const match = String(route).trim().match(/^([A-Za-z]+)\s+(\S+)$/);
    if (!match) throw new Error(`github.request: unparseable route '${route}'`);
    if (match[1].toUpperCase() !== 'GET') {
      record.writes.push({ns: 'request', method: match[1].toUpperCase(), request: {route: match[2], params}, refused: true});
      throw new Error(`github.request refused non-GET route: ${match[1].toUpperCase()} ${match[2]}`);
    }
    return read(match[2], params);
  };
  const paginate = async (fn, params) => {
    if (typeof fn === 'function' && fn.__probeKey) {
      const result = await fn({per_page: 100, ...(params || {})});
      return result.data;
    }
    if (typeof fn === 'string') return (await request(fn, params)).data;
    throw new Error('github.paginate: unsupported first argument');
  };
  const graphql = async () => {
    throw new Error('github.graphql is not supported by the probe (cannot prove it is read-only)');
  };
  return {rest, request, paginate, graphql};
}

function buildCore(record) {
  const note = bucket => message => record[bucket].push(String(message));
  const base = {
    warning: note('warnings'),
    error: note('coreErrors'),
    notice: note('info'),
    info: note('info'),
    debug: () => {},
    setFailed: message => record.errors.push(`setFailed: ${message}`),
    setOutput: (name, value) => record.outputs.push({name, value: String(value)}),
  };
  return new Proxy(base, {get: (target, key) => (key in target ? target[key] : () => {})});
}

async function probeTarget(source, slug, event, action, spec) {
  const [numberText, flag] = spec.split(':');
  const number = Number(numberText);
  const record = {writes: [], warnings: [], coreErrors: [], errors: [], info: [], outputs: []};
  const [owner, repo] = slug.split('/');
  const result = {target: spec, number, event, action};
  try {
    if (!Number.isInteger(number) || number < 1) throw new Error(`invalid target '${spec}'`);
    const kind = event === 'pull_request' ? 'pulls' : 'issues';
    const payloadObject = ghRead(`/repos/${slug}/${kind}/${number}`, {});
    if (flag === 'fresh') payloadObject.labels = [];
    else if (flag) throw new Error(`unknown target flag '${flag}'`);
    const context = {
      repo: {owner, repo},
      eventName: event,
      payload: {action, [event === 'pull_request' ? 'pull_request' : 'issue']: payloadObject, repository: {full_name: slug}},
    };
    const run = new AsyncFunction('context', 'github', 'core', source);
    await run(context, buildClient(owner, repo, record), buildCore(record));
  } catch (error) {
    if (error instanceof ReferenceError) {
      record.errors.push(`unsupported Actions-only global (supported: context, github, core): ${error.message}`);
    } else {
      record.errors.push(String(error && error.message ? error.message : error));
    }
  }
  const added = [];
  const removed = [];
  const comments = [];
  const assignees = [];
  const other = [];
  for (const write of record.writes) {
    const req = write.request || {};
    if (write.ns === 'issues' && write.method === 'addLabels') added.push(...(req.labels || []));
    else if (write.ns === 'issues' && write.method === 'removeLabel') removed.push(req.name);
    else if (write.ns === 'issues' && write.method === 'setLabels') other.push({call: 'issues.setLabels', labels: req.labels || []});
    else if (write.ns === 'issues' && (write.method === 'createComment' || write.method === 'updateComment')) {
      const body = String(req.body || '');
      comments.push({digest: digest(body), length: body.length, preview: body.replace(/\s+/g, ' ').slice(0, 120)});
    } else if (write.ns === 'issues' && write.method === 'addAssignees') assignees.push(...(req.assignees || []));
    else other.push({call: `${write.ns}.${write.method}`, ...(write.refused ? {refused: true} : {}), request: req});
  }
  result.writes = {labels_added: added, labels_removed: removed, comments, assignees, other};
  result.warnings = record.warnings;
  result.core_errors = record.coreErrors;
  result.errors = record.errors;
  if (record.info.length) result.info = record.info;
  if (record.outputs.length) result.outputs = record.outputs;
  return result;
}

const [workflow, slug, event, action, stepText, ...targets] = process.argv.slice(2);
if (!workflow || !slug || !event || !action || !stepText || targets.length === 0) {
  fail('usage: workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>');
}
if (!fs.existsSync(workflow)) fail(`workflow file not found: ${workflow}`);
if (!/^[\w.-]+\/[\w.-]+$/.test(slug)) fail(`invalid repo slug: ${slug}`);
const source = extractScript(workflow, Number(stepText));

let failed = false;
for (const spec of targets) {
  const result = await probeTarget(source, slug, event, action, spec);
  if (result.errors.length > 0) failed = true;
  console.log(JSON.stringify(result));
}
process.exitCode = failed ? 1 : 0;
