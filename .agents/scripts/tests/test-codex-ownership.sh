#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../shared-worktree-registry.sh"
unset OPENCODE_SESSION_ID CLAUDE_SESSION_ID
export CODEX_THREAD_ID="fixture-codex-thread"
[[ "$(_wt_caller_session_id)" == "$CODEX_THREAD_ID" ]]

# Resolve a transient shell wrapper to the hosting Codex process.
(
    _get_proc_comm() { [[ "$1" == 4321 ]] && printf codex || printf bash; return 0; }
    _get_proc_ppid() { printf 4321; return 0; }
    [[ "$(_resolve_worktree_owner_pid)" == 4321 ]]
)

WORKTREE_REGISTRY_DB=$(mktemp)
trap 'rm -f "$WORKTREE_REGISTRY_DB"' EXIT
_init_registry_db() { return 0; }
_wt_registry_lookup_path() { printf '%s' "$1"; return 0; }
_wt_process_start_token_for_pid() { printf start; return 0; }
_get_proc_comm() { printf codex; return 0; }
_wt_owner_generation_contract_for_path() { printf '123\037start\037created\037%s' "$OWNER_SESSION"; return 0; }
_wt_owner_live_pid_reused_or_untrusted() { return 1; }
_wt_sqlite3() { return 0; }
kill() { return 0; }

OWNER_SESSION="thread-a"
if _wt_is_worktree_owned_by_others_for_resolved_pid /fixture 123 thread-a; then exit 1; fi
_wt_is_worktree_owned_by_others_for_resolved_pid /fixture 123 thread-b
_wt_is_worktree_owned_by_others_for_resolved_pid /fixture 123 ''
OWNER_SESSION=""
_wt_is_worktree_owned_by_others_for_resolved_pid /fixture 123 thread-a
_wt_lifecycle_admit_skipped cleanup:123 worktree-removal 0
printf 'Codex ownership checks passed\n'
