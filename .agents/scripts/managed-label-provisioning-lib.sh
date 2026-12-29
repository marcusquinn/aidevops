#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared managed-label provisioning primitives
# =============================================================================
# Callers provide inventory and create runner functions so wrapper and PATH-shim
# transports share one canonical label catalogue without recursive gh calls.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_MANAGED_LABEL_PROVISIONING_LIB_LOADED:-}" ]] && return 0
_MANAGED_LABEL_PROVISIONING_LIB_LOADED=1

_MANAGED_ORIGIN_LABEL_SPECS=(
	"origin:worker" "Created by headless/pulse worker session" "C5DEF5"
	"origin:interactive" "Created by interactive user session" "BFD4F2"
	"origin:worker-takeover" "Worker took over from interactive session" "D4C5F9"
)

# Colours mirror the canonical palette in label-sync-helper.sh
# (needs-* = attention E4007C; origin:* = pale metadata tints).
_MANAGED_APPROVAL_HOLD_LABEL_SPECS=(
	"needs-maintainer-review" "Requires maintainer approval before automated dispatch" "E4007C"
)

_MANAGED_AUTO_DISPATCH_LABEL_SPECS=(
	"auto-dispatch" "Eligible for autonomous worker dispatch" "0E8A16"
)

_MANAGED_NO_AUTO_DISPATCH_LABEL_SPECS=(
	"no-auto-dispatch" "Opt-out: block all auto-dispatch on this issue" "EDEDED"
)

_MANAGED_APPROVAL_ISSUE_LABEL_SPECS=(
	"${_MANAGED_APPROVAL_HOLD_LABEL_SPECS[@]}"
	"${_MANAGED_AUTO_DISPATCH_LABEL_SPECS[@]}"
	"${_MANAGED_NO_AUTO_DISPATCH_LABEL_SPECS[@]}"
)

_MANAGED_HOLD_FOR_REVIEW_LABEL_SPECS=(
	"hold-for-review" "Opt-out: pause issue dispatch or PR Pulse passes (merge, review, CI) for maintainer review" "E4007C"
)

# GH#36292: signed release requests put a hold on the PR and an approval-only,
# never-dispatched issue. Managed package repos need not carry system labels.
_MANAGED_RELEASE_APPROVAL_LABEL_SPECS=(
	"release-approval-required" "Publication requires signed exact-head release approval" "B60205"
	"${_MANAGED_HOLD_FOR_REVIEW_LABEL_SPECS[@]}"
	"${_MANAGED_NO_AUTO_DISPATCH_LABEL_SPECS[@]}"
)

# GH#37697: the signed standing release policy is an approval-only issue.
_MANAGED_RELEASE_POLICY_LABEL_SPECS=(
	"release-standing-policy" "Signed standing authorization for routine Cloudron upstream releases" "FFF59D"
	# GH#37993: the policy is a long-lived non-task record.
	"persistent" "Persistent issue — do not close" "FFF59D"
	"${_MANAGED_NO_AUTO_DISPATCH_LABEL_SPECS[@]}"
)

_MANAGED_DEPENDABOT_INTAKE_LABEL_SPECS=(
	"${_MANAGED_AUTO_DISPATCH_LABEL_SPECS[@]}"
	# Reuse the origin:worker entry, without provisioning unrelated origins.
	"${_MANAGED_ORIGIN_LABEL_SPECS[@]:0:3}"
	"tier:standard" "Standard workload: implementation, bug fixes, refactors" "1D76DB"
	"dependencies" "Pull requests that update a dependency file" "0366D6"
)

# GH#38344: the planning PR fallback opts into automated merge (GH#23238);
# new repos must not fail PR creation because the label was never created.
_MANAGED_PLANNING_PR_LABEL_SPECS=(
	"allow-auto-merge" "Allow approved automation to merge after required checks pass" "0E8A16"
)

managed_label_snapshot_has() {
	local snapshot="$1"
	local expected_name="$2"
	local actual_name=""
	while IFS= read -r actual_name; do
		[[ "$actual_name" == "$expected_name" ]] && return 0
	done <<<"$snapshot"
	return 1
}

managed_labels_ensure_specs() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	shift 3
	[[ -n "$repo" && -n "$inventory_runner" && -n "$create_runner" ]] || return 1
	[[ $(($# % 3)) -eq 0 ]] || return 1

	local labels_snapshot=""
	labels_snapshot=$("$inventory_runner" "$repo") || return 1
	local label_name=""
	local label_description=""
	local label_color=""
	while [[ $# -gt 0 ]]; do
		label_name="$1"
		label_description="$2"
		label_color="$3"
		shift 3
		if ! managed_label_snapshot_has "$labels_snapshot" "$label_name"; then
			"$create_runner" "$repo" "$label_name" "$label_description" "$label_color" || return 1
			labels_snapshot="${labels_snapshot}${labels_snapshot:+$'\n'}${label_name}"
		fi
	done
	return 0
}

# GH#43868: only consume the footer generated for this creation. A pre-signed
# report is handled by the opened-event workflow, not by the forwarding actor.
managed_creator_label_args() {
	local repo="$1" footer="$2" permission="$3" inventory="$4" create="$5"
	shift 5
	_MANAGED_CREATOR_ARGS=()
	[[ -n "$repo" && "$footer" == *'<!-- aidevops:sig -->'* ]] || return 0
	local -a existing=() specs=() args=()
	local flag="" expect_label=0
	for flag in "$@"; do
		if [[ "$expect_label" == 1 ]]; then
			existing+=("$flag")
			expect_label=0
			continue
		fi
		case "$flag" in
		--label | -l) expect_label=1 ;;
		--label=* | -l=*) existing+=("${flag#*=}") ;;
		-l?*) existing+=("${flag#-l}") ;;
		esac
	done
	local helper="${BASH_SOURCE[0]%/*}/issue-creator-labels.mjs" names="" name=""
	names=$(node "$helper" --footer ${existing[@]+"${existing[@]}"} <<<"$footer" 2>/dev/null) || return 0
	[[ -n "$names" ]] || return 0
	# #aidevops:trust-boundary — do not provision labels on external targets.
	"$permission" "$repo" >/dev/null 2>&1 || return 0
	while IFS= read -r name; do
		[[ "$name" =~ ^creator-(harness|model):[a-z0-9][a-z0-9_.-]{0,35}$ ]] || return 0
		args+=(--label "$name")
		specs+=("$name" "Reported issue creator; not a dispatch instruction" "DDEBF7")
	done <<<"$names"
	managed_labels_ensure_specs "$repo" "$inventory" "$create" "${specs[@]}" >/dev/null 2>&1 || return 0
	_MANAGED_CREATOR_ARGS=("${args[@]}")
	return 0
}

managed_labels_ensure_origin_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_ORIGIN_LABEL_SPECS[@]}"
	return $?
}

managed_labels_ensure_dependabot_intake_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_DEPENDABOT_INTAKE_LABEL_SPECS[@]}"
	return $?
}

managed_labels_ensure_tracking_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	local -a tracking_specs=(
		"${_MANAGED_ORIGIN_LABEL_SPECS[@]}"
		"status:in-review" "Non-draft PR ready for review/merge" "5319E7"
		"bug" "Something isn't working" "D73A4A"
	)
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${tracking_specs[@]}"
	return $?
}

managed_labels_ensure_approval_set() {
	local repo="$1"
	local target_type="$2"
	local inventory_runner="$3"
	local create_runner="$4"
	local -a approval_specs=()

	case "$target_type" in
	issue) approval_specs=("${_MANAGED_APPROVAL_ISSUE_LABEL_SPECS[@]}") ;;
	pr) approval_specs=("${_MANAGED_APPROVAL_HOLD_LABEL_SPECS[@]}") ;;
	*) return 1 ;;
	esac

	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${approval_specs[@]}"
	return $?
}

managed_labels_ensure_release_approval_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_RELEASE_APPROVAL_LABEL_SPECS[@]}"
	return $?
}

managed_labels_ensure_release_policy_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_RELEASE_POLICY_LABEL_SPECS[@]}"
	return $?
}

managed_labels_ensure_planning_pr_set() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_PLANNING_PR_LABEL_SPECS[@]}"
	return $?
}

managed_labels_ensure_hold_for_review() {
	local repo="$1"
	local inventory_runner="$2"
	local create_runner="$3"
	managed_labels_ensure_specs "$repo" "$inventory_runner" "$create_runner" \
		"${_MANAGED_HOLD_FOR_REVIEW_LABEL_SPECS[@]}" || return 1
	return 0
}
