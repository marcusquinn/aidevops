#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-sandbox-passthrough-otel.sh — t2186 regression guard.
#
# Asserts that build_sandbox_passthrough_csv() includes OTEL_* env vars in
# the CSV so headless workers under sandbox can export OTLP traces.
#
# Production failure (Phase C of t2184 observability work):
#   Jaeger received zero traces from headless worker sessions even when
#   OTEL_EXPORTER_OTLP_ENDPOINT was set in the parent shell. Root cause:
#   sandbox-exec-helper.sh only passes through env vars whose name matches
#   the passthrough CSV built by build_sandbox_passthrough_csv(). The
#   whitelist covered AIDEVOPS_*, PULSE_*, GH_*, GITHUB_*, OPENAI_*,
#   ANTHROPIC_*, GOOGLE_*, OPENCODE_*, CLAUDE_*, XDG_*, RTK_*, VERIFY_*
#   (plus REAL_HOME, TMPDIR, TMP, TEMP) but NOT OTEL_*. Inside the
#   sandbox, opencode saw no OTEL env vars, never initialised its OTLP
#   exporter, and silently dropped all plugin span enrichment.
#
# Fix (t2186): add OTEL_* to the passthrough case in
# .agents/scripts/headless-runtime-lib.sh:build_sandbox_passthrough_csv().
#
# Tests (all run via the public `passthrough-csv` subcommand so we
# exercise the real CLI surface, not just the internal function):
#   1. OTEL_EXPORTER_OTLP_ENDPOINT set → present in CSV
#   2. OTEL_SERVICE_NAME set           → present in CSV
#   3. OTEL_TRACES_SAMPLER set         → present in CSV
#   4. Unrelated FOO_BAR set           → NOT present (allow-list guard)
#   5. Previously-covered prefix still works (AIDEVOPS_FOO) — regression guard
#   6. Canonical worker-origin env is passed through while legacy generic
#      headless markers are not required past the clean-env boundary.
#   7. Minimal worker identity crosses the sandbox without allowing arbitrary
#      WORKER_* variables.
#   8. GH#41900: sandbox-exec-helper.sh keeps the NixOS set-environment marker
#      only when the parent set it, so /etc/zshenv does not replace PATH.
#   9. GH#41904: worker-shell-which reports a tool the caller's PATH resolves
#      but a sandboxed worker's `$SHELL -c` cannot.
#
# Cross-references: t2184 (plugin duration_ms/metadata capture), t2177
# (OTEL enrichment module), GH#19648 (t2184 issue).

set -uo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1
HELPER="${SCRIPTS_DIR}/headless-runtime-helper.sh"

if [[ ! -x "$HELPER" ]]; then
	printf 'FATAL: helper not found or not executable: %s\n' "$HELPER" >&2
	exit 2
fi

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$1"
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2"
	fi
	return 0
}

# Invoke `passthrough-csv` with a deterministic env via `env -i` so the
# test outcome doesn't depend on the caller's real environment. PATH and
# HOME are preserved because the helper sources shared-constants.sh and
# needs them; everything else is set explicitly.
run_with_env() {
	env -i \
		PATH="$PATH" \
		HOME="$HOME" \
		TMPDIR="${TMPDIR:-/tmp}" \
		"$@"
	return $?
}

printf '%sRunning sandbox passthrough CSV tests (t2186)%s\n' "$TEST_BLUE" "$TEST_NC"

# -----------------------------------------------------------------------------
# Test 1 — OTEL_EXPORTER_OTLP_ENDPOINT is passed through
# -----------------------------------------------------------------------------
csv_out=$(run_with_env OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," == *",OTEL_EXPORTER_OTLP_ENDPOINT,"* ]]; then
	pass "OTEL_EXPORTER_OTLP_ENDPOINT present in passthrough CSV"
else
	fail "OTEL_EXPORTER_OTLP_ENDPOINT present in passthrough CSV" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 2 — OTEL_SERVICE_NAME is passed through
# -----------------------------------------------------------------------------
csv_out=$(run_with_env OTEL_SERVICE_NAME="opencode-test" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," == *",OTEL_SERVICE_NAME,"* ]]; then
	pass "OTEL_SERVICE_NAME present in passthrough CSV"
else
	fail "OTEL_SERVICE_NAME present in passthrough CSV" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 3 — OTEL_TRACES_SAMPLER is passed through
# -----------------------------------------------------------------------------
csv_out=$(run_with_env OTEL_TRACES_SAMPLER="always_on" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," == *",OTEL_TRACES_SAMPLER,"* ]]; then
	pass "OTEL_TRACES_SAMPLER present in passthrough CSV"
else
	fail "OTEL_TRACES_SAMPLER present in passthrough CSV" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 4 — Unrelated env var is NOT passed through (allow-list guard)
# -----------------------------------------------------------------------------
csv_out=$(run_with_env \
	OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318" \
	UNRELATED_FOO="bar_value" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," != *",UNRELATED_FOO,"* ]]; then
	pass "UNRELATED_FOO NOT leaked into passthrough CSV (allow-list intact)"
else
	fail "UNRELATED_FOO NOT leaked into passthrough CSV (allow-list intact)" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 5 — Previously-covered prefix (AIDEVOPS_*) still works (regression guard)
# -----------------------------------------------------------------------------
csv_out=$(run_with_env AIDEVOPS_TEST_SENTINEL="1" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," == *",AIDEVOPS_TEST_SENTINEL,"* ]]; then
	pass "AIDEVOPS_* prefix still in passthrough CSV (no regression)"
else
	fail "AIDEVOPS_* prefix still in passthrough CSV (no regression)" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 6 — Canonical worker-origin env crosses sandbox; legacy generic markers do not
# -----------------------------------------------------------------------------
csv_out=$(run_with_env \
	AIDEVOPS_SESSION_ORIGIN="worker" \
	AIDEVOPS_HEADLESS="true" \
	HEADLESS="1" \
	FULL_LOOP_HEADLESS="true" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

if [[ ",${csv_out}," == *",AIDEVOPS_SESSION_ORIGIN,"* ]] &&
	[[ ",${csv_out}," == *",AIDEVOPS_HEADLESS,"* ]] &&
	[[ ",${csv_out}," != *",HEADLESS,"* ]] &&
	[[ ",${csv_out}," != *",FULL_LOOP_HEADLESS,"* ]]; then
	pass "canonical worker-origin env passes through without broad legacy passthrough"
else
	fail "canonical worker-origin env passes through without broad legacy passthrough" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 7 — Minimal worker identity is available to sandboxed permission tooling
# -----------------------------------------------------------------------------
csv_out=$(run_with_env \
	WORKER_ISSUE_NUMBER="123" \
	WORKER_REPO_SLUG="owner/repo" \
	DISPATCH_REPO_SLUG="owner/repo" \
	WORKER_SESSION_KEY="issue-123" \
	WORKER_WORKTREE_PATH="/workspace/repo-123" \
	WORKER_GITHUB_LOGIN="worker-login" \
	WORKER_UNRELATED_SECRET="must-not-pass" \
	bash "$HELPER" passthrough-csv 2>/dev/null)

worker_identity_ok=1
for required_name in WORKER_ISSUE_NUMBER WORKER_REPO_SLUG DISPATCH_REPO_SLUG \
	WORKER_SESSION_KEY WORKER_WORKTREE_PATH WORKER_GITHUB_LOGIN; do
	if [[ ",${csv_out}," != *",${required_name},"* ]]; then
		worker_identity_ok=0
	fi
done
if [[ "$worker_identity_ok" -eq 1 ]] &&
	[[ ",${csv_out}," != *",WORKER_UNRELATED_SECRET,"* ]]; then
	pass "minimal worker identity passes without broad WORKER_* passthrough"
else
	fail "minimal worker identity passes without broad WORKER_* passthrough" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 8 — GH#41900: the NixOS set-environment marker survives the sandbox env -i
# only when the parent set it. Without it, NixOS /etc/zshenv re-sources
# set-environment and replaces the worker PATH (nvm node, ~/.local/bin lost).
# -----------------------------------------------------------------------------
SANDBOX_HELPER="${SCRIPTS_DIR}/sandbox-exec-helper.sh"
marker_set=$(run_with_env __NIXOS_SET_ENVIRONMENT_DONE=1 \
	bash "$SANDBOX_HELPER" run --timeout 30 printenv __NIXOS_SET_ENVIRONMENT_DONE 2>/dev/null)
marker_unset=$(run_with_env \
	bash "$SANDBOX_HELPER" run --timeout 30 printenv __NIXOS_SET_ENVIRONMENT_DONE 2>/dev/null)

if [[ "$marker_set" == "1" && -z "$marker_unset" ]]; then
	pass "NixOS set-environment marker passes through only when the parent set it"
else
	fail "NixOS set-environment marker passes through only when the parent set it" \
		"set=${marker_set:-<empty>} unset=${marker_unset:-<empty>}"
fi

# -----------------------------------------------------------------------------
# Test 9 — GH#41904: worker-shell-which compares the caller's PATH with a
# sandboxed worker's `$SHELL -c`. The fake shell replaces PATH unless the NixOS
# marker survived, as /etc/zshenv does, so the runner gates can defer before
# claim instead of each worker ending BLOCKED "no Node.js runtime".
# -----------------------------------------------------------------------------
parity_dir=$(mktemp -d "${TMPDIR:-/tmp}/worker-shell-parity.XXXXXX") || exit 1
trap 'rm -rf "$parity_dir"' EXIT
bash_bin=$(command -v bash)
mkdir -p "${parity_dir}/bin"
printf '#!/bin/sh\nexit 0\n' >"${parity_dir}/bin/parityprobe-tool"
# shellcheck disable=SC2016 # the fake shell expands these at run time.
printf '#!%s\n[[ -n "${__NIXOS_SET_ENVIRONMENT_DONE:-}" ]] || PATH=/usr/bin:/bin\nexec %s "$@"\n' \
	"$bash_bin" "$bash_bin" >"${parity_dir}/resetting-shell"
chmod +x "${parity_dir}/bin/parityprobe-tool" "${parity_dir}/resetting-shell"
parity_ok_rc=0
parity_missing_rc=0
parity_invalid_rc=0
run_with_env PATH="${parity_dir}/bin:${PATH}" SHELL="${parity_dir}/resetting-shell" __NIXOS_SET_ENVIRONMENT_DONE=1 \
	bash "$SANDBOX_HELPER" worker-shell-which parityprobe-tool >/dev/null 2>&1 || parity_ok_rc=$?
# GH#42867: marker absent, but a demonstrated recovery restores parity.
parity_recover_rc=0
run_with_env PATH="${parity_dir}/bin:${PATH}" SHELL="${parity_dir}/resetting-shell" \
	bash "$SANDBOX_HELPER" worker-shell-which parityprobe-tool >/dev/null 2>&1 || parity_recover_rc=$?
printf '#!%s\nPATH=/usr/bin:/bin\nexec %s "$@"\n' "$bash_bin" "$bash_bin" >"${parity_dir}/always-resetting-shell"
chmod +x "${parity_dir}/always-resetting-shell"
parity_missing=$(run_with_env PATH="${parity_dir}/bin:${PATH}" SHELL="${parity_dir}/always-resetting-shell" \
	bash "$SANDBOX_HELPER" worker-shell-which parityprobe-tool 2>/dev/null) || parity_missing_rc=$?
run_with_env bash "$SANDBOX_HELPER" worker-shell-which 'bad name;' >/dev/null 2>&1 || parity_invalid_rc=$?

if [[ "$parity_ok_rc" -eq 0 && "$parity_recover_rc" -eq 0 && "$parity_missing_rc" -eq 1 && "$parity_missing" == "parityprobe-tool" && "$parity_invalid_rc" -eq 2 ]]; then
	pass "worker-shell-which reports a tool the worker shell loses and rejects unsafe names"
else
	fail "worker-shell-which reports a tool the worker shell loses and rejects unsafe names" \
		"ok_rc=${parity_ok_rc} missing_rc=${parity_missing_rc} missing=${parity_missing:-<empty>} invalid_rc=${parity_invalid_rc}"
fi

# GH#42848: a tool the caller cannot resolve is not compared, so it must not
# read as verified parity (rc 3, not 0).
parity_skip_rc=0
run_with_env PATH="${parity_dir}/bin:${PATH}" SHELL="${parity_dir}/resetting-shell" \
	bash "$SANDBOX_HELPER" worker-shell-which no-such-parent-tool-42848 >/dev/null 2>&1 || parity_skip_rc=$?
if [[ "$parity_skip_rc" -eq 3 ]]; then
	pass "worker-shell-which does not report parity when the parent lacks the tool"
else
	fail "worker-shell-which does not report parity when the parent lacks the tool" "skip_rc=${parity_skip_rc}"
fi

# -----------------------------------------------------------------------------
# Test 10 — GH#43174: trusted workers receive the shared pnpm store paths
# (exact names only); other npm_config_* / PNPM_* names never cross.
# -----------------------------------------------------------------------------
pnpm_env=(PNPM_HOME="/opt/pnpm-test-home"
	npm_config_store_dir="/opt/pnpm-test-home/store"
	npm_config_registry="https://registry.example.invalid/"
	PNPM_EXTRA_SETTING="1")
csv_has_pnpm_store() {
	local csv="$1"
	[[ ",${csv}," == *",PNPM_HOME,"* || ",${csv}," == *",npm_config_store_dir,"* ]]
	return $?
}
csv_out=$(run_with_env "${pnpm_env[@]}" npm_config__authToken="placeholder-not-a-secret" \
	bash "$HELPER" passthrough-csv 2>/dev/null)
if [[ ",${csv_out}," == *",PNPM_HOME,"* ]] &&
	[[ ",${csv_out}," == *",npm_config_store_dir,"* ]] &&
	[[ ",${csv_out}," != *",npm_config__authToken,"* ]] &&
	[[ ",${csv_out}," != *",npm_config_registry,"* ]] &&
	[[ ",${csv_out}," != *",PNPM_EXTRA_SETTING,"* ]]; then
	pass "trusted worker passes PNPM_HOME and npm_config_store_dir by exact name only"
else
	fail "trusted worker passes PNPM_HOME and npm_config_store_dir by exact name only" \
		"got CSV: ${csv_out}"
fi

# -----------------------------------------------------------------------------
# Test 11 — GH#43174: pure, sandboxed and private invocations never inherit
# the host pnpm store paths.
# -----------------------------------------------------------------------------
pnpm_guard_failures=""
for guard_env in OPENCODE_PURE=1 AIDEVOPS_SANDBOXED=true AIDEVOPS_PRIVATE_WORKLOAD=1; do
	csv_out=$(run_with_env "${pnpm_env[@]}" "$guard_env" \
		bash "$HELPER" passthrough-csv 2>/dev/null)
	if csv_has_pnpm_store "$csv_out"; then
		pnpm_guard_failures+="${guard_env}=${csv_out}; "
	fi
done
if [[ -z "$pnpm_guard_failures" ]]; then
	pass "pure, sandboxed and private invocations exclude pnpm store paths"
else
	fail "pure, sandboxed and private invocations exclude pnpm store paths" \
		"$pnpm_guard_failures"
fi

# -----------------------------------------------------------------------------
# Test 12 — GH#43174: triage and model-replay roles never receive the host
# pnpm store paths. passthrough-csv only builds the worker role, so source the
# library directly (it sources standalone) for the role-specific allowlists.
# -----------------------------------------------------------------------------
RUNTIME_LIB="${SCRIPTS_DIR}/headless-runtime-lib.sh"
pnpm_role_failures=""
for role in triage model-replay; do
	for scoped_auth in 0 1; do
		# shellcheck disable=SC2016 # expanded by the child bash.
		csv_out=$(run_with_env "${pnpm_env[@]}" ROLE="$role" SCOPED_AUTH="$scoped_auth" LIB="$RUNTIME_LIB" \
			bash -c 'source "$LIB" || exit 1
				_headless_private_workload_enabled() { return 1; }
				build_sandbox_passthrough_csv openai "$ROLE" "$SCOPED_AUTH"' 2>/dev/null) || {
			pnpm_role_failures+="${role}/${scoped_auth}=source-failed; "
			continue
		}
		if csv_has_pnpm_store "$csv_out"; then
			pnpm_role_failures+="${role}/${scoped_auth}=${csv_out}; "
		fi
	done
done
if [[ -z "$pnpm_role_failures" ]]; then
	pass "triage and model-replay roles exclude pnpm store paths"
else
	fail "triage and model-replay roles exclude pnpm store paths" "$pnpm_role_failures"
fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
echo
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_NC"
	exit 0
else
	printf '%s%d / %d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_NC"
	exit 1
fi
