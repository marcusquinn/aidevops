#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail

scripts_dir="$(cd "$(dirname "$0")/.." && pwd)"
helper="${scripts_dir}/interactive-start-helper.sh"
full_loop_helper="${scripts_dir}/full-loop-helper.sh"
command_workflow="${scripts_dir}/commands/full-loop.md"
canonical_workflow="${scripts_dir}/../workflows/full-loop.md"
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
stub_dir="${test_root}/bin"
call_log="${test_root}/calls"
canonical_root="${test_root}/canonical"
linked_worktree="${test_root}/linked"
unregistered_path="${test_root}/unregistered"
mkdir -p "$stub_dir" "$unregistered_path"
: >"$call_log"
export CALL_LOG="$call_log"
export CANONICAL_ROOT="$canonical_root"
export LINKED_WORKTREE="$linked_worktree"
export UNREGISTERED_PATH="$unregistered_path"

fail() {
	local message="$1"
	printf 'FAIL %s\n' "$message" >&2
	exit 1
	return 1
}

assert_log_line() {
	local expected="$1"
	grep -Fxq "$expected" "$call_log" || fail "missing call log line: $expected"
	return 0
}

for workflow_path in "$command_workflow" "$canonical_workflow"; do
	grep -Fq "interactive-start-helper.sh \\" "$workflow_path" ||
		fail "issue-started workflow does not route through interactive-start-helper: $workflow_path"
	grep -Fq "keeps worker-ready issues eligible for \`auto-dispatch\`" "$workflow_path" ||
		fail "issue-started workflow does not preserve automatic continuation: $workflow_path"
	if grep -Fq "preserves \`no-auto-dispatch\`" "$workflow_path"; then
		fail "issue-started workflow still recommends a durable hold: $workflow_path"
	fi
done

git init -q -b main "$canonical_root" || fail "could not initialize canonical fixture"
git -C "$canonical_root" remote add origin https://github.com/owner/repo.git ||
	fail "could not add fixture origin"
git -C "$canonical_root" worktree add -q --orphan -b feature/interactive-start-test "$linked_worktree" ||
	fail "could not create linked-worktree fixture"
canonical_root=$(cd "$canonical_root" && pwd -P) || fail "could not resolve canonical fixture"
linked_worktree=$(cd "$linked_worktree" && pwd -P) || fail "could not resolve linked fixture"
unregistered_path=$(cd "$unregistered_path" && pwd -P) || fail "could not resolve unregistered fixture"
export CANONICAL_ROOT="$canonical_root"
export LINKED_WORKTREE="$linked_worktree"
export UNREGISTERED_PATH="$unregistered_path"

headless_out=$(AIDEVOPS_INTERACTIVE_ISSUE_IMPLEMENTATION=1 \
	"$full_loop_helper" start "GH#42 local fix" --headless 2>&1)
headless_rc=$?
if [[ $headless_rc -eq 0 ]] || [[ "$headless_out" != *"cannot enter headless/remote worker routing"* ]]; then
	fail "interactive issue marker entered headless routing"
fi

cat >"${stub_dir}/interactive-session-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf 'claim cwd=%s marker=%s args=%s\n' "$(pwd -P)" "${AIDEVOPS_INTERACTIVE_ISSUE_IMPLEMENTATION:-0}" "$*" >>"$CALL_LOG"
if [[ "${STUB_CLAIM_FAILS:-0}" == "1" && "$1" == "claim" ]]; then
	exit 1
fi
if [[ "${STUB_CLAIM_DEFERRED:-0}" == "1" ]]; then
	exit 75
fi
if [[ "${STUB_CLAIM_DEFERRED:-0}" == "initial" && "$*" == *--defer-comment* ]]; then
	exit 75
fi
if [[ "${STUB_CLAIM_DEFERRED:-0}" == "refresh" && "$*" == *--worktree* ]]; then
	exit 75
fi
exit 0
STUB

cat >"${stub_dir}/pre-edit-check.sh" <<'STUB'
#!/usr/bin/env bash
printf 'pre-edit cwd=%s args=%s\n' "$(pwd -P)" "$*" >>"$CALL_LOG"
case "${PRE_EDIT_MODE:-valid}" in
valid)
	printf 'LOOP_DECISION=worktree_created\nWORKTREE_PATH=%s\n' "$LINKED_WORKTREE"
	;;
linked-current)
	printf 'OK - already linked\n'
	;;
missing)
	printf 'LOOP_DECISION=worktree_created\n'
	;;
malformed)
	printf 'LOOP_DECISION=worktree_created\nWORKTREE_PATH=relative/path\n'
	;;
unsafe-canonical)
	printf 'LOOP_DECISION=worktree_created\nWORKTREE_PATH=%s\n' "$CANONICAL_ROOT"
	;;
unregistered)
	printf 'LOOP_DECISION=worktree_created\nWORKTREE_PATH=%s\n' "$UNREGISTERED_PATH"
	;;
duplicate)
	printf 'LOOP_DECISION=worktree_created\nWORKTREE_PATH=%s\nWORKTREE_PATH=%s\n' "$LINKED_WORKTREE" "$LINKED_WORKTREE"
	;;
failure)
	printf 'LOOP_DECISION=worktree\n'
	exit 2
	;;
esac
exit 0
STUB

cat >"${stub_dir}/full-loop-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf 'full-loop cwd=%s marker=%s args=%s\n' "$(pwd -P)" "${AIDEVOPS_INTERACTIVE_ISSUE_IMPLEMENTATION:-0}" "$*" >>"$CALL_LOG"
exit 0
STUB
chmod +x "${stub_dir}/interactive-session-helper.sh" "${stub_dir}/pre-edit-check.sh" "${stub_dir}/full-loop-helper.sh"

assert_help_only() {
	local description="$1"
	shift
	local help_output=""
	local help_rc=0
	local usage_count=0
	: >"$call_log"
	help_output=$(PATH="${stub_dir}:$PATH" "$helper" "$@" 2>&1) || help_rc=$?
	[[ "$help_rc" -eq 0 ]] || fail "${description} returned ${help_rc}"
	usage_count=$(printf '%s\n' "$help_output" | grep -c '^Usage:')
	[[ "$usage_count" -eq 1 ]] || fail "${description} printed usage ${usage_count} times"
	[[ ! -s "$call_log" ]] || fail "${description} invoked a lifecycle helper"
	return 0
}

assert_help_only "long help" --help
assert_help_only "short help" -h
assert_help_only "help after options" --issue 42 --repo owner/repo --help --task "ignored task"

(
	cd "$canonical_root" || exit 1
	PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" \
		"$helper" --issue 42 --repo owner/repo --task "local fix" </dev/null
) || fail "canonical-rooted issue start failed"

assert_log_line "claim cwd=${canonical_root} marker=1 args=claim 42 owner/repo --implementing --defer-comment"
assert_log_line "pre-edit cwd=${canonical_root} args=--loop-mode --issue 42 --task local fix"
assert_log_line "claim cwd=${canonical_root} marker=1 args=claim 42 owner/repo --implementing --worktree ${linked_worktree}"
assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#42 local fix"

: >"$call_log"
(
	cd "$linked_worktree" || exit 1
	PRE_EDIT_MODE=linked-current PATH="${stub_dir}:$PATH" \
		"$helper" --issue 43 --repo owner/repo --task "queued fix" --auto-dispatch --background
) || fail "linked issue start failed"
assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 43 owner/repo --implementing --defer-comment"
assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 43 owner/repo --implementing --worktree ${linked_worktree}"
assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#43 queued fix --background"

# Transient claim failures must be visible but must not prevent local startup;
# after an initial deferral the worktree claim is still attempted a second time.
for deferred_phase in initial refresh 1; do
	: >"$call_log"
	deferred_output=$(
		cd "$linked_worktree" || exit 1
		STUB_CLAIM_DEFERRED="$deferred_phase" PRE_EDIT_MODE=linked-current PATH="${stub_dir}:$PATH" \
			"$helper" --issue 47 --repo owner/repo --task "offline fix" 2>&1
	) || fail "deferred $deferred_phase claim blocked offline startup"
	[[ "$deferred_output" == *"claim NOT applied for #47 in owner/repo"* ]] ||
		fail "deferred $deferred_phase claim was not surfaced"
	assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 47 owner/repo --implementing --defer-comment"
	assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 47 owner/repo --implementing --worktree ${linked_worktree}"
	assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#47 offline fix"
done

: >"$call_log"
(
	cd "$linked_worktree" || exit 1
	PRE_EDIT_MODE=linked-current PATH="${stub_dir}:$PATH" \
		"$helper" --issue 46 --repo owner/repo --task "replace abandoned work" \
		--replace-pr 77 --replacement-reason "The existing implementation cannot satisfy the current API contract." </dev/null
) || fail "explicit replacement issue start failed"
assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 46 owner/repo --implementing --defer-comment --replace-pr 77 --replacement-reason The existing implementation cannot satisfy the current API contract."
assert_log_line "claim cwd=${linked_worktree} marker=1 args=claim 46 owner/repo --implementing --worktree ${linked_worktree} --replace-pr 77 --replacement-reason The existing implementation cannot satisfy the current API contract."

# Cross-repo start: cwd is a checkout of another slug; --repo is registered in
# REPOS_JSON, so pre-edit must run in the registered target checkout.
other_repo="${test_root}/other"
git init -q -b main "$other_repo" || fail "could not initialize other fixture"
git -C "$other_repo" remote add origin git@github.com:other/repo.git || fail "could not add other origin"
other_repo=$(cd "$other_repo" && pwd -P) || fail "could not resolve other fixture"
repos_fixture="${test_root}/repos.json"
printf '{"initialized_repos":[{"slug":"owner/repo","path":"%s"}]}\n' "$canonical_root" >"$repos_fixture"
: >"$call_log"
(
	cd "$other_repo" || exit 1
	AIDEVOPS_GIT_WORKSPACE_ROOT="$test_root" \
		REPOS_JSON="$repos_fixture" PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" \
		"$helper" --issue 50 --repo owner/repo --task "cross repo" </dev/null
) || fail "cross-repo issue start failed"
assert_log_line "pre-edit cwd=${canonical_root} args=--loop-mode --issue 50 --task cross repo"
assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#50 cross repo"

# GH#40979: a sibling linked worktree for another issue is never reused; pre-edit
# runs from the main worktree. The same issue's own worktree still resumes.
# Covers both issue-bearing branch forms: gh<N> and gh-<N>.
for sibling_spec in 99:bugfix/gh99-other-issue 98:feature/gh-98-hyphen-form; do
	sibling_issue="${sibling_spec%%:*}"
	sibling_worktree="${test_root}/sibling-${sibling_issue}"
	git -C "$canonical_root" worktree add -q --orphan -b "${sibling_spec#*:}" "$sibling_worktree" ||
		fail "could not create sibling-worktree fixture ${sibling_spec}"
	sibling_worktree=$(cd "$sibling_worktree" && pwd -P) || fail "could not resolve sibling fixture ${sibling_spec}"
	: >"$call_log"
	sibling_output=$(
		cd "$sibling_worktree" || exit 1
		PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" \
			"$helper" --issue 52 --repo owner/repo --task "sibling start" </dev/null 2>&1
	) || fail "sibling-worktree issue start failed for ${sibling_spec}"
	[[ "$sibling_output" == *"current linked worktree belongs to #${sibling_issue}"* ]] ||
		fail "sibling-worktree redirect was not reported for ${sibling_spec}"
	assert_log_line "pre-edit cwd=${canonical_root} args=--loop-mode --issue 52 --task sibling start"
	assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#52 sibling start"
	: >"$call_log"
	(
		cd "$sibling_worktree" || exit 1
		PRE_EDIT_MODE=linked-current PATH="${stub_dir}:$PATH" \
			"$helper" --issue "$sibling_issue" --repo owner/repo --task "resume own" </dev/null
	) || fail "same-issue worktree resume failed for ${sibling_spec}"
	assert_log_line "pre-edit cwd=${sibling_worktree} args=--loop-mode --issue ${sibling_issue} --task resume own"
	assert_log_line "full-loop cwd=${sibling_worktree} marker=1 args=start GH#${sibling_issue} resume own"
done

# Unregistered target with a non-matching cwd origin: fail before any claim.
printf '{"initialized_repos":[]}\n' >"$repos_fixture"
: >"$call_log"
if (
	cd "$other_repo" || exit 1
	REPOS_JSON="$repos_fixture" PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" \
		"$helper" --issue 51 --repo owner/repo --task "unresolved repo" </dev/null >/dev/null 2>&1
); then
	fail "unresolvable cross-repo target reached success"
fi
[[ ! -s "$call_log" ]] || fail "unresolvable cross-repo target invoked a lifecycle helper"

: >"$call_log"
if (
	cd "$canonical_root" || exit 1
	STUB_CLAIM_FAILS=1 PATH="${stub_dir}:$PATH" \
		"$helper" --issue 31317 --repo owner/repo --task "failed claim" </dev/null >/dev/null 2>&1
); then
	fail "failed initial claim reached success"
fi
if grep -q '^pre-edit \|^full-loop ' "$call_log"; then
	fail "failed initial claim reached pre-edit or full-loop startup"
fi

for invalid_mode in missing malformed unsafe-canonical unregistered duplicate failure; do
	: >"$call_log"
	if (
		cd "$canonical_root" || exit 1
		PRE_EDIT_MODE="$invalid_mode" PATH="${stub_dir}:$PATH" \
			"$helper" --issue 44 --repo owner/repo --task "invalid worktree" </dev/null >/dev/null 2>&1
	); then
		fail "invalid pre-edit mode ${invalid_mode} reached success"
	fi
	if grep -q '^full-loop ' "$call_log"; then
		fail "invalid pre-edit mode ${invalid_mode} reached full-loop"
	fi
done

# Reuse the existing isolated helper directory to test the source-preflight
# branch without executing a real broker, contacting GitHub or invoking sudo.
cp "$helper" "${stub_dir}/interactive-start-helper.sh" || fail "could not copy fixture helper"
export SOURCE_POLICY_HELPER="${scripts_dir}/canonical-write-policy-helper.py"
cat >"${stub_dir}/canonical-write-policy-helper.py" <<'STUB'
import os, runpy, sys
sys.path.insert(0, os.path.dirname(os.environ["SOURCE_POLICY_HELPER"]))
runpy.run_path(os.environ["SOURCE_POLICY_HELPER"], run_name="__main__")
STUB
cat >"${stub_dir}/source-access-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf 'proposal args=%s\n' "$*" >>"$CALL_LOG"
printf '%064d\n' 0
STUB
chmod +x "${stub_dir}/source-access-helper.sh"
# The copied helper sources the worktree registry for its owner check. This
# stub reports the live helper shell as owner; STUB_OWNER_SESSION sets the
# owning session so the foreign-owner refusal can be exercised.
cat >"${stub_dir}/shared-worktree-registry.sh" <<'STUB'
check_worktree_owner_snapshot() {
	printf '%s|%s|batch|task|2026-01-01T00:00:00Z|1\n' "$$" "${STUB_OWNER_SESSION:-ses_fixture_123456}"
	return 0
}
_resolve_worktree_owner_pid() {
	printf '%s\n' "$$"
	return 0
}
STUB
: >"$call_log"
proposal_output=$(
	cd "$canonical_root" || exit 1
	PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" \
		AIDEVOPS_OPENCODE_SESSION_ID=ses_fixture_123456 OPENCODE_SESSION_ID=ses_fixture_123456 \
		AIDEVOPS_SOURCE_CONTEXT_SOCKET=/fixture/socket \
		"${stub_dir}/interactive-start-helper.sh" --issue 45 --repo owner/repo --task "prepare source" \
		--source-path src/example.sh --source-path tests/test-example.sh </dev/null
) || fail "source preflight failed"
[[ "$proposal_output" == *"SOURCE_PROPOSAL_READY="* && "$proposal_output" == *"--source-proposal"* ]] ||
	fail "source preflight omitted stable proposal/ceremony command"
assert_log_line "proposal args=propose --session ses_fixture_123456 --repo owner/repo --issue 45 --reason secret-bearing basename --context-socket /fixture/socket --path ${linked_worktree}/src/example.sh --path ${linked_worktree}/tests/test-example.sh"
if grep -q '^claim \|^full-loop ' "$call_log"; then
	fail "powerless source preflight claimed or started implementation"
fi
: >"$call_log"
foreign_rc=0
foreign_output=$(
	cd "$canonical_root" || exit 1
	PRE_EDIT_MODE=valid PATH="${stub_dir}:$PATH" STUB_OWNER_SESSION=ses_other_654321 \
		AIDEVOPS_OPENCODE_SESSION_ID=ses_fixture_123456 OPENCODE_SESSION_ID=ses_fixture_123456 \
		AIDEVOPS_SOURCE_CONTEXT_SOCKET=/fixture/socket \
		"${stub_dir}/interactive-start-helper.sh" --issue 45 --repo owner/repo --task "foreign owner" \
		--source-path src/example.sh </dev/null 2>&1
) || foreign_rc=$?
[[ "$foreign_rc" -ne 0 && "$foreign_output" == *"source worktree belongs to another session"* ]] ||
	fail "source preflight accepted a worktree owned by another session"
if grep -q '^proposal ' "$call_log"; then
	fail "foreign-owner source preflight issued a proposal"
fi
: >"$call_log"
if AIDEVOPS_OPENCODE_SESSION_ID="" OPENCODE_SESSION_ID="" AIDEVOPS_SOURCE_CONTEXT_SOCKET="" PATH="${stub_dir}:$PATH" \
	"${stub_dir}/interactive-start-helper.sh" --issue 45 --repo owner/repo --task "missing context" \
	--source-path src/example.sh </dev/null >/dev/null 2>&1; then
	fail "source preflight accepted missing runtime context"
fi
[[ ! -s "$call_log" ]] || fail "missing-context preflight invoked lifecycle helpers"

# GH#41840: sibling helper scripts resolve via SCRIPT_DIR when not on PATH.
# The sandbox holds only the named tools, so no helper can leak in from a
# system directory, and it works where coreutils are outside /usr/bin:/bin
# (NixOS system profile, GH#43438). Git is linked to the native binary: an
# aidevops Git shim leading the host PATH cannot find native Git in the sandbox.
# shellcheck source=./lib/test-path-sandbox-lib.sh
source "${scripts_dir}/tests/lib/test-path-sandbox-lib.sh"
isolated_tools="${test_root}/isolated-tools"
test_path_sandbox "$isolated_tools" bash dirname env python3 sed ||
	fail "could not build the minimal PATH sandbox"
# shellcheck disable=SC2016 # Expanded by the child shell.
native_git=$(AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 bash -c 'source "$1/runtime-env.sh" && aidevops_resolve_native_git ""' _ "$scripts_dir") ||
	fail "native Git unavailable on the host PATH"
ln -s "$native_git" "${isolated_tools}/git" || fail "could not link native Git into the sandbox"
: >"$call_log"
(
	cd "$canonical_root" || exit 1
	PRE_EDIT_MODE=valid PATH="$isolated_tools" \
		"${stub_dir}/interactive-start-helper.sh" --issue 41840 --repo owner/repo --task "minimal path fallback" </dev/null
) || fail "SCRIPT_DIR fallback failed when sibling helpers are absent from PATH"
assert_log_line "claim cwd=${canonical_root} marker=1 args=claim 41840 owner/repo --implementing --defer-comment"
assert_log_line "pre-edit cwd=${canonical_root} args=--loop-mode --issue 41840 --task minimal path fallback"
assert_log_line "claim cwd=${canonical_root} marker=1 args=claim 41840 owner/repo --implementing --worktree ${linked_worktree}"
assert_log_line "full-loop cwd=${linked_worktree} marker=1 args=start GH#41840 minimal path fallback"

printf 'PASS interactive issue start enters only the verified linked worktree; source preflight remains powerless\n'
exit 0
