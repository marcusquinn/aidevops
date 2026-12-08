#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Offline test for actions-event-policy-helper.sh using a gh shim.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../actions-event-policy-helper.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/fx" "$TMP/home"
export HOME="$TMP/home"
unset AIDEVOPS_IGNORE_WORKER_RESERVE AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT \
	AIDEVOPS_PULSE_REST_CORE_CACHE
printf '4000\n' >"$TMP/fx/rest-remaining"
FAILS=0

assert() {
	local name="$1"
	local cond="$2"
	if [[ "$cond" == "0" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name"
		FAILS=$((FAILS + 1))
	fi
	return 0
}

cat >"$TMP/bin/gh" <<'SHIM'
#!/usr/bin/env bash
# Fixture-driven gh shim: maps the endpoint to $FX/<slug-with-underscores>/<name>.
fx="${FX_DIR:?}"
rest_rem="4000"
[[ -f "$fx/rest-remaining" ]] && rest_rem=$(tr -d '[:space:]' <"$fx/rest-remaining")
if [[ "${1:-}" == "api" && "${2:-}" == "-i" && "${3:-}" == "user" ]]; then
	reset_ts=$(( $(date -u +%s) + 3600 ))
	printf 'HTTP/2 200 \r\nx-ratelimit-remaining: %s\r\nx-ratelimit-limit: 5000\r\nx-ratelimit-reset: %s\r\nx-ratelimit-resource: core\r\n\r\n{"login":"tester"}\n' \
		"$rest_rem" "$reset_ts"
	exit 0
fi
method="GET"
endpoint=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	api) shift ;;
	--method) method="$2"; shift 2 ;;
	-H | --input) shift 2 ;;
	*) endpoint="$1"; shift ;;
	esac
done
if [[ "$method" != "GET" ]]; then
	printf '%s %s\n' "$method" "$endpoint" >>"$fx/writes.log"
	cat >"$fx/last-body.json"
	exit 0
fi
printf '%s\n' "$endpoint" >>"$fx/gets.log"
key="${endpoint%%\?*}"
key="${key//\//__}"
if [[ -f "$fx/defer-$key" ]]; then
	printf '[gh-transport] deferred\n' >&2
	exit 75
fi
if [[ -f "$fx/drop-after-$key" ]]; then
	printf '500\n' >"$fx/rest-remaining"
	rm -f "${HOME}/.aidevops/cache/pulse-rest-core.json" "$fx/drop-after-$key"
fi
if [[ -f "$fx/$key" ]]; then
	cat "$fx/$key"
	exit 0
fi
if [[ -f "$fx/FORBIDDEN" && "$endpoint" == *"/contents/"* ]]; then
	printf 'gh: Forbidden (HTTP 403)\n' >&2
	exit 1
fi
printf 'gh: Not Found (HTTP 404)\n' >&2
exit 1
SHIM
chmod +x "$TMP/bin/gh"

wf="repos/o/pub/contents/.github/workflows"
fx="$TMP/fx"
printf '{"default_branch":"main","visibility":"public"}' >"$fx/repos__o__pub"
printf '{"default_branch":"main","visibility":"private"}' >"$fx/repos__o__priv"
printf '{"default_branch":"main","visibility":"public"}' >"$fx/repos__o__none"
printf '[{"type":"file","path":".github/workflows/gate.yml"},{"type":"file","path":".github/workflows/ci.yml"}]' \
	>"$fx/${wf//\//__}"
printf '[{"type":"file","path":".github/workflows/ci.yml"}]' >"$fx/repos__o__none__contents__.github__workflows"
cat >"$fx/${wf//\//__}__gate.yml" <<'YML'
name: gate
on:
  pull_request_target:
    types: [opened]
  issues:
    types: [labeled]
  schedule:
    - cron: "0 0 * * 0"
  workflow_dispatch:
jobs:
  a:
    uses: ./.github/workflows/local.yml
YML
cat >"$fx/${wf//\//__}__ci.yml" <<'YML'
name: ci
on: [push, pull_request]
jobs: {}
YML
cp "$fx/${wf//\//__}__ci.yml" "$fx/repos__o__none__contents__.github__workflows__ci.yml"
printf '{"total_count":0,"policies":[]}' >"$fx/repos__o__pub__actions__policies"

export FX_DIR="$fx"
export PATH="$TMP/bin:$PATH"
export AUDIT_LOG_FILE="$TMP/audit.jsonl"

"$HELPER" status --repo o/pub >"$TMP/out" 2>&1
assert "status uncovered exits 1" "$([[ $? -eq 1 ]] && echo 0 || echo 1)"
assert "status lists gate.yml only" "$(grep -q 'gate.yml' "$TMP/out" && ! grep -q 'ci.yml' "$TMP/out" && echo 0 || echo 1)"

"$HELPER" plan --repo o/pub >"$TMP/plan.json" 2>&1
plan_rc=$?
assert "plan exits 0" "$plan_rc"
[[ "$plan_rc" -eq 0 ]] || cat "$TMP/plan.json"
assert "plan include is exact path" "$(jq -e '.conditions.workflow_path.include == [".github/workflows/gate.yml"] and .conditions.workflow_path.exclude == []' "$TMP/plan.json" >/dev/null && echo 0 || echo 1)"
assert "plan allowed_events is full union" "$(jq -e '.rules[0].parameters.allowed_events == ["issues","pull_request_target","schedule","workflow_call","workflow_dispatch"]' "$TMP/plan.json" >/dev/null && echo 0 || echo 1)"
assert "plan enforcement active" "$(jq -e '.enforcement == "active" and .name == "aidevops-pull-request-target-gates"' "$TMP/plan.json" >/dev/null && echo 0 || echo 1)"

"$HELPER" status --repo o/priv >/dev/null 2>&1
assert "private repo exits 0" "$?"
"$HELPER" status --repo o/none >/dev/null 2>&1
assert "public repo without event exits 0" "$?"

"$HELPER" apply --repo o/pub >/dev/null 2>&1
assert "apply creates via POST" "$(grep -q '^POST repos/o/pub/actions/policies$' "$fx/writes.log" && echo 0 || echo 1)"

jq -c '. + {id:7}' "$fx/last-body.json" >"$fx/repos__o__pub__actions__policies__7"
printf '{"total_count":1,"policies":[{"id":7,"name":"aidevops-pull-request-target-gates","enforcement":"active","_links":{"self":{"href":"https://api.github.com/repos/o/pub/actions/policies/7"}}}]}' >"$fx/repos__o__pub__actions__policies"
"$HELPER" status --repo o/pub >/dev/null 2>&1
assert "status covered after apply exits 0" "$?"
"$HELPER" apply --repo o/pub >/dev/null 2>&1
assert "apply updates in place via PUT" "$(grep -q '^PUT repos/o/pub/actions/policies/7$' "$fx/writes.log" && echo 0 || echo 1)"

# Narrow allowed_events (only the gate event) must not cover a multi-event workflow.
printf '{"total_count":1,"policies":[{"id":9,"name":"x","enforcement":"active","_links":{"self":{"href":"https://api.github.com/orgs/o/actions/policies/9"}}}]}' >"$fx/repos__o__pub__actions__policies"
printf '{"id":9,"name":"x","enforcement":"active","conditions":{"workflow_path":{"include":[".github/workflows/*.yml"]}},"rules":[{"type":"restrict_action_events","parameters":{"allowed_events":["pull_request_target"]}}]}' >"$fx/orgs__o__actions__policies__9"
"$HELPER" status --repo o/pub >/dev/null 2>&1
assert "narrow allowed_events exits 1" "$([[ $? -eq 1 ]] && echo 0 || echo 1)"

# Positive control: full event union + glob include covers the workflow.
printf '{"id":9,"name":"x","enforcement":"active","conditions":{"workflow_path":{"include":[".github/workflows/*.yml"]}},"rules":[{"type":"restrict_action_events","parameters":{"allowed_events":["issues","pull_request_target","schedule","workflow_call","workflow_dispatch"]}}]}' >"$fx/orgs__o__actions__policies__9"
"$HELPER" status --repo o/pub >/dev/null 2>&1
assert "full union + glob include exits 0" "$?"

# Include naming a different path must not cover the workflow.
printf '{"id":9,"name":"x","enforcement":"active","conditions":{"workflow_path":{"include":[".github/workflows/other.yml"]}},"rules":[{"type":"restrict_action_events","parameters":{"allowed_events":["issues","pull_request_target","schedule","workflow_call","workflow_dispatch"]}}]}' >"$fx/orgs__o__actions__policies__9"
"$HELPER" status --repo o/pub >"$TMP/out" 2>&1
assert "include of different path exits 1" "$([[ $? -eq 1 ]] && echo 0 || echo 1)"
assert "different path reports uncovered gate" "$(grep -q 'UNCOVERED' "$TMP/out" && grep -q 'gate.yml' "$TMP/out" && echo 0 || echo 1)"

rm "$fx/orgs__o__actions__policies__9"
"$HELPER" status --repo o/pub >"$TMP/out" 2>&1
assert "detail read failure exits 2" "$([[ $? -eq 2 ]] && echo 0 || echo 1)"
assert "detail read failure reports error" "$(grep -q 'cannot read Actions policies' "$TMP/out" && echo 0 || echo 1)"

# Non-404 listing failure is an error, not an empty list.
: >"$fx/FORBIDDEN"
rm -f "$fx/${wf//\//__}"
"$HELPER" status --repo o/pub >/dev/null 2>&1
assert "listing 403 exits 2" "$([[ $? -eq 2 ]] && echo 0 || echo 1)"

"$HELPER" status --repo 'bad slug' >/dev/null 2>&1
assert "invalid slug exits 2" "$([[ $? -eq 2 ]] && echo 0 || echo 1)"

# --all-managed must skip contributed repositories (no admin rights) but still check owned ones.
rm -f "$fx/FORBIDDEN"
printf '%s' '{"initialized_repos":[{"slug":"o/none"},{"slug":"o/priv","private":true},{"slug":"x/contrib","contributed":true}]}' >"$TMP/repos.json"
AIDEVOPS_REPOS_JSON="$TMP/repos.json" "$HELPER" status --all-managed >"$TMP/out" 2>&1
assert "all-managed skips contributed repo (exit 0)" "$?"
assert "all-managed does not list contributed repo" "$(grep -q 'x/contrib' "$TMP/out" && echo 1 || echo 0)"
printf '%s' '{"initialized_repos":[{"slug":"o/none"},{"slug":"o/missing"}]}' >"$TMP/repos2.json"
AIDEVOPS_REPOS_JSON="$TMP/repos2.json" "$HELPER" status --all-managed >/dev/null 2>&1
assert "all-managed still fails on owned repo API error" "$([[ $? -eq 2 ]] && echo 0 || echo 1)"

# Worker reserve gating for --all-managed (GH#42151): startup deferral, override,
# targeted --repo exemption, mid-loop break, and rc=75 clean deferral.
printf '500\n' >"$fx/rest-remaining"
rm -f "${HOME}/.aidevops/cache/pulse-rest-core.json"
: >"$fx/gets.log"
AIDEVOPS_REPOS_JSON="$TMP/repos.json" "$HELPER" status --all-managed >"$TMP/out" 2>&1
assert "all-managed defers cleanly below worker reserve (exit 0)" "$?"
assert "all-managed startup deferral makes zero repo calls" "$([[ ! -s "$fx/gets.log" ]] && echo 0 || echo 1)"
assert "all-managed startup deferral logs reserve notice" "$(grep -q 'REST-core worker reserve active' "$TMP/out" && echo 0 || echo 1)"

: >"$fx/gets.log"
"$HELPER" status --repo o/none >"$TMP/out" 2>&1
assert "targeted --repo status bypasses background worker reserve" "$?"
assert "targeted --repo status performed repo read" "$(grep -q '^repos/o/none$' "$fx/gets.log" && echo 0 || echo 1)"

: >"$fx/gets.log"
AIDEVOPS_IGNORE_WORKER_RESERVE=1 AIDEVOPS_REPOS_JSON="$TMP/repos.json" "$HELPER" status --all-managed >"$TMP/out" 2>&1
assert "AIDEVOPS_IGNORE_WORKER_RESERVE=1 overrides all-managed deferral" "$?"
assert "override scanned owned repo" "$(grep -q '^repos/o/none$' "$fx/gets.log" && echo 0 || echo 1)"

printf '4000\n' >"$fx/rest-remaining"
rm -f "${HOME}/.aidevops/cache/pulse-rest-core.json"
printf '%s' '{"initialized_repos":[{"slug":"o/none"},{"slug":"o/pub"}]}' >"$TMP/repos-mid.json"
touch "$fx/drop-after-repos__o__none"
: >"$fx/gets.log"
AIDEVOPS_REPOS_JSON="$TMP/repos-mid.json" "$HELPER" status --all-managed >"$TMP/out" 2>&1
assert "mid-loop worker reserve drop exits 0 cleanly" "$?"
assert "mid-loop reserve checked first repo" "$(grep -q '^repos/o/none$' "$fx/gets.log" && echo 0 || echo 1)"
assert "mid-loop reserve skipped second repo" "$(grep -q '^repos/o/pub$' "$fx/gets.log" && echo 1 || echo 0)"
assert "mid-loop reserve logs remaining deferred" "$(grep -q 'remaining deferred' "$TMP/out" && echo 0 || echo 1)"

printf '4000\n' >"$fx/rest-remaining"
rm -f "${HOME}/.aidevops/cache/pulse-rest-core.json"
printf '%s' '{"initialized_repos":[{"slug":"o/none"},{"slug":"o/pub"},{"slug":"o/missing"}]}' >"$TMP/repos-rc75.json"
touch "$fx/defer-repos__o__pub"
: >"$fx/gets.log"
AIDEVOPS_REPOS_JSON="$TMP/repos-rc75.json" "$HELPER" status --all-managed >"$TMP/out" 2>&1
assert "mid-loop rc=75 deferral exits 0 cleanly (not error 2)" "$?"
assert "mid-loop rc=75 skipped third repo" "$(grep -q '^repos/o/missing$' "$fx/gets.log" && echo 1 || echo 0)"
assert "mid-loop rc=75 logs deferral notice" "$(grep -q 'rc=75' "$TMP/out" && echo 0 || echo 1)"
rm -f "$fx/defer-repos__o__pub"

if [[ "$FAILS" -ne 0 ]]; then
	printf '%s failure(s)\n' "$FAILS"
	exit 1
fi
printf 'all passed\n'
exit 0
