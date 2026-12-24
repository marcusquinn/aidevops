#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#36948: execute the async pressure path against isolated real Git trees.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
ROOT=$(mktemp -d)
# Git reports physical worktree paths (macOS /var -> /private/var).
ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home" AIDEVOPS_LIFECYCLE_STATE_DIR="$ROOT/state"
export AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$ROOT/archives"
export AIDEVOPS_LOG_DIR="$HOME/.aidevops/logs"
mkdir -p "$HOME/.config/aidevops" "$ROOT/repo" "$ROOT/other"
git -C "$ROOT/repo" init -q -b main
git -C "$ROOT/repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm initial --allow-empty
git -C "$ROOT/repo" update-ref refs/remotes/origin/main HEAD
for branch in contained squash dirty open live unproven hidden-open unknown fresh reused; do
	git -C "$ROOT/repo" worktree add -qb "$branch" "$ROOT/$branch"
done
printf 'preserve\n' >"$ROOT/dirty/wip"
git -C "$ROOT/other" init -q -b main
git -C "$ROOT/other" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm initial --allow-empty
git -C "$ROOT/other" worktree add -qb unrelated "$ROOT/unrelated"
for branch in dirty unrelated; do
	python3 -B "$SCRIPTS/../worker-lifecycle/worker-registry.py" --state-dir "$AIDEVOPS_LIFECYCLE_STATE_DIR" \
		enroll --initialize --path "$ROOT/$branch" >/dev/null
done
git -C "$ROOT/repo" worktree lock "$ROOT/dirty"
git -C "$ROOT/other" worktree lock "$ROOT/unrelated"
jq -n --arg repo "$ROOT/repo" --arg other "$ROOT/other" \
	'{initialized_repos:[{slug:"fixture/recovery",path:$repo},{slug:"fixture/other",path:$other}]}' \
	>"$HOME/.config/aidevops/repos.json"

extract_gate_function() {
	local name="$1"
	awk -v name="$name" '$0 ~ "^" name "\\(\\) \\{" {capture=1} capture {print} capture && /^}$/ {exit}' "$SCRIPTS/pulse-dispatch-admission.sh"
	return 0
}
# shellcheck source=../disk-capacity-lib.sh
source "$SCRIPTS/disk-capacity-lib.sh"
eval "$(extract_gate_function _dispatch_registered_worktree_count)"
eval "$(extract_gate_function _dispatch_worktree_capacity_gate)"
_dispatch_launch_pressure_cleanup() { return 0; }
LOGFILE="$ROOT/gate.log"
_PULSE_DISPATCH_UNSIGNED_INTEGER_PATTERN='^[0-9]+$'
if _dispatch_worktree_capacity_gate "$ROOT/repo" 36948 fixture/recovery 10; then exit 1; fi

cd "$ROOT/repo"
helper="$SCRIPTS/worktree-helper.sh"
bash "$helper" clean --force-merged <<<n >"$ROOT/stdout" 2>"$ROOT/preview"
grep -Fq "$ROOT/dirty" "$ROOT/preview"
if grep -q 'cleanup-pass' "$ROOT/preview"; then exit 1; fi
bash "$helper" clean --auto --capacity >"$ROOT/stdout" 2>"$ROOT/result"
[[ ! -s "$ROOT/stdout" ]]
jq -e --arg path "$ROOT/dirty" \
	'.status == "cleanup-pass" and .examined == 1 and .retired == 0 and .results[0].path == $path' \
	"$ROOT/result" >/dev/null
bash "$SCRIPTS/cleanup-worktrees-async-helper.sh" --capacity "$ROOT/repo" 7 >"$ROOT/stdout"
[[ ! -s "$ROOT/stdout" && ! -d "$AIDEVOPS_LOG_DIR/cleanup_worktrees.lock" ]]
grep -q 'cleanup-pass' "$AIDEVOPS_LOG_DIR/cleanup_worktrees.log"
[[ -f "$ROOT/dirty/wip" && -d "$ROOT/unrelated" && -d "$ROOT/contained" ]]
if _dispatch_worktree_capacity_gate "$ROOT/repo" 36948 fixture/recovery 10; then exit 1; fi
printf 'PASS capacity reviews only the requested repository, preserves holds and leaves the gate closed\n'

if AIDEVOPS_LIFECYCLE_STATE_DIR="$ROOT/missing" bash "$helper" clean --auto --force-merged >"$ROOT/stdout" 2>"$ROOT/error"; then
	exit 1
fi
[[ ! -s "$ROOT/stdout" && ! -e "$ROOT/missing" && -f "$ROOT/dirty/wip" ]]
grep -q 'AIDEVOPS_LIFECYCLE_STATE_DIR' "$ROOT/error"
printf 'PASS missing registry refuses cleanup without falling back to branch heuristics\n'
