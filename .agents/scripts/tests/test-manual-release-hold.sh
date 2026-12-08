#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Manual release hold: other PRs refused, release PR exempt, expiry fails open.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
STORE=$(mktemp -d)
trap 'rm -rf "$STORE"' EXIT

# shellcheck source=../manual-release-hold-helper.sh
source "${SCRIPT_DIR}/manual-release-hold-helper.sh"

FAKE_NOW=1000000
_mrh_now() {
	printf '%s\n' "$FAKE_NOW"
	return 0
}

# In-memory fake of the GitHub endpoints the helper uses.
_mrh_api() {
	local path="$1"
	shift
	if [[ "$path" == "-X" ]]; then
		path="$2"
		shift 2
	fi
	printf '%s\n' "$path" >>"$STORE/api-calls.log"
	local input="" ref="" key=""
	[[ " $* " != *" --input - "* ]] || input=$(cat)
	case "$path" in
	repos/*/git/matching-refs/heads/*)
		ref="${path##*/git/matching-refs/heads/}"
		key="${ref//\//__}"
		if [[ -f "$STORE/ref-$key" ]]; then
			jq -cn --arg r "refs/heads/${ref}" '[{ref:$r}]'
		elif [[ -f "$STORE/ref-prefix-$key" ]]; then
			jq -cn --arg r "refs/heads/${ref}-extra" '[{ref:$r}]'
		else
			printf '[]\n'
		fi
		;;
	repos/*/contents/*)
		ref="${path##*ref=refs/heads/}"
		ref="${ref//\//__}"
		[[ -f "$STORE/ref-$ref" ]] || {
			echo "gh: Not Found (HTTP 404)" >&2
			return 1
		}
		base64 -w0 <"$STORE/ref-$ref" 2>/dev/null || base64 <"$STORE/ref-$ref" | tr -d '\n'
		;;
	repos/*/git/blobs) printf '%s' "$input" >"$STORE/blob" && printf 'a%.0s' {1..40} ;;
	repos/*/git/trees) printf 'b%.0s' {1..40} ;;
	repos/*/git/commits) printf 'c%.0s' {1..40} ;;
	repos/*/git/refs)
		ref=$(jq -r '.ref | sub("refs/heads/"; "") | gsub("/"; "__")' <<<"$input")
		[[ ! -f "$STORE/ref-$ref" ]] || return 1
		jq -r .content "$STORE/blob" >"$STORE/ref-$ref"
		;;
	repos/*/git/refs/heads/*)
		ref="${path##*/git/refs/heads/}"
		ref="${ref//\//__}"
		if [[ " $* " == *" DELETE "* ]]; then
			rm -f "$STORE/ref-$ref"
		else
			jq -r .content "$STORE/blob" >"$STORE/ref-$ref"
		fi
		;;
	search/issues) : ;;
	*) return 1 ;;
	esac
	return 0
}

FAILED=0
expect() {
	local name="$1"
	local want="$2"
	local got="$3"
	if [[ "$want" == "$got" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (want %s got %s)\n' "$name" "$want" "$got"
		FAILED=$((FAILED + 1))
	fi
	return 0
}

: >"$STORE/api-calls.log"
rc=0
manual_release_hold_check own/repo 5 2>/dev/null || rc=$?
expect "no hold allows merge" 0 "$rc"
rc=0
grep -q '^repos/own/repo/git/matching-refs/heads/aidevops/manual-release-hold$' "$STORE/api-calls.log" || rc=1
expect "absent hold probes matching-refs" 0 "$rc"
rc=0
grep -q 'repos/own/repo/contents/' "$STORE/api-calls.log" && rc=1 || true
expect "absent hold never probes contents/404" 0 "$rc"

: >"$STORE/api-calls.log"
touch "$STORE/ref-prefix-aidevops__manual-release-hold"
rc=0
manual_release_hold_check own/repo 5 2>/dev/null || rc=$?
expect "prefix-only matching ref treated as absent" 0 "$rc"
rc=0
grep -q 'repos/own/repo/contents/' "$STORE/api-calls.log" && rc=1 || true
expect "prefix-only matching ref never probes contents/" 0 "$rc"
rm -f "$STORE/ref-prefix-aidevops__manual-release-hold"

AIDEVOPS_OPENCODE_SESSION_ID=ses_owner _mrh_cmd_hold own/repo --pr 10 --version v1.2.3 >/dev/null
rc=0
manual_release_hold_check own/repo 11 2>"$STORE/err" || rc=$?
expect "other PR refused" 1 "$rc"
rc=0
grep -q "ses_owner" "$STORE/err" || rc=1
expect "hold owner named" 0 "$rc"
rc=0
manual_release_hold_check own/repo 10 2>/dev/null || rc=$?
expect "release PR exempt" 0 "$rc"
rc=0
_mrh_cmd_hold own/repo --pr 12 >/dev/null 2>&1 || rc=$?
expect "second hold refused" 1 "$rc"

FAKE_NOW=$((FAKE_NOW + 61 * 60))
rc=0
manual_release_hold_check own/repo 11 2>/dev/null || rc=$?
expect "expired hold ignored" 0 "$rc"

FAKE_NOW=1000000
_mrh_cmd_hold own/repo --pr 10 --ttl-minutes 60 >/dev/null 2>"$STORE/err"
rc=0
grep -q 'concurrent updates may overwrite' "$STORE/err" || rc=1
expect "renewal warns about advisory updates" 0 "$rc"
_mrh_cmd_unhold own/repo >/dev/null
rc=0
manual_release_hold_check own/repo 11 2>/dev/null || rc=$?
expect "released hold allows merge" 0 "$rc"

for version in 1.2.3 v1.2.3 v1.2.3-rc.1 1.2.3+build.7 v1.2.3-rc.1+build.7; do
	rc=0
	_mrh_cmd_hold own/repo --pr 10 --version "$version" >/dev/null 2>"$STORE/err" || rc=$?
	expect "accept version $version" 0 "$rc"
	_mrh_cmd_unhold own/repo >/dev/null
done
rc=0
_mrh_duplicate_prs own/repo v1.2.3 10 >"$STORE/out" 2>"$STORE/err" || rc=$?
expect "successful duplicate search returns success" 0 "$rc"
expect "successful duplicate search emits no warning" 0 "$(wc -c <"$STORE/err" | tr -d ' ')"

_mrh_api() {
	echo "boom" >&2
	return 1
}
for version in 'v1.2.3 is:closed' '1.2.3+' '1.2.3-rc..1' 'latest'; do
	rc=0
	_mrh_cmd_hold own/repo --pr 10 --version "$version" >/dev/null 2>"$STORE/err" || rc=$?
	expect "reject version $version" 1 "$rc"
	rc=0
	grep -q 'Invalid release version' "$STORE/err" || rc=1
	expect "invalid version rejected before API read" 0 "$rc"
done
rc=0
_mrh_duplicate_prs own/repo v1.2.3 10 >"$STORE/out" 2>"$STORE/err" || rc=$?
expect "duplicate search API error fails open" 0 "$rc"
expect "failed duplicate search has no results" 0 "$(wc -c <"$STORE/out" | tr -d ' ')"
rc=0
grep -q 'WARNING: duplicate release PR search failed' "$STORE/err" || rc=1
expect "duplicate search API error warns" 0 "$rc"
rc=0
manual_release_hold_check own/repo 11 2>/dev/null || rc=$?
expect "API error fails open" 0 "$rc"

_mrh_api() {
	echo "gh: Git Repository is empty. (HTTP 409)" >&2
	return 1
}
rc=0
manual_release_hold_check own/repo 11 2>"$STORE/err" || rc=$?
expect "empty repository HTTP 409 allows merge cleanly" 0 "$rc"
expect "empty repository HTTP 409 emits no warning" 0 "$(wc -c <"$STORE/err" | tr -d ' ')"

[[ "$FAILED" -eq 0 ]]
