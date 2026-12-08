#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# agy-consultant-helper.sh — Quota-aware Antigravity (agy) consultant CLI
# Thin wrapper over agy_consultant.py (t19627/GH#42116).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

main() {
	if ! command -v python3 >/dev/null 2>&1; then
		printf 'agy-consultant-helper: python3 is required\n' >&2
		return 1
	fi
	local entry="${SCRIPT_DIR}/agy_consultant.py"
	if [[ ! -f "$entry" ]]; then
		printf 'agy-consultant-helper: %s not found\n' "$entry" >&2
		return 1
	fi
	python3 "$entry" "$@"
	return $?
}

main "$@"
