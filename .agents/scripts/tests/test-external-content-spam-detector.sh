#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for external-content-spam-detector.sh (t2884, parent #20983 / Phase C).
#
# Two tiers:
#   1. Unit tests over the private scoring helpers (no network) — uses
#      `define_helper_under_test` to extract individual functions and
#      eval them in this shell. Validates: extract_external_hosts,
#      max_host_repetition, count_fileline_refs, is_non_collaborator,
#      compute_score with mocked author_association + pattern count.
#   2. Smoke test for the CLI dispatcher (no network) — verifies that
#      `help` and unknown commands behave correctly.
#
# Author-association lookups and `gh` issue-body fetches require network
# access and are exercised by the verification commands in the issue body
# (#20986), not by this harness.
#
# `set -e` is intentionally OMITTED — see PITFALL 1 in the test harness
# template for rationale (we capture rc explicitly after each call).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPT_UNDER_TEST="${SCRIPT_DIR}/../external-content-spam-detector.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

# Extract a function by name from the script under test and eval it here.
# This avoids running main() on source.
define_helper_under_test() {
	local func_name="$1"
	local src
	src=$(awk "/^${func_name}\\(\\) \\{/,/^\\}\$/ { print }" "$SCRIPT_UNDER_TEST")
	if [[ -z "$src" ]]; then
		printf 'ERROR: could not extract %s from %s\n' "$func_name" "$SCRIPT_UNDER_TEST" >&2
		return 1
	fi
	# shellcheck disable=SC1090
	eval "$src"
	return 0
}

# ============================================================
# Unit tests — pure functions
# ============================================================

test_A_extract_external_hosts_strips_github() {
	# Set up the EXCLUDE_HOSTS_RAW environment the helper depends on.
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"

	local body="See https://github.com/foo and https://api.github.com/bar
	plus https://example.com/baz and https://example.com/qux"

	local hosts
	hosts=$(_priv_extract_external_hosts "$body")
	local rc=$?

	# Should contain example.com twice, exclude github.com / api.github.com
	local example_count
	example_count=$(printf '%s\n' "$hosts" | grep -c '^example\.com$' || true)
	[[ "$example_count" =~ ^[0-9]+$ ]] || example_count=0
	local github_present
	github_present=$(printf '%s\n' "$hosts" | grep -c 'github\.com$' || true)
	[[ "$github_present" =~ ^[0-9]+$ ]] || github_present=0

	if [[ $rc -eq 0 && "$example_count" -eq 2 && "$github_present" -eq 0 ]]; then
		print_result "A: extract_external_hosts excludes github.com and dedups output candidates" 0
	else
		print_result "A: extract_external_hosts excludes github.com and dedups output candidates" 1 \
			"rc=$rc example_count=$example_count github_present=$github_present (wanted rc=0 example=2 github=0)"
	fi
	return 0
}

test_B_max_host_repetition_finds_top_host() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"

	local body="https://vendor.example/a https://vendor.example/b https://vendor.example/c https://other.test/x"
	local max
	max=$(_priv_max_host_repetition "$body")
	local rc=$?

	if [[ $rc -eq 0 && "$max" -eq 3 ]]; then
		print_result "B: max_host_repetition returns highest single-host count" 0
	else
		print_result "B: max_host_repetition returns highest single-host count" 1 \
			"rc=$rc max=$max (wanted rc=0 max=3)"
	fi
	return 0
}

test_C_max_host_repetition_zero_when_only_github() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"

	local body="https://github.com/foo https://api.github.com/bar"
	local max
	max=$(_priv_max_host_repetition "$body")

	if [[ "$max" -eq 0 ]]; then
		print_result "C: max_host_repetition returns 0 when all hosts are excluded" 0
	else
		print_result "C: max_host_repetition returns 0 when all hosts are excluded" 1 \
			"max=$max (wanted 0)"
	fi
	return 0
}

test_D_extract_external_hosts_handles_empty_exclusions() {
	EXCLUDE_HOSTS_RAW=""

	local body="https://github.com/foo https://example.com/bar"
	local hosts
	hosts=$(_priv_extract_external_hosts "$body")

	local github_present
	github_present=$(printf '%s\n' "$hosts" | grep -c '^github\.com$' || true)
	[[ "$github_present" =~ ^[0-9]+$ ]] || github_present=0
	local example_present
	example_present=$(printf '%s\n' "$hosts" | grep -c '^example\.com$' || true)
	[[ "$example_present" =~ ^[0-9]+$ ]] || example_present=0

	if [[ "$github_present" -eq 1 && "$example_present" -eq 1 ]]; then
		print_result "D: extract_external_hosts keeps hosts when exclusion list is empty" 0
	else
		print_result "D: extract_external_hosts keeps hosts when exclusion list is empty" 1 \
			"github_present=$github_present example_present=$example_present (wanted 1/1)"
	fi
	return 0
}

test_E_extract_external_hosts_lowercases_exclusions() {
	EXCLUDE_HOSTS_RAW="GitHub.COM"

	local body="https://github.com/foo https://api.github.com/bar https://example.com/baz"
	local hosts
	hosts=$(_priv_extract_external_hosts "$body")

	local github_present
	github_present=$(printf '%s\n' "$hosts" | grep -c 'github\.com$' || true)
	[[ "$github_present" =~ ^[0-9]+$ ]] || github_present=0
	local example_present
	example_present=$(printf '%s\n' "$hosts" | grep -c '^example\.com$' || true)
	[[ "$example_present" =~ ^[0-9]+$ ]] || example_present=0

	if [[ "$github_present" -eq 0 && "$example_present" -eq 1 ]]; then
		print_result "E: extract_external_hosts lowercases exclusion hosts" 0
	else
		print_result "E: extract_external_hosts lowercases exclusion hosts" 1 \
			"github_present=$github_present example_present=$example_present (wanted 0/1)"
	fi
	return 0
}

test_F_count_fileline_refs_counts_known_extensions() {
	local body="See foo.sh:42, bar/baz.py:100, qux.json:7. Also random text. Not a ref: 1.2.3"
	local count
	count=$(_priv_count_fileline_refs "$body")

	if [[ "$count" -eq 3 ]]; then
		print_result "F: count_fileline_refs counts file:line for known extensions only" 0
	else
		print_result "F: count_fileline_refs counts file:line for known extensions only" 1 \
			"count=$count (wanted 3)"
	fi
	return 0
}

test_G_count_fileline_refs_zero_for_no_refs() {
	local body="A plain narrative bug report with no file references at all."
	local count
	count=$(_priv_count_fileline_refs "$body")

	if [[ "$count" -eq 0 ]]; then
		print_result "G: count_fileline_refs returns 0 for narrative text" 0
	else
		print_result "G: count_fileline_refs returns 0 for narrative text" 1 \
			"count=$count (wanted 0)"
	fi
	return 0
}

test_H_is_non_collaborator_treats_owner_as_trusted() {
	# TRUSTED_ASSOCIATIONS must be in scope for the helper.
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")

	local result
	result=$(_priv_is_non_collaborator "OWNER")
	if [[ "$result" -eq 0 ]]; then
		print_result "H: is_non_collaborator returns 0 (trusted) for OWNER" 0
	else
		print_result "H: is_non_collaborator returns 0 (trusted) for OWNER" 1 \
			"result=$result (wanted 0)"
	fi
	return 0
}

test_I_is_non_collaborator_treats_none_as_untrusted() {
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")

	local result
	result=$(_priv_is_non_collaborator "NONE")
	if [[ "$result" -eq 1 ]]; then
		print_result "I: is_non_collaborator returns 1 (untrusted) for NONE" 0
	else
		print_result "I: is_non_collaborator returns 1 (untrusted) for NONE" 1 \
			"result=$result (wanted 1)"
	fi
	return 0
}

test_J_is_non_collaborator_treats_contributor_as_untrusted() {
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")

	# Per the brief: only OWNER/MEMBER/COLLABORATOR are trusted; CONTRIBUTOR
	# (drive-by external contributor) is untrusted for this rule.
	local result
	result=$(_priv_is_non_collaborator "CONTRIBUTOR")
	if [[ "$result" -eq 1 ]]; then
		print_result "J: is_non_collaborator returns 1 (untrusted) for CONTRIBUTOR" 0
	else
		print_result "J: is_non_collaborator returns 1 (untrusted) for CONTRIBUTOR" 1 \
			"result=$result (wanted 1)"
	fi
	return 0
}

# ============================================================
# CLI smoke tests — no network
# ============================================================

test_K_help_command_succeeds() {
	"$SCRIPT_UNDER_TEST" help >/dev/null 2>&1
	local rc=$?
	if [[ $rc -eq 0 ]]; then
		print_result "K: help command exits 0" 0
	else
		print_result "K: help command exits 0" 1 "rc=$rc (wanted 0)"
	fi
	return 0
}

test_L_help_lists_non_collaborator_weight_two() {
	local help_text
	help_text=$("$SCRIPT_UNDER_TEST" help 2>/dev/null)
	if grep -q '^  +2  non-collaborator author' <<<"$help_text"; then
		print_result "L: help text lists non-collaborator weight as +2" 0
	else
		print_result "L: help text lists non-collaborator weight as +2" 1 \
			"help text did not contain expected +2 scoring line"
	fi
	return 0
}

test_M_unknown_command_returns_error() {
	"$SCRIPT_UNDER_TEST" not-a-real-command >/dev/null 2>&1
	local rc=$?
	# Helper exit 3 = error.
	if [[ $rc -eq 3 ]]; then
		print_result "M: unknown command exits 3 (error)" 0
	else
		print_result "M: unknown command exits 3 (error)" 1 "rc=$rc (wanted 3)"
	fi
	return 0
}

test_N_check_without_args_returns_error() {
	"$SCRIPT_UNDER_TEST" check >/dev/null 2>&1
	local rc=$?
	if [[ $rc -eq 3 ]]; then
		print_result "N: check without args exits 3" 0
	else
		print_result "N: check without args exits 3" 1 "rc=$rc (wanted 3)"
	fi
	return 0
}

test_O_vendor_promo_signal_matches_vendor_pitches() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"
	local beatapi_body="### Problem
A user working with [BeatAPI models](https://beatapi.invalid/model) needs one helper.
### Third-party Tool Integration
I work on BeatAPI. Would you approve an opt-in helper?"
	local netapi_body="Would you be open to an opt-in provider calling https://netapi.invalid/api?
I run NetAPI, and I'm happy to send the PR."
	local s1 s2
	s1=$(_priv_vendor_promo_signal "$beatapi_body")
	s2=$(_priv_vendor_promo_signal "$netapi_body")
	if [[ "$s1" -eq 1 && "$s2" -eq 1 ]]; then
		print_result "O: vendor_promo_signal matches vendor-affiliated integration pitches" 0
	else
		print_result "O: vendor_promo_signal matches vendor-affiliated integration pitches" 1 \
			"beatapi=${s1} netapi=${s2} (wanted 1/1)"
	fi
	return 0
}

test_P_vendor_promo_signal_ignores_legitimate_reports_and_code_blocks() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"
	local normal_bug="I run aidevops on macOS and hit a helper error when reading https://docs.example.com/guide."
	local ordinary_tool="I run Firefox and the browser helper fails opening https://mozilla.org."
	local punct_excluded="I maintain aidevops. The helper fails when reading https://docs.example.com/guide."
	local quoted_pitch=$'Regression notes:\n```\nI work on BeatAPI and want a helper for https://beatapi.invalid/model\n```\n'
	local no_url="I work on an internal helper script and found a shellcheck issue."
	local s1 s2 s3 s4 s5
	s1=$(_priv_vendor_promo_signal "$normal_bug")
	s2=$(_priv_vendor_promo_signal "$ordinary_tool")
	s3=$(_priv_vendor_promo_signal "$punct_excluded")
	s4=$(_priv_vendor_promo_signal "$quoted_pitch")
	s5=$(_priv_vendor_promo_signal "$no_url")
	if [[ "$s1" -eq 0 && "$s2" -eq 0 && "$s3" -eq 0 && "$s4" -eq 0 && "$s5" -eq 0 ]]; then
		print_result "P: vendor_promo_signal ignores normal bug reports, ordinary tool use, punctuation exclusions, no-URL prose, and fenced code blocks" 0
	else
		print_result "P: vendor_promo_signal ignores normal bug reports, ordinary tool use, punctuation exclusions, no-URL prose, and fenced code blocks" 1 \
			"normal=${s1} tool=${s2} punct=${s3} quoted=${s4} no_url=${s5} (wanted 0/0/0/0/0)"
	fi
	return 0
}

test_Q_extract_brand_token_handles_subdomains_and_skips_generic_hosts() {
	local b1 b2 b3
	b1=$(_priv_extract_brand_token "api.vpndetection.invalid")
	b2=$(_priv_extract_brand_token "beatapi.invalid")
	b3=$(_priv_extract_brand_token "vercel.com")
	if [[ "$b1" == "vpndetection" && "$b2" == "beatapi" && -z "$b3" ]]; then
		print_result "Q: extract_brand_token extracts vendor brands and skips generic platforms" 0
	else
		print_result "Q: extract_brand_token extracts vendor brands and skips generic platforms" 1 \
			"b1='${b1}' b2='${b2}' b3='${b3}'"
	fi
	return 0
}

test_R_compute_score_flags_vendor_pitch_and_cross_repo_campaign() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")
	SPAM_THRESHOLD=5
	AMBIGUOUS_THRESHOLD=3
	DOMAIN_REPEAT_MIN=3
	FILELINE_MIN=3
	CAMPAIGN_MIN=5
	WEIGHT_NON_COLLAB=2
	WEIGHT_DOMAIN_REPEAT=2
	WEIGHT_PATTERN_MATCH=1
	WEIGHT_FILELINE_REFS=1
	WEIGHT_REDIRECT_LINK=3
	WEIGHT_VENDOR_PROMO=2
	WEIGHT_PROMO_CAMPAIGN=2
	_priv_count_pattern_matches() { echo 0; }
	_priv_redirect_link_signal() { echo 0; }

	local pitch_body="A user working with [BeatAPI](https://beatapi.invalid/model) wants an opt-in helper. I work on BeatAPI."
	gh() {
		printf '%s\n' "${MOCK_CAMPAIGN_META:-0|0}"
		return 0
	}
	local single_res same_repo_res campaign_res
	MOCK_CAMPAIGN_META="1|1" single_res=$(_priv_compute_score "$pitch_body" "issue" 43970 "marcusquinn/aidevops" "NONE" "vendoruser")
	MOCK_CAMPAIGN_META="12|1" same_repo_res=$(_priv_compute_score "$pitch_body" "issue" 43970 "marcusquinn/aidevops" "NONE" "vendoruser")
	MOCK_CAMPAIGN_META="168|10" campaign_res=$(_priv_compute_score "$pitch_body" "issue" 43970 "marcusquinn/aidevops" "NONE" "vendoruser")
	unset -f gh
	if [[ "$single_res" == "4|ambiguous|"* && "$same_repo_res" == "4|ambiguous|"* && "$campaign_res" == "6|spam-likely|"* ]]; then
		print_result "R: compute_score scores single/single-repo pitch ambiguous (4) and cross-repo campaign spam-likely (6)" 0
	else
		print_result "R: compute_score scores single/single-repo pitch ambiguous (4) and cross-repo campaign spam-likely (6)" 1 \
			"single='${single_res}' same_repo='${same_repo_res}' campaign='${campaign_res}'"
	fi
	return 0
}

test_S_signed_contributor_issue_ignores_signature_footer() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")
	SPAM_THRESHOLD=5
	AMBIGUOUS_THRESHOLD=3
	DOMAIN_REPEAT_MIN=3
	FILELINE_MIN=3
	CAMPAIGN_MIN=5
	WEIGHT_NON_COLLAB=2
	WEIGHT_DOMAIN_REPEAT=2
	WEIGHT_PATTERN_MATCH=1
	WEIGHT_FILELINE_REFS=1
	WEIGHT_REDIRECT_LINK=3
	WEIGHT_VENDOR_PROMO=2
	WEIGHT_PROMO_CAMPAIGN=2
	_priv_count_pattern_matches() { echo 0; }
	_priv_redirect_link_signal() { echo 0; }

	local signed_body
	signed_body=$(printf 'Bug report in setup script.\n\n<!-- aidevops:origin:interactive -->\n<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) v3.39.484 plugin for [OpenCode](https://opencode.ai) v2.2.5\n')
	gh() {
		printf '25|5\n'
		return 0
	}
	local res
	res=$(_priv_compute_score "$signed_body" "issue" 43965 "marcusquinn/aidevops" "CONTRIBUTOR" "superdav42")
	unset -f gh
	if [[ "$res" == "2|clean|assoc=CONTRIBUTOR|"* && "$res" == *"|vendor_promo=0|campaign=0" ]]; then
		print_result "S: signed contributor issue ignores trailing aidevops signature footer link" 0
	else
		print_result "S: signed contributor issue ignores trailing aidevops signature footer link" 1 "res='${res}'"
	fi
	return 0
}

test_T_prepended_signature_marker_cannot_bypass_scanners() {
	EXCLUDE_HOSTS_RAW="github.com,githubusercontent.com"
	TRUSTED_ASSOCIATIONS=("OWNER" "MEMBER" "COLLABORATOR")
	SPAM_THRESHOLD=5
	AMBIGUOUS_THRESHOLD=3
	DOMAIN_REPEAT_MIN=3
	FILELINE_MIN=3
	CAMPAIGN_MIN=5
	WEIGHT_NON_COLLAB=2
	WEIGHT_DOMAIN_REPEAT=2
	WEIGHT_PATTERN_MATCH=1
	WEIGHT_FILELINE_REFS=1
	WEIGHT_REDIRECT_LINK=3
	WEIGHT_VENDOR_PROMO=2
	WEIGHT_PROMO_CAMPAIGN=2
	_priv_count_pattern_matches() { echo 0; }
	_priv_redirect_link_signal() {
		if grep -q 'bit\.ly' <<<"$1"; then
			echo 1
		else
			echo 0
		fi
	}
	gh() {
		printf '0|0\n'
		return 0
	}

	local bypass_redirect bypass_vendor res_redirect res_vendor
	bypass_redirect=$(printf '<!-- aidevops:sig -->\nPlease visit https://bit.ly/promo\n')
	bypass_vendor=$(printf '<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh)\nI work on BeatAPI and want an opt-in helper for https://beatapi.invalid/model\n')
	res_redirect=$(_priv_compute_score "$bypass_redirect" "issue" 99991 "marcusquinn/aidevops" "NONE" "attacker")
	res_vendor=$(_priv_compute_score "$bypass_vendor" "issue" 99992 "marcusquinn/aidevops" "NONE" "attacker")
	unset -f gh
	if [[ "$res_redirect" == "5|spam-likely|"* && "$res_redirect" == *"|redirect=1|"* &&
		"$res_vendor" == "4|ambiguous|"* && "$res_vendor" == *"|vendor_promo=1|"* ]]; then
		print_result "T: prepended signature marker cannot bypass redirect or vendor-promo scanners" 0
	else
		print_result "T: prepended signature marker cannot bypass redirect or vendor-promo scanners" 1 \
			"redirect='${res_redirect}' vendor='${res_vendor}'"
	fi
	return 0
}

# ============================================================
# Main
# ============================================================

main() {
	if [[ ! -f "$SCRIPT_UNDER_TEST" ]]; then
		printf 'ERROR: script under test not found at %s\n' "$SCRIPT_UNDER_TEST" >&2
		exit 1
	fi

	# Define helpers under test (extracted from the script — no main() side
	# effects because we never source the full file).
	define_helper_under_test "_priv_extract_external_hosts" || exit 1
	define_helper_under_test "_priv_max_host_repetition" || exit 1
	define_helper_under_test "_priv_count_fileline_refs" || exit 1
	define_helper_under_test "_priv_is_non_collaborator" || exit 1
	define_helper_under_test "_priv_strip_signature_footer" || exit 1
	define_helper_under_test "_priv_strip_fenced_code_blocks" || exit 1
	define_helper_under_test "_priv_top_external_host" || exit 1
	define_helper_under_test "_priv_extract_brand_token" || exit 1
	define_helper_under_test "_priv_vendor_promo_signal" || exit 1
	define_helper_under_test "_priv_author_promo_campaign_signal" || exit 1
	define_helper_under_test "_priv_compute_score" || exit 1

	test_A_extract_external_hosts_strips_github
	test_B_max_host_repetition_finds_top_host
	test_C_max_host_repetition_zero_when_only_github
	test_D_extract_external_hosts_handles_empty_exclusions
	test_E_extract_external_hosts_lowercases_exclusions
	test_F_count_fileline_refs_counts_known_extensions
	test_G_count_fileline_refs_zero_for_no_refs
	test_H_is_non_collaborator_treats_owner_as_trusted
	test_I_is_non_collaborator_treats_none_as_untrusted
	test_J_is_non_collaborator_treats_contributor_as_untrusted
	test_K_help_command_succeeds
	test_L_help_lists_non_collaborator_weight_two
	test_M_unknown_command_returns_error
	test_N_check_without_args_returns_error
	test_O_vendor_promo_signal_matches_vendor_pitches
	test_P_vendor_promo_signal_ignores_legitimate_reports_and_code_blocks
	test_Q_extract_brand_token_handles_subdomains_and_skips_generic_hosts
	test_R_compute_score_flags_vendor_pitch_and_cross_repo_campaign
	test_S_signed_contributor_issue_ignores_signature_footer
	test_T_prepended_signature_marker_cannot_bypass_scanners

	printf '\n=== %d test(s), %d failure(s) ===\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
}

main "$@"
