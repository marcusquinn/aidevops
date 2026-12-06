#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# workflow-script-probe-helper.sh — replay an actions/github-script step against
# live issue/PR payloads. Reads are real (gh api GET); writes are captured and
# never sent; non-GET github.request routes are refused. Emits one JSON line per
# target, suitable as `full-loop-helper.sh commit-and-pr --testing` evidence.
#
# Usage:
#   workflow-script-probe-helper.sh <workflow.yml> [--event issues|pull_request]
#     [--action opened] [--step N] [--repo owner/repo] [--env KEY=VALUE ...]
#     <target>...        target = N or N:fresh (replay with labels cleared)
#
# Exit codes: 0 ok, 1 a target failed (read error, script error, refused write),
#             2 usage or missing prerequisite.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

_wsp_usage() {
	cat <<'EOF'
Usage: workflow-script-probe-helper.sh <workflow.yml> [options] <target>...

Options:
  --event <issues|pull_request>  Event kind (default: issues)
  --action <name>                Payload action (default: opened)
  --step <N>                     1-based `script: |` block to replay (default: 1)
  --repo <owner/repo>            Repository for payloads (default: current gh repo)
  --env KEY=VALUE                Env var for the script (repeatable)
  -h, --help                     Show this help

Targets are issue/PR numbers; append :fresh to clear payload labels and make
issues.listLabelsOnIssue return [] for that target (other label reads stay live).
Reads use gh api; writes are captured, never sent.
Run only trusted workflow JavaScript: this is a client adapter, not a sandbox.
Only context, github, core and captured console logging are supported;
Actions expressions and bundled globals (require, exec, glob) are not evaluated.
EOF
	return 0
}

_wsp_die() {
	local msg="$1"
	printf 'workflow-script-probe-helper: %s\n' "$msg" >&2
	return 2
}

main() {
	local workflow=""
	local event="issues"
	local action="opened"
	local step="1"
	local repo=""
	local -a envs=()
	local -a targets=()

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		-h | --help)
			_wsp_usage
			return 0
			;;
		--event | --action | --step | --repo | --env)
			if [[ $# -lt 2 ]]; then
				_wsp_die "$arg requires a value" || return 2
			fi
			local value="$2"
			case "$arg" in
			--event) event="$value" ;;
			--action) action="$value" ;;
			--step) step="$value" ;;
			--repo) repo="$value" ;;
			--env) envs+=("$value") ;;
			esac
			shift 2
			;;
		-*)
			_wsp_die "unknown option: $arg" || return 2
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
		_wsp_die "missing workflow file or targets" || true
		_wsp_usage >&2
		return 2
	fi
	if [[ ! -f "$workflow" ]]; then
		_wsp_die "workflow file not found: $workflow" || return 2
	fi
	if [[ "$event" != "issues" && "$event" != "pull_request" ]]; then
		_wsp_die "--event must be issues or pull_request" || return 2
	fi
	if ! [[ "$step" =~ ^[1-9][0-9]*$ ]]; then
		_wsp_die "--step must be a positive integer" || return 2
	fi
	local t
	for t in "${targets[@]}"; do
		if ! [[ "$t" =~ ^[1-9][0-9]*(:fresh)?$ ]]; then
			_wsp_die "invalid target (expected N or N:fresh): $t" || return 2
		fi
	done
	local e
	for e in "${envs[@]+"${envs[@]}"}"; do
		if ! [[ "$e" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]]; then
			_wsp_die "invalid --env (expected KEY=VALUE): $e" || return 2
		fi
	done
	if ! command -v node >/dev/null 2>&1; then
		_wsp_die "node is required" || return 2
	fi
	if ! command -v gh >/dev/null 2>&1; then
		_wsp_die "gh is required" || return 2
	fi
	if [[ -z "$repo" ]]; then
		repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')" || {
			_wsp_die "cannot determine repo; pass --repo owner/repo" || return 2
		}
	fi

	# Env vars are exported for the node child only (subshell).
	if (
		for e in "${envs[@]+"${envs[@]}"}"; do
			export "${e?}"
		done
		exec node "${SCRIPT_DIR}/workflow-script-probe.mjs" \
			"$workflow" "$repo" "$event" "$action" "$step" "${targets[@]}"
	); then
		return 0
	else
		return "$?"
	fi
}

main "$@"
