#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Commit Validators -- project auto-fix and typecheck execution
# =============================================================================
# Focused sub-library for full-loop-helper-commit.sh. The parent library owns
# project detection and changed-file classification; this module executes the
# selected validators and preserves the parent library's function API.
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-commit-validators.sh"
#
# Dependencies:
#   - full-loop-helper-commit.sh validator detection helpers
#   - shared-constants.sh (print_error, print_info)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_FULL_LOOP_COMMIT_VALIDATORS_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_COMMIT_VALIDATORS_LIB_LOADED=1
# shellcheck source=./project-node-runtime.sh
source "${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/project-node-runtime.sh"
_VALIDATOR_CAPTURE="$(cd "${BASH_SOURCE[0]%/*}" && pwd)/validator-capture.mjs"

# Baseline files may predate the test bootstrap. Use the current guard for
# direct provider reruns, not a module from the older checkout.
_validator_provider_rerun() {
	local arg=""
	[[ "$PWD" == */.agents/plugins/opencode-aidevops ]] || return 1
	for arg in "$@"; do
		case "$arg" in
		tests/test-oauth-pool-callback-server.mjs) continue ;;
		tests/test-*provider*.mjs | tests/test-*oauth*.mjs) return 0 ;;
		esac
	done
	return 1
}

# Every install/check, retry and base comparison gets a private home. Omitted
# XDG variables fall back to that HOME, including when a fixture changes it.
# The parent (git/gh) keeps its environment. Never spool unfiltered output.
_validator_run() (
	local limit="$1" log="$2" home="" concurrency="${AIDEVOPS_PLUGIN_TEST_CONCURRENCY:-}"
	shift 2
	local -a status=() clean=() guard=()
	umask 077
	# Source-context sockets require trusted ancestry and <104 bytes on
	# macOS. A nested snapshot HOME violates both constraints. The private
	# short home is per invocation and removed on exit, including timeout.
	if [[ "$PWD" == */.agents/plugins/opencode-aidevops ]]; then
		[[ "${HOME:-}" == /* && -O "$HOME" && ! -L "$HOME" ]] || return 125
		home=$(mktemp -d "${HOME%/}/.v.XXXXXX") || return 125
		trap 'rm -rf -- "${home:?}"' EXIT
	else
		home=$(mktemp -d "${log}.home.XXXXXX") || return 125
		# Resolve symlinked ancestors (macOS /var -> /private/var).
		home=$(cd "$home" && pwd -P) || return 125
	fi
	mkdir "$home/tmp" || return 1
	[[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=""
	clean=(env -i "HOME=$home" "TMPDIR=$home/tmp" "PATH=$PATH" "AIDEVOPS_VALIDATION_ROOT=$home"
		"AIDEVOPS_PLUGIN_TEST_CONCURRENCY=$concurrency" "LANG=en_US.UTF-8" "CI=true")
	if _validator_provider_rerun "$@"; then
		printf '#!/bin/sh\nexit 77\n' >"$home/curl" && chmod 700 "$home/curl" || return 125
		guard=("PATH=$home:$PATH" "NODE_OPTIONS=--import=\"${_VALIDATOR_CAPTURE%/*}/validator-deny-auth-network.mjs\"")
	fi
	timeout_sec "$limit" "${clean[@]}" ${guard[@]+"${guard[@]}"} "$@" 2>&1 |
		"${clean[@]}" node "$_VALIDATOR_CAPTURE" >"$log" 2>/dev/null
	status=("${PIPESTATUS[@]}")
	if [[ "${status[1]}" -ne 0 ]]; then
		print_error "[validators] diagnostic filter unavailable; output withheld"
		return 125
	fi
	[[ "${status[0]}" -eq 0 ]] || return "${status[0]}"
	return 0
)

_restore_validator_repo_root() {
	local repo_root="$1"
	local phase="$2"

	if [[ -z "$repo_root" || ! -d "$repo_root" ]]; then
		print_error "[validators] repository root disappeared during ${phase}: ${repo_root:-<unknown>}"
		print_error "[validators] refusing to run git amend from a missing working directory"
		return 1
	fi
	if ! cd "$repo_root" 2>/dev/null; then
		print_error "[validators] failed to restore repository root after ${phase}: $repo_root"
		return 1
	fi
	return 0
}

_validator_file_is_node_related() {
	local changed_file="$1"
	case "$changed_file" in
	package.json | package-lock.json | npm-shrinkwrap.json | pnpm-lock.yaml | pnpm-workspace.yaml | yarn.lock | bun.lock | bun.lockb | \
		*.js | *.jsx | *.mjs | *.cjs | *.ts | *.tsx | *.mts | *.cts | \
		*.eslintrc.* | eslint.config.* | tsconfig*.json | jsconfig*.json | prettier.config.* | .prettierrc*) return 0 ;;
	esac
	return 1
}

_validator_workspace_patterns() {
	# pnpm keeps its authoritative workspace declaration outside package.json.
	# Parse the standard block-list form without executing a package-manager script.
	# A settings-only pnpm-workspace.yaml (no packages: key) is valid for a
	# single-package pnpm project (GH#43809) and yields no workspace patterns.
	if [[ -f pnpm-workspace.yaml ]]; then
		local line="" pattern="" in_packages=0 count=0
		while IFS= read -r line || [[ -n "$line" ]]; do
			line="${line%$'\r'}"
			if [[ "$line" =~ ^packages:[[:space:]]*(#.*)?$ ]]; then
				in_packages=1
				continue
			elif [[ "$line" =~ ^packages:[[:space:]]*[^#[:space:]] ]]; then
				print_error "[validators] unsupported pnpm workspace packages declaration"
				return 1
			fi
			[[ "$in_packages" -eq 1 ]] || continue
			[[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
			if [[ "$line" =~ ^[[:space:]]+-[[:space:]]+(.+)$ ]]; then
				pattern="${BASH_REMATCH[1]}"
				pattern="${pattern%% #*}"
				pattern="${pattern%\"}"
				pattern="${pattern#\"}"
				pattern="${pattern%\'}"
				pattern="${pattern#\'}"
				[[ -n "$pattern" ]] || return 1
				printf '%s\n' "$pattern"
				count=$((count + 1))
			elif [[ "$line" != [[:space:]]* ]]; then
				break
			else
				print_error "[validators] unsupported pnpm workspace packages declaration"
				return 1
			fi
		done <pnpm-workspace.yaml
		if [[ "$in_packages" -eq 0 ]]; then
			return 0
		fi
		if [[ "$count" -eq 0 ]]; then
			print_error "[validators] pnpm-workspace.yaml has no supported package patterns"
			return 1
		fi
		return 0
	fi
	jq -r '.workspaces // empty | if type == "array" then .[] elif type == "object" then (.packages // [])[] else empty end' package.json 2>/dev/null
}

_validator_workspace_matches() {
	local scope="$1"
	local workspace_patterns="$2"
	local pattern="" included=1
	while IFS= read -r pattern; do
		# Workspace declarations are glob patterns (for example packages/*).
		# shellcheck disable=SC2053
		if [[ "$pattern" == '!'* ]]; then
			pattern=${pattern#!}
			# shellcheck disable=SC2053
			[[ "$scope" == $pattern ]] && return 1
		else
			# shellcheck disable=SC2053
			[[ -n "$pattern" && "$scope" == $pattern ]] && included=0
		fi
	done <<<"$workspace_patterns"
	return "$included"
}

_validator_all_workspace_scopes() {
	local workspace_patterns="$1"
	local manifest="" scope="" scopes=""
	# Root checks own shared changes and may already fan out across workspaces.
	# Do not repeat them per package or reject scriptless grouping packages.
	if _validator_package_has_check package.json; then
		printf '.\n'
		return 0
	fi
	while IFS= read -r manifest; do
		[[ "$manifest" == "package.json" ]] && continue
		scope=${manifest%/package.json}
		_validator_workspace_matches "$scope" "$workspace_patterns" || continue
		_validator_package_has_check "$manifest" || continue
		case $'\n'"$scopes"$'\n' in
		*$'\n'"$scope"$'\n'*) ;;
		*) scopes="${scopes}${scopes:+$'\n'}${scope}" ;;
		esac
	done < <(git ls-files '*package.json')
	if [[ -z "$scopes" ]]; then
		print_error "[validators] root/shared change requires broader checks, but no check-only workspace scripts are available"
		return 1
	fi
	printf '%s\n' "$scopes"
	return 0
}

# Print the package roots that own Node-related files in the complete PR range.
# A root/shared change selects root checks, or check-capable workspaces as fallback.
_validator_scopes() {
	local changed_files="" workspace_patterns="" changed_file=""
	local scope=""
	changed_files=$(_validator_changed_files) || return 1
	workspace_patterns=$(_validator_workspace_patterns) || return 1
	if [[ -z "$workspace_patterns" ]]; then
		printf '.\n'
		return 0
	fi
	local scopes=""
	while IFS= read -r changed_file; do
		_validator_file_is_node_related "$changed_file" || continue
		scope=${changed_file%/*}
		[[ "$scope" == "$changed_file" ]] && scope="."
		# Runtime-generated, ignored manifests do not own repository checks.
		while [[ "$scope" != "." ]] && { [[ ! -f "$scope/package.json" ]] || git check-ignore -q -- "$scope/package.json"; }; do
			if [[ "$scope" == */* ]]; then
				scope=${scope%/*}
			else
				scope="."
			fi
		done
		if [[ "$scope" == "." ]]; then
			_validator_all_workspace_scopes "$workspace_patterns"
			return $?
		fi
		if ! _validator_workspace_matches "$scope" "$workspace_patterns" && ! _validator_package_has_check "$scope/package.json"; then
			print_error "[validators] cannot map changed Node file to a declared workspace: $changed_file"
			print_error "[validators] add a package-level check script or correct package.json workspaces before publication"
			return 1
		fi
		case $'\n'"$scopes"$'\n' in
		*$'\n'"$scope"$'\n'*) ;;
		*) scopes="${scopes}${scopes:+$'\n'}${scope}" ;;
		esac
	done <<<"$changed_files"
	[[ -n "$scopes" ]] || return 1
	printf '%s\n' "$scopes"
	return 0
}

_validator_script_is_npm_placeholder() {
	local package_json="$1" script_name="$2" script_command=""
	script_command=$(jq -r --arg s "$script_name" '.scripts[$s] // empty' "$package_json" 2>/dev/null) || return 1
	[[ "$script_command" == 'echo "Error: no test specified" && exit 1' ]]
}

_validator_select_script() {
	local package_json="$1" phase="$2" script_name=""
	local candidates=""
	case "$phase" in
	format) candidates=$'format:check\ncheck:format\nprettier:check' ;;
	lint) candidates=$'lint:check\nlint' ;;
	typecheck) candidates=$'typecheck\ncheck:types\ntsc' ;;
	test) candidates='test' ;;
	esac
	while IFS= read -r script_name; do
		if jq -e --arg s "$script_name" '.scripts[$s] // empty' "$package_json" >/dev/null 2>&1; then
			_validator_script_is_npm_placeholder "$package_json" "$script_name" && continue
			printf '%s\n' "$script_name"
			return 0
		fi
	done <<<"$candidates"
	return 1
}

_validator_package_has_check() {
	local package_json="$1" phase=""
	for phase in format lint typecheck test; do
		_validator_select_script "$package_json" "$phase" >/dev/null && return 0
	done
	return 1
}

_validator_snapshot() {
	local prefix="$1"
	git diff --binary --no-ext-diff >"${prefix}.worktree" || return 1
	git diff --cached --binary --no-ext-diff >"${prefix}.index" || return 1
	return 0
}

_validator_state_unchanged() {
	local before="$1" after="$2" command_label="$3"
	if cmp -s "${before}.worktree" "${after}.worktree" && cmp -s "${before}.index" "${after}.index"; then
		return 0
	fi
	print_error "[validators] check-only command modified tracked files or index state: $command_label"
	print_error "[validators] changes were preserved but will not be staged or amended; inspect git status and configure a non-mutating check"
	git status --short >&2
	return 1
}

# GH#40064: a validator TIMEOUT is an environment outcome, not a check result.
# When the PR base branch already requires a status check for the same phase,
# that merge gate decides instead of a saturated local host. Set per run by
# _run_project_validators; read by commit-and-pr PR metadata.
FULL_LOOP_VALIDATOR_DEFERRALS=""
# GH#40322: plugin tests that failed in the full suite and then passed on a
# serialized rerun. Set and read the same way as the deferrals above.
FULL_LOOP_VALIDATOR_FLAKY=""
# GH#40892: failed test files that also fail on the PR base commit.
FULL_LOOP_VALIDATOR_PREEXISTING=""

# Print the PR base branch's required status-check contexts, one per line.
# One lookup per validator run, shared by scope subshells via snapshot_dir.
# Rulesets and classic protection are unioned: a context from either source is
# genuine merge-gate evidence. Returns 1 when neither source can be read.
_validator_required_contexts() {
	local snapshot_dir="$1"
	local cache="${snapshot_dir}/required-contexts" failed="${snapshot_dir}/required-contexts.failed"
	local slug="${repo:-}" base="" origin_url="" rules="" classic="" sources=0 line=""
	if [[ -f "$cache" ]]; then
		while IFS= read -r line; do printf '%s\n' "$line"; done <"$cache"
		return 0
	fi
	[[ -f "$failed" ]] && return 1
	if [[ "$slug" != */* ]]; then
		origin_url=$(git remote get-url origin 2>/dev/null) || origin_url=""
		slug=$(printf '%s\n' "$origin_url" | sed -E 's#\.git$##; s#^.*[:/]([^/:]+/[^/]+)$#\1#')
	fi
	base=$(_resolve_pr_base_branch origin 2>/dev/null) || base=""
	if [[ "$slug" != */* || -z "$base" ]] || ! command -v gh >/dev/null 2>&1; then
		: >"$failed"
		return 1
	fi
	if rules=$(gh api "repos/${slug}/rules/branches/${base}" \
		--jq '.[] | select(.type == "required_status_checks") | (.parameters.required_status_checks // [])[] | (.context // empty)' 2>/dev/null); then
		sources=$((sources + 1))
	fi
	if classic=$(gh api "repos/${slug}/branches/${base}" \
		--jq '(.protection.required_status_checks.contexts // [])[]' 2>/dev/null); then
		sources=$((sources + 1))
	fi
	if [[ "$sources" -eq 0 ]]; then
		: >"$failed"
		return 1
	fi
	printf '%s\n%s\n' "$rules" "$classic" | awk 'NF && !seen[$0]++' >"$cache" || return 1
	printf '%s\n' "$base" >"${snapshot_dir}/required-base"
	while IFS= read -r line; do printf '%s\n' "$line"; done <"$cache"
	return 0
}

# Print the first required context that names a validator phase. Contexts are
# split into lowercase words; a deny-word marks checks for other languages or
# test classes (Markdown Lint, E2E Tests, Commit Lint), which never match.
_validator_phase_required_context() {
	local phase="$1" contexts="$2" context="" words="" word="" matched=0 denied=0
	while IFS= read -r context; do
		[[ -n "$context" ]] || continue
		words=$(printf '%s' "$context" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' ' ')
		matched=0
		denied=0
		for word in $words; do
			case "$word" in
			markdown | md | shell | shellcheck | yaml | yml | docs | commit | commitlint | e2e | playwright | smoke) denied=1 ;;
			esac
			case "${phase}:${word}" in
			format:format | format:formatting | format:prettier | format:fmt | \
				lint:lint | lint:linting | lint:eslint | lint:biome | \
				typecheck:typecheck | typecheck:types | typecheck:type | typecheck:tsc | typecheck:typescript | \
				test:test | test:tests | test:unit | test:vitest | test:jest) matched=1 ;;
			esac
		done
		if [[ "$matched" -eq 1 && "$denied" -eq 0 ]]; then
			printf '%s\n' "$context"
			return 0
		fi
	done <<<"$contexts"
	return 1
}

# Defer one phase to its required CI check. Returns 1 (caller keeps blocking)
# when no required context can be read or none names the phase.
_validator_defer_to_required_ci() {
	local phase="$1" command_label="$2" snapshot_dir="$3" why="$4"
	local contexts="" context="" base=""
	contexts=$(_validator_required_contexts "$snapshot_dir") || return 1
	context=$(_validator_phase_required_context "$phase" "$contexts") || return 1
	base=$(<"${snapshot_dir}/required-base") || base="the PR base"
	print_warning "[validators] DEFERRED ${command_label}: ${why}; required CI check '${context}' on ${base} gates the merge"
	printf '%s → %s\n' "$command_label" "$context" >>"${snapshot_dir}/deferred" || return 1
	return 0
}

# A linked worktree has no ignored dependencies. Only npm lockfile scopes can
# be safely bootstrapped with npm ci; other managers retain their own policy.
# Args: $1=pm $2=scope $3=timeout $4=snapshot dir $5=scope label.
_validator_install_scope_deps() {
	local pm="$1" scope="$2" t="$3" snapshot_dir="$4" scope_label="$5"
	if [[ "$pm" == "npm" && -f "$scope/package-lock.json" ]] &&
		{ [[ ! -d "$scope/node_modules" || ! -f "$scope/node_modules/.package-lock.json" ]] ||
			[[ "$scope/package-lock.json" -nt "$scope/node_modules/.package-lock.json" ]]; }; then
		print_info "[validators] installing locked dependencies for ${scope_label}"
		local install_rc=0
		(
			cd "$scope" || exit 1
			_validator_run "$t" "${snapshot_dir}/install.log" npm ci --ignore-scripts --no-audit --no-fund
		) || install_rc=$?
		if [[ "$install_rc" -ne 0 ]]; then
			print_error "[validators] ENVIRONMENT FAILURE (exit ${install_rc}): npm ci (${scope_label})"
			[[ "$install_rc" -eq 124 ]] && _validator_timeout_remedy
			tail -20 "${snapshot_dir}/install.log" >&2
			return 1
		fi
	fi
	return 0
}

_run_scoped_node_checks() {
	local pm="$1" scope="$2" t="$3" snapshot_dir="$4"
	local package_json="package.json" scope_label="repository root"
	local node_bin="" node_rc=0
	node_bin=$(_project_node_bin "$PWD" "$scope") || node_rc=$?
	[[ "$node_rc" -eq 1 ]] && return 1
	# The selected bin takes precedence over package-manager shims that may
	# dispatch through /usr/bin/env node; keep it local to this scoped check.
	[[ -n "$node_bin" ]] && export PATH="${node_bin}:$PATH"
	if [[ "$scope" != "." ]]; then
		package_json="$scope/package.json"
		scope_label="$scope"
	fi
	_validator_install_scope_deps "$pm" "$scope" "$t" "$snapshot_dir" "$scope_label" || return 1
	local phase="" script_name="" check_count=0 command_rc=0 check_index=0 deferring=0 phase_timeout="" plugin_tests=0
	for phase in format lint typecheck test; do
		script_name=$(_validator_select_script "$package_json" "$phase") || continue
		check_count=$((check_count + 1))
		check_index=$((check_index + 1))
		# After a timeout under this host's load, later phases that CI also
		# requires would most likely time out too; leave them to that gate.
		if [[ "$deferring" -eq 1 ]] &&
			_validator_defer_to_required_ci "$phase" "$pm run $script_name ($scope_label)" "$snapshot_dir" \
				"not run after an earlier timeout in this scope"; then
			continue
		fi
		phase_timeout="$t"
		plugin_tests=0
		# Callers run this function in a per-scope subshell and test is its
		# last phase, so the selected concurrency reaches no other scope.
		if [[ "$phase" == "test" ]] && jq -e '.name == "opencode-aidevops"' "$package_json" >/dev/null 2>&1; then
			plugin_tests=1
			_validator_plugin_test_concurrency
			phase_timeout=$(_validator_plugin_test_timeout "$t")
			if [[ "$phase_timeout" != "$t" ]]; then
				print_info "[validators] serialized plugin tests: timeout ${phase_timeout}s (validator timeout ${t}s)"
			fi
		fi
		print_info "[validators] scope=${scope_label} reason=$([[ "$scope" == "." ]] && printf 'root-or-shared-change' || printf 'affected-workspace') command=$pm run $script_name"
		_validator_snapshot "${snapshot_dir}/before-${check_index}" || return 1
		command_rc=0
		(
			cd "$scope" || exit 1
			_validator_run "$phase_timeout" "${snapshot_dir}/command-${check_index}.log" "$pm" run "$script_name"
		) || command_rc=$?
		_restore_validator_repo_root "$(git rev-parse --show-toplevel 2>/dev/null)" "$script_name" || return 1
		_validator_snapshot "${snapshot_dir}/after-${check_index}" || return 1
		_validator_state_unchanged "${snapshot_dir}/before-${check_index}" "${snapshot_dir}/after-${check_index}" "$pm run $script_name ($scope_label)" || return 1
		if [[ "$command_rc" -eq 124 ]]; then
			if _validator_defer_to_required_ci "$phase" "$pm run $script_name ($scope_label)" "$snapshot_dir" \
				"local TIMEOUT after ${phase_timeout}s"; then
				deferring=1
				continue
			fi
			print_error "[validators] TIMEOUT after ${phase_timeout}s: $pm run $script_name ($scope_label)"
			_validator_timeout_remedy
			return 1
		elif [[ "$command_rc" -ne 0 ]]; then
			if [[ "$plugin_tests" -eq 1 ]] && _validator_rerun_flaky_plugin_tests "$scope" "$phase_timeout" \
				"$snapshot_dir" "$check_index" "$pm run $script_name ($scope_label)"; then
				continue
			fi
			# GH#40892: a test failure that also reproduces on the PR base is not
			# caused by this change; remote CI remains the required gate.
			if [[ "$phase" == "test" ]] && _validator_baseline_reproduces "$scope" "$phase_timeout" \
				"$snapshot_dir" "$check_index" "$pm run $script_name ($scope_label)" "$pm" "$script_name"; then
				continue
			fi
			print_error "[validators] CHECK FAILED (exit ${command_rc}): $pm run $script_name ($scope_label)"
			_validator_print_failure_log "${snapshot_dir}/command-${check_index}.log"
			return 1
		fi
	done
	if [[ "$check_count" -eq 0 ]]; then
		print_error "[validators] NO SCOPED CHECKS AVAILABLE for ${scope_label}"
		print_error "[validators] configure lint, typecheck, or a check-only format script in ${package_json}"
		return 1
	fi
	return 0
}

# The snapshot directory is deleted after a failure, and Node's test runner
# prints a failing file's assertion above its summary, so `tail -20` alone can
# leave only "test failed" (GH#39068). Retain the sanitized log, then print failure
# records before the tail.
_validator_print_failure_log() {
	local log_file="$1"
	local keep_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/validator-logs"
	local kept_log="" excerpt=""
	if (umask 077 && mkdir -p "$keep_dir") 2>/dev/null && [[ ! -L "$keep_dir" && -O "$keep_dir" ]] &&
		chmod 700 "$keep_dir" &&
		kept_log=$(mktemp "${keep_dir}/check-failed.XXXXXX" 2>/dev/null); then
		if cp "$log_file" "$kept_log" 2>/dev/null && chmod 600 "$kept_log"; then
			print_error "[validators] sanitized log retained: ${kept_log}"
		else
			rm -f "$kept_log"
		fi
	fi
	# Failure records first, so handled "Error:" lines from passing tests cannot
	# consume the match limit; wide context keeps a TAP error block. awk caps the
	# output without closing the pipe early under pipefail.
	excerpt=$(grep -n -E -m 8 -A 20 '^[[:space:]]*(not ok [0-9]+|AssertionError( \[[A-Z_]+\])?:)|failing tests:' "$log_file" 2>/dev/null | awk 'NR <= 120') || excerpt=""
	if [[ -z "$excerpt" ]]; then
		excerpt=$(grep -n -E -m 8 -A 6 '^[[:space:]]*[A-Za-z]*Error( \[[A-Z_]+\])?:' "$log_file" 2>/dev/null | awk 'NR <= 60') || excerpt=""
	fi
	if [[ -n "$excerpt" ]]; then
		print_error "[validators] failure details (error headlines with line numbers):"
		printf '%s\n' "$excerpt" >&2
		print_error "[validators] log tail:"
	fi
	tail -20 "$log_file" >&2
	return 0
}

# GH#40322: on a host loaded far beyond its CPUs, plugin timing tests can fail
# at random in the full suite (GH#40309). As for affected script suites
# (workflows/full-loop.md "flaky"), rerun only the failed tests, serialized, up
# to twice. Tests that pass are reported as flaky and do not block; a repeat
# failure, an unattributable failure, or more than 10 failed tests still blocks.
# Args: $1=scope $2=phase timeout $3=snapshot dir $4=check index $5=label.
_validator_rerun_flaky_plugin_tests() {
	local scope="$1" t="$2" snapshot_dir="$3" check_index="$4" command_label="$5"
	local names_file="${snapshot_dir}/flaky-names-${check_index}" files_file="${snapshot_dir}/flaky-files-${check_index}"
	local name="" file="" attempt=0 rerun_rc=0 rerun_log="" rerun_timeout="$t" count=0
	if ! _validator_failed_plugin_tests "$scope" "${snapshot_dir}/command-${check_index}.log" "$names_file" "$files_file"; then
		print_info "[validators] failure is not attributable to at most 10 named plugin tests; not rerunning"
		return 1
	fi
	local -a patterns=() files=()
	while IFS= read -r name; do
		patterns+=("--test-name-pattern=$(_validator_regex_escape "$name")")
	done <"$names_file"
	while IFS= read -r file; do files+=("$file"); done <"$files_file"
	count="${#patterns[@]}"
	[[ "$rerun_timeout" -gt 600 ]] && rerun_timeout=600
	for attempt in 1 2; do
		rerun_log="${snapshot_dir}/flaky-rerun-${check_index}-${attempt}.log"
		print_info "[validators] rerunning ${count} failed plugin test(s) serialized (attempt ${attempt}/2)"
		rerun_rc=0
		(
			cd "$scope" || exit 1
			_validator_run "$rerun_timeout" "$rerun_log" node --test --test-concurrency=1 --test-reporter=spec "${patterns[@]}" "${files[@]}"
		) || rerun_rc=$?
		_validator_snapshot "${snapshot_dir}/after-rerun-${check_index}" || return 1
		_validator_state_unchanged "${snapshot_dir}/before-${check_index}" "${snapshot_dir}/after-rerun-${check_index}" \
			"serialized rerun of ${command_label}" || return 1
		if [[ "$rerun_rc" -eq 0 ]] && _validator_rerun_passed_all "$names_file" "$rerun_log"; then
			name=$(awk 'NR > 1 { printf " | " } { printf "%s", $0 }' "$names_file") || name="(names unavailable)"
			print_warning "[validators] FLAKY (not blocking): ${count} plugin test(s) failed in the full suite and passed on serialized rerun ${attempt}: ${name}"
			printf '%s: %s\n' "$command_label" "$name" >>"${snapshot_dir}/flaky" || return 1
			return 0
		fi
		[[ "$rerun_rc" -eq 124 ]] && break
	done
	print_error "[validators] ${count} failed plugin test(s) failed again on serialized rerun (exit ${rerun_rc}); blocking"
	tail -20 "$rerun_log" >&2
	return 1
}

# Write the failed test names and their test files from a Node spec-reporter
# log. A location may be a helper module that only registers tests when another
# file calls it, so the files that import a location are rerun too. Returns 1
# when the failure cannot be attributed to 1-10 named tests under tests/.
# Args: $1=scope $2=log $3=names output $4=files output.
_validator_failed_plugin_tests() {
	local scope="$1" log_file="$2" names_file="$3" files_file="$4"
	local records="" kind="" value="" names=0 locations=0 abs_scope="" real_scope="" candidate=""
	records=$(awk '
		/✖ failing tests:/ { section = 1; next }
		!section { next }
		/^test at / { loc = $0; sub(/^test at /, "", loc); sub(/:[0-9]+:[0-9]+$/, "", loc); print "F\t" loc; next }
		/^✖ / { name = $0; sub(/^✖ /, "", name); sub(/ \([0-9.]+ms\)$/, "", name); print "N\t" name }
	' "$log_file") || return 1
	abs_scope=$(cd "$scope" && pwd) || return 1
	real_scope=$(cd "$scope" && pwd -P) || return 1
	: >"$names_file" || return 1
	: >"${files_file}.locations" || return 1
	while IFS=$'\t' read -r kind value; do
		case "$kind" in
		N)
			# A file-level failure is named by its path; a name filter cannot
			# rerun it, and the file record would pass with no tests run.
			[[ "$value" != *.mjs ]] || return 1
			names=$((names + 1))
			printf '%s\n' "$value" >>"$names_file"
			;;
		F)
			locations=$((locations + 1))
			value="${value#file://}"
			value="${value#"${real_scope}"/}"
			value="${value#"${abs_scope}"/}"
			[[ "$value" == tests/*.mjs && "$value" != *..* && -f "${scope}/${value}" ]] || return 1
			printf '%s\n' "$value" >>"${files_file}.locations"
			;;
		esac
	done <<<"$records"
	[[ "$names" -ge 1 && "$names" -le 10 && "$names" -eq "$locations" ]] || return 1
	awk '!seen[$0]++' "$names_file" >"${names_file}.unique" || return 1
	mv "${names_file}.unique" "$names_file" || return 1
	while IFS= read -r value; do
		printf '%s\n' "$value"
		for candidate in "${scope}"/tests/*.mjs; do
			if [[ -f "$candidate" ]] && grep -q -F -- "${value##*/}" "$candidate"; then
				printf '%s\n' "${candidate#"${scope}"/}"
			fi
		done
	done <"${files_file}.locations" | awk '!seen[$0]++' >"$files_file" || return 1
	[[ -s "$files_file" ]] || return 1
	return 0
}

# GH#40892: write the failed test files (relative to the scope) named in a Node
# spec log, one per line. Returns 1 unless 1-10 existing files are named.
# Args: $1=scope $2=log $3=output file.
_validator_failed_test_files() {
	local scope="$1" log_file="$2" out_file="$3"
	local raw="" kind="" value="" abs_scope="" real_scope="" count=0
	local section_names=0 section_locs=0 top_files=0 fail_total=0 expected=0
	abs_scope=$(cd "$scope" && pwd) || return 1
	real_scope=$(cd "$scope" && pwd -P) || return 1
	: >"$out_file" || return 1
	# S = reported fail count, N/F = failing-section names/locations, T = top-level file failures.
	raw=$(awk '
		/^[[:space:]]*ℹ fail [0-9]+/ { v = $0; sub(/^[[:space:]]*ℹ fail /, "", v); print "S\t" v; next }
		/✖ failing tests:/ { section = 1; next }
		section && /^test at / { v = $0; sub(/^test at /, "", v); sub(/:[0-9]+:[0-9]+$/, "", v); print "F\t" v; next }
		section && /^✖ / { print "N\t-"; next }
		!section && /^[[:space:]]*✖ [^ ]+\.(mjs|cjs|js|ts) \(/ { v = $0; sub(/^[[:space:]]*✖ /, "", v); sub(/ \(.*$/, "", v); print "T\t" v }
	' "$log_file") || return 1
	# Every reported failure must be attributed to a file; unnamed ones block.
	while IFS=$'\t' read -r kind value; do
		case "$kind" in
		S) fail_total="$value" ;;
		N) section_names=$((section_names + 1)) ;;
		F) section_locs=$((section_locs + 1)) ;;
		T) top_files=$((top_files + 1)) ;;
		esac
	done <<<"$raw"
	if [[ "$section_locs" -gt 0 ]]; then
		expected="$section_locs"
		[[ "$section_names" -eq "$section_locs" ]] || return 1
	else
		expected="$top_files"
	fi
	[[ "$fail_total" -ge 1 && "$fail_total" -eq "$expected" ]] || return 1
	while IFS=$'\t' read -r kind value; do
		[[ "$kind" == F || ( "$section_locs" -eq 0 && "$kind" == T ) ]] || continue
		[[ -n "$value" ]] || continue
		value="${value#file://}"
		value="${value#"${real_scope}"/}"
		value="${value#"${abs_scope}"/}"
		[[ "$value" != /* && "$value" != *..* && -f "${scope}/${value}" ]] || return 1
		printf '%s\n' "$value" >>"$out_file"
	done <<<"$raw"
	awk '!seen[$0]++' "$out_file" >"${out_file}.unique" || return 1
	mv "${out_file}.unique" "$out_file" || return 1
	count=$(awk 'END { print NR }' "$out_file") || return 1
	[[ "$count" -ge 1 && "$count" -le 10 ]] || return 1
	return 0
}

# Print the first error-looking line of a log, for head/base comparison.
_validator_failure_headline() {
	local log_file="$1" line=""
	line=$(grep -m 1 -E '(Error( \[[A-Z_]+\])?:|^[[:space:]]*(not ok [0-9]+|✖) )' "$log_file" 2>/dev/null) || line="(no headline)"
	printf '%s\n' "${line#"${line%%[![:space:]]*}"}"
	return 0
}

# Remove the disposable base worktree and its Git registration.
_validator_remove_base_worktree() {
	local base_dir="$1"
	git worktree remove --force "$base_dir" >/dev/null 2>&1 || rm -rf "$base_dir"
	git worktree prune >/dev/null 2>&1
	return 0
}

# True when every file in $2 (one per line) is matched by a glob of the plain
# `node --test` segment $1, expanded inside scope dir $3. A file run by a later
# chained command (for example tests/bun/*.mjs) is never matched, because `*`
# does not cross directories under pathname expansion.
# Args: $1=node segment $2=files file $3=scope dir.
_validator_files_in_node_segment() {
	local segment="$1" files_file="$2" scope="$3" token="" file="" ok=0
	local -a tokens=() matched=()
	read -r -a tokens <<<"${segment#node --test}"
	for token in "${tokens[@]}"; do
		[[ "$token" == -* ]] && continue
		while IFS= read -r file; do matched+=("$file"); done < <(cd "$scope" 2>/dev/null && compgen -G "$token")
	done
	while IFS= read -r file; do
		ok=0
		for token in ${matched[@]+"${matched[@]}"}; do
			[[ "$token" == "$file" ]] && { ok=1; break; }
		done
		[[ "$ok" -eq 1 ]] || return 1
	done <"$files_file"
	return 0
}

# True when the package's test script is a plain `node --test` invocation,
# optionally followed by `&& <other command>` (GH#41568): the chain stops at a
# failing node segment, so named failed files must all belong to that segment.
# Args: $1=package.json $2=script name $3=scope dir and $4=failed files file (chained only).
_validator_test_script_reproducible() {
	local package_json="$1" script_name="$2" scope="${3:-}" files_file="${4:-}" cmd="" segment="" chained=0
	cmd=$(jq -r --arg s "$script_name" '.scripts[$s] // ""' "$package_json" 2>/dev/null) || return 1
	# shellcheck disable=SC2016
	cmd="${cmd//'${AIDEVOPS_PLUGIN_TEST_CONCURRENCY:+--test-concurrency=$AIDEVOPS_PLUGIN_TEST_CONCURRENCY}'/}"
	segment="$cmd"
	if [[ "$cmd" == *" && "* ]]; then
		segment="${cmd%% && *}"
		chained=1
	fi
	case "$segment" in
	"node --test"*) ;;
	*) return 1 ;;
	esac
	case "$segment" in
	*--import* | *--require* | *" -r "* | *--loader* | *--env-file* | *NODE_OPTIONS* | *"&"* | *";"* | *"|"* | *"<"* | *">"* | *'$'* | *'`'*) return 1 ;;
	esac
	if [[ "$chained" -eq 1 ]]; then
		[[ -n "$scope" && -f "$files_file" ]] || return 1
		_validator_files_in_node_segment "$segment" "$files_file" "$scope" || return 1
	fi
	return 0
}

# Install locked dependencies at the base: scope npm lockfile, root npm
# lockfile, or scope/root bun.lock (for lockfile-less scopes inside bun-locked
# repos such as .agents/scripts, GH#42111). A lockfile-less scope with no HEAD
# node_modules needs no install; anything else blocks (return 1).
# Args: $1=pm $2=base dir $3=scope $4=timeout $5=log file.
_validator_install_base_deps() {
	local pm="$1" base_dir="$2" scope="$3" t="$4" log_file="$5" dir="" installer="npm"
	[[ "$pm" == "npm" ]] || return 1
	if [[ -f "${base_dir}/${scope}/package-lock.json" ]]; then
		dir="${base_dir}/${scope}"
	elif [[ -f "${base_dir}/package-lock.json" ]]; then
		dir="$base_dir"
	elif [[ -f "${base_dir}/${scope}/bun.lock" ]]; then
		dir="${base_dir}/${scope}"
		installer="bun"
	elif [[ -f "${base_dir}/bun.lock" && ("$scope" == "." || ! -d "${scope}/node_modules") ]]; then
		dir="$base_dir"
		installer="bun"
	elif [[ ! -d "${scope}/node_modules" && ! -d "node_modules" ]]; then
		return 0
	else
		return 1
	fi
	if [[ "$installer" == "bun" ]]; then
		local bun_bin
		# shellcheck source=js-runtime-lib.sh
		source "${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/js-runtime-lib.sh"
		bun_bin=$(require_bun 2>/dev/null) || return 1
		(cd "$dir" || exit 1; _validator_run "$t" "$log_file" "$bun_bin" install --frozen-lockfile --ignore-scripts) || return 1
		return 0
	fi
	(cd "$dir" || exit 1; _validator_run "$t" "$log_file" npm ci --ignore-scripts --no-audit --no-fund) || return 1
	return 0
}

# GH#40892: rerun the failed test files at the PR base in a disposable detached
# worktree. When every file also fails there, record it as pre-existing and
# return 0 (not blocking). Any file that passes on base, is missing there, is
# edited by this change, or a base timeout/setup error returns 1 (block).
# Args: $1=scope $2=timeout $3=snapshot dir $4=check index $5=label $6=pm $7=script.
_validator_baseline_reproduces() {
	local scope="$1" t="$2" snapshot_dir="$3" check_index="$4" command_label="$5" pm="$6" script_name="$7"
	local files_file="${snapshot_dir}/preexisting-files-${check_index}"
	local base_branch="" base_sha="" short_sha="" base_dir="${snapshot_dir}/base-${check_index}"
	local file="" base_log="" rc=0 result=1 names="" added=0
	local -a files=()
	if ! _validator_failed_test_files "$scope" "${snapshot_dir}/command-${check_index}.log" "$files_file"; then
		print_info "[validators] failure is not attributable to at most 10 named test files; not checking the PR base"
		return 1
	fi
	while IFS= read -r file; do files+=("$file"); done <"$files_file"
	base_branch=$(_resolve_pr_base_branch origin 2>/dev/null) || base_branch=""
	[[ -n "$base_branch" ]] || return 1
	base_sha=$(git merge-base HEAD "origin/${base_branch}" 2>/dev/null) || return 1
	short_sha=$(git rev-parse --short "$base_sha" 2>/dev/null) || return 1
	# A PR that edits a failing test must make it pass.
	for file in "${files[@]}"; do
		if [[ -n "$(git diff --name-only "$base_sha" -- "${scope}/${file}" 2>/dev/null)" ]]; then
			print_info "[validators] failed test is modified by this change (${file}); blocking"
			return 1
		fi
	done
	# Only a plain `node --test` script can be reproduced file by file; any
	# preload, loader, env file or shell logic in the runner could differ.
	if ! _validator_test_script_reproducible "${scope}/package.json" "$script_name" "$scope" "$files_file"; then
		print_info "[validators] test script is not a plain node --test run; not checking the PR base"
		return 1
	fi
	local previous_traps=""
	previous_traps=$(trap -p INT TERM HUP)
	# shellcheck disable=SC2064
	trap "_validator_remove_base_worktree '${base_dir}'; exit 130" INT TERM HUP
	if git worktree add --detach "$base_dir" "$base_sha" >"${snapshot_dir}/base-add-${check_index}.log" 2>&1; then
		print_info "[validators] rerunning ${#files[@]} failed test file(s) on PR base ${short_sha}"
		result=0
		_validator_install_base_deps "$pm" "$base_dir" "$scope" "$t" "${snapshot_dir}/base-install-${check_index}.log" || result=1
		for file in "${files[@]}"; do
			[[ "$result" -eq 0 && -f "${base_dir}/${scope}/${file}" ]] || { result=1; break; }
			base_log="${snapshot_dir}/base-run-${check_index}-$((added + 1)).log"
			added=$((added + 1))
			rc=0
			(
				cd "${base_dir}/${scope}" || exit 1
				_validator_run "$t" "$base_log" node --test --test-concurrency=1 --test-reporter=spec "$file"
			) || rc=$?
			# Only exit 1 is a failed test; pass, timeout, launch and signal errors block.
			if [[ "$rc" -ne 1 ]]; then
				result=1
				break
			fi
			print_info "[validators] base ${short_sha} failure for ${file}: $(_validator_failure_headline "$base_log")"
			print_info "[validators] head failure headline: $(_validator_failure_headline "${snapshot_dir}/command-${check_index}.log")"
			names="${names}${names:+, }${file} (pre-existing on ${short_sha})"
		done
	fi
	_validator_remove_base_worktree "$base_dir"
	trap - INT TERM HUP
	[[ -z "$previous_traps" ]] || eval "$previous_traps"
	if [[ "$result" -ne 0 ]]; then
		return 1
	fi
	print_warning "[validators] PRE-EXISTING (not blocking): failed on PR base ${short_sha} too: ${names}"
	printf '%s: %s\n' "$command_label" "$names" >>"${snapshot_dir}/preexisting" || return 1
	return 0
}

# Escape a test name for Node's --test-name-pattern, which builds a RegExp.
_validator_regex_escape() {
	local text="$1"
	printf '%s' "$text" | sed -e 's/[][\\.^$|?*+(){}/]/\\&/g'
	return 0
}

# A name filter that matches nothing also exits 0, so require a passing record
# for every failed name before counting a rerun as passed.
_validator_rerun_passed_all() {
	local names_file="$1" rerun_log="$2" name="" line="" found=0
	while IFS= read -r name; do
		found=0
		while IFS= read -r line; do
			line="${line#"${line%%[![:space:]]*}"}"
			if [[ "$line" == "✔ ${name} ("* ]]; then
				found=1
				break
			fi
		done <"$rerun_log"
		[[ "$found" -eq 1 ]] || return 1
	done <"$names_file"
	return 0
}

# Only the full-loop plugin gate adapts to host load; direct npm/CI runs keep
# Node's default concurrency. Reduce contention at moderate load and serialize
# at high load (GH#35499, GH#39133). Never extend per-test budgets.
_validator_plugin_test_concurrency() {
	local concurrency=""
	if [[ -n "${AIDEVOPS_PLUGIN_TEST_CONCURRENCY+x}" ]]; then
		print_info "[validators] using caller-set plugin test concurrency: ${AIDEVOPS_PLUGIN_TEST_CONCURRENCY}"
		return 0
	fi
	concurrency=$(node -e '
		const os = require("node:os");
		const cpus = typeof os.availableParallelism === "function"
			? os.availableParallelism() : Math.max(1, os.cpus().length);
		const load = os.loadavg()[0] / cpus;
		if (load > 4) process.stdout.write("1");
		else if (load > 1.5) process.stdout.write(String(Math.max(2, Math.floor(cpus / 4))));
	') || concurrency=1
	if [[ -n "$concurrency" ]]; then
		export AIDEVOPS_PLUGIN_TEST_CONCURRENCY="$concurrency"
		print_info "[validators] running plugin tests with concurrency ${concurrency} (host load or unavailable load probe)"
	fi
	return 0
}

# A serialized suite runs its files one at a time on a host already loaded
# above 4 per CPU, so it cannot finish inside a budget sized for a parallel
# run (GH#40303). Give that phase a floor; a larger configured timeout wins.
# Per-test budgets are unchanged, and a hang still ends at the floor.
_validator_plugin_test_timeout() {
	local t="$1"
	local floor=2400
	if [[ "${AIDEVOPS_PLUGIN_TEST_CONCURRENCY:-}" == 1 && "$t" -lt "$floor" ]]; then
		printf '%s\n' "$floor"
		return 0
	fi
	printf '%s\n' "$t"
	return 0
}

# The orchestrator's selected config is inherited by scoped checks. Keep the
# durable remedy alongside the env hint, which cannot override a project value.
_validator_timeout_remedy() {
	print_error "[validators] Run: aidevops project-config set validator_timeout_seconds <n> (larger positive integer; audited durable canonical setting: ${validator_config:-.aidevops.json})"
	print_error "[validators] A worktree-local .aidevops.json overrides the canonical setting; update a local override inside the linked worktree if present"
	print_error "[validators] Set AIDEVOPS_VALIDATOR_TIMEOUT=<n> and rerun if no project timeout is configured; do not skip checks"
	return 0
}

# Print one line per record file entry joined by "; " (empty when absent).
_validator_join_records() {
	local record_file="$1" record="" joined=""
	if [[ -s "$record_file" ]]; then
		while IFS= read -r record; do
			joined="${joined}${joined:+; }${record}"
		done <"$record_file"
	fi
	printf '%s' "$joined"
	return 0
}

# Orchestrator. Args: $1=skip_hooks (0|1). Returns 0 on pass/skip, 1 on fail.
_run_project_validators() {
	local skip_hooks="${1:-0}"
	FULL_LOOP_VALIDATOR_DEFERRALS=""
	FULL_LOOP_VALIDATOR_FLAKY=""
	FULL_LOOP_VALIDATOR_PREEXISTING=""
	# _validators_should_run returns 0 when validators should run, 1 otherwise.
	if ! _validators_should_run "$skip_hooks"; then
		return 0
	fi
	if ! _commit_touches_node_files; then
		print_info "[validators] no Node/TypeScript files changed, skipping node project validators"
		return 0
	fi
	local pm=""
	if ! _detect_node_project; then
		# Silent skip when no project detected (non-node project = most aidevops paths).
		return 0
	fi
	print_info "[validators] running node project validators ($pm)..."
	local validator_timeout validator_config=".aidevops.json"
	# Ignored project settings are not copied to linked worktrees. The common Git
	# directory's first worktree is the canonical checkout, including repositories
	# with a separate Git directory. Never fall back when a local config exists.
	if [[ ! -e "$validator_config" ]]; then
		local common_dir="" record=""
		common_dir=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
		while IFS= read -r record; do
			if [[ "$record" == worktree\ * ]]; then
				validator_config="${record#worktree }/.aidevops.json"
				break
			fi
		done < <(git -c core.quotePath=false --git-dir="$common_dir" worktree list --porcelain)
	fi
	# Project configuration takes precedence over the environment override.
	if [[ -f "$validator_config" ]]; then
		if ! jq -e 'type == "object"' "$validator_config" >/dev/null 2>&1; then
			print_error "[validators] invalid .aidevops.json configuration: ${validator_config}"
			return 1
		fi
		if jq -e 'has("validator_timeout_seconds")' "$validator_config" >/dev/null; then
			validator_timeout=$(jq -r '.validator_timeout_seconds | tostring' "$validator_config") || return 1
		else
			validator_timeout="${AIDEVOPS_VALIDATOR_TIMEOUT-300}"
		fi
	else
		validator_timeout="${AIDEVOPS_VALIDATOR_TIMEOUT-300}"
	fi
	if ! [[ "$validator_timeout" =~ ^[1-9][0-9]*$ ]]; then
		print_error "[validators] validator_timeout_seconds / AIDEVOPS_VALIDATOR_TIMEOUT must be a positive integer"
		return 1
	fi
	if ! command -v "$pm" >/dev/null 2>&1; then
		print_error "[validators] REQUIRED COMMAND UNAVAILABLE: $pm"
		return 1
	fi
	local scopes="" snapshot_dir=""
	local scope=""
	scopes=$(_validator_scopes) || return 1
	snapshot_dir=$(mktemp -d) || return 1
	snapshot_dir=$(cd "$snapshot_dir" && pwd -P) || return 1
	while IFS= read -r scope; do
		[[ -n "$scope" ]] || continue
		( _run_scoped_node_checks "$pm" "$scope" "$validator_timeout" "$snapshot_dir" ) || {
			rm -rf "$snapshot_dir"
			return 1
		}
	done <<<"$scopes"
	FULL_LOOP_VALIDATOR_DEFERRALS=$(_validator_join_records "${snapshot_dir}/deferred")
	FULL_LOOP_VALIDATOR_FLAKY=$(_validator_join_records "${snapshot_dir}/flaky")
	FULL_LOOP_VALIDATOR_PREEXISTING=$(_validator_join_records "${snapshot_dir}/preexisting")
	rm -rf "$snapshot_dir"
	if [[ -n "$FULL_LOOP_VALIDATOR_PREEXISTING" ]]; then
		print_warning "[validators] test failures also present on the PR base (not blocking): ${FULL_LOOP_VALIDATOR_PREEXISTING}"
	fi
	if [[ -n "$FULL_LOOP_VALIDATOR_FLAKY" ]]; then
		print_warning "[validators] flaky plugin tests passed on serialized rerun (not blocking): ${FULL_LOOP_VALIDATOR_FLAKY}"
	fi
	if [[ -n "$FULL_LOOP_VALIDATOR_DEFERRALS" ]]; then
		print_info "[validators] passed with deferrals to required CI (check-only scope: ${scopes//$'\n'/, }): ${FULL_LOOP_VALIDATOR_DEFERRALS}"
		return 0
	fi
	print_info "[validators] passed (check-only scope: ${scopes//$'\n'/, })"
	return 0
}
