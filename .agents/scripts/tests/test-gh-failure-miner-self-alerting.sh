#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Self-alerting workflow suppression and parked-issue recurrence notes (GH#43339).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"
ISSUES="${SCRIPT_DIR}/../gh-failure-miner-issues.sh"

# shellcheck disable=SC1090
source <(sed -n '/^workflow_has_failure_miner_ignore()/,/^}/p' "$HELPER")
# shellcheck disable=SC1090
source <(sed -n '/^signal_tag_search_query()/,/^}/p;/^open_alert_issue_tracks_workflow()/,/^}/p;/^notify_parked_miner_issue()/,/^}/p' "$ISSUES")

GFM_SOURCE_LABEL="source:ci-failure-miner"
fail=0
ok() {
	printf 'PASS %s\n' "$1"
	return 0
}
bad() {
	printf 'FAIL %s\n' "$1"
	fail=1
	return 0
}

WORKFLOW_BODY=""
COMMENTS_OUT=""
POSTED=""
gh() {
	case "$*" in
	*"issue comment"*)
		POSTED="${POSTED}x"
		;;
	*"issue list"*"--author"*)
		printf '[{"number":9,"title":"Host watch alert","body":"Workflow Host Watch is failing","labels":[]},{"number":10,"title":"x","body":"Host Watch","labels":[{"name":"source:ci-failure-miner"}]},{"number":11,"title":"Beta availability alert (beta-host-watch)","body":"<!-- beta-host-watch:sig=abc -->","labels":[]},{"number":12,"title":"Host watch incident","body":"unrelated","labels":[]}]\n'
		;;
	*"issue list"*"status:blocked"*)
		printf '[{"number":5,"createdAt":"2026-01-01T00:00:00Z","body":"gh-failure-miner:abc https://github.com/o/r/actions/runs/100"}]\n'
		;;
	*"/comments"*)
		printf '%s' "$COMMENTS_OUT"
		;;
	*"/contents/"*)
		printf '%s\n' "$WORKFLOW_BODY"
		;;
	*)
		return 1
		;;
	esac
	return 0
}

SHA="abcdef1234567"
P=".github/workflows/watch.yml"
WORKFLOW_BODY=$'# aidevops:failure-miner-ignore\non:\n  schedule:'
workflow_has_failure_miner_ignore o/r "$P" "$SHA" && ok "marker detected" || bad "marker detected"
WORKFLOW_BODY=$'name: CI\non:\n  schedule:'
workflow_has_failure_miner_ignore o/r "$P" "$SHA" && bad "ordinary workflow mined" || ok "ordinary workflow mined"
workflow_has_failure_miner_ignore o/r "../x.yml" "$SHA" && bad "traversal rejected" || ok "traversal rejected"

rc=0
n=$(open_alert_issue_tracks_workflow o/r "Host Watch") || rc=$?
[[ "$rc" -eq 0 && "$n" == "9" ]] && ok "alert tracker matched (miner issue ignored)" || bad "alert tracker matched"
rc=0
open_alert_issue_tracks_workflow o/r "Unrelated CI" >/dev/null || rc=$?
[[ "$rc" -eq 1 ]] && ok "no tracker for ordinary workflow" || bad "no tracker for ordinary workflow"

# Hyphenated stem: display name differs from title/body text
rc=0
n=$(open_alert_issue_tracks_workflow o/r "Beta Host Watch") || rc=$?
[[ "$rc" -eq 0 && "$n" == "11" ]] && ok "display name matches hyphenated tracker" || bad "display name matches hyphenated tracker (rc=$rc n=$n)"
stem_cluster='{"examples":[{"affected_paths":[".github/workflows/beta-host-watch.yml"]}]}'
rc=0
n=$(open_alert_issue_tracks_workflow o/r "Totally Different" "$stem_cluster") || rc=$?
[[ "$rc" -eq 0 && "$n" == "11" ]] && ok "workflow file stem matches tracker" || bad "workflow file stem matches tracker (rc=$rc n=$n)"
rc=0
open_alert_issue_tracks_workflow o/r "Totally Different" '{"examples":[{"affected_paths":[".github/workflows/other.yml"]}]}' >/dev/null || rc=$?
[[ "$rc" -eq 1 ]] && ok "unrelated stem not matched" || bad "unrelated stem not matched"

# GH#43914: short stem `ci` must not match inside `incident`
rc=0
open_alert_issue_tracks_workflow o/r "Build Validation" '{"examples":[{"affected_paths":[".github/workflows/ci.yml"]}]}' >/dev/null || rc=$?
[[ "$rc" -eq 1 ]] && ok "short stem not matched inside longer word" || bad "short stem not matched inside longer word (rc=$rc)"

cluster='{"newest_event_at":"2026-01-03T00:00:00Z","examples":[{"run_url":"https://github.com/o/r/actions/runs/200"},{"run_url":"https://github.com/o/r/actions/runs/100"}]}'
COMMENTS_OUT='["2026-01-02T00:00:00Z","note"]'
POSTED=""
notify_parked_miner_issue o/r "$cluster" "gh-failure-miner:abc" false >/dev/null
[[ "$POSTED" == "x" ]] && ok "recurrence note posted once" || bad "recurrence note posted once (got '${POSTED}')"
COMMENTS_OUT='["2026-01-02T00:00:00Z","<!-- gfm-recurrence:200 -->"]'
POSTED=""
notify_parked_miner_issue o/r "$cluster" "gh-failure-miner:abc" false >/dev/null
[[ -z "$POSTED" ]] && ok "no repeat note for same run" || bad "no repeat note for same run"
COMMENTS_OUT='["2026-01-04T00:00:00Z","later"]'
POSTED=""
notify_parked_miner_issue o/r "$cluster" "gh-failure-miner:abc" false >/dev/null
[[ -z "$POSTED" ]] && ok "no note when evidence older than last comment" || bad "no note when older"
COMMENTS_OUT=''
POSTED=""
notify_parked_miner_issue o/r "$cluster" "gh-failure-miner:abc" true >/dev/null
[[ -z "$POSTED" ]] && ok "dry run posts nothing" || bad "dry run posts nothing"

exit "$fail"
