#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# test-rest-quota-identity-and-polling.sh — GH#42130 regression tests.
#
# Verifies:
# 1. dispatch-claim-runtime.sh::_resolve_runner token-hashed short-TTL cache
#    (hit, 0600 perms, GH_TOKEN rotation, hosts.yml change, TTL=0 bypass,
#    corrupt-entry recovery, and never caching whoami fallback).
# 2. pulse-macos-verification.sh label-filtered candidate discovery (no
#    full-repo pulls pagination), per-repo empty-scan cooldown, token-hashed
#    login cache, and mid-loop REST-core worker reserve deferral.
# 3. routine-comment-responder.sh empty-stamp short-circuit before identity
#    lookup and lossless updatedAt skip for clean routine-tracking issues.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../portable-stat.sh
source "${SCRIPTS_DIR}/portable-stat.sh"

PASS=0
FAIL=0

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		printf 'PASS: %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_contains() {
	local label="$1" needle="$2" haystack="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		printf 'PASS: %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (missing %s in %s)\n' "$label" "$needle" "$haystack" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_not_contains() {
	local label="$1" needle="$2" haystack="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		printf 'PASS: %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (unexpected %s in %s)\n' "$label" "$needle" "$haystack" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_CACHE_DIR="${TEST_ROOT}/cache"
export GH_CONFIG_DIR="${TEST_ROOT}/gh-config"
export AIDEVOPS_PULSE_REST_CORE_CACHE="${TEST_ROOT}/rest-core-cache.json"
mkdir -p "$HOME" "$AIDEVOPS_CACHE_DIR" "$GH_CONFIG_DIR"

write_rest_cache() {
	local remaining="$1"
	local now=0 reset=0
	now=$(date +%s)
	reset=$((now + 3600))
	printf '{"observed":%s,"remaining":%s,"limit":5000,"reset":%s,"resource":"core"}\n' \
		"$now" "$remaining" "$reset" >"$AIDEVOPS_PULSE_REST_CORE_CACHE"
	return 0
}

# =============================================================================
# 1. dispatch-claim-runtime.sh::_resolve_runner token-hashed cache
# =============================================================================
DCR_BIN="${TEST_ROOT}/dcr-bin"
DCR_LOG="${TEST_ROOT}/dcr-gh.log"
mkdir -p "$DCR_BIN"
: >"$DCR_LOG"

cat >"${DCR_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$DCR_LOG"
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	if [[ -n "${DCR_ROTATE_HOSTS_ON_LOOKUP:-}" ]]; then
		printf '%s\n' "$DCR_ROTATE_HOSTS_ON_LOOKUP" >"${GH_CONFIG_DIR}/hosts.yml"
	fi
	if [[ "${DCR_GH_FAIL:-0}" == "1" ]]; then
		exit 1
	fi
	printf '%s\n' "${DCR_GH_LOGIN:-runner-a}"
	exit 0
fi
exit 1
STUB
chmod +x "${DCR_BIN}/gh"

dcr_calls() {
	wc -l <"$DCR_LOG" | tr -d '[:space:]'
	return 0
}

run_dcr_resolve() {
	(
		export PATH="${DCR_BIN}:${PATH}"
		export DCR_LOG="$DCR_LOG"
		# shellcheck source=../dispatch-claim-runtime.sh
		source "${SCRIPTS_DIR}/dispatch-claim-runtime.sh"
		_dch_gh_read_with_deferral() {
			shift
			if "$@"; then
				return 0
			fi
			return 1
		}
		_resolve_runner ""
	)
	return 0
}

printf 'github.com:\n  user: runner-a\n' >"${GH_CONFIG_DIR}/hosts.yml"
out1=$(GH_TOKEN="tok-alpha" DCR_GH_LOGIN="runner-a" run_dcr_resolve)
out2=$(GH_TOKEN="tok-alpha" DCR_GH_LOGIN="runner-a" run_dcr_resolve)
assert_eq "dcr first call resolves login" "runner-a" "$out1"
assert_eq "dcr second call hits cache" "runner-a" "$out2"
assert_eq "dcr cache avoids second gh api user call" "1" "$(dcr_calls)"

cache_count=0
cache_perms="000"
for f in "${AIDEVOPS_CACHE_DIR}"/dispatch-claim-runner-*; do
	[[ -f "$f" ]] || continue
	cache_count=$((cache_count + 1))
	cache_perms=$(_file_perms "$f")
done
assert_eq "dcr writes one cache file" "1" "$cache_count"
assert_eq "dcr cache file has 0600 permissions" "600" "$cache_perms"

out3=$(GH_TOKEN="tok-beta" DCR_GH_LOGIN="runner-b" run_dcr_resolve)
assert_eq "dcr token rotation invalidates cache" "runner-b" "$out3"
assert_eq "dcr token rotation performs fresh api user call" "2" "$(dcr_calls)"

printf 'github.com:\n  user: runner-c\n' >"${GH_CONFIG_DIR}/hosts.yml"
out4=$(GH_TOKEN="tok-beta" DCR_GH_LOGIN="runner-c" run_dcr_resolve)
assert_eq "dcr hosts.yml change invalidates cache" "runner-c" "$out4"
assert_eq "dcr hosts.yml change performs fresh api user call" "3" "$(dcr_calls)"

out5=$(GH_TOKEN="tok-beta" DISPATCH_CLAIM_RUNNER_IDENTITY_TTL=0 DCR_GH_LOGIN="runner-c" run_dcr_resolve)
assert_eq "dcr TTL=0 returns fresh login" "runner-c" "$out5"
assert_eq "dcr TTL=0 bypasses cache" "4" "$(dcr_calls)"

# Corrupt cache file is rejected and re-fetched.
for f in "${AIDEVOPS_CACHE_DIR}"/dispatch-claim-runner-*; do
	[[ -f "$f" ]] && printf 'bad login; injected\n' >"$f"
done
out6=$(GH_TOKEN="tok-beta" DCR_GH_LOGIN="runner-c" run_dcr_resolve)
assert_eq "dcr rejects corrupt cached login and refetches" "runner-c" "$out6"
assert_eq "dcr corrupt entry triggers fresh api user call" "5" "$(dcr_calls)"

# Failed gh api user falls back to whoami and never caches the fallback.
out7=$(GH_TOKEN="tok-fail" DCR_GH_FAIL=1 run_dcr_resolve)
assert_eq "dcr failure falls back to whoami" "$(whoami)" "$out7"
out8=$(GH_TOKEN="tok-fail" DCR_GH_FAIL=0 DCR_GH_LOGIN="runner-recovered" run_dcr_resolve)
assert_eq "dcr does not cache whoami fallback" "runner-recovered" "$out8"

# Enterprise token rotation invalidates cache immediately.
calls_before_ent=$(dcr_calls)
out9=$(GH_TOKEN="tok-beta" GH_ENTERPRISE_TOKEN="ent-1" DCR_GH_LOGIN="runner-ent-1" run_dcr_resolve)
out10=$(GH_TOKEN="tok-beta" GH_ENTERPRISE_TOKEN="ent-2" DCR_GH_LOGIN="runner-ent-2" run_dcr_resolve)
assert_eq "dcr enterprise token 1 resolved" "runner-ent-1" "$out9"
assert_eq "dcr enterprise token rotation invalidates cache" "runner-ent-2" "$out10"
assert_eq "dcr enterprise token rotation made 2 fresh calls" "$((calls_before_ent + 2))" "$(dcr_calls)"

# XDG_CONFIG_HOME precedence is included when GH_CONFIG_DIR is unset.
XDG_A="${TEST_ROOT}/xdg-a"
XDG_B="${TEST_ROOT}/xdg-b"
mkdir -p "${XDG_A}/gh" "${XDG_B}/gh"
printf 'github.com:\n  user: xdg-a\n' >"${XDG_A}/gh/hosts.yml"
printf 'github.com:\n  user: xdg-b\n' >"${XDG_B}/gh/hosts.yml"
calls_before_xdg=$(dcr_calls)
out11=$(unset GH_CONFIG_DIR; XDG_CONFIG_HOME="$XDG_A" GH_TOKEN="tok-xdg" DCR_GH_LOGIN="runner-xdg-a" run_dcr_resolve)
out12=$(unset GH_CONFIG_DIR; XDG_CONFIG_HOME="$XDG_B" GH_TOKEN="tok-xdg" DCR_GH_LOGIN="runner-xdg-b" run_dcr_resolve)
assert_eq "dcr XDG_CONFIG_HOME A resolved" "runner-xdg-a" "$out11"
assert_eq "dcr XDG_CONFIG_HOME switch invalidates cache" "runner-xdg-b" "$out12"
assert_eq "dcr XDG_CONFIG_HOME switch made 2 fresh calls" "$((calls_before_xdg + 2))" "$(dcr_calls)"

# Symlinked hosts.yml disables caching cleanly (fail closed).
SYM_CFG="${TEST_ROOT}/gh-sym"
mkdir -p "$SYM_CFG"
ln -s "${XDG_A}/gh/hosts.yml" "${SYM_CFG}/hosts.yml"
calls_before_sym=$(dcr_calls)
out13=$(GH_CONFIG_DIR="$SYM_CFG" GH_TOKEN="tok-sym" DCR_GH_LOGIN="runner-sym-1" run_dcr_resolve)
out14=$(GH_CONFIG_DIR="$SYM_CFG" GH_TOKEN="tok-sym" DCR_GH_LOGIN="runner-sym-2" run_dcr_resolve)
assert_eq "dcr symlinked hosts.yml first call" "runner-sym-1" "$out13"
assert_eq "dcr symlinked hosts.yml bypasses cache on second call" "runner-sym-2" "$out14"
assert_eq "dcr symlinked hosts.yml made 2 fresh calls" "$((calls_before_sym + 2))" "$(dcr_calls)"

# Concurrent hosts.yml rotation mid-lookup must not persist cache under stale fingerprint (TOCTOU).
TOCTOU_CFG="${TEST_ROOT}/gh-toctou"
mkdir -p "$TOCTOU_CFG"
printf 'github.com:\n  user: before-rot\n' >"${TOCTOU_CFG}/hosts.yml"
calls_before_toctou=$(dcr_calls)
out15=$(GH_CONFIG_DIR="$TOCTOU_CFG" GH_TOKEN="tok-toctou" DCR_GH_LOGIN="runner-before" \
	DCR_ROTATE_HOSTS_ON_LOOKUP=$'github.com:\n  user: after-rot' run_dcr_resolve)
# Restore original hosts.yml; if the rotated lookup had mistakenly cached under
# the pre-lookup fingerprint, this second call would return runner-before from cache.
printf 'github.com:\n  user: before-rot\n' >"${TOCTOU_CFG}/hosts.yml"
out16=$(GH_CONFIG_DIR="$TOCTOU_CFG" GH_TOKEN="tok-toctou" DCR_GH_LOGIN="runner-fresh" run_dcr_resolve)
assert_eq "dcr mid-lookup rotation returns current lookup value" "runner-before" "$out15"
assert_eq "dcr mid-lookup rotation does not poison pre-rotation fingerprint cache" "runner-fresh" "$out16"
assert_eq "dcr mid-lookup rotation triggers fresh lookup on next call" "$((calls_before_toctou + 2))" "$(dcr_calls)"

# =============================================================================
# 2. pulse-macos-verification.sh: label filter, empty-scan TTL, login cache, mid-loop reserve
# =============================================================================
MAC_BIN="${TEST_ROOT}/mac-bin"
MAC_LOG="${TEST_ROOT}/mac-gh.log"
MAC_STATE="${TEST_ROOT}/mac-state"
MAC_REPO1="${TEST_ROOT}/repo-one"
MAC_REPO2="${TEST_ROOT}/repo-two"
MAC_REPOS_JSON="${TEST_ROOT}/repos.json"
mkdir -p "$MAC_BIN" "$MAC_STATE" "$MAC_REPO1" "$MAC_REPO2"
: >"$MAC_LOG"

cat >"${MAC_BIN}/uname" <<'STUB'
#!/usr/bin/env bash
printf 'Darwin\n'
STUB
chmod +x "${MAC_BIN}/uname"

cat >"${MAC_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s %s\n' "${1:-}" "${2:-}" "${3:-}" >>"$MAC_LOG"
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	if [[ -n "${MAC_ROTATE_HOSTS_ON_LOOKUP:-}" ]]; then
		printf '%s\n' "$MAC_ROTATE_HOSTS_ON_LOOKUP" >"${GH_CONFIG_DIR}/hosts.yml"
	fi
	printf '%s\n' "${MAC_GH_LOGIN:-maintainer}"
	exit 0
fi
if [[ "$*" == *"repos/owner/repo-one/issues?state=open&labels=needs-macos-verification"* ]]; then
	if [[ "${MAC_TRIP_RESERVE_AFTER_ONE:-0}" == "1" ]]; then
		now=$(date +%s)
		printf '{"observed":%s,"remaining":500,"limit":5000,"reset":%s,"resource":"core"}\n' \
			"$now" "$((now + 3600))" >"$AIDEVOPS_PULSE_REST_CORE_CACHE"
	fi
	exit 0
fi
if [[ "$*" == *"repos/owner/repo-two/issues?state=open&labels=needs-macos-verification"* ]]; then
	exit 0
fi
printf 'unexpected gh call: %s\n' "$*" >&2
exit 1
STUB
chmod +x "${MAC_BIN}/gh"

cat >"$MAC_REPOS_JSON" <<JSON
{
  "initialized_repos": [
    {"slug": "owner/repo-one", "path": "${MAC_REPO1}", "pulse": true, "maintenance": true, "local_only": false, "maintainer": "maintainer"},
    {"slug": "owner/repo-two", "path": "${MAC_REPO2}", "pulse": true, "maintenance": true, "local_only": false, "maintainer": "maintainer"}
  ]
}
JSON

write_rest_cache 4000
PATH="${MAC_BIN}:${PATH}" MAC_LOG="$MAC_LOG" AIDEVOPS_REPOS_CONFIG="$MAC_REPOS_JSON" \
	GH_TOKEN="mac-tok-1" bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MAC_STATE"
mac_log_1=$(<"$MAC_LOG")
assert_contains "macos cycle queries label-filtered issues endpoint" "issues?state=open&labels=needs-macos-verification" "$mac_log_1"
assert_not_contains "macos cycle never paginates full open pulls endpoint" "pulls?state=open" "$mac_log_1"
assert_eq "macos first cycle makes 3 calls (user + 2 repos)" "3" "$(wc -l <"$MAC_LOG" | tr -d '[:space:]')"

# Second cycle within empty-scan + login TTL makes 0 gh calls.
: >"$MAC_LOG"
PATH="${MAC_BIN}:${PATH}" MAC_LOG="$MAC_LOG" AIDEVOPS_REPOS_CONFIG="$MAC_REPOS_JSON" \
	GH_TOKEN="mac-tok-1" bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MAC_STATE"
assert_eq "macos second cycle within TTL makes 0 gh calls" "0" "$(wc -l <"$MAC_LOG" | tr -d '[:space:]')"

# Mid-loop worker reserve stops before scanning repo-two.
rm -rf "${MAC_STATE:?}/empty-scan"
: >"$MAC_LOG"
write_rest_cache 4000
PATH="${MAC_BIN}:${PATH}" MAC_LOG="$MAC_LOG" AIDEVOPS_REPOS_CONFIG="$MAC_REPOS_JSON" \
	GH_TOKEN="mac-tok-1" MAC_TRIP_RESERVE_AFTER_ONE=1 \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MAC_STATE" 2>/dev/null
mac_log_mid=$(<"$MAC_LOG")
assert_contains "macos mid-loop scans repo-one before reserve trips" "owner/repo-one" "$mac_log_mid"
assert_not_contains "macos mid-loop stops before repo-two after reserve trips" "owner/repo-two" "$mac_log_mid"

# Concurrent hosts.yml rotation mid-lookup must not poison pulse-macos login cache (TOCTOU).
MAC_TOCTOU_CFG="${TEST_ROOT}/mac-toctou-cfg"
MAC_TOCTOU_STATE="${TEST_ROOT}/mac-toctou-state"
mkdir -p "$MAC_TOCTOU_CFG" "$MAC_TOCTOU_STATE"
printf 'github.com:\n  user: mac-before\n' >"${MAC_TOCTOU_CFG}/hosts.yml"
: >"$MAC_LOG"
write_rest_cache 4000
PATH="${MAC_BIN}:${PATH}" MAC_LOG="$MAC_LOG" GH_CONFIG_DIR="$MAC_TOCTOU_CFG" \
	AIDEVOPS_REPOS_CONFIG="$MAC_REPOS_JSON" GH_TOKEN="mac-toctou-tok" \
	MAC_GH_LOGIN="maintainer" MAC_ROTATE_HOSTS_ON_LOOKUP=$'github.com:\n  user: mac-after' \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MAC_TOCTOU_STATE"
printf 'github.com:\n  user: mac-before\n' >"${MAC_TOCTOU_CFG}/hosts.yml"
: >"$MAC_LOG"
PATH="${MAC_BIN}:${PATH}" MAC_LOG="$MAC_LOG" GH_CONFIG_DIR="$MAC_TOCTOU_CFG" \
	AIDEVOPS_REPOS_CONFIG="$MAC_REPOS_JSON" GH_TOKEN="mac-toctou-tok" \
	MAC_GH_LOGIN="maintainer" \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MAC_TOCTOU_STATE"
assert_contains "macos mid-lookup rotation does not poison pre-rotation login cache" "api user" "$(<"$MAC_LOG")"

# =============================================================================
# 3. routine-comment-responder.sh: empty-stamp before identity & updatedAt skip
# =============================================================================
RCR_BIN="${TEST_ROOT}/rcr-bin"
RCR_LOG="${TEST_ROOT}/rcr-gh.log"
RCR_STATE="${TEST_ROOT}/rcr-state"
mkdir -p "$RCR_BIN" "$RCR_STATE"
: >"$RCR_LOG"

cat >"${RCR_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$RCR_LOG"
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	printf 'maintainer\n'
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
	if [[ "${RCR_MODE:-empty}" == "empty" ]]; then
		exit 0
	fi
	printf '10|%s\n' "${RCR_UPDATED_AT:-2026-12-08T01:00:00Z}"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/owner/active/issues/10/comments" ]]; then
	if [[ "${RCR_HAS_QUESTION:-0}" == "1" ]]; then
		printf '{"id":501,"author":"user","is_bot":false,"created":"2026-12-08T01:00:00Z","body":"Need help"}\n'
	else
		printf '{"id":500,"author":"maintainer","is_bot":false,"created":"2026-12-08T00:00:00Z","body":"DISPATCH_CLAIM worker=x"}\n'
	fi
	exit 0
fi
printf 'unexpected gh call: %s\n' "$*" >&2
exit 1
STUB
chmod +x "${RCR_BIN}/gh"

export ROUTINE_COMMENT_STATE_DIR="$RCR_STATE"
export ROUTINE_COMMENT_LOGFILE="${TEST_ROOT}/rcr-responder.log"
export AIDEVOPS_IGNORE_WORKER_RESERVE=1

# First scan on empty repo writes empty stamp.
PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=empty \
	bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/empty" "$TEST_ROOT" >/dev/null
# Second standalone scan within TTL must skip BEFORE calling gh api user.
: >"$RCR_LOG"
PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=empty \
	bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/empty" "$TEST_ROOT" >/dev/null
assert_eq "rcr empty TTL skips before api user and issue list (0 gh calls)" "0" "$(wc -l <"$RCR_LOG" | tr -d '[:space:]')"

# Clean issue skips /comments while updatedAt is unchanged, then re-fetches when updatedAt advances.
: >"$RCR_LOG"
PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=active RCR_HAS_QUESTION=0 RCR_UPDATED_AT="2026-12-08T01:00:00Z" \
	ROUTINE_COMMENT_SELF_LOGIN=maintainer bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/active" "$TEST_ROOT" >/dev/null
assert_eq "rcr first clean scan fetches comments once" "1" "$(grep -c 'issues/10/comments' "$RCR_LOG")"

PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=active RCR_HAS_QUESTION=0 RCR_UPDATED_AT="2026-12-08T01:00:00Z" \
	ROUTINE_COMMENT_SELF_LOGIN=maintainer bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/active" "$TEST_ROOT" >/dev/null
assert_eq "rcr unchanged updatedAt skips comments fetch" "1" "$(grep -c 'issues/10/comments' "$RCR_LOG")"

# Unanswered comment when updatedAt changes is emitted and NOT cached as clean.
q1=$(PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=active RCR_HAS_QUESTION=1 RCR_UPDATED_AT="2026-12-08T02:00:00Z" \
	ROUTINE_COMMENT_SELF_LOGIN=maintainer bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/active" "$TEST_ROOT")
assert_eq "rcr updatedAt advance refetches and emits unanswered comment" "10|501|user|" "$q1"
assert_eq "rcr updatedAt advance fetched comments" "2" "$(grep -c 'issues/10/comments' "$RCR_LOG")"

q2=$(PATH="${RCR_BIN}:${PATH}" RCR_LOG="$RCR_LOG" RCR_MODE=active RCR_HAS_QUESTION=1 RCR_UPDATED_AT="2026-12-08T02:00:00Z" \
	ROUTINE_COMMENT_SELF_LOGIN=maintainer bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan "owner/active" "$TEST_ROOT")
assert_eq "rcr unanswered issue is not suppressed on next scan" "10|501|user|" "$q2"
assert_eq "rcr unanswered issue still fetches comments until resolved" "3" "$(grep -c 'issues/10/comments' "$RCR_LOG")"

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
