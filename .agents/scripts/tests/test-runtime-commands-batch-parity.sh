#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression & parity test for single-process runtime_commands.py (GH#41894).
# Proves bit-for-bit parity between Python batch deployment and the pure-Bash
# fallback across every runtime format, bare-alias ownership rules, and
# OpenCode verify-opencode parity checks.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK_ROOT=$(mktemp -d)
trap 'rm -rf "$WORK_ROOT"' EXIT

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s: %s\n' "$1" "${2:-}" >&2
	return 0
}

setup_fixture_sources() {
	local home_dir="$1"
	local main_dir="${home_dir}/.aidevops/agents/commands"
	local skills_dir="${home_dir}/.aidevops/agents/scripts/commands"
	mkdir -p "$main_dir" "$skills_dir"

	cat >"${main_dir}/aidevops-build.md" <<'EOF'
---
description: Build+ primary agent
agent: Build+
model: standard
mode: primary
---

Run Build+ workflow.
EOF

	cat >"${skills_dir}/sample-tiered.md" <<'EOF'
---
description: Tiered sample with "quotes" and \backslash
agent: Build+
subtask: true
model: thinking
---

Execute tiered task.
EOF

	cat >"${skills_dir}/sample-triple-quotes.md" <<'EOF'
---
description: Contains triple quotes
---

Example block:
"""
hello
"""
EOF

	cat >"${skills_dir}/sample-no-fm.md" <<'EOF'
Plain command body without frontmatter.
EOF

	cat >"${skills_dir}/SKILL.md" <<'EOF'
---
description: Should be skipped
---

Not a command.
EOF
	return 0
}

run_parity_for_runtime() {
	local runtime_id="$1"
	local home_py="${WORK_ROOT}/home-py-${runtime_id}"
	local home_sh="${WORK_ROOT}/home-sh-${runtime_id}"
	setup_fixture_sources "$home_py"
	setup_fixture_sources "$home_sh"

	local dir_py="" dir_sh=""
	dir_py=$(
		HOME="$home_py" AIDEVOPS_COMMANDS_FORCE_BASH=0 bash -c '
			set -euo pipefail
			source "$1/shared-constants.sh"
			source "$1/runtime-registry.sh"
			source "$1/generate-runtime-config-commands.sh"
			_generate_commands_for_runtime "$2" >/dev/null
			rt_command_dir "$2"
		' _ "$SCRIPTS_DIR" "$runtime_id"
	)
	dir_sh=$(
		HOME="$home_sh" AIDEVOPS_COMMANDS_FORCE_BASH=1 bash -c '
			set -euo pipefail
			source "$1/shared-constants.sh"
			source "$1/runtime-registry.sh"
			source "$1/generate-runtime-config-commands.sh"
			_generate_commands_for_runtime "$2" >/dev/null
			rt_command_dir "$2"
		' _ "$SCRIPTS_DIR" "$runtime_id"
	)

	local diff_out=""
	if diff_out=$(diff -ru "$dir_sh" "$dir_py" 2>&1); then
		pass "bit-for-bit parity for runtime=${runtime_id}"
	else
		fail "bit-for-bit parity for runtime=${runtime_id}" "$diff_out"
	fi
	return 0
}

test_bare_alias_and_verify() {
	local home_dir="${WORK_ROOT}/home-verify"
	local backup_dir="${WORK_ROOT}/backups"
	setup_fixture_sources "$home_dir"
	local cmd_dir="${home_dir}/.config/opencode/command"
	mkdir -p "$cmd_dir"

	# 1. Symlink at bare alias path must be kept intact
	ln -s /tmp/user-owned-target "${cmd_dir}/sample-no-fm.md"
	# 2. User-customized regular file at bare alias path must be backed up then replaced
	printf 'custom user command\n' >"${cmd_dir}/sample-tiered.md"

	HOME="$home_dir" AIDEVOPS_COMMAND_BACKUP_DIR="$backup_dir" AIDEVOPS_COMMANDS_FORCE_BASH=0 bash -c '
		set -euo pipefail
		source "$1/shared-constants.sh"
		source "$1/runtime-registry.sh"
		source "$1/generate-runtime-config-commands.sh"
		_generate_commands_for_runtime opencode >/dev/null
	' _ "$SCRIPTS_DIR"

	if [[ -L "${cmd_dir}/sample-no-fm.md" ]]; then
		pass "bare-alias symlink preserved"
	else
		fail "bare-alias symlink preserved" "symlink was replaced"
	fi

	local backup_count=0
	backup_count=$(find "${backup_dir}/opencode" -maxdepth 1 -name 'sample-tiered.md.*' 2>/dev/null | wc -l | tr -d ' ')
	if [[ "$backup_count" -eq 1 ]]; then
		pass "customized bare-alias backed up before replacement"
	else
		fail "customized bare-alias backed up before replacement" "backup_count=${backup_count}"
	fi

	# 3. verify-opencode succeeds on clean output and fails on drift
	if HOME="$home_dir" python3 "${SCRIPTS_DIR}/lib/runtime_commands.py" verify-opencode \
		"${home_dir}/.aidevops/agents" "$cmd_dir" \
		"agent-review review-issue-pr preflight postflight release onboarding setup-aidevops"; then
		pass "verify-opencode passes on freshly generated commands"
	else
		fail "verify-opencode passes on freshly generated commands" "returned non-zero"
	fi

	printf 'drifted\n' >>"${cmd_dir}/aidevops-sample-tiered.md"
	if ! HOME="$home_dir" python3 "${SCRIPTS_DIR}/lib/runtime_commands.py" verify-opencode \
		"${home_dir}/.aidevops/agents" "$cmd_dir" \
		"agent-review review-issue-pr preflight postflight release onboarding setup-aidevops"; then
		pass "verify-opencode detects drifted command output"
	else
		fail "verify-opencode detects drifted command output" "returned 0 despite drift"
	fi
	return 0
}

main() {
	local rt=""
	for rt in opencode claude-code cursor kiro continue gemini-cli kimi; do
		run_parity_for_runtime "$rt"
	done
	test_bare_alias_and_verify

	printf '\nRan %d tests, %d failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
