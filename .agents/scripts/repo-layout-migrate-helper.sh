#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=tabby-python-lib.sh
source "${SCRIPT_DIR}/tabby-python-lib.sh"

usage() {
	cat <<'EOF'
Usage:
  aidevops repos migrate-layout plan --workspace PATH --output PLAN.json [options]
  aidevops repos migrate-layout apply --plan PLAN.json --confirm PLAN_SHA256
  aidevops repos migrate-layout rollback --receipt ID --confirm RECEIPT_SHA256
  aidevops repos migrate-layout status --receipt ID
  aidevops repos migrate-layout prune [--apply] [--retention-days N] [--state-dir PATH]

Prune (dry-run unless --apply) removes the large backups/opencode-*.db files from
applied receipts that are superseded by a newer applied receipt or older than the
retention window (default 7 days; env AIDEVOPS_REPO_LAYOUT_BACKUP_RETENTION_DAYS).
Pruned receipts keep their audit trail but rollback fails closed.

Plan options:
  --source PATH                  Select an exact source repository (repeatable)
  --include-registered-paths     Approve exact initialized_repos[].path retargets
  --allow-external-references    Acknowledge out-of-repo references as manual follow-ups
  --repos-json PATH              Override ~/.config/aidevops/repos.json
  --tabby-config PATH            Include an existing Tabby config
  --opencode-db PATH             Include an existing OpenCode database
  --isolated-root PATH           Include isolated OpenCode databases below PATH
  --recovery-root PATH           Include schema-v1 recovery markers below PATH
  --opencode-config PATH         Override OpenCode runtime config(s) to scan (repeatable)
  --buzz-app-data-dir PATH       Override Buzz Desktop app-data dir(s) to scan (repeatable)
  --custom-dir PATH              Override ~/.aidevops/agents/custom directory to scan
  --launch-agents-dir PATH       Override user launchd/systemd unit directory to scan
  --state-dir PATH               Override the private receipt directory

The plan command never mutates repositories or consumers. Apply and rollback
require the exact SHA-256 printed by plan/status and fail closed on drift.
With --source, only selected repositories enter the transaction; native consumer
inventory and all application guards remain active. Empty selection is refused.
EOF
	return 0
}

main() {
	local command_name="${1:-}"
	local engine="${SCRIPT_DIR}/repo_layout_migrate.py"
	local discovery_lib="${SCRIPT_DIR}/aidevops-cli/repo-discovery-lib.sh"
	local status=0
	local python_bin=""

	case "$command_name" in
	plan | apply | rollback | status | prune)
		shift
		# No install during read-only planning. The engine reports missing PyYAML
		# only when an actual Tabby consumer requires it.
		python_bin=$(tabby_python) || python_bin=python3
		"$python_bin" "$engine" "$command_name" --discovery-lib "$discovery_lib" "$@" || status=$?
		return "$status"
		;;
	-h | --help | help | "")
		usage
		return 0
		;;
	*)
		printf 'Unknown migrate-layout command: %s\n' "$command_name" >&2
		usage >&2
		return 2
		;;
	esac
}

main "$@"
