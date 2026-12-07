#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for Wave 8 setup warm-cache optimizations (GH#42038):
# 1. guard_rollout_repo_verify_skip_scan conservative fast-path
# 2. install-macos-app.sh build fingerprint skip/invalidation
# 3. setup_nostr_vpn TTL + content/binary fingerprint cache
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

assert_contains() {
	local haystack="$1"
	local needle="$2"
	local label="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		printf 'PASS: %s\n' "$label"
		passed=$((passed + 1))
	else
		printf 'FAIL: %s (missing %s)\n' "$label" "$needle" >&2
		failed=$((failed + 1))
	fi
	return 0
}

make_git_repo() {
	local dir="$1"
	mkdir -p "$dir"
	"$TEST_NATIVE_GIT" -C "$dir" init -q
	"$TEST_NATIVE_GIT" -C "$dir" config user.email test@example.com
	"$TEST_NATIVE_GIT" -C "$dir" config user.name Test
	return 0
}

stage_repo_verify_install_dir() {
	local install_dir="$1"
	mkdir -p "${install_dir}/.agents/scripts/setup" \
		"${install_dir}/.agents/hooks" \
		"${install_dir}/.agents/configs"
	local file=""
	for file in guard-rollout-cache-lib.sh git-hooks-path-lib.sh install-pre-push-guards.sh \
		repo-verify-config-lib.sh repo-verify-lock.py portable-stat.sh shared-constants.sh \
		pre-commit-hook.sh; do
		cp "${REPO_ROOT}/.agents/scripts/${file}" "${install_dir}/.agents/scripts/"
	done
	cp "${REPO_ROOT}"/.agents/hooks/*.sh "${install_dir}/.agents/hooks/"
	cp "${REPO_ROOT}/.agents/configs/repo-verify-defaults.conf" "${install_dir}/.agents/configs/"
	cp "${REPO_ROOT}/.agents/scripts/setup/_repo_verify_guard.sh" "${install_dir}/.agents/scripts/setup/"
	return 0
}

test_repo_verify_skip_scan() {
	local work="${TEST_ROOT}/repo-verify"
	local fake_home="${work}/home"
	local install_dir="${work}/source"
	stage_repo_verify_install_dir "$install_dir"
	mkdir -p "${fake_home}/.config/aidevops" "${fake_home}/.aidevops/logs"

	local r_opt_feat="${work}/opt-out-feature"
	local r_opt_verify="${work}/opt-out-verify"
	local r_empty="${work}/unregistered-empty"
	local r_rust="${work}/unregistered-rust"
	local r_node="${work}/unregistered-node"
	local r_py="${work}/unregistered-py-plain"

	local r=""
	for r in "$r_opt_feat" "$r_opt_verify" "$r_empty" "$r_rust" "$r_node" "$r_py"; do
		make_git_repo "$r"
	done
	printf '{"features":{"code_quality":false}}\n' >"${r_opt_feat}/.aidevops.json"
	printf '{"features":null,"verify":{"enabled":false}}\n' >"${r_opt_verify}/.aidevops.json"
	printf '[package]\nname = "demo"\n' >"${r_rust}/Cargo.toml"
	"$TEST_NATIVE_GIT" -C "$r_rust" add Cargo.toml
	"$TEST_NATIVE_GIT" -C "$r_rust" commit -q -m "add cargo"
	printf '{"scripts":{"lint":"true"}}\n' >"${r_node}/package.json"
	"$TEST_NATIVE_GIT" -C "$r_node" add package.json
	printf '[project]\nname = "demo"\n' >"${r_py}/pyproject.toml"

	local repos_file="${fake_home}/.config/aidevops/repos.json"
	jq -n \
		--arg a "$r_opt_feat" --arg b "$r_opt_verify" --arg c "$r_empty" \
		--arg d "$r_rust" --arg e "$r_node" --arg f "$r_py" \
		'{initialized_repos:[
			{path:$a,features:["code-quality"]},
			{path:$b,features:["code-quality"]},
			{path:$c,features:[]},
			{path:$d,features:[]},
			{path:$e,features:[]},
			{path:$f,features:[]}
		]}' >"$repos_file"

	local skipped_out=""
	skipped_out=$(
		# shellcheck source=/dev/null
		source "${install_dir}/.agents/scripts/guard-rollout-cache-lib.sh"
		guard_rollout_repo_verify_skip_scan "$repos_file" "$repos_file" "${install_dir}/.agents/configs/repo-verify-defaults.conf"
	)
	local skipped_count=""
	skipped_count=$(printf '%s\n' "$skipped_out" | grep -c '^/' || true)
	assert_eq "3" "$skipped_count" "skip_scan emits exactly 3 definite-skip repos"
	assert_contains "$skipped_out" "$r_opt_feat" "skip_scan includes feature opt-out"
	assert_contains "$skipped_out" "$r_opt_verify" "skip_scan includes verify opt-out with null features"
	assert_contains "$skipped_out" "$r_empty" "skip_scan includes unregistered no-evidence repo"

	local fallback_out=""
	fallback_out=$(
		# shellcheck source=/dev/null
		source "${install_dir}/.agents/scripts/guard-rollout-cache-lib.sh"
		guard_rollout_repo_verify_skip_scan "$repos_file" "$repos_file" "${work}/missing-defaults.conf"
	)
	local fallback_count=""
	fallback_count=$(printf '%s\n' "$fallback_out" | grep -c '^/' || true)
	assert_eq "2" "$fallback_count" "skip_scan omits unregistered repos when defaults file is missing"

	local stage_out=""
	stage_out=$(
		export HOME="$fake_home"
		export INSTALL_DIR="$install_dir"
		export AIDEVOPS_REPOS_FILE="$repos_file"
		print_info() {
			local msg="$1"
			printf '%s\n' "$msg"
			return 0
		}
		print_warning() {
			local msg="$1"
			printf 'WARN: %s\n' "$msg" >&2
			return 0
		}
		setup_track_configured() { return 0; }
		setup_track_skipped() { return 0; }
		# shellcheck source=/dev/null
		source "${install_dir}/.agents/scripts/setup/_repo_verify_guard.sh"
		setup_repo_verify_guard
	)
	assert_contains "$stage_out" "installed=2 registered=2 migrated=0 skipped=4 conflict=0 err=0 current=0" \
		"setup_repo_verify_guard migrates eligible repos and skips ineligible repos"
	return 0
}

write_gui_stub_tools() {
	local stub_bin="$1"
	local count_file="$2"
	mkdir -p "$stub_bin"
	printf '0\n' >"$count_file"

	cat >"${stub_bin}/uname" <<'STUB'
#!/usr/bin/env bash
printf 'Darwin\n'
STUB
	cat >"${stub_bin}/bun" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
	cat >"${stub_bin}/sips" <<'STUB'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "--out" ]]; then
		out="$2"
		shift 2
	else
		shift
	fi
done
[[ -n "$out" ]] && printf 'png' >"$out"
exit 0
STUB
	cat >"${stub_bin}/iconutil" <<'STUB'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "-o" ]]; then
		out="$2"
		shift 2
	else
		shift
	fi
done
[[ -n "$out" ]] && printf 'icns' >"$out"
exit 0
STUB
	cat >"${stub_bin}/swiftc" <<STUB
#!/usr/bin/env bash
out=""
while [[ \$# -gt 0 ]]; do
	if [[ "\$1" == "-o" ]]; then
		out="\$2"
		shift 2
	else
		shift
	fi
done
count=\$(<"${count_file}")
printf '%d\n' "\$((count + 1))" >"${count_file}"
printf '#!/usr/bin/env bash\nexit 0\n' >"\$out"
chmod 755 "\$out"
exit 0
STUB
	cat >"${stub_bin}/qlmanage" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
	chmod 755 "${stub_bin}/uname" "${stub_bin}/bun" "${stub_bin}/sips" \
		"${stub_bin}/iconutil" "${stub_bin}/swiftc" "${stub_bin}/qlmanage"
	return 0
}

seed_fake_gui_repo() {
	local fake_repo="$1"
	make_git_repo "$fake_repo"
	mkdir -p "${fake_repo}/packages/gui-desktop/scripts"
	cp "${REPO_ROOT}/packages/gui-desktop/scripts/install-macos-app.sh" \
		"${fake_repo}/packages/gui-desktop/scripts/install-macos-app.sh"
	printf '{"name":"fake-gui"}\n' >"${fake_repo}/package.json"
	printf '1.0.0\n' >"${fake_repo}/VERSION"
	local dep=""
	while IFS= read -r dep; do
		[[ -n "$dep" ]] || continue
		mkdir -p "${fake_repo}/${dep%/*}"
		: >"${fake_repo}/${dep}"
	done <<'DEPS'
node_modules/vite/bin/vite.js
node_modules/react/index.js
node_modules/react-icons/index.js
node_modules/@fontsource/courier-prime/index.css
node_modules/@fontsource/dm-mono/index.css
node_modules/@fontsource/dm-sans/index.css
node_modules/@fontsource/fredoka/index.css
node_modules/@fontsource/ibm-plex-mono/index.css
node_modules/@fontsource/ibm-plex-sans/index.css
node_modules/@fontsource/ibm-plex-serif/index.css
node_modules/@fontsource/inter/index.css
node_modules/@fontsource/mohave/index.css
node_modules/@fontsource/playpen-sans/index.css
node_modules/@fontsource/poppins/index.css
node_modules/@fontsource/source-sans-3/index.css
node_modules/@fontsource/source-serif-4/index.css
node_modules/@fontsource/tilt-neon/index.css
node_modules/@fontsource/ubuntu/index.css
node_modules/@fontsource/ubuntu-mono/index.css
node_modules/@fontsource/zilla-slab/index.css
DEPS
	return 0
}

test_gui_desktop_app_fingerprint() {
	local work="${TEST_ROOT}/gui-app"
	local fake_repo="${work}/repo"
	local app_dir="${work}/Applications"
	local stub_bin="${work}/bin"
	local count_file="${work}/swiftc.count"
	mkdir -p "$app_dir"
	seed_fake_gui_repo "$fake_repo"
	write_gui_stub_tools "$stub_bin" "$count_file"

	local script="${fake_repo}/packages/gui-desktop/scripts/install-macos-app.sh"
	local out=""

	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app cold run builds bundle"
	assert_eq "1" "$(<"$count_file")" "gui app cold run compiles once"

	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Up to date:" "gui app warm run skips rebuild"
	assert_eq "1" "$(<"$count_file")" "gui app warm run does not invoke swiftc"

	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --force --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app --force triggers rebuild"
	assert_eq "2" "$(<"$count_file")" "gui app --force increments swiftc count"

	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=1 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app env force triggers rebuild"
	assert_eq "3" "$(<"$count_file")" "gui app env force increments swiftc count"

	printf '1.0.1\n' >"${fake_repo}/VERSION"
	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app VERSION bump invalidates stamp"
	assert_eq "4" "$(<"$count_file")" "gui app VERSION bump compiles"

	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Up to date:" "gui app warm run after VERSION bump hits cache"
	assert_eq "4" "$(<"$count_file")" "gui app warm run after bump skips swiftc"

	rm -f "${app_dir}/aidevops.app/Contents/MacOS/aidevops-gui"
	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app missing executable invalidates cache"
	assert_eq "5" "$(<"$count_file")" "gui app missing executable recompiles"

	printf '\n# script content change\n' >>"$script"
	out=$(cd "$fake_repo" && PATH="${stub_bin}:${PATH}" AIDEVOPS_FORCE_GUI_DESKTOP_REBUILD=0 bash "$script" --app-dir "$app_dir")
	assert_contains "$out" "Installed " "gui app script content change invalidates stamp"
	assert_eq "6" "$(<"$count_file")" "gui app script content change recompiles"
	return 0
}

run_nostr_vpn_stage() {
	local fake_home="$1"
	local stub_bin="$2"
	local helper="$3"
	local app_path="$4"
	local app_helper="$5"
	local force_check="${6:-0}"
	local ttl="${7:-21600}"
	(
		export HOME="$fake_home"
		export PATH="${stub_bin}:${PATH}"
		export AIDEVOPS_NOSTR_VPN_HELPER="$helper"
		export AIDEVOPS_NOSTR_VPN_APP_PATH="$app_path"
		export AIDEVOPS_NOSTR_VPN_APP_HELPER="$app_helper"
		export AIDEVOPS_FORCE_NOSTR_VPN_CHECK="$force_check"
		export AIDEVOPS_NOSTR_VPN_CHECK_TTL_S="$ttl"
		print_info() {
			local msg="$1"
			printf '%s\n' "$msg"
			return 0
		}
		print_warning() {
			local msg="$1"
			printf 'WARN: %s\n' "$msg"
			return 0
		}
		print_success() {
			local msg="$1"
			printf '%s\n' "$msg"
			return 0
		}
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/setup/modules/tool-install-developer.sh"
		setup_nostr_vpn
	)
	return $?
}

test_nostr_vpn_ttl_cache() {
	local work="${TEST_ROOT}/nostr-vpn"
	local fake_home="${work}/home"
	local stub_bin="${work}/bin"
	local helper="${work}/nostr-vpn-helper.sh"
	local app_path="${work}/missing.app"
	local app_helper="${work}/missing-helper"
	local count_file="${work}/helper.count"
	local state_file="${work}/mock.state"
	local cache_file="${fake_home}/.aidevops/cache/nostr-vpn-check.state"
	mkdir -p "$fake_home" "$stub_bin"
	printf '0\n' >"$count_file"
	printf '0|Nostr VPN is up to date\n' >"$state_file"

	cat >"${stub_bin}/nvpn" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
	chmod 755 "${stub_bin}/nvpn"

	cat >"$helper" <<HELPER
#!/usr/bin/env bash
count=\$(<"${count_file}")
printf '%d\n' "\$((count + 1))" >"${count_file}"
IFS='|' read -r rc msg <"${state_file}"
printf '%s\n' "\$msg"
exit "\$rc"
HELPER
	chmod 755 "$helper"

	local out=""
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "1" "$(<"$count_file")" "nostr_vpn cold run invokes helper"
	assert_eq "true" "$([[ -f "$cache_file" ]] && printf true || printf false)" "nostr_vpn clean check writes cache"

	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_contains "$out" "Nostr VPN check cached (current)" "nostr_vpn warm run hits TTL cache"
	assert_eq "1" "$(<"$count_file")" "nostr_vpn warm run skips helper"

	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper" "1")
	assert_eq "2" "$(<"$count_file")" "nostr_vpn force flag bypasses cache"

	printf '\n# helper revision\n' >>"$helper"
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "3" "$(<"$count_file")" "nostr_vpn helper content change invalidates cache"

	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "3" "$(<"$count_file")" "nostr_vpn warm run after helper change hits cache"

	local cached_ts="" cached_fp=""
	IFS=$'\t' read -r cached_ts cached_fp <"$cache_file"
	printf '1000\t%s\n' "$cached_fp" >"$cache_file"
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "4" "$(<"$count_file")" "nostr_vpn expired TTL re-runs helper"

	printf '0|UPDATE: nvpn 0.3.0 available\n' >"$state_file"
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper" "1")
	assert_eq "5" "$(<"$count_file")" "nostr_vpn forced update notice runs helper"
	assert_eq "false" "$([[ -f "$cache_file" ]] && printf true || printf false)" "nostr_vpn forced UPDATE invalidates prior clean cache"

	printf '0|ACTION: restart daemon\n' >"$state_file"
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "6" "$(<"$count_file")" "nostr_vpn action notice runs helper"
	assert_eq "false" "$([[ -f "$cache_file" ]] && printf true || printf false)" "nostr_vpn does not cache ACTION notice"

	printf '1|network error\n' >"$state_file"
	out=$(run_nostr_vpn_stage "$fake_home" "$stub_bin" "$helper" "$app_path" "$app_helper")
	assert_eq "7" "$(<"$count_file")" "nostr_vpn failing check runs helper"
	assert_eq "false" "$([[ -f "$cache_file" ]] && printf true || printf false)" "nostr_vpn does not cache non-zero exit"
	return 0
}

main() {
	test_repo_verify_skip_scan
	test_gui_desktop_app_fingerprint
	test_nostr_vpn_ttl_cache
	printf '\nWave 8 warm-cache tests: %d passed, %d failed\n' "$passed" "$failed"
	[[ "$failed" -eq 0 ]] || return 1
	return 0
}

main "$@"
