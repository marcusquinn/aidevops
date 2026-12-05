#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Planning publication readiness and isolated prospective TODO merge cases.
# Usage: sourced by test-full-loop-merge.sh after its shared cases harness.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_TEST_FULL_LOOP_MERGE_PLANNING_LOADED:-}" ]] && return 0
_TEST_FULL_LOOP_MERGE_PLANNING_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_merge_planning_path="${BASH_SOURCE[0]%/*}"
	[[ "$_merge_planning_path" == "${BASH_SOURCE[0]}" ]] && _merge_planning_path="."
	SCRIPT_DIR="$(cd "$_merge_planning_path" && pwd)"
	unset _merge_planning_path
fi

handoff_state_digest() {
	local repo="$1"
	{
		"$TEST_NATIVE_GIT" -C "$repo" rev-parse HEAD
		"$TEST_NATIVE_GIT" -C "$repo" ls-files -s
		"$TEST_NATIVE_GIT" -C "$repo" diff --binary
		"$TEST_NATIVE_GIT" -C "$repo" diff --cached --binary
		"$TEST_NATIVE_GIT" -C "$repo" status --porcelain=v1 --untracked-files=all
	} | "$TEST_NATIVE_GIT" -C "$repo" hash-object --stdin
	return $?
}

create_planning_handoff_fixture() {
	local fixture_name="$1"
	local scripts_dir="${SCRIPT_DIR}/.."
	local publication_output=""
	HANDOFF_ROOT="${TEST_ROOT}/handoff-${fixture_name}"
	HANDOFF_REPO="${HANDOFF_ROOT}/work"
	HANDOFF_RECEIPT_DIR="${HANDOFF_ROOT}/receipts"
	HANDOFF_RECEIPT=""
	HANDOFF_SOURCE_HEAD=""
	HANDOFF_PUBLISHED_COMMIT=""
	mkdir -p "$HANDOFF_ROOT" || return 1
	"$TEST_NATIVE_GIT" init --bare --initial-branch=main "${HANDOFF_ROOT}/remote.git" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" clone "${HANDOFF_ROOT}/remote.git" "$HANDOFF_REPO" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" config user.email test@test.local || return 1
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" config commit.gpgsign false || return 1
	printf '# Tasks\n' >"${HANDOFF_REPO}/TODO.md"
	printf 'base\n' >"${HANDOFF_REPO}/README.md"
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" add TODO.md README.md || return 1
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" commit -q -m seed || return 1
	"$TEST_NATIVE_GIT" -C "$HANDOFF_REPO" push -q origin main || return 1
	printf '%s\n' '- [ ] t900 checkout-free handoff ref:GH#900' >>"${HANDOFF_REPO}/TODO.md"
	cp "${HANDOFF_REPO}/TODO.md" "${HANDOFF_ROOT}/expected-TODO.md" || return 1
	publication_output=$(
		SCRIPT_DIR="$scripts_dir"
		# shellcheck source=../planning-publisher.sh
		source "${scripts_dir}/planning-publisher.sh"
		AIDEVOPS_PLANNING_GIT_BIN="$TEST_NATIVE_GIT" \
			AIDEVOPS_PLANNING_VALIDATOR="$(type -P true)" \
			AIDEVOPS_PLANNING_RECEIPT_DIR="$HANDOFF_RECEIPT_DIR" \
			AIDEVOPS_PLANNING_WRITE_RECEIPT=true \
			planning_publish "$HANDOFF_REPO" "plan: checkout-free handoff" origin main || exit $?
		printf '%s\t%s\t%s\n' "$PLANNING_PUBLICATION_RECEIPT" "$PLANNING_PUBLICATION_SOURCE_HEAD" "$PLANNING_PUBLISHED_COMMIT"
	) || return 1
	IFS=$'\t' read -r HANDOFF_RECEIPT HANDOFF_SOURCE_HEAD HANDOFF_PUBLISHED_COMMIT <<<"$publication_output"
	[[ -f "$HANDOFF_RECEIPT" && -n "$HANDOFF_SOURCE_HEAD" && -n "$HANDOFF_PUBLISHED_COMMIT" ]]
	return $?
}

write_handoff_gh_stub() {
	cat >"${TEST_ROOT}/bin/gh" <<'GHSTUB'
#!/usr/bin/env bash
if [[ "$1" == "api" && "$2" == "graphql" ]]; then
	printf '{"data":{"repository":{"pullRequest":{"state":"OPEN","isDraft":false,"reviewDecision":"","headRefOid":"%s","headRefName":"main"}},"rateLimit":{"cost":1}}}\n' "${HANDOFF_EXPECTED_HEAD:?}"
	exit 0
fi
if [[ "$1" == "pr" && "$2" == "view" ]]; then
	if [[ "$*" == *"--json headRefOid"* ]]; then
		printf '%s\n' "${HANDOFF_EXPECTED_HEAD:?}"
		exit 0
	fi
fi
exit 1
GHSTUB
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

run_handoff_readiness() {
	local repo="$1"
	local receipt_dir="$2"
	local expected_head="$3"
	local scripts_dir="${SCRIPT_DIR}/.."
	local tmp_runner=""
	local rc=0
	write_handoff_gh_stub || return 1
	tmp_runner=$(mktemp) || return 1
	cat >"$tmp_runner" <<RUNNER_EOF
#!/usr/bin/env bash
set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT
SCRIPT_DIR='${scripts_dir}'
HEADLESS=true
source '${scripts_dir}/shared-constants.sh'
source '${scripts_dir}/full-loop-helper-commit.sh'
_full_loop_query_required_checks() {
	local pr_number="\$1"
	local repo="\$2"
	local pr_head_ref="\$3"
	: "\$pr_number" "\$repo" "\$pr_head_ref"
	FULL_LOOP_REQUIRED_CHECKS_JSON='[]'
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE='no-required-checks'
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY='no required checks are configured'
	return 0
}
_full_loop_persist_pr_check_evidence() {
	local status="\$1"
	local head_sha="\$2"
	local evidence="\${3:-}"
	: "\$status" "\$head_sha" "\$evidence"
	return 0
}
_pmrc_snapshot_checks_with_retry() {
	printf '[]\n'
	return 0
}
cd '${repo}'
_full_loop_verify_pr_readiness '42' 'testorg/testrepo'
RUNNER_EOF
	chmod +x "$tmp_runner"
	env PATH="${TEST_ROOT}/bin:/usr/bin:/bin:/opt/homebrew/bin:${PATH}" \
		HANDOFF_EXPECTED_HEAD="$expected_head" \
		AIDEVOPS_PLANNING_GIT_BIN="$TEST_NATIVE_GIT" \
		AIDEVOPS_PLANNING_RECEIPT_DIR="$receipt_dir" \
		bash "$tmp_runner" 2>&1 || rc=$?
	rm -f "$tmp_runner"
	return $rc
}

test_checkout_free_publication_readiness_handoff() {
	local output="" before="" after="" valid_rc=0 changed_rc=0 added_rc=0 ordinary_rc=0 advanced_rc=0
	local ordinary_repo="" ordinary_receipts="" ordinary_head=""
	local advanced_repo="" advanced_receipts="" advanced_root="" advanced_head=""
	create_planning_handoff_fixture valid || {
		print_result "planning handoff: fixture setup succeeds" 1
		return 0
	}
	before=$(handoff_state_digest "$HANDOFF_REPO")
	output=$(run_handoff_readiness "$HANDOFF_REPO" "$HANDOFF_RECEIPT_DIR" "$HANDOFF_PUBLISHED_COMMIT") || valid_rc=$?
	after=$(handoff_state_digest "$HANDOFF_REPO")
	print_result "planning handoff: exact checkout-free receipt passes readiness" "$valid_rc" "output=$output"
	print_result "planning handoff: readiness preserves local HEAD, index, and files" "$([[ "$before" == "$after" ]] && printf '0' || printf '1')"
	printf '%s\n' '- [ ] t901 post-publication drift ref:GH#901' >>"${HANDOFF_REPO}/TODO.md"
	run_handoff_readiness "$HANDOFF_REPO" "$HANDOFF_RECEIPT_DIR" "$HANDOFF_PUBLISHED_COMMIT" >/dev/null 2>&1 || changed_rc=$?
	print_result "planning handoff: changed local planning snapshot is blocked" "$((changed_rc == 0 ? 1 : 0))"
	cp "${HANDOFF_ROOT}/expected-TODO.md" "${HANDOFF_REPO}/TODO.md" || return 0
	mkdir -p "${HANDOFF_REPO}/todo" || return 0
	printf '%s\n' '# Added after publication' >"${HANDOFF_REPO}/todo/t902.md"
	run_handoff_readiness "$HANDOFF_REPO" "$HANDOFF_RECEIPT_DIR" "$HANDOFF_PUBLISHED_COMMIT" >/dev/null 2>&1 || added_rc=$?
	print_result "planning handoff: newly added planning path is blocked" "$((added_rc == 0 ? 1 : 0))"

	create_planning_handoff_fixture ordinary || return 0
	ordinary_repo="$HANDOFF_REPO"
	ordinary_receipts="$HANDOFF_RECEIPT_DIR"
	ordinary_head="$HANDOFF_PUBLISHED_COMMIT"
	printf 'ordinary local commit\n' >>"${ordinary_repo}/README.md"
	"$TEST_NATIVE_GIT" -C "$ordinary_repo" add README.md
	"$TEST_NATIVE_GIT" -C "$ordinary_repo" commit -q -m 'ordinary local drift'
	run_handoff_readiness "$ordinary_repo" "$ordinary_receipts" "$ordinary_head" >/dev/null 2>&1 || ordinary_rc=$?
	print_result "planning handoff: ordinary unpushed local commit remains blocked" "$((ordinary_rc == 0 ? 1 : 0))"

	create_planning_handoff_fixture advanced || return 0
	advanced_repo="$HANDOFF_REPO"
	advanced_receipts="$HANDOFF_RECEIPT_DIR"
	advanced_root="$HANDOFF_ROOT"
	"$TEST_NATIVE_GIT" clone "${advanced_root}/remote.git" "${advanced_root}/competitor" >/dev/null 2>&1 || return 0
	"$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" config user.email test@test.local
	"$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" config user.name Test
	"$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" config commit.gpgsign false
	printf 'remote advancement\n' >>"${advanced_root}/competitor/README.md"
	"$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" commit -q -am 'advance remote head'
	"$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" push -q origin main
	advanced_head=$("$TEST_NATIVE_GIT" -C "${advanced_root}/competitor" rev-parse HEAD)
	run_handoff_readiness "$advanced_repo" "$advanced_receipts" "$advanced_head" >/dev/null 2>&1 || advanced_rc=$?
	print_result "planning handoff: advanced remote PR head makes receipt stale" "$((advanced_rc == 0 ? 1 : 0))"
	return 0
}

run_prospective_todo_guard() {
	local fixture_dir="$1"
	local base_sha="$2"
	local head_sha="$3"
	local fetch_mode="${4:-stub}"
	local remote_url="${5:-https://github.com/testorg/testrepo.git}"
	local reported_repo="${6:-testorg/testrepo}"
	local caller_context="${7:-$fixture_dir}"
	local real_git_bin="${8:-${TEST_NATIVE_GIT}}"
	# GH#38703: $2 is the PR's recorded base.sha; $9 is the live base tip
	# (defaults to the recorded base; "unresolvable" makes the tip read fail).
	local tip_sha="${9:-$base_sha}"
	local tip_override="_merge_fetch_base_tip_rest() { printf '%s\\n' '${tip_sha}'; return 0; }"
	[[ "$tip_sha" != "unresolvable" ]] || tip_override='_merge_fetch_base_tip_rest() { return 1; }'
	local scripts_dir="${SCRIPT_DIR}/.."
	local tmp_runner=""
	local verification_tmp="${fixture_dir}/verification-tmp"
	local attacker_home="${fixture_dir}/attacker-home"
	local driver_script="${fixture_dir}/merge-driver.sh"
	local driver_marker="${fixture_dir}/merge-driver-ran"
	local hostile_objects="${fixture_dir}/hostile-objects"
	local hostile_alternates="${fixture_dir}/hostile-alternates"
	local hostile_index="${fixture_dir}/hostile-index"
	local guard_path="${AIDEVOPS_TEST_GUARD_PATH:-${TEST_ROOT}/bin:${scripts_dir}:/usr/bin:/bin:${PATH}}"
	local fetch_override=""
	local validation_override=""
	if [[ "$fetch_mode" == "stub" ]]; then
		fetch_override="_merge_fetch_pinned_commit_objects() { printf '%s\\n' '${fixture_dir}/.git/objects' >\"\$5/objects/info/alternates\"; return 0; }"
	else
		validation_override='_merge_validate_target_remote_url() { return 0; }'
	fi
	mkdir -p "$verification_tmp" "$attacker_home" "$hostile_objects" "$hostile_alternates"
	# shellcheck disable=SC2016  # The generated driver expands this at execution time.
	printf '%s\n' '#!/usr/bin/env bash' ': >"${AIDEVOPS_TEST_MERGE_DRIVER_MARKER:?}"' 'exit 1' >"$driver_script"
	chmod +x "$driver_script"
	HOME="$attacker_home" "$TEST_NATIVE_GIT" config --global merge.aidevops-test.driver \
		"${driver_script} %O %A %B"
	rm -f "$driver_marker"
	tmp_runner=$(mktemp)
	cat >"$tmp_runner" <<RUNNER_EOF
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR='${scripts_dir}'
source '${scripts_dir}/shared-constants.sh'
source '${scripts_dir}/full-loop-helper-merge.sh'
_merge_fetch_pr_refs_rest() { printf 'main\t%s\t%s\t%s\t%s\n' '${base_sha}' '${head_sha}' '${reported_repo}' '${remote_url}'; return 0; }
${tip_override}
${fetch_override}
${validation_override}
	cd '${caller_context}'
	_merge_guard_prospective_todo '42' 'testorg/testrepo'
RUNNER_EOF
	chmod +x "$tmp_runner"
	local rc=0
	env PATH="$guard_path" \
		HOME="$attacker_home" AIDEVOPS_TEMP_DIR="$verification_tmp" \
		AIDEVOPS_REAL_GIT_BIN="$real_git_bin" AIDEVOPS_TEST_MERGE_DRIVER_MARKER="$driver_marker" \
		GIT_ALTERNATE_OBJECT_DIRECTORIES="$hostile_alternates" \
		GIT_ATTR_SOURCE=refs/heads/aidevops-hostile GIT_INDEX_FILE="$hostile_index" \
		GIT_OBJECT_DIRECTORY="$hostile_objects" \
		bash "$tmp_runner" 2>&1 || rc=$?
	rm -f "$tmp_runner"
	[[ "$rc" -eq 0 ]] && return 0
	return 1
}

prospective_contexts_clean() {
	local fixture_dir="$1"
	local leftovers=""
	leftovers=$(compgen -G "${fixture_dir}/verification-tmp/aidevops-prospective-todo.*" || true)
	[[ -z "$leftovers" ]]
	return $?
}

prospective_hostile_git_environment_clean() {
	local fixture_dir="$1"
	[[ ! -e "${fixture_dir}/hostile-index" ]] || return 1
	rmdir "${fixture_dir}/hostile-objects" 2>/dev/null || return 1
	rmdir "${fixture_dir}/hostile-alternates" 2>/dev/null || return 1
	return 0
}

prospective_git_storage_digest() {
	local fixture_dir="$1"
	{
		"$TEST_NATIVE_GIT" -C "$fixture_dir" count-objects -v
		"$TEST_NATIVE_GIT" -C "$fixture_dir" for-each-ref --format='%(refname) %(objectname)'
	} | "$TEST_NATIVE_GIT" -C "$fixture_dir" hash-object --stdin
	return $?
}

create_prospective_fixture() {
	local mode="$1"
	local fixture_dir="${TEST_ROOT}/prospective-${mode}"
	mkdir -p "$fixture_dir"
	(
		cd "$fixture_dir" || exit 1
		"$TEST_NATIVE_GIT" init -q
		"$TEST_NATIVE_GIT" config user.email test@test.local
		"$TEST_NATIVE_GIT" config user.name Test
		"$TEST_NATIVE_GIT" config commit.gpgsign false
		printf 'TODO.md merge=aidevops-test\n' >.gitattributes
		printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n\n## Branch tasks\n' >TODO.md
		"$TEST_NATIVE_GIT" add .gitattributes TODO.md
		"$TEST_NATIVE_GIT" commit -q -m root
		local root_sha=""
		root_sha=$("$TEST_NATIVE_GIT" rev-parse HEAD)
		printf '%s\n' "$root_sha" >root.sha
		printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n- [ ] t2 Base addition ref:GH#2\n\n## Branch tasks\n' >TODO.md
		"$TEST_NATIVE_GIT" commit -q -am base
		"$TEST_NATIVE_GIT" rev-parse HEAD >base.sha
		"$TEST_NATIVE_GIT" checkout -q --detach "$root_sha"
		if [[ "$mode" == "collision" ]]; then
			printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n\n## Branch tasks\n- [ ] t2 Head addition ref:GH#2\n' >TODO.md
		else
			printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n\n## Branch tasks\n- [ ] t3 Unique head addition ref:GH#3\n' >TODO.md
		fi
		"$TEST_NATIVE_GIT" commit -q -am head
		"$TEST_NATIVE_GIT" rev-parse HEAD >head.sha
	)
	printf '%s\n' "$fixture_dir"
	return 0
}

create_prospective_fetch_fixture() {
	local fixture_root="${TEST_ROOT}/prospective-fetch"
	local remote_repo="${fixture_root}/remote.git"
	local fixture_dir="${fixture_root}/work"
	local competitor="${fixture_root}/competitor"
	local caller_remote="${fixture_root}/caller-remote.git"
	local caller="${fixture_root}/caller"
	local root_sha="" base_sha="" head_sha=""
	mkdir -p "$fixture_root" || return 1
	"$TEST_NATIVE_GIT" init --bare --initial-branch=main "$remote_repo" >/dev/null 2>&1 || return 1
	# Mirror GitHub: partial-clone filters and object-ID wants are supported.
	"$TEST_NATIVE_GIT" -C "$remote_repo" config uploadpack.allowFilter true || return 1
	"$TEST_NATIVE_GIT" -C "$remote_repo" config uploadpack.allowAnySHA1InWant true || return 1
	"$TEST_NATIVE_GIT" clone "$remote_repo" "$fixture_dir" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" config user.email test@test.local || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" config commit.gpgsign false || return 1
	# Large history the PR never touches: neither blob may be transferred (GH#32641).
	head -c 1048576 /dev/urandom >"${fixture_dir}/large.bin" || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" add large.bin || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" commit -q -m 'large history v1' || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" rev-parse HEAD:large.bin >"${fixture_root}/unrelated.blobs" || return 1
	head -c 1048576 /dev/urandom >"${fixture_dir}/large.bin" || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" commit -q -am 'large history v2' || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" rev-parse HEAD:large.bin >>"${fixture_root}/unrelated.blobs" || return 1
	printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n\n## Branch tasks\n' >"${fixture_dir}/TODO.md"
	"$TEST_NATIVE_GIT" -C "$fixture_dir" add TODO.md || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" commit -q -m root || return 1
	root_sha=$("$TEST_NATIVE_GIT" -C "$fixture_dir" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" push -q origin main || return 1
	printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n- [ ] t2 Base addition ref:GH#2\n\n## Branch tasks\n' >"${fixture_dir}/TODO.md"
	"$TEST_NATIVE_GIT" -C "$fixture_dir" commit -q -am base || return 1
	base_sha=$("$TEST_NATIVE_GIT" -C "$fixture_dir" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$fixture_dir" push -q origin main || return 1
	"$TEST_NATIVE_GIT" clone "$remote_repo" "$competitor" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$competitor" config user.email test@test.local || return 1
	"$TEST_NATIVE_GIT" -C "$competitor" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$competitor" config commit.gpgsign false || return 1
	"$TEST_NATIVE_GIT" -C "$competitor" checkout -q --detach "$root_sha" || return 1
	printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n\n## Branch tasks\n- [ ] t3 Unique head addition ref:GH#3\n' >"${competitor}/TODO.md"
	"$TEST_NATIVE_GIT" -C "$competitor" commit -q -am head || return 1
	head_sha=$("$TEST_NATIVE_GIT" -C "$competitor" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$competitor" push -q origin "${head_sha}:refs/pull/42/head" || return 1
	"$TEST_NATIVE_GIT" init --bare --initial-branch=main "$caller_remote" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" clone "$caller_remote" "$caller" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$caller" config user.email test@test.local || return 1
	"$TEST_NATIVE_GIT" -C "$caller" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$caller" config commit.gpgsign false || return 1
	printf 'unrelated caller repository\n' >"${caller}/README.md"
	"$TEST_NATIVE_GIT" -C "$caller" add README.md || return 1
	"$TEST_NATIVE_GIT" -C "$caller" commit -q -m root || return 1
	"$TEST_NATIVE_GIT" -C "$caller" push -q origin main || return 1
	printf '%s\n' "$base_sha" >"${fixture_root}/base.sha"
	printf '%s\n' "$head_sha" >"${fixture_root}/head.sha"
	printf '%s\n' "$remote_repo" >"${fixture_root}/remote.url"
	printf '%s\n' "$caller"
	return 0
}

# Criss-cross history (two merge bases) where an existing JSON file changes on
# both lines of history. merge-ort must read the root-side blob to build its
# virtual merge base, which a single-level enumeration never requests (GH#33513).
create_prospective_crisscross_fixture() {
	local fixture_root="${TEST_ROOT}/prospective-crisscross"
	local remote_repo="${fixture_root}/remote.git"
	local work="${fixture_root}/work"
	local root_sha="" x_sha="" y_sha="" base_sha="" head_sha=""
	mkdir -p "${fixture_root}/caller" || return 1
	"$TEST_NATIVE_GIT" init --bare --initial-branch=main "$remote_repo" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$remote_repo" config uploadpack.allowFilter true || return 1
	"$TEST_NATIVE_GIT" -C "$remote_repo" config uploadpack.allowAnySHA1InWant true || return 1
	"$TEST_NATIVE_GIT" clone "$remote_repo" "$work" >/dev/null 2>&1 || return 1
	"$TEST_NATIVE_GIT" -C "$work" config user.email test@test.local || return 1
	"$TEST_NATIVE_GIT" -C "$work" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$work" config commit.gpgsign false || return 1
	printf '## Base tasks\n- [ ] t1 Root ref:GH#1\n' >"${work}/TODO.md"
	printf '{\n "a": 0,\n "pad1": 1,\n "pad2": 2,\n "pad3": 3,\n "b": 0\n}\n' >"${work}/settings.json"
	"$TEST_NATIVE_GIT" -C "$work" add -A && "$TEST_NATIVE_GIT" -C "$work" commit -q -m root || return 1
	root_sha=$("$TEST_NATIVE_GIT" -C "$work" rev-parse HEAD) || return 1
	printf '{\n "a": 1,\n "pad1": 1,\n "pad2": 2,\n "pad3": 3,\n "b": 0\n}\n' >"${work}/settings.json"
	"$TEST_NATIVE_GIT" -C "$work" commit -q -am x || return 1
	x_sha=$("$TEST_NATIVE_GIT" -C "$work" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$work" checkout -q --detach "$root_sha" || return 1
	printf '{\n "a": 0,\n "pad1": 1,\n "pad2": 2,\n "pad3": 3,\n "b": 1\n}\n' >"${work}/settings.json"
	"$TEST_NATIVE_GIT" -C "$work" commit -q -am y || return 1
	y_sha=$("$TEST_NATIVE_GIT" -C "$work" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$work" checkout -q --detach "$x_sha" || return 1
	"$TEST_NATIVE_GIT" -C "$work" merge -q --no-edit "$y_sha" >/dev/null 2>&1 || return 1
	printf 'base side\n' >"${work}/base.txt"
	"$TEST_NATIVE_GIT" -C "$work" add -A && "$TEST_NATIVE_GIT" -C "$work" commit -q -m base || return 1
	base_sha=$("$TEST_NATIVE_GIT" -C "$work" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$work" checkout -q --detach "$y_sha" || return 1
	"$TEST_NATIVE_GIT" -C "$work" merge -q --no-edit "$x_sha" >/dev/null 2>&1 || return 1
	printf 'head side\n' >"${work}/head.txt"
	"$TEST_NATIVE_GIT" -C "$work" add -A && "$TEST_NATIVE_GIT" -C "$work" commit -q -m head || return 1
	head_sha=$("$TEST_NATIVE_GIT" -C "$work" rev-parse HEAD) || return 1
	"$TEST_NATIVE_GIT" -C "$work" push -q origin "${base_sha}:refs/heads/main" || return 1
	"$TEST_NATIVE_GIT" -C "$work" push -q origin "${head_sha}:refs/pull/42/head" || return 1
	printf '%s\n' "$base_sha" >"${fixture_root}/base.sha"
	printf '%s\n' "$head_sha" >"${fixture_root}/head.sha"
	printf '%s\n' "$remote_repo" >"${fixture_root}/remote.url"
	printf '%s\n' "${fixture_root}/caller"
	return 0
}

# Native Git wrapper that records which unrelated blobs exist in the isolated
# object store when merge-tree runs, and can delay fetches to prove the bound.
create_prospective_git_probe() {
	local probe="${TEST_ROOT}/prospective-git-probe"
	cat >"$probe" <<'PROBE_EOF'
#!/usr/bin/env bash
repo="" prev="" arg="" oid="" subcommand=""
for arg in "$@"; do
	if [[ "$prev" == "-C" ]]; then
		repo="$arg"
	elif [[ -z "$subcommand" && "$prev" != "-c" && "$arg" != -* ]]; then
		subcommand="$arg"
	fi
	prev="$arg"
done
if [[ "$subcommand" == "fetch" && -n "${AIDEVOPS_TEST_FETCH_DELAY:-}" ]]; then
	sleep "$AIDEVOPS_TEST_FETCH_DELAY"
fi
if [[ "$subcommand" == "fetch" && "$repo" == *"/cache/prospective/"* && -n "${AIDEVOPS_TEST_CACHE_FETCH_FAIL:-}" ]]; then
	exit 1
fi
# Simulate a blob fetch that exits zero without materializing objects.
if [[ "$subcommand" == "fetch" && -n "${AIDEVOPS_TEST_SKIP_BLOB_FETCH:-}" && " $* " == *" --stdin "* ]]; then
	cat >/dev/null
	exit 0
fi
if [[ "$subcommand" == "merge-tree" && -n "${AIDEVOPS_TEST_TRANSFER_LOG:-}" ]]; then
	printf 'checked\n' >>"$AIDEVOPS_TEST_TRANSFER_LOG"
	while IFS= read -r oid; do
		if GIT_NO_LAZY_FETCH=1 "$TEST_NATIVE_GIT" -C "$repo" cat-file -e "$oid" 2>/dev/null; then
			printf 'transferred %s\n' "$oid" >>"$AIDEVOPS_TEST_TRANSFER_LOG"
		fi
	done <"$AIDEVOPS_TEST_UNRELATED_BLOBS"
fi
exec "$TEST_NATIVE_GIT" "$@"
PROBE_EOF
	chmod +x "$probe" || return 1
	printf '%s\n' "$probe"
	return 0
}

# System tool directory without timeout/gtimeout, forcing timeout_sec onto its
# job-control fallback the way coreutils-less macOS hosts run it (GH#33619).
create_no_timeout_path_dir() {
	local path_dir="${TEST_ROOT}/no-timeout-bin"
	local entry="" name=""
	if [[ ! -d "$path_dir" ]]; then
		mkdir -p "$path_dir" || return 1
		for entry in /usr/bin/* /bin/* "${TEST_NATIVE_GIT%/*}"/*; do
			name="${entry##*/}"
			[[ "$name" == "timeout" || "$name" == "gtimeout" ]] && continue
			[[ -e "$entry" ]] || continue
			[[ -e "${path_dir}/${name}" ]] || ln -s "$entry" "${path_dir}/${name}" || return 1
		done
		# Non-FHS hosts (e.g. NixOS) keep these outside /usr/bin and /bin. Link
		# each tool individually: adding its directory could bring timeout back.
		for name in bash cat sleep; do
			[[ -e "${path_dir}/${name}" ]] && continue
			entry=$(command -v "$name") || return 1
			ln -s "$entry" "${path_dir}/${name}" || return 1
		done
	fi
	printf '%s\n' "$path_dir"
	return 0
}

test_timeout_sec_fallback_preserves_stdin() {
	local scripts_dir="${SCRIPT_DIR}/.."
	local path_dir="" sample="${TEST_ROOT}/timeout-stdin-sample" output="" rc=0
	path_dir=$(create_no_timeout_path_dir) || {
		print_result "timeout_sec fallback: no-timeout PATH fixture" 1
		return 0
	}
	printf 'abcdefghijklm\n' >"$sample"
	# The redirect sits inside a subshell, where Bash has no job control: this
	# is the shape that previously handed the command /dev/null.
	# Sourcing runtime-env.sh appends the system PATH fallback, which restores
	# /usr/bin/timeout on Linux; timeout_sec resolves tools at call time, so
	# re-pin the fixture PATH after sourcing (GH#37865).
	# shellcheck disable=SC2016  # Positional parameters expand in the child shell.
	output=$(env PATH="$path_dir" bash -c '
		source "$1/shared-constants.sh" >/dev/null 2>&1 || exit 90
		PATH="$3"
		command -v timeout >/dev/null 2>&1 && exit 91
		command -v gtimeout >/dev/null 2>&1 && exit 91
		( timeout_sec 5 cat <"$2" )
	' _ "$scripts_dir" "$sample" "$path_dir") || rc=$?
	print_result "timeout_sec fallback: subshell caller stdin reaches the command" \
		"$([[ "$rc" -eq 0 && "$output" == "abcdefghijklm" ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"

	rc=0
	# shellcheck disable=SC2016  # Positional parameters expand in the child shell.
	env PATH="$path_dir" bash -c '
		source "$1/shared-constants.sh" >/dev/null 2>&1 || exit 90
		PATH="$2"
		command -v timeout >/dev/null 2>&1 && exit 91
		command -v gtimeout >/dev/null 2>&1 && exit 91
		( timeout_sec 1 sleep 5 </dev/null )
	' _ "$scripts_dir" "$path_dir" 2>/dev/null || rc=$?
	print_result "timeout_sec fallback: deadline still returns 124" \
		"$([[ "$rc" -eq 124 ]] && printf '0' || printf '1')" "rc=$rc"
	return 0
}

test_todo_duplicate_report_large_baseline() {
	local baseline="${TEST_ROOT}/large-baseline.todo"
	local candidate="${TEST_ROOT}/large-candidate.todo"
	local task_number="1" output="" rc=0 elapsed=0

	while [[ "$task_number" -le 2500 ]]; do
		printf -- '- [ ] t%s Task %s ref:GH#%s\n' "$task_number" "$task_number" "$task_number" >>"$baseline"
		task_number=$((task_number + 1))
	done
	cp "$baseline" "$candidate"
	SECONDS=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$candidate" "$baseline") || rc=$?
	elapsed=$SECONDS
	print_result "prospective TODO: large unique baseline passes within bound" \
		"$([[ "$rc" -eq 0 && "$elapsed" -lt 5 ]] && printf '0' || printf '1')" \
		"rc=$rc elapsed=${elapsed}s output=$output"

	rc=0
	printf -- '- [ ] t2500 Duplicate task ref:GH#2500\n' >>"$candidate"
	SECONDS=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$candidate" "$baseline") || rc=$?
	elapsed=$SECONDS
	print_result "prospective TODO: large introduced duplicate is bounded and reported" \
		"$([[ "$rc" -eq 1 && "$elapsed" -lt 5 && "$output" == *"Duplicate task ID: t2500"* ]] && printf '0' || printf '1')" \
		"rc=$rc elapsed=${elapsed}s output=$output"

	rc=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$candidate" "${TEST_ROOT}/missing-baseline.todo") || rc=$?
	print_result "prospective TODO: unreadable baseline remains indeterminate" "$([[ "$rc" -eq 2 ]] && printf '0' || printf '1')" "rc=$rc"

	# GH#35755: template examples in an HTML comment are not mappings.
	local template_baseline="${TEST_ROOT}/template-baseline.todo"
	local template_candidate="${TEST_ROOT}/template-candidate.todo"
	printf -- '- [x] t1 Real task ref:GH#11\n' >"$template_baseline"
	printf -- '%s\n' '<!-- GH#17804 format examples' '- [ ] t1 Task description @owner' \
		'- [ ] t2 Dependent task blocked-by:t1' '- [ ] t1.1 Subtask of t1' '-->' \
		'- [x] t1 Real task ref:GH#11' >"$template_candidate"
	rc=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$template_candidate" "$template_baseline") || rc=$?
	print_result "prospective TODO: HTML-commented template examples are ignored" \
		"$([[ "$rc" -eq 0 ]] && printf '0' || printf '1')" "rc=$rc output=$output"

	# GH#35755: a normalized historical duplicate (t034 x2 -> t34 x2) is not new,
	# while a real collision is still reported with its original line numbers.
	printf -- '- [x] t034 First\n- [x] t034 Second\n' >"$template_baseline"
	printf -- '- [x] t34 First\n- [x] t34 Second\n' >"$template_candidate"
	rc=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$template_candidate" "$template_baseline") || rc=$?
	print_result "prospective TODO: normalized historical duplicate is not new" \
		"$([[ "$rc" -eq 0 ]] && printf '0' || printf '1')" "rc=$rc output=$output"
	printf -- '<!-- note -->\n- [x] t34 First\n- [ ] t034 Collides\n' >"$template_candidate"
	printf -- '- [x] t34 First\n' >"$template_baseline"
	rc=0
	output=$(source "${SCRIPT_DIR}/../issue-sync-pr-task-resolver.sh" &&
		todo_duplicate_report "$template_candidate" "$template_baseline") || rc=$?
	print_result "prospective TODO: padded/unpadded collision is reported with lines" \
		"$([[ "$rc" -eq 1 && "$output" == *"Duplicate task ID: t34  (TODO.md lines: 2,3)"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	return 0
}

test_prospective_todo_merge_guard() {
	local fixture_dir="" base_sha="" head_sha="" output="" rc=0 objects_before="" objects_after=""
	local cleanup_rc=0 environment_rc=0 isolation_rc=0
	fixture_dir=$(create_prospective_fixture collision)
	base_sha=$(<"${fixture_dir}/base.sha")
	head_sha=$(<"${fixture_dir}/head.sha")
	objects_before=$("$TEST_NATIVE_GIT" -C "$fixture_dir" count-objects -v)
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha") || rc=$?
	objects_after=$("$TEST_NATIVE_GIT" -C "$fixture_dir" count-objects -v)
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	prospective_hostile_git_environment_clean "$fixture_dir" || environment_rc=$?
	[[ "$cleanup_rc" -eq 0 && "$objects_before" == "$objects_after" ]] || isolation_rc=1
	print_result "prospective TODO: merge-only collision is blocked" "$((rc == 0 ? 1 : 0))" "output=$output"
	print_result "prospective TODO: task and issue duplicates are reported" "$([[ "$output" == *"Duplicate task ID: t2"* && "$output" == *"Duplicate issue mapping: ref:GH#2"* ]] && printf '0' || printf '1')" "output=$output"
	print_result "prospective TODO: configured external merge driver is not executed" \
		"$([[ ! -e "${fixture_dir}/merge-driver-ran" ]] && printf '0' || printf '1')"
	print_result "prospective TODO: hostile repository environment writes no external state" "$environment_rc"
	print_result "prospective TODO: collision writes only to cleaned isolated context" "$isolation_rc"

	rc=0
	cleanup_rc=0
	environment_rc=0
	isolation_rc=0
	fixture_dir=$(create_prospective_fixture unique)
	base_sha=$(<"${fixture_dir}/base.sha")
	head_sha=$(<"${fixture_dir}/head.sha")
	objects_before=$("$TEST_NATIVE_GIT" -C "$fixture_dir" count-objects -v)
	run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" >/dev/null || rc=$?
	objects_after=$("$TEST_NATIVE_GIT" -C "$fixture_dir" count-objects -v)
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	prospective_hostile_git_environment_clean "$fixture_dir" || environment_rc=$?
	[[ "$cleanup_rc" -eq 0 && "$environment_rc" -eq 0 && "$objects_before" == "$objects_after" ]] || isolation_rc=1
	print_result "prospective TODO: unique stale branch passes" "$rc"
	print_result "prospective TODO: success writes only to cleaned isolated context" "$isolation_rc"

	rc=0
	cleanup_rc=0
	environment_rc=0
	output=$(run_prospective_todo_guard "$fixture_dir" deadbeef deadbeef) || rc=$?
	print_result "prospective TODO: indeterminate merge-tree fails closed" "$((rc == 0 ? 1 : 0))" "output=$output"
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	prospective_hostile_git_environment_clean "$fixture_dir" || environment_rc=$?
	[[ "$environment_rc" -eq 0 ]] || cleanup_rc=1
	print_result "prospective TODO: failure cleans isolated context" "$cleanup_rc"
	return 0
}

# GH#38703: the PR's recorded base.sha predates a base-branch commit that added
# the same mapping. Validation must use the live tip, not the recorded base.
run_stale_base_guard() {
	local fixture_dir="$1" recorded_sha="$2" head_sha="$3" tip_sha="$4"
	run_prospective_todo_guard "$fixture_dir" "$recorded_sha" "$head_sha" stub \
		'https://github.com/testorg/testrepo.git' 'testorg/testrepo' "$fixture_dir" \
		"$TEST_NATIVE_GIT" "$tip_sha"
	return $?
}

test_prospective_todo_stale_base_guard() {
	local fixture_dir="" root_sha="" tip_sha="" head_sha="" output="" rc=0 cleanup_rc=0
	fixture_dir=$(create_prospective_fixture collision)
	root_sha=$(<"${fixture_dir}/root.sha")
	tip_sha=$(<"${fixture_dir}/base.sha")
	head_sha=$(<"${fixture_dir}/head.sha")
	output=$(run_stale_base_guard "$fixture_dir" "$root_sha" "$head_sha" "$root_sha") || rc=$?
	print_result "prospective TODO stale base: recorded base alone hides the duplicate (control)" "$rc" "output=$output"

	rc=0
	output=$(run_stale_base_guard "$fixture_dir" "$root_sha" "$head_sha" "$tip_sha") || rc=$?
	print_result "prospective TODO stale base: duplicate gained by the tip is blocked" \
		"$([[ "$rc" -ne 0 && "$output" == *"Duplicate issue mapping: ref:GH#2"* && "$output" == *"differs from current main tip ${tip_sha}"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"

	rc=0
	output=$(run_stale_base_guard "$fixture_dir" "$root_sha" "$head_sha" unresolvable) || rc=$?
	print_result "prospective TODO stale base: unresolvable tip fails closed" \
		"$([[ "$rc" -ne 0 && "$output" == *"unable to resolve the current main tip"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?

	rc=0
	fixture_dir=$(create_prospective_fixture unique)
	root_sha=$(<"${fixture_dir}/root.sha")
	tip_sha=$(<"${fixture_dir}/base.sha")
	head_sha=$(<"${fixture_dir}/head.sha")
	output=$(run_stale_base_guard "$fixture_dir" "$root_sha" "$head_sha" "$tip_sha") || rc=$?
	print_result "prospective TODO stale base: unique stale branch passes against the tip" "$rc" "output=$output"
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO stale base: checks clean isolated contexts" "$cleanup_rc"
	return 0
}

# The production tip reader encodes the ref path and accepts only a full
# commit SHA; tags, short names and transport failures fail closed.
test_prospective_todo_base_tip_reader() {
	local scripts_dir="${SCRIPT_DIR}/.." scenario="" result=0
	for scenario in commit nested tag short transport; do
		result=0
		bash -c '
			source "$1/shared-constants.sh"
			source "$1/full-loop-helper-merge.sh"
			scenario="$2" sha=$(printf "b%.0s" {1..40}) out="" rc=0 ref=main
			[[ "$scenario" != nested ]] || ref="release/v1 rc"
			_flm_gh_read() {
				local path="$3"
				case "$scenario" in
				nested) [[ "$path" == "repos/testorg/testrepo/git/ref/heads/release/v1%20rc" ]] || return 9 ;;
				*) [[ "$path" == "repos/testorg/testrepo/git/ref/heads/main" ]] || return 9 ;;
				esac
				case "$scenario" in
				commit | nested) printf "%s\n" "$sha" ;;
				tag) printf "\n" ;;
				short) printf "bbbbbbb\n" ;;
				transport) return 1 ;;
				esac
				return 0
			}
			out=$(_merge_fetch_base_tip_rest testorg/testrepo "$ref") || rc=$?
			case "$scenario" in
			commit | nested) [[ "$rc" -eq 0 && "$out" == "$sha" ]] ;;
			*) [[ "$rc" -ne 0 && -z "$out" ]] ;;
			esac
		' _ "$scripts_dir" "$scenario" || result=$?
		print_result "prospective TODO base tip reader: $scenario" "$result"
	done
	return 0
}

test_prospective_todo_live_fetch_guard() {
	local fixture_dir="" fixture_root="" base_sha="" head_sha="" remote_url="" supervisor_workspace="" output="" rc=0
	local cleanup_rc=0 environment_rc=0 isolation_rc=0 storage_before="" storage_after="" absent_before=0 absent_after=0
	local git_probe="" transfer_log=""
	fixture_dir=$(create_prospective_fetch_fixture) || return 0
	fixture_root="${fixture_dir%/caller}"
	base_sha=$(<"${fixture_root}/base.sha")
	head_sha=$(<"${fixture_root}/head.sha")
	remote_url=$(<"${fixture_root}/remote.url")
	printf 'advance target default branch after PR snapshot\n' >>"${fixture_root}/work/TODO.md"
	"$TEST_NATIVE_GIT" -C "${fixture_root}/work" commit -q -am 'advance target main after PR snapshot' || return 0
	"$TEST_NATIVE_GIT" -C "${fixture_root}/work" push -q origin main || return 0
	storage_before=$(prospective_git_storage_digest "$fixture_dir")
	if "$TEST_NATIVE_GIT" -C "$fixture_dir" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then absent_before=1; fi
	supervisor_workspace="${fixture_root}/supervisor-workspace"
	mkdir -p "$supervisor_workspace" || return 0
	git_probe=$(create_prospective_git_probe) || return 0
	transfer_log="${fixture_root}/transfer.log"
	: >"$transfer_log"
	test_prospective_fetch_auth_retry "$remote_url" "$base_sha"
	output=$(AIDEVOPS_TEST_TRANSFER_LOG="$transfer_log" AIDEVOPS_TEST_UNRELATED_BLOBS="${fixture_root}/unrelated.blobs" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$supervisor_workspace" "$git_probe") || rc=$?
	storage_after=$(prospective_git_storage_digest "$fixture_dir")
	if "$TEST_NATIVE_GIT" -C "$fixture_dir" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then absent_after=1; fi
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	prospective_hostile_git_environment_clean "$fixture_dir" || environment_rc=$?
	[[ "$rc" -eq 0 && "$cleanup_rc" -eq 0 && "$environment_rc" -eq 0 &&
		"$absent_before" -eq 0 && "$absent_after" -eq 0 &&
		"$storage_before" == "$storage_after" ]] || isolation_rc=1
	print_result "prospective TODO: explicit target objects fetch from a non-Git supervisor workspace" "$isolation_rc" \
		"rc=$rc output=$output"
	print_result "prospective TODO: unrelated large history blobs are not transferred" \
		"$([[ "$(<"$transfer_log")" == "checked" ]] && printf '0' || printf '1')" \
		"log=$(<"$transfer_log")"

	rc=0
	output=$(AIDEVOPS_PROSPECTIVE_FETCH_TIMEOUT=1 AIDEVOPS_TEST_FETCH_DELAY=5 \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$supervisor_workspace" "$git_probe") || rc=$?
	cleanup_rc=0
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO: bounded object transfer timeout fails closed" \
		"$([[ "$rc" -ne 0 && "$cleanup_rc" -eq 0 && "$output" == *"object transfer exceeded 1s"* ]] && printf '0' || printf '1')" \
		"output=$output"

	rc=0
	"$TEST_NATIVE_GIT" -C "$remote_url" config uploadpack.allowFilter false || return 0
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$supervisor_workspace") || rc=$?
	"$TEST_NATIVE_GIT" -C "$remote_url" config uploadpack.allowFilter true || return 0
	print_result "prospective TODO: remote without partial fetch support fails closed" \
		"$([[ "$rc" -ne 0 && "$output" == *"does not support partial fetch"* ]] && printf '0' || printf '1')" \
		"output=$output"

	rc=0
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'otherorg/otherrepo') || rc=$?
	print_result "prospective TODO: target repository mismatch fails closed" \
		"$([[ "$rc" -ne 0 && "$output" == *"does not match the explicit target"* ]] && printf '0' || printf '1')" \
		"output=$output"

	rc=0
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" stub 'https://attacker.invalid/testorg/testrepo.git') || rc=$?
	print_result "prospective TODO: target remote URL mismatch fails closed" \
		"$([[ "$rc" -ne 0 && "$output" == *"remote URL does not match the explicit target"* ]] && printf '0' || printf '1')" \
		"output=$output"

	# GH#34079: the generated pull ref is absent while the pinned head commit
	# remains reachable from an ordinary branch on the same remote.
	rc=0
	cleanup_rc=0
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref refs/heads/pr-head-copy "$head_sha" || return 0
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref -d refs/pull/42/head || return 0
	: >"$transfer_log"
	output=$(AIDEVOPS_TEST_TRANSFER_LOG="$transfer_log" AIDEVOPS_TEST_UNRELATED_BLOBS="${fixture_root}/unrelated.blobs" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$supervisor_workspace" "$git_probe") || rc=$?
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO: absent pull ref falls back to the pinned head commit" \
		"$([[ "$rc" -eq 0 && "$cleanup_rc" -eq 0 && "$output" == *"fetching the pinned head commit"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	print_result "prospective TODO: pull-ref fallback transfers no unrelated history blobs" \
		"$([[ "$(<"$transfer_log")" == "checked" ]] && printf '0' || printf '1')" \
		"log=$(<"$transfer_log")"

	test_prospective_todo_stale_pull_ref "$fixture_dir" "$base_sha" "$head_sha" \
		"$remote_url" "$supervisor_workspace" "$git_probe" "$transfer_log"

	rc=0
	cleanup_rc=0
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$(printf 'a%.0s' {1..40})" live "$remote_url" \
		'testorg/testrepo' "$supervisor_workspace") || rc=$?
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO: absent pull ref with an unavailable pinned head fails closed" \
		"$([[ "$rc" -ne 0 && "$cleanup_rc" -eq 0 && "$output" == *"unable to materialize pinned PR commits"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref refs/pull/42/head "$head_sha" || return 0
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref -d refs/heads/pr-head-copy || return 0
	test_prospective_cache "$fixture_dir" "$base_sha" "$head_sha" "$remote_url"
	return 0
}

# Exercise the real gh credential-helper routing without a network or keychain.
# The Git adapter asks for credentials before a real local partial fetch; the
# bounded production wrapper, stdin handling and promisor cleanup remain real.
test_prospective_fetch_auth_retry() {
	local remote_url="$1" base_sha="$2"
	local root="${TEST_ROOT}/auth-retry" output="" rc=0 mode=""
	mkdir -p "${root}/bin" || return 1
	cat >"${root}/bin/gh" <<'GHSTUB'
#!/usr/bin/env bash
[[ "$*" == 'auth git-credential get' ]] || exit 1
count=$(<"${AUTH_TEST_ROOT}/count")
count=$((count + 1))
printf '%s\n' "$count" >"${AUTH_TEST_ROOT}/count"
if [[ "$AUTH_TEST_MODE" == always || "$count" -eq 1 ]]; then
	exit 1
fi
printf 'username=fixture\npassword=fixture-only\n\n'
GHSTUB
	cat >"${root}/git-probe" <<'GITSTUB'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
	[[ "$arg" != fetch ]] || break
	args+=("$arg")
done
if [[ "$arg" == fetch ]]; then
	# Preserve all production credential config; suppress fake credential output.
	"$TEST_NATIVE_GIT" "${args[@]}" credential fill <<<'protocol=https
host=fixture.invalid
' >/dev/null || exit $?
fi
exec "$TEST_NATIVE_GIT" "$@"
GITSTUB
	chmod +x "${root}/bin/gh" "${root}/git-probe" || return 1
	for mode in once always; do
		rc=0
		printf '0\n' >"${root}/count"
		output=$(
			exec 2>&1
			source "${SCRIPT_DIR}/../shared-constants.sh"
			source "${SCRIPT_DIR}/../full-loop-helper-merge-prospective.sh"
			export PATH="${root}/bin:${PATH}" AUTH_TEST_ROOT="$root" AUTH_TEST_MODE="$mode"
			local object_repo="${root}/${mode}.git" fetch_rc=0
			"$TEST_NATIVE_GIT" init --bare -q "$object_repo" || exit 1
			_merge_configure_prospective_remote "$TEST_NATIVE_GIT" "$object_repo" "$remote_url" || exit 1
			printf '%s\n' "$base_sha" >"${root}/wanted"
			_merge_fetch_partial_objects "${root}/git-probe" "$object_repo" "${root}/wanted" \
				--stdin -- "$_MERGE_PROSPECTIVE_REMOTE" || fetch_rc=$?
			_merge_prospective_store_is_lazy_fetch_free "$TEST_NATIVE_GIT" "$object_repo" || exit 90
			[[ "$(<"${root}/count")" -eq 2 ]] || exit 91
			if [[ "$mode" == once ]]; then
				[[ "$fetch_rc" -eq 0 ]] || exit 92
				"$TEST_NATIVE_GIT" -C "$object_repo" cat-file -e "${base_sha}^{commit}" || exit 93
			else
				[[ "$fetch_rc" -eq 1 ]] || exit 94
			fi
		) || rc=$?
		if [[ "$mode" == once ]]; then
			[[ "$output" != *"could not authenticate"* ]] || rc=95
		else
			[[ "$output" == *"prospective fetch could not authenticate to the target host through the gh credential helper"* ]] || rc=96
		fi
		print_result "prospective fetch: auth failure ${mode}, exactly two attempts and no lazy fetch" "$rc" "output=$output"
	done
	return 0
}

# Exercise real protocol negotiation, not a fetch stub. A separate HOME keeps
# cache state within the fixture; the only validation override permits its
# local bare remote in place of the production-pinned HTTPS URL.
test_prospective_cache() {
	local fixture_dir="$1" base_sha="$2" head_sha="$3" remote_url="$4"
	local output="" rc=0 cache_repo="${fixture_dir}/attacker-home/.aidevops/.agent-workspace/cache/prospective/github.com/testorg/testrepo.git"
	output=$(
		source "${SCRIPT_DIR}/../shared-constants.sh"
		source "${SCRIPT_DIR}/../full-loop-helper-merge-prospective.sh"
		_merge_validate_target_remote_url() { return 0; }
		export HOME="${fixture_dir}/cache-home"
		local cache="${HOME}/.aidevops/.agent-workspace/cache/prospective/github.com/testorg/testrepo.git"
		local root="${fixture_dir}/cache-context" object_repo="" cold="" warm="" advanced="" warm_seconds=0
		local work="${remote_url%/remote.git}/work" previous="" i=0
		previous=$("$TEST_NATIVE_GIT" -C "$work" rev-parse main) || exit 1
		# A thousand-commit fixture makes full-history retransfers measurable
		# without a network dependency or expensive per-commit subprocesses.
		for ((i = 0; i < 1000; i++)); do
			printf 'commit refs/heads/cache-benchmark\ncommitter Test <test@test.local> %s +0000\ndata 5\ncache\n' "$((1700000000 + i))"
			[[ "$i" -ne 0 ]] || printf 'from %s\n' "$previous"
			printf '\n'
		done | "$TEST_NATIVE_GIT" -C "$work" fast-import --quiet || exit 1
		"$TEST_NATIVE_GIT" -C "$work" update-ref refs/heads/main refs/heads/cache-benchmark || exit 1
		"$TEST_NATIVE_GIT" -C "$work" push -q origin main || exit 1
		mkdir -p "$root" || exit 1
		object_repo=$(_merge_create_prospective_object_context "$root" "$TEST_NATIVE_GIT") || exit 1
		_merge_try_prospective_cache "$TEST_NATIVE_GIT" "$object_repo" "$remote_url" testorg/testrepo main || exit 1
		cold=$("$TEST_NATIVE_GIT" -C "$cache" count-objects -v | awk '$1 == "in-pack:" {print $2}')
		_merge_prospective_store_is_lazy_fetch_free "$TEST_NATIVE_GIT" "$cache" || exit 1
		_merge_prospective_store_is_lazy_fetch_free "$TEST_NATIVE_GIT" "$object_repo" || exit 1
		# New private context, same cache. An unchanged warm refresh must not
		# receive any packfile; a subsequent base commit adds just commit/tree.
		root="${fixture_dir}/cache-warm"
		mkdir -p "$root" || exit 1
		object_repo=$(_merge_create_prospective_object_context "$root" "$TEST_NATIVE_GIT") || exit 1
		SECONDS=0
		GIT_TRACE_PACKET="${root}/packet.log" _merge_try_prospective_cache \
			"$TEST_NATIVE_GIT" "$object_repo" "$remote_url" testorg/testrepo main || exit 1
		warm_seconds=$SECONDS
		warm=$("$TEST_NATIVE_GIT" -C "$cache" count-objects -v | awk '$1 == "in-pack:" {print $2}')
		[[ "$cold" -gt 0 && "$warm" -eq "$cold" ]] || exit 1
		! grep -q 'packfile' "${root}/packet.log" || exit 1
		"$TEST_NATIVE_GIT" -C "${remote_url%/remote.git}/work" commit -q --allow-empty -m 'cache incremental commit' || exit 1
		"$TEST_NATIVE_GIT" -C "${remote_url%/remote.git}/work" push -q origin main || exit 1
		root="${fixture_dir}/cache-incremental"
		mkdir -p "$root" || exit 1
		object_repo=$(_merge_create_prospective_object_context "$root" "$TEST_NATIVE_GIT") || exit 1
		_merge_try_prospective_cache "$TEST_NATIVE_GIT" "$object_repo" "$remote_url" testorg/testrepo main || exit 1
		advanced=$("$TEST_NATIVE_GIT" -C "$cache" count-objects -v | awk '$1 == "in-pack:" {print $2}')
		[[ "$advanced" -eq $((cold + 1)) ]] || exit 1
		_merge_fetch_pinned_commit_objects 42 main "$base_sha" "$head_sha" \
			"$object_repo" "$remote_url" "$TEST_NATIVE_GIT" || exit 1
		# Snapshot objects remain usable after the persistent store is pruned.
		rm -rf "$cache" || exit 1
		_merge_run_config_isolated_git "$TEST_NATIVE_GIT" "$root" -C "$object_repo" \
			merge-tree --write-tree "$base_sha" "$head_sha" >/dev/null || exit 1
		printf 'cache objects cold=%s warm=%s incremental=%s; warm=%ss; snapshot survives pruning\n' "$cold" "$warm" "$advanced" "$warm_seconds"
	) || rc=$?
	print_result "prospective cache: cold/warm/delta negotiation, no lazy fetch, pruning-safe snapshot" "$rc" "output=$output"
	[[ "$rc" -ne 0 ]] || printf '%s\n' "$output"

	test_prospective_cache_credentials "$fixture_dir" "$remote_url"

	rc=0
	output=$(AIDEVOPS_TEST_CACHE_FETCH_FAIL=1 run_prospective_todo_guard \
		"$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" testorg/testrepo \
		"$fixture_dir" "${TEST_ROOT}/prospective-git-probe") || rc=$?
	print_result "prospective cache: failed refresh falls back to full-fetch verdict" "$rc" "output=$output"

	rc=0
	mkdir -p "${cache_repo}.lock" || return 1
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url") || rc=$?
	rmdir "${cache_repo}.lock" || return 1
	print_result "prospective cache: held lock falls back to full-fetch verdict" "$rc" "output=$output"

	rc=0
	# A broken object store must not prevent a guard from using the ordinary
	# fetch path, nor leave an alternate pointing at unavailable objects.
	rm -rf "${cache_repo}/objects/pack"
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url") || rc=$?
	print_result "prospective cache: corrupt cache falls back to full-fetch verdict" "$rc" "output=$output"
	return 0
}

# GH#41345: the cache fetch must see the caller's real gh config dir even
# though HOME/XDG_CONFIG_HOME are emptied, or private repos cannot authenticate.
# A keyring-stored token also needs the real HOME, which only the gh
# credential helper receives; Git itself keeps the empty context homes.
test_prospective_cache_credentials() {
	local fixture_dir="$1" remote_url="$2"
	local output="" rc=0
	output=$(
		source "${SCRIPT_DIR}/../shared-constants.sh"
		source "${SCRIPT_DIR}/../full-loop-helper-merge-prospective.sh"
		_merge_validate_target_remote_url() { return 0; }
		export HOME="${fixture_dir}/ghcfg-home"
		unset GH_CONFIG_DIR
		export XDG_CONFIG_HOME="${fixture_dir}/ghcfg-xdg"
		local root="${fixture_dir}/ghcfg-context" object_repo="" seen="${fixture_dir}/ghcfg-seen"
		local wrapper="${fixture_dir}/ghcfg-git.sh"
		# The wrapper must log its own run-time environment, not this shell's.
		# shellcheck disable=SC2016
		printf '#!/bin/sh\nprintf "%%s|%%s|%%s|%%s\\n" "$GH_CONFIG_DIR" "$HOME" "$_MERGE_PROSPECTIVE_CREDENTIAL_HOME" "$*" >> "%s"\nexec "%s" "$@"\n' "$seen" "$TEST_NATIVE_GIT" >"$wrapper" || exit 1
		chmod +x "$wrapper" || exit 1
		mkdir -p "$root" || exit 1
		object_repo=$(_merge_create_prospective_object_context "$root" "$TEST_NATIVE_GIT") || exit 1
		_merge_try_prospective_cache "$wrapper" "$object_repo" "$remote_url" testorg/testrepo main || exit 1
		grep -qF "${XDG_CONFIG_HOME}/gh|" "$seen" || exit 1
		# The fetch: Git runs with the empty context HOME, while the helper
		# command reads the caller's real HOME from the exported variable.
		local fetch_lines=""
		fetch_lines=$(grep -F ' fetch ' "$seen") || exit 1
		[[ "$fetch_lines" == *"|${root}/home|${fixture_dir}/ghcfg-home|"* ]] || exit 1
		# shellcheck disable=SC2016
		[[ "$fetch_lines" == *'credential.helper=!HOME="$_MERGE_PROSPECTIVE_CREDENTIAL_HOME" gh auth git-credential'* ]] || exit 1
	) || rc=$?
	print_result "prospective cache: fetch keeps the real gh config dir" "$rc" "output=$output"
	return 0
}

# Reuses the live-fetch fixture while keeping each test function bounded.
test_prospective_todo_stale_pull_ref() {
	local fixture_dir="$1" base_sha="$2" head_sha="$3" remote_url="$4"
	local supervisor_workspace="$5" git_probe="$6" transfer_log="$7"
	local fixture_root="${fixture_dir%/caller}" output="" rc=0 cleanup_rc=0
	# GH#35304: a successful pull-ref fetch can still return an older commit.
	rc=0
	cleanup_rc=0
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref refs/pull/42/head "$base_sha" || return 0
	: >"$transfer_log"
	output=$(AIDEVOPS_TEST_TRANSFER_LOG="$transfer_log" AIDEVOPS_TEST_UNRELATED_BLOBS="${fixture_root}/unrelated.blobs" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$supervisor_workspace" "$git_probe") || rc=$?
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO: stale pull ref falls back to the pinned head commit" \
		"$([[ "$rc" -eq 0 && "$cleanup_rc" -eq 0 && "$output" == *"is stale (${base_sha}); fetching the pinned head commit ${head_sha}"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	print_result "prospective TODO: stale pull-ref fallback transfers no unrelated history blobs" \
		"$([[ "$(<"$transfer_log")" == "checked" ]] && printf '0' || printf '1')" \
		"log=$(<"$transfer_log")"

	rc=0
	cleanup_rc=0
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$(printf 'a%.0s' {1..40})" live "$remote_url" \
		'testorg/testrepo' "$supervisor_workspace") || rc=$?
	prospective_contexts_clean "$fixture_dir" || cleanup_rc=$?
	print_result "prospective TODO: stale pull ref with an unavailable pinned head reports both SHAs" \
		"$([[ "$rc" -ne 0 && "$cleanup_rc" -eq 0 && "$output" == *"Stale pull ref head ${base_sha} differs from pinned head $(printf 'a%.0s' {1..40}); direct pinned-head fetch failed"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	"$TEST_NATIVE_GIT" -C "$remote_url" update-ref -d refs/pull/42/head || return 0
	return 0
}

test_prospective_todo_crisscross_fetch_guard() {
	local fixture_dir="" fixture_root="" base_sha="" head_sha="" remote_url="" git_probe="" output="" rc=0
	local no_timeout_dir=""
	fixture_dir=$(create_prospective_crisscross_fixture) || return 0
	fixture_root="${fixture_dir%/caller}"
	base_sha=$(<"${fixture_root}/base.sha")
	head_sha=$(<"${fixture_root}/head.sha")
	remote_url=$(<"${fixture_root}/remote.url")
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url") || rc=$?
	print_result "prospective TODO: criss-cross virtual merge base blobs are materialized" "$rc" "output=$output"

	rc=0
	no_timeout_dir=$(create_no_timeout_path_dir) || return 0
	output=$(AIDEVOPS_TEST_GUARD_PATH="${TEST_ROOT}/bin:${SCRIPT_DIR}/..:${no_timeout_dir}" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url") || rc=$?
	print_result "prospective TODO: blobs are materialized without timeout/gtimeout (GH#33619)" "$rc" "output=$output"

	rc=0
	git_probe=$(create_prospective_git_probe) || return 0
	output=$(AIDEVOPS_TEST_SKIP_BLOB_FETCH=1 \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" 'testorg/testrepo' \
		"$fixture_dir" "$git_probe") || rc=$?
	print_result "prospective TODO: blobs missing after a zero-exit fetch fail closed with counts" \
		"$([[ "$rc" -ne 0 && "$output" == *"required prospective blobs were not materialized"* && "$output" != *"lazy fetching disabled"* ]] && printf '0' || printf '1')" \
		"output=$output"
	rc=0
	prospective_contexts_clean "$fixture_dir" || rc=$?
	print_result "prospective TODO: criss-cross checks clean isolated contexts" "$rc"
	return 0
}
