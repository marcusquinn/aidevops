#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# GH#36905: triage logic lives in the reusable workflow; this repo and managed
# downstream repos call it through thin callers.
WORKFLOW="${TEST_DIR}/../../../.github/workflows/issue-triage-gate-reusable.yml"
SELF_CALLER="${TEST_DIR}/../../../.github/workflows/issue-triage-gate.yml"
CALLER_TEMPLATE="${TEST_DIR}/../../templates/workflows/issue-triage-gate-caller.yml"
TESTS_RUN=0
TESTS_FAILED=0

check_pattern() {
	local pattern="$1"
	local name="$2"
	local file="${3:-$WORKFLOW}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if grep -qE -- "$pattern" "$file"; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s\n' "$name" >&2
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

check_permission_behavior() {
	local workflow="$1"
	if node - "$workflow" <<'NODE'
const fs = require('fs');
const source = fs.readFileSync(process.argv[2], 'utf8').split('          script: |\n')[1];
if (!source) throw new Error('workflow script not found');
const script = source.split('\n').map(line => line.startsWith('            ') ? line.slice(12) : line).join('\n');
const run = new (Object.getPrototypeOf(async function () {}).constructor)('context', 'github', 'core', script);

async function scenario(association, permission, expectedTrusted, options = {}) {
  const labels = [];
  let lookups = 0;
  const context = {repo: {owner: 'owner', repo: 'repo'}, payload: {
    action: 'opened', issue: {number: 1, user: {login: 'author', type: 'User'},
      author_association: association, labels: [], body: ''}
  }};
  const github = {request: async () => {
    lookups++;
    if (options.error) throw new Error('unavailable');
    return {data: {permission}};
  }, rest: {issues: {addLabels: async request => labels.push(...request.labels),
    createComment: async () => {}, removeLabel: async () => {}}}};
  await run(context, github, {warning: () => {}, error: () => {}});
  if (lookups !== 1 || labels.includes('needs-maintainer-review') === expectedTrusted ||
      labels.includes('external-contributor') === expectedTrusted) {
    throw new Error(`unexpected result for ${association}/${permission}: ${lookups} lookups, ${labels}`);
  }
}
(async () => {
  await scenario('CONTRIBUTOR', 'admin', true);
  await scenario('NONE', 'read', false);
  await scenario('FIRST_TIME_CONTRIBUTOR', 'none', false);
  await scenario('COLLABORATOR', null, false, {error: true});
  console.log('PASS live permission lookup and fail-closed triage behavior');
})().catch(error => { console.error(error); process.exitCode = 1; });
NODE
	then
		return 0
	fi
	return 1
}

# GH#41527: unsigned external framework issues get not-posted-with-aidevops and
# the /log-issue-aidevops request; signed, trusted and downstream issues do not.
check_unsigned_behavior() {
	local workflow="$1"
	if node - "$workflow" <<'NODE'; then
const fs = require('fs');
const source = fs.readFileSync(process.argv[2], 'utf8').split('          script: |\n')[1];
if (!source) throw new Error('workflow script not found');
const script = source.split('\n').map(line => line.startsWith('            ') ? line.slice(12) : line).join('\n');
const run = new (Object.getPrototypeOf(async function () {}).constructor)('context', 'github', 'core', script);
const signed = 'Report\n\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) v3.39.0 plugin for [OpenCode](https://opencode.ai)';

async function scenario(name, {repo = 'aidevops', body = '', permission = 'read', labelError = false,
  creators, corrected = [], existingRepoLabels = [], expectCreated}, expectLabel, expectOrigin = null) {
  process.env.AIDEVOPS_REPOSITORY = 'owner/aidevops';
  const labels = [];
  const created = [];
  const comments = [];
  const repoLabels = new Set(existingRepoLabels);
  const context = {repo: {owner: 'owner', repo}, payload: {
    action: 'opened', issue: {number: 7, user: {login: 'author', type: 'User'},
      author_association: 'NONE', labels: [], body}
  }};
  delete process.env.CREATOR_LABELS;
  delete process.env.CREATOR_KNOWN;
  if (creators) {
    const path = require('node:path');
    const root = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'creator-event-'));
    const event = path.join(root, 'opened.json');
    try {
      fs.writeFileSync(event, JSON.stringify(context.payload));
      const reader = path.resolve(path.dirname(process.argv[2]), '../../.agents/scripts/issue-creator-labels.mjs');
      const output = require('node:child_process').execFileSync(process.execPath, [reader, '--opened'],
        {env: {...process.env, GITHUB_EVENT_PATH: event}, encoding: 'utf8'});
      const fields = Object.fromEntries(output.trim().split('\n').map(line => line.split('=')));
      process.env.CREATOR_LABELS = fields.labels;
      process.env.CREATOR_KNOWN = fields.known;
    } finally { fs.rmSync(root, {recursive: true, force: true}); }
  }
  const github = {request: async () => ({data: {permission}}), rest: {issues: {
    getLabel: async request => {
      if (!repoLabels.has(request.name)) throw Object.assign(new Error('not found'), {status: 404});
      return {};
    },
    createLabel: async request => {
      repoLabels.add(request.name);
      created.push(request.name);
      return {};
    },
    listLabelsOnIssue: async () => ({data: corrected.map(name => ({name}))}),
    addLabels: async request => {
      if (labelError && request.labels.includes('not-posted-with-aidevops')) throw new Error('quota');
      labels.push(...request.labels);
    },
    createComment: async request => comments.push(request.body), removeLabel: async () => {}}}};
  await run(context, github, {warning: () => {}, error: () => {}});
  if (creators) require('node:assert/strict').deepEqual(labels.filter(l => l.startsWith('creator-')), creators, name);
  if (expectCreated) require('node:assert/strict').deepEqual(created.filter(l => l.startsWith('creator-')), expectCreated, `${name} created`);
  const labelled = labels.includes('not-posted-with-aidevops');
  const asked = comments.some(body => body.includes('Please post issues with aidevops'));
  const trusted = permission === 'write';
  const hasOrigin = expectOrigin ? labels.includes(expectOrigin) : !labels.some(label => label.startsWith('origin:'));
  if (labelled !== (expectLabel && !labelError) || asked !== expectLabel || !hasOrigin ||
      (!trusted && !labels.includes('needs-maintainer-review'))) {
    throw new Error(`${name}: labels=${labels} asked=${asked}`);
  }
}
(async () => {
  await scenario('unsigned framework issue', {body: 'Plain web report'}, true);
  await scenario('bare marker without rendered footer is unsigned', {body: 'Report\n\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->'}, true);
  await scenario('marker with non-aidevops footer is unsigned', {body: 'Report\n\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->\n---\nfooter'}, true);
  await scenario('CRLF signed framework issue', {body: signed.replace(/\n/g, '\r\n')}, false, 'origin:interactive');
  await scenario('signed framework issue', {body: signed}, false, 'origin:interactive');
  await scenario('indented marker is not a signature', {body: 'x\n  <!-- aidevops:sig -->'}, true);
  await scenario('downstream repository', {repo: 'other', body: 'Plain web report'}, false);
  await scenario('trusted author', {body: 'Plain web report', permission: 'write'}, false);
  await scenario('label failure keeps trust labels and request', {body: 'Plain web report', labelError: true}, true);
  await scenario('external declarations cannot provision arbitrary models', {
    body: 'Reporter harness: Codex CLI\nReporter model: arbitrary',
    creators: ['creator-harness:codex'], expectCreated: ['creator-harness:codex']}, true);
  await scenario('external declarations cannot provision unbounded numeric models', {
    body: 'Reporter harness: Codex CLI\nReporter model: claude-opus-9999',
    creators: ['creator-harness:codex'], expectCreated: ['creator-harness:codex']}, true);
  await scenario('external signed issue labels claude-opus-5-6 from signature', {
    body: signed + ' v1.19.6 with claude-opus-5-6 spent 23s on this with the user in an interactive session.',
    creators: ['creator-harness:opencode-v1', 'creator-model:claude-opus-5-6'],
    expectCreated: ['creator-harness:opencode-v1', 'creator-model:claude-opus-5-6']}, false, 'origin:interactive');
  await scenario('external signed issue labels prefixed catalog model with effort suffix', {
    body: signed + ' v1.19.6 with claude-opus-5-5-high spent 1m on this with the user in an interactive session.',
    creators: ['creator-harness:opencode-v1', 'creator-model:claude-opus-5-5-high'],
    expectCreated: ['creator-harness:opencode-v1', 'creator-model:claude-opus-5-5-high']}, false, 'origin:interactive');
  await scenario('external signed issue labels routed antigravity model', {
    body: 'Report\n\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) v3.39.494 plugin for [Antigravity](https://antigravity.google) v2.40.0 with gemini-4-neon-xhigh spent 1m on this with the user in an interactive session.',
    creators: ['creator-harness:antigravity', 'creator-model:gemini-4-neon-xhigh'],
    expectCreated: ['creator-harness:antigravity', 'creator-model:gemini-4-neon-xhigh']}, false, 'origin:interactive');
  await scenario('external issue reuses already-provisioned custom repo model label without creating', {
    body: 'Reporter harness: Codex CLI\nReporter model: custom-local-7b',
    existingRepoLabels: ['creator-model:custom-local-7b'],
    creators: ['creator-harness:codex', 'creator-model:custom-local-7b'],
    expectCreated: ['creator-harness:codex']}, true);
  await scenario('examples are not reporter declarations', {
    body: '  ~~~text\nReporter harness: Cursor\n  ~~~\nReporter model: bad,auto-dispatch', creators: []}, true);
  await scenario('late maintainer attribution wins', {
    body: signed + ' v2.6.7 with gpt-6.3-astra', permission: 'write',
    corrected: ['creator-model:local'], creators: ['creator-harness:opencode-v2']}, false);
  console.log('PASS unsigned framework issues are labelled and asked to use /log-issue-aidevops');
})().catch(error => { console.error(error); process.exitCode = 1; });
NODE
		return 0
	fi
	return 1
}

main() {
	local first_add="" first_create="" persistent_guard="" trusted_cleanup="" triage_labels=""
	first_add=$(grep -n 'await github\.rest\.issues\.addLabels' "$WORKFLOW" | head -1 | cut -d: -f1)
	first_create=$(grep -n 'await github\.rest\.issues\.createLabel' "$WORKFLOW" | head -1 | cut -d: -f1)
	persistent_guard=$(grep -n "issueLabels\.has('persistent')" "$WORKFLOW" | head -1 | cut -d: -f1)
	trusted_cleanup=$(grep -n 'if (authorIsTrusted)' "$WORKFLOW" | head -1 | cut -d: -f1)
	triage_labels=$(grep -n 'labels: triageLabels' "$WORKFLOW" | cut -d: -f1 | sed -n '1p')
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$first_add" =~ ^[0-9]+$ && "$first_create" =~ ^[0-9]+$ && "$first_add" -lt "$first_create" ]]; then
		printf 'PASS critical label application precedes label creation\n'
	else
		printf 'FAIL critical label application does not precede label creation\n' >&2
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$trusted_cleanup" =~ ^[0-9]+$ && "$persistent_guard" =~ ^[0-9]+$ && "$trusted_cleanup" -lt "$persistent_guard" ]]; then
		printf 'PASS trusted-author NMR cleanup precedes persistent non-task guard\n'
	else
		printf 'FAIL persistent non-task guard still bypasses trusted-author cleanup\n' >&2
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$persistent_guard" =~ ^[0-9]+$ && "$triage_labels" =~ ^[0-9]+$ && "$persistent_guard" -lt "$triage_labels" ]]; then
		printf 'PASS persistent non-task guard precedes triage label application\n'
	else
		printf 'FAIL persistent non-task guard does not precede triage label application\n' >&2
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi

	check_pattern "if \(!\[404, 422\]\.includes\(addError\.status\)\)" \
		"transient and quota failures are rethrown"
	check_pattern "lookupError\.status === 404" \
		"label creation requires an independent missing-label confirmation"
	check_pattern "const trustedRoles = \['OWNER', 'MEMBER'\]" \
		"bare collaborator association is excluded from trusted roles"
	check_pattern "issue\.user\.type === 'Bot' \|\|" \
		"trusted bots run through stale-NMR cleanup instead of returning early"
	check_pattern "hasExternalAuthoritySource = issueLabels\.has\('external-contributor'\)" \
		"trusted automation preserves explicit external-source authority gates"
	check_pattern "aidevops:origin:\(interactive\|worker\)" \
		"signed aidevops origin provenance is parsed from contributor issue bodies"
	check_pattern "const triageLabels = \['needs-maintainer-review', 'external-contributor'\]" \
		"external contributor authority and NMR labels are applied together"
	check_pattern "triageLabels\.push\(reportedOrigin\)" \
		"reported interactive or worker origin is restored by repository automation"
	check_pattern "reportedOrigin !== 'origin:worker'" \
		"unproven external worker labels are still stripped"
	check_pattern "collaborators/\{username\}/permission" \
		"collaborator authority uses the repository permission endpoint"
	TESTS_RUN=$((TESTS_RUN + 1))
	if ! check_permission_behavior "$WORKFLOW"; then
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	TESTS_RUN=$((TESTS_RUN + 1))
	if ! check_unsigned_behavior "$WORKFLOW"; then
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	check_pattern "Trust labels are applied but not-posted-with-aidevops failed" \
		"unsigned-provenance label failure cannot undo the trust labels"
	check_pattern "Run trusted-author cleanup first" \
		"persistent bypass documents trusted cleanup ordering"
	check_pattern "if \(!issueLabels\.has\(label\)\)" \
		"absent cleanup labels do not spend removal requests"
	check_pattern "Review label is applied but welcome comment failed" \
		"non-critical comment failure cannot undo the trust label"
	check_pattern "approve issue ' \+ issue\.number \+ ' ' \+ repoSlug" \
		"welcome approve command is repository-qualified"
	check_pattern "^  workflow_call:" "triage gate is a reusable workflow"
	check_pattern "repository: \\$\{\{ inputs\.aidevops_repository \|\| 'marcusquinn/aidevops' \}\}" \
		"scanner is fetched from the framework repository, not the caller"
	check_pattern "ref: \\$\{\{ inputs\.aidevops_ref \|\| 'main' \}\}" \
		"scanner checkout follows the pinned aidevops_ref"
	check_pattern "action === 'opened' && !throttleReport && issueLabels\.has\('needs-maintainer-review'\)" \
		"trusted NMR cleanup is limited to creation of non-throttle reports"
	check_pattern "action === 'reopened' && hasExternalAuthoritySource" \
		"reopened issues already triaged are not re-gated"
	check_pattern "uses: \./\.github/workflows/issue-triage-gate-reusable\.yml" \
		"aidevops self-caller uses the reusable workflow" "$SELF_CALLER"
	check_pattern "uses: marcusquinn/aidevops/\.github/workflows/issue-triage-gate-reusable\.yml@main" \
		"downstream caller template uses the reusable workflow" "$CALLER_TEMPLATE"
	check_pattern "types: \[opened, reopened\]" \
		"downstream caller template triggers on opened and reopened" "$CALLER_TEMPLATE"
	check_pattern "^      aidevops_ref: main$" \
		"downstream caller couples aidevops_ref to the uses ref" "$CALLER_TEMPLATE"
	check_pattern "^  issues: write$" \
		"downstream caller grants the issues write ceiling" "$CALLER_TEMPLATE"

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
