#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
TEST_ROOT="$(mktemp -d -t aidevops-runtime-command-reconciliation.XXXXXX)"
TEST_HOME="$TEST_ROOT/home"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

mkdir -p \
	"$TEST_HOME/.aidevops/agents/commands" \
	"$TEST_HOME/.aidevops/agents/scripts/commands" \
	"$TEST_HOME/.config/opencode/command"
ln -s "$REPO_ROOT/.agents/scripts/lib" "$TEST_HOME/.aidevops/agents/scripts/lib"
printf '%s\n' '# build command' >"$TEST_HOME/.aidevops/agents/commands/aidevops-build-plus.md"
printf '%s\n' '# session command' >"$TEST_HOME/.aidevops/agents/scripts/commands/session-analysis.md"

HOME="$TEST_HOME"
export AIDEVOPS_AGENTS_DIR="$HOME/.aidevops/agents"
unset OPENCODE_CONFIG OPENCODE_CONFIG_DIR XDG_CONFIG_HOME
unset AIDEVOPS_OPENCODE_V2_ROOT AIDEVOPS_OPENCODE_V2_CONFIG_HOME AIDEVOPS_OPENCODE_V2_CONFIG_DIR
unset AIDEVOPS_INSTALL_OPENCODE2_PREVIEW
# Pin the V1 profile so shared-config generation does not depend on the host's
# global opencode binary (absent on CI runners).
export AIDEVOPS_OPENCODE_PROFILE=v1
# shellcheck source=../generate-runtime-config.sh
source "$REPO_ROOT/.agents/scripts/generate-runtime-config.sh"

printf '%s\n' '{"autoupdate":false,"agent":{}}' >"$TEST_HOME/.config/opencode/opencode.json"
if ! _opencode_managed_config_matches_source || ! _opencode_agent_output_matches_source; then
	printf '%s\n' 'FAIL: managed autoupdate=false failed parity verification' >&2
	exit 1
fi

printf '%s\n' '{"agent":{}}' >"$TEST_HOME/.config/opencode/opencode.json"
if _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: missing managed autoupdate setting passed parity verification' >&2
	exit 1
fi

printf '%s\n' '{"autoupdate":true,"agent":{},"custom":"preserve"}' >"$TEST_HOME/.config/opencode/opencode.json"
if _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: enabled OpenCode autoupdate passed parity verification' >&2
	exit 1
fi

_generate_for_runtime opencode agents >/dev/null
if ! jq -e '.autoupdate == false and .custom == "preserve"' "$TEST_HOME/.config/opencode/opencode.json" >/dev/null; then
	printf '%s\n' 'FAIL: unified OpenCode config generation did not disable autoupdate while preserving unrelated keys' >&2
	exit 1
fi
_generate_for_runtime opencode agents >/dev/null
if ! jq -e '.autoupdate == false and .custom == "preserve"' "$TEST_HOME/.config/opencode/opencode.json" >/dev/null; then
	printf '%s\n' 'FAIL: repeated unified OpenCode config generation did not preserve managed autoupdate state' >&2
	exit 1
fi

if _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: missing generated commands passed parity verification' >&2
	exit 1
fi

# GH#33484: bare aliases (/full-loop) are generator-owned. A pre-existing user
# file at a bare name is backed up before replacement, and a legacy-listed name
# with a live source is never pruned.
OPENCODE_CMD_DIR="$TEST_HOME/.config/opencode/command"
export AIDEVOPS_COMMAND_BACKUP_DIR="$TEST_ROOT/command-backups"
printf '%s\n' '---' 'description: loop' '---' '' '# full loop command' >"$TEST_HOME/.aidevops/agents/scripts/commands/full-loop.md"
printf '%s\n' '# user-authored session command' >"$OPENCODE_CMD_DIR/session-analysis.md"

_generate_commands_for_runtime opencode >/dev/null
if ! _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: complete generated command set failed parity verification' >&2
	exit 1
fi
for bare_name in full-loop session-analysis; do
	if ! cmp -s "$OPENCODE_CMD_DIR/$bare_name.md" "$OPENCODE_CMD_DIR/aidevops-$bare_name.md"; then
		printf 'FAIL: bare alias %s missing or differs from aidevops-%s\n' "$bare_name" "$bare_name" >&2
		exit 1
	fi
done
if ! grep -rqF 'user-authored session command' "$AIDEVOPS_COMMAND_BACKUP_DIR/opencode"; then
	printf '%s\n' 'FAIL: replaced user-authored bare command was not backed up' >&2
	exit 1
fi

printf '%s\n' '# stale bare alias' >"$OPENCODE_CMD_DIR/full-loop.md"
if _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: stale bare alias passed parity verification' >&2
	exit 1
fi
_generate_commands_for_runtime opencode >/dev/null
if [[ ! -f "$OPENCODE_CMD_DIR/full-loop.md" ]] || ! _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: generation did not restore the bare /full-loop alias' >&2
	exit 1
fi

printf '%s\n' '# stale generated session command' >"$TEST_HOME/.config/opencode/command/aidevops-session-analysis.md"
if _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: stale generated command content passed parity verification' >&2
	exit 1
fi

rm -f "$TEST_HOME/.config/opencode/command/aidevops-session-analysis.md"
if _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: deleted generated command was not detected' >&2
	exit 1
fi

_generate_for_runtime opencode commands >/dev/null
if ! _opencode_command_output_matches_source; then
	printf '%s\n' 'FAIL: normal runtime generation did not repair deleted command output' >&2
	exit 1
fi

# Adding isolated V2 must invalidate an otherwise current shared command cache.
v2_config="$HOME/.aidevops/runtimes/opencode-v2/config/opencode"
mkdir -p "$v2_config/commands" "$v2_config/command"
printf 'private\n' >"$OPENCODE_CMD_DIR/v1-only.md"
printf 'custom\n' >"$v2_config/commands/session-analysis.md"
printf 'legacy\n' >"$v2_config/command/agent-review.md"
if _opencode_command_output_matches_source; then
	printf 'FAIL: missing isolated V2 commands passed parity verification\n' >&2
	exit 1
fi
_generate_for_runtime opencode commands >/dev/null
for name in review-issue-pr full-loop aidevops-full-loop aidevops-build-plus; do
	[[ "$v2_config/commands/$name.md" -ef "$OPENCODE_CMD_DIR/$name.md" ]]
done
[[ ! -e "$v2_config/commands/v1-only.md" && ! -e "$v2_config/commands/agent-review.md" ]]
grep -qx custom "$v2_config/commands/session-analysis.md"
rm "$OPENCODE_CMD_DIR/review-issue-pr.md"
if _opencode_command_output_matches_source; then
	printf 'FAIL: missing inline /review-issue-pr passed parity verification\n' >&2
	exit 1
fi
_generate_for_runtime opencode commands >/dev/null
grep -qx 'agent: Build+' "$v2_config/commands/review-issue-pr.md"

FAIL_GENERATOR="$TEST_ROOT/fail-generator.sh"
printf '%s\n' '#!/usr/bin/env bash' 'exit 9' >"$FAIL_GENERATOR"
if bash -c '
	source "$1"
	print_info() { return 0; }
	print_success() { return 0; }
	print_warning() { return 0; }
	_run_generator "$2" "start" "success" "failure"
' _ "$REPO_ROOT/.agents/scripts/setup/modules/config.sh" "$FAIL_GENERATOR" 2>/dev/null; then
	printf '%s\n' 'FAIL: setup generator wrapper normalized runtime reconciliation failure' >&2
	exit 1
fi

# GH#38922: the verifier checks the keys of the profile that config generation
# selected. With a global OpenCode 2 and no override, V2 keys are the contract.
unset AIDEVOPS_OPENCODE_PROFILE OPENCODE_CONFIG
ln -s "$REPO_ROOT/.agents/scripts/opencode-runtime-profile.py" "$AGENTS_DIR/scripts/opencode-runtime-profile.py"
mkdir -p "$TEST_ROOT/global-v2"
printf '%s\n' '#!/usr/bin/env bash' 'printf "opencode v2.3.0\n"' >"$TEST_ROOT/global-v2/opencode"
chmod +x "$TEST_ROOT/global-v2/opencode"
PATH="$TEST_ROOT/global-v2:$PATH"
printf '%s\n' '{"update":"disable","agents":{}}' >"$TEST_HOME/.config/opencode/opencode.json"
if ! _opencode_managed_config_matches_source || ! _opencode_agent_output_matches_source; then
	printf '%s\n' 'FAIL: valid OpenCode 2 config failed parity verification' >&2
	exit 1
fi
printf '%s\n' '{"autoupdate":false,"agent":{}}' >"$TEST_HOME/.config/opencode/opencode.json"
if _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: V1 update key passed parity verification for a global OpenCode 2' >&2
	exit 1
fi
printf '%s\n' '{"update":"disable","agents":{},"providers":{"anthropic":{"settings":{"setCacheKey":true}}}}' >"$TEST_HOME/.config/opencode/opencode.json"
if _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: V2 config with unsupported providers.anthropic.settings.setCacheKey passed parity verification' >&2
	exit 1
fi
printf '%s\n' '{"update":"disable","agents":{},"provider":{"anthropic":{"options":{"setCacheKey":true}}}}' >"$TEST_HOME/.config/opencode/opencode.json"
if _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: V2 config with legacy provider.anthropic.options.setCacheKey passed parity verification' >&2
	exit 1
fi
printf '%s\n' '{"update":"disable","agents":{},"providers":{"anthropic":{"settings":{"timeout":60000}}}}' >"$TEST_HOME/.config/opencode/opencode.json"
if ! _opencode_managed_config_matches_source; then
	printf '%s\n' 'FAIL: valid V2 config with unrelated Anthropic settings failed parity verification' >&2
	exit 1
fi

# GH#41877: subagent-index regeneration is skipped on non-agent subcommands
# (`commands`) and deduplicated across back-to-back `all`/`agents` runs until
# bundle/custom sources or plugins.json change or the index file is removed.
INDEX_COUNT_FILE="$TEST_ROOT/subagent-index-calls"
cat >"$AGENTS_DIR/scripts/subagent-index-helper.sh" <<EOF_INDEX
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "$INDEX_COUNT_FILE" ]]; then
	read -r count <"$INDEX_COUNT_FILE" || count=0
fi
count=\$((count + 1))
printf '%s\n' "\$count" >"$INDEX_COUNT_FILE"
printf '<!--TOON:subagents[0]{folder,purpose,key_files}:-->\n' >"$AGENTS_DIR/subagent-index.toon"
exit 0
EOF_INDEX
chmod +x "$AGENTS_DIR/scripts/subagent-index-helper.sh"

_MAIN_RUNTIME_SOURCE_HASH=""
_regenerate_subagent_index_if_needed commands >/dev/null
if [[ -f "$INDEX_COUNT_FILE" ]]; then
	printf '%s\n' 'FAIL: commands subcommand regenerated subagent-index.toon unnecessarily' >&2
	exit 1
fi

_regenerate_subagent_index_if_needed all >/dev/null
_regenerate_subagent_index_if_needed all >/dev/null
if [[ "$(<"$INDEX_COUNT_FILE")" != "1" ]]; then
	printf 'FAIL: expected 1 subagent-index regeneration for unchanged sources, got %s\n' "$(<"$INDEX_COUNT_FILE")" >&2
	exit 1
fi

mkdir -p "$TEST_HOME/.config/aidevops"
printf '%s\n' '{"plugins":[{"name":"demo","enabled":true}]}' >"$TEST_HOME/.config/aidevops/plugins.json"
_regenerate_subagent_index_if_needed all >/dev/null
if [[ "$(<"$INDEX_COUNT_FILE")" != "2" ]]; then
	printf 'FAIL: plugins.json change did not trigger subagent-index regeneration (count=%s)\n' "$(<"$INDEX_COUNT_FILE")" >&2
	exit 1
fi

rm -f "$AGENTS_DIR/subagent-index.toon"
_regenerate_subagent_index_if_needed agents >/dev/null
if [[ "$(<"$INDEX_COUNT_FILE")" != "3" ]]; then
	printf 'FAIL: missing subagent-index.toon did not trigger regeneration (count=%s)\n' "$(<"$INDEX_COUNT_FILE")" >&2
	exit 1
fi

# GH#41877: compute_runtime_source_hash traverses symlinked AGENTS_DIR, honors
# .bundle-manifest + custom/ changes, and ignores node_modules.
BUNDLE_REAL="$TEST_ROOT/bundle-real"
mkdir -p "$BUNDLE_REAL/custom" "$BUNDLE_REAL/node_modules/pkg"
printf 'schema=1\nbundle_id=b1\ngit_sha=aaa111\n' >"$BUNDLE_REAL/.bundle-manifest"
printf '# custom\n' >"$BUNDLE_REAL/custom/note.md"
printf '{"name":"ignored"}\n' >"$BUNDLE_REAL/node_modules/pkg/package.json"
SYMLINK_AGENTS="$TEST_ROOT/agents-symlink"
ln -s "$BUNDLE_REAL" "$SYMLINK_AGENTS"
AGENTS_DIR="$SYMLINK_AGENTS"
hash_b1=$(compute_runtime_source_hash)
printf '{"name":"ignored-changed"}\n' >"$BUNDLE_REAL/node_modules/pkg/package.json"
hash_b1_nm=$(compute_runtime_source_hash)
if [[ "$hash_b1" != "$hash_b1_nm" ]]; then
	printf '%s\n' 'FAIL: node_modules edit invalidated runtime source hash' >&2
	exit 1
fi
printf 'schema=1\nbundle_id=b2\ngit_sha=bbb222\n' >"$BUNDLE_REAL/.bundle-manifest"
hash_b2=$(compute_runtime_source_hash)
if [[ "$hash_b1" == "$hash_b2" ]]; then
	printf '%s\n' 'FAIL: .bundle-manifest change did not invalidate runtime source hash' >&2
	exit 1
fi

# GH#42027: changing only volatile bundle_id preserves compute_runtime_source_hash
# and bundle-backed runtime cache hashes persist in ~/.aidevops/cache across
# immutable bundle swaps.
printf 'schema=1\nbundle_id=b3-new-deploy\ngit_sha=bbb222\n' >"$BUNDLE_REAL/.bundle-manifest"
hash_b3=$(compute_runtime_source_hash)
if [[ "$hash_b2" != "$hash_b3" ]]; then
	printf '%s\n' 'FAIL: volatile bundle_id change invalidated runtime source hash' >&2
	exit 1
fi
cache_file_b2=$(_runtime_cache_hash_file opencode)
if [[ "$cache_file_b2" != "$TEST_HOME/.aidevops/cache/runtime-config-source-hash-opencode" ]]; then
	printf 'FAIL: expected persistent bundle cache path, got %s\n' "$cache_file_b2" >&2
	exit 1
fi
mkdir -p "$(dirname "$cache_file_b2")"
printf '%s\n' "$hash_b2" >"$cache_file_b2"
BUNDLE_NEXT="$TEST_ROOT/bundle-next"
mkdir -p "$BUNDLE_NEXT/custom"
printf 'schema=1\nbundle_id=b4-swapped\ngit_sha=bbb222\n' >"$BUNDLE_NEXT/.bundle-manifest"
cp -p "$BUNDLE_REAL/custom/note.md" "$BUNDLE_NEXT/custom/note.md"
ln -sfn "$BUNDLE_NEXT" "$SYMLINK_AGENTS"
AGENTS_DIR="$SYMLINK_AGENTS"
hash_b4=$(compute_runtime_source_hash)
if [[ "$hash_b2" != "$hash_b4" ]]; then
	printf '%s\n' 'FAIL: swapping to identical-SHA bundle invalidated runtime source hash' >&2
	exit 1
fi
if ! _runtime_cache_is_current custom-test all "Custom" "$hash_b4" "$(_runtime_cache_hash_file opencode)" >/dev/null; then
	printf '%s\n' 'FAIL: persistent runtime cache did not survive immutable bundle swap' >&2
	exit 1
fi

printf '%s\n' 'PASS: runtime reconciliation detects drift, repairs output, and propagates failures'
exit 0
