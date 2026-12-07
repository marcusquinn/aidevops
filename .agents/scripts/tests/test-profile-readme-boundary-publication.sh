#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Publication, recovery and canonical-safety scenarios.
# Sourced by test-profile-readme-boundary.sh (GH#41811); not run alone.

test_chart_assets_publish_and_chart_only_changes_are_not_skipped() {
	local test_name="daily chart assets publish together and chart-only repairs commit without refetch"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="$TEST_DIR/home" fixture_repo="$TEST_DIR/profile-repo"
	local fixture_remote="$TEST_DIR/profile-remote.git" helper_dir="$TEST_DIR/helper"
	local stub_bin="$TEST_DIR/bin" output="$TEST_DIR/output" calls="$TEST_DIR/graphql-calls"
	mkdir -p "$helper_dir" "$fixture_home" "$stub_bin"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	cat >"$stub_bin/gh" <<'PY'
#!/usr/bin/env python3
import json, os, re, sys
if sys.argv[1:3] != ["api", "graphql"]:
    sys.exit(1)
request = json.load(sys.stdin)
with open(os.environ["PROFILE_TEST_GRAPHQL_CALLS"], "a") as out:
    out.write("query\n")
user = {"login": request["variables"]["login"]}
if "createdAt" in request["query"]:
    user["createdAt"] = "2020-01-17T00:00:00Z"
else:
    user.update({key: {"contributionCalendar": {"totalContributions": 21}}
                 for key in re.findall(r"(m\d+):contributionsCollection", request["query"])})
print(json.dumps({"data": {"user": user}}))
PY
	chmod +x "$stub_bin/gh"
	local phase="" first_calls=0 before_head=""
	for phase in initial chart-only; do
		if [[ "$phase" == chart-only ]]; then
			git -C "$fixture_repo" fetch origin >/dev/null 2>&1
			git -C "$fixture_repo" reset --hard origin/main >/dev/null
			printf 'outdated chart\n' >"$fixture_repo/assets/contributions/total-light.svg"
			git -C "$fixture_repo" add assets/contributions/total-light.svg
			git -C "$fixture_repo" commit -m 'test: simulate stale image' >/dev/null
			git -C "$fixture_repo" push origin main >/dev/null 2>&1
		fi
		before_head=$(git --git-dir="$fixture_remote" rev-parse main)
		if ! HOME="$fixture_home" PATH="$stub_bin:${SOURCE_HELPER%/*}:$PATH" \
			PROFILE_TEST_GRAPHQL_CALLS="$calls" \
			AIDEVOPS_REPOS_FILE="$fixture_home/.config/aidevops/repos.json" \
			AIDEVOPS_WORKTREE_BASE_DIR="$TEST_DIR/worktrees" \
			bash "$helper_dir/profile-readme-helper.sh" update >"$output" 2>&1; then
			print_helper_failure "$test_name" "$phase update failed" "$output"
			return 0
		fi
		if [[ "$(git --git-dir="$fixture_remote" rev-list --count "$before_head..main")" != 1 ]] ||
			! git --git-dir="$fixture_remote" show main:assets/contributions/total-light.svg | grep -q '<svg' ||
			! git --git-dir="$fixture_remote" show main:README.md | grep -q 'TOTAL-CONTRIBUTIONS-START'; then
			print_result "$test_name" 1 "$phase publication missing chart or commit"
			return 0
		fi
		if [[ "$phase" == initial ]]; then
			first_calls=$(wc -l <"$calls" | tr -d ' ')
		elif [[ "$(wc -l <"$calls" | tr -d ' ')" != "$first_calls" ]]; then
			print_result "$test_name" 1 "same-day asset repair unexpectedly queried GitHub"
			return 0
		fi
	done
	print_result "$test_name" 0
	return 0
}

test_update_preserves_manual_sections() {
	local test_name="profile update publishes once from a linked worktree and preserves the canonical checkout"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"

	mkdir -p "${helper_dir}" "${fixture_home}"
	install_helper_with_libs "${helper_dir}"

	write_stub_dependencies "${helper_dir}"
	create_profile_repo_fixture "${fixture_home}" "${fixture_repo}" "${fixture_remote}"

	local before_file="${TEST_DIR}/before.md"
	local after_file="${TEST_DIR}/after.md"
	local update_output="${TEST_DIR}/update-output"
	cp "${fixture_repo}/README.md" "${before_file}"
	local canonical_head_before=""
	local remote_head_before=""
	canonical_head_before=$(git -C "$fixture_repo" rev-parse HEAD)
	remote_head_before=$(git --git-dir="$fixture_remote" rev-parse main)

	if ! HOME="${fixture_home}" \
		PATH="${SOURCE_HELPER%/*}:${PATH}" \
		AIDEVOPS_REPOS_FILE="${fixture_home}/.config/aidevops/repos.json" \
		AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
		bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "helper update command failed" "$update_output"
		return 0
	fi

	read_remote_readme "$fixture_remote" "$after_file"

	local before_static
	local after_static
	before_static="$(strip_dynamic_sections "${before_file}")"
	after_static="$(strip_dynamic_sections "${after_file}")"

	if [[ "${before_static}" != "${after_static}" ]]; then
		print_result "${test_name}" 1 "content outside STATS/UPDATED markers changed"
		return 0
	fi

	if ! grep -q 'ManualBadgeA' "${after_file}" || ! grep -q 'ManualBadgeB' "${after_file}"; then
		print_result "${test_name}" 1 "manual badge lines missing after update"
		return 0
	fi
	if [[ "$canonical_head_before" != "$(git -C "$fixture_repo" rev-parse HEAD)" ]] ||
		[[ -n "$(git -C "$fixture_repo" status --porcelain --untracked-files=all)" ]] ||
		! cmp -s "$before_file" "${fixture_repo}/README.md"; then
		print_result "${test_name}" 1 "canonical profile checkout changed"
		return 0
	fi
	if [[ "$(git --git-dir="$fixture_remote" rev-list --count "${remote_head_before}..main")" != "1" ]]; then
		print_result "${test_name}" 1 "remote did not receive exactly one generated README commit"
		return 0
	fi
	if [[ "$(git -C "$fixture_repo" worktree list --porcelain | grep -c '^worktree ' || true)" != "1" ]] ||
		grep -q 'BLOCKED by canonical Git guard' "$update_output"; then
		print_result "${test_name}" 1 "publication worktree was not cleaned or canonical guard blocked publication"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

profile_publication_trees() {
	local profile_repo="$1"
	git -C "$profile_repo" worktree list --porcelain | sed -n 's/^worktree //p' | grep -- '-profile-readme-' || true
	return 0
}

# GH#36543: a failed retirement must not leak its tree forever. Later runs sweep
# earlier clean, published trees through the guarded path and keep dirty ones.
test_update_sweeps_prior_publication_worktrees() {
	local test_name="profile update sweeps earlier clean publication trees and preserves dirty ones"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home" fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git" helper_dir="${TEST_DIR}/helper"
	local refusing_helper="${TEST_DIR}/refusing-worktree-helper.sh" output_file="${TEST_DIR}/update-output"
	local phase="" tree_a="" tree_b="" intent_dir="" remaining=""
	local registry_dir="${fixture_home}/.aidevops/.agent-workspace"
	local registry_db="${registry_dir}/worktree-registry.db"

	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$refusing_helper"
	chmod +x "$refusing_helper"
	intent_dir="$(git -C "$fixture_repo" rev-parse --path-format=absolute --git-common-dir)/aidevops-profile-publication-intents"

	for phase in refused-a refused-b sweep sweep-recheck; do
		local worktree_helper="$refusing_helper" min_age="" run_output="$output_file"
		if [[ "$phase" == sweep || "$phase" == sweep-recheck ]]; then
			worktree_helper="${helper_dir}/worktree-helper.sh"
			min_age=0
		fi
		if [[ "$phase" == sweep ]]; then
			tree_b=$(profile_publication_trees "$fixture_repo" | grep -vxF -- "$tree_a" || true)
			[[ -n "$tree_b" ]] && printf 'local edit\n' >"${tree_b}/unpublished-note"
		fi
		if [[ "$phase" == sweep-recheck ]]; then
			# macOS and legacy-guard hosts quarantine a dead publisher's lease for
			# WORKTREE_OWNER_DEAD_COOLDOWN_MINUTES before the clean tree may retire
			# (GH#36741). Linux managed leases release at once, so recheck only when
			# the first sweep preserved the clean tree, aging that first observation
			# as a later hourly run would.
			[[ -e "$tree_a" ]] || continue
			local dead_seen="" tree_a_sql="${tree_a//\'/\'\'}"
			if ! dead_seen=$(sqlite3 "$registry_db" \
				"SELECT COALESCE(owner_dead_seen_at, '') FROM worktree_owners WHERE worktree_path = '${tree_a_sql}';") ||
				[[ -z "$dead_seen" ]]; then
				print_helper_failure "$test_name" "clean earlier tree survived without a dead-owner observation (a=${tree_a##*/})" "$output_file"
				return 0
			fi
			run_output="${TEST_DIR}/update-output-recheck"
			if ! sqlite3 "$registry_db" \
				"UPDATE worktree_owners SET owner_dead_seen_at = '2000-01-01T00:00:00Z' WHERE worktree_path = '${tree_a_sql}' AND COALESCE(owner_dead_seen_at, '') != '';"; then
				print_helper_failure "$test_name" "could not age clean earlier tree's dead-owner observation" "$output_file"
				return 0
			fi
		fi
		HOME="$fixture_home" \
			PATH="${REAL_GIT%/*}:${PATH}:${SOURCE_HELPER%/*}" \
			WORKTREE_REGISTRY_DIR="$registry_dir" \
			WORKTREE_REGISTRY_DB="$registry_db" \
			AIDEVOPS_REPOS_FILE="${fixture_home}/.config/aidevops/repos.json" \
			AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
			AIDEVOPS_WORKTREE_TRASH_ROOT="${TEST_DIR}/recovery" \
			AIDEVOPS_PROFILE_WORKTREE_HELPER="$worktree_helper" \
			AIDEVOPS_PROFILE_PUBLICATION_SWEEP_MIN_AGE_SECS="$min_age" \
			bash "${helper_dir}/profile-readme-helper.sh" update >"$run_output" 2>&1 || true
		[[ "$phase" == refused-a ]] && tree_a=$(profile_publication_trees "$fixture_repo")
	done
	[[ ! -f "${TEST_DIR}/update-output-recheck" ]] || cat "${TEST_DIR}/update-output-recheck" >>"$output_file"

	remaining=$(profile_publication_trees "$fixture_repo")
	if [[ -z "$tree_a" || -z "$tree_b" || "$tree_a" == *$'\n'* ]] ||
		[[ "$remaining" != "$tree_b" || -e "$tree_a" ]] ||
		[[ -e "${intent_dir}/${tree_a##*/}.json" || ! -f "${intent_dir}/${tree_b##*/}.json" ]] ||
		[[ "$(cat "${tree_b}/unpublished-note" 2>/dev/null)" != 'local edit' ]] ||
		! grep -q 'Profile publication sweep: retired 1 earlier worktree(s); 1 preserved' "$output_file"; then
		print_helper_failure "$test_name" "expected only the dirty earlier tree to remain (a=${tree_a##*/} b=${tree_b##*/})" "$output_file"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

# GH#37159: a retained backlog must not starve refresh. Recovery is bounded by
# count and examined trees; the run still completes and leaves the rest protected.
test_update_bounds_recovery_with_retained_backlog() {
	local test_name="profile update bounds recovery per run with a retained backlog"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home" fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git" helper_dir="${TEST_DIR}/helper"
	local refusing_helper="${TEST_DIR}/refusing-worktree-helper.sh" output_file="${TEST_DIR}/update-output"
	local registry_dir="${fixture_home}/.aidevops/.agent-workspace"
	local registry_db="${registry_dir}/worktree-registry.db"
	local run=0 before=0 after=0 status=0 worktree_helper="" min_age="" cap="" remote_before="" remote_after=""

	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$refusing_helper"
	chmod +x "$refusing_helper"

	for run in 1 2 3 4 5 6 7 8 9 10 11 12; do
		worktree_helper="$refusing_helper" min_age="" cap=""
		if [[ "$run" -eq 12 ]]; then
			worktree_helper="${helper_dir}/worktree-helper.sh" min_age=0 cap=1
		fi
		if [[ "$run" -eq 12 ]]; then
			before=$(profile_publication_trees "$fixture_repo" | grep -c . || true)
			remote_before=$(git -C "$fixture_remote" rev-parse main)
			sed -i.bak 's/"today_hours":1.0/"today_hours":7.5/' "${helper_dir}/screen-time-helper.sh"
		fi
		status=0
		HOME="$fixture_home" \
			PATH="${REAL_GIT%/*}:${PATH}:${SOURCE_HELPER%/*}" \
			WORKTREE_REGISTRY_DIR="$registry_dir" \
			WORKTREE_REGISTRY_DB="$registry_db" \
			AIDEVOPS_REPOS_FILE="${fixture_home}/.config/aidevops/repos.json" \
			AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
			AIDEVOPS_WORKTREE_TRASH_ROOT="${TEST_DIR}/recovery" \
			AIDEVOPS_PROFILE_WORKTREE_HELPER="$worktree_helper" \
			AIDEVOPS_PROFILE_PUBLICATION_SWEEP_MIN_AGE_SECS="$min_age" \
			AIDEVOPS_PROFILE_PUBLICATION_SWEEP_CAP="$cap" \
			bash "${helper_dir}/profile-readme-helper.sh" update >"$output_file" 2>&1 || status=$?
	done
	after=$(profile_publication_trees "$fixture_repo" | grep -c . || true)
	remote_after=$(git -C "$fixture_remote" rev-parse main)

	if [[ "$status" -ne 0 ]] || [[ "$remote_before" == "$remote_after" ]] || [[ "$before" -lt 11 ]] || [[ "$after" -lt $((before - 1)) ]] ||
		! grep -q 'Profile publication sweep: bound reached' "$output_file" ||
		grep -q 'could not create profile publication worktree' "$output_file"; then
		print_helper_failure "$test_name" "expected bounded recovery with retained backlog (before=${before} after=${after} status=${status})" "$output_file"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_update_dry_run_is_canonical_safe() {
	local test_name="profile update dry-run leaves canonical checkout and remote unchanged"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local output_file="${TEST_DIR}/dry-run-output"
	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"

	local canonical_head_before=""
	local remote_head_before=""
	canonical_head_before=$(git -C "$fixture_repo" rev-parse HEAD)
	remote_head_before=$(git --git-dir="$fixture_remote" rev-parse main)
	if ! HOME="$fixture_home" \
		PATH="${SOURCE_HELPER%/*}:${PATH}" \
		AIDEVOPS_REPOS_FILE="${fixture_home}/.config/aidevops/repos.json" \
		AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
		bash "$helper_path" update --dry-run >"$output_file" 2>&1; then
		print_helper_failure "$test_name" "dry-run command failed" "$output_file"
		return 0
	fi
	if ! grep -q 'DRY RUN' "$output_file" ||
		[[ "$canonical_head_before" != "$(git -C "$fixture_repo" rev-parse HEAD)" ]] ||
		[[ "$remote_head_before" != "$(git --git-dir="$fixture_remote" rev-parse main)" ]] ||
		[[ -n "$(git -C "$fixture_repo" status --porcelain --untracked-files=all)" ]] ||
		[[ "$(git -C "$fixture_repo" worktree list --porcelain | grep -c '^worktree ' || true)" != "1" ]]; then
		print_result "$test_name" 1 "dry-run mutated state or left a publication worktree"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_update_prepublication_failure_is_canonical_safe() {
	local test_name="profile update pre-publication failure leaves canonical checkout unchanged"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local before_file="${TEST_DIR}/before.md"
	local output_file="${TEST_DIR}/failed-update-output"
	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	git -C "$fixture_repo" remote set-url origin "${TEST_DIR}/missing-remote.git"
	cp "${fixture_repo}/README.md" "$before_file"
	local canonical_head_before=""
	canonical_head_before=$(git -C "$fixture_repo" rev-parse HEAD)

	if HOME="$fixture_home" \
		AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
		bash "$helper_path" update >"$output_file" 2>&1; then
		print_helper_failure "$test_name" "update unexpectedly succeeded with an unavailable remote" "$output_file"
		return 0
	fi
	if [[ "$canonical_head_before" != "$(git -C "$fixture_repo" rev-parse HEAD)" ]] ||
		[[ -n "$(git -C "$fixture_repo" status --porcelain --untracked-files=all)" ]] ||
		! cmp -s "$before_file" "${fixture_repo}/README.md" ||
		[[ "$(git -C "$fixture_repo" worktree list --porcelain | grep -c '^worktree ' || true)" != "1" ]]; then
		print_helper_failure "$test_name" "failed update changed canonical state or leaked a worktree" "$output_file"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_internal_override_rejects_canonical_checkout() {
	local test_name="profile publication override rejects a canonical checkout target"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	local canonical_head_before=""
	canonical_head_before=$(git -C "$fixture_repo" rev-parse HEAD)

	if HOME="$fixture_home" \
		AIDEVOPS_PROFILE_PUBLICATION_WORKTREE=1 \
		AIDEVOPS_PROFILE_REPO_OVERRIDE="$fixture_repo" \
		AIDEVOPS_PROFILE_CANONICAL_REPO="$fixture_repo" \
		AIDEVOPS_PROFILE_UPDATE_LOCK_HELD=1 \
		bash "$helper_path" update >/dev/null 2>&1; then
		print_result "$test_name" 1 "internal override accepted the canonical checkout"
		return 0
	fi
	if [[ "$canonical_head_before" != "$(git -C "$fixture_repo" rev-parse HEAD)" ]] ||
		[[ -n "$(git -C "$fixture_repo" status --porcelain --untracked-files=all)" ]]; then
		print_result "$test_name" 1 "rejected override still changed canonical state"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_canonical_cleanliness_ignores_untracked_files() {
	local test_name="profile publication ignores untracked canonical files but rejects tracked changes"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	mkdir -p "$fixture_home"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"

	local result
	result=$(
		set -- help
		# shellcheck source=../profile-readme-helper.sh
		source "$SOURCE_HELPER" >/dev/null
		printf '%s\n' harmless >"${fixture_repo}/.DS_Store"
		if ! _profile_assert_canonical_clean "$fixture_repo"; then
			printf '%s\n' untracked-rejected
			return 0
		fi
		printf '%s\n' mutation >>"${fixture_repo}/README.md"
		if _profile_assert_canonical_clean "$fixture_repo" 2>/dev/null; then
			printf '%s\n' tracked-accepted
			return 0
		fi
		printf '%s\n' ok
	)
	if [[ "$result" != "ok" ]]; then
		print_result "$test_name" 1 "unexpected cleanliness result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_update_migrates_generated_readme_with_commit_history_chart() {
	local test_name="profile update adds commit-history chart to older generated README"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local update_output="${TEST_DIR}/update-output"

	mkdir -p "${helper_dir}" "${fixture_home}"
	install_helper_with_libs "${helper_dir}"
	write_stub_dependencies "${helper_dir}"
	create_profile_repo_fixture "${fixture_home}" "${fixture_repo}" "${fixture_remote}"
	cat >>"${fixture_repo}/README.md" <<'EOF'

> Stats auto-updated by [aidevops](https://aidevops.sh).

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://commit-history.com/embed/profile-repo?theme=dark" />
    <img alt="profile-repo's commit history" src="https://commit-history.com/embed/profile-repo" />
  </picture>
</div>
EOF
	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "test: mark fixture as generated" >/dev/null
	git -C "${fixture_repo}" push >/dev/null

	if ! HOME="${fixture_home}" bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "first helper update command failed" "$update_output"
		return 0
	fi
	git -C "${fixture_repo}" fetch origin >/dev/null
	git -C "${fixture_repo}" reset --hard origin/main >/dev/null
	local legacy_link_tmp="${TEST_DIR}/legacy-link-readme"
	awk '{ sub(/\?metric=total/, ""); print }' "${fixture_repo}/README.md" >"$legacy_link_tmp"
	mv "$legacy_link_tmp" "${fixture_repo}/README.md"
	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "test: restore legacy chart link" >/dev/null
	git -C "${fixture_repo}" push >/dev/null
	if ! HOME="${fixture_home}" bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "second helper update command failed" "$update_output"
		return 0
	fi

	local readme="${TEST_DIR}/remote-readme.md"
	read_remote_readme "$fixture_remote" "$readme"
	if [[ "$(grep -c '<picture>' "$readme")" -ne 1 ]] ||
		! grep -Fq 'srcset="https://commit-history.com/embed/profile-repo?theme=dark"' "$readme" ||
		! grep -Fq 'src="https://commit-history.com/embed/profile-repo"' "$readme"; then
		print_result "${test_name}" 1 "migration did not add one username-specific chart"
		return 0
	fi
	if [[ "$(grep -c '<a href="https://commit-history.com/profile-repo?metric=total">' "$readme")" -ne 1 ]] ||
		grep -Fq '<a href="https://commit-history.com/profile-repo">' "$readme"; then
		print_result "${test_name}" 1 "migrated chart is not linked to the username activity profile"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

