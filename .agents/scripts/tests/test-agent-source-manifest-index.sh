#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test for GH#22291: private agent-source repos can publish compact
# agent-pack manifest capabilities without forcing startup-time deep reads.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
TEST_HOME=""
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local status="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$status" -eq 0 ]]; then
		echo "PASS $test_name"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo "FAIL $test_name"
		if [[ -n "$message" ]]; then
			echo "  $message"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

setup() {
	TEST_HOME=$(mktemp -d)
	trap teardown EXIT

	local agents_dir="$TEST_HOME/.aidevops/agents"
	mkdir -p "$agents_dir/scripts" "$agents_dir/configs" "$TEST_HOME/private-pack/.agents/example-agent"
	# GH#41328: derive entry scripts and their transitive sourced libraries.
	bash "$REPO_ROOT/.agents/scripts/fixture-dependency-derive.sh" copy \
		--root "$REPO_ROOT/.agents/scripts" \
		--dest "$agents_dir/scripts" \
		agent-sources-helper.sh subagent-index-helper.sh
	chmod +x "$agents_dir/scripts/agent-sources-helper.sh" "$agents_dir/scripts/subagent-index-helper.sh"

	cat >"$agents_dir/configs/agent-sources.json" <<JSON
{
  "version": "1.0.0",
  "sources": [
    {
      "name": "private-pack",
      "local_path": "$TEST_HOME/private-pack",
      "remote_url": "",
      "last_synced": ""
    }
  ]
}
JSON

	cat >"$TEST_HOME/private-pack/.agents/agent-pack.json" <<'JSON'
{
  "name": "Private Ops Pack",
  "version": "2.1.0",
  "domains": ["private-ops", "client-work"],
  "triggers": ["private ops", "client workflow"],
  "primary_agents": [{"name": "PrivateOps", "file": "example-agent/example-agent.md"}],
  "subagents": [{"name": "private-ops.audit", "file": "example-agent/audit.md"}],
  "commands": [{"name": "private-status", "file": "example-agent/private-status.md"}],
  "helpers": [{"name": "private-helper", "file": "example-agent/private-helper.sh"}],
  "required_secrets": [{"name": "PRIVATE_API_KEY"}],
  "outputs": [{"name": "report", "path": "~/.aidevops/.agent-workspace/work/private-pack/reports/"}],
  "sensitivity": "restricted",
  "upstream_candidate": true
}
JSON

	cat >"$TEST_HOME/private-pack/.agents/example-agent/example-agent.md" <<'EOF_AGENT'
---
mode: primary
---
# PrivateOps
EOF_AGENT
	return 0
}

teardown() {
	if [[ -n "$TEST_HOME" && -d "$TEST_HOME" ]]; then
		rm -rf "$TEST_HOME"
	fi
	return 0
}

test_sync_generates_capability_registry() {
	local output=""
	local status=0
	output=$(AIDEVOPS_AGENTS_DIR="$TEST_HOME/.aidevops/agents" HOME="$TEST_HOME" "$TEST_HOME/.aidevops/agents/scripts/agent-sources-helper.sh" sync 2>&1)
	status=$?
	if [[ "$status" -ne 0 ]]; then
		print_result "sync generates capability registry" 1 "$output"
		return 0
	fi

	local registry="$TEST_HOME/.aidevops/agents/agent-source-capabilities.toon"
	if grep -q '^<!--TOON:agent_source_capabilities\[1\]' "$registry" && \
		grep -q '^private-pack,Private Ops Pack,2.1.0,private-ops|client-work,private ops|client workflow,PrivateOps,private-ops.audit,private-status,private-helper,PRIVATE_API_KEY,report,restricted,true,ok$' "$registry"; then
		print_result "sync generates capability registry" 0
	else
		print_result "sync generates capability registry" 1 "capability row missing from $registry"
	fi
	return 0
}

test_subagent_index_includes_capability_registry() {
	local output=""
	local status=0
	output=$(AIDEVOPS_AGENTS_DIR="$TEST_HOME/.aidevops/agents" HOME="$TEST_HOME" "$TEST_HOME/.aidevops/agents/scripts/subagent-index-helper.sh" generate 2>&1)
	status=$?
	if [[ "$status" -ne 0 ]]; then
		print_result "subagent index includes capability registry" 1 "$output"
		return 0
	fi

	local index_file="$TEST_HOME/.aidevops/agents/subagent-index.toon"
	if grep -q '^<!--TOON:agent_source_capabilities\[1\]' "$index_file" && \
		grep -q '^private-pack,Private Ops Pack,2.1.0,private-ops|client-work,private ops|client workflow,PrivateOps,private-ops.audit,private-status,private-helper,PRIVATE_API_KEY,report,restricted,true,ok$' "$index_file"; then
		print_result "subagent index includes capability registry" 0
	else
		print_result "subagent index includes capability registry" 1 "capability row missing from index"
	fi
	return 0
}

test_sync_resolves_relative_agents_dir() {
	local output=""
	local status=0
	output=$(cd "$TEST_HOME" && AIDEVOPS_AGENTS_DIR=".aidevops/agents" HOME="$TEST_HOME" "$TEST_HOME/.aidevops/agents/scripts/agent-sources-helper.sh" sync 2>&1)
	status=$?
	if [[ "$status" -ne 0 ]]; then
		print_result "sync resolves relative agents dir" 1 "$output"
		return 0
	fi

	local registry="$TEST_HOME/.aidevops/agents/agent-source-capabilities.toon"
	if grep -q '^<!--TOON:agent_source_capabilities\[1\]' "$registry"; then
		print_result "sync resolves relative agents dir" 0
	else
		print_result "sync resolves relative agents dir" 1 "capability registry missing from $registry"
	fi
	return 0
}

test_check_validates_capability_cardinality() {
	local output=""
	local status=0
	output=$(AIDEVOPS_AGENTS_DIR="$TEST_HOME/.aidevops/agents" HOME="$TEST_HOME" "$TEST_HOME/.aidevops/agents/scripts/subagent-index-helper.sh" check 2>&1)
	status=$?
	if [[ "$status" -eq 0 && "$output" == *"Declared agent source capability rows: 1"* && "$output" == *"Actual agent source capability rows: 1"* ]]; then
		print_result "check validates capability cardinality" 0
	else
		print_result "check validates capability cardinality" 1 "$output"
	fi
	return 0
}

test_local_refresh() (
	set -e
	export HOME="$TEST_HOME"
	local agents="$HOME/.aidevops/agents" src="$HOME/private-pack/.agents"
	local helper="$agents/scripts/agent-sources-helper.sh" dest="$agents/custom/private-pack"
	local config="$HOME/.config/aidevops/agent-sources.json" other="$HOME/other/.agents"
	local registry="$agents/agent-source-capabilities.toon" index="$agents/subagent-index.toon"
	export AIDEVOPS_AGENTS_DIR="$HOME/.aidevops/runtime-bundles/test/agents"
	mkdir -p "$other" "$HOME/bin"
	printf '{"version":"1"}\n' >"$other/agent-pack.json"
	printf 'old\n' >"$src/helper.sh"
	"$helper" add "$HOME/other"
	"$helper" sync
	jq '.sources[] | select(.name=="other")' "$config" >"$HOME/other-before"
	printf '{"version":"2"}\n' >"$other/agent-pack.json"
	cp "$other/agent-pack.json" "$HOME/unpublished"
	mkdir "$HOME/private-pack/.git" "$HOME/other/.git"
	cat >"$HOME/bin/git" <<'SH'
#!/bin/sh
touch "$HOME/git-called"
exit 1
SH
	chmod +x "$HOME/bin/git"
	export PATH="$HOME/bin:$PATH"
	mv "$src" "$HOME/pack-tree"
	ln -s "$HOME/pack-tree" "$src"
	printf 'new\n' >"$src/helper.sh"
	touch -r "$dest/helper.sh" "$src/helper.sh"
	sed 's/2.1.0/2.2.0/' "$dest/agent-pack.json" >"$src/agent-pack.json"
	local -a refresh=("$helper" sync --local-only private-pack)
	"${refresh[@]}"
	diff -r "$HOME/pack-tree" "$dest"
	# Match setup's stable user state: the active bundle links custom/ out.
	local stable="$HOME/.aidevops/user-agents/custom"
	mkdir -p "$HOME/.aidevops/user-agents"
	mv "$agents/custom" "$stable"
	ln -s "$stable" "$agents/custom"
	printf 'mounted\n' >"$src/helper.sh"
	"${refresh[@]}"
	cmp "$src/helper.sh" "$stable/private-pack/helper.sh"
	cmp "$src/example-agent/example-agent.md" "$agents/example-agent.md"
	grep -q '^custom/private-pack/example-agent/,.*example-agent' "$index"
	# Do not claim a version when the declared entry point belongs elsewhere.
	mv "$agents/example-agent.md" "$HOME/primary-before"
	printf 'local guide\n' >"$agents/example-agent.md"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	grep -qx 'local guide' "$agents/example-agent.md"
	rm "$agents/example-agent.md"
	ln -s "$other/agent-pack.json" "$agents/example-agent.md"
	printf 'not deployed\n' >"$src/helper.sh"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	grep -qx 'mounted' "$dest/helper.sh"
	[[ "$(readlink "$agents/example-agent.md")" == "$other/agent-pack.json" ]]
	cp -p "$dest/helper.sh" "$src/helper.sh"
	mv "$HOME/primary-before" "$agents/example-agent.md"
	# A different link or a destination aliased as the source must fail closed.
	rm "$agents/custom"
	ln -s "$HOME/other" "$agents/custom"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	[[ ! -e "$HOME/other/private-pack" ]]
	rm "$agents/custom" "$src"
	ln -s "$stable" "$agents/custom"
	ln -s "$stable/private-pack" "$src"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	rm "$src"
	ln -s "$HOME/pack-tree" "$src"
	cmp "$other/agent-pack.json" "$HOME/unpublished"
	grep -q '"version":"1"' "$agents/custom/other/agent-pack.json"
	jq '.sources[] | select(.name=="other")' "$config" | cmp - "$HOME/other-before"
	local view
	for view in "$registry" "$index"; do
		grep -q '^private-pack,Private Ops Pack,2\.2\.0,' "$view"
		grep -q '^other,other,1,' "$view"
	done
	cp "$config" "$HOME/before"
	cp "$index" "$HOME/index-before"
	"${refresh[@]}"
	cmp "$index" "$HOME/index-before"
	cmp "$config" "$HOME/before"
	if "$helper" sync --local-only unknown 2>/dev/null; then return 1; fi
	if "$helper" sync --local-only ../other 2>/dev/null; then return 1; fi
	jq '.sources += [.sources[0]]' "$config" >"$HOME/duplicate.json"
	if AIDEVOPS_AGENT_SOURCES_CONFIG="$HOME/duplicate.json" "${refresh[@]}" 2>/dev/null; then return 1; fi
	rm "$src"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	mkdir "$src"
	if "${refresh[@]}" 2>/dev/null; then return 1; fi
	rmdir "$src"
	mv "$HOME/pack-tree" "$src"
	diff -r "$src" "$dest"
	sed 's/2.2.0/2.3.0/' "$dest/agent-pack.json" >"$src/agent-pack.json"
	printf '#!/bin/sh\nexit 0\n' >"$HOME/bin/rsync"
	chmod +x "$HOME/bin/rsync"
	local output
	if output=$("${refresh[@]}" 2>&1); then return 1; fi
	[[ "$output" != *"2.3.0"* && ! -e "$HOME/git-called" ]]
	cmp "$config" "$HOME/before"
	cmp "$index" "$HOME/index-before"
	grep -q '^private-pack,Private Ops Pack,2\.2\.0,' "$registry"
	return 0
)

test_sync_without_node_fails_open() {
	local path_without_node="$TEST_HOME/no-node-bin"
	mkdir -p "$path_without_node"

	local cmd=""
	local cmd_path=""
	# python3/gnumkdir are not Node and must stay available: on hosts whose
	# /usr/bin/mkdir is uutils (Ubuntu 25.10+), mkdir-exclusive.sh falls back to
	# one of them to preserve exclusive-create semantics (GH#40582). Without a
	# fallback in this fixture the sync aborts before reaching the Node check.
	for cmd in bash cat cp dirname find grep jq ln mkdir gnumkdir python3 readlink rm rsync sed; do
		cmd_path=$(command -v "$cmd")
		if [[ -n "$cmd_path" ]]; then
			ln -s "$cmd_path" "$path_without_node/$cmd"
		fi
	done

	# GH#40176: model a host without Node, not just an initially narrow PATH.
	# Production runtime normalization correctly appends system fallbacks; those
	# contain Node on Actions. Retain the real library's functions but restore
	# this fixture's tool inventory after initialization, only in its fake HOME.
	local fixture_scripts="$TEST_HOME/.aidevops/agents/scripts"
	cp "$fixture_scripts/runtime-env.sh" "$fixture_scripts/runtime-env-real.sh"
	cat >"$fixture_scripts/runtime-env.sh" <<'SH'
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/runtime-env-real.sh"
PATH="${AGENT_SOURCE_TEST_PATH:?}"
export PATH
SH

	local output=""
	local status=0
	output=$(AGENT_SOURCE_TEST_PATH="$path_without_node" PATH="$path_without_node" AIDEVOPS_AGENTS_DIR="$TEST_HOME/.aidevops/agents" HOME="$TEST_HOME" "$TEST_HOME/.aidevops/agents/scripts/agent-sources-helper.sh" sync 2>&1)
	status=$?

	local registry="$TEST_HOME/.aidevops/agents/agent-source-capabilities.toon"
	if [[ "$status" -eq 0 && "$output" == *"Node not found; skipping agent source capability registry generation."* && "$output" != *"node: command not found"* ]] && \
		grep -q '^<!--TOON:agent_source_capabilities\[0\]' "$registry"; then
		print_result "sync without node fails open" 0
	else
		print_result "sync without node fails open" 1 "$output"
	fi
	return 0
}

main() {
	setup
	test_sync_generates_capability_registry
	test_subagent_index_includes_capability_registry
	test_sync_resolves_relative_agents_dir
	test_check_validates_capability_cardinality
	test_local_refresh
	print_result "local refresh verifies one deployed pack and preserves unrelated state" "$?"
	test_sync_without_node_fails_open

	echo ""
	echo "Tests run: $TESTS_RUN"
	echo "Passed: $TESTS_PASSED"
	echo "Failed: $TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
