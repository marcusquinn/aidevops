#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# approval-snapshot-v2.sh — deterministic content/head snapshots for approvals.

[[ -n "${_APPROVAL_SNAPSHOT_V2_LOADED:-}" ]] && return 0
_APPROVAL_SNAPSHOT_V2_LOADED=1
APPROVAL_TARGET_ISSUE="issue"
APPROVAL_SNAPSHOT_V2_SCHEMA="aidevops-approval-snapshot/v2"
APPROVAL_SNAPSHOT_PROFILE_CURRENT="current"
APPROVAL_SNAPSHOT_PROFILE_LEGACY="legacy"
# Linked-source profiles: legacy (pre-GH#29009, binds source updated_at),
# stable (GH#29009, binds all source content), trusted-sources (GH#32455),
# source-state-unbound (GH#34266, default for new approvals; see
# _approval_snapshot_v2_linked_source_content).
APPROVAL_SNAPSHOT_PROFILE_STABLE="stable"
APPROVAL_SNAPSHOT_PROFILE_TRUSTED_SOURCES="trusted-sources"
APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND="source-state-unbound"
APPROVAL_JSON_OBJECT="object"

_approval_snapshot_v2_create_temp_dir() {
	local root="${AIDEVOPS_TEMP_DIR:-${HOME:?}/.aidevops/.agent-workspace/tmp}"
	local temp_dir=""
	(umask 077 && mkdir -p "$root") || return 1
	chmod 700 "$root" 2>/dev/null || return 1
	temp_dir=$(mktemp -d "$root/approval-snapshot-v2.XXXXXX") || return 1
	chmod 700 "$temp_dir" 2>/dev/null || {
		rm -rf "$temp_dir"
		return 1
	}
	printf '%s\n' "$temp_dir"
	return 0
}

_approval_snapshot_v2_write_json_file() {
	local path="$1"
	local json="$2"
	(umask 077 && printf '%s' "$json" >"$path") || return 1
	chmod 600 "$path" 2>/dev/null || return 1
	jq -e . "$path" >/dev/null 2>&1 || return 1
	return 0
}

_approval_snapshot_v2_fetch_pages() {
	local endpoint="$1"
	local pages=""

	pages=$(gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	printf '%s' "$pages" | jq -e 'type == "array" and all(.[]; type == "array")' >/dev/null 2>&1 || return 1
	printf '%s\n' "$pages"
	return 0
}

# Keep metadata projection separate from the authenticated audit predicates.
_approval_snapshot_v2_comment_identity() {
	cat <<'JQ'
def comment_identity:
	{
		source: $source, id: .id, node_id: (.node_id // ""),
		author: {
			id: (.user.id // null), node_id: (.user.node_id // $empty),
			login: (.user.login // $empty), type: (.user.type // $empty)
		},
		author_association: (.author_association // $empty),
		created_at: (.created_at // $empty),
		updated_at: (.updated_at // .created_at // $empty),
		body: (.body // $empty), path: (.path // null),
		line: (.line // null), side: (.side // null),
		commit_id: (.commit_id // null),
		original_commit_id: (.original_commit_id // null)
	};
JQ
	return 0
}

_approval_snapshot_v2_comment_filters() {
	cat <<'JQ'
		def trusted_association:
			. == "OWNER" or . == "MEMBER" or . == "COLLABORATOR";
		def aidevops_worker_footer:
			"(?:\\n<!-- aidevops:origin:worker -->)?\\n<!-- aidevops:sig -->\\n---\\n\\[aidevops\\.sh\\]\\(https://aidevops\\.sh\\) v[A-Za-z0-9._+-]+ [^\\n]+\\n?";
		def human_user: .user.type == "User";
		def conversation_source: $source == "conversation";
		def canonical_review_bot_retry:
			(conversation_source and ($head | test("^[0-9a-fA-F]{40}$")))
			and test(
				"^<!-- review-bot-retry-requested head=" + $head + " -->\\n@coderabbitai review\\n\\n" +
				"Review bots were rate-limited when this PR was created \\(affected: (?:coderabbitai|augment-code|augmentcode|copilot|gemini-code-assist)(?: (?:coderabbitai|augment-code|augmentcode|copilot|gemini-code-assist))*\\)\\. Requesting a review retry\\." + aidevops_worker_footer + "$"
			);
		# #aidevops:trust-boundary — only a complete current-head PR retry
		# from a trusted human, posted unedited after signing, is operational.
		# Historical retries stay bound; markers alone never carry authority.
		def approval_significant_retry:
			(human_user
			and ((.author_association // $empty) | trusted_association)
			and ($cutoff != $empty) and ((.created_at // $empty) > $cutoff)
			and ((.updated_at // .created_at) == .created_at)
			and ((.body // $empty) | canonical_review_bot_retry)) | not;
JQ
	return 0
}

_approval_snapshot_v2_terminal_blocker_filters() {
	cat <<'JQ'
		# #aidevops:trust-boundary — exclude only complete writer-produced recovery envelopes; copied markers, altered guidance, and extra prose stay bound.
		def terminal_blocker_envelope: test("^<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\\n" + "CLAIM_RELEASED reason=blocked runner=[A-Za-z0-9._:-]+ ts=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z(?: [a-z_]+=[A-Za-z0-9._:@/+:-]+)*\\n" + "<!-- aidevops:terminal-blocker-observation revision=[0-9a-f]{16,64} blocker=[0-9a-f]{16,64} -->\\n\\n" + "Terminal blocker: reason=(?:missing_files_scope owner=brief-author|files_scope_excluded owner=brief-author|target_code_blocker owner=target-maintainer|external_trigger_pending owner=dependency-owner|permission_required owner=permission-maintainer|source_access_blocked owner=access-owner|(?:push_policy_timeout|network_policy_timeout|runner_capability_unmet) owner=runner-recovery|input_required owner=(?:user|contributor|maintainer|admin)|unknown owner=worker-triage) task=[0-9]+ attempt=[0-9a-f]{16,64}\\.\\n" + "Projected state: status:(?:blocked|available)\\.\\n" + "Next action: (?:Add a canonical ### Files Scope \\(or legacy ## Files Scope\\) section listing the permitted paths in the issue body\\.|The AI brief owner must review the protected integration dossier, check concurrent ownership and correct the permitted paths before resuming the existing checkpoint\\. Preserve explicit hard boundaries and security guarantees; do not retry an unchanged brief\\.|Review the protected blocker dossier and correct the target code or task dependencies before retrying\\.|Resolve the evidenced permission prerequisite through the human-owned approval flow, then post the explicit retry directive\\. Retry is scheduling consent only: the original permission guard must independently verify the exact context\\. Do not regenerate requests or bypass the guard\\.|Wait for the specified external trigger\\. When it is verified, correct the brief or post an authorized retry directive; unrelated repository merges do not clear this hold\\.|Verify access to the denied source through its approved human-owned flow, or supply the required source evidence in the brief or a linked dependency\\. A brief or dependency change, or an explicit retry after verified access, re-arms dispatch; unrelated merges do not\\. Never bypass source verification or source-access guards\\.|Release for a capable runner\\. Recheck declared secret and local-data requirements before claiming; do not impose a global issue hold or publish secret values\\.|Retry policy evaluation and publication of the recorded local branch/HEAD on the same runner after host contention clears\\. Preserve all policy and publication guards\\.|Retry the same outbound HTTPS command on the same runner after host contention clears\\. The policy guard timed out; it was not a policy denial\\. Preserve all policy guards\\.|Supply the (?:specific input named in the protected dossier|requested input) in the issue brief; a brief or dependency change re-arms dispatch\\. The recovery supervisor first decides anything AI can resolve within delegated authority\\.|no sanitized question recorded; the originating runner\u0027s recovery supervisor must publish one\\. No maintainer action is possible until then\\.|Interpret the protected dossier and record a known blocker class or repair the brief\\. (?:No global dispatch hold is imposed|A brief or dependency change, or (?:an OWNER/MEMBER|a trusted) retry directive, re-arms dispatch)\\.)\\n" + "Raw evidence remains in protected worker telemetry\\.\\n(?:(?:Input requested|Trigger awaited): [^\\x00-\\x1f\\x7f<>`@]{1,500}\\n)?(?:Unblock label: `needs-[a-z-]{1,40}`\\. [^\\x00-\\x1f\\x7f<>@]{1,600}\\n)?(?:CHECKPOINT_UNKNOWN_TRIAGE pending_work brief=[a-f0-9]{64} head=[a-f0-9]{40,64}\\n)?<!-- ops:end -->" + aidevops_worker_footer + "$");
		# Correlate reason, action and optional trailer lines exactly as the writer
		# (_terminal_blocker_recovery) emits them; the envelope regex alone
		# treats those alternations as independent.
		def terminal_blocker_public_line_safe:
			(contains("-----BEGIN") | not)
			and (test("\\b(password|token|secret|api[_ -]?key|authorization)\\s*[:=]"; "i") | not)
			and (test("\\bbasic\\s+\\S"; "i") | not);
		def canonical_terminal_blocker_release:
			# Normalize only the exact new writer-produced reason/action pair to
			# the existing runner-recovery envelope; keep all other bytes bound.
			(if contains("Terminal blocker: reason=resource_contended owner=runner-recovery ")
				and contains("\nNext action: Redispatch after the session holding the shared lock or lease ends; no person needs to act. Preserve every lock and publication guard.\n")
			then sub("Terminal blocker: reason=resource_contended owner=runner-recovery "; "Terminal blocker: reason=runner_capability_unmet owner=runner-recovery ")
				| sub("\nNext action: Redispatch after the session holding the shared lock or lease ends; no person needs to act\\. Preserve every lock and publication guard\\.\n";
					"\nNext action: Release for a capable runner. Recheck declared secret and local-data requirements before claiming; do not impose a global issue hold or publish secret values.\n")
			else . end | terminal_blocker_envelope) and (
				(capture("Terminal blocker: reason=(?<r>[a-z_]+) ").r) as $r
				| (capture("\\nNext action: (?<a>[^\\n]*)\\n").a) as $a
				| (capture("\\nInput requested: (?<q>[^\\n]*)\\n") // {q: null}).q as $q
				# GH#38353: only external_trigger_pending may name its awaited
				# trigger; the writer publishes no URL or credential-shaped text.
				| (capture("\\nTrigger awaited: (?<t>[^\\n]*)\\n") // {t: null}).t as $t
				# GH#38360 companion line: label and guidance must match the
				# writer's blocked_needs_label_for_reason/blocked_companion_guidance.
				| (capture("\\nUnblock label: `(?<l>[a-z-]+)`\\. (?<g>[^\\n]*)\\n") // null) as $u
				| ($r == "input_required") as $is_input
				| contains("\nCHECKPOINT_UNKNOWN_TRIAGE ") as $triage
				| ({
					missing_files_scope: "Add a canonical ",
					files_scope_excluded: "The AI brief owner must review",
					target_code_blocker: "Review the protected blocker dossier",
					external_trigger_pending: "Wait for the specified external trigger",
					permission_required: "Resolve the evidenced permission",
					source_access_blocked: "Verify access to the denied source",
					resource_contended: "Redispatch after the session holding the shared lock or lease ends",
					runner_capability_unmet: "Release for a capable runner",
					push_policy_timeout: "Retry policy evaluation",
					network_policy_timeout: "Retry the same outbound",
					input_required: "Supply the ",
					unknown: "Interpret the protected dossier"
				}[$r]) as $prefix
				| (($prefix != null and ($a | startswith($prefix)))
					or ($is_input and ($a | startswith("no sanitized question recorded"))))
				and (if $q == null then (($is_input | not) or ($a | startswith("no sanitized")))
					else ($is_input and ($a | startswith($prefix)) and ($q | terminal_blocker_public_line_safe)) end)
				and ($t == null or ($r == "external_trigger_pending"
					and ($t | terminal_blocker_public_line_safe) and ($t | contains("://") | not)))
				and ($u == null or (contains("\nProjected state: status:blocked.\n")
					# A missing-secret release names needs-credentials for any class.
					and ($u.l == "needs-" + ({input_required: "maintainer-input", permission_required: "maintainer-input",
						source_access_blocked: "source-access", external_trigger_pending: "dependency"}[$r] // "ai-recovery")
						or $u.l == "needs-credentials")
					and (($r == "external_trigger_pending" and $u.l == "needs-dependency"
						and $u.g == "Needed: the awaited trigger named above. Owner: the trigger-revisit pass (no human action) checks public evidence on a schedule and posts the retry directive when the trigger is met; an OWNER/MEMBER may post it sooner. Afterwards dispatch resumes automatically.")
					or $u.g == {
						"needs-ai-recovery": "Needed: AI recovery. Owner: the recovery supervisor (no human action). It solves or releases the hold, or names the one human input with a specific `needs-*` label and a comment. Afterwards dispatch resumes automatically.",
						"needs-dependency": "Needed: the linked blocking issue must close. Owner: whoever solves that issue (usually a worker). Afterwards the dependency pass removes status:blocked and this label automatically.",
						"needs-maintainer-input": "Needed: one owner decision or input that AI cannot supply (named in the brief or the latest blocker comment). Owner: maintainer. Route: answer in the issue brief, or post the retry directive; never paste secrets into issues. Afterwards the recovery pass removes status:blocked and this label and dispatch resumes.",
						"needs-source-access": "Needed: a permitted capture, an alternative official source, or the host recovering. Owner: access owner. Route: provide the source through an approved channel or confirm the canonical site in the issue; never paste secrets into issues. Afterwards the recovery pass removes status:blocked and this label and dispatch resumes.",
						"needs-credentials": "Needed: credentials or account access. Owner: maintainer. Route: provision on a runner with `aidevops secret set NAME` (never in issues or comments), then post the retry directive. Afterwards the recovery pass removes status:blocked and this label and dispatch resumes."
					}[$u.l])))
				and (($triage | not) or $r == "unknown")
			);
JQ
	return 0
}

# Print the jq def for the canonical ever-NMR remediation notification.
# Requires jq vars $number and $repo and the conversation_source def.
_approval_snapshot_v2_ever_nmr_filters() {
	cat <<'JQ'
		# #aidevops:trust-boundary — the pasted prefix is the closed set from
		# shared-approval-cli.sh (GH#39027): `sudo aidevops`, or sudo plus a
		# `~/` or absolute launcher path of [A-Za-z0-9._+-] segments (never
		# `.` or `..`) ending in /aidevops. Normalise only that token; the rest
		# stays byte-exact.
		def canonical_ever_nmr_remediation:
			("<!-- ever-nmr-remediation -->\n> Label `needs-maintainer-review` was removed, but the `ever-NMR` history flag is still set. Pulse will continue to skip dispatch until cryptographic approval lands:\n>\n> ```\n> sudo aidevops approve issue " + $number + " " + $repo + "\n> ```\n>\n> This gate cannot be bypassed by label manipulation (security design — see `reference/auto-merge.md` NMR section).") as $body
			| (conversation_source and $number != "" and $repo != "")
			and (sub("\n> sudo (?:~/|/)(?:(?!\\.\\.?/)[A-Za-z0-9._+-]+/)*aidevops approve issue "; "\n> sudo aidevops approve issue ") as $normalized
				| ($normalized | startswith($body))
				and ($normalized[$body | length:] | test("^(?:\\n<!-- aidevops:origin:worker -->)?\\n<!-- aidevops:sig -->\\n---\\n\\[aidevops\\.sh\\]\\(https://aidevops\\.sh\\) v[0-9]+\\.[0-9]+\\.[0-9]+ automated scan\\.\\n?$")));
JQ
	return 0
}

_approval_snapshot_v2_comments_json() {
	local pages_json="$1"
	local excluded_comment_id="${2:-}"
	local source_name="${3:-conversation}"
	local issued_at_cutoff="${4:-}"
	local target_number="${5:-}" target_repo="${6:-}"
	local selection="${7:-snapshot}"
	local pr_head="${8:-}"
	local empty_string=""

	# #aidevops:trust-boundary — exclude the exact approval comment whose
	# signature is being verified plus the strict trusted-association lifecycle
	# audit written after verification. Marker text is attacker-controlled:
	# excluding arbitrary marker comments would let an external contributor hide
	# later drift by copying the marker into an unsigned comment.
	jq -cS --arg excluded "$excluded_comment_id" --arg source "$source_name" --arg cutoff "$issued_at_cutoff" --arg empty "$empty_string" --arg number "$target_number" --arg repo "$target_repo" --arg selection "$selection" --arg head "$pr_head" "$(_approval_snapshot_v2_comment_identity)"'
		'"$(_approval_snapshot_v2_comment_filters)"'
		'"$(_approval_snapshot_v2_ever_nmr_filters)"'
		# aidevops:trust-boundary — accept the renamed deterministic audit text
		# while preserving already-published round-robin audit compatibility.
		def canonical_dispatch_audit:
			gsub("auto-select \\(ordered fallback\\)"; "auto-select (round-robin)")
			| test(
				"^<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\\n(?:" +
				"DISPATCH_CLAIM nonce=[A-Za-z0-9._:-]+ runner=[A-Za-z0-9._:-]+ ts=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z max_age_s=[0-9]+ version=[A-Za-z0-9._+-]+ opencode_version=[A-Za-z0-9._+-]+ lease_token=[A-Za-z0-9._:-]+ device=[A-Za-z0-9._:-]+ session=issue-[0-9]+ phase=prelaunch expires_at=[0-9]+(?: [a-z_]+=[A-Za-z0-9._:-]+)*" +
				"|DISPATCH_LEASE phase=(?:prelaunch|ready|terminal) lease_token=[A-Za-z0-9._:-]+ device=[A-Za-z0-9._:-]+ session=issue-[0-9]+ expires_at=[0-9]+ ts=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z attempt_id=[A-Za-z0-9._:-]+" +
				"|Dispatching worker \\(deterministic\\)\\.\\n<!-- aidevops:dispatch lease_token=[A-Za-z0-9._:-]+ device=[A-Za-z0-9._:-]+ session=issue-[0-9]+ attempt_id=[A-Za-z0-9._:-]+ claim_id=[0-9]+ -->\\n- \\*\\*Worker PID\\*\\*: [0-9]+\\n- \\*\\*Model\\*\\*: (?:[A-Za-z0-9._/+:-]+|auto-select \\(round-robin\\))\\n- \\*\\*Tier\\*\\*: [a-z]+\\n- \\*\\*Runner\\*\\*: [A-Za-z0-9._:-]+\\n- \\*\\*aidevops\\*\\*: v?[A-Za-z0-9._+-]+\\n- \\*\\*OpenCode\\*\\*: v?[A-Za-z0-9._+-]+\\n- \\*\\*Issue\\*\\*: #[0-9]+" +
				"|CLAIM_RELEASED reason=[A-Za-z0-9._:-]+ runner=[A-Za-z0-9._:-]+ ts=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z(?: [a-z_]+=[A-Za-z0-9._:@/+:-]+)*" +
				")\\n<!-- ops:end -->" + aidevops_worker_footer + "$"
			);
		'"$(_approval_snapshot_v2_terminal_blocker_filters)"'
		def canonical_self_hosting_override:
			test(
				"^<!-- self-hosting-tier-override -->\\n<!-- provenance:start -->\\n## Self-Hosting Tier Override\\n\\nPre-dispatch self-hosting detector replaced lower workload-tier labels with `tier:thinking` on this issue\\.\\n\\n\\*\\*Matched pattern:\\*\\* `[A-Za-z0-9._-]+` in issue body\\n\\n\\*\\*Rationale:\\*\\* Issues modifying the dispatch path have a self-referential property — workers dispatched to fix them run through the code being fixed\\. Applying the terminal workload tier upfront avoids wasted lower-tier attempts while runtime routing retains control of the exact model and reasoning level\\.\\n\\n\\*\\*Bypass:\\*\\* `AIDEVOPS_SKIP_SELF_HOSTING_DETECTOR=1`\\n\\n_Automated by `pre-dispatch-validator-helper\\.sh` \\(t2819\\)\\. This comment is posted once via the `<!-- self-hosting-tier-override -->` marker; re-runs are no-ops\\._\\n<!-- provenance:end -->" + aidevops_worker_footer + "$"
			);
		def canonical_no_work_escalation_skip:
			test(
				"^<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\\n<!-- no-work-escalation-skip -->\\n## Tier Escalation Skipped: Infrastructure Failure \\(no_work\\)\\n\\n\\*\\*Trigger:\\*\\* [0-9]+ worker failure\\(s\\) classified as `no_work` — the worker exited during setup without reading any target files\\.\\n\\*\\*Action:\\*\\* Tier escalation \\*\\*skipped\\*\\*\\. The issue stays at its current tier so the next retry can succeed cheaply once the infrastructure issue resolves\\.\\n\\*\\*Reason:\\*\\* [A-Za-z0-9._:-]+\\n\\n\\*\\*Why no cascade:\\*\\* `no_work` means the worker never produced reliable implementation evidence — it crashed during runtime setup \\(FD exhaustion, plugin init failure, branch naming race, auth refresh race\\) or stale-recovery falsely concluded no progress\\. A more expensive model cannot fix an infrastructure problem it never reached\\. Cascading to `tier:thinking` would waste capacity on a problem the mapped standard or simple model can handle once the infrastructure clears\\.\\n\\nAfter [0-9]+ consecutive `no_work` failures the per-issue no_work circuit breaker \\(t2769\\) applies `status:blocked` and files a machine-recoverable root-cause meta-issue\\.\\n\\n_Automated by `escalate_issue_tier\\(\\)` no_work skip \\(t2387\\) in worker-lifecycle-common\\.sh_\\n<!-- ops:end -->" + aidevops_worker_footer + "$"
			);
		if $selection == "self-hosting-audit" then
			[.[][]? | select(human_user)
			| select((.author_association // $empty) | trusted_association)
			| select($cutoff != $empty and .created_at > $cutoff and (.updated_at // .created_at) == .created_at)
			| select((.body // $empty) | canonical_self_hosting_override)
			| {id, actor: .user.login}]
		else [.[][]?
		| select((.id | tostring) != $excluded)
		| select((.user.type // $empty) != "Bot")
		| select(approval_significant_retry)
		| select((
			((.author_association // $empty) | trusted_association)
			and ((.body // $empty) | startswith("<!-- aidevops-signed-approval -->\n<!-- stale-recovery-tick:0 (reset: auto-approved by maintainer — "))
			and ((.body // $empty) | contains(") -->\nAuto-approved: "))
			and ((.body // $empty) | contains(". Stale recovery tick reset."))
		) | not)
		| select((
			# #aidevops:trust-boundary — only the canonical versioned audit shape
			# emitted by _isc_post_claim_comment is non-scope-bearing. Keep the
			# optional worktree qualifier bounded to its backtick-delimited basename;
			# trusted prose or copied markers must remain approval-significant.
			((.author_association // $empty) | trusted_association)
			# Preserve historical signatures that included pre-existing claimed
			# audits. The legacy in-review exclusion is unchanged.
			and (((.body // $empty) | contains("`status:in-review`"))
				or ($cutoff != $empty and .created_at > $cutoff and (.updated_at // .created_at) == .created_at))
			and ((.body // $empty) | test("^<!-- aidevops-interactive-claim/v1 -->\\n<!-- ops:start -->\\n> Interactive session claimed by @[^\\n`]+(?: in `[^`\\n]+`)? on [^\\n]+\\.\\n> Pulse dispatch blocked via `status:(?:in-review|claimed)` \\+ self-assignment\\.\\n<!-- ops:end -->\\n(?:<!-- aidevops:origin:interactive -->\\n)?<!-- aidevops:sig -->\\n---\\n[^\\n]+\\n?$"))
		) | not)
		| select((
			# #aidevops:trust-boundary — only the exact historical notification
			# for this target, from a trusted author, added unedited after signing.
			# It conveys no implementation instructions or approval authority.
			((.author_association // $empty) | trusted_association)
			and ($cutoff != $empty) and (.created_at > $cutoff)
			and ((.updated_at // .created_at) == .created_at)
			and ((.body // $empty) | canonical_ever_nmr_remediation)
		) | not)
		| select((
			# #aidevops:trust-boundary — these comments are excluded only when
			# both GitHub authority and the complete canonical writer envelope
			# match. Partial markers, extra prose, and unknown field shapes remain
			# content-bound so copied audit text cannot extend signed authority.
			# Pre-approval audits also remain bound for backwards-compatible V2
			# verification; only canonical comments posted after signing are drift.
			((.author_association // $empty) | trusted_association)
			and ($cutoff != $empty)
			and ((.created_at // $empty) > $cutoff)
			and ((.body // $empty) | canonical_dispatch_audit or canonical_terminal_blocker_release or canonical_self_hosting_override or canonical_no_work_escalation_skip)
		) | not)
		| comment_identity
		] | sort_by(.source, .id) end
	' <<<"$pages_json"
	return $?
}

# #aidevops:trust-boundary — GH#32455: under the trusted-sources profile, a
# linked source authored by an OWNER/MEMBER/COLLABORATOR of the target
# repository itself binds identity and author association but not its mutable
# title/body/state. Supervisor dashboards rewrite themselves every pulse and
# would otherwise stale every approval they link to; their authors already hold
# write authority on the target repository. Sources from other repositories
# (association is repository-relative) or with any other association keep full
# content binding. Mirrored by source_access_core._issue_reference.
#
# #aidevops:trust-boundary — GH#34266: under the source-state-unbound profile
# (default for new approvals) a content-bound source still binds its title and
# body, which are the only scope-bearing text, but not its open/closed state.
# Closing or reopening carries no instructions, and binding it let a maintainer
# closing a linked external issue stale every approval that referenced it.
# The trusted-sources profile keeps binding state so approvals signed before
# GH#34266 still verify on an exact match (they need a fresh signature after a
# linked-source state change).
_approval_snapshot_v2_linked_source_content() {
	cat <<'JQ'
def trusted_profile_active:
	$source_timestamp_profile == $trusted_profile or $source_timestamp_profile == $state_unbound_profile;
def trusted_source:
	trusted_profile_active
	and ((.repository.full_name // $empty) | ascii_downcase) == ($target_repository | ascii_downcase)
	and ((.author_association // $empty) as $association | any(("OWNER", "MEMBER", "COLLABORATOR"); . == $association));
def source_content:
	if (trusted_profile_active | not) then
		{title: (.title // $empty), body: (.body // $empty), state: (.state // $empty)}
	elif trusted_source then
		{author_association: .author_association, content_bound: false}
	elif $source_timestamp_profile == $state_unbound_profile then
		{title: (.title // $empty), body: (.body // $empty),
			author_association: (.author_association // $empty), content_bound: true}
	else
		{title: (.title // $empty), body: (.body // $empty), state: (.state // $empty),
			author_association: (.author_association // $empty), content_bound: true}
	end;
JQ
	return 0
}

_approval_snapshot_v2_linked_references_json() {
	local pages_json="$1"
	local issued_at_cutoff="${2:-}"
	local source_timestamp_profile="${3:-$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND}"
	local target_repository="${4:-}"
	local empty_string=""
	local timestamp_pattern='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
	case "$source_timestamp_profile" in
	"$APPROVAL_SNAPSHOT_PROFILE_STABLE" | "$APPROVAL_SNAPSHOT_PROFILE_LEGACY") ;;
	"$APPROVAL_SNAPSHOT_PROFILE_TRUSTED_SOURCES" | "$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND")
		[[ "$target_repository" == */* ]] || return 1
		;;
	*) return 1 ;;
	esac

	# GitHub timeline cross-reference events are the authoritative read-only
	# projection of issue/PR links. Keep external text and URLs as opaque bytes;
	# this helper never follows or executes them.
	# #aidevops:trust-boundary — approval authority covers references visible at
	# signing time. A later reference cannot extend that signed authority and must
	# not revoke it when GitHub exposes the timeline event asynchronously.
	# Linked-source updated_at is intentionally excluded: any source comment
	# mutates it, so reciprocal issue/PR approval comments would make the two
	# signatures mutually stale. Source identity and scope-bearing content remain
	# bound (see _approval_snapshot_v2_linked_source_content for GH#32455).
	jq -cS --arg empty "$empty_string" --arg cutoff "$issued_at_cutoff" --arg timestamp_pattern "$timestamp_pattern" \
		--arg source_timestamp_profile "$source_timestamp_profile" --arg legacy_profile "$APPROVAL_SNAPSHOT_PROFILE_LEGACY" --arg issue_kind "$APPROVAL_TARGET_ISSUE" \
		--arg trusted_profile "$APPROVAL_SNAPSHOT_PROFILE_TRUSTED_SOURCES" --arg state_unbound_profile "$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND" \
		--arg target_repository "$target_repository" "
		$(_approval_snapshot_v2_linked_source_content)"'
		def is_linked_reference:
			(.event // $empty) == "cross-referenced"
			or (.event // $empty) == "connected"
			or (.event // $empty) == "disconnected"
			or (.event // $empty) == "referenced";
		def is_valid_timestamp:
			. as $timestamp
			| ($timestamp | type) == "string"
			and ($timestamp | test($timestamp_pattern))
			and ((try ($timestamp | fromdateiso8601 | todateiso8601) catch $empty) == $timestamp);
		if $cutoff != $empty and (($cutoff | is_valid_timestamp) | not) then
			error("approval cutoff has no authoritative issued_at")
		elif $cutoff != $empty and any(.[][]?; is_linked_reference and (((.created_at // $empty) | is_valid_timestamp) | not)) then
			error("linked reference has no authoritative created_at")
		else
		[.[][]?
		| select(is_linked_reference)
		| select($cutoff == $empty or .created_at <= $cutoff)
		| {
			event: (.event // $empty),
			id: (.id // null),
			node_id: (.node_id // $empty),
			created_at: (.created_at // $empty),
			updated_at: (.updated_at // .created_at // $empty),
			actor: {
				id: (.actor.id // null),
				node_id: (.actor.node_id // $empty),
				login: (.actor.login // $empty),
				type: (.actor.type // $empty)
			},
			commit_id: (.commit_id // $empty),
			commit_url: (.commit_url // $empty),
			source: (if (.source.issue // null) == null then null else ({
				kind: (if (.source.issue.pull_request // null) == null then $issue_kind else "pr" end),
				repository: ((.source.issue.repository.full_name // $empty) | ascii_downcase),
				number: (.source.issue.number // null),
				id: (.source.issue.id // null),
				node_id: (.source.issue.node_id // $empty),
				author: {
					id: (.source.issue.user.id // null),
					node_id: (.source.issue.user.node_id // $empty),
					login: (.source.issue.user.login // $empty),
					type: (.source.issue.user.type // $empty)
				}
			} + (.source.issue | source_content) + (if $source_timestamp_profile == $legacy_profile then {
				updated_at: (.source.issue.updated_at // $empty)
			} else {} end)) end)
		}
		] | sort_by(.created_at, .event, .id)
		end
	' <<<"$pages_json"
	return $?
}

_approval_snapshot_v2_reviews_json() {
	local pages_json="$1"
	local empty_string=""

	jq -cS --arg empty "$empty_string" '
		[.[][]?
		| select((.user.type // $empty) != "Bot")
		| {
			id: .id,
			node_id: (.node_id // ""),
			author: {
				id: (.user.id // null),
				node_id: (.user.node_id // $empty),
				login: (.user.login // $empty),
				type: (.user.type // $empty)
			},
			author_association: (.author_association // $empty),
			state: (.state // $empty),
			commit_id: (.commit_id // $empty),
			submitted_at: (.submitted_at // $empty),
			body: (.body // $empty)
		}
		] | sort_by(.id)
	' <<<"$pages_json"
	return $?
}

_approval_snapshot_v2_issue_lifecycle_json() {
	local issue_json="$1"
	local timeline_pages="$2"
	local empty_string=""

	# #aidevops:trust-boundary — lifecycle state is content-bound so a later
	# verifier can permit only the narrowly reviewed claim mutations. The lock
	# anchor is authoritative only when REST and the complete timeline agree that
	# the issue is currently inside an uninterrupted lock interval.
	jq -cS -n --argjson issue "$issue_json" --argjson pages "$timeline_pages" --arg empty "$empty_string" --arg object "$APPROVAL_JSON_OBJECT" '
		def valid_actor:
			(.actor | type) == $object
			and (.actor.type // $empty) == "User"
			and ((.actor.id // null) != null)
			and ((.actor.login // $empty) | test("^[A-Za-z0-9_.-]+$"));
		def valid_timestamp:
			type == "string"
			and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
			and ((try (fromdateiso8601 | todateiso8601) catch $empty) == .);
		[$pages[][]? | select((.event // $empty) == "locked" or (.event // $empty) == "unlocked")] as $locks |
		([$locks[] | select(.event == "locked")] | sort_by(.created_at, .id) | last // null) as $anchor |
		if ($issue.locked // false) == true
			and $anchor != null
			and ($anchor.created_at | valid_timestamp)
			and ($anchor | valid_actor)
			and (any($locks[]; .event == "unlocked" and ((.created_at // $empty) > $anchor.created_at)) | not)
		then {
			state: ($issue.state // $empty),
			state_reason: ($issue.state_reason // null),
			locked: true,
			active_lock_reason: ($issue.active_lock_reason // null),
			labels: [($issue.labels // [])[] | {id: (.id // null), node_id: (.node_id // $empty), name: (.name // $empty)}] | sort_by(.name, .id),
			assignees: [($issue.assignees // [])[] | {id: (.id // null), node_id: (.node_id // $empty), login: (.login // $empty), type: (.type // $empty)}] | sort_by(.login, .id),
			milestone: (if ($issue.milestone // null) == null then null else {id: ($issue.milestone.id // null), node_id: ($issue.milestone.node_id // $empty), number: ($issue.milestone.number // null), title: ($issue.milestone.title // $empty)} end),
			lock_anchor: {id: ($anchor.id // null), node_id: ($anchor.node_id // $empty), created_at: $anchor.created_at, actor: {id: $anchor.actor.id, login: $anchor.actor.login, type: $anchor.actor.type}}
		}
		else {
			state: ($issue.state // $empty),
			state_reason: ($issue.state_reason // null),
			locked: ($issue.locked // false),
			active_lock_reason: ($issue.active_lock_reason // null),
			labels: [($issue.labels // [])[] | {id: (.id // null), node_id: (.node_id // $empty), name: (.name // $empty)}] | sort_by(.name, .id),
			assignees: [($issue.assignees // [])[] | {id: (.id // null), node_id: (.node_id // $empty), login: (.login // $empty), type: (.type // $empty)}] | sort_by(.login, .id),
			milestone: (if ($issue.milestone // null) == null then null else {id: ($issue.milestone.id // null), node_id: ($issue.milestone.node_id // $empty), number: ($issue.milestone.number // null), title: ($issue.milestone.title // $empty)} end),
			lock_anchor: null
		}
		end
	' || return 1
	return 0
}

approval_snapshot_v2_build() (
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local excluded_comment_id="${4:-}"
	local issued_at_cutoff="${5:-}"
	local source_timestamp_profile="${6:-$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND}"
	local issue_lifecycle_profile="${7:-$APPROVAL_SNAPSHOT_PROFILE_CURRENT}"
	local issue_json="" comments_pages="" comments_json="" timeline_pages="" linked_references_json="" normalized_slug=""
	local issue_lifecycle_json=""
	local pr_json="" pr_head=""
	local empty_string=""
	local temp_dir=""

	[[ "$target_type" == "$APPROVAL_TARGET_ISSUE" || "$target_type" == "pr" ]] || return 1
	[[ "$target_number" =~ ^[0-9]+$ && "$slug" == */* ]] || return 1
	[[ "$issue_lifecycle_profile" == "$APPROVAL_SNAPSHOT_PROFILE_CURRENT" || "$issue_lifecycle_profile" == "$APPROVAL_SNAPSHOT_PROFILE_LEGACY" ]] || return 1
	normalized_slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')

	issue_json=$(gh api "repos/${slug}/issues/${target_number}" 2>/dev/null) || return 1
	printf '%s' "$issue_json" | jq -e --arg object "$APPROVAL_JSON_OBJECT" 'type == $object and (.id != null) and (.node_id != null)' >/dev/null 2>&1 || return 1
	if [[ "$target_type" == "pr" ]]; then
		printf '%s' "$issue_json" | jq -e 'has("pull_request")' >/dev/null 2>&1 || return 1
		pr_json=$(gh api "repos/${slug}/pulls/${target_number}" 2>/dev/null) || return 1
		printf '%s' "$pr_json" | jq -e --arg empty "$empty_string" --arg object "$APPROVAL_JSON_OBJECT" 'type == $object and (.id != null) and (.node_id != null) and ((.head.sha // $empty) != $empty) and ((.base.ref // $empty) != $empty)' >/dev/null 2>&1 || return 1
		pr_head=$(jq -r '.head.sha' <<<"$pr_json") || return 1
	else
		printf '%s' "$issue_json" | jq -e 'has("pull_request") | not' >/dev/null 2>&1 || return 1
	fi

	comments_pages=$(_approval_snapshot_v2_fetch_pages "repos/${slug}/issues/${target_number}/comments?per_page=100") || return 1
	comments_json=$(_approval_snapshot_v2_comments_json "$comments_pages" "$excluded_comment_id" "conversation" "$issued_at_cutoff" "$target_number" "$slug" "snapshot" "$pr_head") || return 1
	timeline_pages=$(_approval_snapshot_v2_fetch_pages "repos/${slug}/issues/${target_number}/timeline?per_page=100") || return 1
	linked_references_json=$(_approval_snapshot_v2_linked_references_json "$timeline_pages" "$issued_at_cutoff" "$source_timestamp_profile" "$normalized_slug") || return 1
	if [[ "$target_type" == "$APPROVAL_TARGET_ISSUE" && "$issue_lifecycle_profile" == "$APPROVAL_SNAPSHOT_PROFILE_CURRENT" ]]; then
		issue_lifecycle_json=$(_approval_snapshot_v2_issue_lifecycle_json "$issue_json" "$timeline_pages") || return 1
	fi
	temp_dir=$(_approval_snapshot_v2_create_temp_dir) || return 1
	trap 'rm -rf "$temp_dir"' EXIT
	_approval_snapshot_v2_write_json_file "$temp_dir/issue.json" "$issue_json" || return 1
	_approval_snapshot_v2_write_json_file "$temp_dir/comments.json" "$comments_json" || return 1
	_approval_snapshot_v2_write_json_file "$temp_dir/linked-references.json" "$linked_references_json" || return 1
	if [[ "$target_type" == "$APPROVAL_TARGET_ISSUE" && "$issue_lifecycle_profile" == "$APPROVAL_SNAPSHOT_PROFILE_CURRENT" ]]; then
		_approval_snapshot_v2_write_json_file "$temp_dir/issue-lifecycle.json" "$issue_lifecycle_json" || return 1
	fi

	if [[ "$target_type" == "$APPROVAL_TARGET_ISSUE" ]]; then
		if [[ "$issue_lifecycle_profile" == "$APPROVAL_SNAPSHOT_PROFILE_LEGACY" ]]; then
			jq -cS -n --arg repo "$normalized_slug" --arg empty "$empty_string" --arg issue_kind "$APPROVAL_TARGET_ISSUE" --arg schema "$APPROVAL_SNAPSHOT_V2_SCHEMA" --argjson number "$target_number" \
				--slurpfile issue_input "$temp_dir/issue.json" --slurpfile comments_input "$temp_dir/comments.json" \
				--slurpfile linked_references_input "$temp_dir/linked-references.json" '
				($issue_input[0]) as $issue |
				{schema:$schema,target:{kind:$issue_kind,repository:$repo,number:$number,id:$issue.id,node_id:$issue.node_id},author:{id:($issue.user.id//null),node_id:($issue.user.node_id//$empty),login:($issue.user.login//$empty),type:($issue.user.type//$empty),association:($issue.author_association//$empty)},created_at:($issue.created_at//$empty),title:($issue.title//$empty),body:($issue.body//$empty),comments:$comments_input[0],linked_references:$linked_references_input[0]}
			'
			return $?
		fi
		jq -cS -n --arg repo "$normalized_slug" --arg empty "$empty_string" --arg issue_kind "$APPROVAL_TARGET_ISSUE" --arg schema "$APPROVAL_SNAPSHOT_V2_SCHEMA" --argjson number "$target_number" \
			--slurpfile issue_input "$temp_dir/issue.json" --slurpfile comments_input "$temp_dir/comments.json" \
			--slurpfile linked_references_input "$temp_dir/linked-references.json" --slurpfile lifecycle_input "$temp_dir/issue-lifecycle.json" '
			($issue_input[0]) as $issue |
			{
				schema: $schema,
				target: {kind: $issue_kind, repository: $repo, number: $number, id: $issue.id, node_id: $issue.node_id},
				author: {
					id: ($issue.user.id // null), node_id: ($issue.user.node_id // $empty),
					login: ($issue.user.login // $empty), type: ($issue.user.type // $empty),
					association: ($issue.author_association // $empty)
				},
				created_at: ($issue.created_at // $empty),
				title: ($issue.title // $empty),
				body: ($issue.body // $empty),
				comments: $comments_input[0],
				linked_references: $linked_references_input[0],
				lifecycle: $lifecycle_input[0]
			}
		'
		return $?
	fi

	local review_comment_pages="" review_comments_json="" review_pages="" reviews_json=""
	review_comment_pages=$(_approval_snapshot_v2_fetch_pages "repos/${slug}/pulls/${target_number}/comments?per_page=100") || return 1
	review_comments_json=$(_approval_snapshot_v2_comments_json "$review_comment_pages" "" "review" "$issued_at_cutoff") || return 1
	review_pages=$(_approval_snapshot_v2_fetch_pages "repos/${slug}/pulls/${target_number}/reviews?per_page=100") || return 1
	reviews_json=$(_approval_snapshot_v2_reviews_json "$review_pages") || return 1
	_approval_snapshot_v2_write_json_file "$temp_dir/pr.json" "$pr_json" || return 1
	_approval_snapshot_v2_write_json_file "$temp_dir/review-comments.json" "$review_comments_json" || return 1
	_approval_snapshot_v2_write_json_file "$temp_dir/reviews.json" "$reviews_json" || return 1

	jq -cS -n --arg repo "$normalized_slug" --arg empty "$empty_string" --arg schema "$APPROVAL_SNAPSHOT_V2_SCHEMA" --argjson number "$target_number" \
		--slurpfile issue_input "$temp_dir/issue.json" --slurpfile pr_input "$temp_dir/pr.json" \
		--slurpfile comments_input "$temp_dir/comments.json" --slurpfile review_comments_input "$temp_dir/review-comments.json" \
		--slurpfile reviews_input "$temp_dir/reviews.json" --slurpfile linked_references_input "$temp_dir/linked-references.json" '
		($issue_input[0]) as $issue | ($pr_input[0]) as $pr |
		{
			schema: $schema,
			target: {kind: "pr", repository: $repo, number: $number, id: $pr.id, node_id: $pr.node_id, issue_id: $issue.id},
			author: {
				id: ($pr.user.id // null), node_id: ($pr.user.node_id // $empty),
				login: ($pr.user.login // $empty), type: ($pr.user.type // $empty),
				association: ($pr.author_association // $empty)
			},
			created_at: ($pr.created_at // $empty),
			title: ($pr.title // $empty),
			body: ($pr.body // $empty),
			head: {
				sha: $pr.head.sha, ref: ($pr.head.ref // $empty),
				repository_id: ($pr.head.repo.id // null), repository: (($pr.head.repo.full_name // $empty) | ascii_downcase)
			},
			base: {
				ref: $pr.base.ref,
				repository_id: ($pr.base.repo.id // null), repository: (($pr.base.repo.full_name // $repo) | ascii_downcase)
			},
			comments: $comments_input[0],
			review_comments: $review_comments_input[0],
			reviews: $reviews_input[0],
			linked_references: $linked_references_input[0]
		}
	'
	return $?
)

approval_snapshot_v2_digest() {
	local snapshot_json="$1"
	local digest=""

	if command -v sha256sum >/dev/null 2>&1; then
		digest=$(printf '%s' "$snapshot_json" | sha256sum | awk '{print $1}') || return 1
	elif command -v shasum >/dev/null 2>&1; then
		digest=$(printf '%s' "$snapshot_json" | shasum -a 256 | awk '{print $1}') || return 1
	else
		return 1
	fi
	[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
	printf '%s\n' "$digest"
	return 0
}

# GH#38006: a linked source binds its body when the snapshot carries one
# (content-bound external sources, or every source under older profiles).
_approval_snapshot_v2_body_bound_source_filter() {
	printf '%s' '(.source | type) == "object" and (.source | has("body"))'
	return 0
}

# Prints {"<source node_id>": "<sha256 of the JSON body>"} for every body-bound
# linked source. Bodies pass through here-strings, never argv.
approval_snapshot_v2_linked_body_digests() {
	local snapshot_json="$1"
	local sources="" source="" node_id="" body_json="" digest="" result='{}'
	sources=$(jq -c "[(.linked_references // [])[] | select($(_approval_snapshot_v2_body_bound_source_filter)) | .source
		| {node_id: (.node_id // \"\"), body: (.body // \"\")}] | unique_by(.node_id) | .[]" <<<"$snapshot_json") || return 1
	while IFS= read -r source; do
		[[ -n "$source" ]] || continue
		node_id=$(jq -r '.node_id' <<<"$source") || return 1
		body_json=$(jq -cS '.body' <<<"$source") || return 1
		digest=$(approval_snapshot_v2_digest "$body_json") || return 1
		result=$(jq -cS --arg id "$node_id" --arg digest "$digest" '. + {($id): $digest}' <<<"$result") || return 1
	done <<<"$sources"
	printf '%s\n' "$result"
	return 0
}

# Digest of the snapshot without the issue title/body and without every
# body-bound linked-source body: everything a linked-source edit cannot touch.
approval_snapshot_v2_linked_frame_digest() {
	local snapshot_json="$1"
	local frame_json=""
	frame_json=$(jq -cS "del(.title, .body)
		| if has(\"linked_references\") then .linked_references |= map(if $(_approval_snapshot_v2_body_bound_source_filter) then del(.source.body) else . end) else . end" <<<"$snapshot_json") || return 1
	approval_snapshot_v2_digest "$frame_json"
	return $?
}

# #aidevops:trust-boundary — GH#33097: per-component digests for issue
# snapshots. `frame` covers every scope-bearing byte except the title and body
# (comments, linked references, identity, lifecycle), so a verifier can prove
# that only the title/body changed and then authenticate those edits separately.
# GH#38006: `linked_frame` additionally excludes body-bound linked-source
# bodies and `linked_bodies` names each one's digest, so a verifier can tell
# which linked source changed before reading its edit history. These are only
# a pre-filter: continuity still requires the restored signed revisions to
# reproduce the complete signed digest or frame.
# Prints compact JSON {title, body, frame, linked_frame, linked_bodies}.
# Snapshot bytes pass through here-strings, not argv, so large issues stay
# within argument limits.
approval_snapshot_v2_content_digests() {
	local snapshot_json="$1"
	local title_json="" body_json="" frame_json="" title_digest="" body_digest="" frame_digest=""
	local linked_frame_digest="" linked_bodies=""
	title_json=$(jq -cS '.title // ""' <<<"$snapshot_json") || return 1
	body_json=$(jq -cS '.body // ""' <<<"$snapshot_json") || return 1
	frame_json=$(jq -cS 'del(.title, .body)' <<<"$snapshot_json") || return 1
	title_digest=$(approval_snapshot_v2_digest "$title_json") || return 1
	body_digest=$(approval_snapshot_v2_digest "$body_json") || return 1
	frame_digest=$(approval_snapshot_v2_digest "$frame_json") || return 1
	linked_frame_digest=$(approval_snapshot_v2_linked_frame_digest "$snapshot_json") || return 1
	linked_bodies=$(approval_snapshot_v2_linked_body_digests "$snapshot_json") || return 1
	jq -cS -n --arg title "$title_digest" --arg body "$body_digest" --arg frame "$frame_digest" \
		--arg linked_frame "$linked_frame_digest" --argjson linked_bodies "$linked_bodies" \
		'{title: $title, body: $body, frame: $frame, linked_frame: $linked_frame, linked_bodies: $linked_bodies}'
	return $?
}

approval_snapshot_v2_payload() (
	local target_type="$1"
	local target_number="$2"
	local slug="$3"
	local issued_at="$4"
	local excluded_comment_id="${5:-}"
	local source_timestamp_profile="${6:-$APPROVAL_SNAPSHOT_PROFILE_SOURCE_STATE_UNBOUND}"
	local snapshot_json="" digest="" normalized_slug="" content_digests="null"
	local temp_dir=""

	snapshot_json=$(approval_snapshot_v2_build "$target_type" "$target_number" "$slug" "$excluded_comment_id" "$issued_at" "$source_timestamp_profile") || return 1
	digest=$(approval_snapshot_v2_digest "$snapshot_json") || return 1
	if [[ "$target_type" == "$APPROVAL_TARGET_ISSUE" ]]; then
		content_digests=$(approval_snapshot_v2_content_digests "$snapshot_json") || return 1
	fi
	normalized_slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
	temp_dir=$(_approval_snapshot_v2_create_temp_dir) || return 1
	trap 'rm -rf "$temp_dir"' EXIT
	_approval_snapshot_v2_write_json_file "$temp_dir/snapshot.json" "$snapshot_json" || return 1
	jq -cS -n --arg type "$target_type" --arg repo "$normalized_slug" --arg issue_kind "$APPROVAL_TARGET_ISSUE" --argjson number "$target_number" \
		--arg issued "$issued_at" --arg digest "$digest" --argjson content_digests "$content_digests" --slurpfile snapshot_input "$temp_dir/snapshot.json" '
		($snapshot_input[0]) as $snapshot |
		{
			schema: "aidevops-approval/v2",
			authority: (if $type == "pr" then "merge" else "development" end),
			issued_at: $issued,
			target: {kind: $type, repository: $repo, number: $number},
			snapshot_sha256: $digest,
			pr: (if $type == "pr" then {
				head_sha: $snapshot.head.sha,
				head_ref: $snapshot.head.ref,
				head_repository: $snapshot.head.repository,
				base_ref: $snapshot.base.ref,
				base_repository: $snapshot.base.repository
			} else null end),
			issue: (if $type == $issue_kind then {lifecycle: $snapshot.lifecycle, content_digests: $content_digests} else null end)
		}
	'
	return $?
)
