#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC1090
#
# Regression test: GH#18702 — init-routines-helper.sh must not fail with
# `readonly variable` when sourced from a shell where shared-constants.sh
# has already been sourced (which declares RED/GREEN/YELLOW/BLUE/NC as
# readonly). Before the fix, setup.sh was being killed by this collision,
# blocking auto-update deploys since 2026-04-09 and causing the 18693/18702
# stale-recovery cascade.

set -euo pipefail
# Fixture repositories are disposable; bypass interactive canonical-repo guards.
PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_SCRIPTS="${SCRIPT_DIR}/.."
SHARED_CONSTANTS="${REPO_SCRIPTS}/shared-constants.sh"
INIT_ROUTINES="${REPO_SCRIPTS}/init-routines-helper.sh"
COMMON_HELPER="${REPO_SCRIPTS}/setup/_common.sh"
ROUTINES_MODULE="${REPO_SCRIPTS}/setup/_routines.sh"
ROUTINE_LOG="${REPO_SCRIPTS}/routine-log-helper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

configure_test_git_identity() {
	local repo_path="$1"
	git -C "$repo_path" config user.email "test@example.invalid"
	git -C "$repo_path" config user.name "Test User"
	git -C "$repo_path" config commit.gpgsign false
	return 0
}

# The original bug: setup.sh sources shared-constants.sh (readonly colors),
# then sources _routines.sh which sources init-routines-helper.sh. The helper
# previously did unconditional `GREEN='\033[0;32m'` which failed under
# `set -Eeuo pipefail` and killed the whole setup.sh run.
test_init_routines_sources_after_shared_constants() {
	local output=""
	local exit_code=0

	output=$(
		bash -c "
			set -Eeuo pipefail
			source '${SHARED_CONSTANTS}'
			source '${INIT_ROUTINES}'
			echo 'INIT_OK'
		" 2>&1
	) || exit_code=$?

	if [[ "$exit_code" -eq 0 && "$output" == *"INIT_OK"* ]]; then
		print_result "init-routines-helper.sh sources cleanly after shared-constants.sh (GH#18702)" 0
		return 0
	fi

	print_result "init-routines-helper.sh sources cleanly after shared-constants.sh (GH#18702)" 1 \
		"exit=${exit_code} output=${output}"
	return 0
}

# Belt-and-braces: _common.sh should also tolerate pre-existing readonly colors,
# so reordering the setup.sh sourcing sequence can't regress the bug.
test_common_tolerates_readonly_colors() {
	local output=""
	local exit_code=0

	output=$(
		bash -c "
			set -Eeuo pipefail
			source '${SHARED_CONSTANTS}'
			source '${COMMON_HELPER}'
			echo 'COMMON_OK'
		" 2>&1
	) || exit_code=$?

	if [[ "$exit_code" -eq 0 && "$output" == *"COMMON_OK"* ]]; then
		print_result "setup/_common.sh tolerates pre-existing readonly colors (GH#18702)" 0
		return 0
	fi

	print_result "setup/_common.sh tolerates pre-existing readonly colors (GH#18702)" 1 \
		"exit=${exit_code} output=${output}"
	return 0
}

# End-to-end defensive check: _routines.sh's _load_init_routines_helper must
# isolate errors so any future helper-level failure cannot propagate and
# kill setup.sh. This is the second line of defense from GH#18702.
test_routines_loader_isolates_errors() {
	local output=""
	local exit_code=0

	output=$(
		bash -c "
			set -Eeuo pipefail
			source '${COMMON_HELPER}'
			source '${SHARED_CONSTANTS}'
			source '${ROUTINES_MODULE}'
			if _load_init_routines_helper; then
				echo 'LOADER_OK'
			else
				echo 'LOADER_FAILED_BUT_DID_NOT_KILL_SETUP'
			fi
		" 2>&1
	) || exit_code=$?

	if [[ "$exit_code" -eq 0 && ("$output" == *"LOADER_OK"* || "$output" == *"LOADER_FAILED_BUT_DID_NOT_KILL_SETUP"*) ]]; then
		print_result "_load_init_routines_helper isolates source errors (GH#18702)" 0
		return 0
	fi

	print_result "_load_init_routines_helper isolates source errors (GH#18702)" 1 \
		"exit=${exit_code} output=${output}"
	return 0
}

# Captures all operator-visible canonical checkout state without updating refs.
canonical_fingerprint() {
	local repo_path="$1"
	local untracked=""
	{
		git -C "$repo_path" rev-parse HEAD
		git -C "$repo_path" ls-files --stage
		git -C "$repo_path" status --porcelain=v1 -uall
		git -C "$repo_path" diff --binary
		git -C "$repo_path" diff --cached --binary
		git -C "$repo_path" stash list
		while IFS= read -r untracked; do
			[[ -n "$untracked" ]] || continue
			printf '%s %s\n' "$untracked" "$(git -C "$repo_path" hash-object -- "$untracked")"
		done < <(git -C "$repo_path" ls-files --others --exclude-standard)
		for untracked in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD; do
			local state_path=""
			state_path=$(git -C "$repo_path" rev-parse --git-path "$untracked")
			[[ ! -e "$state_path" ]] || printf 'state:%s\n' "$untracked"
		done
	} | git hash-object --stdin
	return 0
}

create_remote_fixture() {
	local remote_repo="$1"
	local canonical_repo="$2"
	git -c init.defaultBranch=main init --bare "$remote_repo" >/dev/null
	git -c init.defaultBranch=main init "$canonical_repo" >/dev/null
	git -C "$canonical_repo" remote add origin "$remote_repo"
	configure_test_git_identity "$canonical_repo"
	printf 'base\n' >"${canonical_repo}/operator.txt"
	git -C "$canonical_repo" add operator.txt
	git -C "$canonical_repo" commit -m "initial" >/dev/null
	git -C "$canonical_repo" push -u origin main >/dev/null 2>&1
	return 0
}

test_isolated_publication_preserves_canonical_checkout() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	printf 'operator edit\n' >>"${canonical_repo}/operator.txt"
	printf 'untracked\n' >"${canonical_repo}/notes.txt"
	local before=""
	before=$(canonical_fingerprint "$canonical_repo")

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	_publish_routines_scaffold "$canonical_repo"
	local after=""
	after=$(canonical_fingerprint "$canonical_repo")
	local remote_todo=""
	remote_todo=$(git --git-dir="$remote_repo" show main:TODO.md 2>/dev/null || true)
	rm -rf "$tmp_dir"

	if [[ "$before" == "$after" && "$remote_todo" == "# Routines"* ]]; then
		print_result "isolated publication preserves canonical HEAD/index/worktree/stash/rebase state (GH#28640)" 0
		return 0
	fi
	print_result "isolated publication preserves canonical HEAD/index/worktree/stash/rebase state (GH#28640)" 1 \
		"before=${before} after=${after} remote_todo_present=$([[ -n "$remote_todo" ]] && printf yes || printf no)"
	return 0
}

test_isolated_publication_uses_guard_aware_clone_context() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	local before=""
	before=$(canonical_fingerprint "$canonical_repo")

	# Keep the production Git shim active and enter a canonical checkout. The
	# publisher must move clone execution into its disposable directory rather
	# than bypassing the guard.
	local rc=0
	local output=""
	output=$(
		cd "$canonical_repo" || exit 1
		PATH="${REPO_SCRIPTS}:/usr/bin:/bin:/usr/sbin:/sbin" _publish_routines_scaffold "$canonical_repo"
	) 2>&1 || rc=$?
	local after=""
	after=$(canonical_fingerprint "$canonical_repo")
	local remote_todo=""
	remote_todo=$(git --git-dir="$remote_repo" show main:TODO.md 2>/dev/null || true)
	rm -rf "$tmp_dir"

	if [[ "$rc" -eq 0 && "$before" == "$after" && "$remote_todo" == "# Routines"* ]]; then
		print_result "isolated publication succeeds through canonical Git guard (GH#28935)" 0
		return 0
	fi
	print_result "isolated publication succeeds through canonical Git guard (GH#28935)" 1 \
		"rc=${rc} canonical_unchanged=$([[ "$before" == "$after" ]] && printf yes || printf no) remote_todo_present=$([[ -n "$remote_todo" ]] && printf yes || printf no) output=${output}"
	return 0
}

test_isolated_publication_uses_remote_ahead_tip() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	local advancer_repo="${tmp_dir}/advancer"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	git clone -q "$remote_repo" "$advancer_repo"
	configure_test_git_identity "$advancer_repo"
	printf 'remote ahead\n' >"${advancer_repo}/remote-only.txt"
	git -C "$advancer_repo" add remote-only.txt
	git -C "$advancer_repo" commit -m "remote ahead" >/dev/null
	git -C "$advancer_repo" push -q origin main
	local before=""
	before=$(canonical_fingerprint "$canonical_repo")

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	_publish_routines_scaffold "$canonical_repo"
	local after=""
	after=$(canonical_fingerprint "$canonical_repo")
	local remote_has_both=1
	git --git-dir="$remote_repo" cat-file -e main:remote-only.txt &&
		git --git-dir="$remote_repo" cat-file -e main:TODO.md && remote_has_both=0
	rm -rf "$tmp_dir"

	if [[ "$before" == "$after" && "$remote_has_both" -eq 0 ]]; then
		print_result "isolated publication builds on the remote-ahead tip without syncing canonical refs (GH#22199)" 0
		return 0
	fi
	print_result "isolated publication builds on the remote-ahead tip without syncing canonical refs (GH#22199)" 1 \
		"before=${before} after=${after} remote_has_both=${remote_has_both}"
	return 0
}

test_isolated_publication_fails_closed_on_validation() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	local validator="${tmp_dir}/reject.sh"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$validator"
	chmod +x "$validator"
	local canonical_before=""
	local remote_before=""
	canonical_before=$(canonical_fingerprint "$canonical_repo")
	remote_before=$(git --git-dir="$remote_repo" rev-parse main)

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	local rc=0
	AIDEVOPS_ROUTINES_PUBLISH_VALIDATOR="$validator" _publish_routines_scaffold "$canonical_repo" >/dev/null 2>&1 || rc=$?
	local canonical_after=""
	local remote_after=""
	canonical_after=$(canonical_fingerprint "$canonical_repo")
	remote_after=$(git --git-dir="$remote_repo" rev-parse main)
	rm -rf "$tmp_dir"

	if [[ "$rc" -eq 1 && "$canonical_before" == "$canonical_after" && "$remote_before" == "$remote_after" ]]; then
		print_result "validation failure leaves canonical checkout and remote unchanged (GH#28640)" 0
		return 0
	fi
	print_result "validation failure leaves canonical checkout and remote unchanged (GH#28640)" 1 \
		"rc=${rc} canonical_unchanged=$([[ "$canonical_before" == "$canonical_after" ]] && printf yes || printf no) remote_unchanged=$([[ "$remote_before" == "$remote_after" ]] && printf yes || printf no)"
	return 0
}

test_isolated_publication_retries_nonconflicting_race() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	local hook="${tmp_dir}/advance-once.sh"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	cat >"$hook" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
remote_repo="$1"
branch="$2"
attempt="$3"
[[ "$attempt" == "1" ]] || exit 0
temp_repo=$(mktemp -d)
git clone -q --branch "$branch" "$remote_repo" "$temp_repo"
git -C "$temp_repo" config user.email test@example.invalid
git -C "$temp_repo" config user.name "Concurrent Writer"
git -C "$temp_repo" config commit.gpgsign false
printf 'concurrent non-generated change\n' >"${temp_repo}/remote-only.txt"
git -C "$temp_repo" add remote-only.txt
git -C "$temp_repo" commit -q -m "concurrent unrelated update"
git -C "$temp_repo" push -q origin "HEAD:refs/heads/${branch}"
rm -rf "$temp_repo"
HOOK
	chmod +x "$hook"
	local before=""
	before=$(canonical_fingerprint "$canonical_repo")

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	AIDEVOPS_ROUTINES_PUBLISH_MAX_RETRIES=2 AIDEVOPS_ROUTINES_BEFORE_PUSH_HOOK="$hook" \
		_publish_routines_scaffold "$canonical_repo" >/dev/null
	local after=""
	after=$(canonical_fingerprint "$canonical_repo")
	local remote_has_both=1
	git --git-dir="$remote_repo" cat-file -e main:remote-only.txt &&
		git --git-dir="$remote_repo" cat-file -e main:TODO.md && remote_has_both=0
	rm -rf "$tmp_dir"

	if [[ "$before" == "$after" && "$remote_has_both" -eq 0 ]]; then
		print_result "lease rejection retries when concurrent changes do not touch generated paths (GH#28640)" 0
		return 0
	fi
	print_result "lease rejection retries when concurrent changes do not touch generated paths (GH#28640)" 1 \
		"canonical_unchanged=$([[ "$before" == "$after" ]] && printf yes || printf no) remote_has_both=${remote_has_both}"
	return 0
}

test_isolated_publication_refuses_push_conflict() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	local hook="${tmp_dir}/advance.sh"
	create_remote_fixture "$remote_repo" "$canonical_repo"
	cat >"$hook" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
remote_repo="$1"
branch="$2"
attempt="$3"
temp_repo=$(mktemp -d)
git clone -q --branch "$branch" "$remote_repo" "$temp_repo"
git -C "$temp_repo" config user.email test@example.invalid
git -C "$temp_repo" config user.name "Conflict Writer"
git -C "$temp_repo" config commit.gpgsign false
printf 'concurrent %s\n' "$attempt" >"${temp_repo}/TODO.md"
git -C "$temp_repo" add TODO.md
git -C "$temp_repo" commit -q -m "concurrent generated-path update"
git -C "$temp_repo" push -q origin "HEAD:refs/heads/${branch}"
rm -rf "$temp_repo"
HOOK
	chmod +x "$hook"
	local before=""
	before=$(canonical_fingerprint "$canonical_repo")

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	local rc=0
	AIDEVOPS_ROUTINES_PUBLISH_MAX_RETRIES=1 AIDEVOPS_ROUTINES_BEFORE_PUSH_HOOK="$hook" \
		_publish_routines_scaffold "$canonical_repo" >/dev/null 2>&1 || rc=$?
	local after=""
	after=$(canonical_fingerprint "$canonical_repo")
	local remote_todo=""
	remote_todo=$(git --git-dir="$remote_repo" show main:TODO.md)
	rm -rf "$tmp_dir"

	if [[ "$rc" -eq 2 && "$before" == "$after" && "$remote_todo" == "concurrent 1" ]]; then
		print_result "lease rejection fails closed without overwriting concurrent generated paths (GH#28640)" 0
		return 0
	fi
	print_result "lease rejection fails closed without overwriting concurrent generated paths (GH#28640)" 1 \
		"rc=${rc} canonical_unchanged=$([[ "$before" == "$after" ]] && printf yes || printf no) remote_todo=${remote_todo}"
	return 0
}

test_first_clone_initialization_remains_functional() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local new_clone="${tmp_dir}/new-clone"
	git -c init.defaultBranch=main init --bare "$remote_repo" >/dev/null
	git -c init.defaultBranch=main init "$new_clone" >/dev/null
	git -C "$new_clone" remote add origin "$remote_repo"
	configure_test_git_identity "$new_clone"

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	scaffold_repo "$new_clone" >/dev/null
	_commit_and_push "$new_clone" >/dev/null
	local remote_todo=""
	remote_todo=$(git --git-dir="$remote_repo" show main:TODO.md 2>/dev/null || true)
	rm -rf "$tmp_dir"

	if [[ "$remote_todo" == "# Routines"* ]]; then
		print_result "first-clone initialization still scaffolds and pushes its checkout" 0
		return 0
	fi
	print_result "first-clone initialization still scaffolds and pushes its checkout" 1
	return 0
}

test_scaffold_refresh_preserves_user_owned_sections() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local fixture_repo="${tmp_dir}/routines"
	mkdir -p "$fixture_repo"

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	cat >"${fixture_repo}/TODO.md" <<'TODO'
# Routines

## Core Routines (framework-managed)

- [x] r999 Stale generated core entry repeat:daily(@00:00) run:scripts/stale.sh

## User Routines

- [x] r123 User-owned routine repeat:daily(@09:00) run:custom/scripts/user.sh

## Tasks

- [ ] User-owned one-off task
TODO

	_write_todo_md "$fixture_repo"
	local user_heading_count=0 task_heading_count=0
	user_heading_count=$(grep -c '^## User Routines$' "${fixture_repo}/TODO.md" || true)
	task_heading_count=$(grep -c '^## Tasks$' "${fixture_repo}/TODO.md" || true)
	local passed=1
	if grep -Fqx -- '- [x] r123 User-owned routine repeat:daily(@09:00) run:custom/scripts/user.sh' "${fixture_repo}/TODO.md" &&
		grep -Fqx -- '- [ ] User-owned one-off task' "${fixture_repo}/TODO.md" &&
		grep -Fq -- '- [x] r918 Observability retention' "${fixture_repo}/TODO.md" &&
		! grep -Fq -- 'r999 Stale generated core entry' "${fixture_repo}/TODO.md" &&
		[[ "$user_heading_count" -eq 1 && "$task_heading_count" -eq 1 ]]; then
		passed=0
	fi
	rm -rf "$tmp_dir"

	if [[ "$passed" -eq 0 ]]; then
		print_result "scaffold refresh preserves user routines/tasks and regenerates core entries (GH#30592)" 0
		return 0
	fi
	print_result "scaffold refresh preserves user routines/tasks and regenerates core entries (GH#30592)" 1 \
		"user_headings=${user_heading_count} task_headings=${task_heading_count}"
	return 0
}

test_republication_preserves_init_managed_files() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local remote_repo="${tmp_dir}/remote.git"
	local canonical_repo="${tmp_dir}/mirror"
	local editor="${tmp_dir}/editor"
	create_remote_fixture "$remote_repo" "$canonical_repo"

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	_publish_routines_scaffold "$canonical_repo" >/dev/null
	local seeded=0 file=""
	for file in AGENTS.md README.md .gitignore; do
		git --git-dir="$remote_repo" cat-file -e "main:${file}" 2>/dev/null || seeded=1
	done

	# Simulate `aidevops init` adding managed sections to the seeded files.
	git clone -q "$remote_repo" "$editor"
	configure_test_git_identity "$editor"
	printf '\n## Search targets\n' >>"${editor}/AGENTS.md"
	printf '\n<!-- aidevops:badges:start -->\n<!-- aidevops:badges:end -->\n' >>"${editor}/README.md"
	printf '\n# aidevops:runtime-artifacts\n.env\n' >>"${editor}/.gitignore"
	git -C "$editor" commit -qam "init managed sections"
	git -C "$editor" push -q origin main
	local before=""
	before=$(git --git-dir="$remote_repo" rev-parse main)

	_publish_routines_scaffold "$canonical_repo" >/dev/null
	local after="" kept=0 agents_md="" readme_md="" gitignore=""
	after=$(git --git-dir="$remote_repo" rev-parse main)
	agents_md=$(git --git-dir="$remote_repo" show main:AGENTS.md 2>/dev/null || true)
	readme_md=$(git --git-dir="$remote_repo" show main:README.md 2>/dev/null || true)
	gitignore=$(git --git-dir="$remote_repo" show main:.gitignore 2>/dev/null || true)
	[[ $'\n'"$agents_md"$'\n' == *$'\n## Search targets\n'* &&
		$'\n'"$readme_md"$'\n' == *$'\n<!-- aidevops:badges:start -->\n'* &&
		$'\n'"$gitignore"$'\n' == *$'\n.env\n'* ]] || kept=1
	rm -rf "$tmp_dir"

	if [[ "$seeded" -eq 0 && "$kept" -eq 0 && "$before" == "$after" ]]; then
		print_result "re-publication preserves init-managed AGENTS.md/README.md/.gitignore without a new commit (GH#41023)" 0
		return 0
	fi
	print_result "re-publication preserves init-managed AGENTS.md/README.md/.gitignore without a new commit (GH#41023)" 1 \
		"seeded=${seeded} kept=${kept} new_commit=$([[ "$before" == "$after" ]] && printf no || printf yes)"
	return 0
}

test_existing_routine_refreshes_metadata_without_metrics_mutation() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local old_home="${HOME}"
	HOME="$tmp_dir"
	export HOME

	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	# shellcheck disable=SC1090
	source "$ROUTINE_LOG"
	describe_r999() {
		printf '%s\n' '## What it does' 'Keeps the test routine healthy.' '## How it works'
		return 0
	}

	local state_dir="${HOME}/.aidevops/.agent-workspace/cron/r999"
	mkdir -p "$state_dir"
	cat >"${state_dir}/routine-state.json" <<'JSON'
{"issue_number":"123","repo_slug":"example/routines","title":"r999: Old title","schedule":"Daily at 07:10 (Europe/Jersey)","routine_type":"old type","streak_count":7,"streak_type":"success","last_duration":42,"total_cost":"1.23","last_status":"success","last_run":"2026-08-07T07:10:00Z"}
JSON

	_store_routine_description "r999" "r999: New title" "Daily at 01:30 (UTC)" "scripts/test.sh" "script (scripts/test.sh)"
	local state=""
	state=$(jq -c . "${state_dir}/routine-state.json")
	local body=""
	body=$(_build_issue_body "r999" "r999: New title" "Daily at 01:30 (UTC)" "script (scripts/test.sh)" "active" "2026-08-07T07:10:00Z" "success" "42" "pending" "7" "success" "1.23" '{"total":1,"successes":1,"failures":0,"total_cost":"1.23","avg_duration":42,"period_start":"2026-08-01","period_end":"2026-08-08"}')
	HOME="$old_home"
	export HOME
	rm -rf "$tmp_dir"

	if [[ "$(jq -r '.title,.schedule,.routine_type,.streak_count,.last_duration,.total_cost' <<<"$state")" == $'r999: New title\nDaily at 01:30 (UTC)\nscript (scripts/test.sh)\n7\n42\n1.23' && "$body" == *'| Schedule | Daily at 01:30 (UTC) |'* && "$body" == *'| Streak | 7 consecutive successes |'* ]]; then
		print_result "existing routine refresh updates metadata while preserving execution metrics" 0
		return 0
	fi
	print_result "existing routine refresh updates metadata while preserving execution metrics" 1 "state=${state} body=${body}"
	return 0
}

test_registry_write_is_atomic_and_validated() {
	local tmp_dir="" passed=0 detail=""
	tmp_dir=$(mktemp -d)
	local repo="${tmp_dir}/routines"
	mkdir -p "$repo"
	# shellcheck disable=SC1090
	source "$INIT_ROUTINES"
	local validator="${REPO_SCRIPTS}/pulse-routines.sh"

	# 1. Brand-new repo: seeded placeholder tail, file validates.
	_write_todo_md "$repo" >/dev/null 2>&1 || { passed=1; detail="fresh write failed"; }
	local rc=0
	(source "$validator" >/dev/null 2>&1 && _routine_extract_section "${repo}/TODO.md" >/dev/null) || rc=$?
	[[ "$rc" -eq 0 ]] || { passed=1; detail="${detail} fresh file invalid rc=${rc}"; }
	grep -Fq -- '## Tasks' "${repo}/TODO.md" || { passed=1; detail="${detail} no Tasks heading"; }

	# 2. Disabled state carries over across a re-scaffold.
	sed 's/^- \[x\] r918 /- [ ] r918 /' "${repo}/TODO.md" >"${repo}/TODO.md.new" && mv "${repo}/TODO.md.new" "${repo}/TODO.md"
	_write_todo_md "$repo" >/dev/null 2>&1 || { passed=1; detail="${detail} rewrite failed"; }
	grep -Fq -- '- [ ] r918 ' "${repo}/TODO.md" || { passed=1; detail="${detail} state not carried"; }

	# Restrictive creation and existing modes must survive atomic replacement.
	mkdir -p "${tmp_dir}/private"
	(umask 077; _write_todo_md "${tmp_dir}/private") >/dev/null 2>&1 || { passed=1; detail="${detail} private creation failed"; }
	chmod 600 "${repo}/TODO.md"
	_write_todo_md "$repo" >/dev/null 2>&1 || { passed=1; detail="${detail} private rewrite failed"; }
	local file="" mode=""
	for file in "${repo}/TODO.md" "${tmp_dir}/private/TODO.md"; do
		mode=$(stat -c '%a' "$file" 2>/dev/null) || mode=$(stat -f '%Lp' "$file")
		[[ "$mode" == 600 ]] || { passed=1; detail="${detail} private mode changed to ${mode}"; }
	done

	# A failed tail write must propagate even when errexit is disabled by if.
	if (
		printf() {
			local format="$1"
			[[ "$format" == '\n%s\n' ]] && return 1
			builtin printf "$@"
			return 0
		}
		_write_todo_md_content "${tmp_dir}/failed-tail" '## User Routines' ''
	) >/dev/null 2>&1; then passed=1; detail="${detail} tail failure hidden"; fi

	# Unavailable validators and permission failures must preserve the target.
	local preserved="" failure=""
	preserved=$(cksum <"${repo}/TODO.md")
	mkdir -p "${tmp_dir}/missing" "${tmp_dir}/broken"
	printf 'return 1\n' >"${tmp_dir}/broken/pulse-routines.sh"
	for failure in missing broken stat chmod; do
		if (
			case "$failure" in
			missing|broken) SCRIPT_DIR="${tmp_dir}/${failure}" ;;
			stat) stat() { return 1; } ;;
			chmod) chmod() { return 1; } ;;
			esac
			_write_todo_md "$repo"
		) >/dev/null 2>&1; then passed=1; detail="${detail} ${failure} failure published"; fi
		[[ "$preserved" == "$(cksum <"${repo}/TODO.md")" ]] || { passed=1; detail="${detail} ${failure} changed target"; }
	done

	# 3. Generator dying mid-write leaves the original byte-identical, no temp files.
	local before="" after=""
	before=$(cksum <"${repo}/TODO.md")
	_write_todo_md_content() {
		printf '# Routines\n\n- [x] r90' >"$1"
		return 1
	}
	if _write_todo_md "$repo" >/dev/null 2>&1; then passed=1; detail="${detail} interrupted write reported success"; fi
	after=$(cksum <"${repo}/TODO.md")
	[[ "$before" == "$after" ]] || { passed=1; detail="${detail} original modified by interrupted write"; }
	local leaked=""
	for leaked in "$repo"/.TODO.md.*; do
		[[ -e "$leaked" ]] && { passed=1; detail="${detail} temp file leaked"; }
	done

	# 4. Content that fails the scheduler's validator is never published.
	_write_todo_md_content() {
		printf '# Routines\n\n## Core Routines (framework-managed)\n\n<!-- unterminated\n' >"$1"
		return 0
	}
	if _write_todo_md "$repo" >/dev/null 2>&1; then passed=1; detail="${detail} invalid content published"; fi
	after=$(cksum <"${repo}/TODO.md")
	[[ "$before" == "$after" ]] || { passed=1; detail="${detail} original modified by invalid content"; }

	rm -rf "$tmp_dir"
	print_result "registry rewrite is atomic and validated before publish (t19532)" "$passed" "$detail"
	return 0
}

test_converged_core_routines_skip_redundant_gh_calls() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local old_home="${HOME}"
	local old_path="${PATH}"
	local gh_log="${tmp_dir}/gh.log"
	local log_calls="${tmp_dir}/log-helper.log"
	local stub_bin="${tmp_dir}/bin"
	local stub_scripts="${tmp_dir}/scripts"
	mkdir -p "$stub_bin" "${stub_scripts}/routines"
	: >"$gh_log"
	: >"$log_calls"

	cat >"${stub_bin}/gh" <<GHSTUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${gh_log}"
exit 0
GHSTUB
	chmod +x "${stub_bin}/gh"

	cat >"${stub_scripts}/routine-log-helper.sh" <<LOGSTUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${log_calls}"
if [[ "\${1:-}" == "create-issue" ]]; then
	printf '42\n'
fi
exit 0
LOGSTUB
	chmod +x "${stub_scripts}/routine-log-helper.sh"

	cat >"${stub_scripts}/routines/core-routines.sh" <<'CORESTUB'
get_core_routine_entries() {
	printf '%s\n' 'r999|true|Test routine — check|repeat:daily(@01:30)|~1m|scripts/test.sh|script|UTC'
	return 0
}
describe_r999() {
	printf '%s\n' '## What it does' "${TEST_ROUTINE_DESC:-Keeps the test routine healthy.}" '## How it works'
	return 0
}
CORESTUB

	HOME="$tmp_dir"
	PATH="${stub_bin}:${PATH}"
	export HOME PATH

	local state_dir="${HOME}/.aidevops/.agent-workspace/cron/r999"
	mkdir -p "$state_dir"
	cat >"${state_dir}/routine-state.json" <<'JSON'
{"issue_number":"42","repo_slug":"example/routines","title":"Old title","schedule":"Old schedule","routine_type":"script","streak_count":5,"last_duration":12,"total_cost":"0.00"}
JSON

	local pass1_out="" pass2_out="" pass3_out=""
	local gh_p1=0 gh_p2=0 gh_p3=0
	local log_p2=0 log_p3=0 streak_after=""
	(
		# shellcheck disable=SC1090
		source "$INIT_ROUTINES"
		SCRIPT_DIR="$stub_scripts"
		DRY_RUN="false"
		pass1_out=$(_create_core_routine_issues "example/routines" 2>&1)
		printf '%s\n' "$pass1_out" >"${tmp_dir}/p1.out"
		wc -l <"$gh_log" | tr -d ' ' >"${tmp_dir}/gh_p1"

		: >"$gh_log"
		: >"$log_calls"
		pass2_out=$(_create_core_routine_issues "example/routines" 2>&1)
		printf '%s\n' "$pass2_out" >"${tmp_dir}/p2.out"
		wc -l <"$gh_log" | tr -d ' ' >"${tmp_dir}/gh_p2"
		wc -l <"$log_calls" | tr -d ' ' >"${tmp_dir}/log_p2"

		: >"$gh_log"
		: >"$log_calls"
		TEST_ROUTINE_DESC="Updated routine description."
		export TEST_ROUTINE_DESC
		pass3_out=$(_create_core_routine_issues "example/routines" 2>&1)
		printf '%s\n' "$pass3_out" >"${tmp_dir}/p3.out"
		wc -l <"$gh_log" | tr -d ' ' >"${tmp_dir}/gh_p3"
		wc -l <"$log_calls" | tr -d ' ' >"${tmp_dir}/log_p3"
	)

	gh_p1=$(<"${tmp_dir}/gh_p1")
	gh_p2=$(<"${tmp_dir}/gh_p2")
	log_p2=$(<"${tmp_dir}/log_p2")
	gh_p3=$(<"${tmp_dir}/gh_p3")
	log_p3=$(<"${tmp_dir}/log_p3")
	pass2_out=$(<"${tmp_dir}/p2.out")
	streak_after=$(jq -r '.streak_count' "${state_dir}/routine-state.json")

	HOME="$old_home"
	PATH="$old_path"
	export HOME PATH
	rm -rf "$tmp_dir"

	if [[ "$gh_p1" -gt 0 && "$gh_p2" -eq 0 && "$log_p2" -eq 0 && "$pass2_out" == *"updated=0, unchanged=1"* && "$gh_p3" -gt 0 && "$log_p3" -gt 0 && "$streak_after" == "5" ]]; then
		print_result "converged core routine issues skip redundant GitHub mutations while description changes still refresh" 0
		return 0
	fi
	print_result "converged core routine issues skip redundant GitHub mutations while description changes still refresh" 1 \
		"gh_p1=${gh_p1} gh_p2=${gh_p2} log_p2=${log_p2} gh_p3=${gh_p3} log_p3=${log_p3} streak=${streak_after} pass2=${pass2_out}"
	return 0
}

test_routines_scaffold_cache_and_registered_owner_fastpath() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local old_home="${HOME}"
	local old_path="${PATH}"
	local stub_bin="${tmp_dir}/bin"
	local stub_scripts="${tmp_dir}/scripts"
	local gh_log="${tmp_dir}/gh.log"
	mkdir -p "$stub_bin" "${stub_scripts}/routines" "${tmp_dir}/.config/aidevops" "${tmp_dir}/Git/aidevops-routines"
	: >"$gh_log"

	cat >"${stub_bin}/gh" <<GHSTUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${gh_log}"
exit 0
GHSTUB
	chmod +x "${stub_bin}/gh"

	cp "$INIT_ROUTINES" "${stub_scripts}/init-routines-helper.sh"
	printf '# core routines v1\n' >"${stub_scripts}/routines/core-routines.sh"

	git -c init.defaultBranch=main init -q "${tmp_dir}/Git/aidevops-routines"
	git -C "${tmp_dir}/Git/aidevops-routines" remote add origin "git@github.com:example-user/aidevops-routines.git"
	printf '{"initialized_repos":[{"path":"%s","slug":"example-user/aidevops-routines","pulse":true}]}\n' \
		"${tmp_dir}/Git/aidevops-routines" >"${tmp_dir}/.config/aidevops/repos.json"

	HOME="$tmp_dir"
	PATH="${stub_bin}:${PATH}"
	export HOME PATH

	local rc=0
	(
		# shellcheck disable=SC1090
		source "$INIT_ROUTINES"
		SCRIPT_DIR="$stub_scripts"
		REPOS_JSON="${HOME}/.config/aidevops/repos.json"
		GIT_PARENT="${HOME}/Git"
		local remote_url="git@github.com:example-user/aidevops-routines.git"
		local fp1="" fp2=""
		fp1=$(_routines_scaffold_fingerprint "$remote_url")
		[[ -n "$fp1" ]] || exit 11
		_routines_scaffold_cache_hit "$remote_url" "$fp1" && exit 12
		_routines_scaffold_cache_record "$remote_url" "$fp1"
		_routines_scaffold_cache_hit "$remote_url" "$fp1" || exit 13
		AIDEVOPS_FORCE_ROUTINES_PUBLISH=1 _routines_scaffold_cache_hit "$remote_url" "$fp1" && exit 14
		_routines_scaffold_cache_hit "/tmp/local-bare.git" "$fp1" && exit 15
		printf '# core routines v2\n' >"${stub_scripts}/routines/core-routines.sh"
		fp2=$(_routines_scaffold_fingerprint "$remote_url")
		[[ "$fp1" != "$fp2" ]] || exit 16
		_routines_scaffold_cache_hit "$remote_url" "$fp2" && exit 17
		local resolved_user=""
		resolved_user=$(_routines_registered_personal_username)
		[[ "$resolved_user" == "example-user" ]] || exit 18
		[[ ! -s "$gh_log" ]] || exit 19
	) || rc=$?

	HOME="$old_home"
	PATH="$old_path"
	export HOME PATH
	rm -rf "$tmp_dir"

	if [[ "$rc" -eq 0 ]]; then
		print_result "routines scaffold cache invalidates on source edits and registered owner skips gh API (GH#42027)" 0
		return 0
	fi
	print_result "routines scaffold cache invalidates on source edits and registered owner skips gh API (GH#42027)" 1 "rc=${rc}"
	return 0
}

main() {
	test_registry_write_is_atomic_and_validated
	test_init_routines_sources_after_shared_constants
	test_common_tolerates_readonly_colors
	test_routines_loader_isolates_errors
	test_isolated_publication_preserves_canonical_checkout
	test_isolated_publication_uses_guard_aware_clone_context
	test_isolated_publication_uses_remote_ahead_tip
	test_isolated_publication_fails_closed_on_validation
	test_isolated_publication_retries_nonconflicting_race
	test_isolated_publication_refuses_push_conflict
	test_first_clone_initialization_remains_functional
	test_scaffold_refresh_preserves_user_owned_sections
	test_republication_preserves_init_managed_files
	test_existing_routine_refreshes_metadata_without_metrics_mutation
	test_converged_core_routines_skip_redundant_gh_calls
	test_routines_scaffold_cache_and_registered_owner_fastpath

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi

	return 0
}

main "$@"
