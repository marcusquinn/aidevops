#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Canonical infrastructure-advisory predicate shared by Pulse dispatch gates.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_INFRASTRUCTURE_ADVISORY_LIB_LOADED:-}" ]] && return 0
_INFRASTRUCTURE_ADVISORY_LIB_LOADED=1

# Print the jq definition used against a labels array. Infrastructure is a
# general work category; only CI failure-miner infrastructure issues are
# operational advisories that must remain outside worker dispatch.
infrastructure_advisory_jq_definition() {
	# shellcheck disable=SC2016  # jq variables are literal program syntax
	printf '%s\n' '
		def aidevops_infrastructure_advisory:
			map(.name? // .) as $labels |
			(($labels | index("infrastructure")) != null and
			 ($labels | index("source:ci-failure-miner")) != null);'
	return 0
}

# Print the canonical hard non-dispatchable label predicate shared by
# pulse-repo-meta.sh (candidate builder) and pulse-wrapper-cycle-gates.sh
# (idle available-work gate) so the two filters cannot drift (GH#42400).
# Accepts an array of label objects ({name: ...}) or label name strings.
pulse_non_dispatchable_labels_jq_definition() {
	local advisory_jq=""
	advisory_jq=$(infrastructure_advisory_jq_definition) || return 1
	# shellcheck disable=SC2016  # jq variables are literal program syntax
	printf '%s\n%s\n' "$advisory_jq" '
		def aidevops_non_dispatchable_labels:
			["status:blocked", "supervisor", "contributor", "persistent",
			 "quality-review", "routine-tracking", "parent-task",
			 "no-auto-dispatch", "status:needs-info", "hold-for-review",
			 "status:done"];
		def aidevops_has_non_dispatchable_label:
			map(.name? // .) as $labels |
			(any($labels[]; . as $l | (aidevops_non_dispatchable_labels | index($l)) != null)
			 or any($labels[]; startswith("needs-") and (startswith("needs-secret:") | not))
			 or ($labels | aidevops_infrastructure_advisory));'
	return 0
}
