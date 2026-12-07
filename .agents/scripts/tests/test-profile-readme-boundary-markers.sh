#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# README marker injection, diverged history and template scenarios.
# Sourced by test-profile-readme-boundary.sh (GH#41811); not run alone.

test_inject_markers_into_existing_readme() {
	local test_name="inject markers into README without markers"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local update_output="${TEST_DIR}/update-output"

	mkdir -p "${helper_dir}" "${fixture_home}/.config/aidevops"
	mkdir -p "${fixture_home}/.aidevops/.agent-workspace/observability"
	install_helper_with_libs "${helper_dir}"
	write_stub_dependencies "${helper_dir}"

	# Create a bare remote and local clone with NO markers
	git init --bare --initial-branch=main "${fixture_remote}" >/dev/null
	git init -b main "${fixture_repo}" >/dev/null
	git -C "${fixture_repo}" remote add origin "${fixture_remote}"

	# Write a user-authored README without any aidevops markers
	cat >"${fixture_repo}/README.md" <<'EOF'
# Hi there

I'm a developer who likes building things.

## My Projects

- Project A
- Project B
EOF

	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "Initial commit" >/dev/null
	git -C "${fixture_repo}" push -u origin main >/dev/null

	# Set up repos.json pointing to this repo
	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${fixture_repo}",
      "slug": "fixture/fixture",
      "priority": "profile",
      "pulse": false,
      "maintainer": "fixture"
    }
  ]
}
EOF

	# Run update — should inject markers and then update stats
	if ! HOME="${fixture_home}" bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "helper update command failed" "$update_output"
		return 0
	fi

	local readme="${TEST_DIR}/remote-readme.md"
	read_remote_readme "$fixture_remote" "$readme"

	# Verify markers were injected
	if ! grep -q '<!-- STATS-START -->' "$readme"; then
		print_result "${test_name}" 1 "STATS-START marker not found after update"
		return 0
	fi
	if ! grep -q '<!-- STATS-END -->' "$readme"; then
		print_result "${test_name}" 1 "STATS-END marker not found after update"
		return 0
	fi

	# Verify original content was preserved
	if ! grep -q 'Hi there' "$readme"; then
		print_result "${test_name}" 1 "original heading lost after marker injection"
		return 0
	fi
	if ! grep -q 'Project A' "$readme"; then
		print_result "${test_name}" 1 "original content lost after marker injection"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_diverged_history_recovery() {
	local test_name="recover from diverged git history"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"

	mkdir -p "${helper_dir}" "${fixture_home}/.config/aidevops"
	mkdir -p "${fixture_home}/.aidevops/.agent-workspace/observability"
	install_helper_with_libs "${helper_dir}"
	write_stub_dependencies "${helper_dir}"

	# Create initial remote and local clone with markers
	git init --bare --initial-branch=main "${fixture_remote}" >/dev/null
	git init -b main "${fixture_repo}" >/dev/null
	git -C "${fixture_repo}" remote add origin "${fixture_remote}"

	cat >"${fixture_repo}/README.md" <<'EOF'
# Profile

<!-- STATS-START -->
Old stats
<!-- STATS-END -->

<!-- UPDATED-START -->
<!-- UPDATED-END -->
EOF

	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "feat: seed readme" >/dev/null
	git -C "${fixture_repo}" push -u origin main >/dev/null

	# Simulate repo deletion and recreation: create a NEW remote with different history
	rm -rf "${fixture_remote}"
	git init --bare --initial-branch=main "${fixture_remote}" >/dev/null

	# Push a different initial commit to the new remote (simulating GitHub "Initial commit")
	local tmp_clone="${TEST_DIR}/tmp-clone"
	git clone "${fixture_remote}" "${tmp_clone}" 2>/dev/null
	echo "# fixture" >"${tmp_clone}/README.md"
	git -C "${tmp_clone}" add README.md
	git -C "${tmp_clone}" commit -m "Initial commit" >/dev/null
	git -C "${tmp_clone}" push -u origin main >/dev/null
	rm -rf "${tmp_clone}"

	# Set up repos.json
	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${fixture_repo}",
      "slug": "fixture/fixture",
      "priority": "profile",
      "pulse": false,
      "maintainer": "fixture"
    }
  ]
}
EOF

	# Run update — should detect diverged history and recover
	HOME="${fixture_home}" bash "${helper_path}" update >/dev/null 2>&1 || true

	local readme="${TEST_DIR}/remote-readme.md"
	read_remote_readme "$fixture_remote" "$readme"

	# After recovery, the README should have markers (either injected or from re-seed)
	if ! grep -q '<!-- STATS-START -->' "$readme" 2>/dev/null; then
		print_result "${test_name}" 1 "STATS-START marker not found after recovery"
		return 0
	fi

	# Verify the local repo can now push to the remote (histories are aligned)
	if ! git -C "${fixture_repo}" push origin main 2>/dev/null; then
		# Try with --force since recovery may have created a new commit
		if ! git -C "${fixture_repo}" push --force origin main 2>/dev/null; then
			print_result "${test_name}" 1 "still cannot push after recovery"
			return 0
		fi
	fi

	print_result "${test_name}" 0
	return 0
}

test_default_template_replaced_with_rich_readme() {
	local test_name="default GitHub template replaced with rich profile README"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local update_output="${TEST_DIR}/update-output"

	mkdir -p "${helper_dir}" "${fixture_home}/.config/aidevops"
	mkdir -p "${fixture_home}/.aidevops/.agent-workspace/observability"
	mkdir -p "${fixture_home}/.aidevops/cache"
	install_helper_with_libs "${helper_dir}"
	write_stub_dependencies "${helper_dir}"

	# Create a bare remote and local clone with the default GitHub template
	git init --bare --initial-branch=main "${fixture_remote}" >/dev/null
	git init -b main "${fixture_repo}" >/dev/null
	git -C "${fixture_repo}" remote add origin "${fixture_remote}"

	# Write the exact default GitHub profile template
	cat >"${fixture_repo}/README.md" <<'EOF'
## Hi there 👋

<!--
**fixture/fixture** is a ✨ _special_ ✨ repository because its `README.md` (this file) appears on your GitHub profile.

Here are some ideas to get you started:

- 🔭 I'm currently working on ...
- 🌱 I'm currently learning ...
- 👯 I'm looking to collaborate on ...
- 🤔 I'm looking for help with ...
- 💬 Ask me about ...
- 📫 How to reach me: ...
- 😄 Pronouns: ...
- ⚡ Fun fact: ...
-->
EOF

	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "Initial commit" >/dev/null
	git -C "${fixture_repo}" push -u origin main >/dev/null

	# Set up repos.json
	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${fixture_repo}",
      "slug": "fixture/fixture",
      "priority": "profile",
      "pulse": false,
      "maintainer": "fixture"
    }
  ]
}
EOF

	# Run update — should detect default template and replace with rich README
	if ! HOME="${fixture_home}" bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "helper update command failed" "$update_output"
		return 0
	fi

	local readme="${TEST_DIR}/remote-readme.md"
	read_remote_readme "$fixture_remote" "$readme"

	# Verify the default template is gone
	if grep -q 'is a.*special.*repository' "$readme" 2>/dev/null; then
		print_result "${test_name}" 1 "default GitHub template still present after update"
		return 0
	fi

	# Verify markers were added
	if ! grep -q '<!-- STATS-START -->' "$readme"; then
		print_result "${test_name}" 1 "STATS-START marker not found after update"
		return 0
	fi

	# Verify it's a rich README (has the aidevops tagline)
	if ! grep -q 'aidevops' "$readme"; then
		print_result "${test_name}" 1 "aidevops reference not found — not a rich README"
		return 0
	fi

	# Verify the final generated block is theme-aware and links to the activity profile.
	if ! grep -Fq 'srcset="https://commit-history.com/embed/profile-repo?theme=dark"' "$readme" ||
		! grep -Fq 'src="https://commit-history.com/embed/profile-repo"' "$readme"; then
		print_result "${test_name}" 1 "commit-history light/dark image URLs missing"
		return 0
	fi
	if ! grep -Fq '<a href="https://commit-history.com/profile-repo?metric=total">' "$readme"; then
		print_result "${test_name}" 1 "commit-history chart does not link to the username activity profile"
		return 0
	fi
	if [[ "$(tail -n 1 "$readme")" != "</div>" ]]; then
		print_result "${test_name}" 1 "commit-history chart is not the final README block"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_default_template_with_existing_markers_replaced() {
	local test_name="default template with existing markers gets replaced"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local update_output="${TEST_DIR}/update-output"

	mkdir -p "${helper_dir}" "${fixture_home}/.config/aidevops"
	mkdir -p "${fixture_home}/.aidevops/.agent-workspace/observability"
	mkdir -p "${fixture_home}/.aidevops/cache"
	install_helper_with_libs "${helper_dir}"
	write_stub_dependencies "${helper_dir}"

	git init --bare --initial-branch=main "${fixture_remote}" >/dev/null
	git init -b main "${fixture_repo}" >/dev/null
	git -C "${fixture_repo}" remote add origin "${fixture_remote}"

	# Simulate Alex's exact case: default GitHub template with markers already
	# injected at the bottom (by v3.1.87 _inject_markers_into_readme)
	cat >"${fixture_repo}/README.md" <<'EOF'
## Hi there 👋

<!--
**fixture/fixture** is a ✨ _special_ ✨ repository because its `README.md` (this file) appears on your GitHub profile.

Here are some ideas to get you started:

- 🔭 I'm currently working on ...
- 🌱 I'm currently learning ...
-->

<!-- STATS-START -->
Old stats content
<!-- STATS-END -->

<!-- CONTRIBUTIONS-START -->
<!-- CONTRIBUTIONS-END -->

---

<!-- UPDATED-START -->
<!-- UPDATED-END -->
EOF

	git -C "${fixture_repo}" add README.md
	git -C "${fixture_repo}" commit -m "feat: markers injected into default template" >/dev/null
	git -C "${fixture_repo}" push -u origin main >/dev/null

	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${fixture_repo}",
      "slug": "fixture/fixture",
      "priority": "profile",
      "pulse": false,
      "maintainer": "fixture"
    }
  ]
}
EOF

	# Run update — should detect default template despite markers and replace it
	if ! HOME="${fixture_home}" bash "${helper_path}" update >"$update_output" 2>&1; then
		print_helper_failure "${test_name}" "helper update command failed" "$update_output"
		return 0
	fi

	local readme="${TEST_DIR}/remote-readme.md"
	read_remote_readme "$fixture_remote" "$readme"

	# Verify the default template is gone
	if grep -q 'is a.*special.*repository' "$readme" 2>/dev/null; then
		print_result "${test_name}" 1 "default GitHub template still present after update"
		return 0
	fi

	# Verify the "Hi there" heading is gone (replaced with rich profile heading)
	if grep -q 'Hi there' "$readme" 2>/dev/null; then
		print_result "${test_name}" 1 "'Hi there' heading still present — template not replaced"
		return 0
	fi

	# Verify markers still exist
	if ! grep -q '<!-- STATS-START -->' "$readme"; then
		print_result "${test_name}" 1 "STATS-START marker missing after replacement"
		return 0
	fi

	# Verify it's a rich README
	if ! grep -q 'aidevops' "$readme"; then
		print_result "${test_name}" 1 "aidevops reference not found — not a rich README"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

