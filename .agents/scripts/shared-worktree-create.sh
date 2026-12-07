#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Native creation and initial ownership/lifetime registration for every producer.

# GH#35602: callers that loaded dispatch-stage-instrument.sh (worktree-helper
# pre-creation) record precreate.* sub-stages; every other producer runs plainly.
if ! declare -F _ds_substage_run >/dev/null 2>&1; then
	_ds_substage_start() { printf '0'; return 0; }
	_ds_substage_record() { return 0; }
	_ds_substage_run() {
		shift
		"$@"
		return $?
	}
fi

# Enroll a newly created tree or retry enrollment before reusing a retained tree.
# Legacy records are not enrollment input.
# Schema 1 stays observe-only with an explicit gap until coordinated migration.
_worktree_enroll_generation() {
	local path="$1"
	local helper_dir="${BASH_SOURCE[0]%/*}"
	local state_dir="" python=""
	if [[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 || "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 ]]; then
		return 0
	fi
	# Every refusal names its cause: a retained tree must never be left unowned
	# without a visible reason (GH#41957).
	# shellcheck source=worker-lifecycle-state.sh
	if ! source "${helper_dir}/worker-lifecycle-state.sh"; then
		printf 'Generation enrollment refused: lifecycle state helper unavailable\n' >&2
		return 1
	fi
	if ! state_dir=$(worker_lifecycle_state_dir) || [[ -z "$state_dir" ]]; then
		printf 'Generation enrollment refused: lifecycle state directory unresolved\n' >&2
		return 1
	fi
	if ! python=$(type -P python3); then
		printf 'Generation enrollment refused: python3 unavailable\n' >&2
		return 1
	fi
	if ! path=$(cd -- "$path" && pwd -P); then
		printf 'Generation enrollment refused: worktree path unreadable\n' >&2
		return 1
	fi
	local enrollment_result=""
	local runtime_pid="${AIDEVOPS_LIFECYCLE_RUNTIME_PID:-}"
	local session_id="${AIDEVOPS_LIFECYCLE_SESSION_ID:-}"
	local -a enrollment_args=(enroll --initialize --allow-schema-1-observation --path "$path")
	if [[ -n "$runtime_pid" || -n "$session_id" ]]; then
		if [[ -z "$runtime_pid" || -z "$session_id" ]]; then
			printf 'Generation enrollment refused: incomplete runtime identity\n' >&2
			return 1
		fi
		# Runtime declarations are captured natively; legacy owner records are not input.
		enrollment_args=(admit-session --initialize --path "$path" --pid "$runtime_pid" --session-id "$session_id")
	fi
	if ! enrollment_result=$("$python" -E -s -B "${helper_dir}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" "${enrollment_args[@]}"); then
		printf 'Generation enrollment refused: %s\n' "$enrollment_result" >&2
		_worktree_refusal_remediation "$enrollment_result" "$state_dir"
		return 1
	fi
	return 0
}

# GH#37706: fixed-path producers (Buzz host agents) re-create a tree where an
# earlier generation vanished before retirement finished. While the path is
# absent, release its stale reservation through fenced absence reconciliation.
# Best-effort: an unreleased reservation still refuses at enrollment, with cause.
_worktree_release_vacant_path() {
	local path="$1"
	local helper_dir="${BASH_SOURCE[0]%/*}"
	local state_dir=""
	local python=""
	local result=""
	local parent=""
	if [[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 || "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 ||
		-e "$path" || -L "$path" ]]; then
		return 0
	fi
	# Reservations use the canonical parent spelling (see _worktree_create_native).
	parent=$(cd -- "$(dirname -- "$path")" 2>/dev/null && pwd -P) || return 0
	path="${parent}/$(basename -- "$path")"
	# shellcheck source=worker-lifecycle-state.sh
	source "${helper_dir}/worker-lifecycle-state.sh" || return 0
	state_dir=$(worker_lifecycle_state_dir 2>/dev/null) || return 0
	[[ -n "$state_dir" && -f "${state_dir}/registry.sqlite3" ]] || return 0
	python=$(type -P python3) || return 0
	result=$("$python" -E -s -B "${helper_dir}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" release-vacant-path --path "$path" 2>/dev/null) || result=""
	case "$result" in
	'') printf 'Stale reservation check unavailable: %s\n' "$path" >&2 ;;
	*)
		# Tolerate any JSON spacing around the colon.
		if [[ "$result" =~ \"status\"[[:space:]]*:[[:space:]]*\"([a-z-]+)\" ]]; then
			case "${BASH_REMATCH[1]}" in
			no-reservation | source-absent-reconciled) ;;
			*) printf 'Stale path reservation retained (%s): %s\n' "${BASH_REMATCH[1]}" "$path" >&2 ;;
			esac
		fi
		;;
	esac
	return 0
}

# Shell-safe path for a pasteable command; reports are often pasted into
# issues, so the home directory is abbreviated to ~ (GH#36370).
_worktree_display_path() {
	local path="$1"
	local home_real="" prefix=""
	home_real=$(cd -- "$HOME" 2>/dev/null && pwd -P) || home_real="$HOME"
	for prefix in "$HOME" "$home_real"; do
		if [[ -n "$prefix" && "$path" == "$prefix"/* ]]; then
			# \176 is a literal ~: display only, never expanded by this shell.
			printf '\176/%q' "${path#"$prefix"/}"
			return 0
		fi
	done
	printf '%q' "$path"
	return 0
}

# Print one remediation line for a known lifecycle refusal code (GH#36370).
# Input is the registry's JSON result; only the stable `detail` code is read,
# or a lowercase `reason` code when there is none (observation refusals such as
# process-identity-unavailable carry only `reason`; GH#38787).
_worktree_refusal_remediation() {
	local result="$1"
	local state_dir="$2"
	local code="" registry_cli="" upgrade_cmd=""
	if [[ "$result" =~ \"detail\":\ \"([a-z0-9-]+)\" ]]; then
		code="${BASH_REMATCH[1]}"
	elif [[ "$result" =~ \"reason\":\ \"([a-z0-9-]+)\" ]]; then
		code="${BASH_REMATCH[1]}"
	else
		return 0
	fi
	registry_cli=$(cd -- "${BASH_SOURCE[0]%/*}/../worker-lifecycle" 2>/dev/null && pwd -P)/worker-registry.py
	upgrade_cmd="python3 $(_worktree_display_path "$registry_cli") --state-dir $(_worktree_display_path "$state_dir") upgrade"
	case "$code" in
	database-locked | upgrade-backup-timeout)
		printf 'Refusal cause: %s; another lifecycle operation holds the registry. Retry shortly.\n' "$code" >&2
		;;
	ref-already-checked-out)
		printf 'Refusal cause: %s; the ref is checked out in another worktree. Create a new branch instead.\n' "$code" >&2
		;;
	process-identity-unavailable | process-already-ended)
		# GH#38787: a common cause is lifecycle identity inherited from an earlier
		# session; unavailable can also mean the live process could not be read.
		printf 'Refusal cause: %s; the process in AIDEVOPS_LIFECYCLE_RUNTIME_PID could not be verified as live. If AIDEVOPS_LIFECYCLE_RUNTIME_PID and AIDEVOPS_LIFECYCLE_SESSION_ID were inherited from an earlier session, relaunch the parent app from a clean environment (not from an aidevops session shell) or unset both.\n' "$code" >&2
		;;
	disk-quota-exceeded | disk-full)
		# GH#37922: retries cannot succeed until space is reclaimed; free files
		# you own (caches, merged worktrees) rather than raising the quota.
		printf 'Refusal cause: %s; Git could not write the worktree. Check quota -s and df -h, reclaim space, then retry.\n' "$code" >&2
		;;
	reserved-path-without-enrollment-marker | generation-path-reserved)
		# GH#37706: an earlier generation still reserves this path. Preview first;
		# --confirm releases the reservation only and never deletes files.
		printf 'Refusal cause: %s; an earlier generation still reserves this path. Preview, then add --confirm if this tree replaced it: python3 %s --state-dir %s release-replaced-path --path <worktree>\n' \
			"$code" "$(_worktree_display_path "${registry_cli}")" "$(_worktree_display_path "$state_dir")" >&2
		;;
	upgrade-* | schema-*)
		printf 'Refusal cause: %s; upgrade the registry: %s\n' "$code" "$upgrade_cmd" >&2
		;;
	no-such-table | no-such-column)
		# A current-schema registry missing objects is not repaired by upgrade.
		printf 'Refusal cause: %s; the registry schema is incomplete. Run: %s; if it reports already-current, keep the state directory unchanged and report this refusal.\n' \
			"$code" "$upgrade_cmd" >&2
		;;
	*)
		printf 'Refusal cause: %s\n' "$code" >&2
		;;
	esac
	return 0
}

# GH#39974: print the parallel checkout worker count for a new worktree, or
# nothing when repository/user Git config already sets checkout.workers.
# Sequential checkout of a ~45,000-file tree took 8-10 s against ~5 s with four
# workers; Git keeps trees below checkout.thresholdForParallelism sequential.
# AIDEVOPS_WORKTREE_CHECKOUT_WORKERS=1 restores sequential checkout; 0 is auto.
_worktree_checkout_workers() {
	local repo="$1"
	local workers="${AIDEVOPS_WORKTREE_CHECKOUT_WORKERS:-4}"
	[[ "$workers" =~ ^[0-9]{1,3}$ ]] || workers=4
	if git -C "$repo" config --get checkout.workers >/dev/null 2>&1; then
		return 0
	fi
	printf '%s\n' "$((10#$workers))"
	return 0
}

_worktree_create_native() {
	local repo="$1"
	local path="$2"
	local ref="$3"
	shift 3
	local runtime_pid="${AIDEVOPS_LIFECYCLE_RUNTIME_PID:-}"
	local session_id="${AIDEVOPS_LIFECYCLE_SESSION_ID:-}"
	local helper_dir="${BASH_SOURCE[0]%/*}"
	local state_dir="" python="" result="" parent="" workers=""
	# GH#41158: an empty ref is valid only for an orphan branch; otherwise Git
	# would base the new branch on the canonical HEAD (t2802 scope leak).
	if [[ -z "$ref" && " $* " != *" --orphan "* ]]; then
		printf 'Worktree creation refused: no base ref and not an orphan branch\n' >&2
		return 1
	fi
	if [[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 || "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 ||
		( -z "$runtime_pid" && -z "$session_id" ) ||
		-e "$path" || -L "$path" ]]; then
		# These callers do not gain controlled-creation provenance.
		# An undeclared runtime must retain a coverage gap: the helper shell's
		# exit does not establish that the user has finished with the tree.
		workers=$(_worktree_checkout_workers "$repo")
		if [[ -n "$workers" ]]; then
			git -C "$repo" -c checkout.workers="$workers" worktree add "$@" -- "$path" ${ref:+"$ref"} || return 1
		else
			git -C "$repo" worktree add "$@" -- "$path" ${ref:+"$ref"} || return 1
		fi
		return 0
	fi
	[[ -n "$runtime_pid" && -n "$session_id" ]] || return 1
	# shellcheck source=worker-lifecycle-state.sh
	source "${helper_dir}/worker-lifecycle-state.sh" || return 1
	state_dir=$(worker_lifecycle_state_dir) || return 1
	python=$(type -P python3) || return 1
	repo=$(cd -- "$repo" && pwd -P) || return 1
	parent=$(cd -- "$(dirname -- "$path")" && pwd -P) || return 1
	path="${parent}/$(basename -- "$path")"
	if ! result=$("$python" -E -s -B "${helper_dir}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" create-worktree --initialize --repo "$repo" \
		--path "$path" --ref "$ref" --pid "$runtime_pid" --session-id "$session_id" -- "$@"); then
		printf 'Native worktree creation refused; partial results retained: %s\n' "$result" >&2
		_worktree_refusal_remediation "$result" "$state_dir"
		return 1
	fi
	return 0
}

# GH#41529: a caller-scoped AIDEVOPS_WORKTREE_SPARSE_PATTERNS (never exported;
# set by worktree-helper.sh add from worktree-sparse-lib.sh) creates the tree
# with --no-checkout and populates it sparsely, falling back to a full
# checkout. Orphan and explicit --no-checkout creations are unchanged.
_worktree_create_populated() {
	local repo="$1"
	local path="$2"
	local ref="$3"
	shift 3
	local patterns="${AIDEVOPS_WORKTREE_SPARSE_PATTERNS:-}"
	local options=" $* "
	local stage_t0=""
	if [[ -z "$patterns" || "$options" == *" --orphan "* || "$options" == *" --no-checkout "* ]]; then
		_ds_substage_run precreate.git_worktree_add _worktree_create_native "$repo" "$path" "$ref" "$@" || return 1
		return 0
	fi
	_ds_substage_run precreate.git_worktree_add _worktree_create_native "$repo" "$path" "$ref" --no-checkout "$@" || return 1
	stage_t0=$(_ds_substage_start)
	# shellcheck source=worktree-sparse-lib.sh
	source "${BASH_SOURCE[0]%/*}/worktree-sparse-lib.sh" || return 1
	if ! worktree_sparse_apply "$path" "$patterns" "$(_worktree_checkout_workers "$repo")"; then
		printf 'Worktree retained: checkout after --no-checkout creation failed: %s\n' "$path" >&2
		return 1
	fi
	_ds_substage_record precreate.sparse_checkout "$stage_t0"
	return 0
}

# Arguments: repository, new path, commit-ish, then native Git add options.
# Caller-specific base selection, locks and cleanup remain with the caller.
# A registration failure preserves the tree and returns failure, never success
# with missing metadata or an unsafe compensating forced removal.
# A caller which exclusively reserved an empty directory may bind its exact
# path in AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH. Git still rejects nonempty
# directories; existing paths and symlinks are otherwise refused.
worktree_create_registered() {
	local repo="$1"
	local path="$2"
	local ref="$3"
	shift 3
	local branch=""
	local creation_token=""
	local owner_pid="${AIDEVOPS_WORKTREE_CREATE_OWNER_PID:-}"
	local registry_helper="${BASH_SOURCE[0]%/*}/shared-worktree-registry.sh"
	local stage_t0=""
	if [[ -e "$path" || -L "$path" ]]; then
		[[ -d "$path" && ! -L "$path" && "${AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH:-}" == "$path" ]] || return 1
	fi
	_worktree_release_vacant_path "$path"
	stage_t0=$(_ds_substage_start)
	# shellcheck source=shared-worktree-registry.sh
	source "$registry_helper" || return 1
	creation_token=$(python3 "${registry_helper%.sh}-owner.py" begin-create \
		"$WORKTREE_REGISTRY_DB" "$path") || return 1
	_ds_substage_record precreate.registry_begin_create "$stage_t0"
	_worktree_create_populated "$repo" "$path" "$ref" "$@" || return 1
	branch=$(git -C "$path" symbolic-ref --quiet --short HEAD) || branch="HEAD"
	# Generic producers inside a managed run belong to its invocation leader,
	# not the user manager or an inherited interactive session. Observation still
	# verifies the live PID, cgroup and invocation before admitting completion.
	if [[ -z "$owner_pid" && -n "${AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT:-}" ]]; then
		owner_pid="${SYSTEMD_EXEC_PID:-$$}"
	fi
	stage_t0=$(_ds_substage_start)
	if ! AIDEVOPS_WORKTREE_CREATING=1 AIDEVOPS_WORKTREE_CREATION_TOKEN="$creation_token" register_worktree "$path" "$branch" \
		--task "${AIDEVOPS_WORKTREE_CREATE_TASK:-}" \
		--owner-pid "$owner_pid" \
		--session "${AIDEVOPS_WORKTREE_CREATE_SESSION:-}"; then
		printf 'Worktree retained: creation metadata registration failed: %s\n' "$path" >&2
		return 1
	fi
	_ds_substage_record precreate.registry_register "$stage_t0"
	if ! _worktree_enroll_generation "$path"; then
		printf 'Worktree retained: generation enrollment failed: %s\n' "$path" >&2
		return 1
	fi
	return 0
}
