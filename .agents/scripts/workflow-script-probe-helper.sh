#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# workflow-script-probe-helper.sh — replay an actions/github-script step against
# live issue/PR payloads. Reads are real (`gh api`), writes are captured, never sent.
# Emits one JSON line per target, suitable for `commit-and-pr --testing` evidence.
#
# Usage:
#   workflow-script-probe-helper.sh <workflow.yml> [--event issues|pull_request]
#     [--action opened] [--step N] [--repo owner/repo] [--env KEY=VALUE]...
#     <target>...        target = N or N:fresh (labels cleared before replay)
#
# Exit codes: 0 ok; 1 a target errored; 2 usage/dependency error

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

_usage() {
	cat <<'EOF'
Usage: workflow-script-probe-helper.sh <workflow.yml> [options] <target>...

Options:
  --event <issues|pull_request>  Event kind (default: issues)
  --action <name>                Payload action (default: opened)
  --step <N>                     1-based `script: |` step selector (default: 1)
  --repo <owner/repo>            Repository (default: from gh repo view)
  --env KEY=VALUE                Env for the script (repeatable)
  -h, --help                     Show this help

Targets: N (live payload) or N:fresh (live payload with labels cleared).
Non-GET github.request routes are refused; github.rest write calls are captured.
EOF
	return 0
}

_die() {
	local msg="$1"
	printf 'workflow-script-probe-helper: %s\n' "$msg" >&2
	return 0
}

main() {
	local workflow="" event="issues" action="opened" step="1" repo=""
	local -a envs=() targets=()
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
			local val="$2"
			case "$arg" in
			--event) event="$val" ;;
			--action) action="$val" ;;
			--step) step="$val" ;;
			--repo) repo="$val" ;;
			--env) envs+=("$val") ;;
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
	if ! [[ "$step" =~ ^[0-9]+$ ]]; then
		_die "--step must be a positive integer"
		return 2
	fi
	local t
	for t in "${targets[@]}"; do
		if ! [[ "$t" =~ ^[0-9]+(:fresh)?$ ]]; then
			_die "invalid target '$t' (expected N or N:fresh)"
			return 2
		fi
	done
	command -v node >/dev/null 2>&1 || {
		_die "node is required"
		return 2
	}
	command -v gh >/dev/null 2>&1 || {
		_die "gh is required"
		return 2
	}
	if [[ -z "$repo" ]]; then
		repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')" || {
			_die "cannot determine repo; pass --repo"
			return 2
		}
	fi

	local kv
	for kv in "${envs[@]+"${envs[@]}"}"; do
		if ! [[ "$kv" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
			_die "invalid --env '$kv' (expected KEY=VALUE)"
			return 2
		fi
		export "${kv?}"
	done

	local rc=0
	node "${SCRIPT_DIR}/workflow-script-probe.mjs" "$workflow" "$repo" "$event" "$action" "$step" "${targets[@]}" || rc=$?
	return "$rc"
}

main "$@"
