#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#42327: build_dependency_graph_cache carries forward cached snapshots for
# proven-dormant repos, and still fetches woken/uncached repos, honours
# PULSE_DEP_GRAPH_FORCE_REBUILD=1, and resumes after a deadline yield.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.config/aidevops"
export LOGFILE="${TEST_ROOT}/pulse.log"
export DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/cache/dep-graph.json"
export DEP_GRAPH_CACHE_TTL_SECS=1
FETCH_LOG="${TEST_ROOT}/fetched.txt"
DORMANT=""

# shellcheck source=../pulse-dep-graph.sh
source "${SCRIPT_DIR}/../pulse-dep-graph.sh"

gh_issue_list() {
	local slug=""
	while [[ $# -gt 0 ]]; do
		[[ "$1" == "--repo" ]] && slug="$2"
		shift
	done
	printf '%s\n' "$slug" >>"$FETCH_LOG"
	printf '[{"number":1,"title":"t1: fresh","body":"","labels":[],"state":"OPEN"}]\n'
	return 0
}

pulse_repo_scan_allowed() {
	local slug="$1" d=""
	for d in $DORMANT; do
		[[ "$d" != "$slug" ]] || return 1
	done
	return 0
}

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

seed_cache() {
	mkdir -p "${TEST_ROOT}/cache"
	printf '%s\n' '{"rebuild_complete":true,"rebuild_pending":[],"repos":{"o/a":{"built_at":5,"open_issues":[7],"task_to_issue":{},"blocked_by":{},"defer_flags":{}},"o/b":{"built_at":5,"open_issues":[8],"task_to_issue":{},"blocked_by":{},"defer_flags":{}}}}' >"$DEP_GRAPH_CACHE_FILE"
	: >"$FETCH_LOG"
	sleep 2
	return 0
}

printf '%s\n' '{"initialized_repos":[{"slug":"o/a","pulse":true},{"slug":"o/b","pulse":true},{"slug":"o/c","pulse":true}]}' >"${HOME}/.config/aidevops/repos.json"

# 1. dormant-skip + woken rescan + missing-cache fallback
seed_cache
DORMANT="o/a"
unset PULSE_DEP_GRAPH_FORCE_REBUILD PULSE_STAGE_DEADLINE_EPOCH
build_dependency_graph_cache || fail "build returned non-zero"
fetched=$(sort "$FETCH_LOG" | tr '\n' ' ')
[[ "$fetched" == "o/b o/c " ]] || fail "expected fetch of woken o/b and uncached o/c only, got: $fetched"
jq -e '.repos["o/a"].open_issues == [7] and (.repos["o/a"].built_at > 5) and .rebuild_complete == true and (.rebuild_pending == [])' "$DEP_GRAPH_CACHE_FILE" >/dev/null ||
	fail "dormant repo snapshot not carried forward with advanced built_at"
jq -e '.repos["o/b"].open_issues == [1]' "$DEP_GRAPH_CACHE_FILE" >/dev/null || fail "woken repo not rebuilt"
printf 'PASS: dormant skip, woken rescan, missing-cache fallback\n'

# 2. forced rebuild fetches everything
seed_cache
DORMANT="o/a o/b o/c"
PULSE_DEP_GRAPH_FORCE_REBUILD=1 build_dependency_graph_cache || fail "forced build failed"
fetched=$(sort "$FETCH_LOG" | tr '\n' ' ')
[[ "$fetched" == "o/a o/b o/c " ]] || fail "forced rebuild must fetch all repos, got: $fetched"
printf 'PASS: PULSE_DEP_GRAPH_FORCE_REBUILD=1 fetches every repo\n'

# 3. deadline yield keeps checkpoint, resume completes
seed_cache
DORMANT=""
rc=0
PULSE_STAGE_DEADLINE_EPOCH=1 build_dependency_graph_cache || rc=$?
[[ "$rc" -eq 124 ]] || fail "expected deadline yield 124, got $rc"
jq -e '.rebuild_complete == false and (.rebuild_pending | length) == 3' "$DEP_GRAPH_CACHE_FILE" >/dev/null || fail "checkpoint not retained"
: >"$FETCH_LOG"
build_dependency_graph_cache || fail "resume build failed"
jq -e '.rebuild_complete == true and (.rebuild_pending == [])' "$DEP_GRAPH_CACHE_FILE" >/dev/null || fail "resume did not complete"
printf 'PASS: deadline checkpoint resumes to completion\n'
