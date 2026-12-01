#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Lazy JavaScript selection; policy: reference/platform-support.md.
# Install ownership remains in shared-constants.sh (aidevops_opencode_install_owner).

[[ -n "${_AIDEVOPS_JS_RUNTIME_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_JS_RUNTIME_LIB_LOADED=1

_js_runtime_detect_once() {
	[[ -n "${_AIDEVOPS_JS_DETECTED+x}" ]] && return 0
	_AIDEVOPS_JS_BUN=$(command -v bun 2>/dev/null || true)
	# Non-interactive PATH precedent: worktree-js-readiness-helper.sh:588-589.
	if [[ -z "$_AIDEVOPS_JS_BUN" && -x "${HOME}/.bun/bin/bun" ]]; then
		_AIDEVOPS_JS_BUN="${HOME}/.bun/bin/bun"
	fi
	_AIDEVOPS_JS_NODE=$(command -v node 2>/dev/null || true)
	_AIDEVOPS_JS_NPM=$(command -v npm 2>/dev/null || true)
	_AIDEVOPS_JS_NPX=$(command -v npx 2>/dev/null || true)
	_AIDEVOPS_JS_DETECTED=1
	return 0
}

# Set JS_RUNNER_ARGV in the current shell, never through command substitution.
# Default: bun x / npx. Local modes: install (bun add / npm install),
# install-project (bun install / npm install), init (bun init / npm init).
# Overrides are evaluated on every call; only binary discovery is memoised.
js_runner_argv() {
	local mode="${1:-run}"
	local preference="${AIDEVOPS_JS_PM:-auto}" binary="" kind=""
	JS_RUNNER_ARGV=()
	_js_runtime_detect_once
	if [[ "$mode" == run ]]; then
		preference="${AIDEVOPS_JS_RUNNER:-$preference}"
		[[ "$preference" == npm ]] && preference=npx
		case "$preference" in
		auto) if [[ -n "$_AIDEVOPS_JS_BUN" ]]; then kind=bun; else kind=npx; fi ;;
		bun | npx) kind="$preference" ;;
		*)
			printf 'Invalid JavaScript runner override: %s\n' "$preference" >&2
			return 1
			;;
		esac
		if [[ "$kind" == bun ]]; then
			binary="$_AIDEVOPS_JS_BUN"
			JS_RUNNER_ARGV=("$binary" x)
		else
			binary="$_AIDEVOPS_JS_NPX"
			JS_RUNNER_ARGV=("$binary")
		fi
	else
		case "$preference" in
		auto) if [[ -n "$_AIDEVOPS_JS_BUN" ]]; then kind=bun; else kind=npm; fi ;;
		bun | npm) kind="$preference" ;;
		*)
			printf 'Invalid JavaScript package manager override: %s\n' "$preference" >&2
			return 1
			;;
		esac
		if [[ "$kind" == bun ]]; then binary="$_AIDEVOPS_JS_BUN"; else binary="$_AIDEVOPS_JS_NPM"; fi
		case "$mode" in
		install) if [[ "$kind" == bun ]]; then JS_RUNNER_ARGV=("$binary" add); else JS_RUNNER_ARGV=("$binary" install); fi ;;
		install-project) JS_RUNNER_ARGV=("$binary" install) ;;
		init) JS_RUNNER_ARGV=("$binary" init) ;;
		*)
			printf 'Invalid JavaScript runner mode: %s\n' "$mode" >&2
			return 1
			;;
		esac
	fi
	if [[ -z "$binary" ]]; then
		JS_RUNNER_ARGV=()
		return 1
	fi
	return 0
}

# Print the selected interpreter path, or fail without stdout.
js_runtime_bin() {
	local preference="${AIDEVOPS_JS_RUNTIME:-auto}" binary=""
	_js_runtime_detect_once
	case "$preference" in
	auto) if [[ -n "$_AIDEVOPS_JS_BUN" ]]; then binary="$_AIDEVOPS_JS_BUN"; else binary="$_AIDEVOPS_JS_NODE"; fi ;;
	bun) binary="$_AIDEVOPS_JS_BUN" ;;
	node) binary="$_AIDEVOPS_JS_NODE" ;;
	*)
		printf 'Invalid JavaScript runtime override: %s\n' "$preference" >&2
		return 1
		;;
	esac
	[[ -n "$binary" ]] || return 1
	printf '%s\n' "$binary"
	return 0
}

# npm-first is invariant: never retry a failed npm install with Bun (#2158).
# PM overrides affect local operations only, not global install ownership.
js_global_install() {
	_js_runtime_detect_once
	if [[ -n "$_AIDEVOPS_JS_NPM" ]]; then
		"$_AIDEVOPS_JS_NPM" install -g --ignore-scripts "$@" || return $?
	elif [[ -n "$_AIDEVOPS_JS_BUN" ]]; then
		"$_AIDEVOPS_JS_BUN" install -g --ignore-scripts "$@" || return $?
	else
		return 1
	fi
	return 0
}

# For genuinely Bun-only development surfaces; never silently substitute Node.
require_bun() {
	_js_runtime_detect_once
	if [[ -z "$_AIDEVOPS_JS_BUN" ]]; then
		printf 'Bun is required for repository development. Install Bun first.\n' >&2
		return 1
	fi
	printf '%s\n' "$_AIDEVOPS_JS_BUN"
	return 0
}
