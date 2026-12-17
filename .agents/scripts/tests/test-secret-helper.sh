#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER="${SCRIPT_DIR}/../secret-helper.sh"
# Reuse production stat portability rather than capturing GNU stat -f noise.
source "${SCRIPT_DIR}/../portable-stat.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

TEST_DIR=""
ORIG_PATH="$PATH"

print_result() {
	local test_name="$1"
	local result="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$result" -eq 0 ]]; then
		echo -e "${TEST_GREEN}PASS${TEST_RESET} $test_name"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo -e "${TEST_RED}FAIL${TEST_RESET} $test_name"
		if [[ -n "$message" ]]; then
			echo "       $message"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi

	return 0
}

setup() {
	TEST_DIR=$(mktemp -d)
	mkdir -p "$TEST_DIR/bin"

	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "${1:-}" >>"${AIDEVOPS_TEST_DIR}/gopass_calls"
cmd="${1:-}"
shift || true

case "$cmd" in
	ls)
		if [[ "${1:-}" == "--flat" ]]; then
			if [[ "${AIDEVOPS_TEST_EMPTY_NAMESPACE:-}" == "true" ]]; then
				# Fully migrated store: the aidevops/ folder no longer exists,
				# so a prefix listing fails while the store itself still lists
				# unrelated entries. Resolution must treat that as "gopass owns
				# nothing" and fall through to credentials.sh.
				if [[ -n "${2:-}" ]]; then
					printf '%s\n' 'Error: Entry "aidevops" not found' >&2
					exit 1
				fi
				printf '%s\n' 'misc/UNRELATED_KEY'
				exit 0
			fi
			printf '%s\n' 'aidevops/ZETA_KEY' 'aidevops/ALPHA_KEY' 'aidevops/ALPHA_KEY'
			if [[ "${AIDEVOPS_TEST_STORED:-}" == "true" && -f "${AIDEVOPS_TEST_DIR}/stored_path" ]]; then
				cat "${AIDEVOPS_TEST_DIR}/stored_path"
				printf '\n'
			fi
			if [[ -n "${AIDEVOPS_TEST_SECRET:-}" ]]; then
				printf '%s\n' 'aidevops/REDACTION_KEY'
			fi
			if [[ "${AIDEVOPS_TEST_MULTILINE:-}" == "true" ]]; then
				printf '%s\n' 'aidevops/MULTILINE_KEY'
			fi
		fi
		exit 0
		;;
	show)
		if [[ "${AIDEVOPS_TEST_LOCKED:-}" == "true" ]]; then
			sleep 20
			exit 1
		fi
		mode="${1:-}"
		if [[ "$mode" == "-o" || "$mode" == "-n" ]]; then
			shift
		fi
		if [[ "${AIDEVOPS_TEST_STORED:-}" == "true" && -f "${AIDEVOPS_TEST_DIR}/stored_path" &&
			"${1:-}" == "$(<"${AIDEVOPS_TEST_DIR}/stored_path")" ]]; then
			cat "${AIDEVOPS_TEST_DIR}/stored_value"
			exit 0
		fi
		case "${1:-}" in
			aidevops/REDACTION_KEY) printf '%s' "${AIDEVOPS_TEST_SECRET:-}" ;;
			aidevops/MULTILINE_KEY)
				if [[ "$mode" == "-n" ]]; then
					printf 'header-line\nbody-line\n\n'
				else
					printf 'header-line'
				fi
				;;
			*) exit 1 ;;
		esac
		exit 0
		;;
	insert)
		if [[ "${1:-}" == "--force" ]]; then
			shift
		fi
		path="${1:-}"
		printf '%s' "$path" >"${AIDEVOPS_TEST_DIR}/stored_path"
		cat >"${AIDEVOPS_TEST_DIR}/stored_value"
		exit 0
		;;
	*)
		exit 1
		;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"

	export AIDEVOPS_TEST_DIR="$TEST_DIR"
	export PATH="$TEST_DIR/bin:$ORIG_PATH"

	return 0
}

test_list_resolves_tenants_without_reading_values() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir/tenants/first" "$config_dir/tenants/second"
	cat >"$config_dir/credentials.sh" <<'EOF'
export AIDEVOPS_ACTIVE_TENANT="first"
source "$HOME/.config/aidevops/tenants/$AIDEVOPS_ACTIVE_TENANT/credentials.sh"
touch "$AIDEVOPS_TEST_DIR/loader-sourced"
EOF
	cat >"$config_dir/tenants/first/credentials.sh" <<'EOF'
export TEST_SECRET="tenant-placeholder-value"
export SHARED_KEY="first-placeholder-value"
export INVALID-NAME="invalid-placeholder-value"
export NOT_AN_ASSIGNMENT
touch "$AIDEVOPS_TEST_DIR/tenant-sourced"
EOF
	printf '%s\n' 'export SHARED_KEY="second-placeholder-value"' >"$config_dir/tenants/second/credentials.sh"
	printf '%s' 'export SECOND_KEY="second-placeholder-value"' >>"$config_dir/tenants/second/credentials.sh"
	chmod 600 "$config_dir/credentials.sh" "$config_dir/tenants/first/credentials.sh" "$config_dir/tenants/second/credentials.sh"
	local output="" check_output="" exit_code=0
	# A locked store makes any accidental decrypt slow/failing, but metadata is available.
	output=$(AIDEVOPS_TEST_LOCKED=true HOME="$TEST_DIR/home" bash "$HELPER" list 2>&1) || exit_code=$?
	check_output=$(HOME="$TEST_DIR/home" bash "$HELPER" check TEST_SECRET 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 && -z "$check_output" &&
		"$output" == *$'  SECOND_KEY\n  SHARED_KEY\n  TEST_SECRET'* &&
		"$output" == *"ALPHA_KEY"* && "$output" == *"ZETA_KEY"* &&
		"$output" != *"placeholder-value"* && "$output" != *"$TEST_DIR"* &&
		"$output" != *"AIDEVOPS_ACTIVE_TENANT"* && "$output" != *"INVALID-NAME"* &&
		"$output" != *"NOT_AN_ASSIGNMENT"* && ! -e "$TEST_DIR/loader-sourced" && ! -e "$TEST_DIR/tenant-sourced" ]] &&
		! grep -q '^show$' "$TEST_DIR/gopass_calls"; then
		print_result "list resolves tenant names without sourcing, decrypting, or exposing values" 0
	else
		print_result "list resolves tenant names without sourcing, decrypting, or exposing values" 1 "Names-only listing or silent check assertion failed"
	fi
	return 0
}

# After every secret is migrated out of gopass, `gopass ls --flat aidevops/`
# fails with a not-found error while the store itself still lists. That must
# mean "gopass owns nothing", not "store unreadable", or resolution and
# injection break for the plaintext store that now holds the values.
test_empty_gopass_namespace_uses_plaintext() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir"
	printf '%s\n' 'export MIGRATED_KEY="migrated-placeholder-value"' >"$config_dir/credentials.sh"
	chmod 600 "$config_dir/credentials.sh"
	local check_rc=0 run_rc=0 injected=""
	AIDEVOPS_TEST_EMPTY_NAMESPACE=true HOME="$TEST_DIR/home" bash "$HELPER" check MIGRATED_KEY || check_rc=$?
	# Compare the exact value inside the child, printing only a marker: a
	# nonempty-only assertion would also accept a wrong or truncated value.
	injected=$(AIDEVOPS_TEST_EMPTY_NAMESPACE=true HOME="$TEST_DIR/home" bash "$HELPER" MIGRATED_KEY -- \
		sh -c 'test "${MIGRATED_KEY:-}" = "migrated-placeholder-value" && echo injected-value-matches' 2>&1) || run_rc=$?
	if [[ "$check_rc" -eq 0 && "$run_rc" -eq 0 &&
		"$injected" == *"injected-value-matches"* &&
		"$injected" != *"Unable to list gopass secrets"* &&
		"$injected" != *"migrated-placeholder-value"* ]]; then
		print_result "emptied gopass namespace resolves from the plaintext store" 0
	else
		print_result "emptied gopass namespace resolves from the plaintext store" 1 \
			"check_rc=$check_rc run_rc=$run_rc output=$injected"
	fi
	return 0
}

test_list_preserves_direct_credentials() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir"
	printf '%s\n' 'export DIRECT_KEY="direct-placeholder-value"' 'export lower_key="lower-placeholder-value"' >"$config_dir/credentials.sh"
	chmod 600 "$config_dir/credentials.sh"
	local output=""
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" list)
	if [[ "$output" == *"  DIRECT_KEY"* && "$output" == *"  lower_key"* &&
		"$output" == *"ALPHA_KEY"* && "$output" != *"placeholder-value"* ]]; then
		print_result "list preserves direct-file and gopass names" 0
	else
		print_result "list preserves direct-file and gopass names" 1 "Names-only listing assertion failed"
	fi
	return 0
}

test_list_rejects_unsafe_tenant_files() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir/tenants/first"
	printf '%s\n' 'export AIDEVOPS_ACTIVE_TENANT="first"' >"$config_dir/credentials.sh"
	printf '%s\n' 'export TEST_SECRET="unsafe-placeholder-value"' >"$config_dir/tenant-target"
	chmod 600 "$config_dir/credentials.sh" "$config_dir/tenant-target"
	ln -s "$config_dir/tenant-target" "$config_dir/tenants/first/credentials.sh"
	local output="" exit_code=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" list 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 && "$output" == *"regular non-symlink file"* &&
		"$output" != *"TEST_SECRET"* && "$output" != *"$TEST_DIR"* && "$output" != *"placeholder-value"* ]]; then
		print_result "list rejects symlink tenant credentials without leaking paths or values" 0
	else
		print_result "list rejects symlink tenant credentials without leaking paths or values" 1 "Expected sanitized failure"
	fi
	rm "$config_dir/tenants/first/credentials.sh"
	cp "$config_dir/tenant-target" "$config_dir/tenants/first/credentials.sh"
	chmod 644 "$config_dir/tenants/first/credentials.sh"
	exit_code=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" list 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 && "$output" == *"owner-only"* &&
		"$output" != *"TEST_SECRET"* && "$output" != *"$TEST_DIR"* && "$output" != *"placeholder-value"* ]]; then
		print_result "list rejects non-owner-only tenant credentials" 0
	else
		print_result "list rejects non-owner-only tenant credentials" 1 "Expected sanitized failure"
	fi
	# Root can read mode-000 files; exercise the denial only when it is effective.
	chmod 000 "$config_dir/tenants/first/credentials.sh"
	if [[ ! -r "$config_dir/tenants/first/credentials.sh" ]]; then
		exit_code=0
		output=$(HOME="$TEST_DIR/home" bash "$HELPER" list 2>&1) || exit_code=$?
		if [[ "$exit_code" -ne 0 && "$output" == *"Unable to read credentials listing source"* &&
			"$output" != *"TEST_SECRET"* && "$output" != *"$TEST_DIR"* && "$output" != *"placeholder-value"* ]]; then
			print_result "list sanitizes unreadable tenant credential errors" 0
		else
			print_result "list sanitizes unreadable tenant credential errors" 1 "Expected sanitized read failure"
		fi
	fi
	return 0
}

test_check_unreadable_plaintext_is_not_absence() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir"
	printf '%s\n' 'export OTHER_KEY="placeholder-value"' >"$config_dir/credentials.sh"
	chmod 000 "$config_dir/credentials.sh"
	# Root can read mode-000 files; assert only when the denial is effective.
	if [[ -r "$config_dir/credentials.sh" ]]; then
		chmod 600 "$config_dir/credentials.sh"
		return 0
	fi
	local rc=0
	HOME="$TEST_DIR/home" bash "$HELPER" check UNREADABLE_KEY >/dev/null 2>&1 || rc=$?
	local get_rc=0 alias_rc=0 check_rc=0 alias_value="" direct_value=""
	HOME="$TEST_DIR/home" bash "$HELPER" get UNREADABLE_KEY >/dev/null 2>&1 || get_rc=$?
	# The target lives in gopass; unrelated unreadable plaintext must not mask it.
	printf '%s' 'alias-target-placeholder' | AIDEVOPS_TEST_STORED=true HOME="$TEST_DIR/home" \
		bash "$HELPER" set ALIAS_TARGET >/dev/null
	HOME="$TEST_DIR/home" bash "$HELPER" record ALIAS_TARGET --provider example >/dev/null
	HOME="$TEST_DIR/home" bash "$HELPER" alias ALIAS_TARGET DECLARED_ALIAS >/dev/null
	alias_value=$(AIDEVOPS_TEST_STORED=true HOME="$TEST_DIR/home" bash "$HELPER" get DECLARED_ALIAS 2>/dev/null) || alias_rc=$?
	AIDEVOPS_TEST_STORED=true HOME="$TEST_DIR/home" bash "$HELPER" check DECLARED_ALIAS || check_rc=$?
	chmod 600 "$config_dir/credentials.sh"
	printf '%s\n' 'export DECLARED_ALIAS="direct-placeholder"' >"$config_dir/credentials.sh"
	direct_value=$(AIDEVOPS_TEST_STORED=true HOME="$TEST_DIR/home" bash "$HELPER" get DECLARED_ALIAS)
	if [[ "$get_rc" -eq 1 && "$alias_rc" -eq 0 && "$check_rc" -eq 0 &&
		"$alias_value" == "alias-target-placeholder" && "$direct_value" == "direct-placeholder" ]]; then
		print_result "get resolves aliases despite unreadable plaintext and preserves direct precedence" 0
	else
		print_result "get resolves aliases despite unreadable plaintext and preserves direct precedence" 1 \
			"get=$get_rc alias=$alias_rc check=$check_rc (value assertions withheld)"
	fi
	if [[ "$rc" -eq 3 ]]; then
		print_result "check reports unreadable plaintext credentials as read failure, not absence" 0
	else
		print_result "check reports unreadable plaintext credentials as read failure, not absence" 1 "Expected exit 3, got $rc"
	fi
	return 0
}

test_inventory_is_names_only_deterministic_json() {
	setup
	trap 'teardown' RETURN
	local inventory_tmp="$TEST_DIR/inventory-tmp"
	mkdir -p "$inventory_tmp"
	local output=""
	output=$(TMPDIR="$inventory_tmp" HOME="$TEST_DIR/home" bash "$HELPER" inventory)

	if [[ "$output" == '{"version":1,"backends":{"gopass":"available","credentials":"missing"},"secrets":[{"name":"ALPHA_KEY","status":"configured"},{"name":"ZETA_KEY","status":"configured"}]}' &&
		"$output" != *"actual-secret-value"* ]] && rmdir "$inventory_tmp"; then
		print_result "inventory emits deterministic names-only JSON" 0
	else
		print_result "inventory emits deterministic names-only JSON" 1 "Output or temporary-file cleanup mismatch: $output"
	fi
	return 0
}

test_inventory_skips_nested_gopass_names() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
	ls) printf '%s\n' 'aidevops/GOOD_NAME' 'aidevops/tool-state/abc' 'aidevops/other/private';;
	*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local output="" exit_code=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" inventory 2>"$TEST_DIR/inventory-stderr") || exit_code=$?
	local diagnostic=""
	diagnostic=$(<"$TEST_DIR/inventory-stderr")
	if [[ "$exit_code" -eq 0 && "$output" == '{"version":1,"backends":{"gopass":"available","credentials":"missing"},"secrets":[{"name":"GOOD_NAME","status":"configured"}]}' &&
		"$diagnostic" == 'Skipped 2 nested gopass inventory entries' ]]; then
		print_result "inventory skips nested gopass entries without leaking names" 0
	else
		print_result "inventory skips nested gopass entries without leaking names" 1 "Unexpected inventory output or diagnostic"
	fi
	return 0
}

test_inventory_rejects_malformed_gopass_name() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >>"${AIDEVOPS_TEST_DIR}/gopass_calls"
case "${1:-}" in
	ls) printf '%s\n' 'aidevops/bad-name'; exit 0 ;;
	show) printf '%s' 'actual-secret-value'; exit 0 ;;
	*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local inventory_tmp="$TEST_DIR/inventory-tmp"
	mkdir -p "$inventory_tmp"
	local output_file="$TEST_DIR/inventory-error.log"
	local exit_code=0
	TMPDIR="$inventory_tmp" HOME="$TEST_DIR/home" bash "$HELPER" inventory >"$output_file" 2>&1 || exit_code=$?
	local output=""
	output=$(<"$output_file")
	if [[ "$exit_code" -ne 0 && "$output" == *"Invalid secret inventory name"* &&
		"$output" != *"unbound variable"* && "$output" != *"actual-secret-value"* ]] &&
		! grep -q '^show$' "$TEST_DIR/gopass_calls" && rmdir "$inventory_tmp"; then
		print_result "inventory rejects malformed gopass names" 0
	else
		print_result "inventory rejects malformed gopass names" 1 \
			"Expected deterministic validation failure without value reads, secondary nounset errors, or leaked temporary files"
	fi
	return 0
}

test_inventory_cleans_up_after_gopass_listing_failure() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "ls" ]]; then exit 23; fi
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local inventory_tmp="$TEST_DIR/inventory-tmp"
	mkdir -p "$inventory_tmp"
	local output=""
	output=$(TMPDIR="$inventory_tmp" HOME="$TEST_DIR/home" bash "$HELPER" inventory)
	if [[ "$output" == '{"version":1,"backends":{"gopass":"error","credentials":"missing"},"secrets":[]}' ]] &&
		rmdir "$inventory_tmp"; then
		print_result "inventory cleans temporary files after gopass listing failure" 0
	else
		print_result "inventory cleans temporary files after gopass listing failure" 1 \
			"Output or temporary-file cleanup mismatch: $output"
	fi
	return 0
}

test_inventory_requires_owner_only_credentials() {
	setup
	trap 'teardown' RETURN
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	printf '%s\n' 'export FALLBACK_KEY="never-read-this-value"' >"$TEST_DIR/home/.config/aidevops/credentials.sh"
	chmod 644 "$TEST_DIR/home/.config/aidevops/credentials.sh"
	local exit_code=0
	HOME="$TEST_DIR/home" bash "$HELPER" inventory >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -ne 0 ]]; then
		print_result "inventory requires owner-only credentials fallback" 0
	else
		print_result "inventory requires owner-only credentials fallback" 1 "Expected failure"
	fi
	return 0
}

test_systemd_creds_round_trip() {
	local name="systemd-creds backend round trip"
	local help=""
	help=$(systemd-creds --help 2>/dev/null) || help=""
	if [[ "$help" != *--refuse-null* ]] || ! systemd-creds --user --with-key=host encrypt - - </dev/null >/dev/null 2>&1; then
		print_result "$name (skipped: unsupported systemd-creds)" 0
		return 0
	fi
	setup
	trap 'teardown' RETURN
	mkdir -p "$TEST_DIR/home"
	local home="$TEST_DIR/home" cred="$TEST_DIR/home/.config/aidevops/creds/ENC_TEST_KEY.cred"
	local value="enc-test-value-0123456789"
	printf '%s' "$value" | HOME="$home" bash "$HELPER" set ENC_TEST_KEY --backend systemd-creds >/dev/null 2>&1 || {
		print_result "$name" 1 "set failed"
		return 0
	}
	local got="" injected="" listed="" mode=""
	got=$(HOME="$home" bash "$HELPER" get ENC_TEST_KEY 2>/dev/null) || got=""
	injected=$(HOME="$home" bash "$HELPER" ENC_TEST_KEY -- bash -c 'printf %s "${#ENC_TEST_KEY}"' 2>/dev/null) || injected=""
	listed=$(HOME="$home" bash "$HELPER" list 2>&1) || listed=""
	mode=$(stat -c %a "$cred" 2>/dev/null) || mode=""
	local ok=0 reason=""
	[[ "$got" == "$value" ]] || { ok=1; reason="get mismatch"; }
	[[ "$injected" == "${#value}" ]] || { ok=1; reason="$reason injection mismatch"; }
	[[ "$listed" == *ENC_TEST_KEY* && "$listed" != *"$value"* ]] || { ok=1; reason="$reason list leak/missing"; }
	[[ "$mode" == 600 ]] || { ok=1; reason="$reason mode=$mode"; }
	if grep -q -F -- "$value" "$cred"; then
		ok=1
		reason="$reason plaintext on disk"
	fi
	HOME="$home" bash "$HELPER" check ENC_TEST_KEY || { ok=1; reason="$reason check failed"; }
	HOME="$home" bash "$HELPER" rm ENC_TEST_KEY --yes --skip-dependents >/dev/null 2>&1 || { ok=1; reason="$reason rm failed"; }
	[[ ! -e "$cred" ]] || { ok=1; reason="$reason rm left ciphertext"; }
	print_result "$name" "$ok" "$reason"
	return 0
}

teardown() {
	export PATH="$ORIG_PATH"
	if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
		rm -rf "$TEST_DIR"
	fi
	TEST_DIR=""
	unset AIDEVOPS_TEST_DIR AIDEVOPS_TEST_SECRET AIDEVOPS_TEST_MULTILINE AIDEVOPS_TEST_LOCKED || true
	return 0
}

test_multiline_gopass_injection_preserves_embedded_newlines() {
	setup
	trap 'teardown' RETURN
	export AIDEVOPS_TEST_MULTILINE=true
	local output=""
	local exit_code=0

	output=$(HOME="$TEST_DIR/home" bash "$HELPER" MULTILINE_KEY -- python3 -c '
import os
import sys

value = os.environ.get("MULTILINE_KEY", "")
if value != "header-line\nbody-line":
    raise SystemExit(23)
sys.stdout.write(value)
') || exit_code=$?

	local scalar=""
	scalar=$(HOME="$TEST_DIR/home" bash "$HELPER" get MULTILINE_KEY)
	if [[ "$exit_code" -eq 0 && "$output" == "[REDACTED]" && "$scalar" == "header-line" ]]; then
		print_result "multiline injection preserves embedded newlines and normalizes trailing newlines" 0
	else
		print_result "multiline injection preserves embedded newlines and normalizes trailing newlines" 1 \
			"Expected full redacted injection and scalar get compatibility"
	fi
	return 0
}

# GH#35265: a listed entry that gopass cannot decrypt is not "not found".
test_get_distinguishes_unreadable_from_missing() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
	ls) printf '%s\n' 'aidevops/BROKEN_KEY' 'aidevops/GOOD_KEY'; exit 0 ;;
	show)
		case "${3:-}" in
			aidevops/GOOD_KEY) printf '%s' 'good-placeholder-value'; exit 0 ;;
			*)
				printf '%s\n' 'gpg: decryption failed: No secret key' >&2
				exit 11
				;;
		esac
		;;
	*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local get_tmp="$TEST_DIR/get-tmp"
	mkdir -p "$get_tmp"
	local broken_out="" broken_err="" broken_rc=0 missing_err="" missing_rc=0 good_out=""
	broken_out=$(TMPDIR="$get_tmp" HOME="$TEST_DIR/home" bash "$HELPER" get BROKEN_KEY 2>"$TEST_DIR/broken.err") || broken_rc=$?
	broken_err=$(<"$TEST_DIR/broken.err")
	missing_err=$(HOME="$TEST_DIR/home" bash "$HELPER" get ABSENT_KEY 2>&1 >/dev/null) || missing_rc=$?
	good_out=$(TMPDIR="$get_tmp" HOME="$TEST_DIR/home" bash "$HELPER" get GOOD_KEY 2>/dev/null)
	if [[ "$broken_rc" -eq 1 && -z "$broken_out" &&
		"$broken_err" == *"gpg: decryption failed: No secret key"* &&
		"$broken_err" == *"Unable to read BROKEN_KEY from gopass"* &&
		"$broken_err" != *"Secret not found"* &&
		"$missing_rc" -eq 1 && "$missing_err" == *"Secret not found: ABSENT_KEY"* &&
		"$good_out" == "good-placeholder-value" ]] && rmdir "$get_tmp"; then
		print_result "get reports gopass read failures separately from missing secrets" 0
	else
		print_result "get reports gopass read failures separately from missing secrets" 1 \
			"broken rc=$broken_rc missing rc=$missing_rc; expected gpg diagnostics, not-found only for absent names, and no temp leftovers"
	fi
	return 0
}

test_specific_injection_fails_closed() {
	setup
	trap 'teardown' RETURN
	export AIDEVOPS_TEST_SECRET="fixture-${TEST_DIR##*/}"
	local result="" exit_code=0
	result=$(HOME="$TEST_DIR/home" bash "$HELPER" REDACTION_KEY MISSING_KEY -- \
		bash -c 'touch "$AIDEVOPS_TEST_DIR/command-ran"' 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 && "$result" == *"secret MISSING_KEY unavailable"* && ! -e "$TEST_DIR/command-ran" ]]; then
		print_result "missing requested secret prevents command execution" 0
	else
		print_result "missing requested secret prevents command execution" 1 "Expected names-only error and no command execution"
	fi
	return 0
}

test_specific_injection_excludes_unrequested_fallback_secrets() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	cat >"$TEST_DIR/home/.config/aidevops/credentials.sh" <<'EOF'
export REQUESTED_KEY="requested-placeholder-value"
export UNRELATED_KEY="unrelated-placeholder-value"
EOF
	chmod 600 "$TEST_DIR/home/.config/aidevops/credentials.sh"
	local output="" exit_code=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" REQUESTED_KEY -- bash -c '
[[ "$REQUESTED_KEY" == "requested-placeholder-value" && -z "${UNRELATED_KEY+x}" ]] && printf "%s" "child-ok"' 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 && "$output" == "child-ok" ]]; then
		print_result "specific injection excludes unrequested fallback secrets" 0
	else
		print_result "specific injection excludes unrequested fallback secrets" 1 "Expected only the requested fallback name in the child environment"
	fi
	return 0
}

# GH#37408: IFS='=' read dropped one trailing '=' (base64 padding).
test_injection_preserves_trailing_equals() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	cat >"$TEST_DIR/home/.config/aidevops/credentials.sh" <<'EOF'
export PAD_ONE="padded-placeholder-value="
export PAD_TWO="padded-placeholder-value=="
EOF
	chmod 600 "$TEST_DIR/home/.config/aidevops/credentials.sh"
	local output="" exit_code=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" PAD_ONE PAD_TWO -- bash -c '
[[ "$PAD_ONE" == "padded-placeholder-value=" && "$PAD_TWO" == "padded-placeholder-value==" ]] &&
printf "%s|%s" "child-ok" "$PAD_ONE"' 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 && "$output" == "child-ok|[REDACTED]" ]]; then
		print_result "injection preserves trailing = and redacts the padded value" 0
	else
		print_result "injection preserves trailing = and redacts the padded value" 1 \
			"rc=$exit_code; expected exact padded values in the child and redacted echo"
	fi
	return 0
}

test_fallback_trims_trailing_whitespace_keeps_inner() {
	setup
	trap 'teardown' RETURN
	local creds="$TEST_DIR/home/.config/aidevops/credentials.sh"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	# Trailing spaces, tab and CR after the closing quote; the value has an
	# inner trailing space and escaped quotes that must survive (GH#39932).
	printf 'export WS_KEY="pre \\"q\\" tail "  \t\r\n' >"$creds"
	chmod 600 "$creds"
	local out="" rc=0
	# Exercise the production `get` path; compare exactly, print only a marker.
	out=$(HOME="$TEST_DIR/home" bash "$HELPER" get WS_KEY 2>/dev/null) || rc=$?
	if [[ "$rc" -eq 0 && "$out" == 'pre "q" tail ' ]]; then
		print_result "fallback read trims trailing whitespace and keeps inner space and quotes" 0
	else
		print_result "fallback read trims trailing whitespace and keeps inner space and quotes" 1 "rc=$rc (value mismatch)"
	fi
	return 0
}

test_empty_fallback_secret_fails_closed() {
	setup
	trap 'teardown' RETURN
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	printf '%s\n' 'export EMPTY_KEY=""' >"$TEST_DIR/home/.config/aidevops/credentials.sh"
	chmod 600 "$TEST_DIR/home/.config/aidevops/credentials.sh"
	local result="" exit_code=0
	result=$(HOME="$TEST_DIR/home" bash "$HELPER" EMPTY_KEY -- \
		bash -c 'touch "$AIDEVOPS_TEST_DIR/command-ran"' 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 && "$result" == *"secret EMPTY_KEY unavailable"* && ! -e "$TEST_DIR/command-ran" ]]; then
		print_result "empty fallback value prevents command execution" 0
	else
		print_result "empty fallback value prevents command execution" 1 "Expected names-only error and no command execution"
	fi
	return 0
}

test_locked_injection_exits_bounded() {
	setup
	trap 'teardown' RETURN
	export AIDEVOPS_TEST_LOCKED=true
	# Two attempts wait 1s + 2s, leaving headroom under the outer watchdog.
	local -x AIDEVOPS_SECRET_READ_TIMEOUT_SECONDS=1
	export AIDEVOPS_TEST_SECRET="fixture-${TEST_DIR##*/}"
	local result=""
	# shellcheck disable=SC2016 # The child shell expands the marker path.
	result=$(HOME="$TEST_DIR/home" HELPER_UNDER_TEST="$HELPER" python3 -c '
import os, subprocess
try:
    completed = subprocess.run(
        ["bash", os.environ["HELPER_UNDER_TEST"], "REDACTION_KEY", "--",
         "bash", "-c", "touch \"$AIDEVOPS_TEST_DIR/command-ran\""],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=8)
except subprocess.TimeoutExpired:
    print("timed-out")
else:
    text = completed.stdout.decode(errors="replace")
    print("ok" if completed.returncode == 5 and
          "secret REDACTION_KEY read timed out after 2s (load " in text and
          "transient, retry later" in text and
          "gopass/GPG locked or entry missing" not in text and
          "unlock GPG" not in text and
          not os.path.exists(os.environ["AIDEVOPS_TEST_DIR"] + "/command-ran")
          else "failed")
')
	if [[ "$result" == "ok" ]]; then
		print_result "locked headless decrypt exits promptly without running command" 0
	else
		print_result "locked headless decrypt exits promptly without running command" 1 "$result"
	fi
	return 0
}

test_injection_retries_only_timeouts() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
ls) printf '%s\n' 'aidevops/RETRY_KEY' ;;
show)
    printf 'attempt\n' >>"$AIDEVOPS_TEST_DIR/attempts"
    if [[ "$AIDEVOPS_TEST_READ_MODE" == fail ]]; then exit 7; fi
    if [[ ! -e "$AIDEVOPS_TEST_DIR/first-attempt" ]]; then
        touch "$AIDEVOPS_TEST_DIR/first-attempt"
        printf 'discard-partial-value'
        sleep 20
    fi
    # This succeeds only with the longer second-attempt bound.
    sleep 1.3
    printf 'retry-placeholder-value'
    ;;
*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local output="" status=0
	output=$(HOME="$TEST_DIR/home" AIDEVOPS_SECRET_READ_TIMEOUT_SECONDS=1 AIDEVOPS_TEST_READ_MODE=retry \
		bash "$HELPER" RETRY_KEY -- bash -c \
		'[[ "$RETRY_KEY" == "retry-placeholder-value" ]] && printf child-ok' 2>&1) || status=$?
	local attempts=""
	attempts=$(<"$TEST_DIR/attempts")
	if [[ "$status" -eq 0 && "$output" == child-ok && "$attempts" == $'attempt\nattempt' ]]; then
		print_result "injection retries a timeout once with a longer bound and discards partial output" 0
	else
		print_result "injection retries a timeout once with a longer bound and discards partial output" 1 "rc=$status"
	fi
	rm -f "$TEST_DIR/attempts"
	status=0
	output=$(HOME="$TEST_DIR/home" AIDEVOPS_SECRET_READ_TIMEOUT_SECONDS=1 AIDEVOPS_TEST_READ_MODE=fail \
		bash "$HELPER" RETRY_KEY -- touch "$TEST_DIR/command-ran" 2>&1) || status=$?
	attempts=$(<"$TEST_DIR/attempts")
	if [[ "$status" -eq 1 && "$output" == *"gopass/GPG locked or entry missing"* &&
		"$output" != *"timed out"* && "$attempts" == attempt && ! -e "$TEST_DIR/command-ran" ]]; then
		print_result "non-zero gopass exit retains locked diagnostic without retrying or running child" 0
	else
		print_result "non-zero gopass exit retains locked diagnostic without retrying or running child" 1 "rc=$status"
	fi
	return 0
}

test_set_uses_provided_stdin_value() {
	setup
	trap 'teardown' RETURN

	local output_file="$TEST_DIR/output.log"
	local exit_code=0
	printf '%s\n' 'actual-secret-value' | bash "$HELPER" set test-key >"$output_file" 2>&1 || exit_code=$?

	if [[ "$exit_code" -ne 0 ]]; then
		print_result "set stores provided stdin value" 1 "Command failed (exit=$exit_code)"
		return 0
	fi

	local stored_value=""
	stored_value=$(<"$TEST_DIR/stored_value")

	local stored_path=""
	stored_path=$(<"$TEST_DIR/stored_path")

	if [[ "$stored_value" == "actual-secret-value" && "$stored_path" == "aidevops/TEST_KEY" ]]; then
		print_result "set stores provided stdin value" 0
	else
		print_result "set stores provided stdin value" 1 "stored_value='$stored_value' stored_path='$stored_path'"
	fi

	return 0
}

test_multiline_set_file_and_stdin() {
	setup
	trap 'teardown' RETURN
	local exit_code=0
	# Exercise the production CLI and injection path without printing generated
	# key material. The existing gopass double records stdin and returns it raw.
	python3 - "$HELPER" "$TEST_DIR" <<'PY' || exit_code=$?
import os, pathlib, subprocess, sys

helper, directory = sys.argv[1:]
root = pathlib.Path(directory)
env = dict(os.environ, HOME=str(root / "home"), AIDEVOPS_TEST_STORED="true")
stored = root / "stored_value"
source = root / "input-file"

def run(args, data=None):
    return subprocess.run(["bash", helper] + args, input=data, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)

def reject(args, data=None):
    before = stored.read_bytes() if stored.exists() else None
    result = run(args, data)
    assert result.returncode != 0, "invalid input accepted"
    assert (stored.read_bytes() if stored.exists() else None) == before, "rejection overwrote secret"
    return result

try:
    # Generate an ephemeral key; only OpenSSL validity status reaches output.
    source.touch(mode=0o600)
    with source.open("wb") as output:
        subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt",
                        "ec_paramgen_curve:P-256"], stdout=output,
                       stderr=subprocess.DEVNULL, check=True)
    source.chmod(0o600)
    key = source.read_bytes()
    for args, data in [(["set", "TEST_KEY", "--from-file", str(source)], None),
                       (["set", "TEST_KEY"], key)]:
        result = run(args, data)
        assert result.returncode == 0, "key storage failed"
        assert stored.read_bytes() == key.rstrip(b"\n"), "key truncated or altered"
        assert key.rstrip(b"\n") not in result.stdout + result.stderr, "key leaked"
        result = run(["TEST_KEY", "--", "sh", "-c",
                      'printf "%s\\n" "$TEST_KEY" | openssl pkey -noout -check'])
        assert result.returncode == 0 and b"Key is valid" in result.stdout, "injected key invalid"
    print("PASS generated key stored from file/stdin and validated via injection")

    source.chmod(0o644)
    reject(["set", "TEST_KEY", "--from-file", str(source)])
    source.chmod(0o640)
    reject(["set", "TEST_KEY", "--from-file", str(source)])
    source.chmod(0o600)
    link = root / "input-link"
    link.symlink_to(source)
    reject(["set", "TEST_KEY", "--from-file", str(link)])
    reject(["set", "TEST_KEY", "--from-file", str(root)])
    fifo = root / "input-fifo"
    os.mkfifo(fifo, 0o600)
    reject(["set", "TEST_KEY", "--from-file", str(fifo)])
    reject(["set", "TEST_KEY", "--from-file", str(root / "missing")])
    reject(["set", "TEST_KEY", "--from-file"])
    reject(["set", "INVALID/NAME"], b"placeholder")
    reject(["set", "TEST_KEY"], b"one\0two")
    source.write_bytes(b"one\0two")
    reject(["set", "TEST_KEY", "--from-file", str(source)])
    source.write_bytes(b"")
    reject(["set", "TEST_KEY", "--from-file", str(source)])
    print("PASS unsafe files, arguments, empty values and NUL input rejected without mutation")

    # Backend errors may echo the submitted value, including guard failures.
    backend = root / "bin" / "gopass"
    for prefix in ("failure", "BLOCKED by canonical Git guard"):
        backend.write_text('#!/bin/sh\nif [ "$1" = ls ]; then exit 0; fi\n'
                           'printf "%s\\n" "' + prefix + '" >&2\ncat >&2\nexit 1\n')
        result = reject(["set", "TEST_KEY"], b"backend-error-placeholder")
        assert b"backend-error-placeholder" not in result.stdout + result.stderr, "backend error leaked input"
    print("PASS backend failures do not expose submitted values")
except Exception:
    print("FAIL multi-line file/stdin security assertion", file=sys.stderr)
    sys.exit(1)
finally:
    source.unlink(missing_ok=True)
PY
	print_result "multi-line file/stdin security paths" "$exit_code"
	return 0
}

test_multiline_terminal_and_fallback() {
	setup
	trap 'teardown' RETURN
	local exit_code=0
	python3 - "$HELPER" "$TEST_DIR" <<'PY' || exit_code=$?
import os, pathlib, pty, select, subprocess, sys, termios, time

helper, directory = sys.argv[1:]
root = pathlib.Path(directory)
env = dict(os.environ, HOME=str(root / "home"))
stored = root / "stored_value"
source = root / "input-file"

def run(args, data=None):
    return subprocess.run(["bash", helper] + args, input=data, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)

def reject(args, data=None):
    before = stored.read_bytes()
    result = run(args, data)
    assert result.returncode != 0, "invalid input accepted"
    assert stored.read_bytes() == before, "rejection overwrote secret"
    return result

try:
    assert run(["set", "TEST_KEY"], b"baseline-placeholder").returncode == 0
    for multiline in (True, False):
        master, slave = pty.openpty()
        original = termios.tcgetattr(slave)
        # A second shell read proves no pending paste bytes reach the caller.
        process = subprocess.Popen(["bash", "-c",
            'bash "$1" set TEST_KEY; status=$?; '
            'if IFS= read -r -t 0.1 leftover; then exit 90; fi; exit "$status"',
            "test", helper], stdin=slave, stdout=slave, stderr=slave, env=env)
        transcript = bytearray()
        try:
            deadline = time.monotonic() + 5
            while termios.tcgetattr(slave)[3] & termios.ECHO:
                assert time.monotonic() < deadline, "hidden prompt not reached"
                if select.select([master], [], [], 0.02)[0]:
                    transcript.extend(os.read(master, 65536))
            before = stored.read_bytes()
            payload = b"hidden-first-line\nhidden-extra-line\nhidden-final-line\n" if multiline else b"hidden-single-line\n"
            os.write(master, payload)
            while process.poll() is None:
                assert time.monotonic() < deadline, "terminal drain stalled"
                if select.select([master], [], [], 0.02)[0]:
                    transcript.extend(os.read(master, 65536))
            while select.select([master], [], [], 0)[0]:
                transcript.extend(os.read(master, 65536))
            assert b"hidden-" not in transcript, "terminal input echoed"
            assert termios.tcgetattr(slave) == original, "terminal settings not restored"
            if multiline:
                assert process.returncode == 1 and b"Multi-line paste discarded" in transcript, "paste not rejected/drained"
                assert stored.read_bytes() == before, "paste fragment stored"
            else:
                assert process.returncode == 0 and stored.read_bytes() == b"hidden-single-line", "single-line terminal regression"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            os.close(slave)
    print("PASS terminal paste silently drained/rejected and single-line input restored")

    # Force the unavailable-store path; an existing plaintext entry stays intact.
    (root / "bin" / "gopass").write_text("#!/bin/sh\nexit 1\n")
    credentials = root / "home" / ".config" / "aidevops" / "credentials.sh"
    credentials.parent.mkdir(parents=True)
    baseline = b'export EXISTING_KEY="placeholder"\n'
    credentials.write_bytes(baseline)
    credentials.chmod(0o600)
    source.touch(mode=0o600)
    source.write_bytes(b"first\nsecond\n")
    for args, data in [(["set", "TEST_KEY"], b"first\nsecond\n"),
                       (["set", "TEST_KEY", "--from-file", str(source)], None)]:
        result = reject(args, data)
        assert b"require gopass" in result.stderr, "missing fallback guidance"
        assert credentials.read_bytes() == baseline, "fallback changed on rejection"
    for data in (b"$(untrusted-command)", b"`untrusted-command`", b"one\rtwo"):
        reject(["set", "TEST_KEY"], data)
        assert credentials.read_bytes() == baseline, "unsafe shell value stored"
    print("PASS plaintext fallback refuses multi-line and shell-expansion input")
except Exception:
    # Do not expose assertion locals, backend output or generated material.
    print("FAIL multi-line CLI security assertion", file=sys.stderr)
    sys.exit(1)
finally:
    source.unlink(missing_ok=True)
PY
	print_result "multi-line terminal and fallback security paths" "$exit_code"
	return 0
}

test_credentials_read_unescapes_special_chars() {
	setup
	trap 'teardown' RETURN
	local creds="$TEST_DIR/home/.config/aidevops/credentials.sh"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	# Shell expressions must remain literal data, never execute during reads.
	# shellcheck disable=SC2016
	local -a stored=(
		'"placeholder-value"'
		"'placeholder-value'"
		'placeholder-value'
		'"foo\\bar\"baz"'
		"'foo\\bar\"baz'"
		'"foo\\\"bar"'
		'" literal space "'
		"' literal space '"
		'"\"literal-quotes\""'
		"'\"literal-quotes\"'"
		'"$(printf never-execute)"'
		'"placeholder-value"  '
		$'\'placeholder-value\'\t\r'
		"\"'abcdef'\""
	)
	# shellcheck disable=SC2016
	local -a expected=(
		'placeholder-value' 'placeholder-value' 'placeholder-value'
		'foo\bar"baz' 'foo\bar"baz' 'foo\"bar'
		' literal space ' ' literal space '
		'"literal-quotes"' '"literal-quotes"'
		'$(printf never-execute)' 'placeholder-value' 'placeholder-value'
		"'abcdef'"
	)
	local i=0 readback="" output="" rc=0
	for ((i = 0; i < ${#stored[@]}; i++)); do
		printf 'export ROUND_TRIP_KEY=%s\n' "${stored[i]}" >"$creds"
		chmod 600 "$creds"
		rc=0
		readback=$(HOME="$TEST_DIR/home" bash "$HELPER" get ROUND_TRIP_KEY 2>/dev/null) || rc=$?
		[[ "$rc" -eq 0 && "$readback" == "${expected[i]}" ]] && rc=0 || rc=1
		print_result "credential quoting case $i: get" "$rc" "value mismatch"
		rc=0
		output=$(HOME="$TEST_DIR/home" EXPECTED_VALUE="${expected[i]}" bash "$HELPER" ROUND_TRIP_KEY -- \
			bash -c '[[ "$ROUND_TRIP_KEY" == "$EXPECTED_VALUE" ]] || exit 1; printf "%s" "$ROUND_TRIP_KEY"' 2>&1) || rc=$?
		[[ "$rc" -eq 0 && "$output" == '[REDACTED]' ]] && rc=0 || rc=1
		print_result "credential quoting case $i: injection and redaction" "$rc" "value or redaction mismatch"
		rc=0
		HOME="$TEST_DIR/home" EXPECTED_VALUE="${expected[i]}" bash -c '
source "$1" help >/dev/null 2>&1
collected=""
IFS= read -r -d "" collected < <(collect_secret_values)
[[ "$collected" == "$EXPECTED_VALUE" ]]' _ "$HELPER" || rc=$?
		print_result "credential quoting case $i: fallback redaction collection" "$rc" "value mismatch"
	done
	return 0
}

test_set_rejects_command_literal_input() {
	setup
	trap 'teardown' RETURN
	local test_name="set rejects command-literal input"

	local output_file="$TEST_DIR/output.log"
	local exit_code=0
	printf '%s\n' 'aidevops secret set TEST_KEY' | bash "$HELPER" set TEST_KEY >"$output_file" 2>&1 || exit_code=$?

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "$test_name" 1 "Expected non-zero exit code"
		return 0
	fi

	if [[ -f "$TEST_DIR/stored_value" ]]; then
		print_result "$test_name" 1 "Secret was unexpectedly stored"
		return 0
	fi

	if grep -q "looks like a command" "$output_file"; then
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "Missing rejection message"
	fi

	return 0
}

test_fallback_set_creates_credentials_store() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local credentials_file="$TEST_DIR/home/.config/aidevops/credentials.sh"
	local exit_code=0
	local permissions=""

	printf '%s\n' 'first-value' | HOME="$TEST_DIR/home" bash "$HELPER" set FIRST_KEY >/dev/null 2>&1 || exit_code=$?
	if [[ -f "$credentials_file" ]]; then
		permissions=$(_file_perms "$credentials_file")
	fi

	if [[ "$exit_code" -eq 0 && "$permissions" == "600" ]] &&
		[[ $(grep -c '^export FIRST_KEY=' "$credentials_file") -eq 1 ]] &&
		grep -qx 'export FIRST_KEY="first-value"' "$credentials_file" &&
		[[ ! -d "${credentials_file}.lock" ]]; then
		print_result "fallback set creates credentials store" 0
	else
		print_result "fallback set creates credentials store" 1 "writer=$exit_code mode=$permissions"
	fi

	return 0
}

# Tenant-loader fixture with plaintext fallback only (GH#34806): loader for
# tenant "first", plus an inactive "second" tenant. Extra loader lines are $1.
write_tenant_loader_fixture() {
	local loader_extra="${1:-}"
	local config_dir="$TEST_DIR/home/.config/aidevops"
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	mkdir -p "$config_dir/tenants/first" "$config_dir/tenants/second"
	cat >"$config_dir/credentials.sh" <<'EOF'
#!/bin/bash
AIDEVOPS_ACTIVE_TENANT="first"
export AIDEVOPS_ACTIVE_TENANT
if [[ -f "$HOME/.config/aidevops/tenants/first/credentials.sh" ]]; then
    source "$HOME/.config/aidevops/tenants/first/credentials.sh"
fi
EOF
	[[ -z "$loader_extra" ]] || printf '%s\n' "$loader_extra" >>"$config_dir/credentials.sh"
	printf '%s\n' 'export FIRST_ONLY="first-only-value"' >"$config_dir/tenants/first/credentials.sh"
	printf '%s\n' 'export TENANT_KEY="inactive-tenant-value"' 'export SECOND_ONLY="second-only-value"' \
		>"$config_dir/tenants/second/credentials.sh"
	chmod 600 "$config_dir/credentials.sh" "$config_dir/tenants/first/credentials.sh" \
		"$config_dir/tenants/second/credentials.sh"
	return 0
}

test_tenant_loader_set_is_discoverable() {
	local test_name="tenant-loader set writes the active tenant and is checked, listed and injected"
	setup
	trap 'teardown' RETURN
	write_tenant_loader_fixture 'export TENANT_KEY="stale-loader-value"'
	local config_dir="$TEST_DIR/home/.config/aidevops"
	local first="$config_dir/tenants/first/credentials.sh"
	local set_rc=0 check_rc=0 unset_rc=0 inject_rc=0 list_output="" inject_output=""
	# Synthetic value with a double quote and a backslash to prove round-trip.
	printf '%s\n' 'tenant"quoted\value-0123456789' |
		HOME="$TEST_DIR/home" bash "$HELPER" set TENANT_KEY >/dev/null 2>&1 || set_rc=$?
	HOME="$TEST_DIR/home" bash "$HELPER" check TENANT_KEY >/dev/null 2>&1 || check_rc=$?
	HOME="$TEST_DIR/home" bash "$HELPER" check UNSET_KEY >/dev/null 2>&1 || unset_rc=$?
	list_output=$(HOME="$TEST_DIR/home" bash "$HELPER" list 2>&1) || true
	inject_output=$(HOME="$TEST_DIR/home" bash "$HELPER" TENANT_KEY FIRST_ONLY SECOND_ONLY -- bash -c '
[[ "$TENANT_KEY" == "tenant\"quoted\\value-0123456789" && "$FIRST_ONLY" == "first-only-value" &&
	"$SECOND_ONLY" == "second-only-value" ]] && printf "%s" "child-ok"' 2>&1) || inject_rc=$?
	if [[ "$set_rc" -eq 0 && "$check_rc" -eq 0 && "$unset_rc" -eq 1 && "$inject_rc" -eq 0 &&
		"$inject_output" == "child-ok" && "$(_file_perms "$first")" == "600" ]] &&
		[[ $(grep -c '^export TENANT_KEY=' "$first") -eq 1 ]] &&
		grep -Fqx 'export TENANT_KEY="tenant\"quoted\\value-0123456789"' "$first" &&
		! grep -q '^export TENANT_KEY=' "$config_dir/credentials.sh" &&
		grep -qx 'AIDEVOPS_ACTIVE_TENANT="first"' "$config_dir/credentials.sh" &&
		grep -qx 'export TENANT_KEY="inactive-tenant-value"' "$config_dir/tenants/second/credentials.sh" &&
		[[ "$list_output" == *"  TENANT_KEY"* && "$list_output" != *"value"* &&
			"$list_output" != *"AIDEVOPS_ACTIVE_TENANT"* && ! -d "$config_dir/credentials.sh.lock" ]]; then
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "set=$set_rc check=$check_rc unset=$unset_rc inject=$inject_rc"
	fi
	return 0
}

test_migrate_loader_moves_stranded_names() {
	local test_name="status reports stranded loader names and migrate-loader moves them without values"
	setup
	trap 'teardown' RETURN
	write_tenant_loader_fixture "$(printf '%s\n' 'export MOVE_KEY="move-value"' \
		'export FIRST_ONLY="first-only-value"' 'export CONFLICT_KEY="loader-value"')"
	local config_dir="$TEST_DIR/home/.config/aidevops"
	local first="$config_dir/tenants/first/credentials.sh"
	printf '%s\n' 'export CONFLICT_KEY="tenant-value"' >>"$first"
	local status_output="" migrate_output="" migrate_rc=0
	status_output=$(HOME="$TEST_DIR/home" bash "$HELPER" status 2>&1) || true
	migrate_output=$(HOME="$TEST_DIR/home" bash "$HELPER" migrate-loader 2>&1) || migrate_rc=$?
	if [[ "$status_output" == *"MOVE_KEY FIRST_ONLY CONFLICT_KEY"* && "$status_output" == *"migrate-loader"* &&
		"$status_output" != *"-value"* && "$migrate_rc" -eq 1 && "$migrate_output" == *"MOVE_KEY"* &&
		"$migrate_output" == *"CONFLICT_KEY"* && "$migrate_output" != *"-value"* &&
		"$(_file_perms "$first")" == "600" && "$(_file_perms "$config_dir/credentials.sh")" == "600" ]] &&
		[[ $(grep -c '^export MOVE_KEY=' "$first") -eq 1 && $(grep -c '^export FIRST_ONLY=' "$first") -eq 1 ]] &&
		grep -qx 'export CONFLICT_KEY="tenant-value"' "$first" &&
		grep -qx 'export CONFLICT_KEY="loader-value"' "$config_dir/credentials.sh" &&
		! grep -Eq '^export (MOVE_KEY|FIRST_ONLY)=' "$config_dir/credentials.sh" &&
		grep -qx 'export AIDEVOPS_ACTIVE_TENANT' "$config_dir/credentials.sh"; then
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "migrate=$migrate_rc"
	fi
	return 0
}

test_concurrent_fallback_sets_preserve_all_credentials() {
	setup
	trap 'teardown' RETURN
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	local credentials_file="$TEST_DIR/home/.config/aidevops/credentials.sh"
	local name=""
	local index=0
	local -a pids=()

	for index in $(seq 1 12); do
		printf 'export BASELINE_%02d="baseline-%02d"\n' "$index" "$index" >>"$credentials_file"
	done
	printf '%s\n' 'export UPDATED_KEY="before"' >>"$credentials_file"
	chmod 600 "$credentials_file"

	for index in $(seq 1 12); do
		name=$(printf 'NEW_KEY_%02d' "$index")
		printf 'value-%02d\n' "$index" | HOME="$TEST_DIR/home" bash "$HELPER" set "$name" >/dev/null 2>&1 &
		pids+=("$!")
	done
	printf '%s\n' 'after' | HOME="$TEST_DIR/home" bash "$HELPER" set UPDATED_KEY >/dev/null 2>&1 &
	pids+=("$!")

	local pid=""
	local exit_code=0
	for pid in "${pids[@]}"; do
		wait "$pid" || exit_code=$?
	done

	local expected_line=""
	for index in $(seq 1 12); do
		name=$(printf 'BASELINE_%02d' "$index")
		expected_line=$(printf 'export %s="baseline-%02d"' "$name" "$index")
		if [[ $(grep -c "^export ${name}=" "$credentials_file") -ne 1 ]] || ! grep -qx "$expected_line" "$credentials_file"; then
			print_result "concurrent fallback sets preserve all credentials" 1 "Missing or duplicate baseline entry: $name"
			return 0
		fi
	done

	for index in $(seq 1 12); do
		name=$(printf 'NEW_KEY_%02d' "$index")
		expected_line=$(printf 'export %s="value-%02d"' "$name" "$index")
		if [[ $(grep -c "^export ${name}=" "$credentials_file") -ne 1 ]] || ! grep -qx "$expected_line" "$credentials_file"; then
			print_result "concurrent fallback sets preserve all credentials" 1 "Missing or duplicate concurrent entry: $name"
			return 0
		fi
	done

	local permissions=""
	permissions=$(_file_perms "$credentials_file")
	if [[ "$exit_code" -eq 0 && $(grep -c '^export UPDATED_KEY=' "$credentials_file") -eq 1 &&
	$(grep -c '^export ' "$credentials_file") -eq 25 && "$permissions" == "600" ]] &&
		grep -qx 'export UPDATED_KEY="after"' "$credentials_file"; then
		print_result "concurrent fallback sets preserve all credentials" 0
	else
		print_result "concurrent fallback sets preserve all credentials" 1 "writers=$exit_code entries=$(grep -c '^export ' "$credentials_file") mode=$permissions"
	fi

	return 0
}

test_run_redacts_sed_significant_literal_values() {
	setup
	trap 'teardown' RETURN
	local fixture='literal|fixture&with\slashes/[].*^$'
	export AIDEVOPS_TEST_SECRET="$fixture"
	local output="" errors=""
	local exit_code=0

	output=$(HOME="$TEST_DIR/home" bash "$HELPER" REDACTION_KEY -- bash -c \
		'printf "stdout:%s\n" "$REDACTION_KEY"; printf "stderr:%s\n" "$REDACTION_KEY" >&2; exit 23' 2>"$TEST_DIR/stderr") || exit_code=$?
	errors=$(<"$TEST_DIR/stderr")

	if [[ "$exit_code" -eq 23 && "$output" == 'stdout:[REDACTED]' && "$errors" == 'stderr:[REDACTED]' &&
		"$output$errors" != *"$fixture"* && "$output$errors" != *"unterminated substitute pattern"* ]]; then
		print_result "run redacts sed-significant literals on both output streams" 0
	else
		print_result "run redacts sed-significant literals on both output streams" 1 "Redaction or exit-status assertion failed"
	fi
	return 0
}

test_run_skips_short_value_and_masks_long_value() {
	setup
	trap 'teardown' RETURN
	local short_value='openai'
	local long_value='abcdefghijklmnopqrstuvwx'
	export AIDEVOPS_TEST_SECRET="$short_value"
	local output="" warning=""
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" REDACTION_KEY -- bash -c \
		'printf "stdout:%s %s\n" "$REDACTION_KEY" "$REDACTION_KEY"; printf "stderr:%s\n" "$REDACTION_KEY" >&2' 2>"$TEST_DIR/warning")
	warning=$(<"$TEST_DIR/warning")
	# The names-only warning and the relayed child stderr share fd 2 from two
	# writers, so assert content and count rather than order.
	local warn_line='WARN: secret REDACTION_KEY value too short to redact safely; not masked'
	if [[ "$output" == 'stdout:openai openai' &&
		("$warning" == "$warn_line"$'\nstderr:openai' || "$warning" == $'stderr:openai\n'"$warn_line") ]]; then
		print_result "short value passes through with one names-only warning" 0
	else
		print_result "short value passes through with one names-only warning" 1 "Short-value output or warning mismatch"
	fi

	export AIDEVOPS_TEST_SECRET="$long_value"
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" REDACTION_KEY -- bash -c \
		'printf "stdout:%s\n" "$REDACTION_KEY"; printf "stderr:%s\n" "$REDACTION_KEY" >&2' 2>"$TEST_DIR/warning")
	warning=$(<"$TEST_DIR/warning")
	if [[ "$output" == 'stdout:[REDACTED]' && "$warning" == 'stderr:[REDACTED]' ]]; then
		print_result "24-character value remains masked on stdout and stderr" 0
	else
		print_result "24-character value remains masked on stdout and stderr" 1 "Long-value redaction or warning mismatch"
	fi
	return 0
}

test_run_streams_safe_output_before_child_exit() {
	setup
	trap 'teardown' RETURN
	local fx_a="PUBLIC_READY_MARKER_" fx_b="IS_A_LONG_SECRET_VALUE"
	export AIDEVOPS_TEST_SECRET="${fx_a}${fx_b}"
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
ls)
	printf '%s\n' 'aidevops/REDACTION_KEY' 'aidevops/SLOW_ONE' 'aidevops/SLOW_TWO' 'aidevops/SLOW_THREE'
	;;
show)
	shift
	[[ "${1:-}" == "-o" || "${1:-}" == "-n" ]] && shift
	if [[ "${1:-}" == "aidevops/REDACTION_KEY" ]]; then
		printf '%s' "${AIDEVOPS_TEST_SECRET:-}"
	else
		sleep 0.5
		printf '%s' 'unrelated-secret-value'
	fi
	;;
*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_DIR/bin/gopass"
	local result=""

	result=$(
		HOME="$TEST_DIR/home" HELPER_UNDER_TEST="$HELPER" CHILD_STARTED="$TEST_DIR/child-started" python3 - <<'PY'
import os
import select
import subprocess
import sys
import time

program = (
    'import os, pathlib, sys, time; '
    'pathlib.Path(os.environ["CHILD_STARTED"]).write_text("started"); '
    'sys.stdout.write("PUBLIC_READY_MARKER\\n"); '
    'sys.stdout.flush(); '
    'time.sleep(2)'
)
process = subprocess.Popen(
    [
        "bash",
        os.environ["HELPER_UNDER_TEST"],
        "REDACTION_KEY",
        "--",
        sys.executable,
        "-c",
        program,
    ],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
try:
    # Measure streaming latency from child start, not variable helper/Python
    # startup time on a loaded runner. Keep startup itself bounded.
    deadline = time.monotonic() + 10
    while not os.path.exists(os.environ["CHILD_STARTED"]):
        if process.poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError("child did not start")
        time.sleep(0.02)
    readable = bool(select.select([process.stdout], [], [], 1.0)[0])
    line = process.stdout.readline() if readable else b""
    child_started = os.path.exists(os.environ["CHILD_STARTED"])
    child_still_running = process.poll() is None
    process.wait(timeout=4)
    if readable and line == b"PUBLIC_READY_MARKER\n" and child_started and child_still_running and process.returncode == 0:
        print("ok")
    else:
        print("failed")
finally:
    if process.poll() is None:
        process.kill()
        process.wait()
PY
	)

	if [[ "$result" == "ok" ]]; then
		print_result "run streams safe output while child remains alive" 0
	else
		print_result "run streams safe output while child remains alive" 1 "Expected marker before child exit"
	fi
	return 0
}

test_run_progresses_with_unread_stderr() {
	setup
	trap 'teardown' RETURN
	export AIDEVOPS_TEST_SECRET='unread-stderr-fixture-value'
	local result=""
	result=$(
		HOME="$TEST_DIR/home" HELPER_UNDER_TEST="$HELPER" python3 - <<'PY'
import os
import select
import signal
import subprocess
import sys

# Exceed both pipe capacity and the bounded relay queue before stdout is
# emitted. Never read stderr until the command has exited; communicate()
# would drain it and hide the original deadlock.
program = '''
import os, sys
value = os.environ["REDACTION_KEY"]
sys.stderr.write("diagnostic:" + value + "\\n")
sys.stderr.flush()
chunk = (value + ":diagnostic\\n").encode() * 2048
for _ in range(40):
    sys.stderr.buffer.write(chunk)
sys.stderr.flush()
print("READY", flush=True)
assert sys.stdin.readline() == "continue\\n"
print("DONE", flush=True)
sys.exit(23)
'''
for mode in ("specific", "run", "passthrough"):
    env = os.environ.copy()
    if mode == "passthrough":
        env["AIDEVOPS_TEST_SECRET"] = "abc"  # No usable redaction values.
    args = ["run"] if mode == "run" else ["REDACTION_KEY", "--"]
    process = subprocess.Popen(
        ["bash", os.environ["HELPER_UNDER_TEST"], *args,
         sys.executable, "-c", program],
        env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, start_new_session=True,
    )
    try:
        assert select.select([process.stdout], [], [], 30)[0], mode
        assert process.stdout.readline() == b"READY\n", mode
        process.stdin.write(b"continue\n")
        process.stdin.flush()
        assert process.wait(timeout=10) == 23, mode
        assert process.stdout.read() == b"DONE\n", mode
        errors = process.stderr.read()
        if mode != "passthrough":
            assert env["AIDEVOPS_TEST_SECRET"].encode() not in errors, mode
            assert b"diagnostic:[REDACTED]" in errors, mode
        else:
            assert b"diagnostic:abc" in errors, mode
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        for stream in (process.stdin, process.stdout, process.stderr):
            stream.close()
print("ok")
PY
	) || result="failed"
	if [[ "$result" == "ok" ]]; then
		print_result "run preserves stdout, stdin and exit status with unread saturated stderr" 0
	else
		print_result "run preserves stdout, stdin and exit status with unread saturated stderr" 1 "Bounded relay assertion failed"
	fi
	return 0
}

test_run_redacts_overlapping_secrets_split_across_writes() {
	setup
	trap 'teardown' RETURN
	local fx_a="split-boundary-" fx_b="fixture-value"
	export AIDEVOPS_TEST_SECRET="${fx_a}${fx_b}"
	mkdir -p "$TEST_DIR/home/.config/aidevops"
	cat >"$TEST_DIR/home/.config/aidevops/credentials.sh" <<'EOF'
export SHORT_REDACTION_KEY="split-boundary"
EOF
	chmod 600 "$TEST_DIR/home/.config/aidevops/credentials.sh"
	local output=""

	output=$(HOME="$TEST_DIR/home" bash "$HELPER" run python3 -c \
		'import os, sys, time; value = os.environ["REDACTION_KEY"]; short = os.environ["SHORT_REDACTION_KEY"]; sys.stdout.write("safe:" + short); sys.stdout.flush(); time.sleep(0.05); sys.stdout.write(value[len(short):] + ":done\n"); sys.stdout.flush()')

	if [[ "$output" == "safe:[REDACTED]:done" && "$output" != *"$AIDEVOPS_TEST_SECRET"* ]]; then
		print_result "run redacts overlapping secrets split across writes" 0
	else
		print_result "run redacts overlapping secrets split across writes" 1 "Expected one marker without fixture disclosure"
	fi
	return 0
}

test_run_fails_closed_when_redactor_cannot_start() {
	setup
	trap 'teardown' RETURN
	local fixture='literal|fixture&with\slashes/[].*^$'
	export AIDEVOPS_TEST_SECRET="$fixture"
	cat >"$TEST_DIR/bin/python3" <<'EOF'
#!/usr/bin/env bash
exit 70
EOF
	chmod +x "$TEST_DIR/bin/python3"
	local output=""
	local exit_code=0

	output=$(HOME="$TEST_DIR/home" bash "$HELPER" REDACTION_KEY -- bash -c \
		'printf "%s\n" "$REDACTION_KEY"') || exit_code=$?

	if [[ "$exit_code" -ne 0 && "$output" != *"$fixture"* ]]; then
		print_result "run fails closed when redaction initialization fails" 0
	else
		print_result "run fails closed when redaction initialization fails" 1 "Expected sanitized non-zero failure"
	fi
	return 0
}

test_active_tenant_import_and_prune() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir/tenants/active" "$config_dir/tenants/other"
	printf '%s\n' 'export AIDEVOPS_ACTIVE_TENANT="active"' >"$config_dir/credentials.sh"
	local active="$config_dir/tenants/active/credentials.sh"
	cat >"$active" <<'EOF'
# Preserve this comment and configuration.
export MIGRATION_KEY="migration-fixture-value"
export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="example"
export GCP_PROJECT_ID="project-fixture"
export GCP_SA_KEY_FILE="/fixture/service.json"
EOF
	printf '%s\n' 'export OTHER_KEY="other-fixture-value"' >"$config_dir/tenants/other/credentials.sh"
	chmod 600 "$config_dir/credentials.sh" "$active" "$config_dir/tenants/other/credentials.sh"
	export AIDEVOPS_TEST_STORED=true
	local output="" result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials) || result=$?
	if [[ "$result" -eq 0 && "$(<"$TEST_DIR/stored_path")" == 'aidevops/MIGRATION_KEY' &&
		"$output" == *'Imported MIGRATION_KEY'* && "$output" != *'Imported OTHER_KEY'* &&
		"$output" != *'migration-fixture-value'* ]]; then
		print_result "import targets flat namespace for active tenant only and skips config" 0
	else
		print_result "import targets flat namespace for active tenant only and skips config" 1
	fi
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials)
	[[ "$output" == *'value-equal'* ]] && result=0 || result=1
	print_result "reimport reports equal existing value without overwrite" "$result"
	local before=""
	before=$(<"$active")
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext --dry-run)
	if [[ "$output" == *'Would prune MIGRATION_KEY'* && "$(<"$active")" == "$before" &&
		"$output" != *'Would prune GCP_'* && "$output" != *'migration-fixture-value'* ]]; then
		print_result "prune dry-run lists only matching secrets without modifying source" 0
	else
		print_result "prune dry-run lists only matching secrets without modifying source" 1
	fi
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext)
	result=0
	HOME="$TEST_DIR/home" bash "$HELPER" check MIGRATION_KEY || result=$?
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" MIGRATION_KEY -- printenv MIGRATION_KEY) || result=$?
	if [[ "$result" -eq 0 && "$output" == '[REDACTED]' ]] &&
		! grep -q '^export MIGRATION_KEY=' "$active" &&
		grep -q '^export GCP_SA_KEY_FILE=' "$active" &&
		grep -q '^# Preserve' "$active" && [[ "$(_file_perms "$active")" == '600' ]]; then
		print_result "pruned tenant secret still checks and injects from gopass; config survives" 0
	else
		print_result "pruned tenant secret still checks and injects from gopass; config survives" 1
	fi
	printf '%s\n' 'export MIGRATION_KEY="differing-fixture"' >>"$active"
	before=$(<"$active")
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials)
	[[ "$output" == *'differing or unreadable'* ]] && result=0 || result=1
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext)
	if [[ "$result" -eq 0 && "$output" == *'Keeping MIGRATION_KEY'* && "$(<"$active")" == "$before" ]]; then
		print_result "differing gopass entry is never overwritten or pruned" 0
	else
		print_result "differing gopass entry is never overwritten or pruned" 1
	fi
	printf '%s\n' 'export MIGRATION_KEY="differing-fixture"' >>"$active"
	before=$(<"$active")
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext)
	[[ "$(<"$active")" == "$before" && "$output" == *'ambiguous'* ]] && result=0 || result=1
	print_result "duplicate assignments are retained" "$result"
	cp "$active" "$config_dir/credentials.sh.bak-fixture"
	chmod 644 "$config_dir/credentials.sh.bak-fixture"
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" status 2>&1)
	[[ "$output" == *'credentials.sh.bak-'* && "$output" == *'group/world-readable'* && "$output" != *'differing-fixture'* ]] && result=0 || result=1
	print_result "status warns about readable plaintext backups without values" "$result"
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" drift --json 2>"$TEST_DIR/drift-warnings")
	if python3 -c 'import json,sys; json.load(sys.stdin)' <<<"$output" &&
		grep -q 'group/world-readable' "$TEST_DIR/drift-warnings"; then
		print_result "drift warns on stderr while preserving JSON stdout" 0
	else
		print_result "drift warns on stderr while preserving JSON stdout" 1
	fi
	return 0
}

test_prune_refuses_unsafe_or_ambiguous_sources() {
	setup
	trap 'teardown' RETURN
	local config_dir="$TEST_DIR/home/.config/aidevops"
	mkdir -p "$config_dir"
	local file="$config_dir/credentials.sh"
	cat >"$file" <<'EOF'
export MIGRATION_KEY="a\\"b\\"c"
export MISSING_TOKEN="missing-fixture"
export EXPANSION_SECRET="$(touch unsafe-sourced)"
export QUOTED_PASSWORD='single-quoted-fixture'
EOF
	chmod 600 "$file"
	local before="" output="" result=0
	before=$(<"$file")
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials 2>&1) || result=$?
	[[ "$result" -ne 0 && ! -e "$TEST_DIR/stored_path" ]] && result=0 || result=1
	print_result "import refuses shell expressions and ambiguous escaped quotes" "$result"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" && "$output" != *'Pruning '* ]] && result=0 || result=1
	print_result "prune retains missing and unsupported assignments without evaluation" "$result"
	chmod 644 "$file"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" ]] && result=0 || result=1
	print_result "prune rejects non-private sources without mutation" "$result"
	chmod 600 "$file"
	mv "$file" "$config_dir/target"
	ln -s "$config_dir/target" "$file"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && -L "$file" && "$(<"$config_dir/target")" == "$before" ]] && result=0 || result=1
	print_result "prune rejects symlink sources without mutation" "$result"
	rm "$file"
	cat >"$file" <<'EOF'
export OUTER_SECRET="first line
export INNER_TOKEN=interior-fixture
last line"
EOF
	chmod 600 "$file"
	before=$(<"$file")
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials 2>&1) || result=$?
	[[ "$result" -ne 0 && ! -e "$TEST_DIR/stored_path" ]] && result=0 || result=1
	print_result "import rejects apparent exports inside multiline values" "$result"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" ]] && result=0 || result=1
	print_result "prune preserves multiline values byte-for-byte" "$result"
	cat >"$file" <<'EOF'
cat <<'END'
export INNER_TOKEN=interior-fixture
END
EOF
	before=$(<"$file")
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" ]] && result=0 || result=1
	print_result "prune refuses heredoc bodies without evaluation" "$result"
	printf '%s\n' 'export OUTER_SECRET="' 'export INNER_TOKEN=interior-fixture' '# closing quote"' >"$file"
	before=$(<"$file")
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" import-credentials 2>&1) || result=$?
	[[ "$result" -ne 0 && ! -e "$TEST_DIR/stored_path" ]] && result=0 || result=1
	print_result "a lone quote cannot masquerade as an empty literal on import" "$result"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext --dry-run 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" ]] && result=0 || result=1
	print_result "prune dry-run rejects a lone quote before scanning embedded exports" "$result"
	result=0
	output=$(HOME="$TEST_DIR/home" bash "$HELPER" prune-plaintext 2>&1) || result=$?
	[[ "$result" -ne 0 && "$(<"$file")" == "$before" ]] && result=0 || result=1
	print_result "prune rejects a lone quote without changing the multiline value" "$result"
	return 0
}

test_v2_isolated_xdg_gopass_fallback_and_diagnostic() {
	setup
	trap 'teardown' RETURN
	# Mock gopass that fails as uninitialized when XDG_DATA_HOME points inside runtimes/opencode-v2
	# without GOPASS_HOMEDIR, and succeeds when restored to caller XDG paths.
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
if [[ -z "${GOPASS_HOMEDIR:-}" && "${XDG_DATA_HOME:-}" == */runtimes/opencode-v2/* ]]; then
	printf 'password-store is not initialized\n' >&2
	exit 1
fi
case "${1:-}" in
ls)
	printf 'aidevops/V2_TEST_KEY\n'
	exit 0
	;;
show)
	printf 'v2-recovered-secret-value\n'
	exit 0
	;;
esac
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"

	local v2_root="$TEST_DIR/home/.aidevops/runtimes/opencode-v2"
	local output="" status=0
	output=$(env -u GOPASS_HOMEDIR -u OPENCODE_PURE -u AIDEVOPS_SANDBOXED \
		HOME="$TEST_DIR/home" \
		XDG_CONFIG_HOME="$v2_root/config" \
		XDG_DATA_HOME="$v2_root/data" \
		bash "$HELPER" V2_TEST_KEY -- bash -c '[[ "$V2_TEST_KEY" == "v2-recovered-secret-value" ]] && printf ok' 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == "ok" ]]; then
		print_result "secret-helper recovers gopass store hidden by V2 isolated XDG paths" 0
	else
		print_result "secret-helper recovers gopass store hidden by V2 isolated XDG paths" 1 "rc=$status out=$output"
	fi

	# Under OPENCODE_PURE=1, never escape isolated XDG; report store-not-initialized instead of GPG locked.
	status=0
	output=$(env -u GOPASS_HOMEDIR \
		HOME="$TEST_DIR/home" \
		OPENCODE_PURE=1 \
		XDG_CONFIG_HOME="$v2_root/config" \
		XDG_DATA_HOME="$v2_root/data" \
		bash "$HELPER" V2_TEST_KEY -- true 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"gopass store not initialized"* && "$output" != *"unlock GPG"* ]]; then
		print_result "uninitialized gopass under OPENCODE_PURE stays isolated and avoids misleading GPG locked error" 0
	else
		print_result "uninitialized gopass under OPENCODE_PURE stays isolated and avoids misleading GPG locked error" 1 "rc=$status out=$output"
	fi
	return 0
}

test_trusted_worker_divergent_caller_xdg_fallback_and_boundaries() {
	setup
	trap 'teardown' RETURN
	# Mock gopass that fails whenever XDG_DATA_HOME points at an isolated worker dir
	# without GOPASS_HOMEDIR, and succeeds once restored to caller XDG dirs.
	cat >"$TEST_DIR/bin/gopass" <<'EOF'
#!/usr/bin/env bash
if [[ -z "${GOPASS_HOMEDIR:-}" && "${XDG_DATA_HOME:-}" == */isolated-worker/* ]]; then
	printf 'password-store is not initialized\n' >&2
	exit 1
fi
case "${1:-}" in
ls)
	printf 'aidevops/WORKER_XDG_KEY\n'
	exit 0
	;;
show)
	printf 'worker-xdg-recovered-value\n'
	exit 0
	;;
esac
exit 1
EOF
	chmod +x "$TEST_DIR/bin/gopass"

	local iso_dir="$TEST_DIR/isolated-worker"
	mkdir -p "$iso_dir/config" "$iso_dir/data"
	local output="" status=0
	output=$(env -u GOPASS_HOMEDIR -u OPENCODE_PURE -u AIDEVOPS_SANDBOXED -u AIDEVOPS_PRIVATE_WORKLOAD \
		HOME="$TEST_DIR/home" \
		XDG_CONFIG_HOME="$iso_dir/config" \
		XDG_DATA_HOME="$iso_dir/data" \
		AIDEVOPS_CALLER_XDG_CONFIG_HOME="$TEST_DIR/home/.config" \
		AIDEVOPS_CALLER_XDG_DATA_HOME="$TEST_DIR/home/.local/share" \
		bash "$HELPER" WORKER_XDG_KEY -- bash -c '[[ "$WORKER_XDG_KEY" == "worker-xdg-recovered-value" ]] && printf ok' 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == "ok" ]]; then
		print_result "secret-helper recovers gopass for trusted workers with divergent AIDEVOPS_CALLER_XDG (GH#43139)" 0
	else
		print_result "secret-helper recovers gopass for trusted workers with divergent AIDEVOPS_CALLER_XDG (GH#43139)" 1 "rc=$status out=$output"
	fi

	# Private workload, sandboxed, and unhinted isolated XDG must stay fail-closed.
	local priv_rc=0 priv_out="" sbx_rc=0 sbx_out="" unhinted_rc=0 unhinted_out=""
	priv_out=$(env -u GOPASS_HOMEDIR -u OPENCODE_PURE -u AIDEVOPS_SANDBOXED \
		HOME="$TEST_DIR/home" \
		AIDEVOPS_PRIVATE_WORKLOAD=1 \
		XDG_CONFIG_HOME="$iso_dir/config" \
		XDG_DATA_HOME="$iso_dir/data" \
		AIDEVOPS_CALLER_XDG_CONFIG_HOME="$TEST_DIR/home/.config" \
		AIDEVOPS_CALLER_XDG_DATA_HOME="$TEST_DIR/home/.local/share" \
		bash "$HELPER" WORKER_XDG_KEY -- true 2>&1) || priv_rc=$?
	sbx_out=$(env -u GOPASS_HOMEDIR -u OPENCODE_PURE -u AIDEVOPS_PRIVATE_WORKLOAD \
		HOME="$TEST_DIR/home" \
		AIDEVOPS_SANDBOXED=true \
		XDG_CONFIG_HOME="$iso_dir/config" \
		XDG_DATA_HOME="$iso_dir/data" \
		AIDEVOPS_CALLER_XDG_CONFIG_HOME="$TEST_DIR/home/.config" \
		AIDEVOPS_CALLER_XDG_DATA_HOME="$TEST_DIR/home/.local/share" \
		bash "$HELPER" WORKER_XDG_KEY -- true 2>&1) || sbx_rc=$?
	unhinted_out=$(env -u GOPASS_HOMEDIR -u OPENCODE_PURE -u AIDEVOPS_SANDBOXED -u AIDEVOPS_PRIVATE_WORKLOAD \
		-u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME \
		HOME="$TEST_DIR/home" \
		XDG_CONFIG_HOME="$iso_dir/config" \
		XDG_DATA_HOME="$iso_dir/data" \
		bash "$HELPER" WORKER_XDG_KEY -- true 2>&1) || unhinted_rc=$?
	if [[ "$priv_rc" -eq 1 && "$priv_out" == *"gopass store not initialized"* &&
		"$sbx_rc" -eq 1 && "$sbx_out" == *"gopass store not initialized"* &&
		"$unhinted_rc" -eq 1 && "$unhinted_out" == *"gopass store not initialized"* ]]; then
		print_result "secret-helper blocks divergent-XDG fallback under private-workload, sandboxed, and unhinted isolation" 0
	else
		print_result "secret-helper blocks divergent-XDG fallback under private-workload, sandboxed, and unhinted isolation" 1 \
			"priv=($priv_rc)$priv_out sbx=($sbx_rc)$sbx_out unhinted=($unhinted_rc)$unhinted_out"
	fi
	return 0
}

main() {
	echo "Running secret-helper regression tests..."
	echo ""

	test_active_tenant_import_and_prune
	test_prune_refuses_unsafe_or_ambiguous_sources
	test_set_uses_provided_stdin_value
	test_multiline_set_file_and_stdin
	test_multiline_terminal_and_fallback
	test_credentials_read_unescapes_special_chars
	test_set_rejects_command_literal_input
	test_fallback_set_creates_credentials_store
	test_concurrent_fallback_sets_preserve_all_credentials
	test_tenant_loader_set_is_discoverable
	test_migrate_loader_moves_stranded_names
	test_run_redacts_sed_significant_literal_values
	test_run_skips_short_value_and_masks_long_value
	test_run_streams_safe_output_before_child_exit
	test_run_progresses_with_unread_stderr
	test_run_redacts_overlapping_secrets_split_across_writes
	test_run_fails_closed_when_redactor_cannot_start
	test_multiline_gopass_injection_preserves_embedded_newlines
	test_get_distinguishes_unreadable_from_missing
	test_check_unreadable_plaintext_is_not_absence
	test_specific_injection_fails_closed
	test_specific_injection_excludes_unrequested_fallback_secrets
	test_injection_preserves_trailing_equals
	test_empty_fallback_secret_fails_closed
	test_fallback_trims_trailing_whitespace_keeps_inner
	test_locked_injection_exits_bounded
	test_injection_retries_only_timeouts
	test_list_resolves_tenants_without_reading_values
	test_empty_gopass_namespace_uses_plaintext
	test_list_preserves_direct_credentials
	test_list_rejects_unsafe_tenant_files
	test_inventory_is_names_only_deterministic_json
	test_inventory_skips_nested_gopass_names
	test_inventory_rejects_malformed_gopass_name
	test_inventory_cleans_up_after_gopass_listing_failure
	test_inventory_requires_owner_only_credentials
	test_systemd_creds_round_trip
	test_v2_isolated_xdg_gopass_fallback_and_diagnostic
	test_trusted_worker_divergent_caller_xdg_fallback_and_boundaries

	echo ""
	echo "Tests run: $TESTS_RUN"
	echo "Passed:    $TESTS_PASSED"
	echo "Failed:    $TESTS_FAILED"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi

	return 0
}

main "$@"
