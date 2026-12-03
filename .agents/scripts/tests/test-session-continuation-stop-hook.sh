#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-session-continuation-stop-hook.sh — GH#33143 regression test.
#
# Exercises .agents/hooks/session_continuation_stop.py (Claude Code Stop hook):
#   1. Open todos + no question/blocker → block with a one-sentence reason.
#   2. stop_hook_active, block cap, headless env, disable override → allow.
#   3. No todos, all todos done, question, blocker, user stop, malformed → allow.
# And the settings registration in update-claude-settings.py is idempotent.
#
# Uses an isolated HOME and state dir; never touches the user's settings.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$TEST_SCRIPTS_DIR/../hooks/session_continuation_stop.py"
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# write_transcript <file> <user_text> <todo_status> <final_assistant_text> [extra_status]
# todo_status "none" omits the TodoWrite call entirely; extra_status adds a
# third todo ("Update the docs") with that status.
write_transcript() {
	local file="$1" user_text="$2" todo_status="$3" final_text="$4" extra_status="${5:-}"
	python3 - "$file" "$user_text" "$todo_status" "$final_text" "$extra_status" <<'PY'
import json, sys
path, user_text, status, final_text, extra_status = sys.argv[1:6]
lines = [{"type": "user", "message": {"role": "user", "content": user_text}}]
if status != "none":
    todos = [
        {"content": "Write the hook", "status": "completed", "activeForm": "Writing"},
        {"content": "Register the hook", "status": status, "activeForm": "Registering"},
    ]
    if extra_status:
        todos.append({"content": "Update the docs", "status": extra_status, "activeForm": "Updating"})
    lines.append({"type": "assistant", "message": {"role": "assistant", "content": [
        {"type": "tool_use", "id": "t1", "name": "TodoWrite", "input": {"todos": todos}}]}})
    lines.append({"type": "user", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}})
lines.append({"type": "assistant", "message": {"role": "assistant", "content": [
    {"type": "text", "text": final_text}]}})
with open(path, "w") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
	return 0
}

# run_hook <session_id> <transcript> [stop_hook_active] -> prints hook stdout
run_hook() {
	local session="$1" transcript="$2" active="${3:-false}"
	printf '{"session_id":"%s","transcript_path":"%s","hook_event_name":"Stop","stop_hook_active":%s}' \
		"$session" "$transcript" "$active" |
		env -u AIDEVOPS_WORKER_ID -u FULL_LOOP_HEADLESS -u AIDEVOPS_HEADLESS -u OPENCODE_HEADLESS \
			-u CLAUDE_HEADLESS -u HEADLESS -u GITHUB_ACTIONS -u CLAUDE_CODE_ENTRYPOINT \
			-u AIDEVOPS_STOP_HOOK_DISABLE -u AIDEVOPS_STOP_HOOK_MAX_BLOCKS \
			AIDEVOPS_STOP_HOOK_STATE_DIR="$WORK_DIR/state" ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} python3 "$HOOK"
	return 0
}

EXTRA_ENV=()

expect_block() {
	local name="$1" output="$2"
	if printf '%s' "$output" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["decision"] == "block"
reason = d["reason"]
assert "Register the hook" in reason and reason.count(". ") == 0, reason
' 2>/dev/null; then
		print_result "$name" 0
	else
		print_result "$name" 1 "expected block, got: ${output:-<empty>}"
	fi
	return 0
}

expect_allow() {
	local name="$1" output="$2"
	if [[ -z "$output" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "expected allow, got: $output"
	fi
	return 0
}

test_hook_decisions() {
	local t="$WORK_DIR/open.jsonl"
	write_transcript "$t" "Implement the stop hook" "in_progress" "I have written the hook."
	expect_block "open todos, no question → block" "$(run_hook s-open "$t")"
	expect_allow "stop_hook_active true → allow" "$(run_hook s-active "$t" true)"

	run_hook s-cap "$t" >/dev/null
	run_hook s-cap "$t" >/dev/null
	expect_allow "cap of 2 blocks per session reached → allow" "$(run_hook s-cap "$t")"

	EXTRA_ENV=(FULL_LOOP_HEADLESS=1)
	expect_allow "headless worker session → allow" "$(run_hook s-headless "$t")"
	EXTRA_ENV=(AIDEVOPS_STOP_HOOK_DISABLE=1)
	expect_allow "AIDEVOPS_STOP_HOOK_DISABLE=1 override → allow" "$(run_hook s-disable "$t")"
	EXTRA_ENV=()

	# GH#41122: a question with open todos is steered once per session, then allowed.
	write_transcript "$t" "Implement the stop hook" "pending" "Should I also update the docs?"
	local asked
	asked=$(run_hook s-question "$t")
	if [[ "$asked" == *'"decision": "block"'* && "$asked" == *"name the sources you checked"* ]]; then
		print_result "question with open todos → one ask steer" 0
	else
		print_result "question with open todos → one ask steer" 1 "got: ${asked:-<empty>}"
	fi
	expect_allow "second question in the session → allow" "$(run_hook s-question "$t")"
	write_transcript "$t" "Implement the stop hook" "none" "Should I also update the docs?"
	expect_allow "question with no todos → allow" "$(run_hook s-question-none "$t")"
	EXTRA_ENV=(FULL_LOOP_HEADLESS=1)
	write_transcript "$t" "Implement the stop hook" "pending" "Should I also update the docs?"
	expect_allow "headless question with open todos → allow" "$(run_hook s-question-headless "$t")"
	EXTRA_ENV=()
	write_transcript "$t" "stop here for now" "pending" "Should I also update the docs?"
	expect_allow "user stop then question with open todos → allow" "$(run_hook s-question-userstop "$t")"
	write_transcript "$t" "Implement the stop hook" "pending" "BLOCKED: missing credentials for the API."
	expect_allow "final message reports a blocker → allow" "$(run_hook s-blocker "$t")"
	# GH#33888: with 2+ open todos a blocker pauses only its own path.
	write_transcript "$t" "Implement the stop hook" "in_progress" "BLOCKED: dependency audit fails." "pending"
	local mixed
	mixed=$(run_hook s-blocker-mixed "$t")
	expect_block "blocker with another open todo → block" "$mixed"
	if [[ "$mixed" == *"Update the docs"* && "$mixed" == *"pauses only its own path"* ]]; then
		print_result "blocker nudge lists remaining todos and path scope" 0
	else
		print_result "blocker nudge lists remaining todos and path scope" 1 "got: ${mixed:-<empty>}"
	fi
	write_transcript "$t" "Implement the stop hook" "in_progress" "BLOCKED: dependency audit fails." "cancelled"
	expect_allow "blocker with only its own todo open → allow" "$(run_hook s-blocker-single "$t")"
	write_transcript "$t" "Implement the stop hook" "in_progress" "Blocked on the audit. Should I skip it?" "pending"
	expect_allow "blocker plus question with open todos → allow" "$(run_hook s-blocker-question "$t")"
	write_transcript "$t" "Implement the stop hook" "in_progress" "Blocked: this needs your approval to rotate the token." "pending"
	expect_allow "human dependency with open todos → allow" "$(run_hook s-blocker-human "$t")"
	write_transcript "$t" "stop here for now" "in_progress" "BLOCKED: dependency audit fails." "pending"
	expect_allow "user stop with mixed blocker todos → allow" "$(run_hook s-blocker-userstop "$t")"
	# GH#34123: a What next block with a numbered ask hands back to the user.
	write_transcript "$t" "Implement the stop hook" "in_progress" $'PR is open.\n\n**What next**\n- **Session:** stop hook — Blocked\n- **Needed from you:**\n  1. **Approve the release?** (explicit)\n- **Close:** Not yet: waiting on 1\n- **Reply:** `1y`' "pending"
	expect_allow "What next ask with open todos → allow" "$(run_hook s-whatnext-ask "$t")"
	# GH#34123: a negated blocker is not a blocker report.
	write_transcript "$t" "Implement the stop hook" "in_progress" "Docs updated; no blocker remains." "pending"
	local negated
	negated=$(run_hook s-negated "$t")
	expect_block "negated blocker with open todos → generic block" "$negated"
	if [[ "$negated" != *"pauses only its own path"* ]]; then
		print_result "negated blocker does not get the path-blocker nudge" 0
	else
		print_result "negated blocker does not get the path-blocker nudge" 1 "got: $negated"
	fi

	write_transcript "$t" "stop here for now" "pending" "Stopping."
	expect_allow "user asked to stop → allow" "$(run_hook s-userstop "$t")"
	write_transcript "$t" "Implement the stop hook" "none" "Done."
	expect_allow "no todos → allow" "$(run_hook s-none "$t")"
	write_transcript "$t" "Implement the stop hook" "cancelled" "Done."
	expect_allow "all todos terminal → allow" "$(run_hook s-done "$t")"

	write_transcript "$t" "Implement the stop hook" "pending" "Still working."
	printf 'not json\n' >>"$t"
	expect_allow "malformed later transcript entry → allow" "$(run_hook s-bad-later "$t")"
	printf 'not json\n{"type":\n' >"$t"
	expect_allow "malformed transcript → allow" "$(run_hook s-bad "$t")"
	expect_allow "missing transcript → allow" "$(run_hook s-missing "$WORK_DIR/absent.jsonl")"
	local out
	out=$(printf 'garbage' | python3 "$HOOK")
	expect_allow "malformed stdin → allow" "$out"
	return 0
}

# write_capture_transcript <file> <edited_path_or_none> <final_text>
# All todos completed; optionally one Edit tool_use for the given path.
write_capture_transcript() {
	local file="$1" edited="$2" final_text="$3"
	python3 - "$file" "$edited" "$final_text" <<'PY'
import json, sys
path, edited, final_text = sys.argv[1:4]
blocks = [{"type": "tool_use", "id": "t1", "name": "TodoWrite", "input": {"todos": [
    {"content": "Validate", "status": "completed", "activeForm": "Validating"}]}}]
if edited != "none":
    blocks.append({"type": "tool_use", "id": "t2", "name": "Edit",
                   "input": {"file_path": edited, "old_string": "base", "new_string": "edit"}})
lines = [
    {"type": "user", "message": {"role": "user", "content": "Correct the workflow docs"}},
    {"type": "assistant", "message": {"role": "assistant", "content": blocks}},
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": final_text}]}},
]
with open(path, "w") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
	return 0
}

# GH#35121: an unasked closeout with uncommitted session edits is blocked once.
test_capture_check() {
	local repo="$WORK_DIR/capture-repo" t="$WORK_DIR/capture.jsonl" out
	mkdir -p "$repo"
	git -C "$repo" init -q
	git -C "$repo" config user.email fixture@example.invalid
	git -C "$repo" config user.name Fixture
	printf 'base\n' >"$repo/workflow.md"
	printf 'base\n' >"$repo/user-owned.md"
	git -C "$repo" add .
	git -C "$repo" -c commit.gpgSign=false commit -qm base
	printf 'edit\n' >"$repo/workflow.md"
	printf 'user edit\n' >"$repo/user-owned.md"
	local closeout=$'Changes remain uncommitted.\n\n### What next\n- **Needed from you:** Nothing for this validation.\n- **Close readiness:** Not yet.'
	local ask=$'Changes remain uncommitted.\n\n### What next\n- **Needed from you:**\n  1. **Approve commit and PR for the worktree?**\n- **Close readiness:** Not yet.'

	write_capture_transcript "$t" "$repo/workflow.md" "$closeout"
	out=$(run_hook c-dirty "$t")
	if [[ "$out" == *'"decision": "block"'* && "$out" == *"workflow.md"* && "$out" != *"user-owned.md"* && "$out" == *"Not yet"* ]]; then
		print_result "unasked closeout with dirty session edit → capture block" 0
	else
		print_result "unasked closeout with dirty session edit → capture block" 1 "got: ${out:-<empty>}"
	fi
	expect_allow "capture block respects stop_hook_active" "$(run_hook c-dirty "$t" true)"
	write_capture_transcript "$t" "$repo/workflow.md" "$ask"
	expect_allow "closeout with commit-approval ask → allow" "$(run_hook c-ask "$t")"
	write_capture_transcript "$t" "none" "$closeout"
	expect_allow "read-only session (no edits) → allow" "$(run_hook c-readonly "$t")"
	write_capture_transcript "$t" "$repo/workflow.md" "Updated the doc; continuing with the next step."
	expect_allow "non-closeout progress text → allow" "$(run_hook c-progress "$t")"
	git -C "$repo" -c commit.gpgSign=false commit -qam "session edit"
	git -C "$repo" checkout -q -- . 2>/dev/null
	write_capture_transcript "$t" "$repo/workflow.md" "$closeout"
	expect_allow "committed session edits → allow" "$(run_hook c-committed "$t")"
	return 0
}

# GH#37979: a closeout whose only ask is permission to file is blocked once.
test_filing_permission() {
	local t="$WORK_DIR/filing.jsonl" out
	local pre=$'Done.\n\n**What next**\n- **Session:** x — Done\n- **Needed from you:**\n  '
	local post=$'\n- **Left to capture:** None\n- **Close:** Ready to close'

	write_transcript "$t" "Go" "none" "${pre}1. **Should I file a worker-ready issue so X warns about Y?**${post}"
	out=$(run_hook f-ask "$t")
	if [[ "$out" == *'"decision": "block"'* && "$out" == *"file it now"* ]]; then
		print_result "filing-permission ask → one block reason" 0
	else
		print_result "filing-permission ask → one block reason" 1 "got: ${out:-<empty>}"
	fi
	expect_allow "second matching closeout in the session → allow" "$(run_hook f-ask "$t")"
	write_transcript "$t" "Go" "none" "${pre}1. **Should I file an issue for X?** y = file · n = not needed${post}"
	expect_allow "ask offering not needed → allow" "$(run_hook f-notneeded "$t")"
	write_transcript "$t" "Go" "none" "${pre}1. **Should I file an issue in another organisation's repository?**${post}"
	expect_allow "ask naming another organisation → allow" "$(run_hook f-org "$t")"
	local ask
	for ask in \
		"Should I file an issue, or is this expected behaviour?" \
		"Should I file an issue, or is this intended behavior?" \
		"Should I file an issue, or is it unnecessary?" \
		"Should I file an issue in a third-party repository?" \
		"Should I file an issue in a third party repo?" \
		"Should I file an issue in an external repository?" \
		"Should I file an issue in upstream repositories?"; do
		write_transcript "$t" "Go" "none" "${pre}1. ${ask}${post}"
		expect_allow "undecided need or external repository: $ask → allow" "$(run_hook "f-excluded-$ask" "$t")"
	done
	write_transcript "$t" "Go" "none" "${pre}1. **Should I release v1.2.3?**${post}"
	expect_allow "release ask → allow (regression guard)" "$(run_hook f-release "$t")"
	write_transcript "$t" "Go" "none" "${pre}1. Should I create a release for this issue?${post}"
	expect_allow "create release for an issue → allow" "$(run_hook f-create-release "$t")"
	write_transcript "$t" "Go" "none" "${pre}1. Should I open a pull request for this issue?${post}"
	expect_allow "open pull request for an issue → allow" "$(run_hook f-open-pr "$t")"
	local item case_number=0
	for ask in \
		$'1. Should I file an issue?\n2. May I deploy the release?' \
		$'1. May I deploy the release?\n2. Should I file an issue?' \
		"1. Should I file an issue and deploy the release?" \
		"1. Should I file an issue and merge the PR?" \
		"1. Should I file an issue then release the fix?" \
		"1. Should I file an issue and also publish the package?" \
		"1. Should I file an issue, also ship the fix?" \
		"1. Should I file an issue containing \`private data\`?" \
		"1. Should I file an issue containing \`credentials\`?" \
		$'```text\n1. Should I file an issue?\n```'; do
		case_number=$((case_number + 1))
		write_transcript "$t" "Go" "none" "${pre}${ask}${post}"
		expect_allow "mixed, sensitive or fenced ask $case_number → allow" "$(run_hook "f-preserve-$case_number" "$t")"
	done
	for ask in \
		$'1. Should I file an issue?\n2. Should I log a task?' \
		"1. Should I file an issue for the failing deploy test?" \
		"1. Should I file an issue about release failures?" \
		"1. Should I file an issue about the build and release pipeline?" \
		$'1. Should I file an issue?\n```text\n2. May I deploy with private data?\n```'; do
		case_number=$((case_number + 1))
		write_transcript "$t" "Go" "none" "${pre}${ask}${post}"
		out=$(run_hook "f-only-$case_number" "$t")
		if [[ "$out" == *'"decision": "block"'* && "$out" == *"file it now"* ]]; then
			print_result "filing-only asks with fenced examples ignored → block" 0
		else
			print_result "filing-only asks with fenced examples ignored → block" 1 "got: ${out:-<empty>}"
		fi
	done
	for item in "issue" "worker task" "local TODO" "actionable follow-up ticket" "follow-up"; do
		write_transcript "$t" "Go" "none" "${pre}1. Should I create a ${item}?${post}"
		out=$(run_hook "f-item-$item" "$t")
		if [[ "$out" == *'"decision": "block"'* && "$out" == *"file it now"* ]]; then
			print_result "$item remains a filing item" 0
		else
			print_result "$item remains a filing item" 1 "got: ${out:-<empty>}"
		fi
	done
	return 0
}

test_settings_registration() {
	local home="$WORK_DIR/home"
	mkdir -p "$home/.claude"
	HOME="$home" python3 "$TEST_SCRIPTS_DIR/update-claude-settings.py" >/dev/null 2>&1
	HOME="$home" python3 "$TEST_SCRIPTS_DIR/update-claude-settings.py" >/dev/null 2>&1
	local count
	count=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(sum(1 for r in d["hooks"].get("Stop", []) for h in r.get("hooks", [])
          if "session_continuation_stop" in h.get("command", "")))
' "$home/.claude/settings.json" 2>/dev/null)
	if [[ "$count" == "1" ]]; then
		print_result "update-claude-settings.py registers Stop hook once (idempotent)" 0
	else
		print_result "update-claude-settings.py registers Stop hook once (idempotent)" 1 "count=${count:-error}"
	fi
	if grep -q 'session_continuation_stop' "$TEST_SCRIPTS_DIR/install-hooks-helper.sh"; then
		print_result "install-hooks-helper.sh installs the Stop hook" 0
	else
		print_result "install-hooks-helper.sh installs the Stop hook" 1
	fi
	return 0
}

main() {
	echo "=== session_continuation_stop.py tests (GH#33143) ==="
	test_hook_decisions
	test_capture_check
	test_filing_permission
	test_settings_registration
	echo ""
	echo "Tests: $TESTS_RUN, failed: $TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]] && return 0
	return 1
}

main "$@"
