#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runner capability fingerprints and candidate cooldowns.
[[ -n "${_PULSE_DISPATCH_CANDIDATES_CAPABILITY_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_CAPABILITY_LIB_LOADED=1

_PDC_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_PDC_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _PDC_SCRIPT_DIR="."
if [[ -f "${_PDC_SCRIPT_DIR}/external-outcome-classifier.sh" ]]; then
	# shellcheck source=external-outcome-classifier.sh
	source "${_PDC_SCRIPT_DIR}/external-outcome-classifier.sh"
fi
unset _PDC_SCRIPT_DIR

_DISPATCH_REARM_MAX_PER_WINDOW="${AIDEVOPS_REARM_MAX_PER_WINDOW:-3}"
[[ "$_DISPATCH_REARM_MAX_PER_WINDOW" =~ ^[1-9][0-9]*$ ]] || _DISPATCH_REARM_MAX_PER_WINDOW=3
_DISPATCH_REARM_WINDOW_SECONDS="${AIDEVOPS_REARM_WINDOW_SECONDS:-3600}"
[[ "$_DISPATCH_REARM_WINDOW_SECONDS" =~ ^[1-9][0-9]*$ ]] || _DISPATCH_REARM_WINDOW_SECONDS=3600
_PDC_HOLD_CAPABILITY="runner_capability_unmet"

# Negative-cache path bounding automated hold re-arm loops (t19517).
_dispatch_rearm_storm_path() {
	local repo="$1" issue="$2" hold_kind="$3"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && -n "$hold_kind" ]] || return 1
	printf '%s/.aidevops/logs/dispatch-negative-cache/rearm--%s--%s--%s--%s\n' \
		"$HOME" "${repo%%/*}" "${repo##*/}" "$issue" "${hold_kind//[^A-Za-z0-9_.-]/_}"
	return 0
}

# Log and count failed durable re-arm accounting so callers retain the hold.
_dispatch_rearm_storm_fail_accounting() {
	local repo="$1" issue="$2" hold_kind="$3" step="$4"
	local msg="[pulse-wrapper] Dispatch_max: #${issue} (${repo}) re-arm accounting failed (${step}) for ${hold_kind}; retaining hold"
	if [[ -n "${LOGFILE:-}" ]]; then
		printf '%s\n' "$msg" >>"$LOGFILE" 2>/dev/null || printf '%s\n' "$msg" >&2
	else
		printf '%s\n' "$msg" >&2
	fi
	if declare -F _dispatch_stats_increment >/dev/null 2>&1; then
		_dispatch_stats_increment "dispatch_rearm_storm_accounting_failed"
	fi
	return 1
}

# Enforce bounded automated re-arm rate via the negative-cache directory.
# Returns 0 (and durably records attempt) when within budget, 1 when
# storm-bounded or when accounting cannot be persisted.
_dispatch_rearm_storm_allow() {
	local repo="$1" issue="$2" hold_kind="$3" now="$4"
	local path="" window_start=0 count=0 tmp=""
	if declare -F eoc_is_human_authority_hold >/dev/null 2>&1 && eoc_is_human_authority_hold "$hold_kind"; then
		return 1
	fi
	path=$(_dispatch_rearm_storm_path "$repo" "$issue" "$hold_kind") || {
		_dispatch_rearm_storm_fail_accounting "$repo" "$issue" "$hold_kind" "path"
		return 1
	}
	if [[ -f "$path" && ! -L "$path" ]]; then
		IFS=$'\t' read -r window_start count <"$path" || true
	fi
	[[ "$window_start" =~ ^[0-9]+$ ]] || window_start=0
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	if ((window_start == 0 || now < window_start || now - window_start >= _DISPATCH_REARM_WINDOW_SECONDS)); then
		window_start="$now"
		count=0
	fi
	if ((count >= _DISPATCH_REARM_MAX_PER_WINDOW)); then
		_dispatch_stats_increment "dispatch_rearm_storm_bounded"
		return 1
	fi
	count=$((count + 1))
	mkdir -p "${path%/*}" 2>/dev/null || {
		_dispatch_rearm_storm_fail_accounting "$repo" "$issue" "$hold_kind" "mkdir"
		return 1
	}
	tmp=$(mktemp "${path}.XXXXXX" 2>/dev/null) || {
		_dispatch_rearm_storm_fail_accounting "$repo" "$issue" "$hold_kind" "mktemp"
		return 1
	}
	chmod 600 "$tmp" 2>/dev/null || {
		rm -f "$tmp"
		_dispatch_rearm_storm_fail_accounting "$repo" "$issue" "$hold_kind" "chmod"
		return 1
	}
	if printf '%s\t%s\n' "$window_start" "$count" >"$tmp" 2>/dev/null && mv -f "$tmp" "$path" 2>/dev/null; then
		return 0
	fi
	rm -f "$tmp"
	_dispatch_rearm_storm_fail_accounting "$repo" "$issue" "$hold_kind" "write"
	return 1
}

# Atomically write a clearing-condition sidecar next to a capability cooldown.
_dispatch_capability_clearing_write() {
	local file="$1" signal="$2" fingerprint="$3" deployed="$4" burst="$5" stamp="$6"
	local trigger="deploy_version_or_capability_change" value="$fingerprint" expires_at=0
	local clearing_json="" tmp="" sidecar="${file}.clearing.json"
	declare -F eoc_build_clearing_condition >/dev/null 2>&1 || return 0
	if [[ "$signal" == "worker_observation" ]]; then
		if [[ "$burst" == "1" && -n "$deployed" && "$deployed" != unknown ]]; then
			trigger="deploy_version_change"
			value="$deployed"
		fi
	else
		expires_at=$((stamp + _DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS))
	fi
	clearing_json=$(eoc_build_clearing_condition "$_PDC_HOLD_CAPABILITY" "$trigger" "$value" "$expires_at" "$stamp" 2>/dev/null) || return 0
	tmp=$(mktemp "${sidecar}.XXXXXX" 2>/dev/null) || return 0
	chmod 600 "$tmp" 2>/dev/null || {
		rm -f "$tmp"
		return 0
	}
	if printf '%s\n' "$clearing_json" >"$tmp" && mv -f "$tmp" "$sidecar"; then
		return 0
	fi
	rm -f "$tmp"
	return 0
}

# Evaluate a capability cooldown's clearing-condition sidecar on burst deploy change.
_dispatch_capability_clearing_burst_allows_release() {
	local file="$1" current="$2" now="$3"
	local sidecar="${file}.clearing.json" cond_json=""
	declare -F eoc_should_rearm >/dev/null 2>&1 || return 0
	if [[ -f "$sidecar" && ! -L "$sidecar" ]]; then
		cond_json=$(<"$sidecar")
	fi
	eoc_should_rearm "$_PDC_HOLD_CAPABILITY" "$cond_json" "$current" "$now" >/dev/null 2>&1 || return 1
	return 0
}

_dispatch_capability_cooldown_dir() {
	printf '%s/.aidevops/logs/dispatch-capability-cooldown\n' "$HOME"
	return 0
}

_dispatch_capability_cooldown_path() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s--%s\n' "$(_dispatch_capability_cooldown_dir)" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# GH#39723: `aidevops update` re-registers every repo, stamping `updated` and
# `version` on each registry entry. Those stamps are bookkeeping, not runner
# capability, so they must not wake capability holds: hashing the raw file
# re-probed every held issue with a fresh worker after each framework update.
# Any other registry change stays a wake signal (GH#35788).
_DISPATCH_CAPABILITY_REGISTRY_JQ='if (.initialized_repos | type) == "array" then .initialized_repos |= map(if type == "object" then del(.updated, .version) else . end) else . end'

# Prints "<crc> <size>" for the registry without update stamps; falls back to
# the raw-file checksum when the registry cannot be projected.
_dispatch_capability_registry_checksum() {
	local registry="$1" projected=""
	if projected=$(jq -cS "$_DISPATCH_CAPABILITY_REGISTRY_JQ" "$registry" 2>/dev/null) && [[ -n "$projected" ]]; then
		printf '%s\n' "$projected" | cksum
		return 0
	fi
	cksum <"$registry" 2>/dev/null
	return $?
}

# Checksum of the runner-local requirement map; "none" when absent.
_dispatch_capability_config_fingerprint() {
	local repo_path="$1" config="" crc="" size=""
	local registry="${AIDEVOPS_REPOS_FILE:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	local policy_crc="" policy_size="" readiness=""
	# GH#35788: policy approval and installed tools are wake signals, not a
	# reason to wait out the old runner-local TTL. Only hashes/states leave here.
	if [[ -f "$registry" && ! -L "$registry" ]]; then
		read -r policy_crc policy_size < <(_dispatch_capability_registry_checksum "$registry") || policy_crc=""
	fi
	if [[ -n "$repo_path" && -d "$repo_path" ]]; then
		readiness=$(bash "${BASH_SOURCE[0]%/*}/worktree-js-readiness-helper.sh" probe "$repo_path" --json 2>/dev/null |
			jq -r '.state // "unknown"') || readiness="unknown"
	fi
	printf '%s-%s-%s:' "$policy_crc" "$policy_size" "$readiness"
	config="${repo_path%/}/.aidevops.json"
	if [[ -n "$repo_path" && -f "$config" && ! -L "$config" ]]; then
		read -r crc size < <(cksum <"$config" 2>/dev/null) || crc=""
	fi
	if [[ "$crc" =~ ^[0-9]+$ && "$size" =~ ^[0-9]+$ ]]; then
		printf '%s-%s\n' "$crc" "$size"
	else
		printf 'none\n'
	fi
	return 0
}

_dispatch_capability_fingerprint() {
	local updated="$1" classes="$2" config_fp="$3" crc="" size=""
	read -r crc size < <(printf '%s\t%s\t%s' "$updated" "$classes" "$config_fp" | cksum) || return 1
	[[ "$crc" =~ ^[0-9]+$ ]] || return 1
	printf '%s-%s\n' "$crc" "$size"
	return 0
}

# Returns 0 while an unexpired record matches the fingerprint. Stale or
# mismatched records are removed so the next probe starts clean.
_dispatch_capability_cooldown_active() {
	local issue="$1" repo="$2" fingerprint="$3"
	local file="" stamp="" cached="" signal="" now=""
	local owner='' self="${4:-}"
	local deployed='' burst=0 current='' observed_burst=0 record='' release_file='' burst_deployed='' tmp=''
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 ]] || return 1
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 1
	[[ -f "$file" && ! -L "$file" ]] || return 1
	IFS= read -r record <"$file" || return 1
	IFS=$'\034' read -r stamp cached signal owner deployed burst <<<"${record//$'\t'/$'\034'}"
	now=$(date +%s)
	# GH#37752: a record imported from this runner's own release observation
	# is bound to the brief revision, not a clock; the TTL only bounds
	# log-derived records.
	if [[ ! "$stamp" =~ ^[0-9]+$ ]] ||
		((now < stamp)) ||
		{ [[ "$signal" != worker_observation ]] &&
			((now - stamp >= _DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS)); }; then
		rm -f "$file" "${file}.clearing.json" 2>/dev/null || true
		return 1
	fi
	if [[ "$cached" != "$fingerprint" ]]; then
		if _dispatch_rearm_storm_allow "$repo" "$issue" "$_PDC_HOLD_CAPABILITY" "$now"; then
			rm -f "$file" "${file}.clearing.json" 2>/dev/null || true
			return 1
		fi
		return 0
	fi
	# Worker evidence is login-bound even if two identities share this HOME.
	if [[ -n "$owner" ]]; then
		[[ -n "$self" ]] || self=$(gh api user --jq '.login' 2>/dev/null) || return 1
		[[ "$self" == "$owner" ]] || return 1
	fi
	if [[ "$signal" == worker_observation && -n "$owner" && -n "$deployed" && "$deployed" != unknown ]]; then
		if [[ "$deployed" =~ ^[A-Za-z0-9._-]+$ && -f "${file}.burst-${deployed}" && ! -L "${file}.burst-${deployed}" ]]; then
			IFS= read -r burst_deployed <"${file}.burst-${deployed}" || true
			[[ "$burst_deployed" != "$deployed" ]] || burst=1
		fi
		IFS=$'\t' read -r current observed_burst < <(bash "${BASH_SOURCE[0]%/*}/pulse-runner-health-helper.sh" capability-evidence "$repo" "$issue") || return 0
		# Early observations can precede the threshold. Promote their membership
		# while the same deployment is still installed, never across deployments.
		if [[ "$burst" != 1 && "$observed_burst" == 1 && "$current" == "$deployed" ]]; then
			burst=1
			tmp=$(mktemp "${file}.XXXXXX") || return 0
			if ! { printf '%s\t%s\t%s\t%s\t%s\t1\n' "$stamp" "$cached" "$signal" "$owner" "$deployed" >"$tmp" && mv -f "$tmp" "$file"; }; then
				rm -f "$tmp"
				return 0
			fi
			_dispatch_capability_clearing_write "$file" "$signal" "$cached" "$deployed" "1" "$stamp"
		fi
		if [[ "$burst" == 1 && -n "$current" && "$current" != unknown && "$current" != "$deployed" ]] &&
			_dispatch_capability_clearing_burst_allows_release "$file" "$current" "$now" &&
			_dispatch_rearm_storm_allow "$repo" "$issue" "$_PDC_HOLD_CAPABILITY" "$now"; then
			# Persist the login-bound observation cutoff before removing the hold.
			# Failure to persist must leave the hold intact, not recreate it later.
			release_file="${file}.framework-release.$(_dispatch_capability_fingerprint "$owner" '' '')"
			tmp=$(mktemp "${release_file}.XXXXXX") || return 0
			if ! { printf '%s\t%s\n' "$owner" "$now" >"$tmp" && mv -f "$tmp" "$release_file"; }; then
				rm -f "$tmp"
				return 0
			fi
			rm -f "$file" "${file}.clearing.json" || return 0
			echo "[pulse-wrapper] Dispatch_max: #${issue} (${repo}) capability hold released: framework changed after burst" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_capability_framework_released"
			return 1
		fi
	fi
	return 0
}

# Record an eligible deferral from this attempt's structured log line.
# Arguments: candidate JSON (ranked: number, repo_slug, repo_path, updatedAt,
#            labels), this attempt's candidate-scoped log lines
_dispatch_capability_cooldown_record() {
	local candidate="$1" recent_lines="$2"
	local stamp="${3:-$(date +%s)}"
	local owner="${4:-}"
	local fields="" issue="" repo="" repo_path="" signal="" file="" tmp=""
	local updated='' classes='' fingerprint='' config_fp=''
	local deployed=unknown burst=0
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 && -n "$candidate" ]] || return 0
	[[ "$recent_lines" =~ DISPATCH_BLOCK_REASON\ reason=runner_capability_unmet\ signal=([a-z_]+)\ cooldown=eligible ]] || return 0
	signal="${BASH_REMATCH[1]}"
	fields=$(jq -r "$_DISPATCH_CAPABILITY_FIELDS_JQ" <<<"$candidate" 2>/dev/null) || return 0
	IFS=$'\t' read -r issue updated classes <<<"$fields"
	[[ "$updated" =~ ^[0-9TZ:.-]+$ ]] || return 0
	repo=$(jq -r '.repo_slug // ""' <<<"$candidate" 2>/dev/null) || return 0
	repo_path=$(jq -r '.repo_path // ""' <<<"$candidate" 2>/dev/null) || return 0
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 0
	config_fp=$(_dispatch_capability_config_fingerprint "$repo_path") || return 0
	fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" "$config_fp") || return 0
	if [[ "$signal" == worker_observation ]]; then
		IFS=$'\t' read -r deployed burst < <(bash "${BASH_SOURCE[0]%/*}/pulse-runner-health-helper.sh" capability-evidence "$repo" "$issue") || true
	fi
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp=$(mktemp "${file}.XXXXXX") || return 0
	chmod 600 "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
	if printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$stamp" "$fingerprint" "$signal" "$owner" "$deployed" "$burst" >"$tmp" && mv -f "$tmp" "$file"; then
		_dispatch_capability_clearing_write "$file" "$signal" "$fingerprint" "$deployed" "$burst" "$stamp"
		# GH#37752: a fresh local verdict anchors the capability it was made under.
		# Preserve any capability-change cutoff until a newer observation replaces
		# it. If the inputs changed since the anchor (the observation import was
		# skipped, e.g. a failed fetch), advance the cutoff exactly as
		# _dispatch_capability_anchor_unchanged does, so pre-change observations
		# never hold under the new capability once this record's TTL expires.
		if [[ "$signal" != worker_observation ]]; then
			local prev_fp="" prev_cut=0
			if [[ -f "${file}.capability" && ! -L "${file}.capability" ]]; then
				IFS=$'\t' read -r prev_fp prev_cut <"${file}.capability" || true
			fi
			[[ "$prev_cut" =~ ^[0-9]+$ ]] || prev_cut=0
			[[ -z "$prev_fp" || "$prev_fp" == "$config_fp" ]] || prev_cut=$(date +%s)
			printf '%s\t%s\n' "$config_fp" "$prev_cut" >"${file}.capability" 2>/dev/null || true
		fi
		echo "[pulse-wrapper] Dispatch_max: #${issue} (${repo}) runner_capability_unmet cooldown recorded signal=${signal} ttl=${_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS}s" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_capability_cooldown_recorded"
	else
		rm -f "$tmp"
	fi
	return 0
}

# GH#41945: record a runner-local capability exclusion skip so issues stranded on
# a fleet where no runner is capable age into persistent_exclusion intake for
# the recovery supervisor without imposing a global hold on peer runners.
_dispatch_capability_note_exclusion() {
	local repo="$1" issue="$2"
	local helper="${_PULSE_DISPATCH_LIB_DIR:-${BASH_SOURCE[0]%/*}}/dispatch-exclusion-age-helper.sh"
	[[ -f "$helper" ]] || return 0
	bash "$helper" note "$repo" "$issue" runner_capability_unmet >/dev/null 2>&1 || true
	return 0
}

# GH#37752: sidecar holding the runner-local capability fingerprint seen when
# an observation was first honoured. Returns 0 to honour the observation;
# returns 1 (and clears the anchor) when the runner's capability inputs
# changed since, so the probe re-runs. A fresh worker verdict re-anchors.
_dispatch_capability_anchor_unchanged() {
	local issue="$1" repo="$2" repo_path="$3" stamp="$4"
	local file="" anchor="" current="" saved="" changed_at=""
	local owner="${5:-}" released_owner='' released_at=0 release_file=''
	local streak="${6:-1}" repeat_min="${AIDEVOPS_DISPATCH_CAPABILITY_REPEAT_HOLD_MIN:-2}"
	[[ "$streak" =~ ^[0-9]+$ ]] || streak=1
	[[ "$repeat_min" =~ ^[1-9][0-9]*$ ]] || repeat_min=2
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 0
	# Separate login cutoffs survive another login's subsequent release.
	release_file="${file}.framework-release.$(_dispatch_capability_fingerprint "$owner" '' '')"
	if [[ -f "$release_file" && ! -L "$release_file" ]]; then
		IFS=$'\t' read -r released_owner released_at <"$release_file" || true
		if [[ -n "$owner" && "$owner" == "$released_owner" && "$released_at" =~ ^[0-9]+$ ]] && ((stamp <= released_at)); then
			return 1
		fi
	fi
	anchor="${file}.capability"
	current=$(_dispatch_capability_config_fingerprint "$repo_path") || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	if [[ -f "$anchor" && ! -L "$anchor" ]]; then
		IFS=$'\t' read -r saved changed_at <"$anchor" || saved=""
		if [[ "$saved" != "$current" ]]; then
			# Capability inputs changed: re-probe, and ignore every observation
			# made before this change (only a newer release re-arms the hold).
			printf '%s\t%s\n' "$current" "$(date +%s)" >"$anchor" 2>/dev/null || true
			return 1
		fi
		[[ "$changed_at" =~ ^[0-9]+$ ]] || changed_at=0
		((stamp > changed_at)) || return 1
		return 0
	fi
	# No anchor: capability at release is unknown. Honour a recent observation
	# or repeated same-revision observations (GH#41945); a single older one
	# still re-probes once (GH#37752).
	if (($(date +%s) - stamp > 3600)) && ((streak < repeat_min)); then
		printf '%s\t%s\n' "$current" "$(date +%s)" >"$anchor" 2>/dev/null || true
		return 1
	fi
	printf '%s\t0\n' "$current" >"$anchor" 2>/dev/null || true
	return 0
}

# Import worker-discovered gaps at the live candidate gate. Subsequent passes
# use the existing pre-ranking cache filter, without repeating worker launches.
# Optional $4 is the round's resolved login (GH#36616): reuse it so a dispatch
# round spends one `gh api user` call, not one more per candidate.
_dispatch_capability_cooldown_from_observation() {
	local candidate="$1" issue="$2" repo="$3"
	local self="${4:-}" issue_json='' comments='' stamp='' now='' streak=1
	declare -F terminal_blocker_runner_capability_observation_epoch >/dev/null || return 0
	[[ -n "$self" ]] || self=$(gh api user --jq '.login' 2>/dev/null) || return 0
	[[ -n "$self" ]] || return 0
	issue_json=$(gh api "repos/${repo}/issues/${issue}" 2>/dev/null) || return 0
	# Keep this login's own evidence and permission-validated later peer claims
	# even when App-routed reads report CONTRIBUTOR/NONE (GH#37784).
	comments=$(terminal_blocker_fetch_capability_comments "$issue" "$repo" "$self") || return 0
	stamp=$(TERMINAL_BLOCKER_SELF_LOGIN="$self" terminal_blocker_runner_capability_observation_epoch \
		"$comments" "$issue_json" "$repo" "$issue") || return 0
	[[ "$stamp" =~ ^[0-9]+$ ]] || return 0
	now=$(date +%s)
	((now >= stamp)) || return 0
	if declare -F terminal_blocker_runner_capability_observation_streak >/dev/null; then
		streak=$(TERMINAL_BLOCKER_SELF_LOGIN="$self" terminal_blocker_runner_capability_observation_streak \
			"$comments" "$issue_json" "$repo" "$issue") || streak=1
	fi
	# GH#37752: the observation holds until the brief revision changes or a
	# trusted retry follows (both checked by the epoch helper), or this
	# runner's capability inputs change. The anchor remembers those inputs.
	_dispatch_capability_anchor_unchanged "$issue" "$repo" "$(jq -r '.repo_path // ""' <<<"$candidate" 2>/dev/null)" "$stamp" "$self" "$streak" || return 0
	_dispatch_capability_cooldown_record "$candidate" \
		'DISPATCH_BLOCK_REASON reason=runner_capability_unmet signal=worker_observation cooldown=eligible' "$stamp" "$self"
	return 0
}

# Dispatch-time check for candidates taken from a short-lived ranked snapshot
# captured before the record was written. Returns 0 to skip.
# Optional $5 is the round's resolved GitHub login, forwarded to avoid
# re-resolving it per candidate (GH#36616).
_dispatch_skip_for_capability_cooldown() {
	local candidate="$1" issue="$2" repo="$3" repo_path="$4" self_login="${5:-}"
	local fields="" number=""
	local updated='' classes='' fingerprint=''
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 ]] || return 1
	_dispatch_capability_cooldown_path "$issue" "$repo" >/dev/null || return 1
	fields=$(jq -r "$_DISPATCH_CAPABILITY_FIELDS_JQ" <<<"$candidate" 2>/dev/null) || return 1
	IFS=$'\t' read -r number updated classes <<<"$fields"
	[[ "$number" == "$issue" && "$updated" =~ ^[0-9TZ:.-]+$ ]] || return 1
	fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" \
		"$(_dispatch_capability_config_fingerprint "$repo_path")") || return 1
	if ! _dispatch_capability_cooldown_active "$issue" "$repo" "$fingerprint" "$self_login"; then
		_dispatch_capability_cooldown_from_observation "$candidate" "$issue" "$repo" "$self_login"
		_dispatch_capability_cooldown_active "$issue" "$repo" "$fingerprint" "$self_login" || return 1
	fi
	_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
	_dispatch_capability_note_exclusion "$repo" "$issue"
	echo "[pulse-wrapper] Dispatch_max: skipping #${issue} (${repo}) — runner_capability_unmet cooldown active (requirements unchanged)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_skipped_capability_cooldown"
	return 0
}
