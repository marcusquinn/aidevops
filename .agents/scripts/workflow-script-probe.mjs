// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Replays an actions/github-script step against live issue/PR payloads.
// Reads go through `gh api`; every write is captured and never sent.
// Usage: node workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>
// Target: N or N:fresh (payload labels cleared; label reads for N return []). Output: one JSON line per target.
import fs from 'node:fs';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {extractScript} from './workflow-script-extract.mjs';

const [workflow, slug, event, action, stepArg, ...targets] = process.argv.slice(2);
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

function fail(message) {
  console.error(`workflow-script-probe: ${message}`);
  process.exit(2);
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
    const fallback = key === 'owner' ? ctx.owner : key === 'repo' ? ctx.repo : undefined;
    const value = rest[key] !== undefined ? rest[key] : fallback;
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

function errorText(error) {
  return String((error && error.message) || error);
}

function buildContext(target) {
  const [numberText, flag] = target.split(':');
  const number = Number(numberText);
  if (!/^[1-9]\d*(?::fresh)?$/.test(target) || !Number.isSafeInteger(number)) {
    throw new Error(`invalid target ${target}`);
  }
  const [owner, repo] = slug.split('/');
  const kind = event === 'pull_request' ? 'pull_request' : 'issue';
  const payloadObject = ghGet(`repos/${slug}/${kind === 'issue' ? 'issues' : 'pulls'}/${number}`);
  if (flag === 'fresh') payloadObject.labels = [];
  return {repo: {owner, repo}, freshNumber: flag === 'fresh' ? number : null, eventName: event, payload: {action, [kind]: payloadObject}};
}

const WRITE_METHOD = /^(create|add|remove|update|delete|set|lock|unlock|merge|dismiss|submit|request|replace|transfer|re[Rr]un|cancel|dispatch|upload|enable|disable|convert|mark)/;

// Read failures are recorded even when the workflow script catches them.
function guardedGet(route, readErrors) {
  try {
    return ghGet(route);
  } catch (error) {
    readErrors.push(errorText(error).split('\n')[0]);
    throw error;
  }
}

// github.rest.<ns>.<method>: methods in READ_ROUTES are real reads, known write verbs are
// captured, anything else is rejected rather than answered with fake data.
function buildRest(context, writes, readErrors) {
  const handle = (ns, method) => async request => {
    const id = `${ns}.${method}`;
    const route = READ_ROUTES[id];
    if (!route) {
      if (!WRITE_METHOD.test(method)) throw new Error(`unsupported github.rest.${id}`);
      writes.push({ns, method, request: structuredClone(request ?? {})});
      return {data: {}};
    }
    if (id === 'issues.listLabelsOnIssue' && context.freshNumber !== null
      && String(request?.owner ?? context.repo.owner).toLowerCase() === context.repo.owner.toLowerCase()
      && String(request?.repo ?? context.repo.repo).toLowerCase() === context.repo.repo.toLowerCase()
      && Number(request && request.issue_number) === context.freshNumber) {
      return {data: []};
    }
    return {data: guardedGet(expandRoute(route, request || {}, context.repo), readErrors)};
  };
  return new Proxy({}, {get: (_, ns) =>
    new Proxy({}, {get: (__, method) => handle(String(ns), String(method))})});
}

function buildGithub(context, writes, refused, readErrors) {
  const request = async (route, params = {}) => {
    const match = /^(\w+)\s+(\S+)$/.exec(route);
    if (!match) throw new Error(`unsupported github.request route: ${route}`);
    if (match[1] !== 'GET') {
      refused.push(route);
      throw new Error(`refused non-GET github.request: ${route}`);
    }
    return {data: guardedGet(expandRoute(match[2], params, context.repo), readErrors)};
  };
  return {rest: buildRest(context, writes, readErrors), request};
}

function buildCore(warnings, errors, failures) {
  const noop = () => {};
  return {
    warning: m => warnings.push(String(m)),
    error: m => errors.push(String(m)),
    setFailed: m => {
      errors.push(String(m));
      failures.push(String(m));
    },
    info: noop, notice: noop, debug: noop, setOutput: noop,
  };
}

async function runScript(script, env, sinks) {
  const {context, github, core} = env;
  // Workflow logs must not contaminate the JSON-lines evidence stream.
  const quietConsole = {log: () => {}, info: () => {}, debug: () => {},
    warn: core.warning, error: core.error};
  try {
    await new AsyncFunction('context', 'github', 'core', 'console', script)(
      context, github, core, quietConsole);
  } catch (error) {
    const message = errorText(error);
    const missing = /(\w+) is not defined/.exec(message);
    const text = missing
      ? `unsupported Actions-only global \`${missing[1]}\` (supported: context, github, core)`
      : message;
    sinks.errors.push(text);
    sinks.failures.push(text);
  }
}

async function probe(target, script) {
  const writes = [];
  const refused = [];
  const readErrors = [];
  const sinks = {warnings: [], errors: [], failures: []};
  const result = {target, writes: null, warnings: sinks.warnings, errors: sinks.errors};
  try {
    const context = buildContext(target);
    const github = buildGithub(context, writes, refused, readErrors);
    const core = buildCore(sinks.warnings, sinks.errors, sinks.failures);
    await runScript(script, {context, github, core}, sinks);
    for (const message of readErrors) {
      if (!sinks.errors.includes(message)) sinks.errors.push(message);
      sinks.failures.push(message);
    }
    for (const route of refused) {
      const message = `refused non-GET github.request: ${route}`;
      if (!sinks.errors.includes(message)) sinks.errors.push(message);
      sinks.failures.push(message);
    }
    result.writes = summarise(writes);
  } catch (error) {
    const text = errorText(error).split('\n')[0];
    sinks.errors.push(text);
    sinks.failures.push(text);
  }
  return {printable: result, failed: sinks.failures.length > 0};
}

if (!workflow || !slug || targets.length === 0) fail('missing arguments');
if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(slug)) fail('expected owner/repo');
if (!['issues', 'pull_request'].includes(event)) fail('event must be issues or pull_request');
let script;
try {
  script = extractScript(fs.readFileSync(workflow, 'utf8'), Number(stepArg));
} catch (error) {
  fail(errorText(error));
}
let failed = false;
for (const target of targets) {
  const {printable, failed: targetFailed} = await probe(target, script);
  if (targetFailed) failed = true;
  console.log(JSON.stringify(printable));
}
process.exit(failed ? 1 : 0);
