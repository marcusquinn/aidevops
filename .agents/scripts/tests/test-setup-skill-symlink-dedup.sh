#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1

TESTS_RUN=0
TESTS_FAILED=0
TEST_TMP_DIR=""
OLD_HOME="${HOME:-}"
OLD_HOME_WAS_SET=0
if [[ -n "${HOME+x}" ]]; then
	OLD_HOME_WAS_SET=1
fi

print_info() {
	return 0
}

print_success() {
	return 0
}

print_warning() {
	return 0
}

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi

	printf 'FAIL %s\n' "$test_name"
	if [[ -n "$message" ]]; then
		printf '  %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

cleanup() {
	if [[ "$OLD_HOME_WAS_SET" -eq 1 ]]; then
		HOME="$OLD_HOME"
		export HOME
	else
		unset HOME
	fi
	if [[ -n "$TEST_TMP_DIR" && -d "$TEST_TMP_DIR" ]]; then
		rm -rf "$TEST_TMP_DIR"
	fi
	return 0
}

setup_fixture() {
	TEST_TMP_DIR="$(mktemp -d)"
	HOME="$TEST_TMP_DIR/home"
	export HOME

	mkdir -p "$HOME/.aidevops/agents/configs" \
		"$HOME/.aidevops/agents/tools/video" \
		"$HOME/.config/opencode/skills/video-use" \
		"$HOME/.config/opencode/skills/custom-only"

	cat >"$HOME/.aidevops/agents/tools/video/video-use-skill.md" <<'EOF_SKILL'
---
name: video-use
description: Video editing skill
---

# Video Use
EOF_SKILL

	cat >"$HOME/.aidevops/agents/configs/skill-sources.json" <<'EOF_JSON'
{
  "skills": [
    {
      "name": "video-use",
      "local_path": ".agents/tools/video/video-use-skill.md"
    }
  ]
}
EOF_JSON

	ln -sf "$HOME/.aidevops/agents/tools/video/video-use-skill.md" \
		"$HOME/.config/opencode/skills/video-use/SKILL.md"
	printf 'user skill\n' >"$HOME/.config/opencode/skills/custom-only/SKILL.md"
	return 0
}

test_imported_skills_use_shared_claude_path_for_opencode() {
	local claude_skill="$HOME/.claude/skills/video-use/SKILL.md"
	local opencode_skill="$HOME/.config/opencode/skills/video-use/SKILL.md"
	local custom_opencode_skill="$HOME/.config/opencode/skills/custom-only/SKILL.md"

	create_skill_symlinks >/dev/null

	if [[ ! -L "$claude_skill" ]]; then
		print_result "imported skill is available through shared Claude skill path" 1 "missing $claude_skill"
		return 0
	fi
	if [[ -e "$opencode_skill" ]]; then
		print_result "duplicate OpenCode imported skill symlink is removed" 1 "unexpected $opencode_skill"
		return 0
	fi
	if [[ -d "$HOME/.config/opencode/skills/video-use" ]]; then
		print_result "empty OpenCode imported skill directory is removed" 1 "unexpected empty dir $HOME/.config/opencode/skills/video-use"
		return 0
	fi
	if [[ ! -f "$custom_opencode_skill" ]]; then
		print_result "non-aidevops OpenCode skills are preserved" 1 "missing $custom_opencode_skill"
		return 0
	fi

	print_result "OpenCode sees one authoritative copy per imported skill" 0
	return 0
}

test_preexisting_empty_and_nonempty_opencode_skill_dirs() {
	local empty_dir="$HOME/.config/opencode/skills/video-use"
	local custom_file="$HOME/.config/opencode/skills/video-use/notes.md"

	# Pre-existing empty folder from an earlier update (no symlink left) is cleaned up.
	mkdir -p "$empty_dir"
	create_skill_symlinks >/dev/null
	if [[ -d "$empty_dir" ]]; then
		print_result "pre-existing empty imported skill directory is removed" 1 "still exists: $empty_dir"
		return 0
	fi

	# Folder containing user-authored files is preserved untouched.
	mkdir -p "$empty_dir"
	printf 'custom user note\n' >"$custom_file"
	create_skill_symlinks >/dev/null
	if [[ ! -f "$custom_file" ]]; then
		print_result "non-empty imported skill directory is preserved" 1 "missing $custom_file"
		return 0
	fi
	rm -rf "$empty_dir"

	print_result "pre-existing empty folders removed and non-empty folders preserved" 0
	return 0
}

test_create_skill_symlinks_handles_unset_home() {
	local fixture_home="$HOME"
	local rc=0

	unset HOME
	create_skill_symlinks >/dev/null || rc=$?
	HOME="$fixture_home"
	export HOME

	if [[ "$rc" -ne 0 ]]; then
		print_result "create_skill_symlinks tolerates unset HOME" 1 "unexpected rc $rc"
		return 0
	fi

	print_result "create_skill_symlinks tolerates unset HOME" 0
	return 0
}

test_duplicate_opencode_cleanup_handles_empty_arguments() {
	local rc=0

	remove_duplicate_opencode_skill_symlink "" "$HOME/.aidevops/agents/tools/video/video-use-skill.md" || rc=$?
	remove_duplicate_opencode_skill_symlink "video-use" "" || rc=$?

	if [[ "$rc" -ne 0 ]]; then
		print_result "duplicate OpenCode cleanup tolerates empty arguments" 1 "unexpected rc $rc"
		return 0
	fi

	print_result "duplicate OpenCode cleanup tolerates empty arguments" 0
	return 0
}

main() {
	trap cleanup EXIT
	setup_fixture
	# shellcheck source=/dev/null
	source "$REPO_ROOT/.agents/scripts/setup/modules/plugins.sh"

	test_imported_skills_use_shared_claude_path_for_opencode
	test_preexisting_empty_and_nonempty_opencode_skill_dirs
	test_create_skill_symlinks_handles_unset_home
	test_duplicate_opencode_cleanup_handles_empty_arguments

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi
	return 0
}

main "$@"
