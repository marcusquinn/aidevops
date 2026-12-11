#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
export LOGFILE="${TEST_ROOT}/pulse.log"
export AIDEVOPS_ROUTING_FEEDBACK_HELPER="${TEST_ROOT}/missing-helper.mjs"
export AGENTS_DIR="${TEST_ROOT}/missing-agents"
PULSE_START_EPOCH="$(date +%s)"
export PULSE_START_EPOCH
mkdir -p "$HOME/.aidevops/logs"

# shellcheck source=../pulse-merge.sh
source "${SCRIPTS_DIR}/pulse-merge.sh"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	return 1
}

url="https://github.com/owner/repo/blob/main/todo/research/example.md"

body=$(_pm_build_closing_comment 9 "owner/repo" 1 "Delivered todo/research/example.md." main)
[[ "$body" == *"### Research report"* && "$body" == *"]($url)"* ]] || fail "missing research link: $body" || exit 1

body=$(_pm_build_closing_comment 9 "owner/repo" 1 "See [r](${url})" main)
[[ "$body" != *"### Research report"* ]] || fail "duplicated linked URL" || exit 1

body=$(_pm_build_closing_comment 9 "owner/repo" 1 "Plain change." main)
[[ "$body" != *"### Research report"* ]] || fail "non-research summary got heading" || exit 1

contract=$(_worker_headless_contract_execution_text 2>/dev/null || true)
if [[ -z "$contract" ]]; then
	# shellcheck source=../headless-runtime-contract.sh
	source "${SCRIPTS_DIR}/headless-runtime-contract.sh"
	contract=$(_worker_headless_contract_execution_text)
fi
[[ "$contract" == *"research"*"assessment"*"report blob URL"* ]] || fail "contract text missing research closing rule" || exit 1

printf 'PASS: research closeout links and contract text\n'
