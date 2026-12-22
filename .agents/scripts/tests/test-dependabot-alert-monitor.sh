#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/dependabot-alert-monitor-XXXXXX")"

cleanup() {
	rm -rf "$TEST_TMP" 2>/dev/null || true
	return 0
}
trap cleanup EXIT

fail() {
	local message="$1"
	printf 'FAIL: %s\n' "$message" >&2
	exit 1
	return 1
}

write_repos_json() {
	local repos_json="$1"
	cat >"$repos_json" <<'JSON'
{
  "initialized_repos": [
    {"slug": "owner/project", "path": "/tmp/project", "pulse": true, "role": "maintainer"},
    {"slug": "owner/disabled", "path": "/tmp/disabled", "pulse": true, "dependabot_alert_monitor": false},
    {"slug": "owner/contributor", "path": "/tmp/contributor", "pulse": true, "role": "contributor"},
    {"slug": "owner/local", "path": "/tmp/local", "pulse": true, "local_only": true}
  ]
}
JSON
	return 0
}

write_fanout_repos_json() {
	local repos_json="$1"
	cat >"$repos_json" <<'JSON'
{
  "initialized_repos": [
    {"slug": "owner/first", "pulse": true, "role": "maintainer"},
    {"slug": "owner/second", "pulse": true, "role": "maintainer"},
    {"slug": "owner/third", "pulse": true, "role": "maintainer"}
  ]
}
JSON
	return 0
}

TEST_CORE_REMAINING=5000
TEST_ALERT_FAILURE_REPO=""
TEST_ALERT_FAILURE_MESSAGE=""

test_alerts_response() {
	local endpoint="$1"
	local repo_slug="${endpoint#repos/}"
	repo_slug="${repo_slug%%/dependabot/alerts*}"
	if [[ -n "$TEST_ALERT_FAILURE_REPO" && "$repo_slug" == "$TEST_ALERT_FAILURE_REPO" ]]; then
		printf '%s\n' "$TEST_ALERT_FAILURE_MESSAGE" >&2
		return 1
	fi
	case "$repo_slug" in
	owner/project)
		cat <<'JSON'
[[
  {"state":"open","dependency":{"package":{"name":"litellm","ecosystem":"pip"},"manifest_path":"requirements.txt"},"security_advisory":{"severity":"high"},"security_vulnerability":{"first_patched_version":{"identifier":"1.84.0"}}},
  {"state":"open","dependency":{"package":{"name":"litellm","ecosystem":"pip"},"manifest_path":"requirements-lock.txt"},"security_advisory":{"severity":"critical"},"security_vulnerability":{"first_patched_version":{"identifier":"1.84.0"}}},
  {"state":"open","dependency":{"package":{"name":"diskcache","ecosystem":"pip"},"manifest_path":"requirements.txt"},"security_advisory":{"severity":"medium"},"security_vulnerability":{"first_patched_version":null}},
  {"state":"open","dependency":{"package":{"name":"aiohttp","ecosystem":"pip"},"manifest_path":"uv.lock"},"security_advisory":{"severity":"high"},"security_vulnerability":{"first_patched_version":{"identifier":"3.9.4"}}},
  {"state":"open","dependency":{"package":{"name":"aiohttp","ecosystem":"pip"},"manifest_path":"uv.lock"},"security_advisory":{"severity":"medium"},"security_vulnerability":{"first_patched_version":{"identifier":"3.10.11"}}},
  {"state":"open","dependency":{"package":{"name":"aiohttp","ecosystem":"pip"},"manifest_path":"uv.lock"},"security_advisory":{"severity":"low"},"security_vulnerability":{"first_patched_version":null}}
]]
JSON
		;;
	*) printf '[]\n' ;;
	esac
	return 0
}

gh() {
	local command="${1:-}"
	shift || true
	case "$command" in
	api)
		local endpoint=""
		local jq_expr=""
		local include=0
		while [[ $# -gt 0 ]]; do
			case "$1" in
			--paginate|--slurp)
				shift
				;;
			--include)
				include=1
				shift
				;;
			-H)
				shift 2
				;;
			--jq)
				jq_expr="${2:-}"
				shift 2
				;;
			*)
				[[ -n "$endpoint" ]] || endpoint="$1"
				shift
				;;
			esac
		done
		printf '%s\n' "$endpoint" >>"${TEST_TMP}/api.log"
		printf '%s|%s\n' "${AIDEVOPS_GH_ROUTE_DECISION:-unset}" "$endpoint" >>"${TEST_TMP}/routes.log"
		# Dormancy validator probes: unchanged repos answer 304 like gh 2.102.
		if [[ "$include" == "1" ]]; then
			printf 'gh: HTTP 304\n' >&2
			return 1
		fi
		case "$endpoint" in
		graphql)
			local empty_pages='[{"data":{"repository":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}]'
			printf '%s\n' "${legacy_pages:-$empty_pages}"
			;;
		rate_limit)
			if [[ "$jq_expr" == *'.resources.core.remaining'* ]]; then
				printf '%s\n' "$TEST_CORE_REMAINING"
			else
				printf '{"resources":{"core":{"remaining":%s}}}\n' "$TEST_CORE_REMAINING"
			fi
			;;
		repos/*/dependabot/alerts*)
			test_alerts_response "$endpoint"
			return $?
			;;
		*)
			printf '[]\n'
			;;
		esac
		;;
	issue)
		local subcommand="${1:-}"
		shift || true
		case "$subcommand" in
		list)
			local search=""
			while [[ $# -gt 0 ]]; do
				case "$1" in
				--search)
					search="$2"
					shift 2
					;;
				*)
					shift
					;;
				esac
			done
			local title_search="${search#\"}"
			title_search="${title_search%%\" in:title*}"
			if [[ -f "${TEST_TMP}/issues.log" ]] && grep -Fq "$title_search" "${TEST_TMP}/issues.log"; then
				printf '1\n'
			else
				printf '\n'
			fi
			;;
		*)
			return 1
			;;
		esac
		;;
	label)
		return 0
		;;
	*)
		return 1
		;;
	esac
	return 0
}

gh_create_issue() {
	local title=""
	local repo=""
	local body_file=""
	local labels=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo)
			repo="$2"
			shift 2
			;;
		--title)
			title="$2"
			shift 2
			;;
		--body-file)
			body_file="$2"
			shift 2
			;;
		--label)
			labels="${labels}${labels:+,}$2"
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	printf '%s|%s|%s\n' "$repo" "$title" "$labels" >>"${TEST_TMP}/issues.log"
	if [[ -n "$body_file" ]]; then
		cp "$body_file" "${TEST_TMP}/body-$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ').md"
	fi
	printf 'https://github.com/%s/issues/%s\n' "$repo" "$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ')"
	return 0
}

export -f test_alerts_response
export -f gh
export -f gh_create_issue

HOME="${TEST_TMP}/home"
LOGFILE="${TEST_TMP}/pulse.log"
DEPENDABOT_ALERT_MONITOR_STATE_DIR="${TEST_TMP}/state"
export HOME LOGFILE DEPENDABOT_ALERT_MONITOR_STATE_DIR

# shellcheck source=../dependabot-alert-monitor.sh
source "${SCRIPTS_DIR}/dependabot-alert-monitor.sh"

gh_issue_edit_safe() {
	printf '%s\n' "$*" >>"${TEST_TMP}/edits.log"
	return 0
}

# shared-constants.sh defines the production gh_create_issue wrapper; restore
# the test double after sourcing so no real GitHub writes can occur.
gh_create_issue() {
	local title=""
	local repo=""
	local body_file=""
	local labels=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo)
			repo="$2"
			shift 2
			;;
		--title)
			title="$2"
			shift 2
			;;
		--body-file)
			body_file="$2"
			shift 2
			;;
		--label)
			labels="${labels}${labels:+,}$2"
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	printf '%s|%s|%s\n' "$repo" "$title" "$labels" >>"${TEST_TMP}/issues.log"
	if [[ -n "$body_file" ]]; then
		cp "$body_file" "${TEST_TMP}/body-$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ').md"
	fi
	printf 'https://github.com/%s/issues/%s\n' "$repo" "$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ')"
	return 0
}

repos_json="${TEST_TMP}/repos.json"
write_repos_json "$repos_json"

dependabot_alert_monitor_scan_repos "$repos_json" "0" || fail "scan failed"

if ! grep -q '^dependabot-alert-monitor-core-budget-rest|rate_limit$' "${TEST_TMP}/routes.log"; then
	fail "core-budget preflight was not explicitly attributed"
fi
if ! grep -q '^dependabot-alert-monitor-alerts-rest|repos/owner/project/dependabot/alerts' "${TEST_TMP}/routes.log"; then
	fail "Dependabot alert reads were not explicitly attributed"
fi

issue_count="$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ')"
[[ "$issue_count" == "3" ]] || fail "expected 3 grouped issues, got ${issue_count}"

# GH#38328: alerts for one package with different patched versions (and one
# with no patch yet) produce exactly one remediation issue listing every version.
aiohttp_count="$(grep -c 'owner/project|Remediate dependency alert: aiohttp (pip)|' "${TEST_TMP}/issues.log")"
[[ "$aiohttp_count" == "1" ]] || fail "expected 1 aiohttp issue across patched versions, got ${aiohttp_count}"
if grep -q 'Investigate dependency alert: aiohttp' "${TEST_TMP}/issues.log"; then
	fail "partially patched package filed a separate investigation issue"
fi
aiohttp_body="$(grep -l "for \`aiohttp\`" "${TEST_TMP}"/body-*.md)"
[[ -n "$aiohttp_body" ]] || fail "aiohttp issue body missing"
grep -Fq "Patched versions reported by GitHub across these alerts: \`3.10.11, 3.9.4\`" "$aiohttp_body" ||
	fail "aiohttp body does not list every patched version"
grep -Fq 'Alerts with no patched version reported yet: 1' "$aiohttp_body" ||
	fail "aiohttp body does not report the unpatched alert"
grep -Fq 'report 3 open alert(s)' "$aiohttp_body" || fail "aiohttp body alert count is wrong"

if ! grep -q 'owner/project|Remediate dependency alert: litellm (pip)|.*auto-dispatch.*origin:worker.*tier:standard' "${TEST_TMP}/issues.log"; then
	fail "patched alert group did not create worker-ready remediation issue"
fi

if ! grep -q 'owner/project|Investigate dependency alert: diskcache (pip)|.*auto-dispatch.*origin:worker.*status:available.*tier:standard' "${TEST_TMP}/issues.log"; then
	fail "no-patch alert group did not create worker-ready investigation issue"
fi

if grep -q 'owner/project|Investigate dependency alert: diskcache (pip)|.*needs-' "${TEST_TMP}/issues.log"; then
	fail "no-patch alert group attached a Pulse-excluded needs-* hold label"
fi

# GH#43516: every generated auto-dispatch dependency issue (patched or no-patch)
# must remain eligible under Pulse's canonical non-dispatchable label predicate.
# shellcheck source=../infrastructure-advisory-lib.sh
source "${SCRIPTS_DIR}/infrastructure-advisory-lib.sh"
_dam_non_dispatchable_jq="$(pulse_non_dispatchable_labels_jq_definition)" ||
	fail "could not load pulse_non_dispatchable_labels_jq_definition"
while IFS='|' read -r _dam_repo _dam_title _dam_labels_csv; do
	[[ -n "$_dam_labels_csv" ]] || continue
	_dam_is_excluded=$(printf '%s\n' "$_dam_labels_csv" | jq -R 'split(",")' | jq -r "${_dam_non_dispatchable_jq}"$'\n''aidevops_has_non_dispatchable_label') ||
		fail "failed to evaluate Pulse exclusion predicate for ${_dam_title}"
	[[ "$_dam_is_excluded" == "false" ]] ||
		fail "generated dependency issue is excluded from Pulse dispatch: ${_dam_repo} | ${_dam_title} | ${_dam_labels_csv}"
done <"${TEST_TMP}/issues.log"

if grep -q 'owner/disabled\|owner/contributor\|owner/local' "${TEST_TMP}/api.log"; then
	fail "non-managed/opted-out repos were scanned"
fi

if grep -Eqi '(CVE-[0-9]|GHSA-|/security/dependabot)' "${TEST_TMP}/issues.log" "${TEST_TMP}"/body-*.md; then
	fail "issue output leaked advisory identifiers or alert URLs"
fi

dependabot_alert_monitor_scan_repos "$repos_json" "0" || fail "second scan failed"
second_issue_count="$(wc -l <"${TEST_TMP}/issues.log" | tr -d ' ')"
[[ "$second_issue_count" == "3" ]] || fail "state dedupe created duplicate issues"

# GH#43521: simulate an existing seen key from before the migration. Only
# the first issue has unambiguous creation-time provenance and no other hold.
legacy_pages=$(jq -n '
	{number:42, title:"Investigate dependency alert: diskcache (pip)", state:"OPEN",
	 createdAt:"2026-12-20T01:00:00Z", author:{login:"worker"}, assignees:{totalCount:0},
	 labels:{pageInfo:{hasNextPage:false},nodes:
	   (["auto-dispatch","origin:worker","status:available","needs-investigation"] | map({name:.}))},
	 timelineItems:{pageInfo:{hasNextPage:false},nodes:[
	   {__typename:"LabeledEvent",actor:{login:"worker"},createdAt:"2026-12-20T01:00:03Z",
	    label:{name:"needs-investigation"}}]}} |
	[., (.timelineItems.nodes[0].actor.login = "human"),
	 (.timelineItems.nodes[0].createdAt = "2026-12-20T02:00:00Z"),
	 (.timelineItems.nodes += [(.timelineItems.nodes[0] | .__typename = "UnlabeledEvent"), .timelineItems.nodes[0]]),
	 (.timelineItems.pageInfo.hasNextPage = true), (.assignees.totalCount = 1),
	 (.state = "CLOSED"), (.labels.nodes |= .[1:]),
	 (("hold-for-review","no-auto-dispatch","needs-maintainer-input","status:blocked") as $name |
	   .labels.nodes += [{name:$name}])] |
	[{data:{repository:{issues:{nodes:.,pageInfo:{hasNextPage:false}}}}}]') || fail "legacy fixture"
legacy_repo="owner/legacy"
_dam_record_seen "$legacy_repo" 'diskcache|pip'
legacy_state=$(_dam_state_file_for_repo "$legacy_repo")
preview=$(_dam_migrate_legacy_holds "$legacy_repo" 1) || fail "migration preview failed"
[[ "$preview" == "DRY_RUN repo=$legacy_repo issue=42 remove-label=needs-investigation" ]] ||
	fail "dry run did not preview the legacy removal"
[[ ! -e "${TEST_TMP}/edits.log" && "$(<"$legacy_state")" == 'diskcache|pip' ]] || fail "dry run mutated legacy state"
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repo "$legacy_repo" 0 || fail "legacy scan failed"
dependabot_alert_monitor_scan_repo "$legacy_repo" 0 || fail "legacy rescan failed"
[[ "$(<"${TEST_TMP}/edits.log")" == "42 --repo owner/legacy --remove-label needs-investigation" ]] ||
	fail "expected exactly one legacy removal and no human or held edits"
[[ $(grep -c '^graphql$' "${TEST_TMP}/api.log") == 1 ]] || fail "migration repeated the history query"
unset legacy_pages

# Low budget must stop before the first repository alert request.
: >"${TEST_TMP}/api.log"
TEST_CORE_REMAINING=251
dependabot_alert_monitor_scan_repos "$repos_json" "1" || fail "low-budget scan failed"
if grep -q '/dependabot/alerts' "${TEST_TMP}/api.log"; then
	fail "low-budget preflight still entered repository fanout"
fi
if ! grep -q 'core budget insufficient for Dependabot fanout' "$LOGFILE"; then
	fail "low-budget preflight did not record a decision"
fi

fanout_repos_json="${TEST_TMP}/fanout-repos.json"
write_fanout_repos_json "$fanout_repos_json"
TEST_CORE_REMAINING=5000

# A primary/secondary rate-limit response stops the repository loop immediately.
: >"${TEST_TMP}/api.log"
TEST_ALERT_FAILURE_REPO="owner/first"
TEST_ALERT_FAILURE_MESSAGE="gh: API rate limit exceeded (HTTP 403)"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" || fail "rate-limited fanout scan failed"
if grep -q 'repos/owner/second/dependabot/alerts' "${TEST_TMP}/api.log"; then
	fail "rate-limited fanout continued to the second repository"
fi
if ! grep -q 'stopping Dependabot fanout after rate-limit response from owner/first' "$LOGFILE"; then
	fail "rate-limited fanout did not log its stop decision"
fi

disabled_marker() {
	local repo_slug="$1"
	_dam_disabled_marker_for_repo "$repo_slug"
	return 0
}

count_alert_reads() {
	local repo_slug="$1"
	grep -c "^repos/${repo_slug}/dependabot/alerts" "${TEST_TMP}/api.log" || true
	return 0
}

# GH#42387: rate-limit 403s (primary, secondary/abuse) are never cached as
# disabled and still return the fanout-abort code.
[[ ! -f "$(disabled_marker owner/first)" ]] || fail "rate-limit 403 was cached as disabled"
TEST_ALERT_FAILURE_MESSAGE="gh: You have triggered an abuse detection mechanism (HTTP 403)"
dependabot_alert_monitor_scan_repo "owner/first" "1"
scan_rc=$?
[[ "$scan_rc" == "$_DAM_RATE_LIMIT_RC" ]] || fail "abuse-detection 403 returned ${scan_rc}, expected ${_DAM_RATE_LIMIT_RC}"
[[ ! -f "$(disabled_marker owner/first)" ]] || fail "abuse-detection 403 was cached as disabled"
# A generic 403 while core budget is exhausted is a rate limit, not disabled.
TEST_CORE_REMAINING=0
TEST_ALERT_FAILURE_MESSAGE="gh: Forbidden (HTTP 403)"
dependabot_alert_monitor_scan_repo "owner/first" "1"
scan_rc=$?
[[ "$scan_rc" == "$_DAM_RATE_LIMIT_RC" ]] || fail "exhausted-budget 403 returned ${scan_rc}, expected ${_DAM_RATE_LIMIT_RC}"
[[ ! -f "$(disabled_marker owner/first)" ]] || fail "exhausted-budget 403 was cached as disabled"
TEST_CORE_REMAINING=5000

# Permission/configuration failures remain repo-local and do not suppress peers.
: >"${TEST_TMP}/api.log"
TEST_ALERT_FAILURE_MESSAGE="gh: Dependabot alerts are disabled for this repository. (HTTP 403)"
dependabot_alert_monitor_scan_repo "owner/first" "1" || fail "disabled dry run failed"
[[ ! -f "$(disabled_marker owner/first)" ]] || fail "dry run cached disabled alerts"
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "0" || fail "repo-local failure scan failed"
if ! grep -q 'repos/owner/second/dependabot/alerts' "${TEST_TMP}/api.log"; then
	fail "non-rate-limit repository failure stopped the remaining fanout"
fi
[[ -f "$(disabled_marker owner/first)" ]] || fail "disabled-alerts 403 was not cached"
rate_limit_reads="$(grep -c '^rate_limit$' "${TEST_TMP}/api.log" || true)"
[[ "$rate_limit_reads" == "1" ]] || fail "disabled-alerts 403 spent extra rate_limit reads (${rate_limit_reads} total)"

# The immediate second scan skips the cached repo: one alert read across two scans.
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" || fail "cached-disabled rescan failed"
[[ "$(count_alert_reads owner/first)" == "1" ]] || fail "cached disabled repo was re-read within TTL"
[[ "$(count_alert_reads owner/second)" == "2" ]] || fail "cached disabled repo suppressed peer scans"
grep -q 'Dependabot alerts disabled/inaccessible for owner/first (cached); skipping' "$LOGFILE" ||
	fail "cached disabled skip was not logged"

# After TTL expiry the repo is re-checked; a successful read clears the marker.
printf '%s\n' "$(($(date +%s) - 90000))" >"$(disabled_marker owner/first)"
TEST_ALERT_FAILURE_REPO=""
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "0" || fail "expired-marker scan failed"
[[ "$(count_alert_reads owner/first)" == "1" ]] || fail "expired disabled marker still skipped the repo"
[[ ! -f "$(disabled_marker owner/first)" ]] || fail "successful read did not clear the disabled marker"

# Proven-dormant repos (valid state, no pending wake) are skipped; awake repos scan.
# shellcheck source=../pulse-repo-dormancy.sh
source "${SCRIPTS_DIR}/pulse-repo-dormancy.sh"
PULSE_DORMANCY_DIR="${TEST_TMP}/dormancy"
export PULSE_DORMANCY_DIR
mkdir -p "$PULSE_DORMANCY_DIR"
printf '{"entered":%s,"reason":"no_candidates_or_prs_or_claims","wake":"","issues_etag":"\\"i1\\"","commits_etag":"\\"c1\\""}\n' \
	"$(date +%s)" >"${PULSE_DORMANCY_DIR}/owner--second.json"
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" || fail "dormancy fanout scan failed"
[[ "$(count_alert_reads owner/second)" == "0" ]] || fail "proven-dormant repo was scanned"
[[ "$(count_alert_reads owner/first)" == "1" ]] || fail "awake repo was not scanned during dormancy fanout"
[[ "$(count_alert_reads owner/third)" == "1" ]] || fail "awake repo without dormancy state was not scanned"
grep -q 'repo owner/second proven dormant; skipping Dependabot alert read' "$LOGFILE" ||
	fail "dormant skip was not logged"

# Dormancy disabled keeps full existing behaviour.
: >"${TEST_TMP}/api.log"
PULSE_REPO_DORMANCY_ENABLED=0 dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" ||
	fail "dormancy-disabled scan failed"
[[ "$(count_alert_reads owner/second)" == "1" ]] || fail "dormancy-disabled run skipped a repo"

# A pending wake marker wakes the repo and it is scanned.
printf 'interactive:1:x\n' >"${PULSE_DORMANCY_DIR}/owner--second.wake"
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" || fail "woken-repo scan failed"
[[ "$(count_alert_reads owner/second)" == "1" ]] || fail "repo with pending wake was skipped"

# Standalone runs without the pulse dormancy gate scan every repo.
printf '{"entered":%s,"wake":"","issues_etag":"\\"i1\\"","commits_etag":"\\"c1\\""}\n' \
	"$(date +%s)" >"${PULSE_DORMANCY_DIR}/owner--third.json"
unset -f pulse_repo_scan_allowed
: >"${TEST_TMP}/api.log"
dependabot_alert_monitor_scan_repos "$fanout_repos_json" "1" || fail "standalone scan failed"
[[ "$(count_alert_reads owner/third)" == "1" ]] || fail "standalone run applied dormancy skipping"

printf 'PASS dependabot alert monitor grouped managed repo alerts\n'
