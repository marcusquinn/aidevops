#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

# Sourced by checkpoint continuation. Route only a release already admitted by
# _pcc_stall_release_evidence; never infer a tier from labels or local telemetry.
# shellcheck source=shared-model-tier.sh
source "${SCRIPT_DIR}/shared-model-tier.sh"

# Args: comments, trusted logins, admitted release id, exact head,
#       mode (next by default; same keeps the release's own tier, GH#42947)
# Output: next tier<TAB>available concrete model<TAB>reasoning variant.
_pcc_next_stalled_tier() {
	local comments="$1" trusted_logins="$2" release_id="$3" head="$4" mode="${5:-next}"
	local previous="" next="" model="" route="" previous_model="" previous_variant="" variant=""
	[[ -z "${PR_REVIEW_THREAD_RESPONSE_MODEL:-}" ]] || return 1
	# aidevops:trust-boundary — the caller's admitted release is rechecked for
	# trusted authorship, unedited body, unique fields and exact head binding.
	route=$(jq -er --argjson trusted_logins "$trusted_logins" --arg pattern "$_PCC_STALL_RELEASE_PATTERN" \
		--argjson release "$release_id" --arg head "$head" "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(.id == $release and trusted_event and unedited) |
			select(release_reason | test($pattern)) |
			[body_lines | select(is_release)] | select(length == 1) | .[0] |
			select(([scan("(?:^| )checkpoint_head=([^ ]+)")] | length) == 1) |
			select(([scan("(?:^| )checkpoint_tier=([^ ]+)")] | length) == 1) |
			select(([scan("(?:^| )checkpoint_model=([^ ]+)")] | length) == 1) |
			select(([scan("(?:^| )checkpoint_variant=([^ ]+)")] | length) == 1) |
			select(field("checkpoint_head") == $head) |
			select(field("checkpoint_tier") | test("^(simple|standard|thinking)$")) |
			[field("checkpoint_tier"),field("checkpoint_model"),field("checkpoint_variant")]] |
		select(length == 1) | .[0] | @tsv
	' <<<"$comments") || return 1
	IFS=$'\t' read -r previous previous_model previous_variant <<<"$route"
	if [[ "$mode" == same ]]; then
		# A provider outage proves nothing about capability: re-route the
		# release's own tier, never a higher or fallback one.
		model=$("${SCRIPT_DIR}/model-availability-helper.sh" resolve "$previous" --quiet) || return 1
		model_tier_candidate_index "$previous" "$model" >/dev/null 2>&1 || return 1
		variant=$(model_tier_variant "$previous" "$model") || return 1
		printf '%s\t%s\t%s\n' "$previous" "$model" "${variant:-default}"
		return 0
	fi
	next=$(model_tier_next "$previous") || return 1
	while [[ -n "$next" ]]; do
		# Never accept a resolver fallback from another tier. Both arguments
		# preserve tier-specific reasoning when one model serves multiple tiers.
		if model=$("${SCRIPT_DIR}/model-availability-helper.sh" resolve "$next" --quiet) &&
			model_tier_candidate_index "$next" "$model" >/dev/null 2>&1 &&
			variant=$(model_tier_variant "$next" "$model"); then
			if [[ "$model" == "$previous_model" && "${variant:-default}" == "$previous_variant" ]]; then
				# A different tier name is not a capability improvement when the
				# configured model and reasoning are identical (GH#32929).
				if ! variant=$(model_tier_next_variant "$next" "$model" "$variant"); then
					next=$(model_tier_next "$next") || return 1
					continue
				fi
			fi
			printf '%s\t%s\t%s\n' "$next" "$model" "${variant:-default}"
			return 0
		fi
		next=$(model_tier_next "$next") || return 1
	done
	return 1
}

# Append routing identity without resetting another release's bounded state.
_pcc_escalated_fingerprint() {
	local fingerprint="$1"
	if [[ -n "${PCC_ESCALATION_TIER:-}" ]]; then
		[[ "$PCC_HEAD_OID" == "$PCC_ESCALATION_HEAD" ]] || return 1
		fingerprint="${fingerprint}:tier-${PCC_ESCALATION_TIER}:release-${PCC_ESCALATION_RELEASE}"
	fi
	printf '%s\n' "$fingerprint"
	return 0
}

# Set caller-local routing fields only for a verified two-stall, unfused head.
# GH#42947: when the admitted release is a provider/account outage, the earlier
# stalls already chose the tier; keep the tier that release ran at instead of
# escalating again, or retain the bounded pause when it recorded none.
# Args: repo, PR, head, release, stalls, nonprogress, total, comments, logins,
#       provider outage release (true/false, default false)
_pcc_prepare_stall_escalation() {
	local repo="$1" pr="$2" head="$3" release_id="$4" stalls="$5"
	local nonprogress="$6" pr_releases="$7" comments="$8" trusted_logins="$9" outage="${10:-false}" escalation=""
	[[ "$stalls" -ge 2 && "$nonprogress" -lt "$_PCC_MAX_PR_RELEASES" &&
		"$pr_releases" -lt "$_PCC_MAX_PR_PROGRESS_RELEASES" ]] || return 1
	if [[ "$outage" == true ]]; then
		if ! escalation=$(_pcc_next_stalled_tier "$comments" "$trusted_logins" "$release_id" "$head" same); then
			printf 'STALLED_CHECKPOINT_TIER_UNCHANGED: PR #%s in %s head=%s release=%s provider outage release; retaining bounded pause\n' \
				"$pr" "$repo" "$head" "$release_id"
			return 1
		fi
		IFS=$'\t' read -r PCC_ESCALATION_TIER PCC_ESCALATION_MODEL PCC_ESCALATION_VARIANT <<<"$escalation"
		PCC_ESCALATION_RELEASE="$release_id"
		PCC_ESCALATION_HEAD="$head"
		printf 'STALLED_CHECKPOINT_TIER_RETAINED: PR #%s in %s head=%s release=%s tier=%s reason=provider_outage\n' \
			"$pr" "$repo" "$head" "$release_id" "$PCC_ESCALATION_TIER"
		return 0
	fi
	if ! escalation=$(_pcc_next_stalled_tier "$comments" "$trusted_logins" "$release_id" "$head"); then
		printf 'STALLED_CHECKPOINT_TIER_UNAVAILABLE: PR #%s in %s head=%s release=%s retaining bounded pause\n' \
			"$pr" "$repo" "$head" "$release_id"
		return 1
	fi
	IFS=$'\t' read -r PCC_ESCALATION_TIER PCC_ESCALATION_MODEL PCC_ESCALATION_VARIANT <<<"$escalation"
	PCC_ESCALATION_RELEASE="$release_id"
	PCC_ESCALATION_HEAD="$head"
	printf 'STALLED_CHECKPOINT_TIER_ESCALATED: PR #%s in %s head=%s release=%s tier=%s\n' \
		"$pr" "$repo" "$head" "$release_id" "$PCC_ESCALATION_TIER"
	return 0
}

# Keep a capability-ineligible runner off the dispatch path, even at higher tier.
_pcc_runner_capability_fenced() {
	local repo="$1" issue="$2" pr="$3" head="$4" comments="$5" head_date="$6" login="$7"
	local self_release=""
	self_release=$(_pcc_self_capability_release "$comments" "$head_date" "$login" 2>/dev/null) || return 1
	printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s head=%s — runner %s already released it as runner_capability_unmet (release=%s) issue=#%s\n' \
		"$pr" "$repo" "$head" "$login" "$self_release" "$issue"
	return 0
}

# GH#39913: a runner whose own exact-head continuations never launched twice
# since the current release skips the head for the re-arm window (always when
# re-arms are disabled), so a healthy runner continues it. Authorship is
# GitHub-authenticated and the result only withholds this runner's dispatch.
# Args: repo, issue, pr, head, comments, current release id, login, trusted logins
# Returns: 0 when this runner must skip the head, 1 otherwise
_pcc_runner_launch_fenced() {
	local repo="$1" issue="$2" pr="$3" head="$4" comments="$5" release_id="$6" login="$7"
	local trusted_logins="${8:-[]}" failed="" now=""
	[[ "$release_id" =~ ^[1-9][0-9]*$ ]] || return 1
	_pcc_login_is_safe "$login" || return 1
	now=$(date +%s) || return 1
	failed=$(jq -er --argjson release "$release_id" --arg self "$login" \
		--arg session "$(_pcc_session_key "$repo" "$pr")" --argjson trusted_logins "$trusted_logins" \
		--argjson rearm "$_PCC_ATTENTION_REARM_SECONDS" --argjson now "$now" \
		"${_PCC_JQ_RELEASE_DEFS}${_PCC_JQ_LAUNCH_DEFS}"'
		[flatten[] | select(trusted_event)] | sort_by(.id) as $c
		| [$c[] | select(.id > $release and login == $self and unlaunched_episode($c))] as $episodes
		| [$episodes[] | select(any(body_lines; claim_event))] as $mine
		| select(($mine | length) >= 2)
		# The window runs from the newest failure observation (the episode lease
		# or worker_not_launched release), not the claim that opened it.
		| ([$episodes[] | (.created_at // "") | (try epoch catch 0)] | max) as $newest
		| select($rearm == 0 or ($now - $newest) < $rearm)
		| $mine | length
	' <<<"$comments" 2>/dev/null) || return 1
	printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s head=%s — runner %s never launched %s continuations since release=%s issue=#%s\n' \
		"$pr" "$repo" "$head" "$login" "$failed" "$release_id" "$issue"
	return 0
}

# Runner-local fences: a head this runner released for a missing capability or
# whose launches failed on this runner is left to a healthy, capable runner.
# Args: repo, issue, pr, head, comments, head date, release id, login, trusted logins
# Returns: 0 when this runner must skip the head, 1 otherwise
_pcc_runner_fenced() {
	local repo="$1" issue="$2" pr="$3" head="$4" comments="$5" head_date="$6" release_id="$7" login="$8"
	local trusted_logins="${9:-[]}"
	_pcc_runner_capability_fenced "$repo" "$issue" "$pr" "$head" "$comments" "$head_date" "$login" && return 0
	_pcc_runner_launch_fenced "$repo" "$issue" "$pr" "$head" "$comments" "$release_id" "$login" "$trusted_logins" && return 0
	return 1
}
