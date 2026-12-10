#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# A runner_capability_unmet pin to a missing or changed artifact surfaces as
# intake artifact_lost (GH#42399).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
FAILED=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# shellcheck source=../terminal-blocker-recovery-helper.sh
source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
TERMINAL_BLOCKER_SELF_LOGIN=runner1

check() {
	local name="$1" want="$2" got="$3"
	if [[ "$got" == "$want" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (want %s got %s)\n' "$name" "$want" "$got"
		FAILED=$((FAILED + 1))
	fi
	return 0
}

emit() {
	local reason="$1" body="$2" out=""
	out=$(_tbr_emit_artifact_lost owner/repo 7 "$reason" now '{"title":"t","body":""}' \
		"$(jq -nc --arg b "$body" '[{body:$b}]')") || {
		echo none
		return 0
	}
	printf '%s' "$out" | jq -r '.intake + ":" + .artifact.status'
	return 0
}

art="$WORK/capture.txt"
printf 'data' >"$art"
sha=$(shasum -a 256 "$art" | awk '{print $1}')

check "present artifact is quiet" none "$(emit runner_capability_unmet "TERMINAL_BLOCKER_ARTIFACT=$art sha256=$sha runner=runner1")"
rm -f "$art"
check "missing artifact" artifact_lost:missing "$(emit runner_capability_unmet "TERMINAL_BLOCKER_ARTIFACT=$art sha256=$sha runner=runner1")"
printf 'other' >"$art"
check "hash differs" artifact_lost:hash_differs "$(emit runner_capability_unmet "TERMINAL_BLOCKER_ARTIFACT=$art sha256=$sha runner=runner1")"
check "other runner ignored" none "$(emit runner_capability_unmet "TERMINAL_BLOCKER_ARTIFACT=$art sha256=$sha runner=runner2")"
check "other reason ignored" none "$(emit permission_required "TERMINAL_BLOCKER_ARTIFACT=$art sha256=$sha runner=runner1")"

exit "$FAILED"
