#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# workflow-script-probe-helper.sh — replay an actions/github-script step against
# live issue/PR payloads. Reads are real (`gh api`), writes are captured and
# never sent. Emits one JSON line per target, usable as `--testing` evidence.
#
# Usage:
#   workflow-script-probe-helper.sh <workflow.yml> [--event issues|pull_request]
#     [--action opened] [--step N] [--repo owner/repo] [--env KEY=VALUE]...
#     <target>...        target = N or N:fresh (labels cleared before replay)
#
# Exit codes:
#   0 — every target replayed without error
#   1 — at least one target errored (output is still printed for all targets)
#   2 — usage error or missing dependency

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

_usage() {
	cat <<'EOF'
Usage: workflow-script-probe-helper.sh <workflow.yml> [options] <target>...

Options:
  --event <issues|pull_request>  Event kind (default: issues)
  --action <name>                Payload action (default: opened)
  --step <N>                     1-based `script: |` step to replay (default: 1)
  --repo <owner/repo>            Repository for reads (default: current gh repo)
  --env KEY=VALUE                Env var for the script (repeatable)
  -h, --help                     Show this help

Targets are issue/PR numbers; append :fresh to replay with labels cleared.
Reads go through `gh api`; writes are captured and never sent; non-GET
github.request routes are refused.
EOF
	return 0
}

_die() {
	local message="$1"
	printf 'workflow-script-probe-helper: %s\n' "$message" >&2
	return 0
}

main() {
	local workflow="" event="issues" action="opened" step="1" repo=""
	local -a env_pairs=() targets=()

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		-h | --help)
			_usage
			return 0
			;;
		--event | --action | --step | --repo | --env)
			if [[ $# -lt 2 ]]; then
				_die "$arg requires a value"
				return 2
			fi
			local value="$2"
			case "$arg" in
			--event) event="$value" ;;
			--action) action="$value" ;;
			--step) step="$value" ;;
			--repo) repo="$value" ;;
			--env)
				if [[ ! "$value" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]]; then
					_die "--env expects KEY=VALUE, got '${value%%=*}'"
					return 2
				fi
				env_pairs+=("$value")
				;;
			esac
			shift 2
			;;
		-*)
			_die "unknown option: $arg"
			return 2
			;;
		*)
			if [[ -z "$workflow" ]]; then
				workflow="$arg"
			else
				targets+=("$arg")
			fi
			shift
			;;
		esac
	done

	if [[ -z "$workflow" || ${#targets[@]} -eq 0 ]]; then
		_die "workflow file and at least one target are required"
		_usage >&2
		return 2
	fi
	if [[ ! -f "$workflow" ]]; then
		_die "workflow file not found: $workflow"
		return 2
	fi
	if [[ "$event" != "issues" && "$event" != "pull_request" ]]; then
		_die "--event must be issues or pull_request"
		return 2
	fi
	if [[ ! "$step" =~ ^[0-9]+$ ]]; then
		_die "--step must be a positive integer"
		return 2
	fi
	local target
	for target in "${targets[@]}"; do
		if [[ ! "$target" =~ ^[0-9]+(:fresh)?$ ]]; then
			_die "invalid target '$target' (expected N or N:fresh)"
			return 2
		fi
	done
	if ! command -v node >/dev/null 2>&1; then
		_die "node is required"
		return 2
	fi
	if ! command -v gh >/dev/null 2>&1; then
		_die "gh is required"
		return 2
	fi
	if [[ -z "$repo" ]]; then
		repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null)" || repo=""
		if [[ -z "$repo" ]]; then
			_die "cannot determine repository; pass --repo owner/repo"
			return 2
		fi
	fi

	local rc=0
	env ${env_pairs[@]+"${env_pairs[@]}"} node "${SCRIPT_DIR}/workflow-script-probe.mjs" \
		"$workflow" "$repo" "$event" "$action" "$step" "${targets[@]}" || rc=$?
	return "$rc"
}

main "$@"
