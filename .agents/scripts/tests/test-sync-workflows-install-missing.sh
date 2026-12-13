#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Safe missing-workflow rollout tests for sync-workflows-helper.sh (GH#28844).

set -uo pipefail

# Keep the mocked provenance readback independent of the host worker runtime.
export AIDEVOPS_SESSION_ORIGIN=interactive
# An inherited runtime lifecycle identity routes worktree creation to the native
# registry, which these Git fixtures do not provide (GH#39344).
unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
export OPENCODE_PID="$$" AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/../sync-workflows-helper.sh"
CHECK_HELPER="$SCRIPT_DIR/../check-workflows-helper.sh"
BLOCK_HELPER="$SCRIPT_DIR/../managed-markdown-block-helper.py"
CALLER_TEMPLATE="$SCRIPT_DIR/../../templates/workflows/linked-issue-check-caller.yml"
POLICY_TEMPLATE="$SCRIPT_DIR/../../templates/issue-first-pr-contributing.md"

PASS=0
FAIL=0

assert_contains() {
	local description="$1"
	local haystack="$2"
	local needle="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		printf 'PASS %s\n' "$description"
		PASS=$((PASS + 1))
	else
		printf 'FAIL %s: missing %s\n' "$description" "$needle" >&2
		printf '       output: %s\n' "$haystack" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_not_contains() {
	local description="$1"
	local haystack="$2"
	local needle="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		printf 'PASS %s\n' "$description"
		PASS=$((PASS + 1))
	else
		printf 'FAIL %s: unexpectedly contained %s\n' "$description" "$needle" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_exit() {
	local description="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$actual" -eq "$expected" ]]; then
		printf 'PASS %s\n' "$description"
		PASS=$((PASS + 1))
	else
		printf 'FAIL %s: expected %s, got %s\n' "$description" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

test_root=$(mktemp -d) || exit 1
# Registry state parents must be canonical; macOS TMPDIR sits behind /var -> /private/var.
test_root=$(cd "$test_root" && pwd -P) || exit 1
trap 'rm -rf "$test_root"' EXIT
export AIDEVOPS_LIFECYCLE_STATE_DIR="$test_root/lifecycle"
mkdir -p "$test_root/.config/aidevops" "$test_root/bin"
for repo_name in admin maintain upstream local archived read inaccessible; do
	mkdir -p "$test_root/repos/$repo_name"
done

cat >"$test_root/.config/aidevops/repos.json" <<EOF
{"initialized_repos":[
  {"path":"$test_root/repos/admin","slug":"fake/admin"},
  {"path":"$test_root/repos/maintain","slug":"fake/maintain"},
  {"path":"$test_root/repos/upstream","slug":"fake/upstream","contributed":true},
  {"path":"$test_root/repos/local","local_only":true},
  {"path":"$test_root/repos/archived","slug":"fake/archived"},
  {"path":"$test_root/repos/read","slug":"fake/read"},
  {"path":"$test_root/repos/inaccessible","slug":"fake/inaccessible"}
]}
EOF

cat >"$test_root/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALL_LOG:?}"
if [[ "${1:-} ${2:-}" == "pr list" ]]; then
	exit 0
fi
if [[ "${1:-} ${2:-}" == "pr create" ]]; then
	printf 'https://github.com/fake/apply/pull/1\n'
	printf 'mock benign PR diagnostic\n' >&2
	exit 0
fi
if [[ "${1:-} ${2:-}" == "api /repos/fake/apply/issues/1" ]]; then
	printf '%s\n' 'origin:interactive'
	exit 0
fi
if [[ "${1:-}" != "api" ]]; then
	exit 0
fi
case "${2:-}" in
repos/fake/apply/pulls/1/files*)
	printf '%s\n' '[{"filename":".github/workflows/loc-badge.yml","status":"added","sha":"0000000000000000000000000000000000000001"}]'
	;;
repos/fake/apply/pulls\?state=open*)
	# The replacement PR must remain discoverable (vanished replacements fail closed).
	if [[ -n "${MOCK_PR_HEAD:-}" ]]; then
		printf '[{"number":1,"html_url":"https://github.com/fake/apply/pull/1","head":{"ref":"%s","repo":{"full_name":"fake/apply"}},"base":{"ref":"main"}}]\n' "$MOCK_PR_HEAD"
	else
		printf '%s\n' '[]'
	fi
	;;
repos/marcusquinn/aidevops/releases/latest | repos/other/project/releases/latest)
	printf '%s\n' 'v3.39.45'
	;;
repos/marcusquinn/aidevops/commits/v3.39.45 | repos/other/project/commits/v3.39.45)
	printf '%s\n' "${RELEASE_SHA:-0123456789abcdef0123456789abcdef01234567}"
	;;
repos/fake/admin)
	printf '%s\n' '{"archived":false,"permissions":{"admin":true,"maintain":false}}'
	;;
repos/fake/maintain)
	printf '%s\n' '{"archived":false,"permissions":{"admin":false,"maintain":true}}'
	;;
repos/fake/archived)
	printf '%s\n' '{"archived":true,"permissions":{"admin":true,"maintain":false}}'
	;;
repos/fake/read)
	printf '%s\n' '{"archived":false,"permissions":{"admin":false,"maintain":false}}'
	;;
repos/fake/apply)
	if [[ "$*" == *"--jq .private | tostring"* ]]; then
		printf '%s\n' 'false'
	else
		printf '%s\n' '{"private":false,"archived":false,"permissions":{"admin":true,"maintain":false}}'
	fi
	;;
*) exit 1 ;;
esac
exit 0
EOF
chmod +x "$test_root/bin/gh"
: >"$test_root/gh.log"

raw_classification=$(HOME="$test_root" bash "$CHECK_HELPER" \
	--workflow linked-issue-check --json 2>&1)
assert_contains "missing workflows are classified" "$raw_classification" '"classification":"NO-WORKFLOW"'

without_install=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
	--workflow linked-issue-check --json 2>/dev/null)
assert_not_contains "missing callers remain opt-in by default" "$without_install" 'fake/admin'

install_output=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
	--workflow linked-issue-check --install-missing --issue 28844 --json 2>&1)
assert_contains "ADMIN repository is planned" "$install_output" '"slug":"fake/admin"'
assert_contains "MAINTAIN repository is planned" "$install_output" '"slug":"fake/maintain"'
assert_contains "workflow and CONTRIBUTING are one rollout" "$install_output" '.github/workflows/linked-issue-check.yml + CONTRIBUTING.md'
assert_contains "contributed upstream is skipped" "$install_output" 'eligibility: external-upstream'
assert_contains "local-only repository is skipped" "$install_output" 'eligibility: local-only'
assert_contains "archived repository is skipped" "$install_output" 'eligibility: archived'
assert_contains "read-only repository is skipped" "$install_output" 'eligibility: insufficient-permission'
assert_contains "inaccessible repository is skipped" "$install_output" 'eligibility: inaccessible'

gh_calls=$(<"$test_root/gh.log")
assert_not_contains "local-only entries avoid GitHub API calls" "$gh_calls" 'repos/local'
assert_not_contains "contributed upstreams avoid GitHub API calls" "$gh_calls" 'repos/fake/upstream'

missing_filter=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" --install-missing 2>&1)
missing_filter_rc=$?
assert_exit "install-missing requires workflow filter" 2 "$missing_filter_rc"
assert_contains "install-missing filter error is explicit" "$missing_filter" \
	'--install-missing requires an explicit --workflow filter'

bad_issue=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" --issue not-a-number 2>&1)
bad_issue_rc=$?
assert_exit "rollout issue must be numeric" 2 "$bad_issue_rc"
assert_contains "numeric issue error is explicit" "$bad_issue" \
	'--issue requires a numeric issue number'

mkdir -p "$test_root/repos/admin/.github/workflows"
cp "$CALLER_TEMPLATE" "$test_root/repos/admin/.github/workflows/linked-issue-check.yml"
python3 "$BLOCK_HELPER" apply \
	--file "$test_root/repos/admin/CONTRIBUTING.md" \
	--template "$POLICY_TEMPLATE" >/dev/null
current_output=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
	--repo fake/admin --workflow linked-issue-check --json 2>/dev/null)
assert_not_contains "current caller and policy are idempotent" "$current_output" 'fake/admin'

cat >"$test_root/repos/admin/CONTRIBUTING.md" <<'EOF'
# Contributing

<!-- aidevops:issue-first-pr:start -->
## Stale policy

Stale text.
<!-- aidevops:issue-first-pr:end -->
EOF
policy_drift=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
	--repo fake/admin --workflow linked-issue-check --json 2>/dev/null)
assert_contains "policy drift is actionable with a current caller" "$policy_drift" '"slug":"fake/admin"'
assert_contains "policy-only drift includes CONTRIBUTING target" "$policy_drift" 'CONTRIBUTING.md'

real_git="${AIDEVOPS_TEST_GIT_BIN:-$(command -p -v git)}"
apply_repo="$test_root/repos/apply"
apply_bare="$test_root/apply.git"
mkdir -p "$apply_repo"
"$real_git" init --bare -q "$apply_bare"
"$real_git" -C "$apply_repo" init -q
"$real_git" -C "$apply_repo" config user.email test@example.com
"$real_git" -C "$apply_repo" config user.name Test
"$real_git" -C "$apply_repo" config commit.gpgsign false
"$real_git" -C "$apply_repo" checkout -q -b main
cat >"$apply_repo/CONTRIBUTING.md" <<'EOF'
# Contributing

Preserve this repository-specific guidance.
EOF
"$real_git" -C "$apply_repo" add CONTRIBUTING.md
"$real_git" -C "$apply_repo" commit -q -m initial
apply_github_url="https://github.com/fake/apply.git"
"$real_git" -C "$apply_repo" config "url.${apply_bare}.insteadOf" "$apply_github_url"
"$real_git" -C "$apply_repo" remote add github "$apply_github_url"
"$real_git" -C "$apply_repo" push -q -u github main
"$real_git" --git-dir="$apply_bare" symbolic-ref HEAD refs/heads/main
"$real_git" -C "$apply_repo" remote set-head github main
cat >"$test_root/.config/aidevops/repos.json" <<EOF
{"initialized_repos":[{"path":"$apply_repo","slug":"fake/apply"}]}
EOF
: >"$test_root/gh.log"
mkdir -p "$test_root/guard-bin"
cat >"$test_root/guard-bin/git" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
real_git="${AIDEVOPS_TEST_GIT_BIN:?}"
canonical_repo="${CANONICAL_GIT_REPO:?}"
guard_log="${CANONICAL_GIT_GUARD_LOG:?}"
args=("$@")
git_cwd="$PWD"
command_index=0
if [[ "${args[0]:-}" == "-C" ]]; then
	git_cwd="${args[1]:-}"
	command_index=2
fi
if [[ "${args[$command_index]:-}" == "fetch" ]]; then
	if [[ "$git_cwd" == "$canonical_repo" ]]; then
		printf 'blocked-canonical-fetch\n' >>"$guard_log"
		exit 97
	fi
	printf 'linked-fetch %s\n' "${args[*]}" >>"$guard_log"
fi
exec "$real_git" "$@"
EOF
chmod +x "$test_root/guard-bin/git"
: >"$test_root/canonical-git-guard.log"
safe_path="$test_root/guard-bin:$test_root/bin:$PATH"
apply_output=$(HOME="$test_root" PATH="$safe_path" \
	GH_CALL_LOG="$test_root/gh.log" AIDEVOPS_TEMP_DIR="$test_root/agent-tmp" \
	AIDEVOPS_WORKTREE_BASE_DIR="$test_root/worktrees" \
	AIDEVOPS_TEST_GIT_BIN="$real_git" CANONICAL_GIT_REPO="$apply_repo" \
	CANONICAL_GIT_GUARD_LOG="$test_root/canonical-git-guard.log" bash "$HELPER" \
	--apply --repo fake/apply --workflow linked-issue-check --install-missing \
	--issue 28844 --branch chore/test-issue-first 2>&1)
apply_rc=$?
assert_exit "apply-mode missing install succeeds" 0 "$apply_rc"
assert_contains "apply-mode reports repository PR" "$apply_output" \
	'PR: https://github.com/fake/apply/pull/1'
assert_contains "apply-mode retains benign PR diagnostics" "$apply_output" \
	'mock benign PR diagnostic'
assert_not_contains "apply-mode keeps diagnostics out of PR detail" "$apply_output" \
	$'PR: https://github.com/fake/apply/pull/1\nmock benign PR diagnostic'

applied_workflow=$("$real_git" --git-dir="$apply_bare" show \
	'chore/test-issue-first:.github/workflows/linked-issue-check.yml')
applied_contributing=$("$real_git" --git-dir="$apply_bare" show \
	'chore/test-issue-first:CONTRIBUTING.md')
assert_contains "apply-mode installs SHA-pinned linked-issue caller (GH#39085)" "$applied_workflow" \
	'linked-issue-check-reusable.yml@0123456789abcdef0123456789abcdef01234567 # v3.39.45'
assert_contains "apply-mode preserves repository guidance" "$applied_contributing" \
	'Preserve this repository-specific guidance.'
assert_contains "apply-mode installs managed policy block" "$applied_contributing" \
	'<!-- aidevops:issue-first-pr:start -->'

guard_calls=$(<"$test_root/canonical-git-guard.log")
assert_contains "apply refreshes from linked-worktree context" "$guard_calls" 'linked-fetch'
assert_contains "apply resolves renamed GitHub remote" "$guard_calls" ' github '
assert_not_contains "apply avoids canonical fetch" "$guard_calls" 'blocked-canonical-fetch'

apply_gh_calls=$(<"$test_root/gh.log")
assert_contains "PR creation uses body-file discipline" "$apply_gh_calls" '--body-file'
assert_not_contains "PR creation does not use inline body" "$apply_gh_calls" '--body '

second_apply=$(HOME="$test_root" PATH="$safe_path" \
	GH_CALL_LOG="$test_root/gh.log" AIDEVOPS_TEMP_DIR="$test_root/agent-tmp" \
	AIDEVOPS_WORKTREE_BASE_DIR="$test_root/worktrees" \
	AIDEVOPS_TEST_GIT_BIN="$real_git" CANONICAL_GIT_REPO="$apply_repo" \
	CANONICAL_GIT_GUARD_LOG="$test_root/canonical-git-guard.log" bash "$HELPER" \
	--apply --repo fake/apply --workflow linked-issue-check --install-missing \
	--issue 28844 --branch chore/test-issue-first 2>&1)
second_rc=$?
assert_exit "second apply succeeds" 0 "$second_rc"
assert_contains "second apply is an explicit no-op" "$second_apply" \
	'refreshed checkout is CURRENT/CALLER; no changes'
pr_create_count=$(grep -cF 'pr create' "$test_root/gh.log" || true)
if [[ "$pr_create_count" -eq 1 ]]; then
	printf 'PASS idempotent apply opens exactly one PR\n'
	PASS=$((PASS + 1))
else
	printf 'FAIL idempotent apply opened %s PRs\n' "$pr_create_count" >&2
	FAIL=$((FAIL + 1))
fi

# Each install starts from the unchanged remote default branch, using the real
# worktree/commit/push path and only mocking GitHub metadata (GH#35068).
for ref_case in release cli registry global; do
	ref_args=()
	expected_ref='0123456789abcdef0123456789abcdef01234567 # v3.39.45'
	case "$ref_case" in
	cli) ref_args=(--ref @main); expected_ref=main ;;
	registry)
		jq '.initialized_repos[0].workflow_reusable_ref = "@custom/ref"' \
			"$test_root/.config/aidevops/repos.json" >"$test_root/registry.json"
		cp "$test_root/registry.json" "$test_root/.config/aidevops/repos.json"
		expected_ref=custom/ref
		;;
	global)
		jq 'del(.initialized_repos[0].workflow_reusable_ref) | .workflow_reusable_ref = "main"' \
			"$test_root/.config/aidevops/repos.json" >"$test_root/registry.json"
		cp "$test_root/registry.json" "$test_root/.config/aidevops/repos.json"
		expected_ref=main
		;;
	esac
	metrics_output=$(MOCK_PR_HEAD="chore/metrics-$ref_case" HOME="$test_root" PATH="$safe_path" \
		GH_CALL_LOG="$test_root/gh.log" AIDEVOPS_TEMP_DIR="$test_root/agent-tmp" \
		AIDEVOPS_WORKTREE_BASE_DIR="$test_root/worktrees" \
		AIDEVOPS_TEST_GIT_BIN="$real_git" CANONICAL_GIT_REPO="$apply_repo" \
		CANONICAL_GIT_GUARD_LOG="$test_root/canonical-git-guard.log" bash "$HELPER" \
		--apply --repo fake/apply --workflow loc-badge --install-missing \
		--branch "chore/metrics-$ref_case" ${ref_args[@]+"${ref_args[@]}"} 2>&1)
	metrics_rc=$?
	assert_exit "metrics $ref_case install succeeds" 0 "$metrics_rc"
	metrics_caller=$("$real_git" --git-dir="$apply_bare" show \
		"chore/metrics-$ref_case:.github/workflows/loc-badge.yml")
	assert_contains "metrics $ref_case uses expected ref" "$metrics_caller" \
		"loc-badge-reusable.yml@$expected_ref"
	assert_contains "metrics $ref_case helper matches ref" "$metrics_caller" \
		"aidevops_ref: $expected_ref"
done

jq 'del(.workflow_reusable_ref)' "$test_root/.config/aidevops/repos.json" >"$test_root/registry.json"
cp "$test_root/registry.json" "$test_root/.config/aidevops/repos.json"
bad_release=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" RELEASE_SHA=invalid bash "$HELPER" \
	--repo fake/apply --workflow loc-badge --install-missing 2>&1)
assert_exit "invalid release SHA fails instead of falling back to main" 1 "$?"
assert_contains "release lookup failure is explicit" "$bad_release" 'cannot resolve target release SHA'

# Exercise legacy migration through the same real apply/PR path as installs.
mkdir -p "$apply_repo/.github/workflows"
cp "$SCRIPT_DIR/../../templates/workflows/loc-badge-caller.yml" \
	"$apply_repo/.github/workflows/loc-badge.yml"
"$real_git" -C "$apply_repo" add .github/workflows/loc-badge.yml
"$real_git" -C "$apply_repo" commit -q -m 'legacy floating metrics caller'
"$real_git" -C "$apply_repo" push -q github main

# GH#36421: a clone behind its upstream reports NO-WORKFLOW locally while the
# upstream already carries the floating caller; --pin-floating must select it.
"$real_git" -C "$apply_repo" reset -q --hard HEAD~1
stale_preview=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
	GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
	--repo fake/apply --workflow loc-badge --pin-floating --json 2>&1)
assert_exit "stale NO-WORKFLOW pin-floating preview succeeds" 0 "$?"
assert_contains "stale NO-WORKFLOW with upstream floating caller is actionable" \
	"$stale_preview" '"outcome":"PLANNED"'
"$real_git" -C "$apply_repo" reset -q --hard github/main

for pin_case in floating tag sha helper-tag helper-sha helper-missing unrelated-main unrelated-tag wrong-repo configured-repo registry global optout mirror; do
	case "$pin_case" in
	floating) pin=main ;;
	tag | unrelated-main) pin=v3.38.35 ;;
	sha) pin=1111111111111111111111111111111111111111 ;;
	*) pin=main ;;
	esac
	sed "s/@main/@$pin/; s/aidevops_ref: main/aidevops_ref: $pin/" \
		"$SCRIPT_DIR/../../templates/workflows/loc-badge-caller.yml" \
		>"$apply_repo/.github/workflows/loc-badge.yml"
	case "$pin_case" in
	unrelated-main | unrelated-tag)
		other_pin=main
		[[ "$pin_case" == unrelated-tag ]] && other_pin=v1.0.0
		sed '/^jobs:$/a\
  unrelated:\
    uses: other/project/.github/workflows/check.yml@'"$other_pin" \
			"$apply_repo/.github/workflows/loc-badge.yml" >"$test_root/caller.yml"
		cp "$test_root/caller.yml" "$apply_repo/.github/workflows/loc-badge.yml"
		;;
	helper-tag | helper-sha | helper-missing)
		helper_pin=v3.38.35
		[[ "$pin_case" == helper-sha ]] && helper_pin=1111111111111111111111111111111111111111
		sed "s/aidevops_ref: main/aidevops_ref: $helper_pin/" \
			"$apply_repo/.github/workflows/loc-badge.yml" >"$test_root/caller.yml"
		if [[ "$pin_case" == helper-missing ]]; then
			sed '/aidevops_ref:/d' "$test_root/caller.yml" >"$apply_repo/.github/workflows/loc-badge.yml"
		else
			cp "$test_root/caller.yml" "$apply_repo/.github/workflows/loc-badge.yml"
		fi
		;;
	wrong-repo | configured-repo)
		sed 's|marcusquinn/aidevops|other/project|g' \
			"$apply_repo/.github/workflows/loc-badge.yml" >"$test_root/caller.yml"
		cp "$test_root/caller.yml" "$apply_repo/.github/workflows/loc-badge.yml"
		;;
	esac
	jq --arg mode "$pin_case" '
		del(.workflow_reusable_ref, .initialized_repos[0].workflow_reusable_ref,
		    .initialized_repos[0].workflow_reusable_repo,
		    .initialized_repos[0].badges, .initialized_repos[0].mirror_upstream)
		| if $mode == "registry" then .initialized_repos[0].workflow_reusable_ref = "main"
		  elif $mode == "global" then .workflow_reusable_ref = "main"
		  elif $mode == "optout" then .initialized_repos[0].badges = false
		  elif $mode == "mirror" then .initialized_repos[0].mirror_upstream = "fake/source"
		  elif $mode == "configured-repo" then .initialized_repos[0].workflow_reusable_repo = "other/project"
		  else . end
	' "$test_root/.config/aidevops/repos.json" >"$test_root/registry.json"
	cp "$test_root/registry.json" "$test_root/.config/aidevops/repos.json"
	preview=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
		GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" \
		--repo fake/apply --workflow loc-badge --pin-floating --json 2>&1)
	preview_rc=$?
	if [[ "$pin_case" == configured-repo ]]; then
		# Eligible overrides still reach the existing mirror compatibility gate.
		assert_exit "configured floating caller reaches mirror validation" 1 "$preview_rc"
		assert_contains "configured repo is selected rather than silently skipped" "$preview" \
			'configured mirror must be registered and updated'
		continue
	fi
	assert_exit "floating migration $pin_case preview succeeds" 0 "$preview_rc"
	if [[ "$pin_case" == floating || "$pin_case" == unrelated-tag ]]; then
		assert_contains "floating caller is actionable" "$preview" '"outcome":"PLANNED"'
		assert_contains "floating caller targets release SHA and tag" "$preview" \
			'@0123456789abcdef0123456789abcdef01234567 # v3.39.45'
	else
		assert_not_contains "$pin_case caller is not actionable" "$preview" '"outcome":"PLANNED"'
	fi
done

jq 'del(.initialized_repos[0].mirror_upstream)' \
	"$test_root/.config/aidevops/repos.json" >"$test_root/registry.json"
cp "$test_root/registry.json" "$test_root/.config/aidevops/repos.json"
# Restore the clean local checkout; remote main still has the legacy caller.
cp "$SCRIPT_DIR/../../templates/workflows/loc-badge-caller.yml" \
	"$apply_repo/.github/workflows/loc-badge.yml"
migration_output=$(MOCK_PR_HEAD=chore/pin-floating HOME="$test_root" PATH="$safe_path" \
	GH_CALL_LOG="$test_root/gh.log" AIDEVOPS_TEMP_DIR="$test_root/agent-tmp" \
	AIDEVOPS_WORKTREE_BASE_DIR="$test_root/worktrees" \
	AIDEVOPS_TEST_GIT_BIN="$real_git" CANONICAL_GIT_REPO="$apply_repo" \
	CANONICAL_GIT_GUARD_LOG="$test_root/canonical-git-guard.log" bash "$HELPER" \
	--apply --repo fake/apply --workflow loc-badge --pin-floating \
	--branch chore/pin-floating 2>&1)
assert_exit "floating caller apply succeeds" 0 "$?"
migrated_caller=$("$real_git" --git-dir="$apply_bare" show \
	'chore/pin-floating:.github/workflows/loc-badge.yml')
assert_contains "migration pins executable workflow" "$migrated_caller" \
	'loc-badge-reusable.yml@0123456789abcdef0123456789abcdef01234567 # v3.39.45'
assert_contains "migration pins matching helper provenance" "$migrated_caller" \
	'aidevops_ref: 0123456789abcdef0123456789abcdef01234567 # v3.39.45'

# Check release annotations independently of the apply-mode worktree machinery.
sed 's/@main/@0123456789abcdef0123456789abcdef01234567 # v3.39.45/; s/aidevops_ref: main/aidevops_ref: 0123456789abcdef0123456789abcdef01234567 # v3.39.45/' \
	"$SCRIPT_DIR/../../templates/workflows/loc-badge-caller.yml" \
	>"$apply_repo/.github/workflows/loc-badge.yml"
classified=$(HOME="$test_root" bash "$CHECK_HELPER" \
	--repo fake/apply --workflow loc-badge --json)
assert_contains "release annotation does not cause caller drift" "$classified" \
	'"classification":"CURRENT/CALLER"'
for preview_mode in ordinary force-release; do
	preview_args=(--repo fake/apply --workflow loc-badge --json)
	if [[ "$preview_mode" == force-release ]]; then
		preview_args+=(--force-ref --ref '0123456789abcdef0123456789abcdef01234567 # v3.39.45')
	fi
	preview=$(HOME="$test_root" PATH="$test_root/bin:$PATH" \
		GH_CALL_LOG="$test_root/gh.log" bash "$HELPER" "${preview_args[@]}" 2>&1)
	assert_exit "$preview_mode repeated preview succeeds" 0 "$?"
	assert_not_contains "$preview_mode repeated preview has no work" "$preview" '"outcome":"PLANNED"'
done

# Restore stale floating discovery for the refreshed-branch guard below.
cp "$SCRIPT_DIR/../../templates/workflows/loc-badge-caller.yml" \
	"$apply_repo/.github/workflows/loc-badge.yml"
# A newer pin on the refreshed branch must win over stale discovery of @main.
"$real_git" --git-dir="$apply_bare" fetch -q "$apply_bare" \
	'refs/heads/chore/pin-floating:refs/heads/main'
stale_output=$(HOME="$test_root" PATH="$safe_path" \
	GH_CALL_LOG="$test_root/gh.log" AIDEVOPS_TEMP_DIR="$test_root/agent-tmp" \
	AIDEVOPS_WORKTREE_BASE_DIR="$test_root/worktrees" \
	AIDEVOPS_TEST_GIT_BIN="$real_git" CANONICAL_GIT_REPO="$apply_repo" \
	CANONICAL_GIT_GUARD_LOG="$test_root/canonical-git-guard.log" bash "$HELPER" \
	--apply --repo fake/apply --workflow loc-badge --pin-floating \
	--branch chore/stale-floating 2>&1)
assert_exit "stale floating discovery succeeds safely" 0 "$?"
assert_contains "refreshed SHA pin prevents writes" "$stale_output" \
	'refreshed caller is not floating; no changes'

if [[ "$FAIL" -eq 0 ]]; then
	printf 'All %d tests passed\n' "$PASS"
	exit 0
fi
printf '%d of %d tests failed\n' "$FAIL" "$((PASS + FAIL))" >&2
exit 1
