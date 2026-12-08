#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# agy-serve-helper.sh — `aidevops agy-serve`: local loopback HTTP wake/injection
# server wrapping warm `agy --input-format stream-json` CLI sessions (t19636).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

_agy_serve_script() {
	local candidate
	for candidate in \
		"${SCRIPT_DIR}/agy-serve.py" \
		"${HOME}/.aidevops/agents/scripts/agy-serve.py"; do
		if [[ -f "$candidate" ]]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	return 1
}

main() {
	local script=""
	if ! command -v python3 >/dev/null 2>&1; then
		printf 'aidevops agy-serve: python3 is required\n' >&2
		return 1
	fi
	if ! script="$(_agy_serve_script)"; then
		printf 'aidevops agy-serve: agy-serve.py not found. Run: aidevops update\n' >&2
		return 1
	fi
	python3 "$script" "$@"
	return $?
}

main "$@"
