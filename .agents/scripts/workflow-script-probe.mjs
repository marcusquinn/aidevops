// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// workflow-script-probe.mjs — replay an actions/github-script step against live
// issue/PR payloads. Reads go through `gh api`; writes are captured, never sent.
//
// Usage: node workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>
//   target = N | N:fresh   (":fresh" replays with labels cleared)
// Output: one JSON line per target {target, writes, labels_added, labels_removed,
//   comments, assignees, warnings, errors}. Exit 1 if any target errored.
import fs from 'node:fs';
import {execFileSync} from 'node:child_process';

const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

function fail(msg) {
  process.stderr.write(`workflow-script-probe: ${msg}\n`);
  process.exit(2);
}

/** Extract the Nth (1-based) github-script `script: |` body, de-indented. */
export function extractScript(text, stepNo) {
  const lines = text.split('\n');
  const scripts = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/^ {10}script: [|>][-+]?\s*$/.test(lines[i])) continue;
    let j = i - 1;
    while (j >= 0 && !/^ {6}- /.test(lines[j])) j--;
    let stepText = '';
    for (let k = Math.max(j, 0); k < i; k++) stepText += lines[k] + '\n';
    const body = [];
    let k = i + 1;
    for (; k < lines.length; k++) {
      const l = lines[k];
      if (l.trim() === '') { body.push(''); continue; }
      if (!l.startsWith(' '.repeat(12))) break;
      body.push(l.slice(12));
    }
    scripts.push({line: i + 1, isGithubScript: /uses:\s*actions\/github-script/.test(stepText), body: body.join('\n')});
  }
  if (scripts.length === 0) fail('no `script: |` step found in workflow');
  if (stepNo < 1 || stepNo > scripts.length) fail(`--step ${stepNo} out of range (found ${scripts.length} script step(s))`);
  const sel = scripts[stepNo - 1];
  if (!sel.isGithubScript) fail(`step ${stepNo} (line ${sel.line}) is not an actions/github-script step`);
  return sel.body;
}

function ghGet(path) {
  const out = execFileSync('gh', ['api', '-X', 'GET', path.replace(/^\//, '')], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']});
  return out.trim() === '' ? null : JSON.parse(out);
}

function expandRoute(route, params) {
  const rest = {...params};
  const path = route.replace(/\{(\w+)\}/g, (_, k) => {
    if (!(k in rest)) throw new Error(`github.request: missing route param ${k}`);
    const v = rest[k];
    delete rest[k];
    return encodeURIComponent(v);
  });
  const qs = Object.entries(rest)
    .filter(([, v]) => v !== undefined && v !== null && typeof v !== 'object')
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
    .join('&');
  return qs ? `${path}${path.includes('?') ? '&' : '?'}${qs}` : path;
}

function restPath(ns, method, params, ctx) {
  // Minimal read mapping for common github.rest namespaces.
  const base = `repos/${params.owner || ctx.owner}/${params.repo || ctx.repo}`;
  const key = `${ns}.${method}`;
  const num = params.issue_number ?? params.pull_number;
  const map = {
    'issues.get': `${base}/issues/${num}`,
    'issues.listComments': `${base}/issues/${num}/comments`,
    'issues.listLabelsOnIssue': `${base}/issues/${num}/labels`,
    'issues.listForRepo': `${base}/issues`,
    'issues.listEvents': `${base}/issues/${num}/events`,
    'issues.listEventsForTimeline': `${base}/issues/${num}/timeline`,
    'issues.getLabel': `${base}/labels/${encodeURIComponent(params.name || '')}`,
    'issues.listLabelsForRepo': `${base}/labels`,
    'pulls.get': `${base}/pulls/${num}`,
    'pulls.list': `${base}/pulls`,
    'pulls.listFiles': `${base}/pulls/${num}/files`,
    'pulls.listReviews': `${base}/pulls/${num}/reviews`,
    'repos.get': base,
    'repos.getCollaboratorPermissionLevel': `${base}/collaborators/${params.username}/permission`,
    'repos.listCollaborators': `${base}/collaborators`,
    'repos.getContent': `${base}/contents/${params.path}`,
    'users.getByUsername': `users/${params.username}`,
    'orgs.get': `orgs/${params.org}`,
    'orgs.checkMembershipForUser': `orgs/${params.org}/members/${params.username}`,
  };
  const p = map[key];
  if (!p) throw new Error(`github.rest.${key}: read has no probe route mapping; use github.request('GET ...') or extend restPath()`);
  const skip = new Set(['owner', 'repo', 'issue_number', 'pull_number', 'name', 'username', 'org', 'path']);
  const q = Object.entries(params)
    .filter(([k, v]) => !skip.has(k) && v !== undefined && typeof v !== 'object')
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
    .join('&');
  return q ? `${p}?${q}` : p;
}

function makeRun(scriptBody, slug, event, action) {
  const [owner, repo] = slug.split('/');
  const fn = new AsyncFunction('context', 'github', 'core', scriptBody);
  return async (target) => {
    const m = /^(\d+)(:fresh)?$/.exec(target);
    if (!m) throw new Error(`invalid target '${target}' (expected N or N:fresh)`);
    const n = m[1];
    const fresh = Boolean(m[2]);
    const isPr = event === 'pull_request';
    const payloadObj = ghGet(`repos/${slug}/${isPr ? 'pulls' : 'issues'}/${n}`);
    if (fresh) payloadObj.labels = [];
    const writes = [];
    const warnings = [];
    const errors = [];
    const ctx = {
      repo: {owner, repo},
      payload: {action, [isPr ? 'pull_request' : 'issue']: payloadObj, repository: {full_name: slug, name: repo, owner: {login: owner}}},
      eventName: event,
      issue: {owner, repo, number: Number(n)},
      sha: '',
      actor: payloadObj.user ? payloadObj.user.login : '',
    };
    const rest = new Proxy({}, {
      get: (_t, ns) => new Proxy({}, {
        get: (_t2, method) => async (params = {}) => {
          const name = String(method);
          if (/^(get|list|check)/.test(name)) {
            return {data: ghGet(restPath(String(ns), name, params, ctx.repo)), status: 200};
          }
          writes.push({ns: String(ns), method: name, request: params});
          return {data: {}, status: 200};
        },
      }),
    });
    const request = async (route, params = {}) => {
      const rm = /^([A-Z]+)\s+(\S.*)$/.exec(String(route).trim());
      if (!rm) throw new Error(`github.request: malformed route '${route}'`);
      if (rm[1] !== 'GET') throw new Error(`github.request: refused non-GET route '${rm[1]} ${rm[2]}' (probe is read-only)`);
      return {data: ghGet(expandRoute(rm[2], {owner, repo, ...params})), status: 200};
    };
    const github = {rest, request, paginate: async (f, p) => {
      const r = await f(p);
      return Array.isArray(r.data) ? r.data : [r.data];
    }};
    const core = {
      warning: (x) => warnings.push(String(x)),
      error: (x) => errors.push(String(x)),
      info: () => {},
      notice: () => {},
      debug: () => {},
      setOutput: () => {},
      setFailed: (x) => errors.push(`setFailed: ${x}`),
      summary: new Proxy({}, {get: () => function () { return this; }}),
    };
    let thrown = null;
    try {
      await fn(ctx, github, core);
    } catch (e) {
      thrown = e instanceof ReferenceError
        ? `${e.message} (Actions-only global unsupported; supported: context, github, core)`
        : String(e && e.message ? e.message : e);
    }
    const labelsAdded = [];
    const labelsRemoved = [];
    const comments = [];
    const assignees = [];
    const other = [];
    for (const w of writes) {
      const k = `${w.ns}.${w.method}`;
      const r = w.request || {};
      if (k === 'issues.addLabels') labelsAdded.push(...(r.labels || []));
      else if (k === 'issues.removeLabel') labelsRemoved.push(r.name);
      else if (k === 'issues.setLabels') labelsAdded.push(...(r.labels || []));
      else if (k === 'issues.createComment') {
        const body = String(r.body || '');
        comments.push({digest: simpleDigest(body), length: body.length, preview: body.replace(/\s+/g, ' ').slice(0, 120)});
      } else if (k === 'issues.addAssignees') assignees.push(...(r.assignees || []));
      else other.push(k);
    }
    const result = {
      target: `#${n}${fresh ? ':fresh' : ''}`,
      event, action,
      writes: writes.length,
      labels_added: labelsAdded,
      labels_removed: labelsRemoved,
      comments,
      assignees,
      other_writes: other,
      warnings,
      errors,
    };
    if (thrown) result.errors = [...errors, thrown];
    return result;
  };
}

function simpleDigest(s) {
  return execFileSync('sha256sum', {input: s, encoding: 'utf8'}).slice(0, 12);
}

async function main() {
  const [workflow, slug, event, action, stepArg, ...targets] = process.argv.slice(2);
  if (!workflow || !slug || !event || !action || !stepArg || targets.length === 0) {
    fail('usage: workflow-script-probe.mjs <workflow> <owner/repo> <event> <action> <step> <target...>');
  }
  if (!/^[\w.-]+\/[\w.-]+$/.test(slug)) fail(`invalid repo slug '${slug}'`);
  if (!fs.existsSync(workflow)) fail(`workflow file not found: ${workflow}`);
  const body = extractScript(fs.readFileSync(workflow, 'utf8'), Number(stepArg));
  // Keep stdout JSON-only: script console output goes to stderr.
  console.log = (...a) => process.stderr.write(a.join(' ') + '\n');
  const run = makeRun(body, slug, event, action);
  let bad = false;
  for (const t of targets) {
    try {
      const r = await run(t);
      if (r.errors.length) bad = true;
      process.stdout.write(JSON.stringify(r) + '\n');
    } catch (e) {
      bad = true;
      process.stdout.write(JSON.stringify({target: t, error: String(e && e.message ? e.message : e)}) + '\n');
    }
  }
  process.exit(bad ? 1 : 0);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
