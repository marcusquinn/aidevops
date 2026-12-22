#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Fixture markers are assembled at runtime so this file itself carries no
# credential-shaped text (source-access broker cannot approve such files).
_fx_dashes="-----"
_fx_begin="${_fx_dashes}BEGIN "
_fx_end="${_fx_dashes}END "
_fx_key="PRIVATE ""KEY${_fx_dashes}"
FIXTURE_PEM_BEGIN="${_fx_begin}${_fx_key}"
FIXTURE_PEM_END="${_fx_end}${_fx_key}"
FIXTURE_OPENSSH_BEGIN="${_fx_begin}OPENSSH ${_fx_key}"
FIXTURE_OPENSSH_END="${_fx_end}OPENSSH ${_fx_key}"

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit

PASS=0
FAIL=0

pass() {
	local name="$1"
	printf 'PASS %s\n' "$name"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	printf 'FAIL %s\n' "$name"
	[[ -n "$detail" ]] && printf '     %s\n' "$detail"
	FAIL=$((FAIL + 1))
	return 0
}

test_opencode_guard_blocks_private_key_paths() {
	local output
	set +e
	output=$(
		node --input-type=module - "${REPO_DIR}/.agents/plugins/opencode-aidevops/quality-hooks-secret-read.mjs" "${REPO_DIR}" <<'NODE' 2>&1
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';
process.chdir(process.argv[3]);
const { checkSecretReadGate, secretReadBlockReason } = await import(pathToFileURL(process.argv[2]).href);

if (!secretReadBlockReason('/tmp/.ssh/id_ed25519')) process.exit(1);
if (!secretReadBlockReason('/tmp/private.pem')) process.exit(2);
if (secretReadBlockReason('/tmp/id_ed25519.pub')) process.exit(3);
if (!secretReadBlockReason('/home/test/.config/opencode/opencode.json')) process.exit(4);
if (!secretReadBlockReason('/home/test/.config/opencode/opencode.jsonc')) process.exit(5);
if (secretReadBlockReason('/workspace/opencode.json')) process.exit(6);
if (secretReadBlockReason('/home/test/.config/opencode/AGENTS.md')) process.exit(7);
if (!secretReadBlockReason('~/.config/aidevops/credentials.sh')) process.exit(8);
if (!secretReadBlockReason('~/.netrc')) process.exit(9);

// grep/list/glob coverage (grep checks path/include only, never search regex pattern)
const expectBlocked = (tool, args, code) => {
  try {
    checkSecretReadGate(tool, args);
    process.exit(code);
  } catch (err) {
    if (!/secret-read-guard/.test(err.message)) process.exit(code);
  }
};
expectBlocked('grep', { path: '~/.ssh', pattern: 'PRIVATE' }, 10);
expectBlocked('grep', { path: '/workspace', include: '*.pem', pattern: 'BEGIN' }, 11);
expectBlocked('list', { path: '~/.aws' }, 12);
expectBlocked('glob', { path: '~', pattern: '.ssh/*' }, 13);
// Searching for the literal word "secret" in a safe directory must remain allowed.
checkSecretReadGate('grep', { path: '/workspace', pattern: 'secret' });
checkSecretReadGate('grep', { pattern: 'password' });
// Grep filter naming a git-tracked loose-secret source file relative to search root is allowed,
// while wildcard filters remain blocked.
checkSecretReadGate('grep', { path: '.agents/hooks', include: 'secret_file_read_guard.py', pattern: 'extract_paths' });
expectBlocked('grep', { path: '.agents/hooks', include: 'secret*.py', pattern: 'extract_paths' }, 15);

// Symlink with benign filename, parent traversal, or .pub alias pointing into a credential store must be blocked.
const root = mkdtempSync(join(tmpdir(), 'secret-read-symlink-'));
try {
  mkdirSync(join(root, '.ssh', 'child'), { recursive: true });
  writeFileSync(join(root, '.ssh', 'probe'), 'synthetic\n');
  symlinkSync(join(root, '.ssh', 'probe'), join(root, 'harmless.txt'));
  symlinkSync(join(root, '.ssh', 'child'), join(root, 'alias'));
  symlinkSync(join(root, '.ssh', 'probe'), join(root, 'public.pub'));
  expectBlocked('read', { filePath: join(root, 'harmless.txt') }, 14);
  expectBlocked('read', { filePath: `${root}/alias/../probe` }, 16);
  expectBlocked('read', { filePath: `${root}/alias/../nonexistent-probe` }, 18);
  expectBlocked('read', { filePath: join(root, 'public.pub') }, 17);
} finally {
  rmSync(root, { recursive: true, force: true });
}
NODE
	)
	local rc=$?
	set -e
	if [[ "$rc" -eq 0 ]]; then
		pass "opencode guard blocks keys, grep/list/glob, symlinks, and host configs without false positives"
	else
		fail "opencode guard blocks keys, grep/list/glob, symlinks, and host configs without false positives" "exit=$rc output=$output"
	fi
	return 0
}

test_claude_guard_denies_read_payload() {
	local output
	output=$(printf '%s' '{"tool_name":"Read","tool_input":{"filePath":"/tmp/id_rsa"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	if [[ "$output" == *'"permissionDecision": "deny"'* ]]; then
		pass "claude guard denies private-key read payload"
	else
		fail "claude guard denies private-key read payload" "$output"
	fi
	return 0
}

test_claude_guard_allows_public_key_payload() {
	local output
	output=$(printf '%s' '{"tool_name":"Read","tool_input":{"filePath":"/tmp/id_rsa.pub"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	if [[ -z "$output" ]]; then
		pass "claude guard allows public-key read payload"
	else
		fail "claude guard allows public-key read payload" "$output"
	fi
	return 0
}

test_claude_guard_handles_grep_list_glob_payloads() {
	local grep_denied grep_safe grep_tracked grep_wild list_denied glob_denied
	grep_denied=$(printf '%s' '{"tool_name":"Grep","tool_input":{"path":"~/.ssh","pattern":"PRIVATE"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	grep_safe=$(printf '%s' '{"tool_name":"Grep","tool_input":{"path":"/workspace","pattern":"secret"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	grep_tracked=$(cd "$REPO_DIR" && printf '%s' '{"tool_name":"Grep","tool_input":{"path":".agents/hooks","glob":"secret_file_read_guard.py","pattern":"extract_paths"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	grep_wild=$(cd "$REPO_DIR" && printf '%s' '{"tool_name":"Grep","tool_input":{"path":".agents/hooks","glob":"secret*.py","pattern":"extract_paths"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	list_denied=$(printf '%s' '{"tool_name":"LS","tool_input":{"path":"~/.aws"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	glob_denied=$(printf '%s' '{"tool_name":"Glob","tool_input":{"path":"~","pattern":".ssh/*"}}' | python3 "$REPO_DIR/.agents/hooks/secret_file_read_guard.py")
	if [[ "$grep_denied" == *'"permissionDecision": "deny"'* && -z "$grep_safe" && -z "$grep_tracked" && "$grep_wild" == *'"permissionDecision": "deny"'* && "$list_denied" == *'"permissionDecision": "deny"'* && "$glob_denied" == *'"permissionDecision": "deny"'* ]]; then
		pass "claude guard handles grep/list/glob, rooted tracked filters, and wildcard filters"
	else
		fail "claude guard handles grep/list/glob, rooted tracked filters, and wildcard filters" "grep_denied=$grep_denied grep_safe=$grep_safe grep_tracked=$grep_tracked grep_wild=$grep_wild list_denied=$list_denied glob_denied=$glob_denied"
	fi
	return 0
}

test_claude_installer_registers_expanded_secret_matcher() {
	local tmp_home output rc=0
	tmp_home=$(mktemp -d)
	trap 'rm -rf "$tmp_home"' RETURN
	set +e
	output=$(
		HOME="$tmp_home" bash -c '
			set -euo pipefail
			SCRIPT_DIR="$(cd "$(dirname "$1")" && pwd)"
			eval "$(sed "/^set -euo pipefail\$/d; /^SCRIPT_DIR=/d; /^# Main\$/,\$ d" "$1")"
			mkdir -p "$HOOKS_DIR"
			touch "$SECRET_READ_GUARD_SCRIPT"
			chmod +x "$SECRET_READ_GUARD_SCRIPT"

			# 1. Fresh install writes Read|Glob|Grep|LS|NotebookRead and passes status.
			configure_claude_settings >/dev/null
			_check_status_secret_read_guard_hook >/dev/null

			# 2. Shared legacy entry keeps unrelated custom hook on Read|Glob|NotebookRead
			#    and creates a dedicated Read|Glob|Grep|LS|NotebookRead entry for the guard.
			python3 -c "
import json
with open(\"$CLAUDE_SETTINGS\", \"w\") as f:
    json.dump({\"hooks\": {\"PreToolUse\": [{\"matcher\": \"Read|Glob|NotebookRead\", \"hooks\": [{\"type\": \"command\", \"command\": \"/usr/local/bin/user-custom-hook\"}, {\"type\": \"command\", \"command\": \"\$HOME/.aidevops/hooks/secret_file_read_guard.py\"}]}]}}, f)
"
			configure_claude_settings >/dev/null
			python3 -c "
import json, sys
with open(\"$CLAUDE_SETTINGS\") as f:
    entries = json.load(f)[\"hooks\"][\"PreToolUse\"]
custom_matchers = [e[\"matcher\"] for e in entries if any(\"user-custom-hook\" in s.get(\"command\", \"\") for s in e.get(\"hooks\", []))]
guard_matchers = [e[\"matcher\"] for e in entries if any(\"secret_file_read_guard\" in s.get(\"command\", \"\") for s in e.get(\"hooks\", []))]
assert custom_matchers == [\"Read|Glob|NotebookRead\"], f\"custom matcher widened: {custom_matchers}\"
assert \"Read|Glob|Grep|LS|NotebookRead\" in guard_matchers, f\"guard matcher missing: {guard_matchers}\"
"
			_check_status_secret_read_guard_hook >/dev/null

			# 3. Narrower custom matcher fails status before install and is repaired by install.
			python3 -c "
import json
with open(\"$CLAUDE_SETTINGS\", \"w\") as f:
    json.dump({\"hooks\": {\"PreToolUse\": [{\"matcher\": \"Read\", \"hooks\": [{\"type\": \"command\", \"command\": \"\$HOME/.aidevops/hooks/secret_file_read_guard.py\"}]}]}}, f)
"
			if _check_status_secret_read_guard_hook >/dev/null 2>&1; then
				echo "status falsely passed on narrow Read matcher" >&2
				exit 1
			fi
			configure_claude_settings >/dev/null
			_check_status_secret_read_guard_hook >/dev/null
		' -- "$REPO_DIR/.agents/scripts/install-hooks-helper.sh" 2>&1
	)
	rc=$?
	set -e
	rm -rf "$tmp_home"
	trap - RETURN
	if [[ "$rc" -eq 0 ]]; then
		pass "claude installer registers expanded secret matcher on fresh, shared, and narrow profiles"
	else
		fail "claude installer registers expanded secret matcher on fresh, shared, and narrow profiles" "exit=$rc output=$output"
	fi
	return 0
}

test_antigravity_guard_blocks_search_and_list_tools() {
	local grep_denied grep_safe list_denied find_denied
	grep_denied=$(printf '%s' '{"hookEventName":"PreToolUse","toolCall":{"name":"grep_search","args":{"SearchPath":"~/.ssh","Query":"PRIVATE"}}}' | python3 "$REPO_DIR/.agents/hooks/antigravity_lifecycle.py")
	grep_safe=$(printf '%s' '{"hookEventName":"PreToolUse","toolCall":{"name":"grep_search","args":{"SearchPath":"/workspace","Query":"secret"}}}' | python3 "$REPO_DIR/.agents/hooks/antigravity_lifecycle.py")
	list_denied=$(printf '%s' '{"hookEventName":"PreToolUse","toolCall":{"name":"list_dir","args":{"DirectoryPath":"~/.aws"}}}' | python3 "$REPO_DIR/.agents/hooks/antigravity_lifecycle.py")
	find_denied=$(printf '%s' '{"hookEventName":"PreToolUse","toolCall":{"name":"find_by_name","args":{"SearchDirectory":"~","Pattern":".ssh/*"}}}' | python3 "$REPO_DIR/.agents/hooks/antigravity_lifecycle.py")
	if [[ "$grep_denied" == *'"decision": "deny"'* && "$grep_safe" == *'"decision": "allow"'* && "$list_denied" == *'"decision": "deny"'* && "$find_denied" == *'"decision": "deny"'* ]]; then
		pass "antigravity hook denies grep_search/list_dir/find_by_name on credential stores"
	else
		fail "antigravity hook denies grep_search/list_dir/find_by_name on credential stores" "grep_denied=$grep_denied grep_safe=$grep_safe list_denied=$list_denied find_denied=$find_denied"
	fi
	return 0
}

test_transcript_scrub_redacts_pem_blocks() {
	local payload output
	payload=$(printf '{"tool_response":"before %s\\nfake\\n%s after"}' "$FIXTURE_OPENSSH_BEGIN" "$FIXTURE_OPENSSH_END")
	output=$(printf '%s' "$payload" | python3 "$REPO_DIR/.agents/hooks/credential-transcript-scrub.py")
	if [[ "$output" == *'[redacted-private-key]'* ]] && [[ "$output" != *'fake'* ]]; then
		pass "transcript scrub redacts private-key PEM blocks"
	else
		fail "transcript scrub redacts private-key PEM blocks" "$output"
	fi
	return 0
}

test_privacy_helper_detects_secret_material() {
	# shellcheck source=/dev/null
	source "$REPO_DIR/.agents/scripts/privacy-guard-helper.sh"
	local output
	set +e
	output=$(privacy_scan_secret_material_text "$FIXTURE_PEM_BEGIN"$'\nfake\n'"$FIXTURE_PEM_END")
	local rc=$?
	set -e
	if [[ "$rc" -eq 1 && "$output" == *"private-key PEM block"* ]]; then
		pass "privacy helper detects private-key material"
	else
		fail "privacy helper detects private-key material" "exit=$rc output=$output"
	fi
	return 0
}

test_privacy_helper_detects_secret_material_diff() {
	# shellcheck source=/dev/null
	source "$REPO_DIR/.agents/scripts/privacy-guard-helper.sh"
	local tmp old_pwd output rc
	tmp=$(mktemp -d)
	old_pwd=$(pwd)
	trap 'cd "$old_pwd"; rm -rf "$tmp"' RETURN
	cd "$tmp"
	git init -q
	git config user.email test@example.invalid
	git config user.name Test
	git config commit.gpgsign false
	printf 'safe\n' >sample.txt
	git add sample.txt
	git commit -q -m init
	local base
	base=$(git rev-parse HEAD)
	printf '%s\n' "$FIXTURE_PEM_BEGIN" 'fake' "$FIXTURE_PEM_END" >leak.txt
	git add leak.txt
	git commit -q -m leak
	set +e
	output=$(privacy_scan_secret_material_diff "$base" HEAD)
	rc=$?
	set -e
	cd "$old_pwd"
	rm -rf "$tmp"
	trap - RETURN
	if [[ "$rc" -eq 1 && "$output" == *"leak.txt"* && "$output" == *"private-key PEM block"* ]]; then
		pass "privacy diff scan detects private-key material for pre-push"
	else
		fail "privacy diff scan detects private-key material for pre-push" "exit=$rc output=$output"
	fi
	return 0
}

main() {
	test_opencode_guard_blocks_private_key_paths
	test_claude_guard_denies_read_payload
	test_claude_guard_allows_public_key_payload
	test_claude_guard_handles_grep_list_glob_payloads
	test_claude_installer_registers_expanded_secret_matcher
	test_antigravity_guard_blocks_search_and_list_tools
	test_transcript_scrub_redacts_pem_blocks
	test_privacy_helper_detects_secret_material
	test_privacy_helper_detects_secret_material_diff

	printf '\nTests passed: %d\nTests failed: %d\n' "$PASS" "$FAIL"
	[[ "$FAIL" -eq 0 ]]
	return $?
}

main "$@"
