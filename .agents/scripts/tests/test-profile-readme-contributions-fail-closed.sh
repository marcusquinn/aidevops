#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression coverage for fail-closed profile contribution generation.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../profile-readme-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s\n       %s\n' "$name" "$detail"
	return 0
}

teardown() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

write_gh_stub() {
	local bin_dir="$1"
	mkdir -p "$bin_dir"
	cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail

scenario="${GH_SCENARIO:-success}"
[[ "${1:-}" == "api" ]] || exit 1
endpoint="${2:-}"

case "$endpoint" in
users/fixture/repos*)
	case "$scenario" in
	list-failure)
		printf '%s\n' '{"message":"API rate limit exceeded","status":"403"}'
		exit 1
		;;
	list-failure-valid-output)
		printf '%s\n' '[{"fork":true,"name":"fork-one"}]'
		exit 1
		;;
	malformed-list)
		printf '%s\n' '{"message":"API rate limit exceeded","status":"403"}'
		exit 0
		;;
	esac
	printf '%s\n' '[{"fork":true,"name":"fork-one"}]'
	exit 0
	;;
repos/fixture/fork-one)
	case "$scenario" in
	fork-failure)
		printf '%s\n' '{"message":"API rate limit exceeded","status":"403"}'
		exit 1
		;;
	fork-failure-valid-output)
		printf 'fork-one\tFork description\thttps://example.invalid/fork-one\n'
		exit 1
		;;
	malformed-fork)
		printf '%s\n' '{"message":"API rate limit exceeded","status":"403"}'
		exit 0
		;;
	marker-injection)
		printf 'fork-one\tUnsafe <!-- CONTRIBUTIONS-END --> marker\thttps://example.invalid/fork-one\n'
		exit 0
		;;
	synthesized-marker)
		printf 'fork-one\tUnsafe <![-- CONTRIBUTIONS-END --]> marker\thttps://example.invalid/fork-one\n'
		exit 0
		;;
	changed)
		printf 'fork-one\tChanged fork description\thttps://example.invalid/fork-one\n'
		exit 0
		;;
	esac
	printf 'fork-one\tFork description\thttps://example.invalid/fork-one\n'
	exit 0
	;;
repos/upstream/configured)
	if [[ "$scenario" == "configured-failure" ]]; then
		printf '%s\n' '{"message":"API rate limit exceeded","status":"403"}'
		exit 1
	fi
	if [[ "$scenario" == "configured-failure-valid-output" ]]; then
		printf 'configured\tNo description\thttps://example.invalid/configured\n'
		exit 1
	fi
	printf 'configured\tNo description\thttps://example.invalid/configured\n'
	exit 0
	;;
esac

exit 1
STUB
	chmod +x "${bin_dir}/gh"
	return 0
}

create_fixture() {
	local case_name="$1"
	local case_root="${TEST_ROOT}/${case_name}"
	local fixture_home="${case_root}/home"
	local profile_repo="${case_root}/fixture"
	local remote_repo="${case_root}/remote.git"

	mkdir -p "${fixture_home}/.config/aidevops" "$profile_repo"
	git init --bare --initial-branch=main "$remote_repo" >/dev/null
	git init -b main "$profile_repo" >/dev/null
	git -C "$profile_repo" config user.name "Fixture"
	git -C "$profile_repo" config user.email "fixture@example.invalid"
	git -C "$profile_repo" config commit.gpgsign false
	git -C "$profile_repo" remote add origin "$remote_repo"

	cat >"${profile_repo}/README.md" <<'README'
# Fixture Profile

<!-- CONTRIBUTIONS-START -->
## Contributions

- **[last-known-good](https://example.invalid/last-known-good)** -- Preserved content
<!-- CONTRIBUTIONS-END -->
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: seed profile" >/dev/null
	git -C "$profile_repo" push -u origin main >/dev/null

	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${profile_repo}",
      "slug": "fixture/fixture",
      "priority": "profile"
    },
    {
      "path": "${case_root}/configured",
      "slug": "upstream/configured",
      "contributed": true
    }
  ]
}
EOF
	write_gh_stub "${case_root}/bin"
	printf '%s\n' "$case_root"
	return 0
}

read_remote_readme() {
	local remote_repo="$1"
	local output_file="$2"
	git --git-dir="$remote_repo" show main:README.md >"$output_file"
	return $?
}

run_failure_case() {
	local scenario="$1"
	local case_root
	case_root=$(create_fixture "$scenario") || return 1
	local profile_repo="${case_root}/fixture"
	local before_file="${case_root}/before.md"
	cp "${profile_repo}/README.md" "$before_file"

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO="$scenario" \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 0 ]]; then
		fail "$scenario fails closed" "helper unexpectedly succeeded"
		return 0
	fi
	if ! cmp -s "$before_file" "${profile_repo}/README.md"; then
		fail "$scenario preserves README" "README changed after API failure"
		return 0
	fi
	if [[ -n "$(git -C "$profile_repo" status --porcelain)" ]]; then
		fail "$scenario preserves git state" "profile repository became dirty"
		return 0
	fi
	if [[ "$output" == *"API rate limit exceeded"* ]]; then
		fail "$scenario discards API error payload" "raw error payload leaked into output"
		return 0
	fi
	if [[ "$output" != *"preserv"* ]]; then
		fail "$scenario reports preservation" "missing preservation warning: ${output}"
		return 0
	fi
	if [[ -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]]; then
		fail "$scenario leaves throttle open" "failure incorrectly recorded as a successful refresh"
		return 0
	fi
	pass "$scenario fails closed without mutation"
	return 0
}

test_static_section_failure_preserves_content() {
	local case_root
	case_root=$(create_fixture "static-section-failure") || return 1
	local profile_repo="${case_root}/fixture"
	cat >"${profile_repo}/README.md" <<'README'
# Fixture Profile

## Contributions

- **[last-known-good](https://example.invalid/last-known-good)** -- Preserved static content

## Connect

- Existing content
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: use static contributions" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "${profile_repo}/README.md" "${case_root}/before-static.md"

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=list-failure \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-static.md" "${profile_repo}/README.md"; then
		fail "marker migration waits for validated data" "exit=${exit_code} output=${output}"
		return 0
	fi
	if [[ -n "$(git -C "$profile_repo" status --porcelain)" ]]; then
		fail "marker migration failure preserves git state" "profile repository became dirty"
		return 0
	fi
	pass "marker migration waits for validated data"
	return 0
}

test_static_transform_failure_preserves_content() {
	local case_root
	case_root=$(create_fixture "static-transform-failure") || return 1
	local profile_repo="${case_root}/fixture"
	cat >"${profile_repo}/README.md" <<'README'
# Fixture Profile

## Contributions

- Existing static contribution

## Connect
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: use static section" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "${profile_repo}/README.md" "${case_root}/before-transform.md"
	cat >"${case_root}/bin/awk" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
	chmod +x "${case_root}/bin/awk"

	local exit_code=0
	HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-transform.md" "${profile_repo}/README.md"; then
		fail "static transform failure preserves content" "exit=${exit_code}"
		return 0
	fi
	pass "static transform failure preserves content"
	return 0
}

test_invalid_static_transform_preserves_content() {
	local case_root
	case_root=$(create_fixture "invalid-static-transform") || return 1
	local profile_repo="${case_root}/fixture"
	cat >"${profile_repo}/README.md" <<'README'
# Fixture Profile
## Contributions
- First section
## Connect
## Contributions
- Second section
## End
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: duplicate static sections" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "${profile_repo}/README.md" "${case_root}/before-invalid-transform.md"

	local exit_code=0
	HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-invalid-transform.md" "${profile_repo}/README.md"; then
		fail "invalid static transform preserves content" "exit=${exit_code}"
		return 0
	fi
	pass "invalid static transform preserves content"
	return 0
}

test_renderer_failure_after_migration_preserves_content() {
	local case_root
	case_root=$(create_fixture "renderer-after-migration") || return 1
	local profile_repo="${case_root}/fixture"
	cat >"${profile_repo}/README.md" <<'README'
# Fixture Profile
## Contributions
- Existing static contribution
## Connect
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: static section before renderer failure" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "${profile_repo}/README.md" "${case_root}/before-renderer.md"
	local real_awk
	real_awk=$(command -v awk)
	cat >"${case_root}/bin/awk" <<STUB
#!/usr/bin/env bash
case "\$*" in
*in_old_contrib*) exec "${real_awk}" "\$@" ;;
*) exit 1 ;;
esac
STUB
	chmod +x "${case_root}/bin/awk"

	local exit_code=0
	HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-renderer.md" "${profile_repo}/README.md"; then
		fail "renderer failure after migration preserves content" "exit=${exit_code}"
		return 0
	fi
	pass "renderer failure after migration preserves content"
	return 0
}

test_final_replacement_failure_preserves_content() {
	local case_root
	case_root=$(create_fixture "final-replacement-failure") || return 1
	local profile_repo="${case_root}/fixture"
	cp "${profile_repo}/README.md" "${case_root}/before-replacement.md"
	cat >"${case_root}/bin/mv" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
	chmod +x "${case_root}/bin/mv"

	local exit_code=0
	HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-replacement.md" "${profile_repo}/README.md"; then
		fail "final replacement failure preserves content" "exit=${exit_code}"
		return 0
	fi
	if [[ -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]]; then
		fail "final replacement failure leaves throttle open" "failure recorded as success"
		return 0
	fi
	pass "final replacement failure preserves content"
	return 0
}

test_malformed_markers_fail() {
	local case_root
	case_root=$(create_fixture "malformed-markers") || return 1
	local profile_repo="${case_root}/fixture"
	local readme="${profile_repo}/README.md"
	grep -vF '<!-- CONTRIBUTIONS-END -->' "$readme" >"${case_root}/without-end.md"
	mv "${case_root}/without-end.md" "$readme"
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: remove end marker" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "$readme" "${case_root}/before-malformed.md"

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-malformed.md" "$readme"; then
		fail "malformed markers fail without mutation" "exit=${exit_code} output=${output}"
		return 0
	fi
	if [[ -n "$(git -C "$profile_repo" status --porcelain)" ]]; then
		fail "malformed markers preserve git state" "profile repository became dirty"
		return 0
	fi
	pass "malformed markers fail without mutation"
	return 0
}

test_marker_topology_rejected() {
	local topology="$1"
	local case_root
	case_root=$(create_fixture "topology-${topology}") || return 1
	local profile_repo="${case_root}/fixture"
	local readme="${profile_repo}/README.md"
	case "$topology" in
	orphan-end)
		grep -vF '<!-- CONTRIBUTIONS-START -->' "$readme" >"${case_root}/invalid.md"
		;;
	reversed)
		cat >"${case_root}/invalid.md" <<'README'
# Fixture Profile
<!-- CONTRIBUTIONS-END -->
Old content
<!-- CONTRIBUTIONS-START -->
README
		;;
	duplicate-start)
		cp "$readme" "${case_root}/invalid.md"
		printf '%s\n' '<!-- CONTRIBUTIONS-START -->' >>"${case_root}/invalid.md"
		;;
	joined-end-before-start)
		cat >"${case_root}/invalid.md" <<'README'
# Fixture Profile
Old content<!-- CONTRIBUTIONS-END -->
<!-- CONTRIBUTIONS-START -->
README
		;;
	esac
	mv "${case_root}/invalid.md" "$readme"
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: create invalid marker topology" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null
	cp "$readme" "${case_root}/before-topology.md"

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] || ! cmp -s "${case_root}/before-topology.md" "$readme"; then
		fail "${topology} marker topology is rejected" "exit=${exit_code} output=${output}"
		return 0
	fi
	pass "${topology} marker topology is rejected"
	return 0
}

test_legacy_joined_marker_is_repaired() {
	local case_root
	case_root=$(create_fixture "legacy-joined-marker") || return 1
	local profile_repo="${case_root}/fixture"
	local readme="${profile_repo}/README.md"
	awk '
		/last-known-good/ { printf "%s", $0; next }
		/<!-- CONTRIBUTIONS-END -->/ { print; next }
		{ print }
	' "$readme" >"${case_root}/joined.md"
	mv "${case_root}/joined.md" "$readme"
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: join legacy end marker" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null

	local output=""
	if ! output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1); then
		fail "legacy joined marker is repaired" "$output"
		return 0
	fi
	local remote_readme="${case_root}/remote-readme.md"
	read_remote_readme "${case_root}/remote.git" "$remote_readme"
	if [[ "$(grep -cFx '<!-- CONTRIBUTIONS-START -->' "$remote_readme")" -ne 1 ]] ||
		[[ "$(grep -cFx '<!-- CONTRIBUTIONS-END -->' "$remote_readme")" -ne 1 ]]; then
		fail "legacy joined marker becomes one exact pair" "marker counts are invalid"
		return 0
	fi
	pass "legacy joined marker is repaired"
	return 0
}

test_successful_refresh() {
	local case_root
	case_root=$(create_fixture "success") || return 1
	local profile_repo="${case_root}/fixture"
	local output=""

	if ! output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1); then
		fail "healthy refresh succeeds" "$output"
		return 0
	fi
	local readme="${case_root}/remote-readme.md"
	read_remote_readme "${case_root}/remote.git" "$readme"
	if ! grep -Fq -- '- **[configured](https://example.invalid/configured)** -- No description' "$readme" ||
		! grep -Fq -- '- **[fork-one](https://example.invalid/fork-one)** -- Fork description' "$readme"; then
		fail "healthy refresh renders validated records" "expected contribution lines missing"
		return 0
	fi
	local configured_line fork_line
	configured_line=$(grep -nF -- '- **[configured]' "$readme" | cut -d: -f1)
	fork_line=$(grep -nF -- '- **[fork-one]' "$readme" | cut -d: -f1)
	if [[ "$configured_line" -ge "$fork_line" ]]; then
		fail "healthy refresh sorts records" "configured=${configured_line} fork=${fork_line}"
		return 0
	fi
	if ! grep -qxF '<!-- CONTRIBUTIONS-END -->' "$readme"; then
		fail "healthy refresh keeps end marker on its own line" "end marker was joined to generated content"
		return 0
	fi
	if [[ ! -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]]; then
		fail "healthy refresh records throttle" "success timestamp missing"
		return 0
	fi
	pass "healthy refresh renders deterministic validated content"
	return 0
}

test_total_contributions_block_does_not_collide() {
	local case_root
	case_root=$(create_fixture "total-contributions-chart") || return 1
	local profile_repo="${case_root}/fixture"
	cat >>"${profile_repo}/README.md" <<'README'

<!-- TOTAL-CONTRIBUTIONS-START -->
Chart
<!-- TOTAL-CONTRIBUTIONS-END -->
README
	git -C "$profile_repo" add README.md
	git -C "$profile_repo" commit -m "test: add total contributions chart block" >/dev/null
	git -C "$profile_repo" push origin main >/dev/null

	local output=""
	if ! output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1); then
		fail "total contributions block does not collide" "$output"
		return 0
	fi
	local readme="${case_root}/remote-readme.md"
	read_remote_readme "${case_root}/remote.git" "$readme"
	if ! grep -Fq -- '- **[fork-one](https://example.invalid/fork-one)**' "$readme" ||
		! grep -qxF '<!-- TOTAL-CONTRIBUTIONS-END -->' "$readme"; then
		fail "total contributions block does not collide" "refresh output or chart block missing"
		return 0
	fi
	pass "total contributions block does not collide"
	return 0
}

test_unchanged_refresh_records_throttle() {
	local case_root
	case_root=$(create_fixture "unchanged") || return 1
	local profile_repo="${case_root}/fixture"
	local run_env_path="${case_root}/bin:${PATH}"

	if ! HOME="${case_root}/home" PATH="$run_env_path" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1; then
		fail "unchanged refresh fixture setup" "initial refresh failed"
		return 0
	fi
	rm -f "${case_root}/home/.aidevops/cache/contributions-last-update"
	local before_head
	before_head=$(git --git-dir="${case_root}/remote.git" rev-parse main)
	local output=""
	if ! output=$(HOME="${case_root}/home" PATH="$run_env_path" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1); then
		fail "unchanged refresh succeeds" "$output"
		return 0
	fi
	if [[ "$output" != *"Contributions unchanged"* ]] ||
		[[ ! -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]] ||
		[[ "$before_head" != "$(git --git-dir="${case_root}/remote.git" rev-parse main)" ]]; then
		fail "unchanged refresh records throttle" "output=${output}"
		return 0
	fi
	pass "unchanged refresh records throttle without a commit"
	return 0
}

test_push_failure_propagates() {
	local case_root
	case_root=$(create_fixture "push-failure") || return 1
	local profile_repo="${case_root}/fixture"
	local canonical_head=""
	canonical_head=$(git -C "$profile_repo" rev-parse HEAD)
	git -C "$profile_repo" remote set-url origin "${case_root}/missing-remote.git"

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 || "$output" != *"could not prepare profile publication worktree"* ]]; then
		fail "push failure propagates" "exit=${exit_code} output=${output}"
		return 0
	fi
	if [[ -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]]; then
		fail "push failure leaves throttle open" "failure incorrectly recorded as success"
		return 0
	fi

	git -C "$profile_repo" remote set-url origin "${case_root}/remote.git"
	local retry_output=""
	if ! retry_output=$(HOME="${case_root}/home" PATH="${case_root}/bin:${PATH}" GH_SCENARIO=success \
		bash "$HELPER" update-contributions 2>&1); then
		fail "push retry succeeds" "$retry_output"
		return 0
	fi
	local local_head remote_head
	local_head=$(git -C "$profile_repo" rev-parse HEAD)
	remote_head=$(git --git-dir="${case_root}/remote.git" rev-parse main)
	if [[ "$local_head" != "$canonical_head" || "$remote_head" == "$canonical_head" ]] ||
		[[ ! -f "${case_root}/home/.aidevops/cache/contributions-last-update" ]]; then
		fail "push retry closes throttle after remote sync" "local=${local_head} remote=${remote_head} output=${retry_output}"
		return 0
	fi
	pass "push failure propagates and retry synchronizes remote"
	return 0
}

test_unrelated_local_work_is_not_published() {
	local mode="$1"
	local case_root
	case_root=$(create_fixture "unrelated-${mode}") || return 1
	local profile_repo="${case_root}/fixture"
	local run_path="${case_root}/bin:${PATH}"
	if ! HOME="${case_root}/home" PATH="$run_path" GH_SCENARIO=success \
		bash "$HELPER" update-contributions >/dev/null 2>&1; then
		fail "${mode} local-work fixture setup" "initial refresh failed"
		return 0
	fi
	rm -f "${case_root}/home/.aidevops/cache/contributions-last-update"
	local remote_before
	remote_before=$(git --git-dir="${case_root}/remote.git" rev-parse main)
	if [[ "$mode" == dirty-readme ]]; then
		printf '%s\n' 'Manual draft' >>"${profile_repo}/README.md"
	elif [[ "$mode" == staged-file ]]; then
		printf '%s\n' 'Unrelated staged file' >"${profile_repo}/NOTES.md"
		git -C "$profile_repo" add NOTES.md
	else
		printf '%s\n' 'Unrelated local commit' >"${profile_repo}/NOTES.md"
		git -C "$profile_repo" add NOTES.md
		git -C "$profile_repo" commit -m "docs: unrelated local work" >/dev/null
	fi

	local output=""
	local exit_code=0
	output=$(HOME="${case_root}/home" PATH="$run_path" GH_SCENARIO=changed \
		bash "$HELPER" update-contributions 2>&1) || exit_code=$?
	local remote_after
	remote_after=$(git --git-dir="${case_root}/remote.git" rev-parse main)
	if [[ "$exit_code" -eq 0 || "$remote_before" != "$remote_after" ]]; then
		fail "${mode} local work is not published" "exit=${exit_code} output=${output}"
		return 0
	fi
	pass "${mode} local work is not published"
	return 0
}

test_renderer_failure_propagates() {
	local exit_code=0
	(
		set -- help
		# shellcheck source=../profile-readme-helper.sh
		source "$HELPER" >/dev/null
		_render_contributions_candidate "/missing/profile-readme" "validated"
	) >/dev/null 2>&1 || exit_code=$?
	if [[ "$exit_code" -eq 0 ]]; then
		fail "renderer failure propagates" "missing input unexpectedly succeeded"
		return 0
	fi
	pass "renderer failure propagates"
	return 0
}

_profile_contrib_case_specs() {
	printf '%s\n' \
		"test_unrelated_local_work_is_not_published|dirty-readme" \
		"test_unrelated_local_work_is_not_published|ahead-commit" \
		"test_unrelated_local_work_is_not_published|staged-file" \
		"test_push_failure_propagates|" \
		"test_unchanged_refresh_records_throttle|" \
		"test_total_contributions_block_does_not_collide|" \
		"test_successful_refresh|" \
		"test_legacy_joined_marker_is_repaired|" \
		"test_marker_topology_rejected|orphan-end" \
		"test_marker_topology_rejected|reversed" \
		"test_marker_topology_rejected|duplicate-start" \
		"test_marker_topology_rejected|joined-end-before-start" \
		"test_malformed_markers_fail|" \
		"test_final_replacement_failure_preserves_content|" \
		"test_renderer_failure_after_migration_preserves_content|" \
		"test_invalid_static_transform_preserves_content|" \
		"test_static_transform_failure_preserves_content|" \
		"test_static_section_failure_preserves_content|" \
		"run_failure_case|list-failure" \
		"run_failure_case|list-failure-valid-output" \
		"run_failure_case|malformed-list" \
		"run_failure_case|fork-failure" \
		"run_failure_case|fork-failure-valid-output" \
		"run_failure_case|malformed-fork" \
		"run_failure_case|configured-failure" \
		"run_failure_case|configured-failure-valid-output" \
		"run_failure_case|marker-injection" \
		"run_failure_case|synthesized-marker" \
		"test_renderer_failure_propagates|"
	return 0
}

_profile_contrib_worker_count() {
	local requested="${AIDEVOPS_TEST_JOBS:-}" detected=""
	if [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	if command -v nproc >/dev/null 2>&1; then
		detected=$(nproc 2>/dev/null || true)
	elif command -v sysctl >/dev/null 2>&1; then
		detected=$(sysctl -n hw.ncpu 2>/dev/null || true)
	fi
	if [[ ! "$detected" =~ ^[1-9][0-9]*$ ]]; then
		detected=4
	fi
	if [[ "$detected" -gt 8 ]]; then
		detected=8
	fi
	printf '%s\n' "$detected"
	return 0
}

_run_single_profile_contrib_case() {
	local result_dir="$1"
	local spec="$2"
	local fn_name="${spec%%|*}"
	local fn_arg="${spec#*|}"
	local rc=0
	mkdir -p "$result_dir" || return 1
	TEST_ROOT="${PROFILE_TEST_ROOT:?}"
	HELPER="${PROFILE_CONTRIB_HELPER:?}"
	cd "$TEST_ROOT" || return 1
	TESTS_RUN=0
	TESTS_FAILED=0
	if [[ -n "$fn_arg" ]]; then
		"$fn_name" "$fn_arg" >"${result_dir}/output.log" 2>&1 || rc=$?
	else
		"$fn_name" >"${result_dir}/output.log" 2>&1 || rc=$?
	fi
	printf '%s %s\n' "$TESTS_RUN" "$TESTS_FAILED" >"${result_dir}/counts"
	printf '%s\n' "$rc" >"${result_dir}/rc"
	return 0
}

_aggregate_profile_contrib_cases() {
	local results_root="$1"
	local cases_file="$2"
	local case_count="$3"
	local idx=0 case_dir="" spec="" rc="" c_run=0 c_fail=0
	while [[ "$idx" -lt "$case_count" ]]; do
		idx=$((idx + 1))
		case_dir="${results_root}/case-${idx}"
		spec=$(sed -n "${idx}p" "$cases_file")
		if [[ -f "${case_dir}/output.log" ]]; then
			cat "${case_dir}/output.log"
		fi
		rc=$(cat "${case_dir}/rc" 2>/dev/null || echo "missing")
		if [[ "$rc" != "0" || ! -f "${case_dir}/counts" ]]; then
			fail "${spec} (runner exit=${rc})" "case subprocess did not complete cleanly"
			continue
		fi
		read -r c_run c_fail <"${case_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ || ! "$c_fail" =~ ^[0-9]+$ ]]; then
			fail "${spec} (invalid counts)" "expected positive test count"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

main() {
	if [[ "${1:-}" == "--run-case" ]]; then
		_run_single_profile_contrib_case "${2:-}" "${3:-}"
		return $?
	fi

	local tmp_base="${TMPDIR:-/tmp}"
	tmp_base="${tmp_base%/}"
	TEST_ROOT=$(mktemp -d "${tmp_base}/profile-contributions-test.XXXXXX") || return 1
	TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P) || return 1
	trap teardown EXIT
	# Exercise publication against disposable repositories, not the host service
	# manager or protected process table. Worktree lifetime guards have their own
	# suites; retain real Git worktree creation, commit and push in these cases.
	local fixture_scripts="$TEST_ROOT/runtime/scripts"
	mkdir -p "$fixture_scripts" || return 1
	cp -R "$SCRIPT_DIR/../." "$fixture_scripts/" || return 1
	cp -R "$SCRIPT_DIR/../../worker-lifecycle" "$TEST_ROOT/runtime/worker-lifecycle" || return 1
	HELPER="$fixture_scripts/profile-readme-helper.sh"
	cat >"$fixture_scripts/worktree-managed-run.py" <<'PY'
import sys

# Select the real helper's guarded legacy path, without requiring systemd.
assert sys.argv[1:] == ['--check-backend']
sys.exit(1)
PY
	cat >"$fixture_scripts/shared-worktree-create.sh" <<'SH'
#!/usr/bin/env bash
worktree_create_registered() {
	local repo="$1"
	local target="$2"
	local ref="$3"
	shift 3
	case "$repo:$target" in
	"${PROFILE_TEST_ROOT:?}"/*:"${PROFILE_TEST_ROOT:?}"/*) ;;
	*) return 1 ;;
	esac
	git -C "$repo" worktree add "$@" "$target" "$ref" || return 1
	return 0
}
SH
	cat >"$fixture_scripts/worktree-helper.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == remove && -n "${2:-}" ]] || exit 1
# Never remove anything outside the disposable suite root, nor force dirty work.
case "$2" in
"${PROFILE_TEST_ROOT:?}"/*) git worktree remove "$2" ;;
*) exit 1 ;;
esac
SH
	chmod +x "$fixture_scripts/worktree-helper.sh" || return 1
	export PROFILE_TEST_ROOT="$TEST_ROOT"
	export PROFILE_CONTRIB_HELPER="$HELPER"
	# Each fixture has private registry state; do not inherit a real managed cwd.
	cd "$TEST_ROOT" || return 1

	local results_root="${TEST_ROOT}/_results"
	local cases_file="${results_root}/cases.txt"
	local ids_file="${results_root}/cases.ids"
	local case_count=0 workers=1 idx=0 spec=""
	mkdir -p "$results_root" || return 1
	_profile_contrib_case_specs >"$cases_file"
	case_count=$(wc -l <"$cases_file" | tr -d ' ')
	workers=$(_profile_contrib_worker_count)
	if [[ "$workers" -gt "$case_count" ]]; then
		workers="$case_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$cases_file")
			_run_single_profile_contrib_case "${results_root}/case-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		PROFILE_CONTRIB_CASES_FILE="$cases_file" \
			PROFILE_CONTRIB_SELF_SCRIPT="${SCRIPT_DIR}/test-profile-readme-contributions-fail-closed.sh" \
			PROFILE_CONTRIB_RESULTS_ROOT="$results_root" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$PROFILE_CONTRIB_CASES_FILE"); bash "$PROFILE_CONTRIB_SELF_SCRIPT" --run-case "${PROFILE_CONTRIB_RESULTS_ROOT}/case-${idx}" "$spec" </dev/null' \
			_ <"$ids_file" || true
	fi
	_aggregate_profile_contrib_cases "$results_root" "$cases_file" "$case_count"

	printf 'Tests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
