#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Dispatch coverage: `aidevops check-routines` is wired to routines-health-helper.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

main() {
	local dispatch
	dispatch=$(grep -E '^[[:space:]]*check-routines\)' "$REPO_ROOT/aidevops.sh" || true)
	if [[ "$dispatch" != *'routines-health-helper.sh'*' check "$@"'* ]]; then
		printf 'FAIL check-routines dispatch missing in aidevops.sh\n' >&2
		return 1
	fi
	if ! grep -q 'check-routines' "$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-help-lib.sh"; then
		printf 'FAIL check-routines missing from help\n' >&2
		return 1
	fi
	printf 'PASS check-routines dispatch and help\n'
	return 0
}

main "$@"
