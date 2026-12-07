#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for Wave 9 setup deploy & lock optimizations:
# 1. --stage source-access bypasses setup-noninteractive.lock.d
# 2. Clean-commit active runtime bundle skips redundant restage/activation
# 3. _deploy_agents_copy excludes __pycache__/*.pyc and _count_deployed_agent_files prunes node_modules
# 4. Async .pruning.* eviction returns immediately after atomic mv and reaps cleanly
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
TEST_NATIVE_GIT="$(command -p -v git)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

passed=0
failed=0

assert_eq() {
	local expected="$1"
	local actual="$2"
	local label="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$label"
		passed=$((passed + 1))
	else
		printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
		failed=$((failed + 1))
	fi
	return 0
}

test_source_access_stage_skips_deploy_lock() {
	local rc=0
	(
		SETUP_STAGE_OPENCODE="setup_opencode_cli"
		SETUP_STAGE_AGENTS="deploy_aidevops_agents"
		SETUP_STAGE_RUNTIME_CONFIG="reconcile_runtime_config"
		SETUP_STAGE_SOURCE_ACCESS="setup_source_access_broker"
		SETUP_STAGE_HOOKS="setup_safety_hooks"
		SETUP_STAGE_TABBY="setup_tabby"
		SETUP_STAGE_PULSE="setup_supervisor_pulse"
		SETUP_STAGE_GUI_DESKTOP="setup_gui_desktop_app"
		SETUP_STAGE_AI_SESSION="setup_ai_session_incremental"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/setup-interface.sh"

		_setup_stage_requires_noninteractive_lock "source-access" && exit 10
		_setup_stage_requires_noninteractive_lock "setup_source_access_broker" && exit 11
		_setup_stage_requires_noninteractive_lock "" || exit 12
		_setup_stage_requires_noninteractive_lock "agents" || exit 13
		_setup_stage_requires_noninteractive_lock "full" || exit 14
		_setup_stage_requires_noninteractive_lock "runtime-config" || exit 15
		_setup_stage_requires_noninteractive_lock "pulse" || exit 16
		_setup_stage_requires_noninteractive_lock "ai-session" || exit 17
		exit 0
	) || rc=$?
	assert_eq "0" "$rc" "source-access stage bypasses deployment mutex while deploy stages keep it"
	return 0
}

make_clean_bundle_repo() {
	local repo="$1"
	mkdir -p "${repo}/.agents/scripts"
	printf '9.9.9\n' >"${repo}/VERSION"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${repo}/aidevops.sh"
	chmod 755 "${repo}/aidevops.sh"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${repo}/.agents/scripts/helper.sh"
	chmod 755 "${repo}/.agents/scripts/helper.sh"
	local i=1
	while [[ "$i" -le 105 ]]; do
		printf '# doc %d\n' "$i" >"${repo}/.agents/doc-${i}.md"
		i=$((i + 1))
	done
	"$TEST_NATIVE_GIT" -C "$repo" init -q
	"$TEST_NATIVE_GIT" -C "$repo" config user.email test@example.com
	"$TEST_NATIVE_GIT" -C "$repo" config user.name Test
	"$TEST_NATIVE_GIT" -C "$repo" config commit.gpgsign false
	"$TEST_NATIVE_GIT" -C "$repo" add -A
	"$TEST_NATIVE_GIT" -C "$repo" commit -q -m "initial fixture"
	return 0
}

test_clean_commit_skips_bundle_restage() {
	local work="${TEST_ROOT}/clean-skip"
	local fake_home="${work}/home"
	local repo="${work}/repo"
	local target_dir="${fake_home}/.aidevops/agents"
	local plugins_file="${fake_home}/.config/aidevops/plugins.json"
	mkdir -p "${fake_home}/.aidevops" "${fake_home}/.config/aidevops"
	make_clean_bundle_repo "$repo"

	local rc=0
	(
		export HOME="$fake_home"
		export INSTALL_DIR="$repo"
		export AIDEVOPS_LIFECYCLE_DISABLED=1
		print_info() { return 0; }
		print_warning() { return 0; }
		print_success() { return 0; }
		print_error() { return 0; }
		deploy_plugins() { return 0; }
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/portable-stat.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/runtime-bundle-lease.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/agent-runtime.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/plugins.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/agent-deploy.sh"

		_runtime_bundle_stage "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" || exit 20
		_runtime_bundle_activate "$target_dir" "$_AIDEVOPS_STAGED_BUNDLE_DIR" || exit 21

		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" || exit 22
		# Verify deploy_aidevops_agents skips restaging on clean matching commit.
		local active_before="" active_after=""
		active_before=$(_runtime_bundle_resolve_root "$target_dir")
		pin_aidevops_active_runtime_bundle_root() { return 0; }
		_deploy_stable_buzz_plugin() { return 0; }
		_install_canonical_git_guard_shim() { return 0; }
		_sync_agent_bin_shims() { return 0; }
		_write_deployed_agents_sha() { return 0; }
		_restart_opencode_v2_service_after_deploy() { return 0; }
		deploy_aidevops_agents || exit 33
		active_after=$(_runtime_bundle_resolve_root "$target_dir")
		[[ "$active_before" == "$active_after" ]] || exit 34
		AIDEVOPS_FORCE_REDEPLOY_AGENTS=1 _runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 23
		CLEAN_MODE=true _runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 24
		AIDEVOPS_UPDATE_ROLLBACK_RECEIPT="${work}/receipt" _runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 25

		printf '# dirty edit\n' >>"${repo}/.agents/scripts/helper.sh"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 26
		"$TEST_NATIVE_GIT" -C "$repo" checkout -- .agents/scripts/helper.sh
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" || exit 27

		printf 'untracked\n' >"${repo}/.agents/untracked.md"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 28
		rm -f "${repo}/.agents/untracked.md"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" || exit 29

		printf '{"plugins":[]}\n' >"$plugins_file"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 30
		rm -f "$plugins_file"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" || exit 31

		printf '# commit 2\n' >>"${repo}/.agents/scripts/helper.sh"
		"$TEST_NATIVE_GIT" -C "$repo" add .agents/scripts/helper.sh
		"$TEST_NATIVE_GIT" -C "$repo" commit -q -m "second commit"
		_runtime_bundle_active_matches_clean_source "$repo" "${repo}/.agents" "$target_dir" "$plugins_file" && exit 32
		exit 0
	) || rc=$?
	assert_eq "0" "$rc" "clean-source fast-path matches identical clean commit and invalidates on dirty/config/commit/force changes"
	return 0
}

test_copy_excludes_pycache_and_count_prunes_node_modules() {
	local work="${TEST_ROOT}/copy-count"
	local src="${work}/src"
	local dst="${work}/dst"
	local ext_nm="${work}/ext-node-modules"
	mkdir -p "${src}/scripts/__pycache__" "$dst" "$ext_nm"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${src}/scripts/ok.sh"
	printf 'bytecode\n' >"${src}/scripts/__pycache__/ok.cpython-312.pyc"
	printf 'bytecode\n' >"${src}/scripts/orphan.pyc"
	printf '# readme\n' >"${src}/AGENTS.md"
	local i=1
	while [[ "$i" -le 25 ]]; do
		printf 'pkg %d\n' "$i" >"${ext_nm}/file-${i}.js"
		i=$((i + 1))
	done

	local count=""
	count=$(
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/agent-deploy.sh"
		_deploy_agents_copy "$src" "$dst" || exit 40
		[[ -f "${dst}/scripts/ok.sh" ]] || exit 41
		[[ ! -e "${dst}/scripts/__pycache__" ]] || exit 42
		[[ ! -e "${dst}/scripts/orphan.pyc" ]] || exit 43
		mkdir -p "${dst}/plugins/opencode-aidevops"
		ln -s "$ext_nm" "${dst}/plugins/opencode-aidevops/node_modules"
		_count_deployed_agent_files "$dst"
	)
	assert_eq "2" "$count" "_deploy_agents_copy excludes __pycache__/*.pyc and _count_deployed_agent_files prunes symlinked node_modules"
	return 0
}

test_async_bundle_eviction_returns_immediately_and_reaps() {
	local work="${TEST_ROOT}/async-evict"
	local fake_home="${work}/home"
	local bundles_dir="${fake_home}/.aidevops/runtime-bundles"
	local candidate="${bundles_dir}/old-bundle"
	mkdir -p "${candidate}/agents/scripts"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${candidate}/agents/scripts/helper.sh"

	local rc=0
	(
		export HOME="$fake_home"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/portable-stat.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/runtime-bundle-lease.sh"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/agent-deploy.sh"

		AIDEVOPS_RUNTIME_BUNDLE_PRUNE_ASYNC=1 _runtime_bundle_evict_candidate "$bundles_dir" "$candidate" "" "4096" || exit 50
		[[ ! -d "$candidate" ]] || exit 51
		local tries=0
		while [[ "$tries" -lt 50 ]]; do
			local leftover=""
			leftover=$(find "$bundles_dir" -maxdepth 1 -name '.pruning.*' -print -quit 2>/dev/null || true)
			[[ -z "$leftover" ]] && exit 0
			sleep 0.1
			tries=$((tries + 1))
		done
		exit 52
	) || rc=$?
	assert_eq "0" "$rc" "async eviction removes candidate immediately and detached reaper deletes .pruning.* dir"
	return 0
}

main() {
	test_source_access_stage_skips_deploy_lock
	test_clean_commit_skips_bundle_restage
	test_copy_excludes_pycache_and_count_prunes_node_modules
	test_async_bundle_eviction_returns_immediately_and_reaps
	printf '\nWave 9 deploy/lock tests: %d passed, %d failed\n' "$passed" "$failed"
	[[ "$failed" -eq 0 ]] || return 1
	return 0
}

main "$@"
